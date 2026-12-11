// =====================================================================
// network — Metal twin of the GLSL programs in js/stage/network.js
//   web / edges (instanced curve strips), comet heads, nodes, haze lens,
//   labels + readout cards, markers.
// Buffers: 0 instance data · 1 StageU · 2 network_U (per frame) · 3 network_D (per draw)
//          4 edge state (2 x float4 per edge) · 5 node state (float4 per node) · 6 marks (edges, then nodes)
// =====================================================================
#include "StageCommon.h"

#define NETWORK_RD 0.9920

struct network_U {
    float4x4 drift;          // uDrift
    float4 pal[8];           // uPal (rgb)
    float4 agentCol[12];     // uAgentCol (rgb)
    float4 agent[12];        // (uAgentProg, uAgentBusy, 0, 0)
    float4 hub[6];           // haze hubs (x, y, rad, strength)
    float4 nbr[4];           // uNbr[16]
    float4 a;                // driftAng, nt, camDist, lodA
    float4 b;                // edgeGain, cometGain, hover, hoverA
    float4 c;                // selA, hovA, selT, hovT
    float4 d;                // nodeScale, nodeAlpha, flash, headScale
    float4 e;                // labelA, layerA, hazeA, markOff
    float4 f;                // selA (nodes), lodS, lodM, 0
};
struct network_D {
    float seg, width, keep, raw;
    float labelA, p1, p2, p3;
};
struct network_Curve { float4 A, B, C, D, E, F; };
struct network_Node { float4 pos; float4 info; float4 misc; };      // pos.xyz · (kind, layer, s, agent) · (id, seed, 0, 0)
struct network_Label { float4 anchor; float4 dir; float4 rect; float4 geo; float4 info; };

/// smoothstep that also works with reversed edges (GLSL drivers compute it this way)
inline float network_ss(float a, float b, float x) { float t = clamp((x - a) / (b - a), 0.0, 1.0); return t * t * (3.0 - 2.0 * t); }
inline float3 network_shapeP(float3 p) { float q = dot(p.xy, p.xy) / (NETWORK_RD * NETWORK_RD); p.z *= sqrt(max(0.0, 1.0 - q)); return p; }
inline float3 network_placeP(float3 p, float extra, constant network_U& N) { p = network_shapeP(p); p.xy = rot2(p.xy, extra); return (N.drift * float4(p, 1.0)).xyz; }
inline float3 network_curveAt(network_Curve k, float t, float nt) {
    if (k.A.w < 0.5) { float s = 1.0 - t; return s * s * s * k.A.xyz + 3.0 * s * s * t * k.B.xyz + 3.0 * s * t * t * k.C.xyz + t * t * t * k.D.xyz; }
    float a = mix(k.D.x, k.D.y, t) + k.D.z * nt;
    return k.A.xyz + k.B.xyz * cos(a) + k.C.xyz * sin(a);
}
inline int network_pi(float w) { return clamp(int(w + 0.5), 0, 7); }

// ------------------------------------------------------------ curves (web + network edges)
struct network_WebOut {
    float4 position [[position]];
    float t; float edge; float halfW; float cov; float a; float r;
    float4 info [[flat]];
};
struct network_EdgeOut {
    float4 position [[position]];
    float t; float edge; float halfW; float cov; float a; float r;
    float4 info [[flat]];
    float4 p0 [[flat]]; float4 p1 [[flat]];
    float act [[flat]]; float hov [[flat]]; float3 mk [[flat]];
};
struct network_Geo { float4 pos; float halfW; float cov; float r; float3 p; float iq; };

