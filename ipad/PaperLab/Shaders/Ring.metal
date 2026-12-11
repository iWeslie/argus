// =====================================================================
// Stage module "ring" shaders (port of the GLSL programs in js/stage/ring.js):
//   ring_band_vs / ring_band_fs   the black band of 64 data cards (card atlas = 2D array, one slice per paper)
//   ring_wall_vs / ring_wall_fs   slab: inner bevel with paper numbers + outer vertical wall
//   ring_band_vs / ring_rail_fs   rails, rulers, degree labels, agent arcs, status pips (additive)
// buffer(1) StageU, buffer(2) ring_U, buffer(3) per-frame card data (see Ring.swift cardData),
// texture(0) card atlas, texture(1) label atlas (10 x 10 cells of 48 x 32 texels).
// =====================================================================
#include "StageCommon.h"

constant float RING_SEG = 64.0;
constant float RING_R_IN = 1.0;
constant float RING_R0 = 1.045;
constant float RING_R1 = 1.31;
constant float RING_R_OUT = 1.325;
constant float RING_CW = 640.0;
constant float RING_CH = 256.0;
constant float RING_TOP = 8.0;
constant float RING_PITCH = 16.0;

struct ring_U {
    float4 a;   // x uT (module clock = PL.sim.t: advances with the simulation, stops on pause), y gain, z lift, w sweep
    float4 b;   // x H (outer wall height), y HB (bevel depth), z RB (bevel inner radius)
};
// card data: [0,64) A = heat, activity, age (s since major re-render), flash · [64,128) B = hover, selected, progress,
// code (result + 4*role) · [128,140) agents = segment (or -1), progress, role index, state (1 working, 0.5 inbound)
// · [140,145) role colours
constant int RING_B = 64;
constant int RING_AG = 128;
constant int RING_ROLE = 140;

constexpr sampler ring_sAtlas(filter::linear, mip_filter::linear, address::clamp_to_edge, max_anisotropy(16));
constexpr sampler ring_sLabels(filter::linear, mip_filter::linear, address::clamp_to_edge, max_anisotropy(8));

inline float ring_lineAA(float d, float w) { return clamp(w * 0.5 + 0.5 - abs(d), 0.0, 1.0) * min(w, 1.0); }
inline float ring_rangeAA(float x, float a, float b, float px) { return clamp((x - a) / px + 0.5, 0.0, 1.0) * clamp((b - x) / px + 0.5, 0.0, 1.0); }
// exact polar coordinates + screen-space footprint (analytic, no atan seam); px / py = dfdx(p) / dfdy(p)
inline void ring_polar(float2 p, float2 px, float2 py, thread float& r, thread float& a, thread float2& dr, thread float2& da) {
    r = max(length(p), 1e-6);
    a = atan2(p.y, p.x); if (a < 0.0) a += TAU;
    dr = float2(dot(p, px), dot(p, py)) / r;
    da = float2(p.x * px.y - p.y * px.x, p.x * py.y - p.y * py.x) / (r * r);
}
// label atlas: luv in [0,1]^2 (y down) maps to texels [x0, x0 + w] x [0, 32] of cell idx
inline float ring_labelAt(texture2d<float> L, float idx, float2 luv, float2 gx, float2 gy, float x0, float w) {
    if (luv.x < 0.0 || luv.y < 0.0 || luv.x > 1.0 || luv.y > 1.0) return 0.0;
    const float2 LS = float2(480.0, 320.0);
    float2 cell = float2(glmod(idx, 10.0), floor(idx / 10.0)) * float2(48.0, 32.0);
    float2 t = cell + float2(x0, 0.0) + clamp(luv * float2(w, 32.0), float2(0.5), float2(w - 0.5, 31.5));
    return L.sample(ring_sLabels, t / LS, gradient2d(gx * float2(w, 32.0) / LS, gy * float2(w, 32.0) / LS)).r;
}

struct ring_VOut { float4 position [[position]]; float2 local; };
vertex ring_VOut ring_band_vs(uint vid [[vertex_id]], const device float2* P [[buffer(0)]], constant StageU& U [[buffer(1)]]) {
    ring_VOut o;
    float2 p = P[vid];
    o.local = p;
    o.position = gl2mtl(U.viewProj * float4(rot2(p, U.ringRot), 0.0, 1.0));
    return o;
}

