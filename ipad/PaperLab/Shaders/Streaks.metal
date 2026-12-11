// =====================================================================
// ARGUS — stage module 'streaks' shaders (port of js/stage/streaks.js)
// The radial fiber-optic light field outside the turntable.
//   wash    one annulus strip: per-angle volumetric light, glowing slit, VALIDATE refresh beam
//   haze    768 very wide, very faint gaussian streaks (LAYER 1)
//   fibers  152 hairline fibers with slow packets (LAYER 2)
//   main    7168 thin streaks: heads, barcode dashes, packets, dash train (LAYER 0; TRAIL = long-exposure feed)
// All additive, instanced quads built in the vertex shader. Per-frame data:
//   spec  [[buffer(3)]] 256 x float4: r smoothed spectrum (ring-local) g profile b heat a live spectrum
//   paper [[buffer(4)]] 4 rows x 64 float4 (row-major, index row * 64 + p):
//         row0 landT, outcomeT, outcomeKind, highlight · row1 tint.rgb, tint amount
//         row2 dispatchT, travel, completeT, heat · row3 throughput v, refresh-beam pass time, progress, landing gain
// (the web build's uSpec 256x1 / uPaper 64x4 RGBA32F textures, read with texelFetch -> plain indexing here)
// =====================================================================
#include "StageCommon.h"

struct streaks_U {
    float simT;      // uSimT (PL.sim.t)
    float r0;        // uR0 = R_STREAK0
    float r1;        // uR1 = R_STREAK1
    float gain;      // uGain
    float vh;        // uVh (camera view height)
    float n;         // uN (instances of this layer drawn)
    float camDist;   // uCamDist
    float pad;
    float4 mixv;     // uMix: main layer component gains (body, heads, packets, dash train)
    float4 scan;     // uScan: x beam strength (0 off), y beam world angle, z progress
};

struct streaks_Inst {
    float4 i0;       // angle (ring-local), start offset, length factor, width (css px; haze: world)
    float4 i1;       // brightness, kind (1 primary), hue jitter, seed
    float4 i2;       // main/haze: local angular density relative to the mean, sector, sector-local position, -
};

inline float streaks_sq(float x) { return x * x; }   // pow(x, 2.0) of the web shaders (x may be negative)

// ------------------------------------------------------------ COMMON
inline float4 streaks_specAt(float aL, constant float4* spec) {
    float x = aL * (256.0 / TAU) - 0.5;
    float i0 = floor(x); float f = x - i0;
    int a = clamp(int(glmod(i0, 256.0)), 0, 255); int b = clamp(int(glmod(i0 + 1.0, 256.0)), 0, 255);
    return mix(spec[a], spec[b], f);
}
inline float4 streaks_paperRow(int p, int row, constant float4* paper) { return paper[row * 64 + (p + 64) % 64]; }
inline float streaks_burstEnv(float age) { return age < 0.0 ? 0.0 : (1.0 - exp(-age * 22.0)) * exp(-age * 1.05); }
inline float streaks_flick(float age) { return (age < 0.0 || age > 2.6) ? 0.0 : exp(-age * 1.55) * (0.62 + 0.38 * cos(age * 29.0)); }
/* wedge length (fraction of the field) for a paper throughput v: a cold paper still reaches ~45%, hot ones the field end
   (keep in sync with LEN_K in Streaks.swift) */
inline float streaks_lenK(float v) { return 0.34 + 0.66 * pow(clamp(v, 0.0, 1.4), 0.8); }
/* VALIDATE refresh: the wedge collapses as the beam passes, then regrows to its new length */
inline float streaks_scanLen(float age) { return (age < 0.0 || age > 1.0) ? 1.0 : 0.05 + 0.95 * smoothstep(0.0, 0.95, age); }
inline float streaks_scanFlash(float age) { return (age < 0.0 || age > 2.0) ? 0.0 : smoothstep(0.0, 0.15, age) * exp(-age * 2.4); }