inline network_Geo network_curveGeo(network_Curve k, float t, float side, float extra, float wMul, constant StageU& U, constant network_U& N, constant network_D& D) {
    float nt = N.a.y;
    float3 p = network_placeP(network_curveAt(k, t, nt), extra, N);
    float h = 0.5 / D.seg;
    float3 pa = network_placeP(network_curveAt(k, max(t - h, 0.0), nt), extra, N);
    float3 pb = network_placeP(network_curveAt(k, min(t + h, 1.0), nt), extra, N);
    float4 c = U.viewProj * float4(p, 1.0);
    float4 ca = U.viewProj * float4(pa, 1.0), cb = U.viewProj * float4(pb, 1.0);
    float2 sa = ca.xy / max(ca.w, 1e-4) * U.res, sb = cb.xy / max(cb.w, 1e-4) * U.res;
    float2 dir = sb - sa; float L = length(dir);
    dir = L > 1e-6 ? dir / L : float2(1.0, 0.0);
    float2 nrm = float2(-dir.y, dir.x);
    // pseudo depth of field: strands nearer the eye than the camera target draw wider and softer, farther
    // ones thinner and dimmer, so the tilted shots read as a volume instead of a decal
    float dq = clamp(N.a.z / max(distance(p, U.eye), 1e-3), 0.6, 1.7);
    float wq = clamp(dq * dq, 0.5, 2.2);
    network_Geo g;
    g.iq = dq < 1.0 ? dq * dq : rsqrt(wq);
    float wpx = D.width * k.D.w * U.dpr * wMul * wq;
    float drawW = max(wpx, 1.0);
    g.halfW = drawW * 0.5 + 1.0;
    g.cov = min(wpx, 1.0);
    c.xy += nrm * side * g.halfW / (0.5 * U.res) * c.w;
    g.pos = gl2mtl(c);
    g.r = length(p.xy);
    g.p = p;
    return g;
}

vertex network_WebOut network_web_vs(uint vid [[vertex_id]], uint iid [[instance_id]], const device network_Curve* cv [[buffer(0)]],
                                     constant StageU& U [[buffer(1)]], constant network_U& N [[buffer(2)]], constant network_D& D [[buffer(3)]]) {
    network_Curve k = cv[iid];
    float seed = k.B.w;
    float t = float(vid >> 1) / D.seg;
    float side = (vid & 1) == 0 ? -1.0 : 1.0;
    network_WebOut o;
    o.t = t; o.edge = side; o.info = float4(seed, k.E.y, k.E.z, k.F.w);
    o.halfW = 1.0; o.cov = 0.0; o.a = 0.0; o.r = 0.0;
    if (seed > D.keep) { o.position = float4(2.0, 2.0, 2.0, 1.0); return o; }
    float extra = N.a.x * (k.E.x - 1.0);
    network_Geo g = network_curveGeo(k, t, side, extra, 1.0, U, N, D);
    o.position = g.pos; o.halfW = g.halfW; o.cov = g.cov; o.r = g.r;
    // slow breathing bands across the web (it never sits perfectly still)
    float br = 0.8 + 0.2 * sin(dot(g.p.xy, float2(0.8, 0.6)) * 4.0 - N.a.y * 0.31 + seed * 2.0);
    // depth cue: strands nearer the camera (higher z in the lens) read slightly brighter
    float dz = clamp(0.88 + 0.75 * g.p.z, 0.62, 1.15);
    o.a = k.C.w * N.a.w * br * dz * g.iq;
    return o;
}

fragment float4 network_web_fs(network_WebOut in [[stage_in]], constant network_U& N [[buffer(2)]]) {
    float dpx = abs(in.edge) * in.halfW;
    float aa = clamp(in.halfW - 0.5 - dpx, 0.0, 1.0) * in.cov;
    float rim = network_ss(NETWORK_RD, NETWORK_RD - 0.06, in.r);
    float ends = network_ss(0.0, 0.03, in.t) * network_ss(1.0, 0.97, in.t);
    float3 col = float3(in.a * ends);
    float g = in.info.y;
    if (g > 0.0) {
        // rare travelling glint
        float sp = 0.022 + 0.05 * fract(in.info.x * 13.7);
        float hp = fract(N.a.y * sp + in.info.x * 7.3) * 1.4 - 0.2;
        float dd = in.t - hp;
        float gl = dd < 0.0 ? exp(dd * 60.0) : exp(-dd * dd * 9000.0);   // short trailing streak, crisp head
        col += float3(g * 0.75 * gl * min(1.0, N.a.w * 1.6));
    }
    col *= aa * rim;
    float a = max(col.r, max(col.g, col.b));
    if (a < 0.0008) return float4(0.0);
    return float4(col, min(a, 1.0));
}

