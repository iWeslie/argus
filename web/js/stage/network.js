/* =====================================================================
   ARGUS — stage module 'network' (order 20)
   The neural-network web that fills the turntable's interior.

   Draw layers (all additive light, HDR):
     1. haze     faint luminous lens + glow at the web's hubs
     2. web      ~1950 long hairline curves evaluated on the GPU
                 (instanced triangle strips): rim-to-rim chords, rays,
                 hub chords (denser brighter knots), large-radius arcs,
                 tilted 3D orbits (read as ellipses), rim-concentric arcs.
                 Differential slow drift (parallax), depth cue, rare
                 travelling glints. LOD by on-screen density: at the
                 panorama a seeded subset at low alpha (fine web, no blob).
     3. edges    a TRUE layered network 16-24-32-40-40-32-24-12 placed in
                 3D (layers = concentric arcs about a focus behind the
                 input side, z per layer), sparse weighted Bézier synapses
                 (negative weights dashed). Comets run along them:
                   dispatch {agent}  forward pass converging on output
                                     node `agent` (+ distractor spread)
                   complete {agent}  faint backward (gradient) pass,
                                     green = matched, pink = review
                   phase             a full layer-by-layer sweep
                   ambient           continuous low chatter
     4. markers  tiny squares / dots / ringlets scattered in the volume
     5. heads    bright travelling dots at every comet head
     6. nodes    input = squares, hidden = rings sized by activation
                 (inner dot when active), output = double rings with the
                 agent's live progress arc in its role colour
     7. labels   layer tags along their rows + agent tags (close zoom only)
     8. hover    nearest node under the pointer (close zoom): reticle,
                 neighbour rings, flowing synapses, live readout card
     9. trace    PL.stage.selected / PL.stage.hover (papers, kept by
                 overlay.js; bus 'select'/'hover' as fallback) light the
                 paper's route: input token (paper mod 16) -> strongest
                 synapse chain that can reach its agent's output node.
                 Draws in layer by layer, carries a flowing current,
                 reticles on both ends, a readout card at the first
                 on-screen hop, and re-pulses every 2.6 s while selected.

   Time base: PL.sim.t (sim seconds; freezes on pause).
   Exports PL.network at script load (before init) — see the bottom.
   ===================================================================== */
