// Stage primitives (default hooks) + post-processing: bloom prefilter / down / up, trail decay, composite.
// Twin of the PL.gfx templates and the post programs in js/stage/gl.js.
#include "StageCommon.h"

// ------------------------------------------------------------ default primitive shaders
vertex LineOut line_vs(uint vid [[vertex_id]], uint iid [[instance_id]],
                       const device LineSeg* segs [[buffer(0)]], constant StageU& U [[buffer(1)]]) {
    LineSeg s = segs[iid];
    return stage_line_vertex(vid, s.p0, s.p1, s.c0, s.c1, float4(s.t0, s.w0, s.seed, s.param), float4(s.t1, s.w1, s.seed, s.param), U);
}
fragment float4 line_fs(LineOut in [[stage_in]]) { return stage_line_fragment(in, in.color); }

vertex ThinOut thin_vs(uint vid [[vertex_id]], const device StageVtx* v [[buffer(0)]], constant StageU& U [[buffer(1)]]) {
    StageVtx x = v[vid];
    ThinOut o;
    o.position = gl2mtl(U.viewProj * float4(x.pos, 1.0));
    o.color = x.color; o.data = x.data;
    return o;
}
fragment float4 thin_fs(ThinOut in [[stage_in]]) { return stage_premul(in.color); }

vertex PointOut point_vs(uint vid [[vertex_id]], uint iid [[instance_id]], const device StageVtx* v [[buffer(0)]], constant StageU& U [[buffer(1)]]) {
    StageVtx x = v[iid];
    float4 c = U.viewProj * float4(x.pos, 1.0);
    return stage_point_vertex(vid, c, x.data.x * U.dpr, x.color, x.data, U);
}
fragment float4 point_fs(PointOut in [[stage_in]]) {
    float m = stage_point_mask(in.uv, in.size, in.data.y);
    return stage_premul(float4(in.color.rgb, in.color.a * m));
}

// ------------------------------------------------------------ post
struct PostOut { float4 position [[position]]; float2 uv; };

/// full-screen triangle; uv (0,0) = top-left of the pass viewport
vertex PostOut post_vs(uint vid [[vertex_id]]) {
    const float2 P[3] = {float2(-1, -1), float2(3, -1), float2(-1, 3)};
    PostOut o;
    o.position = float4(P[vid], 0.0, 1.0);
    o.uv = float2(P[vid].x * 0.5 + 0.5, 0.5 - P[vid].y * 0.5);
    return o;
}
/// composite quad covering U.dst (NDC rect of the stage inside the main pass)
vertex PostOut composite_vs(uint vid [[vertex_id]], constant PostU& U [[buffer(0)]]) {
    const float2 K[6] = {float2(0, 0), float2(1, 0), float2(0, 1), float2(1, 0), float2(1, 1), float2(0, 1)};
    float2 k = K[vid];
    PostOut o;
    o.position = float4(mix(U.dst.x, U.dst.z, k.x), mix(U.dst.y, U.dst.w, k.y), 0.0, 1.0);
    o.uv = float2(k.x, k.y);
    return o;
}

constexpr sampler sl(filter::linear, address::clamp_to_edge);

inline float3 tapS(texture2d<float> t, float2 uv, float2 mx) { return t.sample(sl, min(uv, mx)).rgb; }
inline float3 trailTap(texture2d<float> tr, float2 p, constant PostU& U) {
    if (U.tGain <= 0.0) return float3(0.0);
    return tr.sample(sl, min(p * U.tScale, U.tMax)).rgb * U.tGain;
}

fragment float4 prefilter_fs(PostOut in [[stage_in]], texture2d<float> src [[texture(0)]], texture2d<float> trail [[texture(2)]], constant PostU& U [[buffer(0)]]) {
    float2 uv = in.uv * U.scale;
    float3 c = tapS(src, uv, U.maxUv) * 0.5 + (tapS(src, uv + U.texel * float2(-1, -1), U.maxUv) + tapS(src, uv + U.texel * float2(1, -1), U.maxUv)
              + tapS(src, uv + U.texel * float2(-1, 1), U.maxUv) + tapS(src, uv + U.texel * float2(1, 1), U.maxUv)) * 0.125;
    c += trailTap(trail, in.uv, U);
    float br = max(c.r, max(c.g, c.b));
    float soft = clamp(br - U.threshold + U.knee, 0.0, 2.0 * U.knee); soft = soft * soft / (4.0 * U.knee + 1e-4);
    float contrib = max(soft, br - U.threshold) / max(br, 1e-4);
    return float4(c * contrib, 1.0);
}