// ------------------------------------------------------------ band (cards)
fragment float4 ring_band_fs(ring_VOut in [[stage_in]], constant StageU& U [[buffer(1)]], constant ring_U& R [[buffer(2)]],
                             constant float4* D [[buffer(3)]], texture2d_array<float> atlas [[texture(0)]]) {
    float2 vLocal = in.local;
    float r, a; float2 dr, da;
    ring_polar(vLocal, dfdx(vLocal), dfdy(vLocal), r, a, dr, da);
    float uT = R.a.x, uGain = R.a.y, uLift = R.a.z, uSweep = R.a.w;
    float pxR = max(length(dr), 1e-7);
    float pxT = max(length(da) * r, 1e-7);
    float s = a / TAU * RING_SEG;
    float card = clamp(floor(s), 0.0, RING_SEG - 1.0);
    float fs = s - card;                    // 0 at the low-angle edge
    float fy = 1.0 - fs;                    // canvas y (0 = top = high-angle edge)
    float fx = clamp((r - RING_R0) / (RING_R1 - RING_R0), 0.0, 1.0);
    int ci = int(card);
    const float2 cellT = float2(RING_CW, RING_CH);
    float2 txl = clamp(float2(fx, fy) * cellT, float2(0.5), cellT - 0.5);
    float2 k = float2(1.0 / (RING_R1 - RING_R0), -RING_SEG / TAU);       // normalised slice uv per (r, angle)
    // slight negative LOD bias keeps minified text rows crisp (anisotropic filtering handles the rest)
    float2 gx = float2(dr.x, da.x) * k * 0.8;
    float2 gy = float2(dr.y, da.y) * k * 0.8;
    float3 tex = atlas.sample(ring_sAtlas, txl / cellT, uint(ci), gradient2d(gx, gy)).rgb;
    // logical texel footprint -> LOD (panorama calm, close-up crisp)
    float tpp = max(pxR * RING_CW / (RING_R1 - RING_R0), pxT / r * RING_CH * RING_SEG / TAU);
    float lod = log2(max(tpp, 1.0));
    // minified glyph strokes average toward grey: lift them (gamma < 1) in the mid range so rows of
    // text still read as bright type, then relax again for the far panorama
    tex = pow(max(tex, float3(0.0)), float3(1.0 - uLift * smoothstep(0.6, 2.4, lod) + 0.6 * uLift * smoothstep(3.6, 5.4, lod)));

    float4 A = D[ci], B = D[RING_B + ci];
    float heat = min(A.x, 2.2), act = A.y, age = A.z, flash = A.w;
    float hov = B.x, sel = B.y;
    float code = B.w; float res = glmod(code, 4.0); int role = int(floor(code / 4.0 + 0.01));

    float yL = fy * RING_CH;
    float rowF = (yL - RING_TOP) / RING_PITCH;
    float rowN = floor(rowF);

    // world-space scan sweep (a read head passing over the turntable)
    float aw = a + U.ringRot;
    float behind = glmod(uSweep - aw, TAU);
    float trail = exp(-behind * 6.5) * (1.0 - smoothstep(5.9, TAU, behind));
    float headD = (glmod(aw - uSweep + PI, TAU) - PI) * r / pxT;

    // row glints: a line of text re-written now and then (more on active cards)
    float gseed = hash11(card * 13.17 + rowN * 7.31);
    float gph = uT * (0.35 + 0.25 * gseed) + gseed * 11.0;
    float gh = hash21(float2(card * 3.1 + rowN, floor(gph)));
    float glint = step(0.955 - 0.06 * act - 0.03 * heat, gh) * exp(-fract(gph) * 7.0) * step(0.0, rowF) * step(rowF, 15.0);

    // type-in reveal after a major re-render
    float rev = 1.0, cursor = 0.0, fresh = 0.0;
    if (age < 3.0) {
        float front = max(age, 0.0) * 26.0;
        float fr = floor(front);
        if (rowN < fr) { fresh = exp(-(front - rowN - 1.0) * 0.55); }
        else if (rowN > fr) { rev = rowF < 0.0 ? 1.0 : 0.1; }
        else {
            float cx = fract(front);
            rev = fx < cx ? 1.0 : 0.1;
            cursor = (1.0 - smoothstep(0.0, 0.03, abs(fx - cx - 0.012))) * step(0.12, fract(rowF)) * step(fract(rowF), 0.92);
            fresh = 1.0;
        }
    }

    // mip averaging dims thin glyph strokes; compensate so the band reads as bright text at every zoom,
    // but ease off again in the far panorama so the ring never turns into a grey blob
    float lodFade = 1.0 + 0.85 * smoothstep(0.6, 2.6, lod) - 0.45 * smoothstep(3.4, 5.4, lod);
    float gain = uGain * lodFade;
    gain *= 1.0 + 0.55 * act + 0.25 * heat + 0.4 * hov + 0.55 * sel;
    gain *= 1.0 + 0.55 * trail + 0.9 * glint + 0.9 * fresh;
    gain *= rev;

    float3 base = float3(0.013 + 0.005 * hash11(card * 1.37 + 0.3));
    base += float3(1.0, 0.94, 0.95) * 0.012 * heat + float3(0.012) * trail;
    // soft knee: active text rises toward ~1.2 (into bloom) without blowing out into blur
    // (hue-preserving: compress by the max channel so tinted chips stay tinted)
    float3 tc = tex * gain;
    float tm = max(tc.r, max(tc.g, tc.b));
    if (tm > 0.9) tc *= (0.9 + 0.38 * (tm - 0.9)) / tm;
    float3 c = base + tc;
    c += float3(1.25) * cursor;

    // card frame distances (world)
    float dT = min(fs, 1.0 - fs) * (TAU / RING_SEG) * r;
    float dR = min(r - RING_R0, RING_R1 - r);
    float ins = 0.0024;
    float ox = (dT - ins) / pxT, oy = (dR - ins) / pxR;
    float dpx = min(ox, oy);
    float outline = ring_lineAA(dpx, 1.2);
    float nearCorner = step(dT - ins, 0.013) * step(dR - ins, 0.013);
    float bracket = ring_lineAA(dpx - 0.5, 2.2) * nearCorner;
    float3 rc = D[RING_ROLE + clamp(role, 0, 4)].xyz;
    c += rc * outline * act * 0.34;
    c += float3(0.75) * outline * hov + float3(1.0) * bracket * hov;
    c += float3(1.05) * outline * sel + float3(1.45) * bracket * sel;

    // landing / outcome flash: light enters at the inner edge where the fiber plugs in
    float3 fcol = res > 1.5 ? float3(0.92, 0.65, 0.69) : (res > 0.5 && flash > 1.05 ? float3(0.66, 0.86, 0.75) : float3(1.0));
    c += fcol * flash * (0.65 * exp(-(r - RING_R0) / 0.010) + 0.05);

    // slab edge highlights + the sweep head line
    c += float3(0.24) * ring_lineAA((r - RING_R0) / pxR - 0.8, 1.0);
    c += float3(0.30) * ring_lineAA((RING_R1 - r) / pxR - 0.8, 1.0);
    c += float3(0.16) * ring_lineAA(headD, 1.1) * (1.0 - smoothstep(3.6, 5.0, lod));

    return float4(c, 1.0);
}

