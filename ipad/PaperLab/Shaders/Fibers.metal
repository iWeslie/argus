// =====================================================================
// ARGUS — stage module 'fibers' shaders (port of the GLSL in js/stage/fibers.js)
//   fibers_fiber_vs/fs  one instanced triangle strip per fiber (bundle Bezier evaluated on the GPU)
//   fibers_arc_vs/fs    rail arcs (plug bars, outcome bars, ripples, sockets)
//   fibers_spr_vs/fs    sprites (sparks, rail glows, node flares, pings)
// Buffers: 0 = instance records (packed floats, see the structs), 1 = StageU, 2 = fibers_U.
// The static per-vertex attributes of the web build (aUV / aV / aQ) are derived from vertex_id.
// =====================================================================
#include "StageCommon.h"

#define fibers_SEGS 96          // curve subdivisions per fiber (fibers.js SEGS)
#define fibers_ARCN 28          // arc strip subdivisions

/// one fiber instance = 40 floats (fibers.js IF), same order as writeFiber()
struct fibers_Inst {
    float4 a;      // P0.xyz, P1.x
    float4 b;      // P1.yz, P2.xy
    float4 c;      // P2.z, P3.xyz
    float4 T;      // birth, travel, lag (fraction), tail (path units)
    float4 O;      // lateral offset at source / mid / rail, z spread at source
    float4 W;      // wobble amp, freq, phase, ring attach time
    float4 L;      // width px, gain, kind, agent
    float4 C;      // tint rgb, end time (tethers)
    float4 X;      // fiber pitch (world), packet flow sign, residual gain, head gain
    float4 Y;      // paper, glint seed, glint gain, source/mid ribbon width ratio
};
struct fibers_ArcInst {
    float4 A0;     // ring-local angle, half span (rad), radius, thickness px
    float4 A1;     // birth, kind, gain, life
    float4 A2;     // rgb, unused
};
struct fibers_SprInst {
    float4 S0;     // rail: ring-local angle, angular vel, decel k, radius | free: x, y, z, -
    float4 S1;     // radial drift, birth, life, size px
    float4 S2;     // gain, world size, kind, -
    float4 S3;     // rgb, -
};
/// module uniforms (Swift: 32 floats)
struct fibers_U {
    float clock;           // PL.sim.t
    float ringSpeed;
    float sel;             // PL.stage.selected (-1 = none)
    float hov;             // PL.stage.hover (-1 = none)
    float trail;           // 1 = long-exposure pass (gl.js drawTrail): heads / packets only
    float trailGain;
    float pad0, pad1;
    float agentPhase[12];
    float agentAct[12];
};

// ------------------------------------------------------------------ fibers
struct fibers_FiberOut {
    float4 position [[position]];
    float vP;
    float vEdge;
    float vHalf;
    float vCov;
    float vLod;
    float4 vA [[flat]];
    float4 vB [[flat]];
    float4 vD [[flat]];
    float3 vCol [[flat]];
    float3 vG [[flat]];
};
struct fibers_Curve { float3 P0, P1, P2, P3; float4 O, W; float wr; };

inline float3 fibers_bez(thread const fibers_Curve& c, float u) { float v = 1.0 - u; return v * v * v * c.P0 + 3.0 * v * v * u * c.P1 + 3.0 * v * u * u * c.P2 + u * u * u * c.P3; }
inline float3 fibers_bezd(thread const fibers_Curve& c, float u) { float v = 1.0 - u; return 3.0 * v * v * (c.P1 - c.P0) + 6.0 * v * u * (c.P2 - c.P1) + 3.0 * u * u * (c.P3 - c.P2); }
// lateral ribbon offset: narrow at the emitter, frayed through the middle, then a tight comb that
// holds a constant width over the last ~10% of the path, so the teeth enter the plug parallel
inline float fibers_ribbon(thread const fibers_Curve& c, float u) { return mix(mix(c.O.x, c.O.y, smoothstep(0.0, 0.5, u)), c.O.z, smoothstep(0.42, 0.9, u)); }
inline float3 fibers_pos(thread const fibers_Curve& c, float u, float rotAmt, float2 tr) {
    float3 b = fibers_bez(c, u); float3 d = fibers_bezd(c, u);
    float2 n = float2(-d.y, d.x); float ln = length(n);
    n = ln > 1e-6 ? n / ln : tr;
    // only the last stretch turns the ribbon onto the rail tangent (the curve already arrives near-radial)
    n = normalize(mix(n, tr, smoothstep(0.84, 1.0, u)) + 1e-6);
    float v = 1.0 - u;
    float o = fibers_ribbon(c, u);
    o += c.W.x * sin(u * c.W.y + c.W.z) * 4.0 * u * v * (1.0 - smoothstep(0.8, 1.0, u));
    float3 p = b + float3(n * o, c.O.w * v * v);
    // the rail end is attached to the turntable: bend with it after attaching
    p.xy = rot2(p.xy, rotAmt * smoothstep(0.3, 1.0, u));
    return p;
}
// ribbon half-width relative to the mid width (for the overlap LOD): wr = source/mid ratio, ~0.75 at the rail
inline float fibers_ribbonEnv(float wr, float u) { return mix(mix(wr, 1.0, smoothstep(0.0, 0.5, u)), 0.75, smoothstep(0.42, 0.9, u)); }