vertex network_EdgeOut network_edge_vs(uint vid [[vertex_id]], uint iid [[instance_id]], const device network_Curve* cv [[buffer(0)]],
                                       constant StageU& U [[buffer(1)]], constant network_U& N [[buffer(2)]], constant network_D& D [[buffer(3)]],
                                       const device float4* ES [[buffer(4)]], const device float4* NS [[buffer(5)]], const device float4* MK [[buffer(6)]]) {
    network_Curve k = cv[iid];
    float seed = k.B.w;
    float t = float(vid >> 1) / D.seg;
    float side = (vid & 1) == 0 ? -1.0 : 1.0;
    network_EdgeOut o;
    o.t = t; o.edge = side; o.info = float4(seed, k.E.y, k.E.z, k.F.w);
    o.halfW = 1.0; o.cov = 0.0; o.a = 0.0; o.r = 0.0;
    o.p0 = float4(0.0); o.p1 = float4(0.0); o.act = 0.0;
    float hover = N.b.z;
    o.hov = (abs(k.F.y - hover) < 0.5 ? 1.0 : 0.0) + (abs(k.F.z - hover) < 0.5 ? 2.0 : 0.0);
    // selection / hover trace (paper -> input token -> ... -> agent output)
    int ei = int(k.F.x + 0.5);
    float4 mk = MK[ei];
    o.mk = float3(mk.r * N.c.x, mk.g * N.c.y, k.E.w);
    float wMul = 1.0 + 0.9 * max(o.mk.x, o.mk.y);
    if (seed > D.keep) { o.position = float4(2.0, 2.0, 2.0, 1.0); return o; }
    float extra = N.a.x * (k.E.x - 1.0);
    network_Geo g = network_curveGeo(k, t, side, extra, wMul, U, N, D);
    o.position = g.pos; o.halfW = g.halfW; o.cov = g.cov; o.r = g.r;
    o.p0 = ES[ei * 2];
    o.p1 = ES[ei * 2 + 1];
    float actA = NS[int(k.F.y + 0.5)].z;
    float actB = NS[int(k.F.z + 0.5)].z;
    o.act = clamp(min(actA, actB), 0.0, 1.2);
    o.a = k.C.w * g.iq;
    return o;
}

inline float3 network_comet(float4 P, float t, constant network_U& N) {
    if (P.y <= 0.0) return float3(0.0);
    float age = N.a.y - P.x; float dur = abs(P.z);
    if (age < 0.0 || age > dur * 5.0 + 1.5) return float3(0.0);
    float h = age / dur;
    float x = P.z < 0.0 ? 1.0 - t : t;
    float d = h - x;                                        // > 0 behind the head
    float head = network_ss(-0.025, 0.0, d) * exp(-max(d, 0.0) * 5.5);
    float after = step(0.0, d) * 0.22 * exp(-max(age - dur, 0.0) * 2.4);
    return N.pal[network_pi(P.w)].rgb * P.y * (head * 2.4 + after);
}

fragment float4 network_edge_fs(network_EdgeOut in [[stage_in]], constant StageU& U [[buffer(1)]], constant network_U& N [[buffer(2)]]) {
    float dpx = abs(in.edge) * in.halfW;
    float aa = clamp(in.halfW - 0.5 - dpx, 0.0, 1.0) * in.cov;
    float rim = network_ss(NETWORK_RD, NETWORK_RD - 0.06, in.r);
    float nt = N.a.y;
    // negative weights dashed
    float dash = in.info.w > 0.5 ? step(0.42, fract(in.t * in.info.z / 0.016)) : 1.0;
    float3 col = float3((in.a * dash + in.act * in.act * 0.08) * N.b.x);
    col += (network_comet(in.p0, in.t, N) + network_comet(in.p1, in.t, N)) * N.b.y;
    if (in.hov > 0.5) {
        // hovered node: its synapses light up with dashes flowing a -> b (into it / out of it)
        float flow = fract(in.t * in.info.z / 0.028 - nt * 1.4);
        col += float3(0.14 + 0.55 * network_ss(0.7, 1.0, flow)) * N.b.w;
    }
    if (in.mk.x + in.mk.y > 0.002) {
        // selected / hovered paper: its trace draws in layer by layer (input -> output), then carries
        // a steady current of dashes toward the agent's output node (real time: keeps flowing when paused)
        float lay = in.mk.z + in.t;
        float revS = network_ss(0.0, 0.07, N.c.z * 9.0 - lay * 0.55);
        float revH = network_ss(0.0, 0.07, N.c.w * 12.0 - lay * 0.55);
        float m = in.mk.x * revS + in.mk.y * revH * 0.75;
        float far = network_ss(0.0025, 0.006, U.pxWorld * U.dpr);   // panorama: read as a continuous line, not beads
        float flow = fract(in.t * in.info.z / mix(0.034, 0.06, far) - U.rtime * 0.9);
        float dsh = network_ss(0.62, 0.96, flow) * (1.0 - network_ss(0.96, 1.0, flow));
        // a bright leading front while it draws in
        float fq = (N.c.z * 9.0 - lay * 0.55) * 6.0;
        float front = exp(-fq * fq) * in.mk.x;
        col += float3(0.16 + 0.22 * far + 0.85 * (1.0 - 0.55 * far) * dsh) * m + float3(1.4) * front;
    }
    col *= aa * rim;
    float a = max(col.r, max(col.g, col.b));
    if (a < 0.0008) return float4(0.0);
    return float4(col, min(a, 1.0));
}

