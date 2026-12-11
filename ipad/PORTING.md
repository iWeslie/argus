# Porting guide — web build (js/) → native iPad (Swift + Metal)

The iPad app must be a **pixel-faithful** replica of the web page (same layout rules, same
colours, same type, same motion, same interactions, same data story), running natively with
Metal at up to 120 Hz. Every module of the web build is ported **line by line**: keep the web
module's structure, constants, timing, easing, colours, thresholds and comments; only the API
calls change. When the JS does something clever (caching, LOD, allocation avoidance), keep it.

## Where things live

```
ipad/
  project.yml                      xcodegen spec — sources are globbed when the project is generated:
                                   run `xcodegen generate` after adding a file (the build command below does)
  PaperLab/Core/Core.swift         PL namespace (core.js): math, Mulberry32, noise1/fbm1, formatting,
                                   Color + Palette (PL.C), Series, time, pulses, xhair, uptime
  PaperLab/Core/Bus.swift          PL.bus + the flat `Ev` event struct (all payload fields)
  PaperLab/Sim/Sim.swift           sim.js 1:1 (PL.sim.papers / agents / methods / procs / cores / mem /
                                   gpu / net / model / train / attn / latency / host / series / stats …)
  PaperLab/Render/Canvas2D.swift   CanvasRenderingContext2D work-alike on Metal (Ctx, Canvas, Path2D,
                                   Gradient, Pattern, Bitmap)
  PaperLab/Render/GlyphAtlas.swift JetBrains Mono text rendering
  PaperLab/Stage/Stage.swift       gl.js: camera, shots, post, quality, input; StageModule protocol
  PaperLab/Stage/StagePrims.swift  LineBatch / ThinLineBatch / PointBatch (PL.gfx.*)
  PaperLab/Stage/StageBridge.swift cross-module hooks (PL.network.outputNode, PL.streaks.scan, …)
  PaperLab/Shaders/StageCommon.h   PL.GLSL.HEAD + line / point templates for Metal
  PaperLab/Shaders/ShaderTypes.h   structs shared by Swift and Metal (StageU, LineSeg, StageVtx …)
  PaperLab/UI/PanelKit.swift       Panel protocol, PanelAPI, chrome, scheduler, inspector
  PaperLab/App/Registry.swift      one line per panel / stage module
  PaperLab/Panels/*.swift          ← panel ports go here (one file per web file);
                                   Panels/Agents.swift is a complete reference port of js/panels/agents.js
  PaperLab/Stage/<Module>.swift + PaperLab/Shaders/<Module>.metal   ← stage module ports
```

## JS → Swift cheat sheet

| web | iPad |
|---|---|
| `PL.clamp/lerp/smooth/damp/fract/easeInOut/noise1/fbm1/wrapAngle` | same names (global functions and `PL.x`) |
| `PL.rand()` / `PL.range(a,b)` / `PL.randi` / `PL.pick` / `PL.chance` / `PL.gauss` | `PL.rand()` / `PL.range(a,b)` … (optional last arg: a `Mulberry32`) |
| `PL.mulberry32(seed)` | `PL.mulberry32(seed)` → `Mulberry32`, call it: `r()` |
| `Math.random()` | `Double.random(in: 0..<1)` |
| `PL.pad(n, w)` `PL.fx(v, d)` / `v.toFixed(d)` `PL.si` `PL.bytes` `PL.hhmmss` `PL.mmss` `PL.hex` | `PL.pad` `PL.fx` / `PL.toFixed(v, d)` `PL.si` `PL.bytes` `PL.hhmmss` `PL.mmss` `PL.hex` |
| `s.slice(a, b)` `padStart` `padEnd` | `s.slice(a, b)` `s.padStart(w)` `s.padEnd(w)` (String extension) |
| `PL.C.pink` (CSS hex string) | `PL.C.pink` (`Color`) |
| `PL.rgba(PL.C.pink, a)` / `PL.grey(v, a)` | same → `Color` |
| `` `rgba(${r},${g},${b},${a})` `` | `Color(r255: r, g255: g, b255: b, a: a)` |
| `PL.RGB.pink` ([r,g,b] 0..1) | `PL.C.pink.rgb` (SIMD3<Float>) |
| `PL.DATA.X` | `DATA.X` (Sim.swift) |
| `PL.sim.*` | `PL.sim.*` — same field names; JS objects are `final class`es (Paper, Agent, Proc …). `p.result` is `String?`; states are Strings (`"working"`) |
| `sim.series.cpu` / `sim.series.memParts.app` | `PL.sim.series.cpu` / `PL.sim.series.memApp` (memWired, memCompressed, memCached) |
| `PL.time.t / real / dt / rdt / paused / fps` | same |
| `PL.bus.on('dispatch', (e) => …)` | `PL.bus.on(.dispatch) { e in … }` — payload fields on `e` (`e.paper`, `e.agent`, `e.role`, `e.result`, `e.line` …) |
| `PL.bus.emit('select', {paper, source})` | `PL.bus.emit(Ev(.select, paper: p, source: "feed"))` |
| `PL.selected()` / `PL.hovered()` / `PL.stage.selected` | same (`PL.stage.selected`, `PL.stage.hover`) |
| `PL.pulse('paper:'+i)` / `PL.pulseV('paper:'+i)` | `PL.pulsePaper(i)` / `PL.pulseVPaper(i)`; agents: `pulseAgent/pulseVAgent`; other keys: `PL.pulseV("dispatch")` |
| `PL.emitXhair(age, src)` / `PL.xhair.age` | `PL.emitXhair(age, src)` / `PL.xhair.age` (Double?) |
| `PL.uptime()` / `PL.uptimeAt(t)` | same |
| `new PL.Series(n, fill)` | `Series(n, fill)` |
| `new Float32Array(n)` | `[Double](repeating: 0, count: n)` (or `[Float]` when feeding the GPU) |
| `performance.now()` | `CACurrentMediaTime() * 1000` |