(function () {
  'use strict';
  const PL = window.PL;
  const TAU = PL.TAU;
  const clamp = PL.clamp;

  /* ================================================================ constants */
  const RD = 0.992;                                   // everything lives inside this xy radius (inner rail = 1.0)
  const LAYERS = [16, 24, 32, 40, 40, 32, 24, 12];    // output layer = one node per agent
  const NL = LAYERS.length;
  const LAYER_TAG = ['INPUT', 'EMBED', 'DENSE', 'ATTN', 'ATTN', 'DENSE', 'PROJ', 'ROUTE'];
  const LAYER_FN = ['TOK', 'GELU', 'GELU', 'QK·V', 'QK·V', 'GELU', 'TANH', 'SOFTMAX'];
  const FLOW = 1.95;       // world angle toward which the forward pass flows (output side)
  const FOCUS = 1.34;      // layer rows bend about a focus just behind the input side (strongly curved arcs)
  const X0 = -0.62, X1 = 0.8; // row apex positions along the flow axis (input .. output)
  const STEP = 0.1;        // forward pass: seconds per layer
  const EDGE_TEX_W = 1024; // edge state texture width (2 texels per edge)
  const NODE_TEX_W = 256;
  const MARK_W = 1024;     // selection / hover mark texture: edges at [0,E), nodes at [E, E+N)

  const now = () => (PL.sim ? PL.sim.t : 0);

  /* ================================================================ shared shape + drift (JS mirror of the GLSL) */
  /** lens envelope: z collapses to 0 at the rim so the web is anchored to the inner rail */
  function shapeInto(p, out) {
    const q = (p[0] * p[0] + p[1] * p[1]) / (RD * RD);
    out[0] = p[0]; out[1] = p[1]; out[2] = p[2] * Math.sqrt(Math.max(0, 1 - q));
    return out;
  }
  /** very slow z-rotation (bounded, so camera shots keep their framing) + tiny wobble */
  function driftParams(t) {
    return {
      th: 0.30 * (Math.sin(t * 0.0105 + 0.4) - Math.sin(0.4)) + 0.07 * (Math.sin(t * 0.029 + 2.1) - Math.sin(2.1)),
      rx: 0.045 * Math.sin(t * 0.071 + 0.3),
      ry: 0.036 * Math.sin(t * 0.053 + 1.7),
    };
  }
  /** column-major mat4 = Rz(th) * Rx(rx) * Ry(ry) */
  function driftMatrix(t, out) {
    out = out || new Float32Array(16);
    const { th, rx, ry } = driftParams(t);
    const cz = Math.cos(th), sz = Math.sin(th), cx = Math.cos(rx), sx = Math.sin(rx), cy = Math.cos(ry), sy = Math.sin(ry);
    // A = Rx * Ry (row-major rows)
    const a00 = cy, a01 = 0, a02 = sy;
    const a10 = sx * sy, a11 = cx, a12 = -sx * cy;
    const a20 = -cx * sy, a21 = sx, a22 = cx * cy;
    // M = Rz * A
    const m00 = cz * a00 - sz * a10, m01 = cz * a01 - sz * a11, m02 = cz * a02 - sz * a12;
    const m10 = sz * a00 + cz * a10, m11 = sz * a01 + cz * a11, m12 = sz * a02 + cz * a12;
    const m20 = a20, m21 = a21, m22 = a22;
    out[0] = m00; out[1] = m10; out[2] = m20; out[3] = 0;
    out[4] = m01; out[5] = m11; out[6] = m21; out[7] = 0;
    out[8] = m02; out[9] = m12; out[10] = m22; out[11] = 0;
    out[12] = 0; out[13] = 0; out[14] = 0; out[15] = 1;
    return out;
  }
  const _M = new Float32Array(16), _s = [0, 0, 0];
  function placeJS(p, t) {
    driftMatrix(t, _M); shapeInto(p, _s);
    return [_M[0] * _s[0] + _M[4] * _s[1] + _M[8] * _s[2], _M[1] * _s[0] + _M[5] * _s[1] + _M[9] * _s[2], _M[2] * _s[0] + _M[6] * _s[1] + _M[10] * _s[2]];
  }

  /* ================================================================ network layout (pure JS, at load) */
  const rng = PL.mulberry32(0x4e3757);
  const cf = Math.cos(FLOW), sf = Math.sin(FLOW);
  const toWorld = (lx, ly) => [lx * cf - ly * sf, lx * sf + ly * cf];

  const nodes = [];   // {id, layer, i, s, p:[x,y,z] (raw, before lens + drift), kind 0 in / 1 hidden / 2 out, agent, fw (row focus, world), tan (row tangent, world)}
  const layers = [];  // {index, size, start, nodes:[ids], tag, fn}
  /** contiguous range [lo, hi] around φ = 0 of the circle C + R(cos φ, sin φ) that stays inside rLim */
  function rowRange(cx, cy, R, rLim) {
    const inside = (ph) => Math.hypot(cx + R * Math.cos(ph), cy + R * Math.sin(ph)) < rLim;
    const st = 0.004;
    let hi = 0, lo = 0;
    while (hi < Math.PI && inside(hi + st)) hi += st;
    while (lo > -Math.PI && inside(lo - st)) lo -= st;
    return [lo, hi];
  }
  for (let k = 0; k < NL; k++) {
    const n = LAYERS[k];
    const inner = k > 0 && k < NL - 1;
    const xk = X0 + k * ((X1 - X0) / (NL - 1)) + (inner ? (rng() - 0.5) * 0.05 : 0);
    // every row bends about its own focus, so the rows fan and breathe instead of stacking as ruled stripes
    const fx = -FOCUS + (inner ? (rng() - 0.5) * 0.26 : 0), fy = (rng() - 0.5) * 0.22;
    const Rk = xk - fx;
    const [lo, hi] = rowRange(fx, fy, Rk, 0.875);
    const span = k === 0 ? 0.82 : k === NL - 1 ? 0.6 : 0.9;
    const zk = 0.32 * Math.sin(Math.PI * (k + 0.5) / NL) - 0.1;
    const tilt = (rng() - 0.5) * 0.22;
    const fw = toWorld(fx, fy);
    const layer = { index: k, size: n, start: nodes.length, nodes: [], tag: LAYER_TAG[k], fn: LAYER_FN[k], fw, R: Rk };
    for (let i = 0; i < n; i++) {
      const s = n === 1 ? 0 : (i / (n - 1)) * 2 - 1;
      // hand-placed, not ruled: jitter ±0.02 along the arc and ±0.015 across it (the labelled output row
      // stays nearly even so its agent tags never collide)
      const jk = k === NL - 1 ? 0.3 : 1;
      const phi = (s < 0 ? -s * lo : s * hi) * span + (rng() - 0.5) * 0.04 * jk / Rk;
      const R = Rk + (rng() - 0.5) * 0.03 * jk;
      const w = toWorld(fx + R * Math.cos(phi), fy + R * Math.sin(phi));
      const z = zk + tilt * s + (rng() - 0.5) * 0.03;
      const node = { id: nodes.length, layer: k, i, s, p: [w[0], w[1], z], kind: k === 0 ? 0 : k === NL - 1 ? 2 : 1, agent: k === NL - 1 ? i : -1, seed: rng(), fw, tan: toWorld(-Math.sin(phi), Math.cos(phi)) };
      nodes.push(node); layer.nodes.push(node.id);
    }
    layers.push(layer);
  }

  const edges = [];   // {id, a, b, w, neg, layer (source layer), curve:[p0,p1,p2,p3]}
  const edgesIn = nodes.map(() => []), edgesOut = nodes.map(() => []);
  function addEdge(a, b, w) {
    for (const e of edgesOut[a]) if (edges[e].b === b) return false;
    const e = { id: edges.length, a, b, w, neg: rng() < 0.17, layer: nodes[a].layer };
    edges.push(e); edgesOut[a].push(e.id); edgesIn[b].push(e.id);
    return true;
  }
  for (let k = 0; k < NL - 1; k++) {
    const A = layers[k], B = layers[k + 1];
    for (const ai of A.nodes) {
      const a = nodes[ai];
      const cands = B.nodes.slice().sort((x, y) => Math.abs(nodes[x].s - a.s) - Math.abs(nodes[y].s - a.s));
      const m = 2 + Math.floor(rng() * 2.4);
      for (let j = 0; j < m; j++) {
        const pi = Math.min(cands.length - 1, Math.floor(Math.pow(rng(), 1.5) * Math.min(7, cands.length)));
        addEdge(ai, cands[pi], 0.22 + 0.78 * Math.pow(rng(), 0.8));
      }
      if (rng() < 0.14) addEdge(ai, B.nodes[Math.floor(rng() * B.size)], 0.12 + 0.35 * rng());
    }
    // guarantee fan-in (output nodes need several predecessors for a convincing convergence)
    for (const bi of B.nodes) {
      const b = nodes[bi];
      const want = k + 1 === NL - 1 ? 5 : 2;
      if (edgesIn[bi].length >= want) continue;
      const cands = A.nodes.slice().sort((x, y) => Math.abs(nodes[x].s - b.s) - Math.abs(nodes[y].s - b.s));
      for (let j = 0; j < cands.length && edgesIn[bi].length < want; j++) addEdge(cands[j], bi, 0.3 + 0.6 * rng());
    }
  }
  // gently curved cubic Béziers that leave/enter each node along the flow (radial from its row's focus)
  for (const e of edges) {
    const a = nodes[e.a].p, b = nodes[e.b].p, fa = nodes[e.a].fw, fb = nodes[e.b].fw;
    const dax = a[0] - fa[0], day = a[1] - fa[1], la = Math.hypot(dax, day);
    const dbx = b[0] - fb[0], dby = b[1] - fb[1], lb = Math.hypot(dbx, dby);
    const g = Math.hypot(b[0] - a[0], b[1] - a[1]) * 0.42;
    const lift = (rng() - 0.5) * 0.06;
    e.curve = [a.slice(), [a[0] + dax / la * g, a[1] + day / la * g, a[2] + lift], [b[0] - dbx / lb * g, b[1] - dby / lb * g, b[2] + lift], b.slice()];
    e.len = Math.hypot(b[0] - a[0], b[1] - a[1]);
  }

  /* ================================================================ public API (available before init) */
  const OUT0 = layers[NL - 1].start;
  const network = (PL.network = {
    LAYERS: LAYERS.slice(),
    layers,
    nodes,
    edges,
    radius: RD,
    flowAngle: FLOW,
    passDuration: STEP * (NL - 1),   // dispatch -> forward pass reaches the output node after this many seconds
    /** CURRENT world position [x,y,z] of agent i's output node (lens + drift applied, same as the shaders) */
    outputNode(i) {
      const n = nodes[OUT0 + (((i | 0) % 12) + 12) % 12];
      return placeJS(n.p, now());
    },
    /** CURRENT world position of any node id */
    nodeWorld(id) { const n = nodes[clamp(id | 0, 0, nodes.length - 1)]; return placeJS(n.p, now()); },
    inputNode(i) { return placeJS(nodes[(((i | 0) % LAYERS[0]) + LAYERS[0]) % LAYERS[0]].p, now()); },
    /** unit world direction in which the forward pass leaves agent i's output node */
    outputDir(i) {
      const n = nodes[OUT0 + (((i | 0) % 12) + 12) % 12];
      const dx = n.p[0] - n.fw[0], dy = n.p[1] - n.fw[1], l = Math.hypot(dx, dy) || 1;
      driftMatrix(now(), _M);
      const x = dx / l, y = dy / l;
      return [_M[0] * x + _M[4] * y, _M[1] * x + _M[5] * y, _M[2] * x + _M[6] * y];
    },
    driftMatrix: (t) => driftMatrix(t != null ? t : now()),
    /** trigger a forward pass toward agent i (no-op before init) */
    pulse(agent, amp) { if (network._pulse) network._pulse(agent, amp); },
    /** route of paper p through the net: {paper, agent, src (input node id), out (output node id), nodes:[ids], path:[edge ids]} */
    trace(paper) { return network._trace ? network._trace(paper | 0) : null; },
    /** the paper currently traced by the selection / hover (-1 none) */
    traced: () => (network._traced ? network._traced() : { selected: -1, hover: -1 }),
    activation: null, // Float32Array per node, live after init
  });

  /* ================================================================ GLSL */
  const COMMON = `
#define RD ${RD.toFixed(4)}
uniform mat4 uDrift;
uniform float uDriftAng;
uniform float uNT;
vec3 shapeP(vec3 p){ float q = dot(p.xy, p.xy) / (RD * RD); p.z *= sqrt(max(0.0, 1.0 - q)); return p; }
vec3 placeP(vec3 p, float extra){ p = shapeP(p); p.xy = rot2(p.xy, extra); return (uDrift * vec4(p, 1.0)).xyz; }
`;
  const CURVE_AT = `
vec3 curveAt(float t){
  if (aA.w < 0.5) { float s = 1.0 - t; return s*s*s*aA.xyz + 3.0*s*s*t*aB.xyz + 3.0*s*t*t*aC.xyz + t*t*t*aD.xyz; }
  float a = mix(aD.x, aD.y, t) + aD.z * uNT;
  return aA.xyz + aB.xyz * cos(a) + aC.xyz * sin(a);
}`;

  /* -- curves: web + network edges (instanced strips; per instance 6 x vec4) */
  const CURVE_VS = (defs) => PL.GLSL.HEAD + defs + COMMON + `
uniform float uSeg;
uniform float uWidth;
uniform float uKeep;
uniform float uLodA;
uniform sampler2D uEdgeTex;
uniform sampler2D uNodeTex;
uniform sampler2D uMarkTex;
uniform float uSelA;
uniform float uHovA;
uniform float uHover;
uniform float uCamDist;
in vec4 aA; in vec4 aB; in vec4 aC; in vec4 aD; in vec4 aE; in vec4 aF;
out float vT; out float vEdge; out float vHalf; out float vCov; out float vA; out float vR;
flat out vec4 vInfo;
#ifdef EDGES
flat out vec4 vP0; flat out vec4 vP1; flat out float vAct; flat out float vHov; flat out vec3 vMk;
#endif
${CURVE_AT}
void main(){
  float seed = aB.w;
  int vid = gl_VertexID;
  float t = float(vid >> 1) / uSeg;
  float side = (vid & 1) == 0 ? -1.0 : 1.0;
  vT = t; vEdge = side; vInfo = vec4(seed, aE.y, aE.z, aF.w);
  vHalf = 1.0; vCov = 0.0; vA = 0.0; vR = 0.0;
  float wMul = 1.0;
#ifdef EDGES
  vP0 = vec4(0.0); vP1 = vec4(0.0); vAct = 0.0;
  vHov = (abs(aF.y - uHover) < 0.5 ? 1.0 : 0.0) + (abs(aF.z - uHover) < 0.5 ? 2.0 : 0.0);
  // selection / hover trace (paper -> input token -> ... -> agent output)
  int mi = int(aF.x + 0.5);
  vec4 mk = texelFetch(uMarkTex, ivec2(mi % ${MARK_W}, mi / ${MARK_W}), 0);
  vMk = vec3(mk.r * uSelA, mk.g * uHovA, aE.w);
  wMul = 1.0 + 0.9 * max(vMk.x, vMk.y);
#endif
  if (seed > uKeep) { gl_Position = vec4(2.0, 2.0, 2.0, 1.0); return; }
  float extra = uDriftAng * (aE.x - 1.0);
  vec3 p = placeP(curveAt(t), extra);
  float h = 0.5 / uSeg;
  vec3 pa = placeP(curveAt(max(t - h, 0.0)), extra);
  vec3 pb = placeP(curveAt(min(t + h, 1.0)), extra);
  vec4 c = uViewProj * vec4(p, 1.0);
  vec4 ca = uViewProj * vec4(pa, 1.0), cb = uViewProj * vec4(pb, 1.0);
  vec2 sa = ca.xy / max(ca.w, 1e-4) * uRes, sb = cb.xy / max(cb.w, 1e-4) * uRes;
  vec2 dir = sb - sa; float L = length(dir);
  dir = L > 1e-6 ? dir / L : vec2(1.0, 0.0);
  vec2 nrm = vec2(-dir.y, dir.x);
  // pseudo depth of field: strands nearer the eye than the camera target draw wider and softer, farther
  // ones thinner and dimmer, so the tilted BUILD / REVIEW shots read as a volume instead of a decal
  float dq = clamp(uCamDist / max(distance(p, uEye), 1e-3), 0.6, 1.7);
  float wq = clamp(dq * dq, 0.5, 2.2);
  float iq = dq < 1.0 ? dq * dq : inversesqrt(wq);
  float wpx = uWidth * aD.w * uDpr * wMul * wq;
  float drawW = max(wpx, 1.0);
  vHalf = drawW * 0.5 + 1.0;
  vCov = min(wpx, 1.0);
  c.xy += nrm * side * vHalf / (0.5 * uRes) * c.w;
  gl_Position = c;
  vR = length(p.xy);
#ifdef EDGES
  int ei = int(aF.x + 0.5);
  int i0 = ei * 2, i1 = ei * 2 + 1;
  vP0 = texelFetch(uEdgeTex, ivec2(i0 % ${EDGE_TEX_W}, i0 / ${EDGE_TEX_W}), 0);
  vP1 = texelFetch(uEdgeTex, ivec2(i1 % ${EDGE_TEX_W}, i1 / ${EDGE_TEX_W}), 0);
  float actA = texelFetch(uNodeTex, ivec2(int(aF.y + 0.5), 0), 0).z;
  float actB = texelFetch(uNodeTex, ivec2(int(aF.z + 0.5), 0), 0).z;
  vAct = clamp(min(actA, actB), 0.0, 1.2);
  vA = aC.w * iq;
#else
  // slow breathing bands across the web (it never sits perfectly still)
  float br = 0.8 + 0.2 * sin(dot(p.xy, vec2(0.8, 0.6)) * 4.0 - uNT * 0.31 + seed * 2.0);
  // depth cue: strands nearer the camera (higher z in the lens) read slightly brighter
  float dz = clamp(0.88 + 0.75 * p.z, 0.62, 1.15);
  vA = aC.w * uLodA * br * dz * iq;
#endif
}`;

  const CURVE_FS = (defs) => PL.GLSL.HEAD + defs + COMMON + `
uniform vec3 uPal[8];
uniform float uLodA;
uniform float uEdgeGain;
uniform float uCometGain;
uniform float uHoverA;
uniform float uSelT;
uniform float uHovT;
in float vT; in float vEdge; in float vHalf; in float vCov; in float vA; in float vR;
flat in vec4 vInfo;
#ifdef EDGES
flat in vec4 vP0; flat in vec4 vP1; flat in float vAct; flat in float vHov; flat in vec3 vMk;
#endif
out vec4 o;
#ifdef EDGES
vec3 comet(vec4 P, float t){
  if (P.y <= 0.0) return vec3(0.0);
  float age = uNT - P.x; float dur = abs(P.z);
  if (age < 0.0 || age > dur * 5.0 + 1.5) return vec3(0.0);
  float h = age / dur;
  float x = P.z < 0.0 ? 1.0 - t : t;
  float d = h - x;                                        // > 0 behind the head
  float head = smoothstep(-0.025, 0.0, d) * exp(-max(d, 0.0) * 5.5);
  float after = step(0.0, d) * 0.22 * exp(-max(age - dur, 0.0) * 2.4);
  return uPal[int(P.w + 0.5)] * P.y * (head * 2.4 + after);
}
#endif
void main(){
  float dpx = abs(vEdge) * vHalf;
  float aa = clamp(vHalf - 0.5 - dpx, 0.0, 1.0) * vCov;
  float rim = smoothstep(RD, RD - 0.06, vR);
  vec3 col;
#ifdef EDGES
  float dash = vInfo.w > 0.5 ? step(0.42, fract(vT * vInfo.z / 0.016)) : 1.0;
  col = vec3((vA * dash + vAct * vAct * 0.08) * uEdgeGain);
  col += (comet(vP0, vT) + comet(vP1, vT)) * uCometGain;
  if (vHov > 0.5) {
    // hovered node: its synapses light up with dashes flowing a -> b (into it / out of it)
    float flow = fract(vT * vInfo.z / 0.028 - uNT * 1.4);
    col += vec3(0.14 + 0.55 * smoothstep(0.7, 1.0, flow)) * uHoverA;
  }
  if (vMk.x + vMk.y > 0.002) {
    // selected / hovered paper: its trace draws in layer by layer (input -> output), then carries
    // a steady current of dashes toward the agent's output node (real time: keeps flowing when paused)
    float lay = vMk.z + vT;
    float revS = smoothstep(0.0, 0.07, uSelT * 9.0 - lay * 0.55);
    float revH = smoothstep(0.0, 0.07, uHovT * 12.0 - lay * 0.55);
    float m = vMk.x * revS + vMk.y * revH * 0.75;
    float far = smoothstep(0.0025, 0.006, uPxWorld * uDpr);   // panorama: read as a continuous line, not beads
    float flow = fract(vT * vInfo.z / mix(0.034, 0.06, far) - uRTime * 0.9);
    float dsh = smoothstep(0.62, 0.96, flow) * (1.0 - smoothstep(0.96, 1.0, flow));
    // a bright leading front while it draws in
    float front = exp(-pow((uSelT * 9.0 - lay * 0.55) * 6.0, 2.0)) * vMk.x;
    col += vec3(0.16 + 0.22 * far + 0.85 * (1.0 - 0.55 * far) * dsh) * m + vec3(1.4) * front;
  }
#else
  float ends = smoothstep(0.0, 0.03, vT) * smoothstep(1.0, 0.97, vT);
  col = vec3(vA * ends);
  float g = vInfo.y;
  if (g > 0.0) {
    float sp = 0.022 + 0.05 * fract(vInfo.x * 13.7);
    float hp = fract(uNT * sp + vInfo.x * 7.3) * 1.4 - 0.2;
    float dd = vT - hp;
    float gl = dd < 0.0 ? exp(dd * 60.0) : exp(-dd * dd * 9000.0);   // short trailing streak, crisp head
    col += vec3(g * 0.75 * gl * min(1.0, uLodA * 1.6));
  }
#endif
  col *= aa * rim;
  float a = max(col.r, max(col.g, col.b));
  if (a < 0.0008) discard;
  o = vec4(col, min(a, 1.0));
}`;

  /* -- comet heads: one point per (edge, slot) */
  const HEAD_VS = PL.GLSL.HEAD + COMMON + `
uniform sampler2D uEdgeTex;
uniform float uSlot;
uniform float uHeadScale;
uniform float uCometGain;
uniform vec3 uPal[8];
in vec4 aA; in vec4 aB; in vec4 aC; in vec4 aD; in vec4 aE; in vec4 aF;
out float vSize; flat out vec3 vCol;
${CURVE_AT}
void main(){
  int ei = int(aF.x + 0.5) * 2 + int(uSlot);
  vec4 P = texelFetch(uEdgeTex, ivec2(ei % ${EDGE_TEX_W}, ei / ${EDGE_TEX_W}), 0);
  float age = uNT - P.x; float dur = max(abs(P.z), 1e-3);
  float h = age / dur;
  vCol = vec3(0.0); vSize = 1.0;
  if (P.y <= 0.0 || h < 0.0 || h > 1.0) { gl_Position = vec4(2.0, 2.0, 2.0, 1.0); gl_PointSize = 1.0; return; }
  float x = P.z < 0.0 ? 1.0 - h : h;
  vec3 p = placeP(curveAt(x), 0.0);
  gl_Position = uViewProj * vec4(p, 1.0);
  float amp = P.y * smoothstep(0.0, 0.08, h) * (0.75 + 0.25 * smoothstep(1.0, 0.85, h));
  vCol = uPal[int(P.w + 0.5)] * amp * uCometGain;
  vSize = (5.0 + 9.0 * min(P.y, 1.2)) * uHeadScale * uDpr;
  gl_PointSize = vSize;
}`;
  const HEAD_FS = PL.GLSL.HEAD + `
in float vSize; flat in vec3 vCol; out vec4 o;
void main(){
  vec2 q = gl_PointCoord * 2.0 - 1.0;
  float r = length(q) * vSize * 0.5;          // device px from centre
  float core = 1.0 - smoothstep(0.6 * uDpr, 1.6 * uDpr, r);
  float glow = exp(-pow(r / (vSize * 0.24), 2.0));
  vec3 c = vCol * (core * 3.2 + glow * 0.9);
  float a = max(c.r, max(c.g, c.b));
  if (a < 0.002) discard;
  o = vec4(c, min(a, 1.0));
}`;

  /* -- nodes */
  const NODE_VS = PL.GLSL.HEAD + COMMON + `
uniform sampler2D uNodeTex;
uniform float uAgentProg[12];
uniform float uAgentBusy[12];
uniform vec3 uAgentCol[12];
uniform float uNodeScale;
uniform float uHover;
uniform float uHoverA;
uniform float uNbr[16];
uniform sampler2D uMarkTex;
uniform float uSelA;
uniform float uHovA;
uniform float uMarkOff;
in vec3 aPos; in vec4 aInfo; in vec4 aMisc;
out float vSize; flat out vec4 vState; flat out vec4 vInfo; flat out vec4 vAg; flat out vec3 vCol; flat out vec2 vHv;
void main(){
  vec3 p = placeP(aPos, 0.0);
  gl_Position = uViewProj * vec4(p, 1.0);
  vState = texelFetch(uNodeTex, ivec2(int(aMisc.x + 0.5), 0), 0);
  vInfo = aInfo;
  vAg = vec4(0.0); vCol = vec3(1.0);
  if (aInfo.x > 1.5) { int ag = int(aInfo.w + 0.5); vAg = vec4(uAgentProg[ag], uAgentBusy[ag], aMisc.y, 0.0); vCol = uAgentCol[ag]; }
  // hover marker: (kind 1 = reticle, 0.5 = neighbour ring, intensity)
  float hk = abs(aMisc.x - uHover) < 0.5 ? 1.0 : 0.0;
  if (hk < 0.5) for (int k = 0; k < 16; k++) if (abs(aMisc.x - uNbr[k]) < 0.5) hk = 0.5;
  vHv = vec2(hk, hk > 0.0 ? uHoverA : 0.0);
  // selection / hover trace marks (endpoints 1 -> reticle, path members 0.6 -> ring)
  int mi = int(uMarkOff + aMisc.x + 0.5);
  vec4 mk = texelFetch(uMarkTex, ivec2(mi % ${MARK_W}, mi / ${MARK_W}), 0);
  float kS = mk.r > 0.9 ? 1.0 : mk.r > 0.25 ? 0.5 : 0.0;
  float kH = mk.g > 0.9 ? 1.0 : mk.g > 0.25 ? 0.5 : 0.0;
  vec2 cS = vec2(kS, kS > 0.0 ? uSelA : 0.0), cH = vec2(kH, kH > 0.0 ? uHovA * 0.8 : 0.0);
  if (cS.x * cS.y > vHv.x * vHv.y) vHv = cS;
  if (cH.x * cH.y > vHv.x * vHv.y) vHv = cH;
  float S = (vHv.x > 0.75 && vHv.y > 0.01 ? 40.0 : aInfo.x > 1.5 ? 36.0 : 24.0) * uNodeScale;
  vSize = S * uDpr;
  gl_PointSize = vSize;
}`;
  const NODE_FS = PL.GLSL.HEAD + COMMON + `
uniform vec3 uPal[8];
uniform float uNodeScale;
uniform float uNodeAlpha;
uniform float uHoverA;
uniform float uFlash;
in float vSize; flat in vec4 vState; flat in vec4 vInfo; flat in vec4 vAg; flat in vec3 vCol; flat in vec2 vHv;
out vec4 o;
float ring(float d, float r, float w, float px){ return 1.0 - smoothstep(w * 0.5 - px * 0.5, w * 0.5 + px * 0.5, abs(d - r)); }
float disc(float d, float r, float px){ return 1.0 - smoothstep(r - px * 0.5, r + px * 0.5, d); }
void main(){
  float s = uNodeScale;
  vec2 pc = (gl_PointCoord - 0.5) * vSize / uDpr;   // css px from centre (y down)
  float d = length(pc);
  float px = 1.0 / uDpr;
  float act = clamp(vState.z, 0.0, 1.5);
  float age = uNT - vState.x;
  float fl = age >= 0.0 ? vState.y * exp(-age * 4.2) * uFlash : 0.0;
  vec3 fcol = uPal[int(vState.w + 0.5)];
  float kind = vInfo.x;
  vec3 col = vec3(0.0);
  float lw = max(0.9, px);
  if (kind < 0.5) {
    // input token: a tiny dim square at rest, outlined + filled while it fires
    float q = max(abs(pc.x), abs(pc.y));
    float ka = smoothstep(0.35, 0.8, act);
    float hs = mix(1.5, 2.9, ka) * s;
    float edge = 1.0 - smoothstep(lw * 0.5 - px * 0.5, lw * 0.5 + px * 0.5, abs(q - hs));
    float fill = (1.0 - smoothstep(hs * 0.42 - px * 0.5, hs * 0.42 + px * 0.5, q)) * smoothstep(0.55, 0.9, act);
    col = vec3(edge * (0.16 + 0.5 * ka) + fill * 0.65);
  } else if (kind < 1.5) {
    // hidden: a faint 1 px dot at rest; it only opens into a ringlet while it computes, so a row reads
    // as a dotted arc with a few lit trios (where the work is) instead of a ruled line of identical rings
    float ka = smoothstep(0.4, 0.74, act);
    float rr = mix(1.7, 3.4, smoothstep(0.5, 1.1, act)) * s;
    float rg = ring(d, rr, lw, px) * ka * (0.3 + 0.38 * ka);
    float dt = disc(d, max(0.62, 0.62 * s), px) * (0.2 + 0.3 * smoothstep(0.12, 0.42, act)) * (1.0 - ka);
    float core = disc(d, 1.0 * s, px) * smoothstep(0.82, 1.05, act);
    col = vec3(rg + dt + core * 0.7);
  } else {
    // output: double ring, live progress arc + core in the agent's role colour
    float prog = vAg.x, busy = vAg.y;
    float blocked = step(busy, -0.5);
    float rr = 4.3 * s;
    float rg = ring(d, rr, 1.15, px) * (0.5 + 0.22 * step(0.25, busy));
    float outerR = 7.2 * s;
    // the outer instrument track only reads at mid/close zoom; at the panorama it would merge neighbours
    float outer = ring(d, outerR, max(1.2, px), px) * smoothstep(0.5, 0.78, s);
    float ang = atan(pc.x, -pc.y) / TAU; ang = ang < 0.0 ? ang + 1.0 : ang;
    float arc = outer * step(ang, prog) * step(0.75, busy);
    float track = outer * 0.13;
    // 4 ticks on the outer track (instrument feel)
    float tick = ring(d, outerR + 2.2 * s, 2.0 * s, px) * step(0.985, abs(cos(ang * TAU * 2.0)));
    float core = disc(d, 1.7 * s, px) * smoothstep(0.2, 0.9, busy);
    float blink = blocked * (0.5 + 0.5 * sin(uNT * 9.0));
    col = vec3(rg) + vCol * (arc * 0.95 + core * 0.9) + vec3(track + tick * 0.3) + uPal[1] * blink * (rg + outer * 0.6);
  }
  // flash: halo + hot core (blooms)
  float sig = (kind > 1.5 ? 6.0 : 4.2) * s * s;
  float halo = exp(-d * d / (2.0 * sig * sig)) * fl;
  col += fcol * (halo * (kind > 1.5 ? 0.8 : 0.85) + disc(d, 1.9 * s, px) * fl * 1.4);
  if (vHv.x > 0.75) {
    // reticle: four corner brackets
    float R = (kind > 1.5 ? 12.0 : 9.0) * s;
    vec2 q = abs(pc);
    float hl = (1.0 - smoothstep(lw * 0.5 - px * 0.5, lw * 0.5 + px * 0.5, abs(q.y - R))) * step(R - 3.5 * s, q.x) * step(q.x, R + 0.45);
    float vl = (1.0 - smoothstep(lw * 0.5 - px * 0.5, lw * 0.5 + px * 0.5, abs(q.x - R))) * step(R - 3.5 * s, q.y) * step(q.y, R + 0.45);
    col += vec3(0.85 * min(1.0, hl + vl) + ring(d, 2.6 * s, lw, px) * 0.6) * vHv.y;
  } else if (vHv.x > 0.25) {
    col += vec3(ring(d, (kind > 1.5 ? 9.5 : 5.2) * s, lw, px) * 0.45) * vHv.y;
  }
  col *= uNodeAlpha;
  float a = max(col.r, max(col.g, col.b));
  if (a < 0.002) discard;
  o = vec4(col, min(a, 1.0));
}`;

  /* -- haze lens */
  const HAZE_VS = PL.GLSL.HEAD + COMMON + `
in vec2 aQ; out vec2 vP;
void main(){ vP = aQ * RD; vec3 p = (uDrift * vec4(vP, 0.0, 1.0)).xyz; gl_Position = uViewProj * vec4(p, 1.0); }`;
  const HAZE_FS = PL.GLSL.HEAD + `
#define RD ${RD.toFixed(4)}
uniform vec4 uHub[6];
uniform float uHazeA;
uniform float uNT;
in vec2 vP; out vec4 o;
void main(){
  float r = length(vP) / RD;
  if (r > 1.0) discard;
  float a = 0.012 + 0.016 * smoothstep(1.0, 0.35, r);
  a *= smoothstep(1.0, 0.94, r);
  for (int i = 0; i < 6; i++) { vec2 d = vP - uHub[i].xy; a += uHub[i].w * exp(-dot(d, d) / (uHub[i].z * uHub[i].z)); }
  // fine dither so the haze never bands
  a += (hash21(gl_FragCoord.xy + fract(uNT) * 31.0) - 0.5) * 0.004;
  a *= uHazeA;
  o = vec4(vec3(a), a);
}`;

  /* -- labels (text atlas, screen-aligned quads anchored to world points) */
  const LABEL_VS = PL.GLSL.HEAD + COMMON + `
uniform float uAgentBusy[12];
uniform float uLabelA;   // agent tags + readout cards
uniform float uLayerA;   // layer tags (close zoom only)
in vec3 aAnchor; in vec3 aDir; in vec4 aRect; in vec4 aGeo; in vec4 aInfo;
out vec2 vUv; flat out vec4 vTint;
void main(){
  int cid = gl_VertexID;
  vec2 corner = vec2(float(cid & 1), float(cid >> 1));
  vec3 p = placeP(aAnchor, 0.0);
  vec3 q = placeP(aAnchor + aDir * 0.04, 0.0);
  vec4 c = uViewProj * vec4(p, 1.0); vec4 cq = uViewProj * vec4(q, 1.0);
  vec2 sp = c.xy / max(c.w, 1e-4) * 0.5 * uRes, sq = cq.xy / max(cq.w, 1e-4) * 0.5 * uRes;
  vec2 dir = sq - sp; float L = length(dir); dir = L > 1e-5 ? dir / L : vec2(1.0, 0.0);
  if (aInfo.w > 1.5) dir = vec2(-1.0, 0.0); else if (aInfo.w > 0.5) dir = vec2(1.0, 0.0);
  vec2 size = aGeo.xy * uDpr;
  vec2 base = sp + dir * aGeo.z * uDpr + vec2(-dir.y, dir.x) * aGeo.w * uDpr;
  // text runs along the row / flow direction, flipped so it never reads upside-down
  bool flip = dir.x < -0.02 || (abs(dir.x) <= 0.02 && dir.y < 0.0);
  vec2 u = flip ? -dir : dir;
  vec2 v = vec2(-u.y, u.x);
  vec2 start = flip ? base - u * size.x : base;
  vec2 pos = start + u * (corner.x * size.x) + v * ((corner.y - 0.5) * size.y);
  gl_Position = vec4(pos / (0.5 * uRes) * c.w, c.z, c.w);
  vUv = vec2(mix(aRect.x, aRect.z, corner.x), mix(aRect.w, aRect.y, corner.y));
  // aInfo.x: 0 layer tag, 1 agent tag, 2 readout card
  float a = aInfo.z * (aInfo.x < 0.5 ? uLayerA : uLabelA);
  vec3 tint = vec3(0.62);
  if (aInfo.x > 0.5 && aInfo.x < 1.5) {
    float b = uAgentBusy[int(aInfo.y + 0.5)];
    tint = b < -0.5 ? vec3(0.91, 0.65, 0.69) : b > 0.75 ? vec3(0.78) : b > 0.25 ? vec3(0.9) : vec3(0.42);
  }
  vTint = vec4(tint, a);
}`;
  const LABEL_FS = PL.GLSL.HEAD + `
uniform sampler2D uAtlas;
uniform float uRaw;
in vec2 vUv; flat in vec4 vTint; out vec4 o;
void main(){
  if (uRaw > 0.5) { vec4 t = texture(uAtlas, vUv) * vTint.a; if (t.a < 0.003) discard; o = t; return; }
  float m = texture(uAtlas, vUv).a;
  float a = m * vTint.a;
  if (a < 0.003) discard;
  o = vec4(vTint.rgb * a, a);
}`;

  /* ================================================================ module state */
  let stage = null, gl = null;
  let progWeb, progEdge, progHead, progNode, progHaze, progLabel;
  let webBz = null, webArc = null, webEl = null, edgeBuf = null, headVao = null, nodeBuf = null, hazeVao = null, labelBuf = null;
  let markers = null;
  let edgeTex = null, nodeTex = null, atlas = null;
  let ES = null, NS = null, edgeDirty = true;
  const act = new Float32Array(nodes.length);
  const actTarget = new Float32Array(nodes.length);
  network.activation = act;
  const vrand = PL.mulberry32(0x6e7477); // runtime randomness (own stream: never perturbs the sim's)
  const queue = [];               // scheduled pulses/flashes {t, k:'e'|'n', i, amp, dur, col}
  const chains = new Array(12).fill(null); // per agent: Set of node ids lit while it works
  const trees = new Array(12).fill(null);
  let ambientAcc = 0;
  const M = new Float32Array(16);
  let driftAng = 0;
  const hubs = [];                // raw xy + radius + strength
  const pal = new Float32Array(24);
  const agentProg = new Float32Array(12), agentBusy = new Float32Array(12), agentCol = new Float32Array(36);
  const NO_NBR = new Float32Array(16).fill(-1);
  const P = { WHITE: 0, PINK: 1, GREEN: 2, LAV: 3, AMBER: 4, READ: 5, BUILD: 6, UI: 7 };
  const ROLE_P = { read: P.READ, build: P.BUILD, review: P.PINK, UI: P.UI };
  let lod = { keep: 1, a: 1, ns: 1, na: 1, label: 1, layer: 1, haze: 1, head: 1, edge: 1, comet: 1, flash: 1 };
  // hover: nearest node under the pointer at close zoom -> reticle, flowing synapses, live readout
  const HV = { id: -1, shown: -1, a: 0, nbr: new Float32Array(16).fill(-1), acc: 0, card: null };
  let counts = { web: 0, edges: edges.length, nodes: nodes.length, markers: 0 };

  /* ================================================================ GL helpers */
  function makeVao(prog, data, strideFloats, attrs, divisor) {
    const vao = gl.createVertexArray(), vbo = gl.createBuffer();
    gl.bindVertexArray(vao); gl.bindBuffer(gl.ARRAY_BUFFER, vbo);
    if (data) gl.bufferData(gl.ARRAY_BUFFER, data, gl.STATIC_DRAW);
    let off = 0;
    for (const [name, size] of attrs) {
      const loc = gl.getAttribLocation(prog.gl, name);
      if (loc >= 0) { gl.enableVertexAttribArray(loc); gl.vertexAttribPointer(loc, size, gl.FLOAT, false, strideFloats * 4, off * 4); gl.vertexAttribDivisor(loc, divisor); }
      off += size;
    }
    gl.bindVertexArray(null);
    return { vao, vbo };
  }
  /** attach an existing vbo to another program/VAO with a different divisor */
  function vaoFromVbo(prog, vbo, strideFloats, attrs, divisor) {
    const vao = gl.createVertexArray();
    gl.bindVertexArray(vao); gl.bindBuffer(gl.ARRAY_BUFFER, vbo);
    let off = 0;
    for (const [name, size] of attrs) {
      const loc = gl.getAttribLocation(prog.gl, name);
      if (loc >= 0) { gl.enableVertexAttribArray(loc); gl.vertexAttribPointer(loc, size, gl.FLOAT, false, strideFloats * 4, off * 4); gl.vertexAttribDivisor(loc, divisor); }
      off += size;
    }
    gl.bindVertexArray(null);
    return vao;
  }
  const CURVE_ATTRS = [['aA', 4], ['aB', 4], ['aC', 4], ['aD', 4], ['aE', 4], ['aF', 4]];
  const LABEL_ATTRS = [['aAnchor', 3], ['aDir', 3], ['aRect', 4], ['aGeo', 4], ['aInfo', 4]];

  /* ================================================================ web generation */
  function buildWeb() {
    const r = PL.mulberry32(0x77eb11);
    const bz = [], arc = [], el = [];   // Béziers, large-radius arcs (gentle: fewer segments), orbits
    const alphaW = (k = 1) => (0.05 + 0.22 * Math.pow(r(), 1.5)) * k;
    const widthW = () => 0.55 + 0.45 * r();
    const driftF = () => 0.6 + 0.8 * r();
    const glint = () => (r() < 0.075 ? 0.45 + 0.55 * r() : 0);
    const zr = (a) => (r() - 0.5) * 2 * a;
    function bez(p0, p3, bow, z1, z2, alpha, width) {
      const dx = p3[0] - p0[0], dy = p3[1] - p0[1], L = Math.hypot(dx, dy) || 1;
      const nx = -dy / L, ny = dx / L;
      const b1 = bow * L * (0.8 + 0.4 * r()), b2 = bow * L * (0.8 + 0.4 * r());
      bz.push(p0[0], p0[1], p0[2], 0,
        p0[0] + dx / 3 + nx * b1, p0[1] + dy / 3 + ny * b1, z1, r(),
        p0[0] + 2 * dx / 3 + nx * b2, p0[1] + 2 * dy / 3 + ny * b2, z2, alpha,
        p3[0], p3[1], p3[2], width,
        driftF(), glint(), 0, 0,
        0, 0, 0, 0);
    }
    function ell(c, u, v, a0, a1, spin, alpha, width, out) {
      (out || el).push(c[0], c[1], c[2], 1,
        u[0], u[1], u[2], r(),
        v[0], v[1], v[2], alpha,
        a0, a1, spin, width,
        driftF(), glint(), 0, 0,
        0, 0, 0, 0);
    }
    const RIM = RD * 1.004;
    const onRim = (a) => [Math.cos(a) * RIM, Math.sin(a) * RIM, 0];
    /** intersections of the line (h + s d) with the rim circle */
    function lineRim(hx, hy, dx, dy) {
      const b = hx * dx + hy * dy, c = hx * hx + hy * hy - RIM * RIM, disc = b * b - c;
      if (disc <= 0) return null;
      const sq = Math.sqrt(disc);
      return [[hx + dx * (-b - sq), hy + dy * (-b - sq), 0], [hx + dx * (-b + sq), hy + dy * (-b + sq), 0]];
    }
    // hubs: where many strands converge (brighter knots)
    hubs.length = 0;
    for (let i = 0; i < 6; i++) {
      const a = r() * TAU, rr = 0.18 + 0.55 * Math.sqrt(r());
      hubs.push({ x: Math.cos(a) * rr, y: Math.sin(a) * rr, rad: 0.12 + 0.14 * r(), w: 0.4 + 0.6 * r() });
    }
    /** the in-disc span of the circle (centre at angle ca, distance D; radius rho): [a0, a1] about its centre, or null */
    function circSpan(ca, D, rho) {
      const k = (D * D + rho * rho - RIM * RIM) / (2 * D * rho);
      if (k >= 1 || k <= -1) return null;
      const w = Math.acos(k), ac = ca + Math.PI;
      return [ac - w, ac + w];
    }
    /** a large-radius arc (rho 1.2..3) crossing the disc, its closest approach `delta` from the centre */
    function bigArc(rho, delta, ca, z, alpha, width, partial) {
      const D = r() < 0.5 ? rho + delta : Math.max(0.05, rho - delta);
      const sp = circSpan(ca, D, rho);
      if (!sp) return null;
      let [a0, a1] = sp;
      if (partial) { const w = a1 - a0, f0 = r() * 0.5, f1 = Math.min(1, f0 + 0.3 + r() * (0.75 - f0)); a1 = a0 + w * f1; a0 = a0 + w * f0; }
      ell([Math.cos(ca) * D, Math.sin(ca) * D, z], [rho, 0, 0], [0, rho, 0], a0, a1, 0, alpha, width, arc);
      return [ca, D];
    }
    const arcRho = () => 1.2 + 1.8 * Math.pow(r(), 1.25);
    // 1. rim-to-rim chords (long, nearly straight) — a minority: the web is mostly long arcs
    for (let i = 0; i < 360; i++) {
      const a1 = r() * TAU, da = 0.7 + (Math.PI - 0.7) * Math.pow(r(), 0.7) * (r() < 0.5 ? 1 : -1);
      bez(onRim(a1), onRim(a1 + da), zr(0.09), zr(0.3), zr(0.3), alphaW(), widthW());
    }
    // 2. rays: start inside, run out to the rim
    for (let i = 0; i < 80; i++) {
      const a = r() * TAU, rr = 0.08 + 0.7 * Math.sqrt(r());
      const p0 = [Math.cos(a) * rr, Math.sin(a) * rr, zr(0.22)];
      const d = r() * TAU, hit = lineRim(p0[0], p0[1], Math.cos(d), Math.sin(d));
      if (!hit) continue;
      bez(p0, hit[1], zr(0.06), p0[2] * 0.7 + zr(0.1), zr(0.2), alphaW(0.9), widthW());
    }
    // 3. hub knots — straight chords and long arcs through the hubs (denser, brighter, and deeper:
    //    they bulge to z ±0.45 so the knots parallax against the ring when the camera moves)
    for (let i = 0; i < 90; i++) {
      const h = hubs[Math.floor(Math.pow(r(), 1.3) * hubs.length)];
      const hx = h.x + (r() - 0.5) * h.rad * 0.7, hy = h.y + (r() - 0.5) * h.rad * 0.7;
      const d = r() * TAU, hit = lineRim(hx, hy, Math.cos(d), Math.sin(d));
      if (!hit) continue;
      bez(hit[0], hit[1], zr(0.03), zr(0.45), zr(0.45), alphaW(0.85), widthW());
    }
    for (let i = 0; i < 230; i++) {
      const h = hubs[Math.floor(Math.pow(r(), 1.3) * hubs.length)];
      const hx = h.x + (r() - 0.5) * h.rad * 0.7, hy = h.y + (r() - 0.5) * h.rad * 0.7;
      // a circle of radius rho passing through (hx, hy): centre rho away in a random direction
      const rho = arcRho(), dir = r() * TAU;
      const cx = hx + Math.cos(dir) * rho, cy = hy + Math.sin(dir) * rho;
      const D = Math.hypot(cx, cy), ca = Math.atan2(cy, cx);
      const sp = circSpan(ca, D, rho);
      if (!sp) continue;
      ell([cx, cy, zr(0.45)], [rho, 0, 0], [0, rho, 0], sp[0], sp[1], 0, alphaW(0.8), widthW(), arc);
    }
    // 4. large-radius arcs (rho 1.2..3, gentle curvature, exact in-disc span) — the dominant strand
    for (let i = 0; i < 880; i++) {
      bigArc(arcRho(), 0.9 * Math.pow(r(), 0.85), r() * TAU, zr(0.28), alphaW(), widthW(), r() < 0.36);
    }
    // 5. parallel arc bundles: 4–8 concentric strands a hair apart sweeping across the disc
    for (let b = 0; b < 34; b++) {
      const rho = arcRho(), delta = 0.85 * Math.pow(r(), 0.8), ca = r() * TAU, z = zr(0.22);
      const n = 4 + Math.floor(r() * 5), gap = 0.005 + 0.011 * r();
      const D = r() < 0.5 ? rho + delta : Math.max(0.05, rho - delta);
      const a = 0.6 + 0.4 * r(), wd = widthW();
      const sp0 = r() * 0.25, sp1 = 1 - r() * 0.25;
      for (let j = 0; j < n; j++) {
        const rj = rho + (j - (n - 1) / 2) * gap;
        const sp = circSpan(ca, D, rj);
        if (!sp) continue;
        const w = sp[1] - sp[0], j0 = sp0 + (r() - 0.5) * 0.06, j1 = sp1 + (r() - 0.5) * 0.06;
        ell([Math.cos(ca) * D, Math.sin(ca) * D, z + zr(0.01)], [rj, 0, 0], [0, rj, 0], sp[0] + w * j0, sp[0] + w * j1, 0, alphaW(a), wd, arc);
      }
    }
    // 6. tilted 3D orbits (read as ellipses), some slowly sliding along themselves
    for (let i = 0; i < 90; i++) {
      const cr = 0.3 * Math.sqrt(r()), ca = r() * TAU;
      const c = [Math.cos(ca) * cr, Math.sin(ca) * cr, zr(0.08)];
      const rho = 0.38 + (0.93 - cr - 0.38) * Math.pow(r(), 0.7);
      const th = (0.35 + 0.95 * r()) * (r() < 0.5 ? 1 : -1), ph = r() * TAU;  // normal tilt + azimuth
      const n = [Math.sin(th) * Math.cos(ph), Math.sin(th) * Math.sin(ph), Math.cos(th)];
      let u = [-Math.sin(ph), Math.cos(ph), 0];
      let v = [n[1] * u[2] - n[2] * u[1], n[2] * u[0] - n[0] * u[2], n[0] * u[1] - n[1] * u[0]];
      u = u.map((x) => x * rho); v = v.map((x) => x * rho);
      u[2] *= 0.35; v[2] *= 0.35;
      const a0 = r() * TAU, span = (0.35 + 1.65 * Math.pow(r(), 0.8)) * Math.PI;
      const spin = r() < 0.4 ? (r() - 0.5) * 0.03 : 0;
      ell(c, u, v, a0, a0 + span, spin, alphaW(0.95), widthW());
    }
    // 7. rim-concentric arcs (echo the turntable)
    for (let i = 0; i < 80; i++) {
      const off = 0.06 * Math.sqrt(r()), oa = r() * TAU;
      const rho = 0.6 + 0.33 * Math.pow(r(), 0.6);
      const a0 = r() * TAU, span = 0.3 + 1.6 * r();
      ell([Math.cos(oa) * off, Math.sin(oa) * off, zr(0.05)], [rho, 0, 0], [0, rho, 0], a0, a0 + span, (r() - 0.5) * 0.01, alphaW(0.85), widthW());
    }
    return { bz: new Float32Array(bz), arc: new Float32Array(arc), el: new Float32Array(el) };
  }

  /* ================================================================ text atlas */
  function buildAtlas() {
    const SC = 3, FS = 7.5;
    const cv = document.createElement('canvas');
    cv.width = 1024; cv.height = 512;
    const ctx = cv.getContext('2d');
    ctx.clearRect(0, 0, cv.width, cv.height);
    ctx.fillStyle = '#fff';
    ctx.textBaseline = 'middle';
    ctx.font = PL.font(FS * SC, 500);
    try { ctx.letterSpacing = (0.07 * FS * SC).toFixed(1) + 'px'; } catch (e) { /* older engines */ }
    let x = 4, y = 4;
    const rowH = Math.ceil(FS * SC * 1.5);
    const add = (text) => {
      const w = Math.ceil(ctx.measureText(text).width) + 6;
      if (x + w > cv.width - 4) { x = 4; y += rowH + 4; }
      ctx.fillText(text, x + 3, y + rowH / 2 + 1);
      const rect = { u0: x / cv.width, v0: y / cv.height, u1: (x + w) / cv.width, v1: (y + rowH) / cv.height, w: w / SC, h: rowH / SC };
      x += w + 4;
      return rect;
    };
    return { cv, add };
  }

  function buildLabels(prog) {
    const A = buildAtlas();
    const data = [];
    // layer tags: past the row's first node, continuing the row's tangent outward — off the row line, so
    // they never sit on its nodes, synapses or comets (the row curves away from the straight text)
    for (const L of layers) {
      const n0 = nodes[L.nodes[0]];
      const rect = A.add(`L${L.index} ${L.tag}·${L.size} ${L.fn}`);
      data.push(n0.p[0], n0.p[1], n0.p[2], -n0.tan[0], -n0.tan[1], 0, rect.u0, rect.v0, rect.u1, rect.v1, rect.w, rect.h, L.index === NL - 1 ? 13 : 9, 0, 0, L.index, 0.85, 0);
    }
    // agent tags beyond each output node, along the flow
    const roles = ['read', 'build', 'review', 'UI'];
    for (let i = 0; i < 12; i++) {
      const n = nodes[OUT0 + i];
      const ag = PL.sim && PL.sim.agents[i];
      const role = ag ? ag.role : roles[i % 4];
      const dx = n.p[0] - n.fw[0], dy = n.p[1] - n.fw[1], l = Math.hypot(dx, dy) || 1;
      const rect = A.add(`A${PL.pad(i + 1)} ${role.toUpperCase()}`);
      data.push(n.p[0], n.p[1], n.p[2], dx / l, dy / l, 0, rect.u0, rect.v0, rect.u1, rect.v1, rect.w, rect.h, 15, 0, 1, i, 0.9, 0);
    }
    atlas = PL.gfx.textureFromCanvas(A.cv, { mips: true });
    const buf = makeVao(prog, new Float32Array(data), 18, LABEL_ATTRS, 1);
    buf.count = data.length / 18;
    textFont = fontState();
    textBuilds++;
    return buf;
  }

  /* ---------------------------------------------------------------- late web font
     The atlas + readout cards are rasterised once. If JetBrains Mono arrives after boot (slow first
     visit), they were drawn with fallback glyphs/metrics: rebuild them once the font is in. Triggered
     by main.js's 'fontsready' (contract), with document.fonts as a fallback; idempotent. */
  let textFont = null, textBuilds = 0;
  function fontState() {
    try { return document.fonts && document.fonts.check ? document.fonts.check(PL.font(7.5 * 3, 500)) : true; } catch (e) { return true; }
  }
  function rebuildText() {
    if (!gl || !progLabel) return;
    for (const c of [HV.card, SL.card]) if (c) c.key = '';   // readout cards: re-rasterise on their next update
    if (textFont === true || !fontState()) return;            // atlas already has the real glyphs / font not in yet
    try {
      if (labelBuf) { gl.deleteVertexArray(labelBuf.vao); gl.deleteBuffer(labelBuf.vbo); }
      if (atlas) gl.deleteTexture(atlas.tex);
      labelBuf = null; atlas = null;
      labelBuf = buildLabels(progLabel);
    } catch (e) { labelBuf = null; PL.reportError('stage:network:labels', e); }
  }

  /* ================================================================ pulses */
  function applyEdge(e, start, amp, dur, col) {
    const o = e * 8;
    const t = now();
    const live = (q) => ES[q + 1] > 0 && ES[q] + Math.abs(ES[q + 2]) * 4 + 0.8 > t;
    let q;
    if (!live(o)) q = o;
    else if (!live(o + 4)) q = o + 4;
    else {
      // both busy: replace the weaker/older one, but never let faint chatter erase a bright pass
      const w0 = ES[o + 1] - (t - ES[o]) * 0.5, w1 = ES[o + 5] - (t - ES[o + 4]) * 0.5;
      q = w0 <= w1 ? o : o + 4;
      if (amp < ES[q + 1] * 0.6 && t - ES[q] < Math.abs(ES[q + 2]) * 2) return;
    }
    ES[q] = start; ES[q + 1] = amp; ES[q + 2] = dur; ES[q + 3] = col;
    edgeDirty = true;
  }
  function applyNode(n, start, amp, col) {
    const o = n * 4, t = now();
    const cur = NS[o + 1] * Math.exp(-Math.max(0, t - NS[o]) * 4.2);
    if (cur > amp * 1.15) return;
    NS[o] = start; NS[o + 1] = amp; NS[o + 3] = col;
    act[n] = Math.min(1.25, act[n] + amp * 0.45);
  }
  const schedEdge = (t, i, amp, dur, col) => queue.push({ t, k: 0, i, amp, dur, col });
  const schedNode = (t, i, amp, col) => queue.push({ t, k: 1, i, amp, col });
  function flushQueue() {
    const t = now();
    let w = 0;
    for (let r = 0; r < queue.length; r++) {
      const q = queue[r];
      if (q.t <= t) { if (q.k === 0) applyEdge(q.i, q.t, q.amp, q.dur, q.col); else applyNode(q.i, q.t, q.amp, q.col); }
      else queue[w++] = q;
    }
    queue.length = w;
    if (queue.length > 6000) queue.splice(0, queue.length - 6000);
  }

  function pickWeighted(pool, rnd) {
    let tot = 0; for (const e of pool) tot += edges[e].w;
    let x = rnd() * tot, i = 0;
    for (; i < pool.length - 1; i++) { x -= edges[pool[i]].w; if (x <= 0) break; }
    return i;
  }
  /** receptive tree feeding output node `agent`: [{e, l}] where edge e runs from layer l-1 into layer l */
  function buildTree(agent) {
    const rnd = vrand;
    const out = OUT0 + agent;
    const list = [], set = new Set([out]);
    let frontier = [out];
    for (let l = NL - 1; l >= 1; l--) {
      const next = [];
      for (const n of frontier) {
        const pool = edgesIn[n].slice();
        let k = l >= NL - 2 ? 2 + (rnd() < 0.5 ? 1 : 0) : rnd() < 0.6 ? 2 : 1;
        if (frontier.length >= 6) k = 1;
        for (let j = 0; j < k && pool.length; j++) {
          const e = pool.splice(pickWeighted(pool, rnd), 1)[0];
          list.push({ e, l });
          const a = edges[e].a;
          if (!set.has(a)) { set.add(a); next.push(a); }
        }
      }
      frontier = next;
    }
    return { out, list, set };
  }

  function forwardPass(agent, amp = 1, role) {
    if (!ES) return;
    agent = ((agent | 0) % 12 + 12) % 12;
    const tr = buildTree(agent);
    trees[agent] = tr; chains[agent] = tr.set;
    const t0 = now();
    const colOut = role != null && ROLE_P[role] != null ? ROLE_P[role] : P.WHITE;
    const lit = new Set();
    for (const { e, l } of tr.list) {
      schedEdge(t0 + (l - 1) * STEP, e, amp, STEP * 1.12, P.WHITE);
      lit.add(e);
      schedNode(t0 + l * STEP, edges[e].b, amp * (l === NL - 1 ? 1.7 : 0.8), l === NL - 1 ? colOut : P.WHITE);
      if (l === 1) schedNode(t0, edges[e].a, amp * 0.75, P.WHITE);
    }
    // distractor spread: the wave also leaks into neighbours that don't converge
    for (const n of tr.set) {
      const nd = nodes[n];
      if (nd.layer >= NL - 2) continue;
      const outs = edgesOut[n];
      for (let j = 0; j < 2; j++) {
        const e = outs[Math.floor(vrand() * outs.length)];
        if (e == null || lit.has(e)) continue;
        lit.add(e);
        schedEdge(t0 + nd.layer * STEP + 0.02, e, amp * 0.32, STEP * 1.35, P.WHITE);
      }
    }
    // the output node rings once more when the fiber leaves (handoff)
    schedNode(t0 + (NL - 1) * STEP + 0.32, tr.out, amp * 0.9, colOut);
  }
  network._trace = (paper) => { const t = tracePath(((paper % PL.WORLD.SEG) + PL.WORLD.SEG) % PL.WORLD.SEG); return { paper: t.paper, agent: t.agent, src: t.src, out: t.out, nodes: t.nodes.slice(), path: t.path.slice() }; };
  network._traced = () => ({ selected: SL.sel.paper, hover: SL.hov.paper });
  network._pulse = (agent, amp) => forwardPass(agent, amp != null ? amp : 1, PL.sim && PL.sim.agents[agent] ? PL.sim.agents[agent].role : null);

  function backwardPass(agent, ok, role) {
    if (!ES) return;
    const tr = trees[agent] || buildTree(agent);
    const t0 = now();
    const col = role === 'review' ? (ok ? P.GREEN : P.PINK) : ok ? P.LAV : P.PINK;
    const amp = role === 'review' ? 0.55 : 0.36;
    const back = 0.085;
    schedNode(t0, tr.out, amp * 1.3, col);
    for (const { e, l } of tr.list) {
      const k = NL - 1 - l;               // 0 at the output
      schedEdge(t0 + k * back, e, amp, -back * 1.2, col);
      schedNode(t0 + (k + 1) * back, edges[e].a, amp * 0.55, col);
    }
  }

  function ambient(dt) {
    const sim = PL.sim;
    const build = sim && sim.phase === 2;
    const busy = sim ? sim.agents.reduce((s, a) => s + (a.state === 'working' ? 1 : 0), 0) / 12 : 0.5;
    const rate = (build ? 9 : 4.5) + busy * 5;
    ambientAcc += dt * rate;
    while (ambientAcc >= 1) {
      ambientAcc -= 1;
      const rnd = vrand;
      // start at a random node; bias toward currently active ones
      let n = Math.floor(rnd() * (nodes.length - LAYERS[NL - 1]));
      if (rnd() < 0.45) { for (let tries = 0; tries < 6; tries++) { const c = Math.floor(rnd() * (nodes.length - LAYERS[NL - 1])); if (act[c] > act[n]) n = c; } }
      const len = 2 + Math.floor(rnd() * 3);
      const amp = 0.16 + 0.26 * rnd();
      const step = 0.13 + 0.08 * rnd();
      let t = now() + rnd() * 0.05;
      schedNode(t, n, amp * 0.6, P.WHITE);
      for (let j = 0; j < len; j++) {
        const outs = edgesOut[n];
        if (!outs.length) break;
        const e = outs[pickWeighted(outs, rnd)];
        schedEdge(t, e, amp, step, P.WHITE);
        n = edges[e].b; t += step;
        schedNode(t, n, amp * 0.6, P.WHITE);
      }
    }
  }

  function phaseSweep(index) {
    if (!ES) return;
    const t0 = now() + 0.05;
    const amp = index === 2 ? 0.3 : 0.13;
    const sp = 0.16;
    for (const e of edges) {
      if (vrand() < (index === 2 ? 0.15 : 0.45)) continue;
      schedEdge(t0 + e.layer * sp + vrand() * 0.04, e.id, amp * (0.55 + 0.45 * e.w), sp * 1.25, P.WHITE);
    }
    for (const n of nodes) if (vrand() < 0.5) schedNode(t0 + n.layer * sp + sp, n.id, amp * 0.7, P.WHITE);
  }

  /* ================================================================ hover */
  function pickHover() {
    const P = stage.pointer;
    if (!P.inside || P.down || lod.label < 0.35) return -1;
    let best = -1, bd = 13 * 13;
    for (let i = 0; i < nodes.length; i++) {
      shapeInto(nodes[i].p, _s);
      const x = M[0] * _s[0] + M[4] * _s[1] + M[8] * _s[2], y = M[1] * _s[0] + M[5] * _s[1] + M[9] * _s[2], z = M[2] * _s[0] + M[6] * _s[1] + M[10] * _s[2];
      const q = stage.project(x, y, z);
      if (q.behind) continue;
      const dx = q.x - P.x, dy = q.y - P.y, d2 = dx * dx + dy * dy;
      if (d2 < bd) { bd = d2; best = i; }
    }
    return best;
  }
  function hoverLines(id) {
    const n = nodes[id], ins = edgesIn[id], outs = edgesOut[id];
    const ws = (ins.length ? ins : outs).map((e) => edges[e].w * (edges[e].neg ? -1 : 1));
    const wm = ws.length ? ws.reduce((a, b) => a + Math.abs(b), 0) / ws.length : 0;
    const neg = ws.filter((w) => w < 0).length;
    if (n.kind === 2 && PL.sim && PL.sim.agents[n.agent]) {
      const ag = PL.sim.agents[n.agent];
      const p = ag.paper >= 0 ? PL.sim.papers[ag.paper] : null;
      const st = ag.state.toUpperCase();
      return [`A${PL.pad(n.agent + 1)} ${ag.role.toUpperCase()} · ${st}`,
        ag.state === 'working' && p ? `${p.id} ${PL.pct(ag.progress)}  ${PL.si(ag.tokens, 1)} tok` : `jobs ${ag.jobs}  fan-in ${ins.length}  |w| ${wm.toFixed(2)}`];
    }
    const L = layers[n.layer];
    return [`L${n.layer} ${L.tag} · N${PL.pad(n.i, 2)}`, `act ${act[id].toFixed(2)}  in ${ins.length}  out ${outs.length}  |w| ${wm.toFixed(2)}${neg ? '  −' + neg : ''}`];
  }
  /** draw a 2-line readout card into card.cv (only when its text changed) and upload it */
  function renderCard(c, lines, accent) {
    const key = lines.join('|') + '|' + (accent || '');
    if (key === c.key) return;
    c.key = key;
    const SC = 3, ctx = c.ctx, cv = c.cv;
    const F0 = PL.font(7.5 * SC, 600), F1 = PL.font(7 * SC, 400);
    ctx.setTransform(1, 0, 0, 1, 0, 0);
    ctx.clearRect(0, 0, cv.width, cv.height);
    try { ctx.letterSpacing = (0.4 * SC) + 'px'; } catch (e) { /* ignore */ }
    ctx.font = F0; const w0 = ctx.measureText(lines[0]).width;
    ctx.font = F1; const w1 = ctx.measureText(lines[1]).width;
    const w = Math.ceil(Math.max(w0, w1) / SC) + 15;
    const h = 28;
    c.w = Math.min(w, cv.width / SC); c.h = h;
    // drawn in device space of the canvas (no transform) so measurement == drawing
    const W = c.w * SC, H = h * SC;
    ctx.fillStyle = 'rgba(9,9,9,0.9)'; ctx.fillRect(0, 0, W, H);
    ctx.strokeStyle = 'rgba(64,64,64,1)'; ctx.lineWidth = 2; ctx.strokeRect(1, 1, W - 2, H - 2);
    ctx.fillStyle = accent || '#f0f0f0'; ctx.fillRect(0, 0, 2 * SC, H); // active edge marker
    ctx.textBaseline = 'middle';
    ctx.font = F0; ctx.fillStyle = '#ececec'; ctx.fillText(lines[0], 8 * SC, 9.5 * SC);
    ctx.font = F1; ctx.fillStyle = '#8a8a8a'; ctx.fillText(lines[1], 8 * SC, 19.5 * SC);
    gl.bindTexture(gl.TEXTURE_2D, c.tex.tex);
    gl.pixelStorei(gl.UNPACK_PREMULTIPLY_ALPHA_WEBGL, true);
    gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, cv);
    gl.pixelStorei(gl.UNPACK_PREMULTIPLY_ALPHA_WEBGL, false);
  }
  function makeCard() {
    const c = { cv: document.createElement('canvas'), ctx: null, tex: null, buf: null, key: '', w: 1, h: 1 };
    c.cv.width = 3 * 240; c.cv.height = 3 * 28;
    c.ctx = c.cv.getContext('2d');
    c.tex = PL.gfx.textureFromCanvas(c.cv, { mips: false, aniso: false });
    c.buf = makeVao(progLabel, null, 18, LABEL_ATTRS, 1);
    gl.bindBuffer(gl.ARRAY_BUFFER, c.buf.vbo); gl.bufferData(gl.ARRAY_BUFFER, 18 * 4, gl.DYNAMIC_DRAW);
    return c;
  }
  /** card anchored beside node `id`: side 1 = right of it, 2 = left of it (screen space) */
  function drawCard(st, c, id, alpha, gap, side) {
    const n = nodes[id];
    gl.bindBuffer(gl.ARRAY_BUFFER, c.buf.vbo);
    gl.bufferSubData(gl.ARRAY_BUFFER, 0, new Float32Array([n.p[0], n.p[1], n.p[2], 0, 0, 0, 0, 0, c.w * 3 / c.cv.width, c.h * 3 / c.cv.height, c.w, c.h, gap, 0, 2, 0, 1, side]));
    st.blend('alpha');
    progLabel.use(); setCommon(progLabel);
    PL.gfx.bindTexture(c.tex, 6);
    progLabel.set('uAtlas', 6); progLabel.set('uLabelA', alpha); progLabel.set('uRaw', 1);
    gl.bindVertexArray(c.buf.vao);
    gl.drawArraysInstanced(gl.TRIANGLE_STRIP, 0, 4, 1);
    st.blend('add');
  }
  function renderHover(id) { if (HV.card) renderCard(HV.card, hoverLines(id)); }
  function updateHover(dt) {
    const id = pickHover();
    if (id !== HV.id) {
      HV.id = id;
      if (id >= 0) {
        HV.shown = id; HV.acc = 0;
        const nb = new Set();
        for (const e of edgesIn[id]) nb.add(edges[e].a);
        for (const e of edgesOut[id]) nb.add(edges[e].b);
        HV.nbr.fill(-1); let k = 0; for (const n of nb) { if (k >= 16) break; HV.nbr[k++] = n; }
      }
    }
    HV.a = PL.damp(HV.a, id >= 0 ? 1 : 0, id >= 0 ? 14 : 6, Math.max(dt, 1 / 120));
    if (HV.a < 0.01 && id < 0) HV.shown = -1;
    if (HV.shown >= 0 && HV.card) {
      HV.acc -= Math.max(dt, 1 / 120);
      if (HV.acc <= 0) { HV.acc = 0.2; renderHover(HV.shown); }
    }
  }

  /* ================================================================ selection / hover trace
     PL.stage.selected / PL.stage.hover (paper index, -1 unset; kept by overlay.js) light the paper's
     route through the network: its input token (paper mod 16) -> the strongest synapse chain that can
     reach the output node of the agent working on it (or the last one that did) -> that agent.
     Selected = R channel of the mark texture, hovered = G. Marks fade in real time (work while paused). */
  const SL = {
    sel: { key: '', paper: -1, a: 0, t0: -9, path: null, lastPass: 0 },
    hov: { key: '', paper: -1, a: 0, t0: -9, path: null },
    card: null, cardA: 0, cardSide: 1, cardNode: -1, busSel: -1, busHov: -1,
  };
  const lastAgentOf = new Int16Array(PL.WORLD.SEG).fill(-1);
  let markTex = null, MK = null;
  const MARK_H = Math.max(1, Math.ceil((edges.length + nodes.length) / MARK_W));
  function agentFor(paper) {
    const p = PL.sim && PL.sim.papers[paper];
    if (p && p.agent >= 0) return p.agent;
    if (lastAgentOf[paper] >= 0) return lastAgentOf[paper];
    return (paper * 5 + 3) % 12;
  }
  const inputFor = (paper) => layers[0].nodes[((paper % LAYERS[0]) + LAYERS[0]) % LAYERS[0]];
  function tracePath(paper) {
    const agent = agentFor(paper);
    const out = OUT0 + agent;
    // every node that can still reach the output node (closed under "has an edge into the set")
    const anc = new Set([out]);
    let frontier = [out];
    for (let l = NL - 1; l >= 1; l--) {
      const next = [];
      for (const n of frontier) for (const e of edgesIn[n]) { const a = edges[e].a; if (!anc.has(a)) { anc.add(a); next.push(a); } }
      frontier = next;
    }
    const tok = inputFor(paper);
    let src = tok;
    if (!anc.has(src)) { // nearest token that can reach it
      let bd = 1e9;
      for (const id of layers[0].nodes) if (anc.has(id)) { const d = Math.abs(nodes[id].s - nodes[tok].s); if (d < bd) { bd = d; src = id; } }
    }
    const h = PL.mulberry32(0x9a7e + paper * 131 + agent * 7);
    const path = [], branch = [], pnodes = [src];
    let n = src, wsum = 0;
    for (let guard = 0; guard < NL && nodes[n].layer < NL - 1; guard++) {
      const cand = edgesOut[n].filter((e) => anc.has(edges[e].b)).map((e) => ({ e, sc: edges[e].w + 0.3 * h() }));
      if (!cand.length) break;
      cand.sort((x, y) => y.sc - x.sc);
      path.push(cand[0].e); wsum += edges[cand[0].e].w;
      for (let k = 1; k < Math.min(3, cand.length); k++) branch.push(cand[k].e);
      n = edges[cand[0].e].b; pnodes.push(n);
    }
    // the other evidence converging on the agent
    for (const e of edgesIn[out]) if (!path.includes(e)) branch.push(e);
    return { paper, agent, src, tok, out, path, branch, nodes: pnodes, wMean: path.length ? wsum / path.length : 0, reach: anc.size };
  }
  function writeMarks(ch, tr) {
    if (!MK) return;
    const E = edges.length;
    for (let i = ch; i < MK.length; i += 4) MK[i] = 0;
    if (!tr) return;
    for (const e of tr.branch) MK[e * 4 + ch] = 0.35;
    for (const e of tr.path) MK[e * 4 + ch] = 1;
    for (const id of tr.nodes) MK[(E + id) * 4 + ch] = 0.6;
    MK[(E + tr.src) * 4 + ch] = 1; MK[(E + tr.out) * 4 + ch] = 1;
  }
  /** one bright pulse along the trace (comet per hop, node flashes, agent ring in its role colour) */
  function tracePass(tr, amp) {
    if (!ES || !tr || !tr.path.length) return;
    const t0 = now();
    const ag = PL.sim && PL.sim.agents[tr.agent];
    const colOut = ag && ROLE_P[ag.role] != null ? ROLE_P[ag.role] : P.WHITE;
    schedNode(t0, tr.src, amp * 0.9, P.WHITE);
    tr.path.forEach((e, k) => {
      schedEdge(t0 + k * STEP, e, amp * 1.15, STEP * 1.15, P.WHITE);
      const last = k === tr.path.length - 1;
      schedNode(t0 + (k + 1) * STEP, edges[e].b, amp * (last ? 1.5 : 0.85), last ? colOut : P.WHITE);
    });
  }
  function selLines(tr) {
    const sim = PL.sim, p = sim && sim.papers[tr.paper], ag = sim && sim.agents[tr.agent];
    const pid = p ? p.id : 'P' + PL.pad(tr.paper + 1);
    const role = ag ? ag.role.toUpperCase() : '';
    const live = p && p.agent === tr.agent && ag && ag.state !== 'idle';
    const tokN = nodes[tr.tok].i, srcN = nodes[tr.src].i;
    return [`${pid} → A${PL.pad(tr.agent + 1)} ${role}${live ? ' · ' + ag.state.toUpperCase() : ''}`,
      `tok N${PL.pad(srcN)}${srcN !== tokN ? '*' : ''}  ${tr.path.length} hops  w̄ ${tr.wMean.toFixed(2)}  fan ${tr.reach}`];
  }
  function updateTrace() {
    const real = PL.time.real, rdt = Math.max(PL.time.rdt || 1 / 60, 1 / 240);
    const st = PL.stage;
    const sel = typeof st.selected === 'number' ? st.selected : SL.busSel;
    let hov = typeof st.hover === 'number' ? st.hover : SL.busHov;
    if (hov === sel) hov = -1;
    let dirty = false;
    const chans = [[SL.sel, sel, 0], [SL.hov, hov, 1]];
    for (const [S, p, ch] of chans) {
      const on = p >= 0 && p < PL.WORLD.SEG;
      if (on) {
        const key = p + ':' + agentFor(p);
        if (key !== S.key) {
          const samePaper = S.paper === p && S.a > 0.3;
          S.key = key; S.paper = p; S.path = tracePath(p);
          writeMarks(ch, S.path); dirty = true;
          if (!samePaper) S.t0 = real;           // draw-in only for a new paper (agent re-route just swaps)
          if (ch === 0) { tracePass(S.path, 1); S.lastPass = real; }
        }
      }
      S.a = PL.damp(S.a, on ? 1 : 0, on ? 9 : 4, rdt);
      if (!on && S.a < 0.004 && S.key) { S.key = ''; S.paper = -1; S.path = null; writeMarks(ch, null); dirty = true; }
    }
    // a selected paper keeps breathing: a softer pulse along its route every few seconds
    if (sel >= 0 && SL.sel.path && !PL.time.paused && real - SL.sel.lastPass > 2.6) { SL.sel.lastPass = real; tracePass(SL.sel.path, 0.62); }
    if (dirty && markTex) markTex.update(MK);
    // readout card at the source token (needs a readable zoom; flips to the side with room)
    const pxc = stage.cam.pxWorld;
    SL.cardA = PL.smooth(0.0078, 0.0052, pxc);
    if (SL.card && SL.sel.path && SL.sel.a > 0.01) {
      renderCard(SL.card, selLines(SL.sel.path), PL.C.pink || '#e9a5b0');
      // anchor: the source token if it is on screen, else the first hop of the route that is
      const tr = SL.sel.path, mg = 24;
      let anchor = -1, ax = 0;
      for (const id of tr.nodes) {
        shapeInto(nodes[id].p, _s);
        const q = stage.project(M[0] * _s[0] + M[4] * _s[1] + M[8] * _s[2], M[1] * _s[0] + M[5] * _s[1] + M[9] * _s[2], M[2] * _s[0] + M[6] * _s[1] + M[10] * _s[2]);
        if (!q.behind && q.x > mg && q.x < stage.w - mg && q.y > mg && q.y < stage.h - mg) { anchor = id; ax = q.x; break; }
      }
      if (anchor !== SL.cardNode) { SL.cardNode = anchor; if (anchor >= 0) SL.cardSide = ax > stage.w * 0.5 ? 2 : 1; }
      else if (anchor >= 0) SL.cardSide = ax > stage.w - SL.card.w - 48 ? 2 : ax < SL.card.w + 48 ? 1 : SL.cardSide;
    }
  }

  /* ================================================================ init */
  function init(st) {
    stage = st; gl = st.gl;
    // palette
    const R = PL.RGB;
    const hx = (h) => PL.hexToRgb(h);
    const RC = PL.DATA && PL.DATA.ROLE_COLOR ? PL.DATA.ROLE_COLOR : {};
    [[1, 1, 1], R.pink || hx('#e9a5b0'), R.green || hx('#a9dbc0'), R.lav || hx('#bab4ec'), R.amber || hx('#e8cb98'), hx(RC.read || '#b9d4c5'), hx(RC.build || '#e6c3c8'), hx(RC.UI || '#e4e4e4')]
      .forEach((c, i) => pal.set(c, i * 3));

    progWeb = st.program('network:web', CURVE_VS(''), CURVE_FS(''));
    progEdge = st.program('network:edges', CURVE_VS('#define EDGES 1\n'), CURVE_FS('#define EDGES 1\n'));
    progHead = st.program('network:heads', HEAD_VS, HEAD_FS);
    progNode = st.program('network:nodes', NODE_VS, NODE_FS);
    progHaze = st.program('network:haze', HAZE_VS, HAZE_FS);
    progLabel = st.program('network:labels', LABEL_VS, LABEL_FS);

    // web
    const web = buildWeb();
    webBz = makeVao(progWeb, web.bz, 24, CURVE_ATTRS, 1); webBz.count = web.bz.length / 24; webBz.seg = 22;
    webArc = makeVao(progWeb, web.arc, 24, CURVE_ATTRS, 1); webArc.count = web.arc.length / 24; webArc.seg = 48;
    webEl = makeVao(progWeb, web.el, 24, CURVE_ATTRS, 1); webEl.count = web.el.length / 24; webEl.seg = 96;
    counts.web = webBz.count + webArc.count + webEl.count;

    // edges
    const ed = new Float32Array(edges.length * 24);
    edges.forEach((e, i) => {
      const [p0, p1, p2, p3] = e.curve, o = i * 24;
      const alpha = 0.018 + 0.05 * e.w;
      ed.set([p0[0], p0[1], p0[2], 0, p1[0], p1[1], p1[2], 0, p2[0], p2[1], p2[2], alpha, p3[0], p3[1], p3[2], 0.65 + 0.5 * e.w, 1, 0, e.len, e.layer, i, e.a, e.b, e.neg ? 1 : 0], o);
    });
    edgeBuf = makeVao(progEdge, ed, 24, CURVE_ATTRS, 1); edgeBuf.count = edges.length; edgeBuf.seg = 28;
    headVao = vaoFromVbo(progHead, edgeBuf.vbo, 24, CURVE_ATTRS, 0);

    // nodes
    const nd = new Float32Array(nodes.length * 11);
    nodes.forEach((n, i) => nd.set([n.p[0], n.p[1], n.p[2], n.kind, n.layer, n.s, Math.max(0, n.agent), n.id, n.seed, 0, 0], i * 11));
    nodeBuf = makeVao(progNode, nd, 11, [['aPos', 3], ['aInfo', 4], ['aMisc', 4]], 0); nodeBuf.count = nodes.length;

    // haze quad
    hazeVao = makeVao(progHaze, new Float32Array([-1, -1, 1, -1, -1, 1, 1, 1]), 2, [['aQ', 2]], 0);

    // labels
    try { labelBuf = buildLabels(progLabel); } catch (e) { labelBuf = null; PL.reportError('stage:network:labels', e); }
    try { HV.card = makeCard(); SL.card = makeCard(); } catch (e) { HV.card = SL.card = null; PL.reportError('stage:network:cards', e); }

    // state textures
    const eh = Math.max(1, Math.ceil(edges.length * 2 / EDGE_TEX_W));
    ES = new Float32Array(EDGE_TEX_W * eh * 4);
    edgeTex = PL.gfx.dataTexture(EDGE_TEX_W, eh, 4, ES);
    NS = new Float32Array(NODE_TEX_W * 4);
    for (let i = 0; i < nodes.length; i++) NS[i * 4] = -100;
    nodeTex = PL.gfx.dataTexture(NODE_TEX_W, 1, 4, NS);
    MK = new Float32Array(MARK_W * MARK_H * 4);
    markTex = PL.gfx.dataTexture(MARK_W, MARK_H, 4, MK);

    // markers: tiny squares, dots, ringlets (some clustered like loose instrument grids)
    markers = new PL.gfx.Points('network-markers', {
      uniforms: COMMON + 'uniform float uLodS; uniform float uLodM;',
      xform: 'vec3 xform(vec3 p, vec4 d){ return placeP(p, 0.0); }',
      size: 'float sizeHook(float s, vec4 d){ return s * uLodS; }',
      shade: 'vec4 shade(vec4 c, vec4 d, vec2 uv, float m){ float tw = 0.62 + 0.38 * sin(uNT * (0.35 + d.w) + d.z * 6.2831); return vec4(c.rgb, c.a * m * tw * uLodM); }',
    });
    const mr = PL.mulberry32(0x5a11);
    const clusters = [];
    for (let i = 0; i < 6; i++) { const a = mr() * TAU, rr = 0.2 + 0.6 * Math.sqrt(mr()); clusters.push([Math.cos(a) * rr, Math.sin(a) * rr, 0.08 + 0.1 * mr()]); }
    const inDisc = (x, y) => x * x + y * y < 0.9 * 0.9;
    let mc = 0;
    for (let i = 0; i < 520; i++) {
      let x, y;
      if (mr() < 0.55) { const c = clusters[Math.floor(mr() * clusters.length)]; x = c[0] + (mr() - 0.5) * 2 * c[2]; y = c[1] + (mr() - 0.5) * 2 * c[2]; }
      else { const a = mr() * TAU, rr = 0.9 * Math.sqrt(mr()); x = Math.cos(a) * rr; y = Math.sin(a) * rr; }
      if (!inDisc(x, y)) continue;
      const z = (mr() - 0.5) * 0.5;
      const k = mr();
      if (k < 0.34) markers.add(x, y, z, { shape: 3, size: 3.6 + 1.6 * mr(), color: [1, 1, 1, 0.3 + 0.4 * mr()], seed: mr(), param: mr() * 0.8 });
      else if (k < 0.86) markers.add(x, y, z, { shape: 0, size: 1.3 + 0.9 * mr(), color: [1, 1, 1, 0.25 + 0.45 * mr()], seed: mr(), param: mr() * 1.4 });
      else markers.add(x, y, z, { shape: 1, size: 3.0 + 2.2 * mr(), color: [1, 1, 1, 0.16 + 0.22 * mr()], seed: mr(), param: mr() * 0.5 });
      mc++;
    }
    markers.upload();
    counts.markers = mc;

    // events
    PL.bus.on('dispatch', (d) => {
      if (!d || d.agent == null) return;
      if (d.paper != null && d.paper >= 0 && d.paper < lastAgentOf.length) lastAgentOf[d.paper] = d.agent;
      forwardPass(d.agent, 1, d.role);
    });
    PL.bus.on('complete', (d) => {
      if (!d || d.agent == null) return;
      backwardPass(d.agent, d.ok !== false, d.role);
      chains[d.agent] = null;
    });
    PL.bus.on('phase', (d) => phaseSweep(d ? d.index : 0));
    // late web font -> re-rasterise the label atlas + cards (main.js contract event; document.fonts fallback)
    PL.bus.on('fontsready', rebuildText);
    try { if (document.fonts) { document.fonts.addEventListener('loadingdone', rebuildText); if (textFont !== true) document.fonts.ready.then(rebuildText); } } catch (e) { /* no FontFaceSet */ }
    // fallbacks when overlay.js is not running (PL.stage.selected / hover are then never numbers)
    PL.bus.on('select', (d) => { SL.busSel = d && typeof d.paper === 'number' ? d.paper | 0 : -1; });
    PL.bus.on('hover', (d) => { SL.busHov = d && typeof d.paper === 'number' ? d.paper | 0 : -1; });
  }

  /* ================================================================ update */
  function update(dt) {
    const t = now();
    driftMatrix(t, M);
    driftAng = driftParams(t).th;
    const sim = PL.sim;
    if (dt > 0) ambient(dt);
    flushQueue();

    // activation targets: faint ambient field + receptive trees of agents that are working
    for (let i = 0; i < nodes.length; i++) {
      const n = nodes[i];
      // faint flicker + slowly drifting hot spots that span ~3 neighbours of a row (the lit "trios")
      const amb = 0.03 + 0.12 * Math.max(0, PL.noise1(t * 0.22 + n.seed * 40, 91 + n.layer)) + 0.72 * PL.smooth(0.4, 0.82, PL.noise1(n.s * 4.2 + t * 0.05, 7 + n.layer));
      actTarget[i] = amb;
    }
    if (sim) {
      for (let a = 0; a < 12; a++) {
        const ag = sim.agents[a];
        if (!ag) continue;
        const live = ag.state === 'working' || ag.state === 'dispatch';
        if (live && !chains[a]) { const tr = buildTree(a); trees[a] = tr; chains[a] = tr.set; }
        if (!live && ag.state !== 'blocked') chains[a] = null;
        const ch = chains[a];
        if (ch) {
          // the receptive tree stays warm (brighter dots, rings near the output) while the agent dispatches /
          // works, fading as the job progresses; the ringlets themselves come from the forward pass's wave
          // (applyNode) so a dispatch reads as a ripple converging on the output, not a lit lattice
          const lvl = ag.state === 'dispatch' ? 0.5 : 0.24 + 0.3 * (1 - ag.progress);
          for (const n of ch) {
            const v = lvl * (0.55 + 0.45 * nodes[n].layer / (NL - 1));
            if (actTarget[n] < v) actTarget[n] = v;
          }
        }
        agentProg[a] = ag.state === 'working' ? clamp(ag.progress) : 0;
        agentBusy[a] = ag.state === 'working' ? 1 : ag.state === 'dispatch' ? 0.5 : ag.state === 'blocked' ? -1 : 0;
        const c = PL.hexToRgb(ag.color || '#e4e4e4');
        agentCol[a * 3] = c[0]; agentCol[a * 3 + 1] = c[1]; agentCol[a * 3 + 2] = c[2];
      }
    }
    const k = 1 - Math.exp(-(dt > 0 ? dt : 0) * 2.2);
    for (let i = 0; i < nodes.length; i++) {
      act[i] += (actTarget[i] - act[i]) * k;
      NS[i * 4 + 2] = act[i];
    }
    if (nodeTex) nodeTex.update(NS);
    if (edgeDirty && edgeTex) { edgeTex.update(ES); edgeDirty = false; }

    // LOD from on-screen density (world units per CSS px at the target)
    const pxc = stage.cam.pxWorld;
    const dens = Math.max(0.3, pxc / 0.0022);
    const q = stage.quality === 0 ? 0.75 : 1;
    lod.keep = clamp(1.15 * Math.pow(dens, -0.82), 0.3, 1) * q;
    lod.a = clamp(1.05 * Math.pow(dens, -0.6), 0.25, 1.12);
    lod.ns = clamp(1.12 - 0.17 * dens, 0.45, 1.05);
    lod.na = clamp(1.12 - 0.19 * dens, 0.3, 1);
    lod.label = PL.smooth(0.0046, 0.0029, pxc);
    lod.layer = PL.smooth(0.0024, 0.0015, pxc);          // layer tags: only when the rows are far apart on screen
    lod.haze = clamp(0.75 + 0.12 * dens, 0.8, 1.4);
    lod.head = clamp(1.1 - 0.15 * dens, 0.5, 1);
    lod.edge = clamp(Math.pow(dens, -0.6), 0.3, 1.1);
    lod.comet = clamp(1.2 - 0.2 * dens, 0.5, 1);
    lod.flash = clamp(1.2 - 0.22 * dens, 0.42, 1);     // node flash halos: sparkles up close, no bloom blobs far out
    updateHover(dt > 0 ? dt : PL.time.rdt || 1 / 60);
    updateTrace();
  }

  /* ================================================================ draw */
  function setCommon(prog) {
    prog.set('uDrift', M);
    prog.set('uDriftAng', driftAng);
    prog.set('uNT', now());
  }
  function draw(st) {
    const g = gl;
    g.activeTexture(g.TEXTURE0);
    st.blend('add');

    // 1. haze
    progHaze.use(); setCommon(progHaze);
    const hu = new Float32Array(24);
    hubs.forEach((h, i) => hu.set([h.x, h.y, h.rad * 1.3, 0.012 * h.w], i * 4));
    progHaze.set('uHub', hu); progHaze.set('uHazeA', lod.haze);
    g.bindVertexArray(hazeVao.vao); g.drawArrays(g.TRIANGLE_STRIP, 0, 4);

    // 2. web
    progWeb.use(); setCommon(progWeb);
    progWeb.set('uWidth', 0.78); progWeb.set('uKeep', lod.keep); progWeb.set('uLodA', lod.a); progWeb.set('uCamDist', stage.cam.dist);
    for (const b of [webBz, webArc, webEl]) {
      progWeb.set('uSeg', b.seg);
      g.bindVertexArray(b.vao);
      g.drawArraysInstanced(g.TRIANGLE_STRIP, 0, 2 * (b.seg + 1), b.count);
    }

    // 3. network edges
    edgeTex.bind(4); nodeTex.bind(5);
    progEdge.use(); setCommon(progEdge);
    progEdge.set('uEdgeTex', 4); progEdge.set('uNodeTex', 5);
    progEdge.set('uWidth', 0.85); progEdge.set('uKeep', 2); progEdge.set('uLodA', lod.a); progEdge.set('uSeg', edgeBuf.seg); progEdge.set('uCamDist', stage.cam.dist);
    progEdge.set('uPal', pal); progEdge.set('uEdgeGain', lod.edge);
    progEdge.set('uHover', HV.shown); progEdge.set('uHoverA', HV.a); progEdge.set('uCometGain', lod.comet);
    markTex.bind(7); progEdge.set('uMarkTex', 7);
    progEdge.set('uSelA', SL.sel.a); progEdge.set('uHovA', SL.hov.a);
    progEdge.set('uSelT', PL.time.real - SL.sel.t0); progEdge.set('uHovT', PL.time.real - SL.hov.t0);
    g.bindVertexArray(edgeBuf.vao);
    g.drawArraysInstanced(g.TRIANGLE_STRIP, 0, 2 * (edgeBuf.seg + 1), edgeBuf.count);

    // 4. markers
    g.bindVertexArray(null);
    markers.draw({ uDrift: M, uDriftAng: driftAng, uNT: now(), uLodS: lod.ns, uLodM: clamp(lod.a * 1.2, 0.35, 1) });

    // 5. comet heads
    progHead.use(); setCommon(progHead);
    edgeTex.bind(4);
    progHead.set('uEdgeTex', 4); progHead.set('uPal', pal); progHead.set('uHeadScale', lod.head); progHead.set('uCometGain', lod.comet);
    g.bindVertexArray(headVao);
    progHead.set('uSlot', 0); g.drawArrays(g.POINTS, 0, edgeBuf.count);
    progHead.set('uSlot', 1); g.drawArrays(g.POINTS, 0, edgeBuf.count);

    // 6. nodes
    progNode.use(); setCommon(progNode);
    nodeTex.bind(5);
    progNode.set('uNodeTex', 5); progNode.set('uPal', pal);
    progNode.set('uAgentProg', agentProg); progNode.set('uAgentBusy', agentBusy); progNode.set('uAgentCol', agentCol);
    progNode.set('uNodeScale', lod.ns); progNode.set('uNodeAlpha', lod.na); progNode.set('uFlash', lod.flash);
    progNode.set('uHover', HV.shown); progNode.set('uHoverA', HV.a); progNode.set('uNbr', HV.shown >= 0 ? HV.nbr : NO_NBR);
    markTex.bind(7); progNode.set('uMarkTex', 7); progNode.set('uMarkOff', edges.length);
    progNode.set('uSelA', SL.sel.a * clamp((PL.time.real - SL.sel.t0) * 2.2, 0, 1)); progNode.set('uHovA', SL.hov.a);
    g.bindVertexArray(nodeBuf.vao); g.drawArrays(g.POINTS, 0, nodeBuf.count);

    // 7. labels
    if (labelBuf && atlas && (lod.label > 0.01 || lod.layer > 0.01)) {
      progLabel.use(); setCommon(progLabel);
      PL.gfx.bindTexture(atlas, 6);
      progLabel.set('uAtlas', 6); progLabel.set('uAgentBusy', agentBusy); progLabel.set('uLabelA', lod.label); progLabel.set('uLayerA', lod.layer); progLabel.set('uRaw', 0);
      g.bindVertexArray(labelBuf.vao);
      g.drawArraysInstanced(g.TRIANGLE_STRIP, 0, 4, labelBuf.count);
    }
    // 8. readout cards (opaque, premultiplied alpha): selected paper's trace, then the hovered node
    if (SL.card && SL.sel.path && SL.sel.a > 0.01 && SL.cardA > 0.01 && SL.cardNode >= 0) {
      drawCard(st, SL.card, SL.cardNode, SL.sel.a * SL.cardA * clamp((PL.time.real - SL.sel.t0 - 0.25) * 4, 0, 1), nodes[SL.cardNode].kind === 2 ? 18 : 13, SL.cardSide);
    }
    if (HV.shown >= 0 && HV.a > 0.01 && HV.card) {
      const n = nodes[HV.shown];
      drawCard(st, HV.card, HV.shown, HV.a * clamp(lod.label * 1.5, 0, 1), n.kind === 2 ? 17 : 14, n.kind === 2 ? 2 : 1);
    }
    g.bindVertexArray(null);
    g.activeTexture(g.TEXTURE0);
  }

  PL.stageModule('network', { order: 20, init, update, draw });
  network.stats = () => ({ web: counts.web, edges: counts.edges, nodes: counts.nodes, markers: counts.markers, queue: queue.length, lod: Object.assign({}, lod), textFont, textBuilds });
})();