// ------------------------------------------------------------ comet heads: one sprite per (edge, slot)
struct network_HeadOut {
    float4 position [[position]];
    float2 q;                    // -1..1 over the sprite (gl_PointCoord * 2 - 1)
    float size [[flat]];
    float3 col [[flat]];
};
constant float2 network_K[6] = {float2(-1, -1), float2(1, -1), float2(-1, 1), float2(1, -1), float2(1, 1), float2(-1, 1)};

vertex network_HeadOut network_head_vs(uint vid [[vertex_id]], uint iid [[instance_id]], const device network_Curve* cv [[buffer(0)]],
                                       constant StageU& U [[buffer(1)]], constant network_U& N [[buffer(2)]], const device float4* ES [[buffer(4)]]) {
    uint e = iid >> 1, slot = iid & 1;
    network_Curve k = cv[e];
    float4 P = ES[e * 2 + slot];
    float age = N.a.y - P.x; float dur = max(abs(P.z), 1e-3);
    float h = age / dur;
    network_HeadOut o;
    o.col = float3(0.0); o.size = 1.0; o.q = float2(0.0);
    if (P.y <= 0.0 || h < 0.0 || h > 1.0) { o.position = float4(2.0, 2.0, 2.0, 1.0); return o; }
    float x = P.z < 0.0 ? 1.0 - h : h;
    float3 p = network_placeP(network_curveAt(k, x, N.a.y), 0.0, N);
    float4 c = U.viewProj * float4(p, 1.0);
    float amp = P.y * network_ss(0.0, 0.08, h) * (0.75 + 0.25 * network_ss(1.0, 0.85, h));
    o.col = N.pal[network_pi(P.w)].rgb * amp * N.b.y;
    o.size = (5.0 + 9.0 * min(P.y, 1.2)) * N.d.w * U.dpr;
    float2 kk = network_K[vid];
    c.xy += kk * (o.size * 0.5) / (0.5 * U.res) * c.w;
    o.position = gl2mtl(c);
    o.q = kk;
    return o;
}
fragment float4 network_head_fs(network_HeadOut in [[stage_in]], constant StageU& U [[buffer(1)]]) {
    float r = length(in.q) * in.size * 0.5;          // device px from centre
    float core = 1.0 - smoothstep(0.6 * U.dpr, 1.6 * U.dpr, r);
    float gq = r / (in.size * 0.24);
    float glow = exp(-gq * gq);
    float3 c = in.col * (core * 3.2 + glow * 0.9);
    float a = max(c.r, max(c.g, c.b));
    if (a < 0.002) return float4(0.0);
    return float4(c, min(a, 1.0));
}

