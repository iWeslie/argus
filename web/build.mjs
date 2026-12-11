#!/usr/bin/env node
// Bundles index.html + css + js into ONE self-contained file: dist/argus.html
// - inlines every <link rel=stylesheet href="css/..."> and <script src="js/...">
// - downloads JetBrains Mono (latin, latin-ext, greek subsets; 400/500/700/800) once into
//   .fontcache/ and embeds it as base64 @font-face so the bundle works fully offline.
// Usage:  node build.mjs            (add --no-font to skip font embedding)
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = path.dirname(fileURLToPath(import.meta.url));
const OUT_DIR = path.join(ROOT, 'dist');
const OUT = path.join(OUT_DIR, 'argus.html');
const CACHE = path.join(ROOT, '.fontcache');
const noFont = process.argv.includes('--no-font');

const read = (p) => fs.readFileSync(path.join(ROOT, p), 'utf8');
let html = read('index.html');

// ---- inline local stylesheets
html = html.replace(/<link rel="stylesheet" href="([^"]+)">/g, (m, href) => {
  if (/^https?:/.test(href)) return m;
  return `<style>\n${read(href)}\n</style>`;
});

// ---- inline local scripts (escape any closing script tags inside the source)
html = html.replace(/<script src="([^"]+)"><\/script>/g, (m, src) => {
  if (/^https?:/.test(src)) return m;
  const code = read(src).replace(/<\/script/gi, '<\\/script');
  return `<script>/* ${src} */\n${code}\n</script>`;
});

// ---- fonts
async function embedFonts() {
  const cssUrl = 'https://fonts.googleapis.com/css2?family=JetBrains+Mono:wght@400;500;700;800&display=swap';
  fs.mkdirSync(CACHE, { recursive: true });
  const cssCache = path.join(CACHE, 'fonts.css');
  let css;
  if (fs.existsSync(cssCache)) css = fs.readFileSync(cssCache, 'utf8');
  else {
    const r = await fetch(cssUrl, { headers: { 'User-Agent': 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36' } });
    if (!r.ok) throw new Error('font css ' + r.status);
    css = await r.text();
    fs.writeFileSync(cssCache, css);
  }
  // keep only the subsets we need
  const blocks = css.split('/* ').slice(1).map((b) => '/* ' + b).filter((b) => /\/\* (latin|latin-ext|greek) \*\//.test(b));
  // JetBrains Mono is a variable font: Google serves the same file for every weight, so emit one
  // @font-face per file with a weight range instead of repeating the base64 payload per weight.
  let outCss = '';
  const seen = new Set();
  for (const b of blocks) {
    const url = (b.match(/url\((https:[^)]+\.woff2)\)/) || [])[1];
    if (!url || seen.has(url)) continue;
    seen.add(url);
    const file = path.join(CACHE, path.basename(new URL(url).pathname));
    if (!fs.existsSync(file)) {
      const r = await fetch(url);
      if (!r.ok) throw new Error('font ' + r.status + ' ' + url);
      fs.writeFileSync(file, Buffer.from(await r.arrayBuffer()));
    }
    const b64 = fs.readFileSync(file).toString('base64');
    outCss += b.replace(url, `data:font/woff2;base64,${b64}`).replace(/font-weight:\s*\d+;/, 'font-weight: 400 800;') + '\n';
  }
  return outCss;
}

let fontCss = '';
if (!noFont) {
  try { fontCss = await embedFonts(); }
  catch (e) { console.warn('font embedding skipped:', e.message); }
}
if (fontCss) {
  html = html
    .replace(/\s*<link rel="preconnect"[^>]*>/g, '')
    .replace(/<link href="https:\/\/fonts\.googleapis\.com[^>]*>/, `<style>\n${fontCss}</style>`);
}

fs.mkdirSync(OUT_DIR, { recursive: true });
fs.writeFileSync(OUT, html);
const kb = (fs.statSync(OUT).size / 1024).toFixed(0);
console.log(`wrote ${path.relative(ROOT, OUT)} (${kb} KB${fontCss ? ', fonts embedded' : ''})`);