vertex fibers_FiberOut fibers_fiber_vs(uint vid [[vertex_id]], uint iid [[instance_id]],
                                      const device fibers_Inst* inst [[buffer(0)]],
                                      constant StageU& U [[buffer(1)]], constant fibers_U& F [[buffer(2)]]) {
    fibers_Inst I = inst[iid];
    float2 aUV = float2(float(vid >> 1) / float(fibers_SEGS), (vid & 1u) ? 1.0 : -1.0);   // x: u along the curve, y: side
    fibers_FiberOut o;
    o.vP = 0.0; o.vEdge = 0.0; o.vHalf = 1.0; o.vCov = 0.0; o.vLod = 1.0;
    o.vA = float4(0.0); o.vB = float4(0.0); o.vD = float4(0.0); o.vCol = float3(0.0); o.vG = float3(0.0);
    o.position = float4(2.0, 2.0, 2.0, 1.0);
    float u = aUV.x;
    float birth = I.T.x, travel = max(I.T.y, 0.05), lag = I.T.z, tail = I.T.w;
    float kind = I.L.z;
    float endT = I.C.w;
    float age = F.clock - birth;
    bool alive = kind > 2.5 ? (age > 0.0 && F.clock < endT + 1.2) : (age > -0.02 && age < travel + 2.8);
    if (!alive) { o.position = gl2mtl(o.position); return o; }
    // focus: traffic to the selected / hovered paper steps forward, the rest steps back
    float isSel = (F.sel > -0.5 && abs(I.Y.x - F.sel) < 0.5) ? 1.0 : 0.0;
    float isHov = (F.hov > -0.5 && abs(I.Y.x - F.hov) < 0.5) ? 1.0 : 0.0;
    float focus = 1.0 + 0.45 * isSel + 0.25 * isHov * (1.0 - isSel);
    if (F.sel > -0.5 && isSel < 0.5) focus *= 0.6;

    // ---- timing (path coordinate p runs from the emitter to the receiver)
    float s = age / travel;
    float sl = clamp((s - lag) / (1.0 - lag), 0.0, 1.0);
    float h = mix(sl, 1.0 - pow(1.0 - sl, 3.0), 0.55);
    float tau = age - travel;                         // time since the heads arrived
    if (F.trail > 0.5 && kind < 2.5) {
        // long-exposure pass: only the travelling heads feed it. Remap the whole strip onto a short window
        // behind the head (full resolution where it matters, no fill anywhere else); landed bundles skip it
        if (tau > 0.05 || h <= 0.0) { o.position = gl2mtl(o.position); return o; }
        float pcw = mix(max(h - 0.08, 0.0), min(h + 0.004, 1.0), u);
        u = kind > 0.5 && kind < 1.5 ? 1.0 - pcw : pcw;
    }
    float pc = kind > 0.5 && kind < 1.5 ? 1.0 - u : u;
    float drain = smoothstep(0.0, 0.5, tau);
    float ts = mix(h - tail, 1.0, drain);             // tail drains into the plug
    float gain = I.L.y * focus;

    // ---- level of detail: thin out dense ribbons when zoomed out
    float spacing = I.X.x / max(U.pxWorld, 1e-6);
    // where neighbouring fibres overlap on screen (panorama, near the source) divide by the overlap,
    // so a dense ribbon reads as one bright band instead of blowing out in the bloom
    float envU = fibers_ribbonEnv(I.Y.w, u);
    float over = spacing * envU / max(I.L.x * U.dpr, 1.0);
    o.vLod = kind > 2.5 ? 1.0 : clamp(0.9 * over, 0.22, 1.0);
    float lod = mix(0.6, 1.0, smoothstep(0.5, 2.0, spacing));   // whole-bundle factor (plug glint, residual)

    float segGain = gain * mix(1.0, 0.55, drain);
    float plugG = gain * step(0.0, tau) * (0.55 * exp(-tau / 0.2) + 0.16 * exp(-tau / 0.8)) * lod;
    float residG = I.X.z * gain * lod;
    float tg = 0.0, phase = 0.0;
    if (kind > 2.5) {
        int ai = clamp(int(I.L.w + 0.5), 0, 11);
        float act = F.agentAct[ai];
        float fo = clamp((F.clock - endT) / 0.9, 0.0, 1.0);      // (no smoothstep: endT may be 1e9)
        tg = gain * smoothstep(0.0, 0.8, age) * (1.0 - fo * fo * (3.0 - 2.0 * fo)) * (0.55 + 0.45 * act) * lod;
        phase = F.agentPhase[ai] * I.X.y + I.W.z;
    }
    o.vA = float4(h, ts, segGain, kind);
    // heads merge into one blown-out blob where the ribbon is tight: scale them by the local fibre spacing
    float hu = kind > 0.5 && kind < 1.5 ? 1.0 - h : h;
    float env = fibers_ribbonEnv(I.Y.w, hu);
    float headK = mix(0.35, 1.0, smoothstep(1.0, 4.5, spacing * env));
    o.vB = float4(residG, I.X.w * headK, plugG, tg);
    o.vD = float4(birth + lag * travel, travel * (1.0 - lag), phase, age);
    // light pulses running through the lit fiber toward the receiver (faster than the head)
    o.vG = float3(I.Y.y, I.Y.z * gain * (1.0 - drain), kind > 2.5 ? I.X.y : 1.7 / travel);
    o.vCol = mix(I.C.rgb, float3(1.0), 0.45 * isSel);
    o.vP = pc;

    // ---- geometry
    fibers_Curve c;
    c.P0 = I.a.xyz; c.P1 = float3(I.a.w, I.b.x, I.b.y); c.P2 = float3(I.b.z, I.b.w, I.c.x); c.P3 = I.c.yzw;
    c.O = I.O; c.W = I.W; c.wr = I.Y.w;
    float rotAmt = F.ringSpeed * max(0.0, F.clock - I.W.w);
    float3 dEnd = c.P3 - c.P2;
    float2 nEnd = normalize(float2(-dEnd.y, dEnd.x) + 1e-6);
    float2 tr = normalize(float2(-c.P3.y, c.P3.x) + 1e-6);
    if (dot(tr, nEnd) < 0.0) tr = -tr;
    float du = 0.5 / float(fibers_SEGS);
    bool fwd = u < 1.0 - du;
    float3 pa = fibers_pos(c, u, rotAmt, tr);
    float3 pb = fibers_pos(c, fwd ? u + du : u - du, rotAmt, tr);
    float4 ca = U.viewProj * float4(pa, 1.0);
    float4 cb = U.viewProj * float4(pb, 1.0);
    float2 sa = ca.xy / max(ca.w, 1e-4) * 0.5 * U.res, sb = cb.xy / max(cb.w, 1e-4) * 0.5 * U.res;
    float2 dir = fwd ? sb - sa : sa - sb;
    float L = length(dir); dir = L > 1e-6 ? dir / L : float2(1.0, 0.0);
    float2 nrm = float2(-dir.y, dir.x);
    // fibers swell slightly just behind the travelling head
    float swell = kind < 2.5 ? 1.0 + 0.3 * exp(-abs(pc - h) * 28.0) * step(pc, h + 0.01) * (1.0 - drain) : 1.0;
    float wpx = I.L.x * U.dpr * swell * (F.trail > 0.5 ? 1.6 : 1.0);   // the trail buffer is half-res: a touch wider
    float drawW = max(wpx, 1.0);
    o.vHalf = drawW * 0.5 + 1.0;
    o.vCov = min(wpx, 1.0);
    o.vEdge = aUV.y;
    ca.xy += nrm * aUV.y * o.vHalf / (0.5 * U.res) * ca.w;
    o.position = gl2mtl(ca);
    return o;
}

