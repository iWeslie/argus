// Shared CPU / GPU layouts (bridging header for Swift, #included by the .metal files).
#ifndef ShaderTypes_h
#define ShaderTypes_h

#include <simd/simd.h>

#ifdef __METAL_VERSION__
#define PL_CONST constant
#else
#define PL_CONST
#endif

// ------------------------------------------------------------ 2D canvas
// kind: 0 solid · 1 text (glyph atlas .r) · 2 image (texture 1) · 3 AA line (uv.x = signed dist px, uv.y = half width,
//       p.x = coverage) · 4 AA disc (uv = offset px, p.x = radius) · 5 AA ring (uv = offset px, p.x = radius, p.y = half width)
//       · 6 pattern (texture 1, repeat; uv in pattern units)
typedef struct {
    vector_float2 pos;     // device px of the render target
    vector_float2 uv;
    vector_float2 p;
    uint32_t color;        // premultiplied RGBA8, r in the low byte
    uint32_t kind;
} V2D;

typedef struct {
    vector_float2 viewport;   // render target size, device px
    vector_float2 pad;
} U2D;

// ------------------------------------------------------------ stage (shared uniforms, PL.GLSL.HEAD)
typedef struct {
    matrix_float4x4 viewProj;
    vector_float2 res;        // scene render size, device px
    float time;               // simulation seconds (PL.time.t)
    float rtime;              // real seconds (never pauses)
    float dpr;                // device px per CSS px (after quality scaling)
    float ringRot;            // PL.sim.ringRot
    float pxWorld;            // world units per device px at the camera target
    float widthScale;         // line width multiplier (module-set, default 1)
    vector_float3 eye;        // camera position (world)
    float trailPass;          // 1 while drawing into the long-exposure buffer
} StageU;

// screen-space AA line segment (PL.gfx.Lines): one instance per segment
typedef struct {
    vector_float3 p0;
    float t0;                 // data.x at p0
    vector_float3 p1;
    float t1;                 // data.x at p1
    vector_float4 c0;         // rgba at p0 (straight alpha)
    vector_float4 c1;
    float w0;                 // width CSS px at p0
    float w1;
    float seed;
    float param;
} LineSeg;

// 1-px line vertex (PL.gfx.ThinLines) / point sprite (PL.gfx.Points)
typedef struct {
    vector_float3 pos;
    float pad0;
    vector_float4 color;
    vector_float4 data;       // lines: (t, 1, seed, param) · points: (size css px, shape, seed, param)
} StageVtx;

// post-processing pass constants
typedef struct {
    vector_float2 scale;      // valid-region scale of the source (uv * scale)
    vector_float2 maxUv;      // clamp taps inside the valid region
    vector_float2 texel;      // tap offset in uv
    float threshold;
    float knee;
    float radius;
    float bloomK;
    float exposure;
    float caPx;
    vector_float2 res;        // output size, device px
    float time;
    float tGain;              // long-exposure gain (0 = off)
    vector_float2 tScale;     // trail valid-region scale
    vector_float2 tMax;
    vector_float2 sScale;     // composite: scene valid region
    vector_float2 sMax;
    vector_float2 bScale;     // composite: bloom valid region
    vector_float2 bMax;
    vector_float4 dst;        // composite: destination rect in NDC (x0, y0, x1, y1)
} PostU;

#endif