// ------------------------------------------------------------ slab: inner bevel (band edge R0 at z=0 down to RB at z=-HB,
// carries the paper numbers) + outer vertical wall (R1, z 0..-H). Opaque, lit by a world-fixed key light so a soft
// highlight sits still while the ring turns.
struct ring_WOut { float4 position [[position]]; float3 l; float side [[flat]]; };
vertex ring_WOut ring_wall_vs(uint vid [[vertex_id]], const device float4* P [[buffer(0)]], constant StageU& U [[buffer(1)]]) {
    float4 v = P[vid];
    ring_WOut o;
    o.l = v.xyz; o.side = v.w;
    o.position = gl2mtl(U.viewProj * float4(rot2(v.xy, U.ringRot), v.z, 1.0));
    return o;
}
fragment float4 ring_wall_fs(ring_WOut in [[stage_in]], constant StageU& U [[buffer(1)]], constant ring_U& R [[buffer(2)]],
                             constant float4* D [[buffer(3)]], texture2d<float> labels [[texture(1)]]) {
    float3 vL = in.l;
    float r, a; float2 dr, da;
    ring_polar(vL.xy, dfdx(vL.xy), dfdy(vL.xy), r, a, dr, da);
    float uH = R.b.x, uHB = R.b.y, uRB = R.b.z, uSweep = R.a.w;
    float pxR = max(length(dr), 1e-7);
    float pxT = max(length(da) * r, 1e-7);
    float zN = clamp(-vL.z / uH, 0.0, 1.0);
    float pz = max(fwidth(zN), 1e-5);
    float2 rh = rot2(vL.xy / r, U.ringRot);
    float3 wp = float3(rot2(vL.xy, U.ringRot), vL.z);
    float3 V = normalize(U.eye - wp);
    float3 Ld = normalize(float3(-0.38, 0.62, 0.69));
    float s = a / TAU * RING_SEG;
    float card = clamp(floor(s), 0.0, RING_SEG - 1.0);
    float fs = s - card;
    int ci = int(card);
    float4 A = D[ci], B = D[RING_B + ci];
    float heat = min(A.x, 2.2), act = A.y, hov = B.x, sel = B.y;
    float dsg = min(fs, 1.0 - fs) * (TAU / RING_SEG) * r / pxT;
    float aw = a + U.ringRot;
    float headPx = abs(glmod(aw - uSweep + PI, TAU) - PI) * r / pxT;
    float3 col;
    if (in.side < 0.0) {
        float bw = RING_R0 - uRB;
        float t = clamp((r - uRB) / bw, 0.0, 1.0);
        float3 n = normalize(float3(-(uHB / bw) * rh, 1.0));
        float dif = max(dot(n, Ld), 0.0);
        float spec = pow(max(dot(n, normalize(Ld + V)), 0.0), 48.0);
        float g = 0.035 + 0.12 * dif * dif + 0.42 * spec;
        // brushed concentric grain, faded out before it can alias
        float grain = hash11(floor(r * 6000.0)) - 0.5;
        g *= 1.0 + 0.35 * grain * (1.0 - smoothstep(0.25, 0.8, pxR * 6000.0));
        g *= mix(0.45, 1.0, smoothstep(0.0, 0.85, t));
        g *= 1.0 + 0.5 * hov + 0.9 * sel + 0.25 * heat;
        col = float3(g);
        float pt = max(pxR / bw, 1e-5);
        col += float3(0.30) * ring_lineAA((1.0 - t) / pt - 0.7, 1.2);          // lip under the band edge
        col *= 1.0 - 0.7 * ring_lineAA(t / pt - 0.6, 1.2);                    // dark crease at the bottom
        col *= 1.0 - 0.6 * ring_lineAA(dsg, 1.0);                             // engraved separators
        col += float3(0.22 + 0.3 * heat + 0.5 * sel) * ring_lineAA(dsg, 1.0) * smoothstep(0.7, 0.9, t);
        // the paper number, printed on the bevel, reading outward like the cards
        float LW = bw * 0.94;
        float tOff = (fs - 0.5) * (TAU / RING_SEG) * r;
        float2 luv = float2((r - uRB - bw * 0.03) / LW, 0.5 - tOff / LW);
        float2 lgx = float2(dr.x / LW, -da.x * r / LW), lgy = float2(dr.y / LW, -da.y * r / LW);
        float capPx = LW * 0.5 / pxT;
        float lab = ring_labelAt(labels, card, luv, lgx, lgy, 8.0, 32.0) * smoothstep(2.2, 4.5, capPx);
        float3 lc = mix(float3(1.0), D[RING_ROLE + clamp(int(floor(B.w / 4.0 + 0.01)), 0, 4)].xyz, 0.65 * act);
        col += lc * lab * (0.34 + 0.32 * heat + 0.6 * hov + 1.0 * sel + 0.4 * act);
        col += float3(0.30) * exp(-headPx * headPx / 30.0);
    } else {
        float3 n = float3(rh, 0.0);
        float dif = max(dot(n, Ld), 0.0);
        float spec = pow(max(dot(n, normalize(Ld + V)), 0.0), 36.0);
        float g = (0.03 + 0.10 * dif + 0.28 * spec) * mix(1.0, 0.35, zN);
        col = float3(g);
        col *= 1.0 - 0.45 * ring_lineAA((zN - 0.38) / pz, 1.0) - 0.3 * ring_lineAA((zN - 0.72) / pz, 1.0);
        col += float3(0.26) * ring_lineAA(zN / pz - 0.7, 1.2);
        col += float3(0.05) * ring_lineAA((1.0 - zN) / pz - 0.7, 1.0);
        col += float3(0.18 + 0.25 * heat) * ring_lineAA(dsg, 1.0) * (1.0 - smoothstep(0.25, 0.5, zN));
        float deg = a * 360.0 / TAU;
        float sp = (TAU / 360.0) * r / pxT;
        col += float3(0.03) * ring_lineAA(abs(fract(deg + 0.5) - 0.5) * (TAU / 360.0) * r / pxT, 1.0) * smoothstep(3.0, 6.0, sp) * (1.0 - zN);
    }
    return float4(col, 1.0);
}