### Canvas 2D (`cv.ctx` → `Ctx`)
Same method names and semantics: `clearRect fillRect strokeRect beginPath moveTo lineTo arc rect closePath
fill() stroke() clip() save restore translate scale rotate setTransform(a,b,c,d,e,f) resetTransform
fillText(s,x,y) measureText(s).width drawImage(src, …) createLinearGradient(x0,y0,x1,y1) setLineDash([..])`.
Property differences:

| web | Swift |
|---|---|
| `ctx.fillStyle = '#e9a5b0'` / `PL.rgba(..)` | `ctx.fillStyle = PL.C.pink` / `PL.rgba(PL.C.pink, 0.5)` |
| `ctx.fillStyle = gradient` | `ctx.fillGradient = gradient` (stroke: `strokeGradient`) |
| `ctx.fillStyle = ctx.createPattern(img,'repeat')` | `ctx.fillPattern = ctx.createPattern(img)` |
| `ctx.font = PL.font(9, 700)` | `ctx.font = PL.font(9, 700)` (FontSpec) |
| `ctx.textAlign = 'right'` / `textBaseline = 'middle'` | `.right` / `.middle` |
| `ctx.letterSpacing = '0.5px'` | `ctx.letterSpacing = 0.5` |
| `ctx.lineCap = 'round'` `lineJoin` | `.round` … |
| `ctx.imageSmoothingEnabled = false` | same |
| `new Path2D()` | `Path2D()` (moveTo lineTo arc rect closePath); `ctx.fill(p)` / `ctx.stroke(p)` |
| `ctx.createImageData(w,h)` / `ImageData` + `putImageData` | `Bitmap(w, h)`: write `bm.data` (RGBA8, straight alpha), `bm.markDirty()`, then `ctx.drawImage(bm, …)` (or `ctx.putImageData(bm, x, y)` = device px, no blending) |
| offscreen `document.createElement('canvas')` | `Canvas(w, h)` (CSS px at PL.dpr; or `Canvas(w, h, dpr: 1)`); draw with `.ctx`; `ctx.drawImage(off, …)` — `drawImage(img, dx, dy)` uses the image's PIXEL size like the web |
| `ctx.getTransform()` | `ctx.getTransform()` (Affine) |
| `metaFitter(api)` + `setMeta([long, mid, short])` | `api.metaForms = [long, mid, short]` (the host picks the longest that fits beside the title) |

Text: `ctx.textWidth(s, font, spacing)` is a fast width without changing state. Monospace advance
is exactly 0.6 em; fallback glyphs (𝔼, ∫ …) use their own advance, as in the browser.
`clip()` clips to the path's bounding box (exact for rects; panels only clip rects).