fragment float4 fibers_fiber_fs(fibers_FiberOut in [[stage_in]], constant fibers_U& F [[buffer(2)]]) {
    float dpx = abs(in.vEdge) * in.vHalf;
    float aa = clamp(in.vHalf - 0.5 - dpx, 0.0, 1.0);
    float p = in.vP;
    float4 vA = in.vA, vB = in.vB, vD = in.vD; float3 vG = in.vG;
    float I = 0.0, hot = 0.0, Ih = 0.0;   // Ih: the moving light (heads, pulses, packets) that the long exposure keeps
    if (vA.w < 2.5) {
        float h = vA.x, ts = vA.y;
        float span = max(h - ts, 1e-4);
        if (p >= ts && p <= h) {
            float q = (p - ts) / span;
            float emit = smoothstep(0.0, 0.07, p);           // fibers emerge from the node instead of piling up on it
            float body = 0.3 + 0.7 * pow(q, 0.8);
            float fadeTail = smoothstep(0.0, 0.16, q);
            float head = smoothstep(1.0 - min(0.5, 0.03 / span), 1.0, q);
            I += vA.z * 0.95 * body * fadeTail * emit * in.vLod;
            Ih += vA.z * vB.y * head * head * emit * in.vLod;
            hot = head;
            // two light pulses per fiber running toward the receiver
            float g = 0.0;
            for (int k = 0; k < 2; k++) {
                float c = fract(vG.x + vD.w * vG.z + float(k) * 0.5);
                float d = (p - c) / 0.011;
                g += exp(-d * d);
            }
            Ih += vG.y * g * fadeTail * emit * in.vLod;
            hot = max(hot, g * 0.6);
        }
        // faint residual route behind the head, decaying from the emitter onward
        float tp = vD.x + vD.y * p;
        I += vB.x * exp(-max(F.clock - tp, 0.0) / 0.8) * step(p, h) * smoothstep(0.0, 0.06, p);
        // comb-teeth glint where the fibers enter the plug
        float tip = smoothstep(0.962, 1.0, p);
        I += vB.z * tip;
        hot = max(hot, tip * clamp(vB.z, 0.0, 1.0));
    } else {
        // tether: faint thread + token packets streaming along it
        float tg = vB.w;
        float ends = smoothstep(0.0, 0.14, p);
        I += tg * 0.1 * ends * (0.7 + 0.3 * sin(p * 60.0 - vD.w * 3.0));
        // token packets: a short bright head with a comet tail pointing back to the sender
        for (int k = 0; k < 3; k++) {
            float c = fract(vD.z + float(k) / 3.0 + 0.07 * sin(float(k) * 2.3));
            float d = (p - c) * (vG.z < 0.0 ? -1.0 : 1.0);
            float pk = d > 0.0 ? exp(-d * d / 0.00008) : exp(d / 0.035);
            Ih += tg * 1.2 * pk * ends;
            hot = max(hot, pk);
        }
    }
    I = F.trail > 0.5 ? Ih * F.trailGain : I + Ih;
    if (I < 0.0015) return float4(0.0);
    float3 col = mix(in.vCol, float3(1.0), clamp(hot, 0.0, 1.0) * 0.75);
    float a = aa * in.vCov;
    return float4(col * I * a, min(1.0, I * a));
}