/* sector interaction for ring-local angle aL. bw = neighbour blend width (sector units; 0 = own sector only).
   Bursts, shocks and dispatch charge stay (mostly) one sector wide. */
struct streaks_Sector { float burst; float front; float shock; float hl; float4 outc; float4 tint; float charge; float v; float scan; float sflash; };
inline streaks_Sector streaks_sectorAt(float aL, float bw, float uSimT, float uR0, float uR1, constant float4* paper) {
    streaks_Sector s; s.burst = 0.0; s.front = 99.0; s.shock = 0.0; s.hl = 0.0; s.outc = float4(0.0); s.tint = float4(0.0); s.charge = 0.0;
    s.v = 0.0; s.scan = 0.0; s.sflash = 0.0;
    float x = fract(aL / TAU) * 64.0;
    int p = int(floor(x)); float f = fract(x);
    float wsum = 0.0;
    for (int k = -1; k <= 1; k++) {
        float w = k == 0 ? 1.0 : (bw <= 0.0 ? 0.0 : (k < 0 ? 1.0 - smoothstep(0.0, bw, f) : 1.0 - smoothstep(0.0, bw, 1.0 - f)));
        if (w <= 0.0) continue;
        float own = k == 0 ? 1.0 : 0.35;
        int q = p + k;
        float4 r0 = streaks_paperRow(q, 0, paper), r1 = streaks_paperRow(q, 1, paper), r2 = streaks_paperRow(q, 2, paper), r3 = streaks_paperRow(q, 3, paper);
        float age = uSimT - r0.x;
        float g = r3.w;                  // landing gain (plug kind / visibility, see 'plug')
        s.burst = max(s.burst, w * own * (g * streaks_burstEnv(age) + 0.35 * streaks_burstEnv((uSimT - r2.z) * 1.6)));
        float dc = f - float(k) - 0.5;   // distance (in sectors) to this paper's centre: the shock is centre-weighted
        float sa = (age < 0.0 || age > 1.9) ? 0.0 : g * own * exp(-dc * dc / 0.16) * smoothstep(0.0, 0.2, age) * (1.0 - smoothstep(0.95, 1.9, age));
        if (sa > s.shock) { s.shock = sa; s.front = (uR1 - uR0 + 0.25) * (1.0 - pow(1.0 - clamp(age / 1.55, 0.0, 1.0), 2.1)); }
        s.hl = max(s.hl, w * r0.w);
        float fo = w * streaks_flick(uSimT - r0.y);
        if (fo > s.outc.a) { s.outc = float4(r0.z > 0.5 ? float3(0.913, 0.647, 0.690) : float3(0.663, 0.859, 0.753), fo); }
        s.tint += float4(r1.rgb, r1.a) * w;
        s.v += r3.x * w;
        float sg = uSimT - r3.y;
        s.scan += streaks_scanLen(sg) * w;
        s.sflash = max(s.sflash, w * streaks_scanFlash(sg));
        wsum += w;
        // dispatch in flight toward this paper: the sector charges up until the fiber lands
        float da = uSimT - r2.x;
        if (da >= 0.0 && da < r2.y + 0.05) s.charge = max(s.charge, w * own * smoothstep(0.0, r2.y, da));
    }
    float iw = 1.0 / max(wsum, 1e-3);
    s.tint *= iw; s.v *= iw; s.scan *= iw;
    return s;
}

// ------------------------------------------------------------ instanced streak vertex shader (all 3 layers)
struct streaks_VOut {
    float4 position [[position]];
    // per-pixel: distance along the streak and the signed edge; everything else is constant per instance
    // ([[flat]]: no interpolation, half the varying traffic on Apple GPUs)
    float2 dl;                 // vDL: distance from start (world), body length
    float edge;                // vEdge
    float halfW [[flat]];      // vHalf
    float cov [[flat]];        // vCov
    float soft [[flat]];       // vSoft
    float4 col [[flat]];       // vCol: tint rgb, body intensity
    float4 head [[flat]];      // vHead: head len, head offset, head intensity, seed
    float4 pk [[flat]];        // vPk: packet speed, packet prob, packet intensity, tail length
    float4 dash2 [[flat]];     // vDash2: second dash len, gap, amount, cell size
    float4 shock [[flat]];     // vShock: front, amp, width, burst body
    float3 hot [[flat]];       // vHot: head colour (whiter than the body)
};