### Panels (`PL.panel(id, {fps, init, frame, expand})`)
```swift
final class FeedPanel: Panel {
    var fps: Double { 30 }                       // web fps (default 30)
    private var cv: Canvas!
    func setup(_ api: PanelAPI) { cv = api.canvas() }          // PL.panelCanvas(api.body)
    func frame(_ dt: Double, _ t: Double, _ api: PanelAPI) {
        let ctx = cv.ctx, W = cv.w, H = cv.h                    // CSS px; cv.dirty after a resize
        ctx.clearRect(0, 0, W, H)
        …
        api.meta = "12 / MIN"                                   // .pm text (or api.metaRuns = [TextRun(..)])
        api.foot = "…"                                          // .pf text (or api.footRuns)
    }
    func expand(_ on: Bool, _ api: PanelAPI) { }                // optional
    func pointer(_ e: PanelPointer, _ api: PanelAPI) { }        // optional: .move/.down/.up/.click/.leave, body/canvas-local CSS px
}
```
* `api.expanded`, `api.visible`, `api.invalidate()`, `api.id` as on the web. `cv.dirty` must be reset by the panel (`cv.dirty = false`) like the web code does; `cv.onResize = { c in … }` is available.
* Several canvases in one body: `api.canvas { body in CGRect(...) }` returns another canvas laid out by the closure (body rect → sub-rect); pointer events carry `e.canvas` (index) and coordinates local to that canvas.
* DOM text the web panel put into the body (tables, labels, chips) is drawn with the canvas instead — keep the CSS look (font sizes, colours, letter-spacing, line-height 1.45, ellipsis).
* Hover: `.move` events come from a trackpad/mouse/Pencil hover OR a finger held on the panel (touch: `e.touch == true`, followed by `.click` on a tap and `.leave` on lift). Port `pointermove/pointerleave/click/mousemove` handlers onto these.
* `title` tooltips and CSS `cursor` changes have no iPad equivalent — drop them.
* Register in `App/Registry.swift`: `case "feed": return FeedPanel()`.

### Stage modules (`PL.stageModule(name, {order, init, update, draw, drawTrail, resize})`)
```swift
final class RingModule: StageModule {
    let name = "ring"; let order = 30
    var wantsTrail: Bool { false }
    func setup(_ s: Stage) { … build static LineBatch / textures / pipelines … }
    func update(_ dt: Double, _ t: Double, _ s: Stage) { … CPU per frame … }
    func encode(_ s: Stage, _ cb: MTLCommandBuffer) { … blits (e.g. card atlas uploads) … }
    func draw(_ s: Stage, _ enc: MTLRenderCommandEncoder) { … }        // scene pass (rgba16Float, HDR, additive light)
    func drawTrail(_ s: Stage, _ enc: MTLRenderCommandEncoder) { … }   // long-exposure pass (s.trailPass == true)
    func resize(_ s: Stage) { }
    func drawOverlay(_ s: Stage, _ ctx: Ctx) { }                        // 2D over the composite (overlay.js)
    func pointer(_ e: StagePointer, _ s: Stage) { }                     // .hover/.move/.down/.up/.click/.leave (stage-local CSS px)
}
```
* Stage fields keep the web names: `s.w s.h s.pw s.ph s.dpr s.cam (p, v, goal, eye, viewProj, pxWorld, dist, fov) s.project(x,y,z) s.unproject(sx,sy) s.autopilot s.selected s.hover s.pointer s.quality s.trailPass s.camSpeed s.SHOTS s.inTransition() s.zoomLimits()`.
* Shaders: one `.metal` file per module, `#include "StageCommon.h"` (prefix every file-scope name with the module name). Port each GLSL program to a `vertex`/`fragment` pair with unique names (prefix with the module name). Buffers: 0 = per-instance / vertex data, 1 = `StageU` (`U.viewProj U.res U.time U.rtime U.dpr U.ringRot U.pxWorld U.eye U.widthScale U.trailPass`), 2 = your uniform struct, 3+ = extra data (via `extra:`). Final clip position: `gl2mtl(U.viewProj * p)`. Outputs are premultiplied.
* GLSL → MSL: `vec2/3/4`→`float2/3/4`, `mat4`→`float4x4`, `mix/clamp/smoothstep/fract/step/exp/pow/length/normalize/dot/cross` same, `mod(x,y)`→`glmod(x,y)` (fmod differs for negatives), `atan(y,x)`→`atan2(y,x)`, `inversesqrt`→`rsqrt`, `discard`→`discard_fragment()`, `texture(t, uv)`→`t.sample(s, uv)`, `gl_FragCoord`→`[[position]]`, `gl_VertexID/gl_InstanceID`→`[[vertex_id]]/[[instance_id]]`, uniform arrays → `constant float*` buffers. GL `texelFetch(t, ivec2(x,y), 0)` → `t.read(uint2(x,y))`. Data textures that change per frame (spectrum, per-paper state) → pass as a buffer from `Gfx.shared.frameData(array)` instead of a texture.
* Texture v axis: canvas row 0 = texture row 0 = v 0 in BOTH GL (as uploaded by the web build) and Metal, so uv maths port unchanged.
* Pipelines: `s.pipeline(vs: "ring_band_vs", fs: "ring_band_fs", blend: .add | .alpha | .screen)` (cached; picks scene vs trail pass format). Bind with `LineBatch.draw` / `PointBatch.draw`, or directly: `enc.setRenderPipelineState(p); s.bindCommon(enc); enc.setVertexBytes(&myU, …, index: 2) …`.
* Static geometry: build once in `setup`, `upload()`. Per-frame CPU data: `Gfx.shared.frameData(array)` (never rewrite a buffer the GPU may be reading).
* Text atlases (ring cards, network labels): render with an offscreen `Canvas` (exact same 2D code as the web `ctx`), then in `encode()` blit it into your atlas with `Gfx.shared.blitCanvas(cb, from: canvas.gpuTexture!, to: atlas, slice:, origin:)` (regenerates mips). Offscreen canvases drawn this frame are rendered BEFORE the stage passes.
* Cross-module calls: `StageBridge` (set your entries in `setup`; tolerate missing ones).
* Register in `App/Registry.swift` → `makeStageModules()`.