// ------------------------------------------------------------------ rail arcs
struct fibers_ArcOut {
    float4 position [[position]];
    float vV;
    float vEdge;
    float vHalf;
    float vCov;
    float4 vG [[flat]];
    float3 vCol [[flat]];
};
inline float3 fibers_arcPos(float4 A0, float ringRot, float v, float span) { float a = A0.x + ringRot + v * span; return float3(cos(a), sin(a), 0.0) * A0.z; }

vertex fibers_ArcOut fibers_arc_vs(uint vid [[vertex_id]], uint iid [[instance_id]],
                                  const device fibers_ArcInst* inst [[buffer(0)]],
                                  constant StageU& U [[buffer(1)]], constant fibers_U& F [[buffer(2)]]) {
    fibers_ArcInst I = inst[iid];
    float2 aV = float2(float(vid >> 1) / float(fibers_ARCN) * 2.0 - 1.0, (vid & 1u) ? 1.0 : -1.0);   // x: position along span -1..1, y: side
    float tau = F.clock - I.A1.x; float kind = I.A1.y;
    fibers_ArcOut o;
    o.vV = 0.0; o.vEdge = 0.0; o.vHalf = 1.0; o.vCov = 0.0; o.vG = float4(0.0); o.vCol = float3(0.0);
    o.position = gl2mtl(float4(2.0, 2.0, 2.0, 1.0));
    if (tau < -0.7 || tau > I.A1.w) return o;
    float span = I.A0.y, thick = I.A0.w, g = 0.0;
    if (kind < 0.5) {            // plug bar: pre-lit target bracket, then the flash
        float pre = (1.0 - step(0.0, tau)) * smoothstep(-0.6, 0.0, tau) * 0.2;
        float post = step(0.0, tau) * (1.6 * exp(-tau / 0.2) + 0.45 * exp(-tau / 0.85));
        g = pre + post;
        thick *= mix(0.5, 1.0, clamp(post, 0.0, 1.0));
        span *= mix(0.86, 1.0, clamp(post * 2.0, 0.0, 1.0));
    } else if (kind < 1.5) {     // outcome bar
        g = step(0.0, tau) * (1.5 * exp(-tau / 0.3) + 0.55 * exp(-tau / 1.4));
    } else if (kind > 2.5) {     // socket: steady marker of the selected / hovered paper's plug
        float on = smoothstep(0.0, 0.25, tau);
        g = on * (0.75 + 0.25 * sin(F.clock * 3.4)) + 1.6 * exp(-max(tau, 0.0) / 0.18) * step(0.0, tau);
        span *= mix(1.6, 1.0, on);
    } else {                     // ripple travelling both ways along the rail
        float e = 1.0 - exp(-max(tau, 0.0) * 1.5);
        span *= 0.4 + 3.4 * e;
        g = step(0.0, tau) * exp(-tau / 0.75);
    }
    g *= I.A1.z;
    float v = aV.x;
    float dv = 0.02;
    bool fwd = v < 1.0 - dv;
    float3 pa = fibers_arcPos(I.A0, U.ringRot, v, span), pb = fibers_arcPos(I.A0, U.ringRot, fwd ? v + dv : v - dv, span);
    float4 ca = U.viewProj * float4(pa, 1.0), cb = U.viewProj * float4(pb, 1.0);
    float2 sa = ca.xy / max(ca.w, 1e-4) * 0.5 * U.res, sb = cb.xy / max(cb.w, 1e-4) * 0.5 * U.res;
    float2 dir = fwd ? sb - sa : sa - sb; float L = length(dir); dir = L > 1e-6 ? dir / L : float2(1.0, 0.0);
    float2 nrm = float2(-dir.y, dir.x);
    float wpx = thick * U.dpr;
    o.vHalf = max(wpx, 1.0) * 0.5 + 1.0; o.vCov = min(wpx, 1.0);
    o.vEdge = aV.y; o.vV = v;
    o.vG = float4(g, kind, 0.0, 0.0); o.vCol = I.A2.rgb;
    ca.xy += nrm * aV.y * o.vHalf / (0.5 * U.res) * ca.w;
    o.position = gl2mtl(ca);
    return o;
}

