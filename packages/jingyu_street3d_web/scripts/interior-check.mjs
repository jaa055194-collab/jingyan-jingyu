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
const assets = args.assets === '0' ? '0' : '1';
const reportPath = args.json ? resolve(args.json) : join(outDir, `${prefix}-interior.json`);
const browser = process.env.EDGE ?? 'C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe';
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
mkdirSync(outDir, { recursive: true });

const { startServer } = await import(pathToFileURL(join(pkg, 'scripts', 'serve.mjs')).href);
const { server, url } = await startServer({ port: 0 });
const page = `${url}web/index.html?demo=1&home=1&cell=${cell}&assets=${assets}&quality=high&adaptive=0`;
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
    if (m.method === 'Runtime.consoleAPICalled' && (m.params.type === 'error' || m.params.type === 'warning')) {
      report.consoleErrors.push(`${m.params.type}: ${(m.params.args ?? []).map((a) => a.value ?? a.description ?? '').join(' ').slice(0, 400)}`);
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
    const raw = await evaluate(`(() => { const d = globalThis.__street3d; if (!d) return null; return JSON.stringify({ scene: d.scene(), interior: d.interior ? d.interior() : null, graph: d.interiorGraph ? d.interiorGraph() : null, camera: d.camera ? d.camera() : null, stick: !document.getElementById('stick').hidden }); })()`);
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
  // Real GLB assets stream in after the manifest: wait for the shell/cells (or a procedural fallback).
  for (let i = 0; i < 80; i += 1) {
    s = await state();
    if (!s || (s.graph?.shell?.children ?? 0) > 0 || s.interior?.mode !== 'glb') break;
    await sleep(500);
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

  // 3. walk through the nearest open hinged door, aiming the stick at the door centre (the camera
  // azimuth is read from the page each iteration, so the walk works in any room orientation).
  const stickRect = await evaluate(`(() => { const el = document.getElementById('stick'); if (!el || el.hidden) return null; const r = el.getBoundingClientRect(); return { x: r.left + r.width / 2, y: r.top + r.height / 2 }; })()`);
  let changed = false;
  let direction = null;
  const trace = [];
  const aim = async () => {
    const now = await state();
    const it = now?.interior;
    if (!it || !it.doors || !it.player || !now.camera) return null;
    const target = it.doors.find((d) => d.connects.includes(it.currentCell) && !d.connects.includes('outside'));
    if (!target) return null;
    const cx = target.hinge.x + target.dir.x * target.width / 2;
    const cz = target.hinge.z + target.dir.z * target.width / 2;
    const wx = cx - it.player.x;
    const wz = cz - it.player.z;
    const len = Math.hypot(wx, wz) || 1;
    const az = Math.atan2(now.camera.position[0] - now.camera.target[0], now.camera.position[2] - now.camera.target[2]);
    const cos = Math.cos(az); const sin = Math.sin(az);
    const sx = cos * (wx / len) - sin * (wz / len);
    const sy = sin * (wx / len) + cos * (wz / len);
    return { x: sx, y: sy, door: target.id, distance: len };
  };
  if (stickRect) {
    for (let round = 0; round < 12 && !changed; round += 1) {
      const goal = await aim();
      if (!goal) break;
      if (round === 0) direction = `aim:${goal.door}`;
      await send('Input.dispatchMouseEvent', { type: 'mousePressed', x: stickRect.x, y: stickRect.y, button: 'left', buttons: 1, clickCount: 1 });
      for (let i = 0; i < 4; i += 1) {
        await send('Input.dispatchMouseEvent', { type: 'mouseMoved', x: stickRect.x + goal.x * 56, y: stickRect.y + goal.y * 56, button: 'left', buttons: 1 });
        await sleep(250);
        const now = await state();
        trace.push({ round, door: goal.door, distance: goal.distance, player: now?.interior?.player, cell: now?.interior?.currentCell });
        if (now?.interior && now.interior.currentCell !== cell) { changed = true; break; }
      }
      await send('Input.dispatchMouseEvent', { type: 'mouseReleased', x: stickRect.x + goal.x * 56, y: stickRect.y + goal.y * 56, button: 'left', buttons: 0, clickCount: 1 });
      await sleep(250);
    }
  }
  await sleep(1200);
  s = await state();
  report.steps.push({ step: 'room-change', state: s, changed, direction, trace: trace.slice(-8) });
  await shot('2-room-change');

  // A hinged door counts as opened only when it is open later but was not open on entry (arches are
  // always open and must not satisfy the check).
  const initial = new Set(report.steps[0].state?.interior?.doorsOpen ?? []);
  const doorOpened = report.steps.slice(1).some((st) => (st.state?.interior?.doorsOpen ?? []).some((id) => !initial.has(id)));
  // W1 absolute door-axis evidence: every real GLB leaf starts at 0°, and an opened leaf
  // reaches its manifest openDeg exactly (never bakedY + openDeg). Pure logic tests cannot
  // see the baked GLB rotation, so this browser check is part of the runtime contract.
  const initialLeaves = report.steps[0].state?.graph?.doorLeaves ?? [];
  const initialClosed = initialLeaves.length === 9 && initialLeaves.every((l) => Math.abs(l.angleY) < 1e-4);
  const openedAxis = (report.steps.at(-1)?.state?.graph?.doorLeaves ?? []).filter((l) => Math.abs(l.angleY) > 1e-4);
  const angleMatches = openedAxis.length > 0 && openedAxis.every((l) => Math.abs(l.angleY - (l.openDeg * Math.PI / 180)) < 1e-3);
  const doorAxis = initialClosed && angleMatches;
  report.doorAxis = { initialClosed, angleMatches, initialLeaves, openedAxis };
  report.ok = !!report.steps[0].state?.interior?.manifest && doorOpened && changed && doorAxis;
  report.summary = {
    entered: report.steps[0].state?.scene === 'home' && !!report.steps[0].state?.interior?.manifest,
    doorOpened,
    cellChanged: changed,
    finalCell: s?.interior?.currentCell ?? null,
    doorsOpen: s?.interior?.doorsOpen ?? null,
    doorAxis,
    initialLeaves: initialLeaves.length,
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