template <int LAYER>
inline streaks_VOut streaks_vert(uint vid, uint iid, const device streaks_Inst* inst, constant StageU& U, constant streaks_U& S,
                                 constant float4* spec, constant float4* paper) {
    const float uSimT = S.simT, uR0 = S.r0, uR1 = S.r1, uGain = S.gain, uVh = S.vh, uN = S.n, uCamDist = S.camDist;
    const float2 uRes = U.res; const float uDpr = U.dpr;
    float2 aCorner = float2(float(vid >> 1), (vid & 1u) ? 1.0 : -1.0);   // x 0..1 along, y -1/1 across
    streaks_Inst I = inst[iid];
    float4 aI0 = I.i0, aI1 = I.i1, aI2 = I.i2;
    streaks_VOut o;
    float aL = aI0.x, rOff = aI0.y, lenF = aI0.z, wIn = aI0.w;
    float bright = aI1.x, kind = aI1.y, hueJ = aI1.z, seed = aI1.w;
    float4 Sp = streaks_specAt(aL, spec);
    streaks_Sector sec = streaks_sectorAt(aL, LAYER == 1 ? 0.18 : 0.0, uSimT, uR0, uR1, paper);
    float v = sec.v;
    float sp = clamp(Sp.r * 1.45, 0.0, 1.8);                        // per-bin value: only a +-8% texture on the wedge
    float sf = clamp(mix(v, Sp.a * 1.45, 0.3), 0.0, 1.8);           // brightness: the paper's throughput + a little live flicker
    float sb = sf / (1.0 + 0.3 * sf) * 1.3;                         // saturating response (hot sectors glow, never clip)
    float heat = Sp.b;
    float hs = heat / (0.6 + heat);                                 // saturating recent-activity (a land adds +1 heat)
    float burst = sec.burst;
    float rS = uR0 + rOff;
    float Lm = uR1 - rS;
    float breathe = 0.97 + 0.03 * sin(uSimT * (0.35 + 1.1 * seed) + seed * 53.0);
    float L;
    if (LAYER == 2) L = Lm * lenF;
    else L = Lm * streaks_lenK(v) * lenF * (1.0 + 0.16 * clamp(sp - v, -0.5, 0.5)) * breathe;
    L *= (1.0 + 0.08 * burst + 0.06 * sec.hl + 0.05 * sec.charge) * sec.scan;
    L = clamp(L, 0.004, Lm + 0.3);
    float tail = 0.0, span = L, hlen = 0.0, hoff = 0.0;
    if (LAYER == 0) {
        tail = (0.10 + 0.22 * fract(seed * 7.31)) * (1.0 - 0.75 * smoothstep(2.4, 6.2, uVh));
        // head geometry (needed for the quad extent: detached heads sit beyond the tip)
        hlen = (0.012 + 0.055 * fract(seed * 41.7) * fract(seed * 13.9)) * (0.7 + 0.6 * min(sf, 1.2));
        float detached = step(0.72, fract(seed * 5.13));
        hoff = detached * (hlen + 0.006 + 0.05 * fract(seed * 77.7));
        span = L + max(tail, hoff + 0.01);
    }
    float front = sec.front;
    if (LAYER == 0) front *= 0.8 + 0.34 * fract(seed * 53.13);   // packets race at slightly different speeds: ragged front
    if (sec.shock > 0.01) span = max(span, front + 0.14);

    float a = aL + U.ringRot;
    float2 dir = float2(cos(a), sin(a));
    float4 c0 = U.viewProj * float4(dir * rS, 0.0, 1.0);
    float4 c1 = U.viewProj * float4(dir * (rS + span), 0.0, 1.0);
    float w0 = max(c0.w, 1e-4), w1 = max(c1.w, 1e-4);
    float2 s0 = c0.xy / w0 * 0.5 * uRes, s1 = c1.xy / w1 * 0.5 * uRes;
    float2 sd = s1 - s0; float lenPx = length(sd);
    sd = lenPx > 1e-5 ? sd / lenPx : float2(1.0, 0.0);
    float2 nrm = float2(-sd.y, sd.x);
    float pxPerW = lenPx / span;                       // device px per world unit (radial)
    float rHere = rS + aCorner.x * span;
    // density compensation: how far apart (device px) neighbouring streaks of this tier are here
    float nEff = LAYER == 0 ? (kind > 0.5 ? uN * 0.3 : uN * 0.7) : uN;
    float spacing = LAYER == 0 ? TAU * rHere / nEff * pxPerW / pow(max(aI2.x, 0.2), 0.8) : TAU * rHere / nEff * pxPerW;
    float zoomOut = smoothstep(2.4, 6.2, uVh);
    // depth cue: nearer than the camera target -> wider and softer per pixel, farther -> thinner and dimmer
    float dk = uCamDist / max(length(U.eye - float3(dir * rHere, 0.0)), 1e-3);
    float wS = clamp(pow(dk, 1.15), 0.6, 2.2);
    float dI = min(1.0, pow(dk, 0.6)) * rsqrt(wS);

    float comp;
    if (LAYER == 1) {
        float wpx = clamp(wIn * pxPerW / uDpr, 6.0, 24.0) * uDpr;
        comp = clamp(spacing / (wpx * 0.45), 0.06, 1.0);
        o.halfW = wpx * 0.5; o.cov = 1.0; o.soft = 1.0;
        dI = 1.0;
    } else {
        float wpx = wIn * uDpr * mix(1.0, 0.85, zoomOut) * wS;
        comp = clamp(spacing / (2.6 * uDpr), 0.03, 1.0);
        float drawW = max(wpx, 1.0);
        o.soft = 1.0 + 1.4 * smoothstep(1.12, 1.7, dk);   // near lines: a wider falloff (pseudo depth of field)
        o.halfW = drawW * 0.5 + o.soft * 0.5 + 0.5; o.cov = min(wpx, 1.0);
    }

    float4 c = aCorner.x < 0.5 ? c0 : c1;
    c.xy += nrm * aCorner.y * o.halfW / (0.5 * uRes) * c.w;
    o.position = gl2mtl(c);
    o.edge = aCorner.y;
    o.dl = float2(aCorner.x * span, L);

    // colour: per-paper tint (stage / result / hue), per-streak jitter, outcome flicker, refresh flash
    float3 tcol = sec.tint.rgb;
    float tam = sec.tint.a * (0.55 + 0.9 * hueJ);
    if (LAYER == 1) tam = min(1.0, tam * 1.6 + 0.06);
    tam = min(1.0, tam * (1.0 + 1.2 * sec.sflash));
    float3 col = mix(float3(1.0), tcol, clamp(tam, 0.0, 1.0));
    col = mix(col, sec.outc.rgb * 1.25, sec.outc.a * 0.85);
    float lumBoost = 1.0 + 0.15 * sec.outc.a;   // the outcome reads through its colour, not a brightness jump
    o.hot = mix(col, float3(1.0), 0.55);

    float hl = sec.hl;
    float gain = uGain * lumBoost * dI;
    if (LAYER == 0) {
        // hot papers read through length, more heads and packets — the body's own gain is kept shallow so a
        // busy wedge stays a field of separate lines (hottest wedge ~1.5x the median, not a white slab)
        float body = bright * (0.29 + 0.27 * pow(sb, 1.1)) * (1.0 + 0.12 * hs);
        // interaction boosts are budgeted by comp: they shrink where lines are already dense on screen
        body *= 1.0 + comp * (0.3 * hl + 0.3 * sec.charge + 0.35 * sec.sflash);
        // close-up LOD: the dense fill tier recedes so the primary comb reads crisp, with black between lines
        if (kind < 0.5) body *= mix(1.0, 0.38, smoothstep(0.7, 1.7, spacing / uDpr));
        o.col = float4(col, body * comp * gain);
        float bodyBurst = o.col.a * 0.08 * burst;  // a little light released behind the dash train
        // heads: bright dash at the tip — more of them where the paper is hot, landing or being refreshed
        float headP = 0.08 + 0.42 * smoothstep(0.35, 1.3, sf) + 0.34 * hs + 0.45 * burst + 0.25 * hl + 0.6 * sec.sflash;
        float hh = fract(seed * 917.31);
        float headAmt = smoothstep(hh - 0.08, hh + 0.08, headP) * (kind > 0.5 ? 1.0 : 0.55);
        float compH = clamp(comp * 1.6, 0.05, 1.0);
        o.head = float4(hlen, hoff, headAmt * (0.75 + 0.75 * fract(seed * 3.77)) * (0.55 + 0.6 * sb) * (1.0 + 0.5 * burst + 0.4 * sec.sflash) * compH * gain, seed);
        // second dash of the "barcode" (behind the head)
        float has2 = step(0.62, fract(seed * 19.3)) * headAmt;
        o.dash2 = float4(hlen * (0.4 + 0.9 * fract(seed * 23.1)), 0.006 + 0.03 * fract(seed * 29.7), has2, 0.07 + 0.08 * fract(seed * 31.7));
        // packets drifting outward along the streak and past its tip
        float pr = clamp(0.008 + 0.06 * pow(sf, 3.0) + 0.14 * hs + 0.3 * burst + 0.2 * sec.charge, 0.0, 0.36) * (kind > 0.5 ? 1.0 : 0.25);
        float spd = 0.02 + 0.10 * fract(seed * 61.3) * fract(seed * 61.3) + step(0.93, fract(seed * 97.1)) * 0.28;
        o.pk = float4(spd, pr, (0.5 + 0.45 * fract(seed * 11.1)) * compH * gain * (1.0 + 0.35 * burst), tail);
        o.shock = float4(front, sec.shock * gain * clamp(comp * 1.3, 0.1, 1.0), 0.035, bodyBurst);
    } else if (LAYER == 1) {
        float haze = bright * pow(sb, 1.5) * (1.0 + 0.3 * burst + 0.3 * hl + 0.2 * sec.charge);
        o.col = float4(col, min(haze * comp * gain * 0.03, 0.02));
        o.head = float4(0.0, 0.0, 0.0, seed);
        o.pk = float4(0.0); o.dash2 = float4(0.0);
        o.shock = float4(0.0);   // no shock in the haze: wide quads + bloom turned it into a round blob
    } else {
        float fb = bright * (0.35 + 0.65 * sb) * (1.0 + comp * (1.2 * burst + 0.8 * hl));
        o.col = float4(col, fb * clamp(comp * 3.0, 0.1, 1.0) * gain * 0.11);
        o.head = float4(0.0, 0.0, 0.0, seed);
        float spd = 0.05 + 0.16 * fract(seed * 61.3);
        o.pk = float4(spd, 0.0, bright * clamp(comp * 4.0, 0.15, 1.0) * gain * 1.1, 0.0);
        o.dash2 = float4(0.0);
        o.shock = float4(front, sec.shock * 0.4 * gain, 0.06, burst);
    }
    return o;
}