## Workflow for a porting agent

1. Work in `ipad/` (the web build it ports lives in `../web/`). Only create/modify the files you own (plus `Registry.swift`).
2. Build (Mac Catalyst = runs on this Mac's real GPU):
   ```bash
   cd ipad && xcodegen generate >/dev/null && xcodebuild -project PaperLab.xcodeproj -scheme PaperLab -configuration Debug -destination 'platform=macOS,variant=Mac Catalyst' -derivedDataPath build/dd CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO build 2>&1 | grep -E "error:|BUILD (SUCCEEDED|FAILED)"
   ```
3. Snapshot the native build (writes the frame to a PNG, then quits):
   ```bash
   open -g -n -W "$PWD/build/dd/Build/Products/Debug-maccatalyst/PaperLab.app" --args -window 1376x1032 -snap /tmp/<name>-x.png -snapAfter 7 -quitAfterSnap 1 [-expand feed] [-shot 2 -manual 1] [-paper P20] [-solo ring] [-q 2]
   ```
   (`open -g` keeps the app in the background so it never steals the user's focus — always launch this way.
   stdout/stderr of the app go to the system log; shader compile errors are also written to
   `$TMPDIR/argus-shaders.metal` + NSLog. To see logs run the binary directly instead:
   `build/dd/Build/Products/Debug-maccatalyst/PaperLab.app/Contents/MacOS/PaperLab -window … 2>&1 | tail`.)
   Shaders are compiled ON THE DEVICE at launch from `PaperLab/Shaders/*.metal` (all files concatenated into
   one library after `ShaderTypes.h` + `StageCommon.h`; `#include "…"` lines are stripped) — so every
   file-scope name in a .metal file (functions, constants, samplers, structs) must be unique across files:
   prefix them with your module name. A compile error aborts the app at launch with the full message.
   Open the PNG with the Read tool. The PNG is at device resolution (2752x2064 for a 1376x1032 window).
4. Reference snapshot of the web build at the same size (headless Chrome, real GPU):
   ```bash
   cd "$SCRATCH/tools" && node shot.js "$REPO/web/index.html?expand=feed" /tmp/<name>-web --w 1376 --h 1032 --dpr 2 --times 7000
   ```
   (URL params: `expand=<panel>`, `shot=N&manual=1`, `paper=P20`, `pause=1`, `cinema=1`, `solo=ring`.)
   Compare side by side; iterate until the native rendering matches (layout, sizes, colours, text, motion).
5. Performance rules: no allocation in per-frame paths that run hundreds of times (reuse arrays,
   `removeAll(keepingCapacity:)`, avoid building Strings per frame where the web cached them),
   no `Dictionary` lookups in inner loops, no closures captured per element per frame.
6. Report: files written, Registry lines, what was verified (which snapshots), any deviations.

## Naming rule (all ports share ONE Swift module and ONE Metal library)
Every file-scope Swift declaration that is not your panel / module class must be `private` (or
`fileprivate`); class names are fixed by your assignment. Every Metal function / struct / constant /
sampler must carry your module prefix (`streaks_main_vs`, `ring_band_fs`, `constant float RING_HB`…).
