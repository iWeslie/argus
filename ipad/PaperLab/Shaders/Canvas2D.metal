// 2D canvas renderer (Render/Canvas2D.swift): one uber-shader for every Canvas-2D primitive.
#include <metal_stdlib>
#include "ShaderTypes.h"
using namespace metal;

struct V2DOut {
    float4 position [[position]];
    float4 color;          // premultiplied
    float2 uv;
    float2 p;
    uint kind [[flat]];
};

vertex V2DOut c2d_vs(uint vid [[vertex_id]],
                     const device V2D* v [[buffer(0)]],
                     constant U2D& U [[buffer(1)]]) {
    V2D x = v[vid];
    V2DOut o;
    float2 ndc = float2(x.pos.x / U.viewport.x * 2.0 - 1.0, 1.0 - x.pos.y / U.viewport.y * 2.0);
    o.position = float4(ndc, 0.0, 1.0);
    o.color = unpack_unorm4x8_to_float(x.color);
    o.uv = x.uv;
    o.p = x.p;
    o.kind = x.kind;
    return o;
}

constexpr sampler sLin(filter::linear, address::clamp_to_edge);
constexpr sampler sNear(filter::nearest, address::clamp_to_edge);
constexpr sampler sRep(filter::linear, address::repeat);

fragment float4 c2d_fs(V2DOut in [[stage_in]],
                       texture2d<float> glyphs [[texture(0)]],
                       texture2d<float> img [[texture(1)]]) {
    float4 c = in.color;
    switch (in.kind) {
        case 0u: return c;
        case 1u: {
            float a = in.p.x > 0.5 ? glyphs.sample(sLin, in.uv).r : glyphs.sample(sNear, in.uv).r;
            return c * a;
        }
        case 2u: {
            float4 t = in.p.x > 0.5 ? img.sample(sNear, in.uv) : img.sample(sLin, in.uv);
            return t * c.a;                       // images are premultiplied; colour carries globalAlpha only
        }
        case 3u: {
            float cov = clamp(in.uv.y + 0.5 - abs(in.uv.x), 0.0, 1.0);
            return c * (cov * in.p.x);
        }
        case 4u: {
            float r = length(in.uv);
            return c * clamp(in.p.x + 0.5 - r, 0.0, 1.0);
        }
        case 5u: {
            float r = length(in.uv);
            return c * clamp(in.p.y + 0.5 - abs(r - in.p.x), 0.0, 1.0);
        }
        case 6u: {
            float4 t = img.sample(sRep, in.uv);
            return t * c.a;
        }
        default: return c;
    }
}

// stencil-only pass for non-convex fills (colour writes masked off by the pipeline)
fragment float4 c2d_stencil_fs(V2DOut in [[stage_in]]) { return float4(0.0); }