#define STREAKS_VS_ARGS uint vid [[vertex_id]], uint iid [[instance_id]], const device streaks_Inst* inst [[buffer(0)]], \
    constant StageU& U [[buffer(1)]], constant streaks_U& S [[buffer(2)]], constant float4* spec [[buffer(3)]], constant float4* paper [[buffer(4)]]
vertex streaks_VOut streaks_main_vs(STREAKS_VS_ARGS) { return streaks_vert<0>(vid, iid, inst, U, S, spec, paper); }
vertex streaks_VOut streaks_haze_vs(STREAKS_VS_ARGS) { return streaks_vert<1>(vid, iid, inst, U, S, spec, paper); }
vertex streaks_VOut streaks_fiber_vs(STREAKS_VS_ARGS) { return streaks_vert<2>(vid, iid, inst, U, S, spec, paper); }

// ------------------------------------------------------------ fragment (LAYER, TRAIL)
inline float streaks_box(float x, float a, float b, float aa) { return clamp((x - a) / aa + 0.5, 0.0, 1.0) * clamp((b - x) / aa + 0.5, 0.0, 1.0); }
inline float streaks_vnoise(float x, float s) { float i = floor(x), f = fract(x); f = f * f * (3.0 - 2.0 * f); return mix(hash11(i + s), hash11(i + 1.0 + s), f); }

