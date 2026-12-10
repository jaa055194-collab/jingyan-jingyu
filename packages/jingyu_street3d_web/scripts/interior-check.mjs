// Headless interior/door check: serves a package, opens the demo home interior, opens a door with
// the interact button, walks the player through the doorway with the stick and records the cell
// change. Screenshots are saved at each step; a JSON report is written.
//   node scripts/interior-check.mjs [--pkg=<package dir>] [--out=<dir>] [--prefix=after]
//        [--cell=ldk] [--width=540] [--height=1200] [--scale=2] [--json=<report.json>]
// Exit code 0 only when the page entered the interior, opened a door and changed cell (a baseline
// package without the interior simply fails the check but still writes its screenshot).
import { spawn } from 'node:child_process';
import { mkdirSync, writeFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

const args = Object.fromEntries(process.argv.slice(2).map((a) => {
  const [k, ...rest] = a.replace(/^--/, '').split('=');
  return [k, rest.join('=') || '1'];
}));
const pkg = resolve(args.pkg ?? '.');
const outDir = resolve(args.out ?? '.');
const prefix = args.prefix ?? 'after';
const width = Number(args.width ?? 540);
const height = Number(args.height ?? 1200);
const scale = Number(args.scale ?? 2);
const cell = args.cell ?? 'ldk';
const reportPath = args.json ? resolve(args.json) : join(outDir, `${prefix}-interior.json`);
const browser = process.env.EDGE ?? 'C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe';
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
mkdirSync(outDir, { recursive: true });

const { startServer } = await import(pathToFileURL(join(pkg, 'scripts', 'serve.mjs')).href);
const { server, url } = await startServer({ port: 0 });
const page = `${url}web/index.html?demo=1&home=1&cell=${cell}&quality=high&adaptive=0`;
const port = 9300 + Math.floor(Math.random() * 600);
const profile = join(outDir, `edge-profile-${prefix}-interior-${port}`);
const child = spawn(browser, [
  '--headless=new', '--no-first-run', '--no-default-browser-check', '--disable-extensions', '--hide-scrollbars', '--mute-audio',
  `--force-device-scale-factor=${scale}`, '--use-angle=swiftshader', '--enable-unsafe-swiftshader', '--ignore-gpu-blocklist',
  `--user-data-dir=${profile}`, `--window-size=${width},${height}`, `--remote-debugging-port=${port}`, 'about:blank',
], { stdio: 'ignore', windowsHide: true });

const report = { page, pkg, width, height, deviceScaleFactor: scale, ok: false, steps: [], consoleErrors: [], exceptions: [] };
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
  ws.onmessage = (ev) => {
    const m = JSON.parse(ev.data);
    if (m.id && pending.has(m.id)) { pending.get(m.id)(m); pending.delete(m.id); return; }
    if (m.method === 'Runtime.consoleAPICalled' && m.params.type === 'error') {
      report.consoleErrors.push((m.params.args ?? []).map((a) => a.value ?? a.description ?? '').join(' ').slice(0, 400));
    } else if (m.method === 'Runtime.exceptionThrown') {
      report.exceptions.push(String(m.params.exceptionDetails?.exception?.description ?? m.params.exceptionDetails?.text ?? '').slice(0, 600));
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
    const raw = await evaluate(`(() => { const d = globalThis.__street3d; if (!d) return null; return JSON.stringify({ scene: d.scene(), interior: d.interior ? d.interior() : null, stick: !document.getElementById('stick').hidden }); })()`);
    return typeof raw === 'string' ? JSON.parse(raw) : null;
  };
  const shot = async (name) => {
    const r = await send('Page.captureScreenshot', { format: 'png' });
    writeFileSync(join(outDir, `${prefix}-interior-${name}.png`), Buffer.from(r.result.data, 'base64'));
  };
  await send('Page.enable');
  await send('Runtime.enable');
  await send('Emulation.setDeviceMetricsOverride', { width, height, deviceScaleFactor: scale, mobile: false });
  await send('Page.navigate', { url: page });

  // 1. entered interior
  let s = null;
  for (let i = 0; i < 80; i += 1) {
    s = await state();
    if (s?.scene === 'home' && s.interior?.manifest && s.interior.currentCell === cell) break;
    await sleep(250);
  }
  report.steps.push({ step: 'entered', state: s });
  await sleep(1500);
  await shot('0-entered');

  // 2. open the nearest hinged door with the interact button
  const interact = await evaluate(`(() => { const el = document.getElementById('interact'); if (!el || el.hidden) return null; const r = el.getBoundingClientRect(); return { x: r.left + r.width / 2, y: r.top + r.height / 2 }; })()`);
  if (interact) {
    await send('Input.dispatchMouseEvent', { type: 'mousePressed', x: interact.x, y: interact.y, button: 'left', buttons: 1, clickCount: 1 });
    await send('Input.dispatchMouseEvent', { type: 'mouseReleased', x: interact.x, y: interact.y, button: 'left', buttons: 0, clickCount: 1 });
  }
  await sleep(1500);
  s = await state();
  report.steps.push({ step: 'door-open', state: s, interacted: !!interact });
  await shot('1-door-open');

  // 3. walk through the doorway (toward the camera = -Z in the interior view) until the cell changes
  const stickRect = await evaluate(`(() => { const el = document.getElementById('stick'); if (!el || el.hidden) return null; const r = el.getBoundingClientRect(); return { x: r.left + r.width / 2, y: r.top + r.height / 2 }; })()`);
  let changed = false;
  if (stickRect) {
    await send('Input.dispatchMouseEvent', { type: 'mousePressed', x: stickRect.x, y: stickRect.y, button: 'left', buttons: 1, clickCount: 1 });
    for (let i = 1; i <= 60; i += 1) {
      await send('Input.dispatchMouseEvent', { type: 'mouseMoved', x: stickRect.x, y: stickRect.y + Math.min(48, i * 3), button: 'left', buttons: 1 });
      await sleep(250);
      s = await state();
      if (s?.interior && s.interior.currentCell !== cell) { changed = true; break; }
    }
    await send('Input.dispatchMouseEvent', { type: 'mouseReleased', x: stickRect.x, y: stickRect.y + 48, button: 'left', buttons: 0, clickCount: 1 });
  }
  await sleep(1200);
  s = await state();
  report.steps.push({ step: 'room-change', state: s, changed });
  await shot('2-room-change');

  const doorOpened = report.steps.some((st) => (st.state?.interior?.doorsOpen ?? []).length > 0);
  report.ok = !!report.steps[0].state?.interior?.manifest && doorOpened && changed;
  report.summary = {
    entered: report.steps[0].state?.scene === 'home' && !!report.steps[0].state?.interior?.manifest,
    doorOpened,
    cellChanged: changed,
    finalCell: s?.interior?.currentCell ?? null,
    doorsOpen: s?.interior?.doorsOpen ?? null,
    consoleErrors: report.consoleErrors.length,
    exceptions: report.exceptions.length,
  };
} catch (e) {
  report.error = String((e && e.stack) || e);
} finally {
  try { ws?.close(); } catch { /* closed */ }
  child.kill();
  server.closeAllConnections?.();
  server.close();
}
writeFileSync(reportPath, JSON.stringify(report, null, 2));
console.log(JSON.stringify(report.summary ?? report.error ?? report, null, 2));
process.exitCode = report.ok ? 0 : 1;
