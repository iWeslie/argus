/* =====================================================================
   ARGUS — stage module 'streaks' (order 10)
   The radial fiber-optic light field outside the turntable ("光纤效果").

   The field is a skyline of 64 WEDGES, one per paper sector: every streak
   belongs to exactly one paper, its length comes from that paper's
   throughput (smoothed PL.sim.spectrum of its 4 bins + progress), wedges
   have near-flat tops (per-sector block structure, +-6% raggedness, rare
   outliers), thin dark gutters at the sector edges and the paper's pale
   tint (match green / build+validate lavender / review pink).

   Layers (all additive, all instanced quads built in the vertex shader,
   nothing is rebuilt per frame — only two tiny float textures change):
     wash    one annulus mesh: per-angle volumetric light, the glowing slit
             right outside the outer rail, the VALIDATE refresh beam
     haze    768 very wide, very faint gaussian streaks (12 per sector)
     fibers  ~150 hairline fibers reaching R_STREAK1 with slow packets
     main    7168 thin streaks (0.6–1.6 px): bright heads at the tips,
             barcode dashes, data packets drifting outward past the tips

   Energy budget: line coverage is compensated by the on-screen spacing of
   neighbouring streaks (comp), and every interaction boost (burst, select,
   charge) is scaled by comp too, so dense on-screen regions never sum into
   a white slab. A landing is signalled by sparse marks — more and brighter
   heads, packets and a dash train racing out of that one sector — not by
   body gain.
   Depth: line width grows and per-pixel intensity softens toward the
   camera (pseudo depth of field), so tilted shots read as 3D.

   Data:   uSpec  256x1 RGBA32F  r smoothed spectrum (ring-local) g profile b heat a live spectrum
           uPaper  64x4 RGBA32F  row0 landT, outcomeT, outcomeKind, highlight
                                 row1 tint.rgb, tint amount
                                 row2 dispatchT, travel, completeT, heat
                                 row3 throughput v, refresh-beam pass time, progress, landing gain
   Events: plug (fibers.js: the bundle reaches the rail -> burst + dash train out of that one
           sector, starting at the exact landing time; dispatch 1 / off-screen rail 0.8 / probe 0.6;
           ambient bundles don't fire), land (fallback when no plug follows), outcome (pink/green flicker),
           complete (small echo), dispatch (sector charges up until land),
           select/hover + PL.stage.selected/hover (+ pointer over the field)
   VALIDATE: a refresh beam sweeps the full ring once per phase; each wedge
           collapses as it passes and regrows to its new length; the ring
           re-types the card behind it (PL.streaks.scan).
   Trails: drawTrail(stage) feeds the moving marks (packets, the dash train,
           a faint echo of the heads) into gl.js's long-exposure buffer.
   Time:   everything runs on PL.sim.t (the clock land/outcome events use).
   ===================================================================== */