template <int LAYER, int TRAIL>
inline float4 streaks_frag(streaks_VOut in, constant streaks_U& S) {
    const float uSimT = S.simT; const float4 uMix = S.mixv;
    float d = in.dl.x, L = in.dl.y;
    float aa = max(fwidth(d), 1e-5) * 0.9;
    float seed = in.head.w;
    float u = d / L;
    if (LAYER == 1) {
        // haze: gaussian across, long soft decay along
        float cs = exp(-in.edge * in.edge * 3.2);
        float along = smoothstep(0.0, 0.02, d) * exp(-u * 1.7) * (1.0 - smoothstep(0.55, 1.0, u));
        float I = in.col.a * along;
        if (I * cs <= 0.0004) return float4(0.0);
        return float4(in.col.rgb * I * cs, I * cs);
    }
    float dpx = abs(in.edge) * in.halfW;
    float cs = clamp((in.halfW - 0.5 - dpx) / in.soft, 0.0, 1.0) * in.cov;
    if (cs <= 0.0) return float4(0.0);
    float3 rgb; float A;
    if (LAYER == 2) {
        // long faint fiber: fades in and out, one slow packet travelling outward
        float body = streaks_box(d, 0.0, L, aa) * smoothstep(0.0, 0.18, u) * (1.0 - smoothstep(0.55, 1.0, u));
        body *= 0.7 + 0.3 * streaks_vnoise(d * 9.0, seed * 97.0);
        float cyc = 1.25;
        float ppos = fract(uSimT * in.pk.x / (L * cyc) + seed) * L * cyc - 0.1 * L;
        float pk = streaks_box(d, ppos - 0.03, ppos, aa) * smoothstep(0.0, 0.2, u) * (1.0 - smoothstep(0.8, 1.0, u));
        float sh = in.shock.y * exp(-streaks_sq((d - in.shock.x) / in.shock.z));
        float I = in.col.a * body;
        rgb = in.col.rgb * I + in.hot * (in.pk.z * pk + sh * 0.6);
        A = I + in.pk.z * pk + sh * 0.6;
    } else {
        // ---- main streak
        // body: brightest near the rail, unevenly lit along its length (fiber grain)
        float body = streaks_box(d, 0.0, L, aa) * (0.84 - 0.3 * clamp(u, 0.0, 1.0) + 0.22 * exp(-d / 0.014));
        body *= 0.72 + 0.28 * streaks_vnoise(d * 22.0, seed * 131.0);
        body *= smoothstep(0.0, 0.006, d) * 0.85 + 0.15;
        // head: bright segment at (or just beyond) the tip
        float hs = L - in.head.x + in.head.y;
        float head = streaks_box(d, hs, hs + in.head.x, aa);
        // barcode: second dash behind the head
        float e2 = hs - in.dash2.y;
        float dash2 = in.dash2.z * streaks_box(d, e2 - in.dash2.x, e2, aa);
        // packets: a cell lattice scrolling outward, each cell may carry one dash
        float cell = in.dash2.w > 0.0 ? in.dash2.w : 0.1;
        float x = (d - glmod(uSimT * in.pk.x, cell * 512.0)) / cell;
        float ci = floor(x); float fx = (x - ci) * cell;
        float cm = glmod(ci, 512.0);
        float h1 = hash11(cm * 1.37 + seed * 917.0);
        float dl = (0.10 + 0.38 * hash11(cm * 2.11 + seed * 433.0)) * cell;
        float off = hash11(cm * 3.07 + seed * 211.0) * (cell - dl);
        float pk = step(h1, in.pk.y) * streaks_box(fx, off, off + dl, aa);
        float tailEnd = 1.0 + in.pk.w / L;
        pk *= smoothstep(0.18, 0.6, u) * (1.0 - smoothstep(1.0, tailEnd, u));
        pk *= 0.6 + 0.4 * hash11(cm * 5.3 + seed * 37.0);
        // dash train after a landing: a band of hot dashes racing outward through this sector
        float sw = in.shock.z + 0.05 * clamp(in.shock.x, 0.0, 1.5);
        float shEnv = exp(-streaks_sq((d - in.shock.x) / sw));
        float shDash = (0.25 + 0.75 * step(0.5, hash11(floor(d * 34.0 + seed * 3.0) + seed * 71.0))) * (0.3 + 0.7 * step(0.4, fract(seed * 43.7)));
        float sh = in.shock.y * shEnv * shDash;
        float wake = 1.0 - smoothstep(in.shock.x - 0.05, in.shock.x + 0.01, d);
        float I, Hh;
        if (TRAIL) {
            // long-exposure feed: only the moving marks (heads, packets, the dash train). (gl.js normalises the buffer so a
            // still mark converges to what is drawn: static heads only get a soft half-res echo, moving packets and the
            // dash train smear into long-exposure streaks)
            I = 0.0;
            Hh = 0.25 * in.head.z * (head + 0.8 * dash2) + 0.75 * in.pk.z * pk;
            sh *= 0.6;
        } else {
            I = (in.col.a * body + in.shock.w * body * wake) * uMix.x;
            Hh = in.head.z * (head + 0.8 * dash2) * uMix.y + in.pk.z * pk * uMix.z;
            sh *= uMix.w;
        }
        rgb = in.col.rgb * I + in.hot * (Hh + sh * 0.85);
        A = I + Hh + sh * 0.85;
    }
    if (A <= 0.0004) return float4(0.0);
    return float4(rgb * cs, A * cs);
}