// ------------------------------------------------------------ nodes
struct network_NodeOut {
    float4 position [[position]];
    float2 pc;                   // css px from centre (y down, like gl_PointCoord)
    float4 state [[flat]];
    float4 info [[flat]];
    float4 ag [[flat]];
    float3 col [[flat]];
    float2 hv [[flat]];
};
vertex network_NodeOut network_node_vs(uint vid [[vertex_id]], uint iid [[instance_id]], const device network_Node* nd [[buffer(0)]],
                                       constant StageU& U [[buffer(1)]], constant network_U& N [[buffer(2)]],
                                       const device float4* NS [[buffer(5)]], const device float4* MK [[buffer(6)]]) {
    network_Node n = nd[iid];
    float3 p = network_placeP(n.pos.xyz, 0.0, N);
    float4 c = U.viewProj * float4(p, 1.0);
    network_NodeOut o;
    float id = n.misc.x;
    o.state = NS[int(id + 0.5)];
    o.info = n.info;
    o.ag = float4(0.0); o.col = float3(1.0);
    if (n.info.x > 1.5) { int ag = clamp(int(n.info.w + 0.5), 0, 11); o.ag = float4(N.agent[ag].x, N.agent[ag].y, n.misc.y, 0.0); o.col = N.agentCol[ag].rgb; }
    // hover marker: (kind 1 = reticle, 0.5 = neighbour ring, intensity)
    float hover = N.b.z, hoverA = N.b.w;
    float hk = abs(id - hover) < 0.5 ? 1.0 : 0.0;
    if (hk < 0.5) for (int k = 0; k < 4; k++) { float4 nb = N.nbr[k]; if (any(abs(float4(id) - nb) < 0.5)) hk = 0.5; }
    float2 hv = float2(hk, hk > 0.0 ? hoverA : 0.0);
    // selection / hover trace marks (endpoints 1 -> reticle, path members 0.6 -> ring)
    float4 mk = MK[int(N.e.w + id + 0.5)];
    float kS = mk.r > 0.9 ? 1.0 : mk.r > 0.25 ? 0.5 : 0.0;
    float kH = mk.g > 0.9 ? 1.0 : mk.g > 0.25 ? 0.5 : 0.0;
    float2 cS = float2(kS, kS > 0.0 ? N.f.x : 0.0), cH = float2(kH, kH > 0.0 ? N.c.y * 0.8 : 0.0);
    if (cS.x * cS.y > hv.x * hv.y) hv = cS;
    if (cH.x * cH.y > hv.x * hv.y) hv = cH;
    o.hv = hv;
    float S = (hv.x > 0.75 && hv.y > 0.01 ? 40.0 : n.info.x > 1.5 ? 36.0 : 24.0) * N.d.x;
    float size = S * U.dpr;
    float2 kk = network_K[vid];
    c.xy += kk * (size * 0.5) / (0.5 * U.res) * c.w;
    o.position = gl2mtl(c);
    o.pc = float2(kk.x, -kk.y) * 0.5 * size / U.dpr;
    return o;
}
inline float network_ring(float d, float r, float w, float px) { return 1.0 - smoothstep(w * 0.5 - px * 0.5, w * 0.5 + px * 0.5, abs(d - r)); }
inline float network_disc(float d, float r, float px) { return 1.0 - smoothstep(r - px * 0.5, r + px * 0.5, d); }