(function () {
  'use strict';
  const PL = window.PL;
  const TAU = PL.TAU;
  const W = PL.WORLD;
  const SEG = 64;

  const N_MAIN = 7168;
  const HAZE_PER = 12;
  const N_HAZE = SEG * HAZE_PER;
  const N_FIBER = 152;
  const WASH_SEG = 1024;

  const st = {
    landT: new Float32Array(SEG).fill(-1e4),
    landG: new Float32Array(SEG).fill(1),   // gain of the last landing (dispatch 1, off-screen rail 0.8, probe 0.6)
    plugT: new Float32Array(SEG).fill(-1e4),  // last 'plug' from fibers.js (sim t)
    landPend: new Float32Array(SEG).fill(-1e4), // sim 'land' still waiting for its fiber to plug in
    outT: new Float32Array(SEG).fill(-1e4),
    outKind: new Float32Array(SEG),
    compT: new Float32Array(SEG).fill(-1e4),
    dispT: new Float32Array(SEG).fill(-1e4),
    travel: new Float32Array(SEG).fill(1.4),
    hl: new Float32Array(SEG),          // smoothed highlight weight
    tint: new Float32Array(SEG * 4),    // smoothed tint rgb + amount
    v: new Float32Array(SEG),           // per-paper throughput (drives wedge length + brightness)
    secJ: new Float32Array(SEG),        // per-sector mean length jitter (from the generator)
    busSel: -1, busHover: -1,
    spec: null,                         // temporally smoothed spectrum (lengths glide, never jitter)
  };
  // VALIDATE refresh beam: world angle a, progress k (0..1 of one revolution), t[i] = sim time it passed paper i
  const scan = { on: false, fade: 0, a: 0, a0: 0, k: 0, t: new Float32Array(SEG).fill(-1e4), passed: new Uint8Array(SEG) };

  let gl, progMain, progHaze, progFiber, progWash, progTrail;
  let vaoMain, vaoHaze, vaoFiber, vaoWash, vaoTrail;
  let texSpec, texPaper;
  const specData = new Float32Array(256 * 4);
  const layersOn = { wash: true, haze: true, fiber: true, main: true };
  const mix = [1, 1, 1, 1];   // main layer component gains (PL.streaks.mix): body, heads, packets, dash train
  const paperData = new Float32Array(SEG * 4 * 4);

  /* ================================================================ GLSL */
  const COMMON = `
uniform sampler2D uSpec;
uniform sampler2D uPaper;
uniform float uSimT;
uniform float uR0;
uniform float uR1;
uniform float uGain;
uniform float uVh;
vec4 specAt(float aL){
  float x = aL * (256.0 / TAU) - 0.5;
  float i0 = floor(x); float f = x - i0;
  int a = int(mod(i0, 256.0)); int b = int(mod(i0 + 1.0, 256.0));
  return mix(texelFetch(uSpec, ivec2(a, 0), 0), texelFetch(uSpec, ivec2(b, 0), 0), f);
}
vec4 paperRow(int p, int row){ return texelFetch(uPaper, ivec2((p + 64) % 64, row), 0); }
float burstEnv(float age){ return age < 0.0 ? 0.0 : (1.0 - exp(-age * 22.0)) * exp(-age * 1.05); }
float flick(float age){ return (age < 0.0 || age > 2.6) ? 0.0 : exp(-age * 1.55) * (0.62 + 0.38 * cos(age * 29.0)); }
/* wedge length (fraction of the field) for a paper throughput v: a cold paper still reaches ~45%, hot ones the field end
   (keep in sync with LEN_K below) */
float lenK(float v){ return 0.34 + 0.66 * pow(clamp(v, 0.0, 1.4), 0.8); }
/* VALIDATE refresh: the wedge collapses as the beam passes, then regrows to its new length */
float scanLen(float age){ return (age < 0.0 || age > 1.0) ? 1.0 : 0.05 + 0.95 * smoothstep(0.0, 0.95, age); }
float scanFlash(float age){ return (age < 0.0 || age > 2.0) ? 0.0 : smoothstep(0.0, 0.15, age) * exp(-age * 2.4); }
/* sector interaction for ring-local angle aL. bw = neighbour blend width (sector units; 0 = own sector only).
   Bursts, shocks and dispatch charge stay (mostly) one sector wide. */
struct Sector { float burst; float front; float shock; float hl; vec4 outc; vec4 tint; float charge; float v; float scan; float sflash; };
Sector sectorAt(float aL, float bw){
  Sector s; s.burst = 0.0; s.front = 99.0; s.shock = 0.0; s.hl = 0.0; s.outc = vec4(0.0); s.tint = vec4(0.0); s.charge = 0.0;
  s.v = 0.0; s.scan = 0.0; s.sflash = 0.0;
  float x = fract(aL / TAU) * 64.0;
  int p = int(floor(x)); float f = fract(x);
  float wsum = 0.0;
  for (int k = -1; k <= 1; k++){
    float w = k == 0 ? 1.0 : (bw <= 0.0 ? 0.0 : (k < 0 ? 1.0 - smoothstep(0.0, bw, f) : 1.0 - smoothstep(0.0, bw, 1.0 - f)));
    if (w <= 0.0) continue;
    float own = k == 0 ? 1.0 : 0.35;
    int q = p + k;
    vec4 r0 = paperRow(q, 0), r1 = paperRow(q, 1), r2 = paperRow(q, 2), r3 = paperRow(q, 3);
    float age = uSimT - r0.x;
    float g = r3.w;                  // landing gain (plug kind / visibility, see 'plug')
    s.burst = max(s.burst, w * own * (g * burstEnv(age) + 0.35 * burstEnv((uSimT - r2.z) * 1.6)));
    float dc = f - float(k) - 0.5;   // distance (in sectors) to this paper's centre: the shock is centre-weighted
    float sa = (age < 0.0 || age > 1.9) ? 0.0 : g * own * exp(-dc * dc / 0.16) * smoothstep(0.0, 0.2, age) * (1.0 - smoothstep(0.95, 1.9, age));
    if (sa > s.shock){ s.shock = sa; s.front = (uR1 - uR0 + 0.25) * (1.0 - pow(1.0 - clamp(age / 1.55, 0.0, 1.0), 2.1)); }
    s.hl = max(s.hl, w * r0.w);
    float fo = w * flick(uSimT - r0.y);
    if (fo > s.outc.a){ s.outc = vec4(r0.z > 0.5 ? vec3(0.913, 0.647, 0.690) : vec3(0.663, 0.859, 0.753), fo); }
    s.tint += vec4(r1.rgb, r1.a) * w;
    s.v += r3.x * w;
    float sg = uSimT - r3.y;
    s.scan += scanLen(sg) * w;
    s.sflash = max(s.sflash, w * scanFlash(sg));
    wsum += w;
    // dispatch in flight toward this paper: the sector charges up until the fiber lands
    float da = uSimT - r2.x;
    if (da >= 0.0 && da < r2.y + 0.05) s.charge = max(s.charge, w * own * smoothstep(0.0, r2.y, da));
  }
  float iw = 1.0 / max(wsum, 1e-3);
  s.tint *= iw; s.v *= iw; s.scan *= iw;
  return s;
}
`;

  /* ---------------------------------------------------------------- instanced streak vertex shader (all 3 layers) */
  const VS = (layer) => PL.GLSL.HEAD + `
#define LAYER ${layer}
${COMMON}
uniform float uN;
uniform float uCamDist;
in vec2 aCorner;   // x 0..1 along, y -1/1 across
in vec4 aI0;       // angle (ring-local), start offset, length factor, width (css px; haze: world)
in vec4 aI1;       // brightness, kind (1 primary), hue jitter, seed
in vec4 aI2;       // main/haze: local angular density relative to the mean, sector, sector-local position, -
out vec2 vDL;      // distance from start (world), body length
out float vEdge; out float vHalf; out float vCov; out float vSoft;
out vec4 vCol;     // tint rgb, body intensity
out vec4 vHead;    // head len, head offset, head intensity, seed
out vec4 vPk;      // packet speed, packet prob, packet intensity, tail length
out vec4 vDash2;   // second dash len, gap, amount, cell size
out vec4 vShock;   // front, amp, width, burst body
out vec3 vHot;     // head colour (whiter than the body)
void main(){
  float aL = aI0.x, rOff = aI0.y, lenF = aI0.z, wIn = aI0.w;
  float bright = aI1.x, kind = aI1.y, hueJ = aI1.z, seed = aI1.w;
  vec4 S = specAt(aL);
#if LAYER == 1
  Sector sec = sectorAt(aL, 0.18);
#else
  Sector sec = sectorAt(aL, 0.0);
#endif
  float v = sec.v;
  float sp = clamp(S.r * 1.45, 0.0, 1.8);                        // per-bin value: only a +-8% texture on the wedge
  float sf = clamp(mix(v, S.a * 1.45, 0.3), 0.0, 1.8);           // brightness: the paper's throughput + a little live flicker
  float sb = sf / (1.0 + 0.3 * sf) * 1.3;                        // saturating response (hot sectors glow, never clip)
  float heat = S.b;
  float hs = heat / (0.6 + heat);                                // saturating recent-activity (a land adds +1 heat)
  float burst = sec.burst;
  float rS = uR0 + rOff;
  float Lm = uR1 - rS;
  float breathe = 0.97 + 0.03 * sin(uSimT * (0.35 + 1.1 * seed) + seed * 53.0);
#if LAYER == 2
  float L = Lm * lenF;
#else
  float L = Lm * lenK(v) * lenF * (1.0 + 0.16 * clamp(sp - v, -0.5, 0.5)) * breathe;
#endif
  L *= (1.0 + 0.08 * burst + 0.06 * sec.hl + 0.05 * sec.charge) * sec.scan;
  L = clamp(L, 0.004, Lm + 0.3);
#if LAYER == 0
  float tail = (0.10 + 0.22 * fract(seed * 7.31)) * (1.0 - 0.75 * smoothstep(2.4, 6.2, uVh));
  // head geometry (needed for the quad extent: detached heads sit beyond the tip)
  float hlen = (0.012 + 0.055 * fract(seed * 41.7) * fract(seed * 13.9)) * (0.7 + 0.6 * min(sf, 1.2));
  float detached = step(0.72, fract(seed * 5.13));
  float hoff = detached * (hlen + 0.006 + 0.05 * fract(seed * 77.7));
  float span = L + max(tail, hoff + 0.01);
#else
  float tail = 0.0;
  float span = L;
#endif
  float front = sec.front;
#if LAYER == 0
  front *= 0.8 + 0.34 * fract(seed * 53.13);   // packets race at slightly different speeds: ragged front
#endif
  if (sec.shock > 0.01) span = max(span, front + 0.14);

  float a = aL + uRingRot;
  vec2 dir = vec2(cos(a), sin(a));
  vec4 c0 = uViewProj * vec4(dir * rS, 0.0, 1.0);
  vec4 c1 = uViewProj * vec4(dir * (rS + span), 0.0, 1.0);
  float w0 = max(c0.w, 1e-4), w1 = max(c1.w, 1e-4);
  vec2 s0 = c0.xy / w0 * 0.5 * uRes, s1 = c1.xy / w1 * 0.5 * uRes;
  vec2 sd = s1 - s0; float lenPx = length(sd);
  sd = lenPx > 1e-5 ? sd / lenPx : vec2(1.0, 0.0);
  vec2 nrm = vec2(-sd.y, sd.x);
  float pxPerW = lenPx / span;                       // device px per world unit (radial)
  float rHere = rS + aCorner.x * span;
  // density compensation: how far apart (device px) neighbouring streaks of this tier are here
  float nEff = LAYER == 0 ? (kind > 0.5 ? uN * 0.3 : uN * 0.7) : uN;
#if LAYER == 0
  float spacing = TAU * rHere / nEff * pxPerW / pow(max(aI2.x, 0.2), 0.8);
#else
  float spacing = TAU * rHere / nEff * pxPerW;
#endif
  float zoomOut = smoothstep(2.4, 6.2, uVh);
  // depth cue: nearer than the camera target -> wider and softer per pixel, farther -> thinner and dimmer
  float dk = uCamDist / max(length(uEye - vec3(dir * rHere, 0.0)), 1e-3);
  float wS = clamp(pow(dk, 1.15), 0.6, 2.2);
  float dI = min(1.0, pow(dk, 0.6)) * inversesqrt(wS);

#if LAYER == 1
  float wpx = clamp(wIn * pxPerW / uDpr, 6.0, 24.0) * uDpr;
  float comp = clamp(spacing / (wpx * 0.45), 0.06, 1.0);
  vHalf = wpx * 0.5; vCov = 1.0; vSoft = 1.0;
  dI = 1.0;
#else
  float wpx = wIn * uDpr * mix(1.0, 0.85, zoomOut) * wS;
  float comp = clamp(spacing / (2.6 * uDpr), 0.03, 1.0);
  float drawW = max(wpx, 1.0);
  vSoft = 1.0 + 1.4 * smoothstep(1.12, 1.7, dk);   // near lines: a wider falloff (pseudo depth of field)
  vHalf = drawW * 0.5 + vSoft * 0.5 + 0.5; vCov = min(wpx, 1.0);
#endif

  vec4 c = aCorner.x < 0.5 ? c0 : c1;
  c.xy += nrm * aCorner.y * vHalf / (0.5 * uRes) * c.w;
  gl_Position = c;
  vEdge = aCorner.y;
  vDL = vec2(aCorner.x * span, L);

  // colour: per-paper tint (stage / result / hue), per-streak jitter, outcome flicker, refresh flash
  vec3 tcol = sec.tint.rgb;
  float tam = sec.tint.a * (0.55 + 0.9 * hueJ);
#if LAYER == 1
  tam = min(1.0, tam * 1.6 + 0.06);
#endif
  tam = min(1.0, tam * (1.0 + 1.2 * sec.sflash));
  vec3 col = mix(vec3(1.0), tcol, clamp(tam, 0.0, 1.0));
  col = mix(col, sec.outc.rgb * 1.25, sec.outc.a * 0.85);
  float lumBoost = 1.0 + 0.15 * sec.outc.a;   // the outcome reads through its colour, not a brightness jump
  vHot = mix(col, vec3(1.0), 0.55);

  float hl = sec.hl;
  float gain = uGain * lumBoost * dI;
#if LAYER == 0
  // hot papers read through length, more heads and packets — the body's own gain is kept shallow so a
  // busy wedge stays a field of separate lines (hottest wedge ~1.5x the median, not a white slab)
  float body = bright * (0.29 + 0.27 * pow(sb, 1.1)) * (1.0 + 0.12 * hs);
  // interaction boosts are budgeted by comp: they shrink where lines are already dense on screen
  body *= 1.0 + comp * (0.3 * hl + 0.3 * sec.charge + 0.35 * sec.sflash);
  // close-up LOD: the dense fill tier recedes so the primary comb reads crisp, with black between lines
  if (kind < 0.5) body *= mix(1.0, 0.38, smoothstep(0.7, 1.7, spacing / uDpr));
  vCol = vec4(col, body * comp * gain);
  float bodyBurst = vCol.a * 0.08 * burst;  // a little light released behind the dash train
  // heads: bright dash at the tip — more of them where the paper is hot, landing or being refreshed
  float headP = 0.08 + 0.42 * smoothstep(0.35, 1.3, sf) + 0.34 * hs + 0.45 * burst + 0.25 * hl + 0.6 * sec.sflash;
  float hh = fract(seed * 917.31);
  float headAmt = smoothstep(hh - 0.08, hh + 0.08, headP) * (kind > 0.5 ? 1.0 : 0.55);
  float compH = clamp(comp * 1.6, 0.05, 1.0);
  vHead = vec4(hlen, hoff, headAmt * (0.75 + 0.75 * fract(seed * 3.77)) * (0.55 + 0.6 * sb) * (1.0 + 0.5 * burst + 0.4 * sec.sflash) * compH * gain, seed);
  // second dash of the "barcode" (behind the head)
  float has2 = step(0.62, fract(seed * 19.3)) * headAmt;
  vDash2 = vec4(hlen * (0.4 + 0.9 * fract(seed * 23.1)), 0.006 + 0.03 * fract(seed * 29.7), has2, 0.07 + 0.08 * fract(seed * 31.7));
  // packets drifting outward along the streak and past its tip
  float pr = clamp(0.008 + 0.06 * pow(sf, 3.0) + 0.14 * hs + 0.3 * burst + 0.2 * sec.charge, 0.0, 0.36) * (kind > 0.5 ? 1.0 : 0.25);
  float spd = 0.02 + 0.10 * fract(seed * 61.3) * fract(seed * 61.3) + step(0.93, fract(seed * 97.1)) * 0.28;
  vPk = vec4(spd, pr, (0.5 + 0.45 * fract(seed * 11.1)) * compH * gain * (1.0 + 0.35 * burst), tail);
  vShock = vec4(front, sec.shock * gain * clamp(comp * 1.3, 0.1, 1.0), 0.035, bodyBurst);
#elif LAYER == 1
  float haze = bright * pow(sb, 1.5) * (1.0 + 0.3 * burst + 0.3 * hl + 0.2 * sec.charge);
  vCol = vec4(col, min(haze * comp * gain * 0.03, 0.02));
  vHead = vec4(0.0, 0.0, 0.0, seed);
  vPk = vec4(0.0); vDash2 = vec4(0.0);
  vShock = vec4(0.0);   // no shock in the haze: wide quads + bloom turned it into a round blob
#else
  float fb = bright * (0.35 + 0.65 * sb) * (1.0 + comp * (1.2 * burst + 0.8 * hl));
  vCol = vec4(col, fb * clamp(comp * 3.0, 0.1, 1.0) * gain * 0.11);
  vHead = vec4(0.0, 0.0, 0.0, seed);
  float spd = 0.05 + 0.16 * fract(seed * 61.3);
  vPk = vec4(spd, 0.0, bright * clamp(comp * 4.0, 0.15, 1.0) * gain * 1.1, 0.0);
  vDash2 = vec4(0.0);
  vShock = vec4(front, sec.shock * 0.4 * gain, 0.06, burst);
#endif
}`;

  const FS = (layer, trail) => PL.GLSL.HEAD + `
#define LAYER ${layer}
#define TRAIL ${trail ? 1 : 0}
uniform float uSimT;
uniform vec4 uMix;   // main layer component gains: body, heads, packets, dash train (1 = normal; debug / tuning)
in vec2 vDL; in float vEdge; in float vHalf; in float vCov; in float vSoft;
in vec4 vCol; in vec4 vHead; in vec4 vPk; in vec4 vDash2; in vec4 vShock; in vec3 vHot;
out vec4 fragColor;
float box(float x, float a, float b, float aa){ return clamp((x - a) / aa + 0.5, 0.0, 1.0) * clamp((b - x) / aa + 0.5, 0.0, 1.0); }
float vnoise(float x, float s){ float i = floor(x), f = fract(x); f = f * f * (3.0 - 2.0 * f); return mix(hash11(i + s), hash11(i + 1.0 + s), f); }
void main(){
  float d = vDL.x, L = vDL.y;
  float aa = max(fwidth(d), 1e-5) * 0.9;
  float seed = vHead.w;
  float u = d / L;
#if LAYER == 1
  // haze: gaussian across, long soft decay along
  float cs = exp(-vEdge * vEdge * 3.2);
  float along = smoothstep(0.0, 0.02, d) * exp(-u * 1.7) * (1.0 - smoothstep(0.55, 1.0, u));
  float I = vCol.a * along;
  if (I * cs <= 0.0004) discard;
  fragColor = vec4(vCol.rgb * I * cs, I * cs);
#else
  float dpx = abs(vEdge) * vHalf;
  float cs = clamp((vHalf - 0.5 - dpx) / vSoft, 0.0, 1.0) * vCov;
  if (cs <= 0.0) discard;
#if LAYER == 2
  // long faint fiber: fades in and out, one slow packet travelling outward
  float body = box(d, 0.0, L, aa) * smoothstep(0.0, 0.18, u) * (1.0 - smoothstep(0.55, 1.0, u));
  body *= 0.7 + 0.3 * vnoise(d * 9.0, seed * 97.0);
  float cyc = 1.25;
  float ppos = fract(uSimT * vPk.x / (L * cyc) + seed) * L * cyc - 0.1 * L;
  float pk = box(d, ppos - 0.03, ppos, aa) * smoothstep(0.0, 0.2, u) * (1.0 - smoothstep(0.8, 1.0, u));
  float sh = vShock.y * exp(-pow((d - vShock.x) / vShock.z, 2.0));
  float I = vCol.a * body;
  vec3 rgb = vCol.rgb * I + vHot * (vPk.z * pk + sh * 0.6);
  float A = I + vPk.z * pk + sh * 0.6;
#else
  // ---- main streak
  // body: brightest near the rail, unevenly lit along its length (fiber grain)
  float body = box(d, 0.0, L, aa) * (0.84 - 0.3 * clamp(u, 0.0, 1.0) + 0.22 * exp(-d / 0.014));
  body *= 0.72 + 0.28 * vnoise(d * 22.0, seed * 131.0);
  body *= smoothstep(0.0, 0.006, d) * 0.85 + 0.15;
  // head: bright segment at (or just beyond) the tip
  float hs = L - vHead.x + vHead.y;
  float head = box(d, hs, hs + vHead.x, aa);
  // barcode: second dash behind the head
  float e2 = hs - vDash2.y;
  float dash2 = vDash2.z * box(d, e2 - vDash2.x, e2, aa);
  // packets: a cell lattice scrolling outward, each cell may carry one dash
  float cell = vDash2.w > 0.0 ? vDash2.w : 0.1;
  float x = (d - mod(uSimT * vPk.x, cell * 512.0)) / cell;
  float ci = floor(x); float fx = (x - ci) * cell;
  float cm = mod(ci, 512.0);
  float h1 = hash11(cm * 1.37 + seed * 917.0);
  float dl = (0.10 + 0.38 * hash11(cm * 2.11 + seed * 433.0)) * cell;
  float off = hash11(cm * 3.07 + seed * 211.0) * (cell - dl);
  float pk = step(h1, vPk.y) * box(fx, off, off + dl, aa);
  float tailEnd = 1.0 + vPk.w / L;
  pk *= smoothstep(0.18, 0.6, u) * (1.0 - smoothstep(1.0, tailEnd, u));
  pk *= 0.6 + 0.4 * hash11(cm * 5.3 + seed * 37.0);
  // dash train after a landing: a band of hot dashes racing outward through this sector
  float sw = vShock.z + 0.05 * clamp(vShock.x, 0.0, 1.5);
  float shEnv = exp(-pow((d - vShock.x) / sw, 2.0));
  float shDash = (0.25 + 0.75 * step(0.5, hash11(floor(d * 34.0 + seed * 3.0) + seed * 71.0))) * (0.3 + 0.7 * step(0.4, fract(seed * 43.7)));
  float sh = vShock.y * shEnv * shDash;
  float wake = 1.0 - smoothstep(vShock.x - 0.05, vShock.x + 0.01, d);
#if TRAIL
  // long-exposure feed: only the moving marks (heads, packets, the dash train)
  float I = 0.0;
  // (gl.js normalises the buffer so a still mark converges to what is drawn: static heads only get a
  // soft half-res echo, moving packets and the dash train smear into long-exposure streaks)
  float Hh = 0.25 * vHead.z * (head + 0.8 * dash2) + 0.75 * vPk.z * pk;
  sh *= 0.6;
#else
  float I = (vCol.a * body + vShock.w * body * wake) * uMix.x;
  float Hh = vHead.z * (head + 0.8 * dash2) * uMix.y + vPk.z * pk * uMix.z;
  sh *= uMix.w;
#endif
  vec3 rgb = vCol.rgb * I + vHot * (Hh + sh * 0.85);
  float A = I + Hh + sh * 0.85;
#endif
  if (A <= 0.0004) discard;
  fragColor = vec4(rgb * cs, A * cs);
#endif
}`;

  /* ---------------------------------------------------------------- wash: one annulus, per-angle light */
  const WASH_VS = PL.GLSL.HEAD + `
${COMMON}
in vec2 aPos;     // x ring-local angle, y 0 inner / 1 outer
out float vA; out float vR;
void main(){
  float r = mix(uR0 - 0.012, uR1 + 0.15, aPos.y);
  float a = aPos.x + uRingRot;
  vA = aPos.x; vR = r;
  gl_Position = uViewProj * vec4(cos(a) * r, sin(a) * r, 0.0, 1.0);
}`;
  const WASH_FS = PL.GLSL.HEAD + `
${COMMON}
uniform vec4 uScan;   // x beam strength (0 off), y beam world angle
in float vA; in float vR;
out vec4 fragColor;
void main(){
  Sector sec = sectorAt(vA, 0.12);
  float sp = clamp(sec.v, 0.0, 1.8);
  float sb = sp / (1.0 + 0.3 * sp) * 1.3;
  float dr = vR - uR0;
  float L = (uR1 - uR0) * lenK(sec.v) * sec.scan * (1.0 + 0.08 * sec.burst);
  float inside = smoothstep(-0.01, 0.0, dr);
  float x = vA * (64.0 / TAU);
  float e = abs(fract(x + 0.5) - 0.5);                  // distance to nearest sector edge (sector units)
  float gut = mix(0.5, 1.0, smoothstep(0.02, 0.09, e)); // the wedges' dark gutters carry into the glow
  float ht = specAt(vA).b;
  float k = 1.0 + 0.1 * sec.burst + 0.4 * sec.hl + 0.25 * sec.charge + 0.2 * ht / (0.6 + ht) + 0.8 * sec.sflash;
  // long-exposure milk: present in every wedge (cold ones too), only gently stronger where the paper is hot
  float glow = (0.15 + 0.85 * pow(sb, 1.3)) * exp(-max(dr, 0.0) / max(0.03, 0.6 * L)) * (1.0 - smoothstep(0.85 * L, 1.25 * L, dr)) * 0.05 * gut;
  float rim = sb * exp(-max(dr, 0.0) / 0.016) * 0.045;
  float sh = sec.shock * exp(-pow((dr - sec.front) / 0.12, 2.0)) * 0.012;
  vec3 col = mix(vec3(1.0), sec.tint.rgb, clamp(sec.tint.a * 1.8 + 0.05, 0.0, 1.0));
  col = mix(col, sec.outc.rgb * 1.2, sec.outc.a * 0.85);
  // selected / hovered paper: dashed hairlines on the sector's two radial edges + a faint veil
  float epx = e / max(fwidth(x), 1e-5);
  float hair = (1.0 - smoothstep(0.35, 1.25, epx)) * step(0.42, fract(dr * 22.0)) * exp(-max(dr, 0.0) / 0.9);
  float hlI = sec.hl * (0.38 * hair + 0.02 * exp(-max(dr, 0.0) / 0.7)) * smoothstep(0.0, 0.01, dr);
  // VALIDATE refresh beam: a hairline radius sweeping the ring + the faint light it leaves behind
  float bI = 0.0;
  if (uScan.x > 0.001) {
    float aw = vA + uRingRot;
    float sd = mod(aw - uScan.y + PI, TAU) - PI;          // signed angle to the beam (rad)
    float bpx = abs(sd) / max(fwidth(vA), 1e-6);
    float behind = mod(aw - uScan.y, TAU);                // swept side (the beam turns clockwise)
    float rf = smoothstep(0.0, 0.04, dr) * (1.0 - smoothstep(uR1 - uR0 - 0.25, uR1 - uR0 + 0.15, dr));
    float along = 1.0 - 0.6 * smoothstep(0.0, uR1 - uR0, dr);   // the write head is brightest at the rail
    bI = uScan.x * rf * (0.55 * along * exp(-bpx * bpx / 1.4) + 0.04 * exp(-bpx / 9.0) + 0.045 * exp(-behind * 6.0) * step(behind, 3.0));
  }
  float I = ((glow + rim) * k + sh) * inside * uGain;
  if (I + hlI + bI <= 0.0003) discard;
  fragColor = vec4(col * I + vec3(hlI + bI), I + hlI + bI);
}`;

  /* ================================================================ instance generation */
  /* Sector structure shared by the main and haze layers: every paper's wedge has 1-2 flat-topped
     blocks, its own brightness character and a thin gutter at both edges. */
  function genSectors() {
    const R = PL.mulberry32(0x5ec7a1);
    const S = [];
    for (let k = 0; k < SEG; k++) {
      const split = R() < 0.5 ? 0.3 + 0.4 * R() : -1;
      S.push({
        j0: 0.88 + 0.22 * R(),               // main block length factor
        j1: 0.7 + 0.38 * R(),                // second block (if split)
        b0: 0.8 + 0.35 * R(), b1: 0.65 + 0.45 * R(),
        split,
        g0: 0.05 + 0.05 * R(), g1: 0.05 + 0.05 * R(),   // gutters (sector fraction) at the low / high edge
        dens: 0.75 + 0.5 * R(),              // relative streak count
        bundles: Array.from({ length: 1 + Math.floor(R() * 3) }, () => ({ u: R(), w: 0.02 + 0.07 * R(), amp: 0.5 + 2.2 * R() * R() })),
      });
    }
    return S;
  }
  const SECT = genSectors();

  function genMain(N) {
    const R = PL.mulberry32(0x51ea4c);
    // streaks per sector (proportional to its density), placed by inverse CDF of an in-sector bundle profile
    let dsum = 0; for (const s of SECT) dsum += s.dens;
    const counts = SECT.map((s) => Math.floor((N * s.dens) / dsum));
    let rest = N - counts.reduce((a, b) => a + b, 0);
    for (let k = 0; rest > 0; k = (k + 7) % SEG, rest--) counts[k]++;
    const out = new Float32Array(N * 12);
    const M = 96;
    const prof = new Float64Array(M), cdf = new Float64Array(M + 1);
    const secW = TAU / SEG;
    const meanDensity = N / TAU;             // streaks per radian, field average
    const jsum = new Float64Array(SEG), jn = new Float64Array(SEG);
    let n = 0;
    for (let k = 0; k < SEG; k++) {
      const s = SECT[k];
      const span = 1 - s.g0 - s.g1;
      for (let i = 0; i < M; i++) {
        const u = (i + 0.5) / M;
        let v = 1;
        for (const b of s.bundles) { const z = (u - b.u) / b.w; v += b.amp * Math.exp(-z * z); }
        prof[i] = v;
        cdf[i + 1] = cdf[i] + v;
      }
      const tot = cdf[M];
      const inv = (q) => { const t = q * tot; let lo = 0, hi = M; while (hi - lo > 1) { const mid = (lo + hi) >> 1; if (cdf[mid] <= t) lo = mid; else hi = mid; } return (lo + PL.clamp((t - cdf[lo]) / Math.max(1e-9, cdf[lo + 1] - cdf[lo]))) / M; };
      const cnt = counts[k];
      for (let i = 0; i < cnt; i++, n++) {
        const q = PL.clamp((i + 0.5 + (R() - 0.5) * 0.9) / cnt, 0, 0.999999);
        const uc = inv(q);                                  // 0..1 inside the lit part of the sector
        const us = s.g0 + span * uc;                        // 0..1 across the whole sector
        const ang = (k + us) * secW;
        const blk = s.split > 0 && uc > s.split ? 1 : 0;
        // length: flat block top, +-6% raggedness, ~5% outliers
        let lenF = (blk ? s.j1 : s.j0) * (0.94 + 0.12 * R());
        const o = R();
        if (o < 0.025) lenF *= 1.12 + 0.22 * R();
        else if (o < 0.05) lenF *= 0.35 + 0.4 * R();
        lenF = Math.min(1.3, lenF);
        jsum[k] += lenF; jn[k]++;
        const primary = R() < 0.3 ? 1 : 0;
        let bright = primary ? 0.6 + 0.4 * R() : 0.18 + 0.26 * Math.pow(R(), 1.3);
        bright *= blk ? s.b1 : s.b0;
        if (R() < 0.03) bright = 1.3;
        const rOff = R() < 0.06 ? 0.01 + 0.11 * R() * R() : 0.0006 + 0.0035 * R();
        let width = primary ? 0.85 + 0.45 * R() : 0.6 + 0.4 * R();
        if (R() < 0.03) width = 1.6;
        // local density (streaks per radian here) relative to the field mean: drives coverage compensation
        const local = (cnt / (span * secW)) * (prof[Math.min(M - 1, Math.floor(uc * M))] / (tot / M));
        const r = n * 12;
        out[r] = ang; out[r + 1] = rOff; out[r + 2] = lenF; out[r + 3] = width;
        out[r + 4] = bright; out[r + 5] = primary; out[r + 6] = R(); out[r + 7] = R();
        out[r + 8] = local / meanDensity; out[r + 9] = k; out[r + 10] = us; out[r + 11] = 0;
      }
    }
    for (let k = 0; k < SEG; k++) st.secJ[k] = jn[k] ? jsum[k] / jn[k] : 1;
    // shuffle records so any prefix is a uniform subsample (panorama LOD draws a prefix)
    const tmp = new Float32Array(12);
    for (let i = N - 1; i > 0; i--) {
      const j = Math.floor(R() * (i + 1));
      tmp.set(out.subarray(i * 12, i * 12 + 12));
      out.copyWithin(i * 12, j * 12, j * 12 + 12);
      out.set(tmp, j * 12);
    }
    return out;
  }
  function genHaze() {
    const R = PL.mulberry32(0xa11ce5);
    const out = new Float32Array(N_HAZE * 12);
    let n = 0;
    for (let k = 0; k < SEG; k++) {
      const s = SECT[k];
      for (let i = 0; i < HAZE_PER; i++, n++) {
        const us = s.g0 + (1 - s.g0 - s.g1) * ((i + 0.5 + (R() - 0.5) * 0.8) / HAZE_PER);
        const r = n * 12;
        out[r] = (k + us) * (TAU / SEG);
        out[r + 1] = 0.002 + 0.01 * R();
        out[r + 2] = (s.split > 0 && us > s.split ? s.j1 : s.j0) * (0.6 + 0.45 * R());
        out[r + 3] = 0.012 + 0.04 * R() * R();   // world width (converted to 6–24 px)
        out[r + 4] = (0.45 + 0.55 * R()) * s.b0;
        out[r + 5] = 0; out[r + 6] = R(); out[r + 7] = R();
        out[r + 8] = 1; out[r + 9] = k; out[r + 10] = us; out[r + 11] = 0;
      }
    }
    return out;
  }
  function genFibers(N) {
    const R = PL.mulberry32(0xf1be55);
    const out = new Float32Array(N * 8);
    for (let i = 0; i < N; i++) {
      const k = i * 8;
      out[k] = R() * TAU;
      out[k + 1] = 0.01 + 0.5 * R() * R();
      out[k + 2] = 0.92 + 0.22 * R();            // fraction of the remaining field (reaches R_STREAK1)
      out[k + 3] = 0.5 + 0.35 * R();
      out[k + 4] = 0.35 + 0.65 * R();
      out[k + 5] = 0; out[k + 6] = R(); out[k + 7] = R();
    }
    return out;
  }

  /* ================================================================ GL plumbing */
  let cornerBuf = null;
  function instBuffer(inst) {
    const ib = gl.createBuffer();
    gl.bindBuffer(gl.ARRAY_BUFFER, ib);
    gl.bufferData(gl.ARRAY_BUFFER, inst, gl.STATIC_DRAW);
    return { buf: ib, n: inst.length };
  }
  /* one VAO per program (attribute locations are per link), sharing the instance buffer */
  function makeInstVAO(prog, ib, stride) {
    const vao = gl.createVertexArray();
    gl.bindVertexArray(vao);
    gl.bindBuffer(gl.ARRAY_BUFFER, cornerBuf);
    const l = gl.getAttribLocation(prog.gl, 'aCorner');
    if (l >= 0) { gl.enableVertexAttribArray(l); gl.vertexAttribPointer(l, 2, gl.FLOAT, false, 0, 0); gl.vertexAttribDivisor(l, 0); }
    gl.bindBuffer(gl.ARRAY_BUFFER, ib.buf);
    [['aI0', 0], ['aI1', 4], ['aI2', 8]].forEach(([nm, off]) => {
      const loc = gl.getAttribLocation(prog.gl, nm);
      if (loc < 0) return;
      if (off + 4 > stride) return;
      gl.enableVertexAttribArray(loc);
      gl.vertexAttribPointer(loc, 4, gl.FLOAT, false, stride * 4, off * 4);
      gl.vertexAttribDivisor(loc, 1);
    });
    gl.bindVertexArray(null);
    return { vao, count: ib.n / stride };
  }
  function makeWashVAO(prog) {
    const v = new Float32Array((WASH_SEG + 1) * 4);
    for (let i = 0; i <= WASH_SEG; i++) { const a = i / WASH_SEG * TAU; v.set([a, 0, a, 1], i * 4); }
    const vao = gl.createVertexArray();
    gl.bindVertexArray(vao);
    const b = gl.createBuffer();
    gl.bindBuffer(gl.ARRAY_BUFFER, b);
    gl.bufferData(gl.ARRAY_BUFFER, v, gl.STATIC_DRAW);
    const l = gl.getAttribLocation(prog.gl, 'aPos');
    gl.enableVertexAttribArray(l); gl.vertexAttribPointer(l, 2, gl.FLOAT, false, 0, 0);
    gl.bindVertexArray(null);
    return { vao, count: (WASH_SEG + 1) * 2 };
  }
  function floatTex(w, h) {
    const t = gl.createTexture();
    gl.bindTexture(gl.TEXTURE_2D, t);
    gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA32F, w, h, 0, gl.RGBA, gl.FLOAT, null);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.NEAREST);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.NEAREST);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
    return { tex: t, w, h };
  }
  function upload(t, data) {
    gl.bindTexture(gl.TEXTURE_2D, t.tex);
    gl.texSubImage2D(gl.TEXTURE_2D, 0, 0, 0, t.w, t.h, gl.RGBA, gl.FLOAT, data);
  }

  /* ================================================================ data -> textures */
  const TINTS = [null, PL.hexToRgb('#e9a5b0'), PL.hexToRgb('#a9dbc0'), PL.hexToRgb('#bab4ec'), PL.hexToRgb('#e8cb98')];
  function normTint(c) { const l = 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2]; return [c[0] / l, c[1] / l, c[2] / l]; }
  const TN = TINTS.map((c) => (c ? normTint(c) : [1, 1, 1]));

  function paperTint(p) {
    // data-driven pale tint per paper wedge: explicit hue > result > stage
    if (p.hue > 0) return [p.hue, 0.42];
    if (p.result === 'review') return [1, 0.34];
    if (p.result === 'match') return [2, 0.28];
    if (p.status === 'build') return [3, 0.28];
    if (p.status === 'validate') return [3, 0.24];
    return [0, 0];
  }
  /** wedge length fraction for throughput v (the shader's lenK) */
  const LEN_K = (v) => 0.34 + 0.66 * Math.pow(PL.clamp(v, 0, 1.4), 0.8);
  /* a paper's throughput: its 4 smoothed spectrum bins (activity x skyline) plus a little progress */
  function throughput(i, p) {
    const k = i * 4;
    const m = (st.spec[k] + st.spec[k + 1] + st.spec[k + 2] + st.spec[k + 3]) * 0.25 * 1.45;
    return Math.min(1.45, 0.9 * m + 0.12 * PL.clamp(p.progress || 0));
  }

  function pointerPaper(stage) {
    const pt = stage.pointer;
    if (!pt || !pt.inside || pt.down) return -1;
    const w = stage.unproject(pt.x, pt.y);
    if (!w) return -1;
    const r = Math.hypot(w[0], w[1]);
    if (r < W.R_STREAK0 || r > W.R_STREAK1 * 0.92) return -1;
    return PL.sim.paperAtAngle(Math.atan2(w[1], w[0]));
  }
  const idx = (v) => (typeof v === 'number' && v >= 0 && v < SEG ? v | 0 : (v && typeof v.paper === 'number' ? v.paper | 0 : -1));

  /** start a landing beat (burst + dash train) on paper p at sim time t; a stronger landing still in its
      rise is never weakened by a later, weaker one (e.g. a probe right after a dispatch) */
  function fireLanding(p, t, g) {
    const age = PL.sim.t - st.landT[p];
    if (age >= 0 && age < 0.6 && st.landG[p] > g) return;
    st.landT[p] = t; st.landG[p] = PL.clamp(g, 0, 1.5);
  }

  /* VALIDATE: one clockwise revolution of the refresh beam per phase, starting at screen-up */
  function updateScan(stage, rdt) {
    const sim = PL.sim;
    const active = sim.phase === 3;
    if (active && !scan.on) {
      scan.on = true;
      scan.passed.fill(0);
      const roll = stage.autopilot ? stage.cam.goal.roll : stage.cam.p.roll;
      scan.a0 = Math.atan2(Math.cos(roll), -Math.sin(roll));
    } else if (!active) scan.on = false;
    const u = sim.phaseT || 0;
    scan.k = active ? PL.clamp((u - 0.12) / 0.82) : (scan.k > 0 ? 1 : 0);
    scan.a = scan.a0 - TAU * scan.k;
    const want = active && u > 0.1 && scan.k < 1 ? 1 : 0;
    scan.fade = PL.damp(scan.fade, want, want ? 6 : 2.5, rdt);
    if (active && scan.k > 0) {
      for (let i = 0; i < SEG; i++) {
        if (scan.passed[i]) continue;
        if (PL.wrapAngle(scan.a0 - sim.paperAngle(i)) <= TAU * scan.k) { scan.passed[i] = 1; scan.t[i] = sim.t; }
      }
    }
  }

  function updateData(dt, stage) {
    const sim = PL.sim;
    if (!st.spec) st.spec = Float32Array.from(sim.spectrum);
    const ks = 1 - Math.exp(-(PL.time.dt || 0) * 1.8);
    for (let b = 0; b < 256; b++) {
      const k = b * 4;
      st.spec[b] += (sim.spectrum[b] - st.spec[b]) * ks;
      specData[k] = st.spec[b];
      specData[k + 1] = sim.profile[b];
      specData[k + 2] = Math.min(2, sim.heat[b >> 2]);
      specData[k + 3] = sim.spectrum[b];
    }
    // a sim 'land' whose fiber never plugged in (pool full / no fibers module): fire it late rather than never
    for (let i = 0; i < SEG; i++) {
      if (st.landPend[i] > -1e3 && sim.t - st.landPend[i] > 0.15) { st.landPend[i] = -1e4; fireLanding(i, sim.t, 0.8); }
    }
    // selection: PL.stage.selected is the single source of truth (PL.selected() falls back to the bus only
    // when the overlay isn't running); hover is transient. Without the overlay, the pointer over the field hovers.
    const sel = PL.selected ? PL.selected() : (Number.isInteger(stage.selected) ? stage.selected : st.busSel);
    let hov = PL.hovered ? PL.hovered() : (Number.isInteger(stage.hover) ? stage.hover : st.busHover);
    if (hov < 0 && !Number.isInteger(stage.hover)) hov = pointerPaper(stage);
    const kd = 1 - Math.exp(-dt * 7);
    const kt = 1 - Math.exp(-dt * 1.5);
    for (let i = 0; i < SEG; i++) {
      const p = sim.papers[i];
      const tgt = i === sel ? 1 : i === hov ? 0.6 : 0;
      st.hl[i] += (tgt - st.hl[i]) * kd;
      const [h, amt] = paperTint(p);
      const c = TN[h];
      const tk = i * 4;
      st.tint[tk] += (c[0] - st.tint[tk]) * kt;
      st.tint[tk + 1] += (c[1] - st.tint[tk + 1]) * kt;
      st.tint[tk + 2] += (c[2] - st.tint[tk + 2]) * kt;
      st.tint[tk + 3] += (amt - st.tint[tk + 3]) * kt;
      st.v[i] = throughput(i, p);
      const r0 = i * 4, r1 = (SEG + i) * 4, r2 = (2 * SEG + i) * 4, r3 = (3 * SEG + i) * 4;
      paperData[r0] = st.landT[i]; paperData[r0 + 1] = st.outT[i]; paperData[r0 + 2] = st.outKind[i]; paperData[r0 + 3] = st.hl[i];
      paperData[r1] = st.tint[tk]; paperData[r1 + 1] = st.tint[tk + 1]; paperData[r1 + 2] = st.tint[tk + 2]; paperData[r1 + 3] = st.tint[tk + 3];
      paperData[r2] = st.dispT[i]; paperData[r2 + 1] = st.travel[i]; paperData[r2 + 2] = st.compT[i]; paperData[r2 + 3] = sim.heat[i];
      paperData[r3] = st.v[i]; paperData[r3 + 1] = scan.t[i]; paperData[r3 + 2] = p.progress || 0; paperData[r3 + 3] = st.landG[i];
    }
    upload(texSpec, specData);
    upload(texPaper, paperData);
  }

  function bindCommon(prog, stage) {
    prog.use();
    gl.activeTexture(gl.TEXTURE0); gl.bindTexture(gl.TEXTURE_2D, texSpec.tex);
    gl.activeTexture(gl.TEXTURE1); gl.bindTexture(gl.TEXTURE_2D, texPaper.tex);
    gl.activeTexture(gl.TEXTURE0);
    const vh = stage.cam.p.vh;
    prog.set('uSpec', 0).set('uPaper', 1)
      .set('uSimT', PL.sim.t)
      .set('uR0', W.R_STREAK0).set('uR1', W.R_STREAK1)
      .set('uVh', vh)
      .set('uCamDist', stage.cam.dist || 4)
      .set('uGain', 1.0 - 0.15 * PL.smooth(2.6, 6.2, vh));
  }
  /* far zoom: lines are sub-pixel apart, so a uniform prefix carries the same image for less fill */
  const mainCount = (stage) => Math.round(vaoMain.count * (1 - 0.45 * PL.smooth(3.2, 5.8, stage.cam.p.vh)));

  /* ================================================================ module */
  PL.stageModule('streaks', {
    order: 10,
    init(stage) {
      gl = stage.gl;
      cornerBuf = gl.createBuffer();
      gl.bindBuffer(gl.ARRAY_BUFFER, cornerBuf);
      gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([0, -1, 0, 1, 1, -1, 1, 1]), gl.STATIC_DRAW);
      progMain = stage.program('streaks:main', VS(0), FS(0, false));
      progHaze = stage.program('streaks:haze', VS(1), FS(1, false));
      progFiber = stage.program('streaks:fiber', VS(2), FS(2, false));
      progWash = stage.program('streaks:wash', WASH_VS, WASH_FS);
      const mainBuf = instBuffer(genMain(N_MAIN));
      vaoMain = makeInstVAO(progMain, mainBuf, 12);
      vaoHaze = makeInstVAO(progHaze, instBuffer(genHaze()), 12);
      vaoFiber = makeInstVAO(progFiber, instBuffer(genFibers(N_FIBER)), 8);
      vaoWash = makeWashVAO(progWash);
      // long-exposure feed (only used if gl.js provides a trail buffer and calls drawTrail)
      try { progTrail = stage.program('streaks:trail', VS(0), FS(0, true)); vaoTrail = makeInstVAO(progTrail, mainBuf, 12); }
      catch (e) { progTrail = null; PL.reportError && PL.reportError('stage:streaks:trail', e); }
      texSpec = floatTex(256, 1);
      texPaper = floatTex(SEG, 4);
      // initial state without a fade-in
      st.spec = Float32Array.from(PL.sim.spectrum);
      for (let i = 0; i < SEG; i++) {
        const [h, amt] = paperTint(PL.sim.papers[i]);
        st.tint.set([...TN[h], amt], i * 4);
      }
      const on = PL.bus.on;   // (inside init this is gl.js's tracking wrapper: a context restore re-subscribes cleanly)
      // landing beat: the dash train starts the instant the fiber bundle plugs into the rail ('plug' from
      // fibers.js, exact landing time e.t). The sim's 'land' is only a fallback for a dispatch whose bundle
      // never reports (no fibers module, or its pool was full): it fires if no plug follows within 0.15 s.
      on('plug', (e) => {
        if (!e || !(e.paper >= 0 && e.paper < SEG)) return;
        const p = e.paper | 0;
        if (e.kind === 'dispatch') fireLanding(p, e.t != null ? e.t : PL.sim.t, (e.gain || 1) * (e.visible === false ? 0.8 : 1));
        else if (e.kind === 'probe') fireLanding(p, e.t != null ? e.t : PL.sim.t, 0.6 * (e.gain || 1));
        else return;   // ambient bundles: plug flash only, so the trains stay a sparse, readable signal
        st.plugT[p] = PL.sim.t; st.landPend[p] = -1e4;
      });
      on('land', (e) => {
        if (!e || !(e.paper >= 0 && e.paper < SEG)) return;
        if (!PL.fibers) { fireLanding(e.paper | 0, PL.sim.t, 1); return; }
        if (PL.sim.t - st.plugT[e.paper | 0] > 0.3) st.landPend[e.paper | 0] = PL.sim.t;
      });
      on('outcome', (e) => { if (e && e.paper >= 0) { st.outT[e.paper] = PL.sim.t; st.outKind[e.paper] = e.result === 'review' ? 1 : 0; } });
      on('complete', (e) => { if (e && e.paper >= 0) st.compT[e.paper] = PL.sim.t; });
      on('dispatch', (e) => { if (e && e.paper >= 0) { st.dispT[e.paper] = PL.sim.t; st.travel[e.paper] = e.travel || 1.4; } });
      on('select', (e) => { st.busSel = idx(e); });
      on('hover', (e) => { st.busHover = idx(e); });
      PL.streaks = {
        // debug: PL.streaks.burst(paper, age, gain) fires a synthetic landing beat
        burst(p, age = 0, gain = 1) { st.landT[p] = PL.sim.t - age; st.landG[p] = gain; },
        outcome(p, result, age = 0) { st.outT[p] = PL.sim.t - age; st.outKind[p] = result === 'review' ? 1 : 0; },
        /** world radius of paper i's wedge tip right now (for callout anchors) */
        tip(i) { i = ((i | 0) % SEG + SEG) % SEG; const Lm = W.R_STREAK1 - W.R_STREAK0; return W.R_STREAK0 + Math.min(Lm + 0.3, Lm * LEN_K(st.v[i]) * st.secJ[i]); },
        /** VALIDATE refresh beam: {on, fade, a (world angle), k (0..1), t[i] = sim time it passed paper i} */
        scan,
        state: st,
        counts: { main: N_MAIN, haze: N_HAZE, fibers: N_FIBER },
        layers: layersOn,
        mix,
      };
    },
    update(dt, t, stage) {
      const rdt = PL.time.rdt || dt || 1 / 60;
      updateScan(stage, rdt);
      updateData(rdt, stage);
    },
    draw(stage) {
      const L = layersOn;
      stage.blend('add');
      // 1. wash
      if (L.wash) {
        bindCommon(progWash, stage);
        progWash.set('uScan', [scan.fade, scan.a, scan.k, 0]);
        gl.bindVertexArray(vaoWash.vao);
        gl.drawArrays(gl.TRIANGLE_STRIP, 0, vaoWash.count);
      }
      // 2. haze
      if (L.haze) {
        bindCommon(progHaze, stage);
        progHaze.set('uN', N_HAZE);
        gl.bindVertexArray(vaoHaze.vao);
        gl.drawArraysInstanced(gl.TRIANGLE_STRIP, 0, 4, vaoHaze.count);
      }
      // 3. long fibers
      if (L.fiber) {
        bindCommon(progFiber, stage);
        progFiber.set('uN', N_FIBER);
        gl.bindVertexArray(vaoFiber.vao);
        gl.drawArraysInstanced(gl.TRIANGLE_STRIP, 0, 4, vaoFiber.count);
      }
      // 4. main streaks
      if (L.main) {
        bindCommon(progMain, stage);
        const n = mainCount(stage);
        progMain.set('uN', n).set('uMix', mix);
        gl.bindVertexArray(vaoMain.vao);
        gl.drawArraysInstanced(gl.TRIANGLE_STRIP, 0, 4, n);
      }
      gl.bindVertexArray(null);
    },
    /* gl.js long-exposure buffer (contract 7): moving marks only, additive, same camera */
    drawTrail(stage) {
      if (!progTrail || !layersOn.main) return;
      stage.blend('add');
      bindCommon(progTrail, stage);
      const n = mainCount(stage);
      progTrail.set('uN', n);
      gl.bindVertexArray(vaoTrail.vao);
      gl.drawArraysInstanced(gl.TRIANGLE_STRIP, 0, 4, n);
      gl.bindVertexArray(null);
    },
  });
})();
