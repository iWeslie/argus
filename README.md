<div align="center">

# ARGUS

**A sci-fi FUI system monitor for any computer.**<br>
Processes, CPU, memory, GPU, network and AI-agent activity in real time, rendered like a film HUD:<br>
WebGL2 in the browser, Swift + Metal at 120 Hz on iPad. Zero dependencies.

[![License: MIT](https://img.shields.io/badge/license-MIT-black.svg)](LICENSE)
[![Live demo](https://img.shields.io/badge/demo-live-111?logo=githubpages)](https://iweslie.github.io/argus/)
![Web](https://img.shields.io/badge/web-WebGL2-111?logo=webgl)
![iPadOS](https://img.shields.io/badge/iPadOS-17%2B-111?logo=apple)
![Dependencies](https://img.shields.io/badge/dependencies-0-111)

English · [简体中文](README.zh-CN.md)

<a href="docs/media/argus-web-demo.mp4"><img src="docs/media/argus-preview.webp" alt="ARGUS: a spinning data ring, a neural network and agent-dispatch fibers surrounded by 20 instrument panels" width="100%"></a>

**[▶ Open the live demo](https://iweslie.github.io/argus/)** (simulated data, runs in your browser) · [Full 2-min video](docs/media/argus-web-demo.mp4) · [iPad video](docs/media/argus-ipad-demo.mp4)

</div>

```bash
git clone https://github.com/iWeslie/argus.git && cd argus && npm run dev   # → http://127.0.0.1:7777
```

No `npm install`, no build step, no sudo. Or just double-click [`web/dist/argus.html`](web/dist/argus.html) for the offline, single-file version.

---

## Why

System monitors show a computer as tables and sparklines. ARGUS gives it the screen a sci-fi film would: a spinning data ring, a neural network and fibers of light at the centre, and 20 instrument panels tracking processes, CPU cores, memory pressure, GPU, network traffic and, if you run AI coding agents, their tokens, latency and tool calls.

The goal is one telemetry wall for any machine: point it at a computer and watch it run. Live data works on macOS today, with Linux and Windows collectors as the next step; everywhere else the page runs on simulated data.

It is a display piece first. It is built to sit on a second monitor or an iPad next to you while the machine works, not to replace Activity Monitor or a usage report.

## Highlights

- **Cinematic stage**: HDR, 4× MSAA, bloom and long-exposure trails, with an autopilot camera cutting between five shots (INGEST → EXTRACT → BUILD → VALIDATE → REVIEW).
- **20 linked panels**: process table, CPU cores, memory pressure, GPU tensor cores, token stream, attention heads, loss curve, particle solver, difference field, latency histogram, packet flow, event bus and more. Click any title to open it full size.
- **One source of truth**: a single dispatch lights a fiber, lands on a ring segment, lifts the light streaks at that angle, writes the log and advances the progress bars, all on the same frame.
- **Live mode**: with the local server running, every number that can be read from your Mac (and from Claude Code's local logs, if you use it) is real. Each panel is labelled `LIVE`, `MIXED` or `SIM`.
- **Fully interactive**: pan, zoom, rotate, tilt, hover cards, click to select, cinema mode, full keyboard control.
- **iPad native**: a line-by-line Swift + Metal port with touch, Apple Pencil hover, trackpad and keyboard, at ProMotion 120 Hz.
- **Zero dependencies**: no npm packages and no framework. The whole web version builds into one HTML file that works offline.

## Screenshots

<table>
  <tr>
    <td width="50%"><img src="docs/media/web-overview.jpg" alt="Overview"><br><sub><b>Overview</b> · ring, neural network, radial streaks and 20 panels</sub></td>
    <td width="50%"><img src="docs/media/web-ring-closeup.jpg" alt="Ring close-up"><br><sub><b>Ring close-up</b> · every segment is a live status card</sub></td>
  </tr>
  <tr>
    <td><img src="docs/media/web-paper-select.jpg" alt="Selection"><br><sub><b>Selection</b> · hover cards, every panel highlights the same item</sub></td>
    <td><img src="docs/media/web-inspector.jpg" alt="Inspector"><br><sub><b>Inspector</b> · any panel, full size, with more detail</sub></td>
  </tr>
</table>

<img src="docs/media/web-cinema.jpg" alt="Cinema mode"><br>
<sub><b>Cinema mode</b> (press <code>C</code>) · the stage alone</sub>

## Demo videos

| | |
|---|---|
| [**Web demo**](docs/media/argus-web-demo.mp4) · 2 min · 1080p | boot → five autopilot shots → wheel zoom → pan → rotate / tilt → hover and select → **all 20 panels, one by one** → cinema mode → help → data sources → bloom → back to autopilot |
| [**iPad demo**](docs/media/argus-ipad-demo.mp4) · 1.5 min · iPad Pro 13" simulator | pinch zoom and twist, pan, tap to select, swipe through the inspector, cinema mode, autopilot |

> Both videos use simulated data only (`?live=0`), the time zone is pinned to UTC and network addresses are masked: no real session content or personal data.

## Quick start

You need a WebGL2 browser (Chrome, Edge, Safari 17+, Firefox). **Node.js 18+** is only needed for live mode.

| Mode | How | Data |
|---|---|---|
| **Live** (macOS) | `npm run dev`, then open <http://127.0.0.1:7777> | your Mac (+ Claude Code logs, if present) |
| **Offline single file** | double-click [`web/dist/argus.html`](web/dist/argus.html) (fonts embedded) | simulated |
| **Online** | <https://iweslie.github.io/argus/> | simulated |
| **Dev** | open [`web/index.html`](web/index.html) (multi-file, Google Fonts) | simulated |

| Script | What it does |
|---|---|
| `npm run dev` / `npm start` | start the local data server on `127.0.0.1:7777`, which also serves the page |
| `npm run build` | bundle HTML, CSS, JS and fonts into `web/dist/argus.html` |
| `npm run build:nofont` | the same, without embedded fonts |
| `npm run ipad:gen` / `ipad:open` | regenerate / open the iPad Xcode project |

Server flags: `node web/server.mjs --port 7777 --backfill-hours 24`

## Controls

| Key / gesture | Action |
|---|---|
| `1`–`5` | jump to shot INGEST / EXTRACT / BUILD / VALIDATE / REVIEW |
| `A` | autopilot on / off |
| `C` | cinema mode |
| `Q` | quality HI / MED / LO (drops and recovers automatically with frame rate) |
| `B` | bloom on / off |
| `Space` | pause / resume |
| `?` | shortcut help |
| drag / wheel / pinch | pan / zoom around the cursor |
| `Shift`-drag or right-drag | rotate / tilt (springs back after ~1 s) |
| `+` / `-` | zoom in / out (hold to repeat) |
| double-click stage | back to autopilot |
| hover / click the ring | detail card / select, every panel follows |
| click a panel title | open the inspector; `←` `→` to page, `Esc` to close |

## Live mode

`npm run dev` starts a small server (node built-ins only) that streams over SSE. The `DATA` button in the header lists the source of every field.

| Panel | Source | What is real |
|---|---|---|
| PROCESS TABLE | LIVE | `ps`: processes, CPU %, memory, threads, state; AI processes (Claude, Codex…) always listed |
| CPU / CORE LOAD | LIVE | per-core load, P / E core layout |
| MEMORY / PRESSURE | LIVE | `vm_stat`: app / wired / compressed / cached / free, swap, pressure |
| HOST / LIVE TELEMETRY | LIVE | frame rate, JS heap, GPU, display, network; battery (`pmset`) |
| NETWORK / PACKET FLOW | LIVE | interface rates and totals; per-connection `nettop` |
| MODEL / TOKEN STREAM | LIVE | today's Claude Code tokens, cost estimate, tokens/s, context, cache hits, reply text |
| INVESTIGATION FEED | LIVE | every tool call across all Claude Code sessions, subagents included |
| LATENCY / HISTOGRAM | LIVE | Claude API request durations |
| GPU / TENSOR CORES | MIXED | utilisation, VRAM and model are real; temperature and power are estimated |
| AGENTS / DISPATCH | MIXED | real Claude sessions take some of the slots |
| everything else | SIM | demo data |

AI-agent data currently comes from Claude Code transcripts in `~/.claude/projects/**/*.jsonl` (the last 24 h on start, then only new lines). Without them, those panels stay simulated and the system panels still run live.

**Privacy**: the server binds to `127.0.0.1` only, rejects foreign `Host` headers and sends no CORS headers, so other websites cannot read it. Nothing leaves your machine. Add `?live=0` before you record or screenshot.

<details>
<summary><b>URL parameters</b></summary>

| Parameter | Effect |
|---|---|
| `?live=0` | force simulated data |
| `?shot=3&manual=1` | hold one camera shot |
| `?cinema=1` | cinema mode |
| `?expand=gpu` | open one panel in the inspector |
| `?paper=P20` | preselect a ring item |
| `?layout=34` | 3:4 portrait wall: rails beside a tall stage, deck as 4 × 3 (portrait screens, 3:4 video) |
| `?pause=1` | start paused |
| `?q=2` | quality 0 / 1 / 2 |
| `?solo=ring,network` | render only these stage layers |

</details>

## Architecture

```mermaid
flowchart LR
  subgraph SRC["Sources"]
    SIM["sim.js<br/>64 items · 12 agents · 11 methods<br/>(single source of truth)"]
    SRV["server.mjs<br/>ps · vm_stat · nettop · ioreg<br/>~/.claude/projects/*.jsonl"]
  end
  SRV -- "SSE" --> LIVE["live.js<br/>real data takes over sim.live"]
  LIVE --> SIM
  SIM -- "dispatch / land / complete<br/>select / hover / xhair" --> BUS(("PL.bus<br/>event bus"))
  BUS --> STAGE
  BUS --> PANELS
  subgraph STAGE["WebGL2 stage · gl.js"]
    direction TB
    S1["10 streaks"] --> S2["20 network"] --> S3["30 ring"] --> S4["40 fibers"] --> S5["50 overlay / HUD"]
  end
  subgraph PANELS["20 panels · phase-locked 30/60 fps"]
    P1["feed · solver · workspace · diff"]
    P2["procs · cores · memory · host · gpu"]
    P3["tokens · attention · training · bus …"]
  end
  MAIN["main.js<br/>loop · input · inspector"] --> STAGE
  MAIN --> PANELS
```

The path of one dispatch: `sim` emits `dispatch` → a fiber fires from a network output node to the ring → on `land` the segment lights up, the streaks at that angle rise and the solver gets a vortex → on `complete` the validation panel records the result, progress advances and the event bus leaves a trace. The iPad version runs the same simulation with the same seed, so both show the same 64 items.

## iPad

<img src="docs/media/ipad-overview.jpg" alt="ARGUS on iPad">

<table>
  <tr>
    <td width="33%"><img src="docs/media/ipad-select.jpg" alt="Selection on iPad"><br><sub>tap to select, every panel follows</sub></td>
    <td width="33%"><img src="docs/media/ipad-dispatch.jpg" alt="Agent dispatch on iPad"><br><sub>12 agents dispatching along fibers</sub></td>
    <td width="33%"><img src="docs/media/ipad-inspector.jpg" alt="Inspector on iPad"><br><sub>inspector: GPU tensor cores</sub></td>
  </tr>
</table>

A native port of the web version: same layout, palette, font (JetBrains Mono), simulation and 20 panels, with every renderer rewritten in **Metal**. One MTKView, one 4× MSAA pass, panels redrawn into textures only when they change, ProMotion **120 Hz**. A frame takes 2.3–3.5 ms on M4 (the 120 Hz budget is 8.3 ms).

**Run it** (Xcode 26+, iPadOS 17+, [xcodegen](https://github.com/yonaskolb/XcodeGen)):

```bash
npm run ipad:gen && npm run ipad:open
```

Pick an iPad or the *iPad Pro 13-inch* simulator and press ⌘R. For a real device, choose your Team under Signing & Capabilities. *My Mac (Mac Catalyst)* works too.

<details>
<summary><b>Simulator from the command line</b></summary>

```bash
xcrun simctl create "ARGUS iPad" com.apple.CoreSimulator.SimDeviceType.iPad-Pro-13-inch-M5-12GB
```

```bash
cd ipad && xcodebuild -project PaperLab.xcodeproj -scheme PaperLab -sdk iphonesimulator -destination "platform=iOS Simulator,name=ARGUS iPad" -derivedDataPath build CODE_SIGNING_ALLOWED=NO build
```

```bash
xcrun simctl boot "ARGUS iPad" && open -a Simulator && xcrun simctl install "ARGUS iPad" ipad/build/Build/Products/Debug-iphonesimulator/PaperLab.app && xcrun simctl launch "ARGUS iPad" com.weslie.paperlab
```

</details>

| Touch | Action |
|---|---|
| one-finger drag | pan (the point under your finger stays put) |
| pinch / twist | zoom / rotate around your fingers |
| double-tap stage | back to autopilot |
| tap a ring item | select, every panel follows |
| tap a panel title | inspector; swipe to page, tap outside to close |
| long-press / Pencil hover | hover card and time crosshair |
| hardware keyboard | same shortcuts as the web |

Six panels read real iPad data (threads, CPU cores, memory, frame rate / thermal state, interfaces, TCP connect latency). Launch with `-redact 1` to mask network addresses. More flags and numbers in [ipad/README.md](ipad/README.md); the JS → Swift / GLSL → MSL mapping is in [ipad/PORTING.md](ipad/PORTING.md).

## Status and limitations

ARGUS is an **experimental display piece**, tested on Apple Silicon (M4) with Chrome and Safari.

- **Much of the screen is a story, not your data.** The ring, network and fibers follow a simulated "paper reproduction" pipeline (64 items, 12 agents). Live mode replaces the system and AI-agent panels (8 `LIVE`, 2 `MIXED`); the rest stays `SIM`, and every panel says which it is.
- **Live mode is macOS only.** It relies on `ps`, `vm_stat`, `nettop`, `ioreg` and `pmset`. On Linux and Windows the page runs, simulated.
- **The cost figure is an estimate** from token counts, not a bill.
- **iPad is build-from-source.** It is not on the App Store and reads the iPad's own data only, not your Mac's.

## Project layout

```
argus/
├── web/                  web version (zero dependencies)
│   ├── index.html        layout and the 20 panel containers
│   ├── css/style.css     design tokens and responsive layout
│   ├── js/core.js        PL namespace: math, RNG, formatting, event bus, registries
│   ├── js/sim.js         all simulated data and events (single source of truth)
│   ├── js/live.js        local-server client: real data takes over, LIVE / MIXED / SIM labels
│   ├── js/main.js        boot, main loop, header KPIs, shortcuts, inspector
│   ├── js/stage/         WebGL2 stage: gl.js + streaks / network / ring / fibers / overlay
│   ├── js/panels/        the 20 panels
│   ├── server.mjs        local data server (system metrics + agent logs, SSE)
│   ├── build.mjs         single-file bundler
│   └── dist/argus.html   the bundle (double-click to run)
├── ipad/                 native iPad version (Swift + Metal, xcodegen)
├── docs/media/           screenshots, GIF and demo videos
└── package.json          npm scripts (no dependencies)
```

## Contributing

Issues and pull requests are welcome; see [CONTRIBUTING.md](CONTRIBUTING.md). The one hard rule: the web version stays dependency-free.

## License

[MIT](LICENSE). JetBrains Mono is under the [SIL Open Font License](ipad/PaperLab/Resources/OFL.txt).

ARGUS is an independent project, not affiliated with or endorsed by Anthropic. "Claude" and "Claude Code" are trademarks of Anthropic. The visual style was inspired by a "CLAUDE CODE / PAPER LAB" concept video; all code, the simulation and the added panels are original.
