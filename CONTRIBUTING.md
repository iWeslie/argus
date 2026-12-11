# Contributing to ARGUS

Thanks for taking a look. Issues and pull requests are welcome, small ones especially.

## Run it

```bash
npm run dev          # live mode on macOS: http://127.0.0.1:7777
open web/index.html  # or just open the page: simulated data, no server
```

No `npm install` is needed: the web version has zero dependencies, and that is a rule we keep.

## Before you open a PR

**Web**
1. Try it in Chrome and Safari; the console should stay free of errors.
2. Run `npm run build` so `web/dist/argus.html` matches your change.

**iPad**
1. After adding Swift files, run `npm run ipad:gen` (needs [xcodegen](https://github.com/yonaskolb/XcodeGen)).
2. Make sure it builds and runs in the iPad simulator.

## Adding things

- **A panel**: create `web/js/panels/<name>.js`, register it with `PL.panel('id', { init, frame })`, and add a `data-panel="id"` container in `index.html`. Read data from `PL.sim`, listen with `PL.bus.on('dispatch' | 'land' | 'complete' | 'select', …)`.
- **A stage layer**: create a file in `web/js/stage/` and register it with `PL.stageModule(name, { order, … })`. `order` sets the draw order.
- **A live data source**: add it to `web/server.mjs` (node built-ins only) and map it in `web/js/live.js`; mark the panel `LIVE` or `MIXED`.

## Good first issues

Look for the [`good first issue`](https://github.com/iWeslie/argus/labels/good%20first%20issue) label.