fragment float4 down_fs(PostOut in [[stage_in]], texture2d<float> src [[texture(0)]], constant PostU& U [[buffer(0)]]) {
    float2 uv = in.uv * U.scale;
    float3 c = tapS(src, uv, U.maxUv) * 4.0;
    c += tapS(src, uv + U.texel * float2(-1.0, -1.0), U.maxUv); c += tapS(src, uv + U.texel * float2(1.0, -1.0), U.maxUv);
    c += tapS(src, uv + U.texel * float2(-1.0, 1.0), U.maxUv);  c += tapS(src, uv + U.texel * float2(1.0, 1.0), U.maxUv);
    return float4(c / 8.0, 1.0);
}

fragment float4 up_fs(PostOut in [[stage_in]], texture2d<float> src [[texture(0)]], constant PostU& U [[buffer(0)]]) {
    float2 uv = in.uv * U.scale;
    float2 d = U.texel * U.radius; float3 c = float3(0.0);
    c += tapS(src, uv + float2(-d.x * 2.0, 0.0), U.maxUv); c += tapS(src, uv + float2(-d.x, d.y), U.maxUv) * 2.0;
    c += tapS(src, uv + float2(0.0, d.y * 2.0), U.maxUv); c += tapS(src, uv + float2(d.x, d.y), U.maxUv) * 2.0;
    c += tapS(src, uv + float2(d.x * 2.0, 0.0), U.maxUv); c += tapS(src, uv + float2(d.x, -d.y), U.maxUv) * 2.0;
    c += tapS(src, uv + float2(0.0, -d.y * 2.0), U.maxUv); c += tapS(src, uv + float2(-d.x, -d.y), U.maxUv) * 2.0;
    return float4(c / 12.0, 1.0);
}

fragment float4 zero_fs(PostOut in [[stage_in]]) { return float4(0.0); }

inline float hcomp(float2 p) { float3 p3 = fract(float3(p.xyx) * .1031); p3 += dot(p3, p3.yzx + 33.33); return fract((p3.x + p3.y) * p3.z); }
inline float3 rolloff(float3 c) { const float k = 0.78; float3 over = max(c - k, 0.0); return min(c, float3(k)) + (1.0 - k) * (1.0 - exp(-over / (1.0 - k))); }

fragment float4 composite_fs(PostOut in [[stage_in]], texture2d<float> scene [[texture(0)]], texture2d<float> bloom [[texture(1)]],
                             texture2d<float> trail [[texture(2)]], constant PostU& U [[buffer(0)]]) {
    float2 uv = in.uv; float2 cc = uv - 0.5;
    float r2 = dot(cc, cc);
    // subtle chromatic fringe toward the edges, defined in OUTPUT pixels (~caPx at the corners)
    float2 off = cc * (4.0 * r2) * U.caPx / U.res * U.sScale;
    float2 su = uv * U.sScale;
    float3 col;
    col.r = scene.sample(sl, min(su + off, U.sMax)).r;
    col.g = scene.sample(sl, min(su, U.sMax)).g;
    col.b = scene.sample(sl, min(su - off, U.sMax)).b;
    col += trailTap(trail, uv, U);
    float3 bl = bloom.sample(sl, min(uv * U.bScale, U.bMax)).rgb;
    col += bl * U.bloomK;
    col *= U.exposure;
    col = rolloff(col);
    col *= mix(1.0, 0.58, smoothstep(0.12, 0.62, r2 * 1.35));
    float g = hcomp(in.position.xy + fract(U.time * 7.13) * 917.0) - 0.5;
    col += g * (0.022 + 0.035 * dot(col, float3(0.333)));
    col = max(col, float3(0.0)) + float3(0.012);
    return float4(col, 1.0);
}
