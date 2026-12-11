// =====================================================================
// Stage shader header (the Metal twin of PL.GLSL.HEAD + the PL.gfx
// primitive templates of js/stage/gl.js). #include "StageCommon.h".
//
// Conventions
//  * U.viewProj is the web build's GL-convention matrix (clip z in -w..w), so
//    ported shader maths (depth cues from c.z / c.w …) stay identical. Every
//    vertex function must pass its final clip position through gl2mtl().
//  * Fragment outputs are premultiplied (rgb * a, a), as in the web build.
//  * Buffers: 0 = instance / vertex data, 1 = StageU, 2+ = module uniforms / data.
// =====================================================================
#ifndef StageCommon_h
#define StageCommon_h

#include <metal_stdlib>
#include "ShaderTypes.h"
using namespace metal;

#define TAU 6.28318530718
#define PI 3.14159265359

inline float4 gl2mtl(float4 c) { return float4(c.x, c.y, 0.5 * (c.z + c.w), c.w); }

inline float hash11(float p) { p = fract(p * .1031); p *= p + 33.33; p *= p + p; return fract(p); }
inline float hash21(float2 p) { float3 p3 = fract(float3(p.xyx) * .1031); p3 += dot(p3, p3.yzx + 33.33); return fract((p3.x + p3.y) * p3.z); }
inline float2 rot2(float2 p, float a) { float c = cos(a), s = sin(a); return float2(c * p.x - s * p.y, s * p.x + c * p.y); }
/// GLSL mod (x - y * floor(x / y)), unlike fmod for negative x
inline float glmod(float x, float y) { return x - y * floor(x / y); }
inline float2 glmod(float2 x, float y) { return x - y * floor(x / y); }
inline float3 glmod(float3 x, float y) { return x - y * floor(x / y); }

// ------------------------------------------------------------ Lines (screen-space width, AA)
struct LineOut {
    float4 position [[position]];
    float4 color;      // straight alpha
    float4 data;       // (t, widthPx, seed, param)
    float edge;        // -1..1 across the line
    float halfW;
    float cov;
};

/// vid 0..5 -> (end, side) of the segment quad
inline LineOut stage_line_vertex(uint vid, float3 p0, float3 p1, float4 c0, float4 c1, float4 d0, float4 d1, constant StageU& U) {
    const uint ends[6] = {0, 0, 1, 0, 1, 1};
    const float sides[6] = {-1, 1, -1, 1, 1, -1};
    uint end = ends[vid];
    float side = sides[vid];
    float4 q0 = U.viewProj * float4(p0, 1.0);
    float4 q1 = U.viewProj * float4(p1, 1.0);
    float w0 = max(q0.w, 1e-4), w1 = max(q1.w, 1e-4);
    float2 s0 = q0.xy / w0 * 0.5 * U.res, s1 = q1.xy / w1 * 0.5 * U.res;
    float2 dir = s1 - s0; float len = length(dir);
    dir = len > 1e-6 ? dir / len : float2(1.0, 0.0);
    float2 nrm = float2(-dir.y, dir.x);
    float4 d = end ? d1 : d0;
    float wpx = d.y * U.dpr * U.widthScale;
    float drawW = max(wpx, 1.0);
    LineOut o;
    o.halfW = drawW * 0.5 + 1.0;
    o.cov = min(wpx, 1.0);
    float4 c = end ? q1 : q0;
    c.xy += nrm * side * o.halfW / (0.5 * U.res) * c.w;
    o.edge = side;
    o.color = end ? c1 : c0;
    o.data = d;
    o.position = gl2mtl(c);
    return o;
}
/// final AA + premultiply (call with the module's shaded colour)
inline float4 stage_line_fragment(LineOut in, float4 c) {
    float dpx = abs(in.edge) * in.halfW;
    float aa = clamp(in.halfW - 0.5 - dpx, 0.0, 1.0);
    float a = c.a * aa * in.cov;
    if (a <= 0.0005) return float4(0.0);
    return float4(c.rgb * a, a);
}

// ------------------------------------------------------------ ThinLines (1 device px, GL_LINES)
struct ThinOut {
    float4 position [[position]];
    float4 color;
    float4 data;
};

// ------------------------------------------------------------ Points (sprites as instanced quads)
struct PointOut {
    float4 position [[position]];
    float4 color;
    float4 data;       // (size css px, shape, seed, param)
    float2 uv;         // -1..1 over the sprite incl. the 1px AA margin, rescaled like gl_PointCoord
    float size;        // device px
};

/// corner vid 0..5 of a sprite of `sizePx` device px at clip position c
inline PointOut stage_point_vertex(uint vid, float4 c, float sizePx, float4 color, float4 data, constant StageU& U) {
    const float2 corners[6] = {float2(-1, -1), float2(1, -1), float2(-1, 1), float2(1, -1), float2(1, 1), float2(-1, 1)};
    float2 k = corners[vid];
    PointOut o;
    float sz = max(1.0, sizePx);
    float ext = (sz + 2.0) * 0.5;
    c.xy += k * ext / (0.5 * U.res) * c.w;
    o.position = gl2mtl(c);
    o.uv = k * (sz + 2.0) / sz;
    o.size = sz;
    o.color = color;
    o.data = data;
    return o;
}
/// shape mask: 0 disc · 1 ring · 2 square · 3 square outline · 4 soft glow
inline float stage_point_mask(float2 uv, float size, float shape) {
    float px = 2.0 / size;
    float m = 0.0;
    float r = length(uv);
    if (shape < 0.5) m = 1.0 - smoothstep(1.0 - px, 1.0 + px, r);
    else if (shape < 1.5) { float ring = max(0.18, 1.6 * px); m = (1.0 - smoothstep(1.0 - px, 1.0 + px, r)) * smoothstep(1.0 - ring - px, 1.0 - ring + px, r); }
    else if (shape < 2.5) { float q = max(abs(uv.x), abs(uv.y)); m = 1.0 - smoothstep(1.0 - px, 1.0 + px, q); }
    else if (shape < 3.5) { float q = max(abs(uv.x), abs(uv.y)); float ring = max(0.2, 1.6 * px); m = (1.0 - smoothstep(1.0 - px, 1.0 + px, q)) * smoothstep(1.0 - ring - px, 1.0 - ring + px, q); }
    else { m = exp(-r * r * 3.5); }
    return m;
}
inline float4 stage_premul(float4 c) {
    if (c.a <= 0.0005) return float4(0.0);
    return float4(c.rgb * c.a, c.a);
}

#endif