fragment float4 fibers_arc_fs(fibers_ArcOut in [[stage_in]]) {
    float dpx = abs(in.vEdge) * in.vHalf;
    float aa = clamp(in.vHalf - 0.5 - dpx, 0.0, 1.0);
    float av = abs(in.vV), m;
    float4 vG = in.vG;
    if (vG.y < 1.5) m = 1.0 - smoothstep(0.84, 1.0, av);
    else if (vG.y > 2.5) {       // socket: bright end brackets, dashed span between
        float br = smoothstep(0.80, 0.86, av) * (1.0 - smoothstep(0.985, 1.0, av));
        float dash = step(0.5, fract(in.vV * 7.0 + 0.25)) * 0.22;
        m = br + dash * (1.0 - br);
    } else { float f = (av - 0.97) / 0.07; m = exp(-f * f) + 0.1 * (1.0 - av); }
    float I = vG.x * m;
    if (I < 0.002) return float4(0.0);
    float a = aa * in.vCov;
    float3 col = mix(in.vCol, float3(1.0), clamp(I - 1.2, 0.0, 1.0) * (vG.y > 0.5 && vG.y < 2.5 ? 0.15 : 0.5));
    return float4(col * I * a, min(1.0, I * a));
}

// ------------------------------------------------------------------ sprites
struct fibers_SprOut {
    float4 position [[position]];
    float2 vQ;
    float4 vG [[flat]];
    float3 vCol [[flat]];
};
inline float3 fibers_railPos(thread const fibers_SprInst& I, float ringRot, float t) {
    float k = max(I.S0.z, 0.01);
    float e = (1.0 - exp(-k * t)) / k;
    float a = I.S0.x + I.S0.y * e + ringRot;
    float r = I.S0.w + I.S1.x * e;
    return float3(cos(a) * r, sin(a) * r, 0.0);
}