fragment float4 network_node_fs(network_NodeOut in [[stage_in]], constant StageU& U [[buffer(1)]], constant network_U& N [[buffer(2)]]) {
    float s = N.d.x;
    float2 pc = in.pc;
    float d = length(pc);
    float px = 1.0 / U.dpr;
    float act = clamp(in.state.z, 0.0, 1.5);
    float age = N.a.y - in.state.x;
    float fl = age >= 0.0 ? in.state.y * exp(-age * 4.2) * N.d.z : 0.0;
    float3 fcol = N.pal[network_pi(in.state.w)].rgb;
    float kind = in.info.x;
    float3 col = float3(0.0);
    float lw = max(0.9, px);
    if (kind < 0.5) {
        // input token: a tiny dim square at rest, outlined + filled while it fires
        float q = max(abs(pc.x), abs(pc.y));
        float ka = smoothstep(0.35, 0.8, act);
        float hs = mix(1.5, 2.9, ka) * s;
        float edge = 1.0 - smoothstep(lw * 0.5 - px * 0.5, lw * 0.5 + px * 0.5, abs(q - hs));
        float fill = (1.0 - smoothstep(hs * 0.42 - px * 0.5, hs * 0.42 + px * 0.5, q)) * smoothstep(0.55, 0.9, act);
        col = float3(edge * (0.16 + 0.5 * ka) + fill * 0.65);
    } else if (kind < 1.5) {
        // hidden: a faint 1 px dot at rest; it only opens into a ringlet while it computes
        float ka = smoothstep(0.4, 0.74, act);
        float rr = mix(1.7, 3.4, smoothstep(0.5, 1.1, act)) * s;
        float rg = network_ring(d, rr, lw, px) * ka * (0.3 + 0.38 * ka);
        float dt = network_disc(d, max(0.62, 0.62 * s), px) * (0.2 + 0.3 * smoothstep(0.12, 0.42, act)) * (1.0 - ka);
        float core = network_disc(d, 1.0 * s, px) * smoothstep(0.82, 1.05, act);
        col = float3(rg + dt + core * 0.7);
    } else {
        // output: double ring, live progress arc + core in the agent's role colour
        float prog = in.ag.x, busy = in.ag.y;
        float blocked = step(busy, -0.5);
        float rr = 4.3 * s;
        float rg = network_ring(d, rr, 1.15, px) * (0.5 + 0.22 * step(0.25, busy));
        float outerR = 7.2 * s;
        // the outer instrument track only reads at mid/close zoom; at the panorama it would merge neighbours
        float outer = network_ring(d, outerR, max(1.2, px), px) * smoothstep(0.5, 0.78, s);
        float ang = atan2(pc.x, -pc.y) / TAU; ang = ang < 0.0 ? ang + 1.0 : ang;
        float arc = outer * step(ang, prog) * step(0.75, busy);
        float track = outer * 0.13;
        // 4 ticks on the outer track (instrument feel)
        float tick = network_ring(d, outerR + 2.2 * s, 2.0 * s, px) * step(0.985, abs(cos(ang * TAU * 2.0)));
        float core = network_disc(d, 1.7 * s, px) * smoothstep(0.2, 0.9, busy);
        float blink = blocked * (0.5 + 0.5 * sin(N.a.y * 9.0));
        col = float3(rg) + in.col * (arc * 0.95 + core * 0.9) + float3(track + tick * 0.3) + N.pal[1].rgb * blink * (rg + outer * 0.6);
    }
    // flash: halo + hot core (blooms)
    float sig = (kind > 1.5 ? 6.0 : 4.2) * s * s;
    float halo = exp(-d * d / (2.0 * sig * sig)) * fl;
    col += fcol * (halo * (kind > 1.5 ? 0.8 : 0.85) + network_disc(d, 1.9 * s, px) * fl * 1.4);
    if (in.hv.x > 0.75) {
        // reticle: four corner brackets
        float R = (kind > 1.5 ? 12.0 : 9.0) * s;
        float2 q = abs(pc);
        float hl = (1.0 - smoothstep(lw * 0.5 - px * 0.5, lw * 0.5 + px * 0.5, abs(q.y - R))) * step(R - 3.5 * s, q.x) * step(q.x, R + 0.45);
        float vl = (1.0 - smoothstep(lw * 0.5 - px * 0.5, lw * 0.5 + px * 0.5, abs(q.x - R))) * step(R - 3.5 * s, q.y) * step(q.y, R + 0.45);
        col += float3(0.85 * min(1.0, hl + vl) + network_ring(d, 2.6 * s, lw, px) * 0.6) * in.hv.y;
    } else if (in.hv.x > 0.25) {
        col += float3(network_ring(d, (kind > 1.5 ? 9.5 : 5.2) * s, lw, px) * 0.45) * in.hv.y;
    }
    col *= N.d.y;
    float a = max(col.r, max(col.g, col.b));
    if (a < 0.002) return float4(0.0);
    return float4(col, min(a, 1.0));
}

// ------------------------------------------------------------ haze lens
struct network_HazeOut { float4 position [[position]]; float2 p; };
vertex network_HazeOut network_haze_vs(uint vid [[vertex_id]], constant StageU& U [[buffer(1)]], constant network_U& N [[buffer(2)]]) {
    float2 q = float2((vid & 1) ? 1.0 : -1.0, (vid >> 1) ? 1.0 : -1.0);
    network_HazeOut o;
    o.p = q * NETWORK_RD;
    float3 p = (N.drift * float4(o.p, 0.0, 1.0)).xyz;
    o.position = gl2mtl(U.viewProj * float4(p, 1.0));
    return o;
}
fragment float4 network_haze_fs(network_HazeOut in [[stage_in]], constant network_U& N [[buffer(2)]]) {
    float r = length(in.p) / NETWORK_RD;
    if (r > 1.0) return float4(0.0);
    float a = 0.012 + 0.016 * network_ss(1.0, 0.35, r);
    a *= network_ss(1.0, 0.94, r);
    for (int i = 0; i < 6; i++) { float2 d = in.p - N.hub[i].xy; a += N.hub[i].w * exp(-dot(d, d) / (N.hub[i].z * N.hub[i].z)); }
    // fine dither so the haze never bands
    a += (hash21(in.position.xy + fract(N.a.y) * 31.0) - 0.5) * 0.004;
    a *= N.e.z;
    return float4(float3(a), a);
}

