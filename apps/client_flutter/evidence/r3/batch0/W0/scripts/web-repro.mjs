// R3/W0 runtime reproduction for the bundled web interior (no production edits).
// Serves the real package, drives headless Chromium over CDP, and records:
//   * interior asset mode plus the exact console fallback reason;
//   * actual resident actor positions, read in the debugger at main.js:683,
//     next to the unchanged demo host's resident input and the current cell.
// Run twice with different --cell values and identical resident input to show
// that residents follow the current cell centre instead of their own room.
//   node scripts/web-repro.mjs --pkg=<pkg> --out=<dir> --prefix=glb-foyer
//        [--cell=foyer] [--assets=1|0] [--block-shell=1] [--width=540] [--height=1200] [--scale=2]
import { spawn } from 'node:child_process';
import { mkdirSync, writeFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

const args = Object.fromEntries(process.argv.slice(2).map((a) => {
  const [k, ...rest] = a.replace(/^--/, '').split('=');
  return [k, rest.join('=') || '1'];
}));
const pkg = resolve(args.pkg ?? '.');
const outDir = resolve(args.out ?? '.');
const prefix = args.prefix ?? 'run';
const cell = args.cell ?? 'foyer';
const assets = args.assets === '0' ? '0' : '1';
const blockShell = args['block-shell'] === '1';
const width = Number(args.width ?? 540);
const height = Number(args.height ?? 1200);
const scale = Number(args.scale ?? 2);
const browser = process.env.EDGE ?? 'C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe';
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
mkdirSync(outDir, { recursive: true });

const { startServer } = await import(pathToFileURL(join(pkg, 'scripts', 'serve.mjs')).href);
const { server, url } = await startServer({ port: 0 });
const page = `${url}web/index.html?demo=1&home=1&cell=${cell}&assets=${assets}&quality=high&adaptive=0`;
const port = 9700 + Math.floor(Math.random() * 500);
const profile = join(outDir, `edge-profile-${prefix}-${port}`);
const child = spawn(browser, [
  '--headless=new', '--no-first-run', '--no-default-browser-check', '--disable-extensions', '--hide-scrollbars', '--mute-audio',
  `--force-device-scale-factor=${scale}`, '--use-angle=swiftshader', '--enable-unsafe-swiftshader', '--ignore-gpu-blocklist',
  `--user-data-dir=${profile}`, `--window-size=${width},${height}`, `--remote-debugging-port=${port}`, 'about:blank',
], { stdio: 'ignore', windowsHide: true });

const report = {
  page, pkg, cell, assets, blockShell, width, height, deviceScaleFactor: scale,
  console: [], exceptions: [], residents: [], screenshots: [],
};
let ws;
try {
  let wsUrl = null;
  for (let i = 0; i < 80 && !wsUrl; i += 1) {
    try {
      const list = await (await fetch(`http://127.0.0.1:${port}/json/list`)).json();
      wsUrl = list.find((t) => t.type === 'page')?.webSocketDebuggerUrl ?? null;
    } catch { /* starting */ }
    if (!wsUrl) await sleep(500);
  }
  if (!wsUrl) throw new Error('no DevTools target');
  ws = new WebSocket(wsUrl);
  await new Promise((res, rej) => { ws.onopen = res; ws.onerror = rej; });
  let id = 0;
  const pending = new Map();
  const evaluateOnFrame = async (callFrameId, expression) => send('Debugger.evaluateOnCallFrame', { callFrameId, expression, returnByValue: true });
  ws.onmessage = (ev) => {
    const m = JSON.parse(ev.data);
    if (m.id && pending.has(m.id)) { pending.get(m.id)(m); pending.delete(m.id); return; }
    if (m.method === 'Runtime.consoleAPICalled') {
      report.console.push(`${m.params.type}: ${(m.params.args ?? []).map((a) => a.value ?? a.description ?? '').join(' ').slice(0, 500)}`);
    } else if (m.method === 'Runtime.exceptionThrown') {
      report.exceptions.push(String(m.params.exceptionDetails?.exception?.description ?? m.params.exceptionDetails?.text ?? '').slice(0, 600));
    } else if (m.method === 'Debugger.paused') {
      const frame = m.params.callFrames?.[0];
      const expression = `JSON.stringify({ id: resident.residentId, input: { x: resident.x, z: resident.z }, currentCell: room ? room.id : null, cellBounds: room ? { minX: room.minX, maxX: room.maxX, minZ: room.minZ, maxZ: room.maxZ } : null, actual: { x: actor.group.position.x, z: actor.group.position.z }, motion: position.motion })`;
      evaluateOnFrame(frame.callFrameId, expression).then((r) => {
        const value = r.result?.result?.value;
        if (typeof value === 'string') report.residents.push(JSON.parse(value));
        else report.residents.push({ captureError: JSON.stringify(r).slice(0, 500) });
        return send('Debugger.resume');
      }).catch((e) => { report.residents.push({ captureError: String(e) }); });
    }
  };
  const send = (method, params = {}) => new Promise((res) => {
    id += 1;
    pending.set(id, res);
    ws.send(JSON.stringify({ id, method, params }));
  });
  const evaluate = async (expression) => {
    const r = await send('Runtime.evaluate', { expression, returnByValue: true, awaitPromise: true });
    if (r.result?.exceptionDetails) return null;
    return r.result?.result?.value;
  };
  const state = async () => {
    const raw = await evaluate(`(() => { const d = globalThis.__street3d; if (!d) return null; return JSON.stringify({ scene: d.scene(), interior: d.interior ? d.interior() : null, graph: d.interiorGraph ? d.interiorGraph() : null }); })()`);
    return typeof raw === 'string' ? JSON.parse(raw) : null;
  };
  const shot = async (name) => {
    const r = await send('Page.captureScreenshot', { format: 'png' });
    const file = `${prefix}-${name}.png`;
    writeFileSync(join(outDir, file), Buffer.from(r.result.data, 'base64'));
    report.screenshots.push(file);
  };
  await send('Page.enable');
  await send('Runtime.enable');
  await send('Debugger.enable');
  await send('Debugger.setBreakpointByUrl', { urlRegex: 'web/src/main\\.js$', lineNumber: 682, columnNumber: 4 });
  if (blockShell) {
    await send('Network.enable');
    await send('Network.setBlockedURLs', { urls: ['*assets/interior/cells/shell.glb*'] });
  }
  if (args['block-manifest'] === '1') {
    await send('Network.enable');
    await send('Network.setBlockedURLs', { urls: ['*assets/interior/manifest.json*'] });
  }
  await send('Emulation.setDeviceMetricsOverride', { width, height, deviceScaleFactor: scale, mobile: false });
  await send('Page.navigate', { url: page });

  let s = null;
  for (let i = 0; i < 120; i += 1) {
    s = await state();
    if (s?.scene === 'home' && s.interior?.manifest && s.interior.currentCell === cell) break;
    await sleep(250);
  }
  for (let i = 0; i < 120; i += 1) {
    s = await state();
    if (!s || (s.graph?.shell?.children ?? 0) > 0 || s.interior?.mode !== 'glb') break;
    await sleep(500);
  }
  await sleep(2500);
  s = await state();
  report.final = s;
  report.assetMode = s?.interior?.mode ?? null;
  report.fallbackReasons = report.console.filter((line) => line.includes('falling back'));
  report.manifestLoaded = s?.interior?.manifest ?? null;
  await shot('interior');
  await sleep(1000);
  await shot('interior-settled');
  // Orbit the follow camera (user drag) and capture each view, so the resident
  // placement can be seen from more than one side.
  const orbit = Number(args.orbit ?? 0);
  for (let i = 1; i <= orbit; i += 1) {
    const cx = width / 2;
    const cy = height * 0.45;
    // Left drag pans; the right button rotates the orbit camera.
    await send('Input.dispatchMouseEvent', { type: 'mousePressed', x: cx, y: cy, button: 'right', buttons: 2, clickCount: 1 });
    for (let k = 1; k <= 6; k += 1) {
      await send('Input.dispatchMouseEvent', { type: 'mouseMoved', x: cx - k * 30, y: cy, button: 'right', buttons: 2 });
      await sleep(60);
    }
    await send('Input.dispatchMouseEvent', { type: 'mouseReleased', x: cx - 180, y: cy, button: 'right', buttons: 0, clickCount: 1 });
    await sleep(1200);
    await shot(`orbit-${i}`);
  }
  report.ok = !!s?.interior?.manifest && report.residents.length > 0;
  if (args['block-manifest'] === '1') report.ok = !!s && report.residents.length > 0;
} catch (e) {
  report.error = String((e && e.stack) || e);
} finally {
  try { ws?.close(); } catch { /* closed */ }
  child.kill();
  server.closeAllConnections?.();
  server.close();
}
writeFileSync(join(outDir, `${prefix}.json`), JSON.stringify(report, null, 2));
console.log(JSON.stringify({ ok: report.ok, assetMode: report.assetMode, fallbackReasons: report.fallbackReasons, residents: report.residents, error: report.error }, null, 2));
process.exitCode = report.ok ? 0 : 1;
