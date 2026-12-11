<div align="center">

# ARGUS

**A sci-fi FUI telemetry wall for Claude Code**

A spinning data ring, a neural network, agent-dispatch fibers, radial light streaks and 20 linked instrument panels.<br>
**WebGL2** in the browser, **Swift + Metal at 120 Hz** on iPad. Zero dependencies.

[![License: MIT](https://img.shields.io/badge/license-MIT-black.svg)](LICENSE)
![Web](https://img.shields.io/badge/web-WebGL2-111?logo=webgl)
![iPadOS](https://img.shields.io/badge/iPadOS-17%2B-111?logo=apple)
![Metal](https://img.shields.io/badge/render-Metal%20%C2%B7%20120Hz-111)
![Dependencies](https://img.shields.io/badge/dependencies-0-111)

[中文](README.md)

<a href="docs/media/argus-web-demo.mp4"><img src="docs/media/argus-preview.gif" alt="ARGUS preview (click for the full demo video)" width="100%"></a>

<sub>↑ Click for the full 2-minute 1080p demo</sub>

</div>

---

## Highlights

- **Cinematic stage**: HDR, MSAA, bloom and long-exposure trails, with an autopilot camera that cuts between five shots (INGEST → EXTRACT → BUILD → VALIDATE → REVIEW).
- **20 linked panels**: processes, CPU cores, memory pressure, GPU tensor cores, token stream, attention heads, loss curve, particle solver, difference field, latency histogram, packet flow, event bus and more. Click any title to open it in the inspector.
- **One source of truth**: a single agent dispatch lights a fiber, lands on that paper's ring segment, lifts the streaks at that angle, writes the log and advances the progress bars, all at the same moment.
- **Live mode**: run the local server and everything this Mac and Claude Code can report becomes real data. Each panel is tagged `LIVE`, `MIXED` or `SIM`.
- **iPad native**: a full Swift + Metal port with touch, Pencil, trackpad and keyboard input, at ProMotion 120 Hz.

## Screenshots

| | |
|---|---|
| ![Overview](docs/media/web-overview.jpg) | ![Ring close-up](docs/media/web-ring-closeup.jpg) |
| ![Paper selected](docs/media/web-paper-select.jpg) | ![Inspector](docs/media/web-inspector.jpg) |

![iPad](docs/media/ipad-overview.jpg)

Demo videos: [web (2 min)](docs/media/argus-web-demo.mp4) · [iPad (1.5 min)](docs/media/argus-ipad-demo.mp4). Both use simulated data only, with the time zone set to UTC and network addresses masked.

## Quick start

```bash
npm run dev          # live mode on http://127.0.0.1:7777 (macOS, Node 18+, no install step)
```

Or double-click `web/dist/argus.html` for the offline single-file build (simulated data only).

| Script | What it does |
|---|---|
| `npm run dev` | Local data server + page on `127.0.0.1:7777` |
| `npm run build` | Bundle everything, fonts included, into `web/dist/argus.html` |
| `npm run ipad:gen` / `ipad:open` | Regenerate / open the Xcode project |

**iPad**: run `npm run ipad:gen`, open `ipad/PaperLab.xcodeproj`, pick an iPad or the *iPad Pro 13-inch* simulator, then press ⌘R. See [ipad/README.md](ipad/README.md).

## Controls

`1`–`5` jump to a shot · `A` autopilot · `C` cinema · `Q` quality · `B` bloom · `Space` pause · `?` help · drag to pan · wheel or pinch to zoom · `Shift`-drag to orbit · double-click to return to autopilot · click a paper to select it · click a panel title to open the inspector (`←` / `→` to page, `Esc` to close).

## Architecture

`sim.js` is the single source of truth. It emits `dispatch`, `land`, `complete`, `select` and other events on `PL.bus`. The WebGL2 stage (`streaks → network → ring → fibers → overlay`) and the 20 panels all subscribe to that bus. In live mode, `server.mjs` streams system metrics and Claude Code session logs over SSE, and `live.js` writes them into `sim`. The iPad build is a line-by-line Swift port that uses the same seed, so it shows the same 64 papers.

## Privacy

The server binds to `127.0.0.1` only, rejects foreign Host headers and sends no CORS headers. Your data never leaves the machine. Add `?live=0` before you record or share your screen.

## License

[MIT](LICENSE). JetBrains Mono is licensed under the SIL OFL. Visually inspired by a "CLAUDE CODE / PAPER LAB" concept video. The code, the simulation and every added panel are original work.