// ------------------------------------------------------------ labels (text atlas, screen-aligned quads anchored to world points)
struct network_LabelOut { float4 position [[position]]; float2 uv; float4 tint [[flat]]; };
vertex network_LabelOut network_label_vs(uint vid [[vertex_id]], uint iid [[instance_id]], const device network_Label* lb [[buffer(0)]],
                                         constant StageU& U [[buffer(1)]], constant network_U& N [[buffer(2)]], constant network_D& D [[buffer(3)]]) {
    network_Label L = lb[iid];
    float2 corner = float2(float(vid & 1), float(vid >> 1));
    float3 p = network_placeP(L.anchor.xyz, 0.0, N);
    float3 q = network_placeP(L.anchor.xyz + L.dir.xyz * 0.04, 0.0, N);
    float4 c = U.viewProj * float4(p, 1.0); float4 cq = U.viewProj * float4(q, 1.0);
    float2 sp = c.xy / max(c.w, 1e-4) * 0.5 * U.res, sq = cq.xy / max(cq.w, 1e-4) * 0.5 * U.res;
    float2 dir = sq - sp; float Ln = length(dir); dir = Ln > 1e-5 ? dir / Ln : float2(1.0, 0.0);
    if (L.info.w > 1.5) dir = float2(-1.0, 0.0); else if (L.info.w > 0.5) dir = float2(1.0, 0.0);
    float2 size = L.geo.xy * U.dpr;
    float2 base = sp + dir * L.geo.z * U.dpr + float2(-dir.y, dir.x) * L.geo.w * U.dpr;
    // text runs along the row / flow direction, flipped so it never reads upside-down
    bool flip = dir.x < -0.02 || (abs(dir.x) <= 0.02 && dir.y < 0.0);
    float2 u = flip ? -dir : dir;
    float2 v = float2(-u.y, u.x);
    float2 start = flip ? base - u * size.x : base;
    float2 pos = start + u * (corner.x * size.x) + v * ((corner.y - 0.5) * size.y);
    network_LabelOut o;
    o.position = gl2mtl(float4(pos / (0.5 * U.res) * c.w, c.z, c.w));
    o.uv = float2(mix(L.rect.x, L.rect.z, corner.x), mix(L.rect.w, L.rect.y, corner.y));
    // info.x: 0 layer tag, 1 agent tag, 2 readout card
    float a = L.info.z * (L.info.x < 0.5 ? N.e.y : D.labelA);
    float3 tint = float3(0.62);
    if (L.info.x > 0.5 && L.info.x < 1.5) {
        float b = N.agent[clamp(int(L.info.y + 0.5), 0, 11)].y;
        tint = b < -0.5 ? float3(0.91, 0.65, 0.69) : b > 0.75 ? float3(0.78) : b > 0.25 ? float3(0.9) : float3(0.42);
    }
    o.tint = float4(tint, a);
    return o;
}
constexpr sampler network_smp(filter::linear, mip_filter::linear, address::clamp_to_edge, max_anisotropy(8));
fragment float4 network_label_fs(network_LabelOut in [[stage_in]], texture2d<float> atlas [[texture(0)]], constant network_D& D [[buffer(3)]]) {
    if (D.raw > 0.5) { float4 t = atlas.sample(network_smp, in.uv) * in.tint.a; if (t.a < 0.003) return float4(0.0); return t; }
    float m = atlas.sample(network_smp, in.uv).a;
    float a = m * in.tint.a;
    if (a < 0.003) return float4(0.0);
    return float4(in.tint.rgb * a, a);
}

// ------------------------------------------------------------ markers (PL.gfx.Points with the network hooks)
vertex PointOut network_marker_vs(uint vid [[vertex_id]], uint iid [[instance_id]], const device StageVtx* v [[buffer(0)]],
                                  constant StageU& U [[buffer(1)]], constant network_U& N [[buffer(2)]]) {
    StageVtx x = v[iid];
    float4 c = U.viewProj * float4(network_placeP(x.pos, 0.0, N), 1.0);
    return stage_point_vertex(vid, c, x.data.x * N.f.y * U.dpr, x.color, x.data, U);
}
fragment float4 network_marker_fs(PointOut in [[stage_in]], constant network_U& N [[buffer(2)]]) {
    float m = stage_point_mask(in.uv, in.size, in.data.y);
    float tw = 0.62 + 0.38 * sin(N.a.y * (0.35 + in.data.w) + in.data.z * 6.2831);
    return stage_premul(float4(in.color.rgb, in.color.a * m * tw * N.f.z));
}