fragment float4 streaks_main_fs(streaks_VOut in [[stage_in]], constant streaks_U& S [[buffer(2)]]) { return streaks_frag<0, 0>(in, S); }
fragment float4 streaks_trail_fs(streaks_VOut in [[stage_in]], constant streaks_U& S [[buffer(2)]]) { return streaks_frag<0, 1>(in, S); }
fragment float4 streaks_haze_fs(streaks_VOut in [[stage_in]], constant streaks_U& S [[buffer(2)]]) { return streaks_frag<1, 0>(in, S); }
fragment float4 streaks_fiber_fs(streaks_VOut in [[stage_in]], constant streaks_U& S [[buffer(2)]]) { return streaks_frag<2, 0>(in, S); }

// ------------------------------------------------------------ wash: one annulus, per-angle light
struct streaks_WOut {
    float4 position [[position]];
    float a;   // vA: ring-local angle
    float r;   // vR: world radius
};
/* triangle strip of (WASH_SEG + 1) * 2 vertices: aPos = (i / WASH_SEG * TAU, 0 inner / 1 outer) */
vertex streaks_WOut streaks_wash_vs(uint vid [[vertex_id]], constant StageU& U [[buffer(1)]], constant streaks_U& S [[buffer(2)]]) {
    float2 aPos = float2(float(vid >> 1) / 1024.0 * TAU, float(vid & 1u));
    float r = mix(S.r0 - 0.012, S.r1 + 0.15, aPos.y);
    float a = aPos.x + U.ringRot;
    streaks_WOut o;
    o.a = aPos.x; o.r = r;
    o.position = gl2mtl(U.viewProj * float4(cos(a) * r, sin(a) * r, 0.0, 1.0));
    return o;
}
fragment float4 streaks_wash_fs(streaks_WOut in [[stage_in]], constant StageU& U [[buffer(1)]], constant streaks_U& S [[buffer(2)]],
                                constant float4* spec [[buffer(3)]], constant float4* paper [[buffer(4)]]) {
    const float uR0 = S.r0, uR1 = S.r1, uRingRot = U.ringRot; const float4 uScan = S.scan;
    float vA = in.a, vR = in.r;
    streaks_Sector sec = streaks_sectorAt(vA, 0.12, S.simT, uR0, uR1, paper);
    float sp = clamp(sec.v, 0.0, 1.8);
    float sb = sp / (1.0 + 0.3 * sp) * 1.3;
    float dr = vR - uR0;
    float L = (uR1 - uR0) * streaks_lenK(sec.v) * sec.scan * (1.0 + 0.08 * sec.burst);
    float inside = smoothstep(-0.01, 0.0, dr);
    float x = vA * (64.0 / TAU);
    float e = abs(fract(x + 0.5) - 0.5);                  // distance to nearest sector edge (sector units)
    float gut = mix(0.5, 1.0, smoothstep(0.02, 0.09, e)); // the wedges' dark gutters carry into the glow
    float ht = streaks_specAt(vA, spec).b;
    float k = 1.0 + 0.1 * sec.burst + 0.4 * sec.hl + 0.25 * sec.charge + 0.2 * ht / (0.6 + ht) + 0.8 * sec.sflash;
    // long-exposure milk: present in every wedge (cold ones too), only gently stronger where the paper is hot
    float glow = (0.15 + 0.85 * pow(sb, 1.3)) * exp(-max(dr, 0.0) / max(0.03, 0.6 * L)) * (1.0 - smoothstep(0.85 * L, 1.25 * L, dr)) * 0.05 * gut;
    float rim = sb * exp(-max(dr, 0.0) / 0.016) * 0.045;
    float sh = sec.shock * exp(-streaks_sq((dr - sec.front) / 0.12)) * 0.012;
    float3 col = mix(float3(1.0), sec.tint.rgb, clamp(sec.tint.a * 1.8 + 0.05, 0.0, 1.0));
    col = mix(col, sec.outc.rgb * 1.2, sec.outc.a * 0.85);
    // selected / hovered paper: dashed hairlines on the sector's two radial edges + a faint veil
    float epx = e / max(fwidth(x), 1e-5);
    float hair = (1.0 - smoothstep(0.35, 1.25, epx)) * step(0.42, fract(dr * 22.0)) * exp(-max(dr, 0.0) / 0.9);
    float hlI = sec.hl * (0.38 * hair + 0.02 * exp(-max(dr, 0.0) / 0.7)) * smoothstep(0.0, 0.01, dr);
    // VALIDATE refresh beam: a hairline radius sweeping the ring + the faint light it leaves behind
    float bI = 0.0;
    if (uScan.x > 0.001) {
        float aw = vA + uRingRot;
        float sd = glmod(aw - uScan.y + PI, TAU) - PI;          // signed angle to the beam (rad)
        float bpx = abs(sd) / max(fwidth(vA), 1e-6);
        float behind = glmod(aw - uScan.y, TAU);                // swept side (the beam turns clockwise)
        float rf = smoothstep(0.0, 0.04, dr) * (1.0 - smoothstep(uR1 - uR0 - 0.25, uR1 - uR0 + 0.15, dr));
        float along = 1.0 - 0.6 * smoothstep(0.0, uR1 - uR0, dr);   // the write head is brightest at the rail
        bI = uScan.x * rf * (0.55 * along * exp(-bpx * bpx / 1.4) + 0.04 * exp(-bpx / 9.0) + 0.045 * exp(-behind * 6.0) * step(behind, 3.0));
    }
    float I = ((glow + rim) * k + sh) * inside * S.gain;
    if (I + hlI + bI <= 0.0003) return float4(0.0);
    return float4(col * I + float3(hlI + bI), I + hlI + bI);
}
