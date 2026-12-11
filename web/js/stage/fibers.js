/* =====================================================================
   ARGUS — stage module 'fibers' (order 40)
   The glowing fiber-optic bundles that leave an agent's output node in
   the network, sweep across the interior and plug into the ring's inner
   rail at the segment of the paper they were dispatched to.

   Everything moves on the GPU. Each fiber is ONE instance of a triangle
   strip; the vertex shader evaluates the bundle's cubic Bezier (+ the
   fiber's lateral ribbon offset, wobble, z-spread, ring-follow bend) at
   the strip's `u`, extrudes it to a screen-space width and computes the
   head / tail / residual / plug state from per-instance timing. The CPU
   only writes a bundle's 1–24 instance records when it spawns (one small
   bufferSubData), so there are no per-frame buffer rebuilds.

   Driven by PL.sim / PL.bus:
     'dispatch' {agent, paper, role, travel}
         -> bright comb bundle (10–24 fibers) from PL.network.outputNode(agent)
            to the paper's PREDICTED landing angle (paperAngle + ringSpeed*travel);
            launch flare + ping at the node; target bracket pre-lights on the
            rail ~0.6 s before arrival; at arrival: plug bar flash, soft glow,
            sparks running along the rail, comb-teeth glint at the fiber ends.
     'land'     {agent, paper}  -> a faint tether thread stays on the same path
            while the agent works; token packets stream along it at a speed
            driven by PL.sim.agents[i].rate; its rail end follows the turntable.
     'complete' {agent, paper, ok} -> tether fades, a thinner/dimmer return
            bundle (3–6 fibers) travels back along the thread to the node.
     'outcome'  {paper, result} -> pink (review) / green (match) plug flash,
            a ripple running both ways along the rail, coloured sparks.
     Ambient: no dispatch for > 2 s -> low-intensity decorative bundle; plus a
            camera-aware fill that keeps ~3 bundles (4 in the panorama) arriving
            inside the current shot, preferring the hottest visible papers.
     Focus: PL.stage.selected / PL.stage.hover (bus 'select'/'hover' fallback)
            -> traffic to that paper brightens, the rest dims; a bracketed
            socket marks its plug on the rail; selecting fires a probe bundle.
   Look: per-fiber ragged tails, light pulses running through each lit fiber,
   head intensity scaled by on-screen fiber spacing and a per-vertex overlap
   LOD so tight ribbons / the panorama never bloom into a white blob.
   Public: PL.fibers.active() -> [{kind, agent, paper, head:[x,y,z], h}],
           PL.fibers.stats(), PL.fibers._slots() (debug)
   ===================================================================== */