vertex fibers_SprOut fibers_spr_vs(uint vid [[vertex_id]], uint iid [[instance_id]],
                                  const device fibers_SprInst* inst [[buffer(0)]],
                                  constant StageU& U [[buffer(1)]], constant fibers_U& F [[buffer(2)]]) {
    fibers_SprInst I = inst[iid];
    float2 aQ = float2((vid & 1u) ? 1.0 : -1.0, (vid & 2u) ? 1.0 : -1.0);
    float tau = F.clock - I.S1.y, life = I.S1.z, kind = I.S2.z;
    fibers_SprOut o;
    o.vQ = float2(0.0); o.vG = float4(0.0); o.vCol = float3(0.0);
    o.position = gl2mtl(float4(2.0, 2.0, 2.0, 1.0));
    if (tau < 0.0 || tau > life) return o;
    float u = tau / life;
    float sz = min(I.S1.w * U.dpr + I.S2.y / max(U.pxWorld, 1e-6), 700.0);
    float3 P; float g; float2 along = float2(1.0, 0.0); float stretch = 1.0;
    if (kind < 0.5) {            // spark running along the rail (motion-streaked)
        P = fibers_railPos(I, U.ringRot, tau);
        float3 Q = fibers_railPos(I, U.ringRot, max(tau - 0.07, 0.0));
        float4 cp = U.viewProj * float4(P, 1.0), cq = U.viewProj * float4(Q, 1.0);
        float2 d = (cp.xy / cp.w - cq.xy / cq.w) * 0.5 * U.res;
        float l = length(d);
        if (l > 1e-4) along = d / l;
        stretch = 1.0 + l / max(sz, 1.0);
        g = I.S2.x * pow(1.0 - u, 1.6);
    } else if (kind < 1.5) {     // soft glow on the rail
        float a = I.S0.x + U.ringRot;
        P = float3(cos(a), sin(a), 0.0) * I.S0.w;
        g = I.S2.x * exp(-tau / (life * 0.32)) * smoothstep(0.0, 0.03, tau);
    } else if (kind < 2.5) {     // free glow (network node flare)
        P = I.S0.xyz;
        g = I.S2.x * exp(-tau / (life * 0.3)) * smoothstep(0.0, 0.02, tau);
    } else {                     // ring ping expanding from a node
        P = I.S0.xyz;
        sz *= 0.25 + 1.5 * (1.0 - exp(-tau * 4.0));
        g = I.S2.x * (1.0 - u) * (1.0 - u);
    }
    float4 c = U.viewProj * float4(P, 1.0);
    float2 nrm = float2(-along.y, along.x);
    float2 off = along * aQ.x * (sz * 0.5 + 1.0) * stretch + nrm * aQ.y * (sz * 0.5 + 1.0);
    c.xy += off / (0.5 * U.res) * c.w;
    o.position = gl2mtl(c);
    o.vQ = aQ;
    o.vG = float4(g, kind, sz, stretch);
    o.vCol = I.S3.rgb;
    return o;
}

fragment float4 fibers_spr_fs(fibers_SprOut in [[stage_in]]) {
    float kind = in.vG.y, sz = in.vG.z;
    float2 q = in.vQ * (sz * 0.5 + 1.0) / max(sz * 0.5, 0.5);
    float r2 = dot(q, q), m;
    if (kind < 0.5) m = exp(-r2 * 3.2);
    else if (kind < 2.5) m = exp(-r2 * 4.2);
    else { float r = sqrt(r2); float w = 2.2 / max(sz, 1.0); m = 1.0 - smoothstep(0.0, w, abs(r - 0.82)); }
    float I = in.vG.x * m;
    if (I < 0.002) return float4(0.0);
    float3 col = mix(in.vCol, float3(1.0), clamp(I - 1.0, 0.0, 1.0) * 0.6);
    return float4(col * I, min(1.0, I));
}