// ------------------------------------------------------------ rails, rulers, labels, arcs, pips (additive light)
fragment float4 ring_rail_fs(ring_VOut in [[stage_in]], constant StageU& U [[buffer(1)]], constant ring_U& R [[buffer(2)]],
                             constant float4* D [[buffer(3)]], texture2d<float> labels [[texture(1)]]) {
    float2 vLocal = in.local;
    float r, a; float2 dr, da;
    ring_polar(vLocal, dfdx(vLocal), dfdy(vLocal), r, a, dr, da);
    float uT = R.a.x, uSweep = R.a.w;
    float pxR = max(length(dr), 1e-7);
    float pxT = max(length(da) * r, 1e-7);
    float s = a / TAU * RING_SEG;
    float card = clamp(floor(s), 0.0, RING_SEG - 1.0);
    float fs = s - card, fy = 1.0 - fs;
    int ci = int(card);
    float4 A = D[ci], B = D[RING_B + ci];
    float heat = min(A.x, 2.2), act = A.y, hov = B.x, sel = B.y;
    float boost = 1.0 + 0.55 * heat + 1.3 * hov + 2.0 * sel + 0.35 * act;
    float deg = a * 360.0 / TAU;
    float aw = a + U.ringRot;
    float behind = glmod(uSweep - aw, TAU);
    float headPx = abs(glmod(aw - uSweep + PI, TAU) - PI) * r / pxT;
    float sweep = exp(-headPx * headPx / 60.0) + 0.35 * exp(-behind * 7.0);
    float3 c = float3(0.0);

    if (r < RING_R0) {
        // ---------------- inner rail
        c += float3(0.56) * ring_lineAA((r - RING_R_IN) / pxR, 1.35 * max(1.0, U.dpr / 1.5)) * (0.75 + 0.25 * boost) * (1.0 + 1.1 * sweep);
        c += float3(0.09) * ring_lineAA((r - (RING_R_IN + 0.0172)) / pxR, 1.0);
        // ruler: 1° (fine) / 5° / 10° ticks growing outward from the rail
        float sp1 = (TAU / 360.0) * r / pxT;
        float di = floor(deg + 0.5);
        float is5 = step(glmod(di, 5.0), 0.5), is10 = step(glmod(di, 10.0), 0.5);
        float L = mix(mix(0.0060, 0.0098, is5), 0.0146, is10);
        float vis = mix(mix(smoothstep(2.4, 5.0, sp1), smoothstep(2.4, 5.0, sp1 * 5.0), is5), smoothstep(2.0, 4.0, sp1 * 10.0), is10);
        float tk = ring_lineAA(abs(deg - di) * (TAU / 360.0) * r / pxT, 1.0) * ring_rangeAA(r, RING_R_IN, RING_R_IN + L, pxR) * vis;
        c += float3(mix(mix(0.24, 0.36, is5), 0.50, is10)) * tk * (0.7 + 0.3 * boost);
        // short segment marks on the faint guide circle (cards continue toward the rail)
        float dsg = min(fs, 1.0 - fs) * (TAU / RING_SEG) * r / pxT;
        c += float3(0.20) * ring_lineAA(dsg, 1.0) * ring_rangeAA(r, RING_R_IN + 0.0150, RING_R_IN + 0.0205, pxR);
        // agent progress arcs just inside the rail
        float RA = RING_R_IN - 0.0050;
        float onArc = ring_lineAA((r - RA) / pxR, 1.7);
        float onHead = ring_lineAA((r - RA) / pxR, 3.4);
        if (onHead > 0.0) {
            for (int k = 0; k < 12; k++) {
                float4 ag = D[RING_AG + k];
                if (abs(ag.x - card) < 0.5) {
                    float3 rc = D[RING_ROLE + clamp(int(ag.z + 0.5), 0, 4)].xyz;
                    if (ag.w > 0.75) {
                        float on = 1.0 - smoothstep(ag.y - 0.004, ag.y + 0.004, fy);
                        c += rc * onArc * (0.10 + 1.05 * on);
                        float hd = abs(fy - ag.y) * (TAU / RING_SEG) * r / pxT;
                        c += rc * 1.7 * exp(-hd * hd / 6.0) * onHead;
                    } else {
                        float dash = step(0.5, fract(fy * 9.0 - uT * 2.5));
                        c += rc * onArc * 0.45 * dash * ag.y;
                    }
                }
            }
        }
        // the sweep head crosses the gap as a short bright stroke
        c += float3(0.32) * exp(-headPx * headPx / 3.0) * ring_rangeAA(r, RING_R_IN, R.b.z, pxR);
    } else {
        // ---------------- status pips: one tiny progress bar per paper, between band and rail
        float RP = 0.5 * (RING_R1 + RING_R_OUT);
        float pw = max(1.3, 0.0022 / pxR);
        float onP = ring_lineAA((r - RP) / pxR, pw);
        float res = glmod(B.w, 4.0);
        float3 pc = res > 1.5 ? float3(0.95, 0.66, 0.71) : (res > 0.5 ? float3(0.66, 0.88, 0.76) : float3(1.0));
        float prog = B.z;
        float inSeg = ring_rangeAA(fy, 0.08, 0.92, max(pxT / ((TAU / RING_SEG) * r), 1e-4));
        float bar = ring_rangeAA(fy, 0.08, 0.08 + 0.84 * prog, max(pxT / ((TAU / RING_SEG) * r), 1e-4));
        float blink = act > 0.05 ? 0.75 + 0.25 * sin(uT * 6.0 + card) : 1.0;
        c += float3(0.06) * onP * inSeg;
        c += pc * onP * bar * (0.30 + 0.34 * prog + 0.75 * act * blink + 0.7 * sel + 0.45 * hov);
        // outer rail
        c += float3(0.50) * ring_lineAA((r - RING_R_OUT) / pxR, 1.2 * max(1.0, U.dpr / 1.5)) * (1.0 + 0.9 * sweep) * (0.8 + 0.2 * boost);
        // vernier ruler: 0.25° / 1° / 5° / 10°
        float q = deg * 4.0;
        float qi = floor(q + 0.5);
        float sp = (TAU / 1440.0) * r / pxT;
        float i1 = step(glmod(qi, 4.0), 0.5), i5 = step(glmod(qi, 20.0), 0.5), i10 = step(glmod(qi, 40.0), 0.5);
        float lo = mix(mix(mix(0.0021, 0.0038, i1), 0.0048, i5), 0.0056, i10);
        float hi = mix(mix(mix(0.0021, 0.0046, i1), 0.0072, i5), 0.0098, i10);
        float vis = mix(mix(mix(smoothstep(2.4, 4.5, sp), smoothstep(2.4, 4.5, sp * 4.0), i1), smoothstep(2.2, 4.5, sp * 20.0), i5), smoothstep(2.0, 4.0, sp * 40.0), i10);
        float tk = ring_lineAA(abs(q - qi) * (TAU / 1440.0) * r / pxT, 1.0) * ring_rangeAA(r, RING_R_OUT - lo, RING_R_OUT + hi, pxR) * vis;
        c += float3(mix(mix(mix(0.20, 0.32, i1), 0.42, i5), 0.56, i10)) * tk * (0.8 + 0.2 * boost);
        // degree labels every 10°, set along the circle just outside the ruler
        float d10 = floor(deg / 10.0 + 0.5);
        float tO = (deg - d10 * 10.0) * (TAU / 360.0) * r;
        float DH = 0.0092, DWd = DH * 1.5, DR0 = RING_R_OUT + 0.0102;
        float2 duv = float2(0.5 - tO / DWd, (DR0 + DH - r) / DH);
        float2 dgx = float2(-da.x * r / DWd, -dr.x / DH), dgy = float2(-da.y * r / DWd, -dr.y / DH);
        float dcap = DH * 0.5 / max(pxR, 1e-7);
        c += float3(0.42) * ring_labelAt(labels, 64.0 + glmod(d10, 36.0), duv, dgx, dgy, 0.0, 48.0) * smoothstep(2.6, 4.5, dcap);
    }
    return float4(c, max(c.r, max(c.g, c.b)));
}
