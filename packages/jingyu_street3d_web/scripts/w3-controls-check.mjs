// Headless R3/W3 controls check: same scenario, viewport and theme for a baseline package and the
// changed package. It enters the demo interior, walks the stick toward the room centre (camera
// follow), blurs the page while the stick is held (input must clear), opens the nearest hinged
// door and walks through it (room switch clears input and reframes the follow camera).
//   node scripts/w3-controls-check.mjs --pkg=. --out=<dir> --prefix=after [--cell=ldk]
//        [--width=540] [--height=1200] [--scale=2] [--json=<report.json>] [--requireControls=1]
//        [--profile=<warmed scratch profile outside the evidence folder>] [--w3=1]
// The page is only required to enter the interior and answer every probe; the new diagnostics
// (`player`, `input`, `hint`, `doors`) are optional so the same script runs against the baseline.
// Pass --requireControls=1 for the changed package: the exit status then also requires follow,
// blur input clearing, a newly opened door and a room change.
import { spawn, spawnSync } from 'node:child_process';
import { mkdirSync, rmSync, writeFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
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
const reportPath = args.json ? resolve(args.json) : join(outDir, `${prefix}-controls.json`);
// The baseline package has no controls diagnostics; the changed package must pass all of them.
const requireControls = args.requireControls === '1';
const browser = process.env.EDGE ?? 'C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe';
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
mkdirSync(outDir, { recursive: true });

const { startServer } = await import(pathToFileURL(join(pkg, 'scripts', 'serve.mjs')).href);
const { server, url } = await startServer({ port: 0 });
const page = `${url}web/index.html?demo=1&home=1&cell=${cell}&assets=1&quality=high&adaptive=0${args.w3 === '1' ? '&w3=1' : ''}`;
const port = 9300 + Math.floor(Math.random() * 600);
// By default the profile lives beside the report while the browser runs and is removed in
// `finally`. `--profile=<dir>` reuses a warmed scratch profile (outside the evidence folder) and
// leaves it for the next sequential capture, which avoids Edge's first-run sync tab.
const profile = args.profile ? resolve(args.profile) : join(outDir, `edge-profile-${prefix}-controls-${port}`);
const removeProfile = !args.profile;
const child = spawn(browser, [
  '--headless=new', '--no-first-run', '--no-default-browser-check', '--disable-extensions', '--hide-scrollbars', '--mute-audio',
  `--force-device-scale-factor=${scale}`, '--use-angle=swiftshader', '--enable-unsafe-swiftshader', '--ignore-gpu-blocklist',
  `--user-data-dir=${profile}`, `--window-size=${width},${height}`, `--remote-debugging-port=${port}`, page,
], { stdio: 'ignore', windowsHide: true });

const report = { page, pkg, width, height, deviceScaleFactor: scale, steps: [], consoleErrors: [], exceptions: [] };
let ws;
try {
  let wsUrl = null;
  for (let i = 0; i < 80 && !wsUrl; i += 1) {
    try {
      const list = await (await fetch(`http://127.0.0.1:${port}/json/list`)).json();
      const pages = list.filter((t) => t.type === 'page');
      // The browser is launched directly on this server's exact page URL. Never attach to a
      // first-run sync tab or a restored tab from another server port.
      const target = pages.find((t) => t.url === page) ?? null;
      wsUrl = target?.webSocketDebuggerUrl ?? null;
    } catch { /* starting */ }
    if (!wsUrl) await sleep(500);
  }
  if (!wsUrl) throw new Error('no DevTools target');
  let id = 0;
  const pending = new Map();
  const onMessage = (ev) => {
    const m = JSON.parse(ev.data);
    if (m.id && pending.has(m.id)) { pending.get(m.id)(m); pending.delete(m.id); return; }
    if (m.method === 'Runtime.consoleAPICalled' && (m.params.type === 'error' || m.params.type === 'warning')) {
      report.consoleErrors.push(`${m.params.type}: ${(m.params.args ?? []).map((a) => a.value ?? a.description ?? '').join(' ').slice(0, 400)}`);
    } else if (m.method === 'Runtime.exceptionThrown') {
      report.exceptions.push(String(m.params.exceptionDetails?.exception?.description ?? m.params.exceptionDetails?.text ?? '').slice(0, 600));
    }
  };
  const connect = async (targetUrl) => {
    ws = new WebSocket(targetUrl);
    await new Promise((res, rej) => { ws.onopen = res; ws.onerror = rej; });
    ws.onmessage = onMessage;
  };
  await connect(wsUrl);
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
    const raw = await evaluate(`(() => { const d = globalThis.__street3d; if (!d) return null; const pick = (f) => { try { return f ? f() : null; } catch { return null; } };
      return JSON.stringify({ scene: pick(d.scene), interior: pick(d.interior), graph: pick(d.interiorGraph), camera: pick(d.camera),
        player: pick(d.player), input: pick(d.input), hint: pick(d.hint), doors: pick(d.doors), selected: pick(d.selected) }); })()`);
    return typeof raw === 'string' ? JSON.parse(raw) : null;
  };
  const shot = async (name) => {
    const r = await send('Page.captureScreenshot', { format: 'png' });
    writeFileSync(join(outDir, `${prefix}-controls-${name}.png`), Buffer.from(r.result.data, 'base64'));
  };
  const center = async (elementId) => evaluate(`(() => { const el = document.getElementById('${elementId}'); if (!el || el.hidden) return null; const r = el.getBoundingClientRect(); return { x: r.left + r.width / 2, y: r.top + r.height / 2 }; })()`);
  const press = (p) => send('Input.dispatchMouseEvent', { type: 'mousePressed', x: p.x, y: p.y, button: 'left', buttons: 1, clickCount: 1 });
  const move = (p) => send('Input.dispatchMouseEvent', { type: 'mouseMoved', x: p.x, y: p.y, button: 'left', buttons: 1 });
  const release = (p) => send('Input.dispatchMouseEvent', { type: 'mouseReleased', x: p.x, y: p.y, button: 'left', buttons: 0, clickCount: 1 });
  const manifest = async () => {
    const raw = await evaluate(`fetch('/web/assets/interior/manifest.json').then((r) => r.text())`);
    return typeof raw === 'string' ? JSON.parse(raw) : null;
  };
  // Screen-space stick offset that walks from the player toward a world point.
  const aimAt = (s, wx, wz) => {
    const player = s?.interior?.player;
    if (!player || !s.camera?.position || !s.camera?.target) return null;
    const dx = wx - player.x;
    const dz = wz - player.z;
    const len = Math.hypot(dx, dz) || 1;
    const az = Math.atan2(s.camera.position[0] - s.camera.target[0], s.camera.position[2] - s.camera.target[2]);
    const cos = Math.cos(az);
    const sin = Math.sin(az);
    return { x: cos * (dx / len) - sin * (dz / len), y: sin * (dx / len) + cos * (dz / len) };
  };

  await send('Page.enable');
  await send('Runtime.enable');
  await send('Emulation.setDeviceMetricsOverride', { width, height, deviceScaleFactor: scale, mobile: false });
  // The browser was launched directly on the page so attachment can be exact. Reload once after
  // DevTools is enabled so startup exceptions and console errors are observed by this run too.
  await send('Page.reload', { ignoreCache: true });

  let s = null;
  for (let i = 0; i < 120; i += 1) {
    s = await state();
    const loaded = (s?.graph?.cells ?? []).filter((c) => c.box && !c.box.empty).length;
    if (s?.scene === 'home' && s.interior?.manifest && s.interior.currentCell === cell
      && (s.graph?.shell?.children ?? 0) > 0 && loaded >= (s.interior.cells ?? []).length) break;
    await sleep(500);
  }
  await sleep(3000);
  s = await state();
  report.steps.push({ step: 'entered', state: s });
  await shot('0-entered');
  console.error('[w3-controls] entered');

  const data = await manifest();
  const stick = await center('stick');

  // 1. Open the nearest hinged door from the spawn point, unless the host already restored it
  // open on entry (v1.7 evidence mode).
  const interact = await center('interact');
  const restoredOpen = (s?.doors ?? []).some((door) => door.id === 'ldk_corridor' && door.revision === 3 && door.target === 1);
  if (interact && !restoredOpen) {
    await press(interact);
    await release(interact);
  }
  await sleep(1500);
  s = await state();
  report.steps.push({ step: 'door-open', state: s, interacted: !!interact });
  await shot('1-door-open');
  console.error('[w3-controls] door-open');

  // 2. Walk through that doorway; the room switch must clear held input and reframe the camera.
  let changed = false;
  const trace = [];
  if (stick) {
    for (let round = 0; round < 12 && !changed; round += 1) {
      const now = await state();
      const it = now?.interior;
      const target = it?.doors?.find((d) => d.connects.includes(it.currentCell) && !d.connects.includes('outside'));
      if (!it || !target || !it.player) break;
      const goal = aimAt(now, target.hinge.x + target.dir.x * target.width / 2, target.hinge.z + target.dir.z * target.width / 2);
      if (!goal) break;
      await press(stick);
      for (let i = 0; i < 4; i += 1) {
        await move({ x: stick.x + goal.x * 56, y: stick.y + goal.y * 56 });
        await sleep(250);
        const walked = await state();
        trace.push({ round, door: target.id, player: walked?.interior?.player, cell: walked?.interior?.currentCell });
        if (walked?.interior && walked.interior.currentCell !== cell) { changed = true; break; }
      }
      await release({ x: stick.x + goal.x * 56, y: stick.y + goal.y * 56 });
      await sleep(300);
    }
  }
  await sleep(1200);
  s = await state();
  report.steps.push({ step: 'room-change', state: s, changed, trace: trace.slice(-8) });
  await shot('2-room-change');
  console.error('[w3-controls] room-change');

  // 3. Follow the player in the new room, then lose focus while the stick is still held.
  const finalCell = s?.interior?.currentCell;
  const room = data?.rooms?.find((r) => r.id === finalCell);
  if (stick && room && s?.interior?.player) {
    const goal = aimAt(s, (room.minX + room.maxX) / 2, (room.minZ + room.maxZ) / 2);
    if (goal) {
      await press(stick);
      for (let i = 0; i < 8; i += 1) {
        await move({ x: stick.x + goal.x * 56, y: stick.y + goal.y * 56 });
        await sleep(250);
      }
      const followed = await state();
      report.steps.push({ step: 'follow', state: followed });
      await shot('3-follow');
      console.error('[w3-controls] follow');
      await evaluate(`window.dispatchEvent(new Event('blur'))`);
      await sleep(500);
      const blurred = await state();
      report.steps.push({ step: 'blur', state: blurred });
      await shot('4-input-cleared');
      console.error('[w3-controls] blur');
      await release({ x: stick.x + goal.x * 56, y: stick.y + goal.y * 56 });
      await sleep(400);
    }
  }

  const entered = report.steps[0].state?.scene === 'home' && !!report.steps[0].state?.interior?.manifest;
  const before = report.steps.find((st) => st.step === 'blur')?.state;
  report.summary = {
    entered,
    followed: !!report.steps.find((st) => st.step === 'follow')?.state?.camera?.follow,
    hint: report.steps.find((st) => st.step === 'door-open')?.state?.hint ?? null,
    blurStickCleared: before?.player?.stick ? before.player.stick.active !== true : null,
    blurPointerCleared: before?.input ? before.input.activePointerId == null : null,
    doorRestored: (report.steps[0].state?.doors ?? []).some((door) => door.id === 'ldk_corridor' && door.revision === 3 && door.target === 1),
    doorOpened: (() => {
      const initial = new Set(report.steps[0].state?.interior?.doorsOpen ?? []);
      return report.steps.slice(1).some((st) => (st.state?.interior?.doorsOpen ?? []).some((id) => !initial.has(id)));
    })(),
    cellChanged: changed,
    finalCell: s?.interior?.currentCell ?? null,
    consoleErrors: report.consoleErrors.length,
    exceptions: report.exceptions.length,
  };
  const controlsOk = report.summary.followed === true
    && report.summary.blurStickCleared === true
    && report.summary.blurPointerCleared === true
    && report.summary.doorOpened === true
    && report.summary.cellChanged === true;
  report.controlsOk = controlsOk;
  report.ok = entered && report.consoleErrors.length === 0 && report.exceptions.length === 0
    && (!requireControls || controlsOk);
} catch (e) {
  report.error = String((e && e.stack) || e);
} finally {
  try { ws?.close(); } catch { /* closed */ }
  child.kill();
  try { spawnSync('taskkill', ['/PID', String(child.pid), '/T', '/F'], { stdio: 'ignore' }); } catch { /* already gone */ }
  await sleep(500);
  if (removeProfile) {
    try { rmSync(profile, { recursive: true, force: true }); } catch { /* best effort */ }
  }
  server.closeAllConnections?.();
  server.close();
}
writeFileSync(reportPath, JSON.stringify(report, null, 2));
console.log(JSON.stringify(report.summary ?? report.error ?? report, null, 2));
process.exitCode = report.ok ? 0 : 1;