(function () {
  'use strict';
  const PL = window.PL;
  const { TAU, clamp } = PL;
  const W = PL.WORLD;

  /* ---------------------------------------------------------------- config */
  const MAXB = 40;              // bundle slots in the pool
  const MAXF = 24;              // fiber instances per slot
  const SEGS = 96;              // curve subdivisions per fiber
  const IF = 40;                // floats per fiber instance
  const MAXARC = 128, AF = 12;  // rail arcs (plug bars, outcome bars, ripples)
  const MAXSPR = 768, SF = 16;  // sprites (sparks, glows, node flares, pings)
  const K = { DISPATCH: 0, RETURN: 1, AMBIENT: 2, TETHER: 3 };
  const HALF_SEG = TAU / W.SEG / 2;
  const R_END = W.R_IN - 0.0015; // fibers terminate on the inner rail
  const ROLE_N = { read: [16, 21], build: [18, 24], review: [15, 20], UI: [14, 19] };

  /* ---------------------------------------------------------------- GLSL */
  const FIBER_VS = `
uniform float uClock;
uniform float uRingSpeed;
uniform float uAgentPhase[12];
uniform float uAgentAct[12];
in vec2 aUV;                 // x: u along the curve 0..1, y: side -1/+1
in vec3 iP0; in vec3 iP1; in vec3 iP2; in vec3 iP3;
in vec4 iT;                  // birth, travel, lag (fraction), tail (path units)
in vec4 iO;                  // lateral offset at source / mid / rail, z spread at source
in vec4 iW;                  // wobble amp, freq, phase, ring attach time
in vec4 iL;                  // width px, gain, kind, agent
in vec4 iC;                  // tint rgb, end time (tethers)
in vec4 iX;                  // fiber pitch (world), packet flow sign, residual gain, head gain
in vec4 iY;                  // paper, glint seed, glint gain, source/mid ribbon width ratio
uniform float uTrail;        // 1 = long-exposure pass (gl.js drawTrail): heads / packets only
uniform float uSel;          // PL.stage.selected (-1 = none)
uniform float uHov;          // PL.stage.hover (-1 = none)
out float vP; out float vEdge; out float vHalf; out float vCov; out float vLod;
flat out vec4 vA; flat out vec4 vB; flat out vec4 vD; flat out vec3 vCol; flat out vec3 vG;

vec3 bez(float u){ float v = 1.0 - u; return v*v*v*iP0 + 3.0*v*v*u*iP1 + 3.0*v*u*u*iP2 + u*u*u*iP3; }
vec3 bezd(float u){ float v = 1.0 - u; return 3.0*v*v*(iP1 - iP0) + 6.0*v*u*(iP2 - iP1) + 3.0*u*u*(iP3 - iP2); }

// lateral ribbon offset: narrow at the emitter, frayed through the middle, then a tight comb that
// holds a constant width over the last ~10% of the path, so the teeth enter the plug parallel
float ribbon(float u){ return mix(mix(iO.x, iO.y, smoothstep(0.0, 0.5, u)), iO.z, smoothstep(0.42, 0.9, u)); }
vec3 fiberPos(float u, float rotAmt, vec2 tr){
  vec3 b = bez(u); vec3 d = bezd(u);
  vec2 n = vec2(-d.y, d.x); float ln = length(n);
  n = ln > 1e-6 ? n / ln : tr;
  // only the last stretch turns the ribbon onto the rail tangent (the curve already arrives near-radial)
  n = normalize(mix(n, tr, smoothstep(0.84, 1.0, u)) + 1e-6);
  float v = 1.0 - u;
  float o = ribbon(u);
  o += iW.x * sin(u * iW.y + iW.z) * 4.0 * u * v * (1.0 - smoothstep(0.8, 1.0, u));
  vec3 p = b + vec3(n * o, iO.w * v * v);
  // the rail end is attached to the turntable: bend with it after attaching
  p.xy = rot2(p.xy, rotAmt * smoothstep(0.3, 1.0, u));
  return p;
}

// ribbon half-width relative to the mid width (for the overlap LOD): iY.w = source/mid ratio, ~0.75 at the rail
float ribbonEnv(float u){ return mix(mix(iY.w, 1.0, smoothstep(0.0, 0.5, u)), 0.75, smoothstep(0.42, 0.9, u)); }

void main(){
  float u = aUV.x;
  float birth = iT.x, travel = max(iT.y, 0.05), lag = iT.z, tail = iT.w;
  float kind = iL.z;
  float endT = iC.w;
  float age = uClock - birth;
  bool alive = kind > 2.5 ? (age > 0.0 && uClock < endT + 1.2) : (age > -0.02 && age < travel + 2.8);
  vP = 0.0; vEdge = 0.0; vHalf = 1.0; vCov = 0.0; vLod = 1.0;
  vA = vec4(0.0); vB = vec4(0.0); vD = vec4(0.0); vCol = vec3(0.0); vG = vec3(0.0);
  if (!alive) { gl_Position = vec4(2.0, 2.0, 2.0, 1.0); return; }
  // focus: traffic to the selected / hovered paper steps forward, the rest steps back
  float isSel = (uSel > -0.5 && abs(iY.x - uSel) < 0.5) ? 1.0 : 0.0;
  float isHov = (uHov > -0.5 && abs(iY.x - uHov) < 0.5) ? 1.0 : 0.0;
  float focus = 1.0 + 0.45 * isSel + 0.25 * isHov * (1.0 - isSel);
  if (uSel > -0.5 && isSel < 0.5) focus *= 0.6;

  // ---- timing (path coordinate p runs from the emitter to the receiver)
  float s = age / travel;
  float sl = clamp((s - lag) / (1.0 - lag), 0.0, 1.0);
  float h = mix(sl, 1.0 - pow(1.0 - sl, 3.0), 0.55);
  float tau = age - travel;                         // time since the heads arrived
  if (uTrail > 0.5 && kind < 2.5) {
    // long-exposure pass: only the travelling heads feed it. Remap the whole strip onto a short window
    // behind the head (full resolution where it matters, no fill anywhere else); landed bundles skip it
    if (tau > 0.05 || h <= 0.0) { gl_Position = vec4(2.0, 2.0, 2.0, 1.0); return; }
    float pcw = mix(max(h - 0.08, 0.0), min(h + 0.004, 1.0), u);
    u = kind > 0.5 && kind < 1.5 ? 1.0 - pcw : pcw;
  }
  float pc = kind > 0.5 && kind < 1.5 ? 1.0 - u : u;
  float drain = smoothstep(0.0, 0.5, tau);
  float ts = mix(h - tail, 1.0, drain);             // tail drains into the plug
  float gain = iL.y * focus;

  // ---- level of detail: thin out dense ribbons when zoomed out
  float spacing = iX.x / max(uPxWorld, 1e-6);
  // where neighbouring fibres overlap on screen (panorama, near the source) divide by the overlap,
  // so a dense ribbon reads as one bright band instead of blowing out in the bloom
  float envU = ribbonEnv(u);
  float over = spacing * envU / max(iL.x * uDpr, 1.0);
  vLod = kind > 2.5 ? 1.0 : clamp(0.9 * over, 0.22, 1.0);
  float lod = mix(0.6, 1.0, smoothstep(0.5, 2.0, spacing));   // whole-bundle factor (plug glint, residual)

  float segGain = gain * mix(1.0, 0.55, drain);
  float plugG = gain * step(0.0, tau) * (0.55 * exp(-tau / 0.2) + 0.16 * exp(-tau / 0.8)) * lod;
  float residG = iX.z * gain * lod;
  float tg = 0.0, phase = 0.0;
  if (kind > 2.5) {
    int ai = int(iL.w + 0.5);
    float act = uAgentAct[ai];
    float fo = clamp((uClock - endT) / 0.9, 0.0, 1.0);      // (no smoothstep: endT may be 1e9)
    tg = gain * smoothstep(0.0, 0.8, age) * (1.0 - fo * fo * (3.0 - 2.0 * fo)) * (0.55 + 0.45 * act) * lod;
    phase = uAgentPhase[ai] * iX.y + iW.z;
  }
  vA = vec4(h, ts, segGain, kind);
  // heads merge into one blown-out blob where the ribbon is tight: scale them by the local fibre spacing
  float hu = kind > 0.5 && kind < 1.5 ? 1.0 - h : h;
  float env = ribbonEnv(hu);
  float headK = mix(0.35, 1.0, smoothstep(1.0, 4.5, spacing * env));
  vB = vec4(residG, iX.w * headK, plugG, tg);
  vD = vec4(birth + lag * travel, travel * (1.0 - lag), phase, age);
  // light pulses running through the lit fiber toward the receiver (faster than the head)
  vG = vec3(iY.y, iY.z * gain * (1.0 - drain), kind > 2.5 ? iX.y : 1.7 / travel);
  vCol = mix(iC.rgb, vec3(1.0), 0.45 * isSel);
  vP = pc;

  // ---- geometry
  float rotAmt = uRingSpeed * max(0.0, uClock - iW.w);
  vec3 dEnd = iP3 - iP2;
  vec2 nEnd = normalize(vec2(-dEnd.y, dEnd.x) + 1e-6);
  vec2 tr = normalize(vec2(-iP3.y, iP3.x) + 1e-6);
  if (dot(tr, nEnd) < 0.0) tr = -tr;
  float du = 0.5 / float(${SEGS});
  bool fwd = u < 1.0 - du;
  vec3 pa = fiberPos(u, rotAmt, tr);
  vec3 pb = fiberPos(fwd ? u + du : u - du, rotAmt, tr);
  vec4 ca = uViewProj * vec4(pa, 1.0);
  vec4 cb = uViewProj * vec4(pb, 1.0);
  vec2 sa = ca.xy / max(ca.w, 1e-4) * 0.5 * uRes, sb = cb.xy / max(cb.w, 1e-4) * 0.5 * uRes;
  vec2 dir = fwd ? sb - sa : sa - sb;
  float L = length(dir); dir = L > 1e-6 ? dir / L : vec2(1.0, 0.0);
  vec2 nrm = vec2(-dir.y, dir.x);
  // fibers swell slightly just behind the travelling head
  float swell = kind < 2.5 ? 1.0 + 0.3 * exp(-abs(pc - h) * 28.0) * step(pc, h + 0.01) * (1.0 - drain) : 1.0;
  float wpx = iL.x * uDpr * swell * (uTrail > 0.5 ? 1.6 : 1.0);   // the trail buffer is half-res: a touch wider
  float drawW = max(wpx, 1.0);
  vHalf = drawW * 0.5 + 1.0;
  vCov = min(wpx, 1.0);
  vEdge = aUV.y;
  ca.xy += nrm * aUV.y * vHalf / (0.5 * uRes) * ca.w;
  gl_Position = ca;
}`;

  const FIBER_FS = `
uniform float uClock;
uniform float uTrail;
uniform float uTrailGain;
in float vP; in float vEdge; in float vHalf; in float vCov; in float vLod;
flat in vec4 vA; flat in vec4 vB; flat in vec4 vD; flat in vec3 vCol; flat in vec3 vG;
out vec4 fragColor;
void main(){
  float dpx = abs(vEdge) * vHalf;
  float aa = clamp(vHalf - 0.5 - dpx, 0.0, 1.0);
  float p = vP;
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
      I += vA.z * 0.95 * body * fadeTail * emit * vLod;
      Ih += vA.z * vB.y * head * head * emit * vLod;
      hot = head;
      // two light pulses per fiber running toward the receiver
      float g = 0.0;
      for (int k = 0; k < 2; k++) {
        float c = fract(vG.x + vD.w * vG.z + float(k) * 0.5);
        float d = (p - c) / 0.011;
        g += exp(-d * d);
      }
      Ih += vG.y * g * fadeTail * emit * vLod;
      hot = max(hot, g * 0.6);
    }
    // faint residual route behind the head, decaying from the emitter onward
    float tp = vD.x + vD.y * p;
    I += vB.x * exp(-max(uClock - tp, 0.0) / 0.8) * step(p, h) * smoothstep(0.0, 0.06, p);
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
  I = uTrail > 0.5 ? Ih * uTrailGain : I + Ih;
  if (I < 0.0015) discard;
  vec3 col = mix(vCol, vec3(1.0), clamp(hot, 0.0, 1.0) * 0.75);
  float a = aa * vCov;
  fragColor = vec4(col * I * a, min(1.0, I * a));
}`;

  const ARC_VS = `
uniform float uClock;
in vec2 aV;                  // x: position along span -1..1, y: side
in vec4 iA0;                 // ring-local angle, half span (rad), radius, thickness px
in vec4 iA1;                 // birth, kind, gain, life
in vec4 iA2;                 // rgb, unused
out float vV; out float vEdge; out float vHalf; out float vCov;
flat out vec4 vG; flat out vec3 vCol;
vec3 arcPos(float v, float span){ float a = iA0.x + uRingRot + v * span; return vec3(cos(a), sin(a), 0.0) * iA0.z; }
void main(){
  float tau = uClock - iA1.x; float kind = iA1.y;
  vV = 0.0; vEdge = 0.0; vHalf = 1.0; vCov = 0.0; vG = vec4(0.0); vCol = vec3(0.0);
  if (tau < -0.7 || tau > iA1.w) { gl_Position = vec4(2.0, 2.0, 2.0, 1.0); return; }
  float span = iA0.y, thick = iA0.w, g = 0.0;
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
    g = on * (0.75 + 0.25 * sin(uClock * 3.4)) + 1.6 * exp(-max(tau, 0.0) / 0.18) * step(0.0, tau);
    span *= mix(1.6, 1.0, on);
  } else {                     // ripple travelling both ways along the rail
    float e = 1.0 - exp(-max(tau, 0.0) * 1.5);
    span *= 0.4 + 3.4 * e;
    g = step(0.0, tau) * exp(-tau / 0.75);
  }
  g *= iA1.z;
  float v = aV.x;
  float dv = 0.02;
  bool fwd = v < 1.0 - dv;
  vec3 pa = arcPos(v, span), pb = arcPos(fwd ? v + dv : v - dv, span);
  vec4 ca = uViewProj * vec4(pa, 1.0), cb = uViewProj * vec4(pb, 1.0);
  vec2 sa = ca.xy / max(ca.w, 1e-4) * 0.5 * uRes, sb = cb.xy / max(cb.w, 1e-4) * 0.5 * uRes;
  vec2 dir = fwd ? sb - sa : sa - sb; float L = length(dir); dir = L > 1e-6 ? dir / L : vec2(1.0, 0.0);
  vec2 nrm = vec2(-dir.y, dir.x);
  float wpx = thick * uDpr;
  vHalf = max(wpx, 1.0) * 0.5 + 1.0; vCov = min(wpx, 1.0);
  vEdge = aV.y; vV = v;
  vG = vec4(g, kind, 0.0, 0.0); vCol = iA2.rgb;
  ca.xy += nrm * aV.y * vHalf / (0.5 * uRes) * ca.w;
  gl_Position = ca;
}`;

  const ARC_FS = `
in float vV; in float vEdge; in float vHalf; in float vCov;
flat in vec4 vG; flat in vec3 vCol;
out vec4 fragColor;
void main(){
  float dpx = abs(vEdge) * vHalf;
  float aa = clamp(vHalf - 0.5 - dpx, 0.0, 1.0);
  float av = abs(vV), m;
  if (vG.y < 1.5) m = 1.0 - smoothstep(0.84, 1.0, av);
  else if (vG.y > 2.5) {       // socket: bright end brackets, dashed span between
    float br = smoothstep(0.80, 0.86, av) * (1.0 - smoothstep(0.985, 1.0, av));
    float dash = step(0.5, fract(vV * 7.0 + 0.25)) * 0.22;
    m = br + dash * (1.0 - br);
  } else { float f = (av - 0.97) / 0.07; m = exp(-f * f) + 0.1 * (1.0 - av); }
  float I = vG.x * m;
  if (I < 0.002) discard;
  float a = aa * vCov;
  vec3 col = mix(vCol, vec3(1.0), clamp(I - 1.2, 0.0, 1.0) * (vG.y > 0.5 && vG.y < 2.5 ? 0.15 : 0.5));
  fragColor = vec4(col * I * a, min(1.0, I * a));
}`;

  const SPR_VS = `
uniform float uClock;
in vec2 aQ;
in vec4 iS0;                 // rail: ring-local angle, angular vel, decel k, radius | free: x, y, z, -
in vec4 iS1;                 // radial drift, birth, life, size px
in vec4 iS2;                 // gain, world size, kind, -
in vec4 iS3;                 // rgb, -
out vec2 vQ; flat out vec4 vG; flat out vec3 vCol;
vec3 railPos(float t){
  float k = max(iS0.z, 0.01);
  float e = (1.0 - exp(-k * t)) / k;
  float a = iS0.x + iS0.y * e + uRingRot;
  float r = iS0.w + iS1.x * e;
  return vec3(cos(a) * r, sin(a) * r, 0.0);
}
void main(){
  float tau = uClock - iS1.y, life = iS1.z, kind = iS2.z;
  vQ = vec2(0.0); vG = vec4(0.0); vCol = vec3(0.0);
  if (tau < 0.0 || tau > life) { gl_Position = vec4(2.0, 2.0, 2.0, 1.0); return; }
  float u = tau / life;
  float sz = min(iS1.w * uDpr + iS2.y / max(uPxWorld, 1e-6), 700.0);
  vec3 P; float g; vec2 along = vec2(1.0, 0.0); float stretch = 1.0;
  if (kind < 0.5) {            // spark running along the rail (motion-streaked)
    P = railPos(tau);
    vec3 Q = railPos(max(tau - 0.07, 0.0));
    vec4 cp = uViewProj * vec4(P, 1.0), cq = uViewProj * vec4(Q, 1.0);
    vec2 d = (cp.xy / cp.w - cq.xy / cq.w) * 0.5 * uRes;
    float l = length(d);
    if (l > 1e-4) along = d / l;
    stretch = 1.0 + l / max(sz, 1.0);
    g = iS2.x * pow(1.0 - u, 1.6);
  } else if (kind < 1.5) {     // soft glow on the rail
    float a = iS0.x + uRingRot;
    P = vec3(cos(a), sin(a), 0.0) * iS0.w;
    g = iS2.x * exp(-tau / (life * 0.32)) * smoothstep(0.0, 0.03, tau);
  } else if (kind < 2.5) {     // free glow (network node flare)
    P = iS0.xyz;
    g = iS2.x * exp(-tau / (life * 0.3)) * smoothstep(0.0, 0.02, tau);
  } else {                     // ring ping expanding from a node
    P = iS0.xyz;
    sz *= 0.25 + 1.5 * (1.0 - exp(-tau * 4.0));
    g = iS2.x * (1.0 - u) * (1.0 - u);
  }
  vec4 c = uViewProj * vec4(P, 1.0);
  vec2 nrm = vec2(-along.y, along.x);
  vec2 off = along * aQ.x * (sz * 0.5 + 1.0) * stretch + nrm * aQ.y * (sz * 0.5 + 1.0);
  c.xy += off / (0.5 * uRes) * c.w;
  gl_Position = c;
  vQ = aQ * vec2(1.0, 1.0);
  vG = vec4(g, kind, sz, stretch);
  vCol = iS3.rgb;
}`;

  const SPR_FS = `
in vec2 vQ; flat in vec4 vG; flat in vec3 vCol;
out vec4 fragColor;
void main(){
  float kind = vG.y, sz = vG.z;
  vec2 q = vQ * (sz * 0.5 + 1.0) / max(sz * 0.5, 0.5);
  float r2 = dot(q, q), m;
  if (kind < 0.5) m = exp(-r2 * 3.2);
  else if (kind < 2.5) m = exp(-r2 * 4.2);
  else { float r = sqrt(r2); float w = 2.2 / max(sz, 1.0); m = 1.0 - smoothstep(0.0, w, abs(r - 0.82)); }
  float I = vG.x * m;
  if (I < 0.002) discard;
  vec3 col = mix(vCol, vec3(1.0), clamp(I - 1.0, 0.0, 1.0) * 0.6);
  fragColor = vec4(col * I, min(1.0, I));
}`;

  /* ---------------------------------------------------------------- state */
  let stage = null, gl = null;
  const G = { fiber: null, arc: null, spr: null };
  let fiberData, arcData, sprData;
  let arcCursor = 0, sprCursor = 0;
  const dirty = { fiber: [Infinity, -1], arc: [Infinity, -1], spr: [Infinity, -1] };
  const slots = [];
  let maxSlotUsed = -1;
  let clock = 0;
  let lastDispatch = -10;
  let ambientWait = 0;
  let lastFill = -10, fillGap = 0.3;
  let spawnCounter = 0;
  const agentPhase = new Float32Array(12);
  const agentAct = new Float32Array(12);
  const lastPath = new Map(); // agent -> {P, attachT, paper}
  const rng = PL.mulberry32(0x5eed40);
  const rr = (a, b) => a + (b - a) * rng();

  /* ---------------------------------------------------------------- GL plumbing */
  function makeBatch(name, vs, fs, staticData, staticAttrs, instFloats, maxInst, instAttrs) {
    const prog = stage.program('fibers:' + name, PL.GLSL.HEAD + vs, PL.GLSL.HEAD + fs);
    const vao = gl.createVertexArray();
    gl.bindVertexArray(vao);
    const sb = gl.createBuffer();
    gl.bindBuffer(gl.ARRAY_BUFFER, sb);
    gl.bufferData(gl.ARRAY_BUFFER, staticData, gl.STATIC_DRAW);
    let off = 0;
    const sStride = staticAttrs.reduce((s, a) => s + a[1], 0) * 4;
    for (const [nm, size] of staticAttrs) {
      const l = gl.getAttribLocation(prog.gl, nm);
      if (l >= 0) { gl.enableVertexAttribArray(l); gl.vertexAttribPointer(l, size, gl.FLOAT, false, sStride, off * 4); gl.vertexAttribDivisor(l, 0); }
      off += size;
    }
    const data = new Float32Array(instFloats * maxInst);
    const ib = gl.createBuffer();
    gl.bindBuffer(gl.ARRAY_BUFFER, ib);
    gl.bufferData(gl.ARRAY_BUFFER, data, gl.DYNAMIC_DRAW);
    off = 0;
    for (const [nm, size] of instAttrs) {
      const l = gl.getAttribLocation(prog.gl, nm);
      if (l >= 0) { gl.enableVertexAttribArray(l); gl.vertexAttribPointer(l, size, gl.FLOAT, false, instFloats * 4, off * 4); gl.vertexAttribDivisor(l, 1); }
      off += size;
    }
    gl.bindVertexArray(null);
    gl.bindBuffer(gl.ARRAY_BUFFER, null);
    return { prog, vao, ib, data, instFloats, maxInst, verts: staticData.length / staticAttrs.reduce((s, a) => s + a[1], 0) };
  }
  function strip(n) { // (u, side) pairs for a triangle strip along 0..1
    const a = new Float32Array((n + 1) * 4);
    for (let i = 0; i <= n; i++) { const u = i / n; a.set([u, -1, u, 1], i * 4); }
    return a;
  }
  function markDirty(key, lo, hi) { const d = dirty[key]; if (lo < d[0]) d[0] = lo; if (hi > d[1]) d[1] = hi; }
  function flush(key) {
    const d = dirty[key]; if (d[1] < 0) return;
    const b = G[key];
    gl.bindBuffer(gl.ARRAY_BUFFER, b.ib);
    gl.bufferSubData(gl.ARRAY_BUFFER, d[0] * 4, b.data, d[0], d[1] - d[0]);
    gl.bindBuffer(gl.ARRAY_BUFFER, null);
    d[0] = Infinity; d[1] = -1;
  }

  /* ---------------------------------------------------------------- geometry helpers */
  function bezAt(P, u) {
    const v = 1 - u, a = v * v * v, b = 3 * v * v * u, c = 3 * v * u * u, d = u * u * u;
    return [a * P[0][0] + b * P[1][0] + c * P[2][0] + d * P[3][0], a * P[0][1] + b * P[1][1] + c * P[2][1] + d * P[3][1], a * P[0][2] + b * P[1][2] + c * P[2][2] + d * P[3][2]];
  }
  function curveOK(P, margin) {
    for (let i = 1; i < 48; i++) {
      const u = i / 48, b = bezAt(P, u), r = Math.hypot(b[0], b[1]);
      const lim = u < 0.86 ? 0.962 - margin : R_END + 0.0005;
      if (r > lim) return false;
    }
    return true;
  }
  function fallbackNode(agent) {
    const a = (agent % 12) / 12 * TAU + 0.37 + 0.21 * Math.sin(agent * 7.13);
    const r = 0.36 + 0.26 * PL.fract(Math.sin(agent * 12.9898) * 43758.5453);
    return [Math.cos(a) * r, Math.sin(a) * r, 0.04 * Math.sin(agent * 3.1)];
  }
  /** PL.network.outputNode(agent) — tolerate [x,y,z], {x,y,z}, {p:[..]}, {pos:[..]} */
  function nodePos(agent) {
    const N = PL.network;
    if (N && typeof N.outputNode === 'function') {
      try {
        let v = N.outputNode(agent);
        if (v && !Array.isArray(v) && !ArrayBuffer.isView(v)) v = v.p || v.pos || v.position || (('x' in v) ? [v.x, v.y, v.z || 0] : null);
        if (v && isFinite(v[0]) && isFinite(v[1])) {
          const p = [+v[0], +v[1], isFinite(v[2]) ? +v[2] : 0];
          const r = Math.hypot(p[0], p[1]);
          if (r > 0.94) { p[0] *= 0.94 / r; p[1] *= 0.94 / r; }
          return p;
        }
      } catch (e) { /* fall through */ }
    }
    return fallbackNode(agent);
  }
  /**
   * cubic from src to the rail at world angle A: a sweeping departure, then a long, nearly radial lead-in
   * (within ~0.22 rad of the normal) so the comb plugs in square — the curvature lives in the middle
   * of the path, never in the last stretch where the teeth must stay parallel.
   */
  function buildCurve(src, A, margin, outDir) {
    const P3 = [Math.cos(A) * R_END, Math.sin(A) * R_END, 0];
    const nx = Math.cos(A), ny = Math.sin(A), tx = -ny, ty = nx;
    const dx = P3[0] - src[0], dy = P3[1] - src[1];
    const dist = Math.max(0.05, Math.hypot(dx, dy));
    const ux = dx / dist, uy = dy / dist;
    const side = Math.sign((src[0] - P3[0]) * tx + (src[1] - P3[1]) * ty) || 1;
    for (let k = 0; k < 14; k++) {
      const relax = 1 - k / 14;
      // lean the final approach slightly toward the side the bundle comes from (no S-bend), capped
      const hook = -side * rr(0.0, 0.22) * relax;
      const ax = nx * Math.cos(hook) + tx * Math.sin(hook), ay = ny * Math.cos(hook) + ty * Math.sin(hook);
      // a long end handle keeps the end curvature low: the last ~0.06 world units are practically straight
      const k2 = clamp(dist * rr(0.4, 0.58), 0.17, 0.55);
      const P2 = [P3[0] - ax * k2, P3[1] - ay * k2, dist * rr(0.0, 0.05)];
      const sw = (rng() < 0.5 ? -1 : 1) * rr(0.3, 1.05) * relax;
      const c = Math.cos(sw), s = Math.sin(sw), k1 = Math.max(dist * rr(0.26, 0.5), rr(0.12, 0.2));
      let ex = ux * c - uy * s, ey = ux * s + uy * c;
      if (outDir && k < 6) { // leave the node along the network's forward-pass direction, bending toward the target
        const w = 0.65 - k * 0.1;
        ex = outDir[0] * w + ux * (1 - w); ey = outDir[1] * w + uy * (1 - w);
        const l = Math.hypot(ex, ey) || 1; ex /= l; ey /= l;
      }
      const P1 = [src[0] + ex * k1, src[1] + ey * k1, src[2] + dist * rr(0.02, 0.14)];
      const P = [src.slice(), P1, P2, P3];
      if (curveOK(P, margin)) return P;
    }
    const k2 = Math.min(0.3, dist * 0.4);
    return [src.slice(), [src[0] + dx * 0.33, src[1] + dy * 0.33, src[2] + 0.05], [P3[0] - nx * k2, P3[1] - ny * k2, 0], P3];
  }

  /* ---------------------------------------------------------------- pool */
  function allocSlot() {
    let best = -1, bestUntil = Infinity;
    for (let i = 0; i < MAXB; i++) {
      const s = slots[i];
      if (!s || s.until < clock) { best = i; break; }
      if (s.kind !== K.TETHER && s.until < bestUntil) { bestUntil = s.until; best = i; }
    }
    if (best < 0) best = 0;
    if (best > maxSlotUsed) maxSlotUsed = best;
    return best;
  }
  function writeFiber(slot, j, P, f) {
    const o = (slot * MAXF + j) * IF, d = fiberData;
    for (let k = 0; k < 4; k++) { d[o + k * 3] = P[k][0]; d[o + k * 3 + 1] = P[k][1]; d[o + k * 3 + 2] = P[k][2]; }
    d[o + 12] = f.birth; d[o + 13] = f.travel; d[o + 14] = f.lag; d[o + 15] = f.tail;
    d[o + 16] = f.oSrc; d[o + 17] = f.oMid; d[o + 18] = f.oEnd; d[o + 19] = f.zs;
    d[o + 20] = f.wa; d[o + 21] = f.wf; d[o + 22] = f.wp; d[o + 23] = f.attach;
    d[o + 24] = f.width; d[o + 25] = f.gain; d[o + 26] = f.kind; d[o + 27] = f.agent;
    d[o + 28] = f.col[0]; d[o + 29] = f.col[1]; d[o + 30] = f.col[2]; d[o + 31] = f.end;
    d[o + 32] = f.pitch; d[o + 33] = f.flow; d[o + 34] = f.resid; d[o + 35] = f.headGain;
    d[o + 36] = f.paper; d[o + 37] = f.gseed; d[o + 38] = f.glint; d[o + 39] = f.wr;
  }
  function killFibers(slot, from) {
    for (let j = from; j < MAXF; j++) { const o = (slot * MAXF + j) * IF; fiberData[o + 12] = -1e6; fiberData[o + 13] = 1; fiberData[o + 26] = 0; }
  }
  const mixc = (a, b, t) => [a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t, a[2] + (b[2] - a[2]) * t];
  const WHITE = [1, 1, 1];
  function saturate(c, k) {
    const l = 0.3 * c[0] + 0.55 * c[1] + 0.15 * c[2];
    return c.map((v) => clamp(l + (v - l) * k, 0.05, 1.2));
  }
  function roleRGB(role) { const h = PL.DATA && PL.DATA.ROLE_COLOR && PL.DATA.ROLE_COLOR[role]; return h ? PL.hexToRgb(h) : [0.9, 0.9, 0.9]; }

  /**
   * spawn a bundle. o: {kind, agent, paper, role, birth, travel, P?, attach?, gain?, n?, tint?}
   */
  function spawn(o) {
    const kind = o.kind;
    const slot = allocSlot();
    const birth = o.birth != null ? o.birth : clock;
    const travel = o.travel || 1.4;
    const role = o.role || 'UI';
    const rc = o.tint || roleRGB(role);
    let P = o.P, A = o.A;
    if (!P) {
      const src = o.src || nodePos(o.agent);
      P = buildCurve(src, A, kind === K.RETURN ? 0.02 : 0.05, o.outDir);
    }
    const attach = o.attach != null ? o.attach : (kind === K.RETURN ? birth : birth + travel);
    // ribbon half-widths (world): source fan -> frayed middle -> the comb at the rail. The comb is
    // ~1.3 half-segments wide (it sits inside its plug bar) and the middle only slightly wider, so the
    // teeth converge gently and run parallel into the plug instead of splaying like a broom.
    let n, wSrc, wMid, wEnd, gain, resid, headGain, widthK, glint;
    if (kind === K.DISPATCH) {
      const rn = ROLE_N[role] || [12, 18];
      n = Math.round(rr(rn[0], rn[1])); wSrc = rr(0.006, 0.018); wEnd = HALF_SEG * rr(0.6, 0.7); wMid = wEnd * rr(1.1, 1.55);
      gain = o.gain || 1.0; resid = 0.07; headGain = rr(0.8, 1.2); widthK = 1.1; glint = 0.4;
    } else if (kind === K.AMBIENT) {
      n = Math.round(rr(11, 17)); wSrc = rr(0.005, 0.018); wEnd = HALF_SEG * rr(0.52, 0.66); wMid = wEnd * rr(1.05, 1.5);
      gain = o.gain || 0.42; resid = 0.05; headGain = 1.2; widthK = 0.9; glint = 0.3;
    } else if (kind === K.RETURN) {
      n = Math.round(rr(3, 6.4)); wSrc = rr(0.003, 0.008); wMid = rr(0.008, 0.014); wEnd = HALF_SEG * rr(0.22, 0.34);
      gain = o.gain || 0.62; resid = 0.035; headGain = 1.3; widthK = 0.75; glint = 0.3;
    } else { // TETHER
      n = 2; wSrc = 0.0015; wMid = 0.004; wEnd = 0.004;
      gain = o.gain || 1; resid = 0; headGain = 0; widthK = 0.8; glint = 0;
    }
    n = Math.min(MAXF, n);
    // visible comb length is set in world units, so short hops still read as bundles
    let len = 0; { let q = P[0]; for (let i = 1; i <= 16; i++) { const b = bezAt(P, i / 16); len += Math.hypot(b[0] - q[0], b[1] - q[1], b[2] - q[2]); q = b; } }
    const tailW = (kind === K.RETURN ? rr(0.1, 0.2) : rr(0.14, 0.28)) * (1 + 0.5 * len);
    const pitch = (2 * wMid) / Math.max(1, n - 1);
    const zSpread = kind === K.RETURN || kind === K.TETHER ? 0.004 : rr(0.006, 0.024);
    for (let j = 0; j < n; j++) {
      const b = n === 1 ? 0 : ((j + 0.5 + (rng() - 0.5) * 0.7) / n) * 2 - 1;
      const bEnd = n === 1 ? 0 : ((j + 0.5 + (rng() - 0.5) * 0.25) / n) * 2 - 1; // comb teeth: near-even pitch
      const edge = Math.abs(b);
      const hero = rng() < 0.12;
      const tintK = hero ? rr(0.7, 0.95) : rr(0.08, 0.4);
      writeFiber(slot, j, P, {
        birth, travel, kind, agent: o.agent | 0, attach,
        lag: kind === K.TETHER ? 0 : Math.pow(rng(), 1.6) * (kind === K.RETURN ? 0.1 : 0.14),
        // ragged ends: every fiber has its own tail length (the reference's frayed-brush look)
        tail: clamp(tailW * rr(0.6, 1.4) * (1 - 0.25 * edge) / Math.max(len, 0.05), 0.1, 0.85),
        oSrc: b * wSrc * rr(0.6, 1.4), oMid: b * wMid + (rng() - 0.5) * 0.004, oEnd: bEnd * wEnd,
        zs: (rng() - 0.5) * zSpread,
        wa: kind === K.TETHER ? 0 : rr(0, 0.006) * (rng() < 0.4 ? 1.8 : 1), wf: rr(3, 10), wp: rng() * TAU,
        width: (kind === K.TETHER ? 0.9 : rr(0.7, 1.55) * (1 - 0.3 * edge)) * widthK,
        gain: gain * (hero ? 1.15 : rr(0.55, 0.95)) * (1 - 0.3 * edge * edge),
        col: mixc(WHITE, rc, tintK), end: o.end != null ? o.end : 1e9,
        pitch, flow: kind === K.TETHER ? (j === 0 ? 1 : -1) : 0, resid, headGain,
        paper: o.paper != null && o.paper >= 0 ? o.paper : -9, gseed: rng(), glint: glint * (hero ? 1.6 : rr(0.5, 1.1)), wr: wSrc / Math.max(wMid, 1e-4),
      });
    }
    killFibers(slot, n);
    markDirty('fiber', slot * MAXF * IF, (slot + 1) * MAXF * IF);
    const life = kind === K.TETHER ? Infinity : birth + travel + 2.9;
    slots[slot] = { kind, agent: o.agent, paper: o.paper, birth, travel, until: life, P, attach, n, A, endA: Math.atan2(P[3][1], P[3][0]), gain, probe: !!o.probe, landed: kind === K.TETHER || kind === K.RETURN };
    spawnCounter++;
    return slots[slot];
  }

  /* ---------------------------------------------------------------- arcs + sprites (ring buffers) */
  function addArc(localA, halfSpan, radius, thick, birth, kind, gain, life, rgb, slot) {
    let i = slot;
    if (i == null) { i = arcCursor; arcCursor = (arcCursor + 1) % (MAXARC - 2); } // last two = sockets
    const o = i * AF, d = arcData;
    d[o] = localA; d[o + 1] = halfSpan; d[o + 2] = radius; d[o + 3] = thick;
    d[o + 4] = birth; d[o + 5] = kind; d[o + 6] = gain; d[o + 7] = life;
    d[o + 8] = rgb[0]; d[o + 9] = rgb[1]; d[o + 10] = rgb[2]; d[o + 11] = 0;
    markDirty('arc', o, o + AF);
  }
  function addSprite(s0, s1, s2, rgb) {
    const i = sprCursor; sprCursor = (sprCursor + 1) % MAXSPR;
    const o = i * SF, d = sprData;
    d.set(s0, o); d.set(s1, o + 4); d.set(s2, o + 8); d[o + 12] = rgb[0]; d[o + 13] = rgb[1]; d[o + 14] = rgb[2]; d[o + 15] = 0;
    markDirty('spr', o, o + SF);
  }
  /** plug flash + glow + sparks at a paper's segment (ring-local angle) */
  function plugFx(localA, t0, gain, rgb, nSparks) {
    // plug bar: a little wider than the comb (2 x 0.6-0.7 half-segments) that lands in it
    addArc(localA, HALF_SEG * 0.8, W.R_IN, 1.9, t0, 0, gain, 1.7, rgb);
    addSprite([localA, 0, 1, W.R_IN - 0.02], [0, t0, 1.3, 0], [0.12 * gain, 0.075, 1, 0], rgb);
    for (let k = 0; k < nSparks; k++) {
      const dir = rng() < 0.5 ? -1 : 1;
      addSprite(
        [localA + (rng() - 0.5) * 1.3 * HALF_SEG, dir * rr(0.12, 0.75), rr(2.5, 6), W.R_IN - rr(0, 0.007)],
        [rng() < 0.3 ? -rr(0.02, 0.09) : 0, t0 + rr(0, 0.08), rr(0.3, 0.85), rr(1.4, 2.6)],
        [rr(1.1, 2.3) * gain, 0, 0, 0], mixc(WHITE, rgb, 0.5));
    }
  }
  function nodeFx(p, t0, gain, rgb) {
    addSprite([p[0], p[1], p[2], 0], [0, t0, 0.5, 2], [0.2 * gain, 0.024, 2, 0], mixc(WHITE, rgb, 0.3));
    addSprite([p[0], p[1], p[2], 0], [0, t0, 0.75, 8], [0.6 * gain, 0.032, 3, 0], mixc(WHITE, rgb, 0.3));
  }

  /* ---------------------------------------------------------------- event handlers */
  function outDirOf(agent) {
    const N = PL.network;
    if (!N || typeof N.outputDir !== 'function') return null;
    try { const d = N.outputDir(agent); return d && isFinite(d[0]) && isFinite(d[1]) ? d : null; } catch (e) { return null; }
  }
  /** is the rail point at world angle A on screen (with a margin)? */
  function railVisible(A, m = 0.06) {
    const p = stage.project(Math.cos(A) * W.R_IN, Math.sin(A) * W.R_IN, 0);
    return !p.behind && p.x > stage.w * m && p.x < stage.w * (1 - m) && p.y > stage.h * m && p.y < stage.h * (1 - m);
  }
  function onDispatch(e) {
    const sim = PL.sim;
    clock = sim.t;
    if (!e || e.paper == null) return;
    const agent = e.agent | 0;
    const total = e.travel > 0.1 ? e.travel : 1.4;
    // the network runs a forward pass that converges on this agent's output node first;
    // the bundle fires when it arrives, and still lands exactly when the sim says it does
    const pass = (PL.network && PL.network.passDuration) || 0;
    const delay = clamp(pass * 0.85, 0, total * 0.45);
    const A = sim.paperAngle(e.paper) + sim.ringSpeed * total;
    const src = nodePos(agent);
    const s = spawn({ kind: K.DISPATCH, agent, paper: e.paper, role: e.role, birth: clock + delay, travel: total - delay, A, src, outDir: outDirOf(agent) });
    lastPath.set(agent, { P: s.P, attach: clock + total, paper: e.paper, role: e.role });
    const rgb = mixc(WHITE, roleRGB(e.role), 0.35);
    nodeFx(src, clock + delay, 1, rgb);
    plugFx(sim.paperAngleLocal(e.paper), clock + total, 1, rgb, Math.round(rr(6, 11)));
    lastDispatch = clock;
  }
  function onLand(e) {
    clock = PL.sim.t;
    if (!e) return;
    const lp = lastPath.get(e.agent | 0);
    if (!lp || lp.paper !== e.paper) return;
    // retire any previous tether of this agent
    for (const s of slots) if (s && s.kind === K.TETHER && s.agent === (e.agent | 0) && s.until === Infinity) endTether(s);
    spawn({ kind: K.TETHER, agent: e.agent | 0, paper: e.paper, role: e.role, birth: clock, travel: 1, P: lp.P, attach: lp.attach, end: 1e9 });
  }
  function endTether(s) {
    const idx = slots.indexOf(s); if (idx < 0) return;
    for (let j = 0; j < s.n; j++) fiberData[(idx * MAXF + j) * IF + 31] = clock;
    markDirty('fiber', idx * MAXF * IF, (idx + 1) * MAXF * IF);
    s.until = clock + 1.3;
  }
  function onComplete(e) {
    const sim = PL.sim;
    clock = sim.t;
    if (!e || e.paper == null) return;
    const agent = e.agent | 0;
    let teth = null;
    for (const s of slots) if (s && s.kind === K.TETHER && s.agent === agent && s.until === Infinity) { teth = s; break; }
    if (teth) endTether(teth);
    const lp = lastPath.get(agent);
    const travel = rr(0.95, 1.35);
    const tint = e.ok === false ? saturate(PL.RGB.pink, 1.8) : roleRGB(e.role);
    const opts = { kind: K.RETURN, agent, paper: e.paper, role: e.role, birth: clock, travel, tint };
    if (lp && lp.paper === e.paper) { opts.P = lp.P; opts.attach = lp.attach; }
    else opts.A = sim.paperAngle(e.paper);
    const s = spawn(opts);
    lastPath.delete(agent);
    const local = sim.paperAngleLocal(e.paper);
    addArc(local, HALF_SEG * 0.6, W.R_IN, 1.6, clock, 0, 0.32, 1.2, mixc(WHITE, tint, 0.4));
    nodeFx(s.P[0], clock + travel, 0.4, mixc(WHITE, tint, 0.4));
  }
  function onOutcome(e) {
    clock = PL.sim.t;
    if (!e || e.paper == null) return;
    // pale UI colours wash out to white once they are additive HDR light: push their chroma
    const rgb = saturate(e.result === 'review' ? PL.RGB.pink : PL.RGB.green, 2.3);
    const local = PL.sim.paperAngleLocal(e.paper);
    addArc(local, HALF_SEG * 0.96, W.R_IN, 3.0, clock, 1, 1, 2.6, rgb);
    addArc(local, HALF_SEG, W.R_IN - 0.002, 1.3, clock + 0.05, 2, 0.9, 2.2, rgb);
    addSprite([local, 0, 1, W.R_IN - 0.012], [0, clock, 1.6, 0], [0.22, 0.05, 1, 0], rgb);
    for (let k = 0; k < 12; k++) {
      const dir = k % 2 ? -1 : 1;
      addSprite([local + (rng() - 0.5) * HALF_SEG, dir * rr(0.2, 0.9), rr(2, 4.5), W.R_IN - rr(0, 0.01)],
        [rng() < 0.35 ? -rr(0.03, 0.12) : 0, clock + rr(0, 0.12), rr(0.4, 1.0), rr(1.3, 2.6)],
        [rr(0.9, 1.5), 0, 0, 0], rgb);
    }
  }
  /** a network node 0.3–0.8 away from the landing point (the reference's short sweeping combs) */
  function nearbySource(A) {
    const N = PL.network;
    const lx = Math.cos(A) * R_END, ly = Math.sin(A) * R_END;
    if (N && N.nodes && N.nodes.length && typeof N.nodeWorld === 'function') {
      let best = null, bestErr = Infinity;
      const want = rr(0.32, 0.75);
      for (let k = 0; k < 28; k++) {
        const id = Math.floor(rng() * N.nodes.length);
        let p; try { p = N.nodeWorld(id); } catch (e) { p = null; }
        if (!p || !isFinite(p[0])) continue;
        const r = Math.hypot(p[0], p[1]);
        if (r > 0.9) continue;
        const dd = Math.hypot(p[0] - lx, p[1] - ly) || 1;
        // prefer sources that lie inward of the landing point (the bundle can sweep in and still plug
        // in near-radially) over ones off to the side along the rail (they would force a hook)
        const inward = ((lx - p[0]) * Math.cos(A) + (ly - p[1]) * Math.sin(A)) / dd;
        const err = Math.abs(dd - want) + 0.22 * (1 - inward);
        if (err < bestErr) { bestErr = err; best = [p[0], p[1], p[2] || 0]; }
      }
      if (best && bestErr < 0.36) return best;
    }
    const a = A + rr(-0.5, 0.5), r = rr(0.3, 0.62);
    return [Math.cos(a) * r, Math.sin(a) * r, rr(-0.03, 0.06)];
  }
  /**
   * decorative traffic. opts.visible: land somewhere on screen (camera-aware fill),
   * otherwise anywhere; birth may be in the past (seeding mid-flight).
   */
  function spawnAmbient(birth, gainK, visibleOnly) {
    const sim = PL.sim;
    const travel = rr(1.1, 1.8);
    const age = clock - birth;
    let paper = -1, A = 0;
    if (visibleOnly) {
      const vis = [];
      for (let i = 0; i < W.SEG; i++) { const a = sim.paperAngle(i) + sim.ringSpeed * (travel - age); if (railVisible(a, 0.1)) vis.push([i, a]); }
      if (!vis.length) return false;
      // prefer the hottest visible papers (where the work is)
      vis.sort((x, y) => sim.heat[y[0]] - sim.heat[x[0]] + (rng() - 0.5) * 1.2);
      [paper, A] = vis[Math.floor(Math.pow(rng(), 1.6) * vis.length)];
    } else {
      paper = Math.floor(rng() * W.SEG);
      A = sim.paperAngle(paper) + sim.ringSpeed * (travel - age);
    }
    const role = PL.pick(PL.DATA.ROLES, rng);
    const agent = Math.floor(rng() * 12);
    const src = visibleOnly || rng() < 0.6 ? nearbySource(A) : nodePos(agent);
    const g = gainK || 1;
    spawn({ kind: K.AMBIENT, agent, paper, role, birth, travel, A, src, gain: 0.42 * g });
    plugFx(sim.paperAngleLocal(paper), birth + travel, 0.4 * g, mixc(WHITE, roleRGB(role), 0.3), 3);
    return true;
  }

  /* ---------------------------------------------------------------- selection / hover focus */
  let focusSel = -1, focusHov = -1, busSel = -1, busHov = -1, lastProbe = -10;
  const paperIdx = (v, fb) => {
    const x = Number.isInteger(v) ? v : fb;
    return x >= 0 && x < W.SEG ? x : -1;
  };
  /** steady socket marker on the inner rail (reserved arc slots, rewritten only on change) */
  function setSocket(slot, paper, gain) {
    if (paper < 0) { const o = slot * AF; arcData[o + 4] = -1e6; arcData[o + 7] = 0; markDirty('arc', o, o + AF); return; }
    addArc(PL.sim.paperAngleLocal(paper), HALF_SEG * 0.97, W.R_IN - 0.0075, 1.3, clock, 3, gain, 1e9, WHITE, slot);
  }
  /** a quick probe bundle into a freshly selected paper (along its live tether if an agent works on it) */
  function probe(paper) {
    const sim = PL.sim;
    const pp = sim.papers[paper];
    const agent = pp && pp.agent >= 0 ? pp.agent : -1;
    const travel = rr(0.8, 1.0);
    const A = sim.paperAngle(paper) + sim.ringSpeed * travel;
    const role = agent >= 0 && sim.agents[agent] ? sim.agents[agent].role : 'UI';
    const lp = agent >= 0 ? lastPath.get(agent) : null;
    const o = { kind: K.AMBIENT, agent: Math.max(agent, 0), paper, role, birth: clock, travel, A, gain: 0.95, probe: true };
    if (lp && lp.paper === paper) { o.P = lp.P; o.attach = lp.attach; } else o.src = agent >= 0 ? nodePos(agent) : nearbySource(A);
    spawn(o);
    plugFx(sim.paperAngleLocal(paper), clock + travel, 0.75, mixc(WHITE, roleRGB(role), 0.3), 5);
  }

  /* ---------------------------------------------------------------- landings (choreography hook)
     The moment a bundle's heads reach the rail is the beat other modules can sync to: the bus gets
     'plug' {paper, agent, kind 'dispatch'|'ambient'|'probe', visible (rail point on screen), angle (world),
     local (ring-local), t (sim s), gain}, and PL.fibers.landings(maxAge) lists the recent ones (newest
     last). Return bundles end at the node and tethers never "land", so neither is reported. */
  const landings = [];
  function scanLandings() {
    for (let i = 0; i <= maxSlotUsed; i++) {
      const s = slots[i];
      if (!s || s.landed) continue;
      const tl = s.birth + s.travel;
      if (tl > clock) continue;
      s.landed = true;
      if (clock - tl > 0.5 || s.paper == null || s.paper < 0) continue;   // stale (caught up after a pause)
      const ev = {
        paper: s.paper, agent: s.agent, kind: s.kind === K.DISPATCH ? 'dispatch' : s.probe ? 'probe' : 'ambient',
        visible: railVisible(s.endA, 0.02), angle: s.endA, local: PL.sim.paperAngleLocal(s.paper), t: tl, gain: s.gain,
      };
      landings.push(ev);
      if (landings.length > 48) landings.splice(0, landings.length - 48);
      PL.bus.emit('plug', ev);
    }
  }

  /* ---------------------------------------------------------------- public API (for overlay / HUD) */
  PL.fibers = {
    /** recent plug-ins (see 'plug' above), newest last; maxAge in sim seconds (default 1.5) */
    landings(maxAge = 1.5) { return landings.filter((l) => clock - l.t <= maxAge); },
    K,
    /** live bundles with their current head position (world, before the tiny ring-follow bend) */
    active() {
      const out = [];
      for (const s of slots) {
        if (!s || s.until < clock || s.kind === K.TETHER) continue;
        const sl = clamp((clock - s.birth) / s.travel);
        const h = 0.45 * sl + 0.55 * (1 - Math.pow(1 - sl, 3)); // progress along the path
        out.push({ kind: s.kind, agent: s.agent, paper: s.paper, h, head: bezAt(s.P, s.kind === K.RETURN ? 1 - h : h), landed: clock >= s.birth + s.travel });
      }
      return out;
    },
    stats() { return { slots: slots.filter((s) => s && s.until >= clock).length, spawned: spawnCounter }; },
    /** debug: the live pool (read-only use) */
    _slots: () => slots,
  };

  /* ---------------------------------------------------------------- module */
  PL.stageModule('fibers', {
    order: 40,
    init(st) {
      stage = st; gl = st.gl;
      clock = PL.sim.t;
      G.fiber = makeBatch('fiber', FIBER_VS, FIBER_FS, strip(SEGS), [['aUV', 2]], IF, MAXB * MAXF,
        [['iP0', 3], ['iP1', 3], ['iP2', 3], ['iP3', 3], ['iT', 4], ['iO', 4], ['iW', 4], ['iL', 4], ['iC', 4], ['iX', 4], ['iY', 4]]);
      G.arc = makeBatch('arc', ARC_VS, ARC_FS, (() => { const n = 28, a = new Float32Array((n + 1) * 4); for (let i = 0; i <= n; i++) { const v = i / n * 2 - 1; a.set([v, -1, v, 1], i * 4); } return a; })(),
        [['aV', 2]], AF, MAXARC, [['iA0', 4], ['iA1', 4], ['iA2', 4]]);
      G.spr = makeBatch('spr', SPR_VS, SPR_FS, new Float32Array([-1, -1, 1, -1, -1, 1, 1, 1]), [['aQ', 2]], SF, MAXSPR,
        [['iS0', 4], ['iS1', 4], ['iS2', 4], ['iS3', 4]]);
      fiberData = G.fiber.data; arcData = G.arc.data; sprData = G.spr.data;
      for (let i = 0; i < MAXB * MAXF; i++) { fiberData[i * IF + 12] = -1e6; fiberData[i * IF + 13] = 1; }
      for (let i = 0; i < MAXARC; i++) { arcData[i * AF + 4] = -1e6; arcData[i * AF + 7] = 0; }
      for (let i = 0; i < MAXSPR; i++) { sprData[i * SF + 5] = -1e6; sprData[i * SF + 6] = 0; }
      markDirty('fiber', 0, fiberData.length); markDirty('arc', 0, arcData.length); markDirty('spr', 0, sprData.length);

      PL.bus.on('dispatch', (e) => onDispatch(e));
      PL.bus.on('land', (e) => onLand(e));
      PL.bus.on('complete', (e) => onComplete(e));
      PL.bus.on('outcome', (e) => onOutcome(e));
      PL.bus.on('select', (e) => { busSel = e && Number.isInteger(e.paper) ? e.paper : -1; });
      PL.bus.on('hover', (e) => { busHov = e && Number.isInteger(e.paper) ? e.paper : -1; });

      // the first frame is already "in flight": a few bundles mid-travel
      spawnAmbient(clock - 0.55, 2.0, true);
      spawnAmbient(clock - 1.05, 1.6, true);
      spawnAmbient(clock - 0.2, 1.4, false);
      lastDispatch = clock;
    },
    update(dt) {
      const sim = PL.sim;
      clock = sim.t;
      // listeners fire inside sim.update with sim.t already advanced, so `clock` stays in sync via the handlers
      for (let i = 0; i < 12; i++) {
        const a = sim.agents[i];
        const rate = a ? a.rate || 0 : 0;
        const working = a && a.state === 'working' ? 1 : 0;
        agentAct[i] = PL.damp(agentAct[i], working * clamp(rate / 2200), 3, dt);
        agentPhase[i] = (agentPhase[i] + dt * (0.22 + 0.32 * clamp(rate / 2300))) % 3000;
      }
      // selection / hover (overlay keeps PL.stage.selected / hover current; bus events are the fallback)
      const sel = paperIdx(stage.selected, busSel), hov = paperIdx(stage.hover, busHov);
      if (sel !== focusSel) {
        focusSel = sel;
        setSocket(MAXARC - 1, sel, 0.95);
        if (sel >= 0 && clock - lastProbe > 0.45) { lastProbe = clock; probe(sel); }
      }
      if (hov !== focusHov) { focusHov = hov; setSocket(MAXARC - 2, hov !== sel ? hov : -1, 0.5); }
      if (dt <= 0) return;
      scanLandings();
      // ambient: the stage must never look dead
      if (clock - lastDispatch > 2.0) {
        ambientWait -= dt;
        if (ambientWait <= 0) { spawnAmbient(clock, 1, false); ambientWait = rr(0.9, 1.6); }
      } else ambientWait = 0;
      // camera-aware fill: keep 3 (panorama: 4) bundles in flight inside the current shot
      if (clock - lastFill > fillGap) {
        const want = stage.cam.p.vh > 4 ? 4 : 3;
        let inView = 0;
        for (const s of slots) {
          if (!s || s.kind === K.TETHER || s.kind === K.RETURN || s.until < clock || clock > s.birth + s.travel + 0.45) continue;
          if (railVisible(s.endA, 0.02)) inView++;
        }
        if (inView < want) { spawnAmbient(clock, rr(1.9, 2.4), true); lastFill = clock; fillGap = rr(0.3, 0.75); }
      }
    },
    draw(st) {
      if (!G.fiber) return;
      flush('fiber'); flush('arc'); flush('spr');
      const sim = PL.sim;
      const c = sim.t;
      // sprites (glows under everything)
      let p = G.spr.prog.use();
      p.set('uClock', c);
      st.blend('add');
      gl.bindVertexArray(G.spr.vao);
      gl.drawArraysInstanced(gl.TRIANGLE_STRIP, 0, 4, MAXSPR);
      // fibers
      if (maxSlotUsed >= 0) {
        p = G.fiber.prog.use();
        p.set('uClock', c); p.set('uRingSpeed', sim.ringSpeed || 0);
        p.set('uAgentPhase', agentPhase); p.set('uAgentAct', agentAct);
        p.set('uSel', focusSel); p.set('uHov', focusHov); p.set('uTrail', 0);
        gl.bindVertexArray(G.fiber.vao);
        gl.drawArraysInstanced(gl.TRIANGLE_STRIP, 0, 2 * (SEGS + 1), (maxSlotUsed + 1) * MAXF);
      }
      // rail arcs
      p = G.arc.prog.use();
      p.set('uClock', c);
      gl.bindVertexArray(G.arc.vao);
      gl.drawArraysInstanced(gl.TRIANGLE_STRIP, 0, G.arc.verts, MAXARC);
      gl.bindVertexArray(null);
    },
    /** long-exposure pass (contract 7: gl.js calls it with its decaying trail buffer bound, additive blend,
        same camera). Only the travelling heads + tether packets: each strip is remapped onto a short window
        behind its head in the vertex shader, so this costs a fraction of the main fiber pass. */
    drawTrail(st) {
      if (!G.fiber || maxSlotUsed < 0) return;
      flush('fiber');
      const sim = PL.sim;
      const p = G.fiber.prog.use();
      p.set('uClock', sim.t); p.set('uRingSpeed', sim.ringSpeed || 0);
      p.set('uAgentPhase', agentPhase); p.set('uAgentAct', agentAct);
      p.set('uSel', focusSel); p.set('uHov', focusHov);
      p.set('uTrail', 1); p.set('uTrailGain', 0.9);
      gl.bindVertexArray(G.fiber.vao);
      gl.drawArraysInstanced(gl.TRIANGLE_STRIP, 0, 2 * (SEGS + 1), (maxSlotUsed + 1) * MAXF);
      p.set('uTrail', 0);
      gl.bindVertexArray(null);
    },
  });
})();
