// Headless VRM check: serves this package, opens web/index.html?demo=1 in headless Edge through the
// DevTools protocol, waits for the page's VRM state, records console errors, and optionally saves
// screenshots. Used for the "world-live2d-vrm" evidence and usable as a local regression check.
//   node scripts/vrm-check.mjs [--query="&focus=demo-home-1"] [--out=shot.png] [--walk=1]
//        [--width=540] [--height=1200] [--scale=2] [--settleMs=2500] [--allowFallback=1]
// Exit code 0 only when the page rendered a canvas and VRM is ready with at least one VRM resident
// (unless --allowFallback=1, which accepts a reported fallback/disabled state).
import { spawn } from 'node:child_process';
import { mkdirSync, writeFileSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { startServer } from './serve.mjs';

const args = Object.fromEntries(process.argv.slice(2).map((a) => {
  const [k, ...rest] = a.replace(/^--/, '').split('=');
  return [k, rest.join('=') || '1'];
}));
const width = Number(args.width ?? 540);
const height = Number(args.height ?? 1200);
const scale = Number(args.scale ?? 2);
const query = args.query ?? '';
const settleMs = Number(args.settleMs ?? 2500);
const walk = args.walk === '1';
const allowFallback = args.allowFallback === '1';
const out = args.out ? resolve(args.out) : null;
const reportPath = args.json ? resolve(args.json) : null;
const browser = process.env.EDGE ?? 'C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe';
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

const { server, url } = await startServer({ port: 0 });
const page = `${url}web/index.html?demo=1${query}`;
const port = 9300 + Math.floor(Math.random() * 600);
const profile = resolve(dirname(reportPath ?? out ?? './vrm-check.log'), `edge-profile-vrm-${port}`);
mkdirSync(profile, { recursive: true });
const child = spawn(browser, [
  '--headless=new', '--no-first-run', '--no-default-browser-check', '--disable-extensions', '--hide-scrollbars', '--mute-audio',
  `--force-device-scale-factor=${scale}`, '--use-angle=swiftshader', '--enable-unsafe-swiftshader', '--ignore-gpu-blocklist',
  `--user-data-dir=${profile}`, `--window-size=${width},${height}`, `--remote-debugging-port=${port}`, 'about:blank',
], { stdio: 'ignore', windowsHide: true });

const report = { page, width, height, deviceScaleFactor: scale, ok: false, consoleErrors: [], exceptions: [], logEntries: [], state: null };
let ws;
try {
  let wsUrl = null;
  for (let i = 0; i < 80 && !wsUrl; i += 1) {
    try {
      const list = await (await fetch(`http://127.0.0.1:${port}/json/list`)).json();
      wsUrl = list.find((t) => t.type === 'page')?.webSocketDebuggerUrl ?? null;
    } catch { /* browser still starting */ }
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
    if (m.method === 'Runtime.consoleAPICalled' && (m.params.type === 'error' || m.params.type === 'warning')) {
      report.consoleErrors.push({ type: m.params.type, text: (m.params.args ?? []).map((a) => a.value ?? a.description ?? '').join(' ').slice(0, 500) });
    } else if (m.method === 'Runtime.exceptionThrown') {
      report.exceptions.push(String(m.params.exceptionDetails?.exception?.description ?? m.params.exceptionDetails?.text ?? '').slice(0, 800));
    } else if (m.method === 'Log.entryAdded' && (m.params.entry.level === 'error' || m.params.entry.level === 'warning')) {
      report.logEntries.push(String(m.params.entry.text ?? '').slice(0, 500));
    }
  };
  const send = (method, params = {}) => new Promise((res) => {
    id += 1;
    pending.set(id, res);
    ws.send(JSON.stringify({ id, method, params }));
  });
  const evaluate = async (expression) => {
    const r = await send('Runtime.evaluate', { expression, returnByValue: true, awaitPromise: true });
    if (r.result?.exceptionDetails) return { __error: String(r.result.exceptionDetails.text ?? 'evaluate failed') };
    return r.result?.result?.value;
  };
  const shot = async (suffix) => {
    if (!out) return;
    const r = await send('Page.captureScreenshot', { format: 'png' });
    const target = suffix ? out.replace(/\.png$/i, `-${suffix}.png`) : out;
    writeFileSync(target, Buffer.from(r.result.data, 'base64'));
    report.screenshot = target;
  };

  await send('Page.enable');
  await send('Runtime.enable');
  await send('Log.enable');
  await send('Emulation.setDeviceMetricsOverride', { width, height, deviceScaleFactor: scale, mobile: false });
  await send('Page.navigate', { url: page });

  // Wait for the page to boot, then for VRM to leave the loading state (or time out).
  let booted = false;
  let vrmState = null;
  for (let i = 0; i < 120; i += 1) {
    const probe = await evaluate(`(() => {
      const d = globalThis.__street3d;
      const canvas = document.querySelector('#stage canvas');
      const notice = document.getElementById('notice');
      return JSON.stringify({
        canvas: !!canvas && canvas.width > 0,
        notice: notice && !notice.hidden ? notice.textContent : '',
        vrm: d ? d.vrm() : null,
      });
    })()`);
    if (typeof probe === 'string') {
      const p = JSON.parse(probe);
      booted = p.canvas && !p.notice;
      vrmState = p.vrm;
      if (booted && vrmState && vrmState.state !== 'loading') break;
    }
    await sleep(250);
  }
  await sleep(settleMs);
  const state = await evaluate(`(() => {
    const d = globalThis.__street3d;
    return JSON.stringify(d ? {
      protocol: d.protocol,
      scene: d.scene(),
      vrm: d.vrm(),
      actors: d.actors(),
      counts: d.counts(),
      camera: d.camera ? d.camera() : null,
      canvas: (() => { const c = document.querySelector('#stage canvas'); return c ? { width: c.width, height: c.height } : null; })(),
      pixelRatio: window.devicePixelRatio,
      notice: (() => { const n = document.getElementById('notice'); return n && !n.hidden ? n.textContent : ''; })(),
    } : null);
  })()`);
  report.state = typeof state === 'string' ? JSON.parse(state) : state;
  await shot('');
  if (walk) {
    const rect = await evaluate(`(() => { const el = document.getElementById('stick'); if (!el || el.hidden) return null; const r = el.getBoundingClientRect(); return { x: r.left + r.width / 2, y: r.top + r.height / 2 }; })()`);
    if (rect) {
      await send('Input.dispatchMouseEvent', { type: 'mousePressed', x: rect.x, y: rect.y, button: 'left', buttons: 1, clickCount: 1 });
      for (let i = 1; i <= 12; i += 1) {
        await send('Input.dispatchMouseEvent', { type: 'mouseMoved', x: rect.x, y: rect.y - i * 4, button: 'left', buttons: 1 });
        await sleep(250);
      }
      await shot('walking');
      await send('Input.dispatchMouseEvent', { type: 'mouseReleased', x: rect.x, y: rect.y - 48, button: 'left', buttons: 0, clickCount: 1 });
      await sleep(1200);
      await shot('stopped');
    } else {
      report.walk = 'no joystick';
    }
  }
  const vrm = report.state?.vrm;
  const vrmActors = (report.state?.actors ?? []).filter((a) => a.visual === 'vrm');
  report.ok = !!report.state?.canvas && (allowFallback || (vrm?.state === 'ready' && vrmActors.length > 0));
  report.summary = {
    vrmState: vrm?.state ?? null,
    source: vrm?.source ?? null,
    vrmActors: vrmActors.length,
    chibiActors: (report.state?.actors ?? []).filter((a) => a.visual !== 'vrm').length,
    counts: report.state?.counts ?? null,
    consoleErrors: report.consoleErrors.length,
    exceptions: report.exceptions.length,
  };
} catch (e) {
  report.error = String((e && e.stack) || e);
} finally {
  try { ws?.close(); } catch { /* already closed */ }
  child.kill();
  server.closeAllConnections?.();
  server.close();
}
const json = JSON.stringify(report, null, 2);
if (reportPath) writeFileSync(reportPath, json);
console.log(json);
process.exitCode = report.ok ? 0 : 1;