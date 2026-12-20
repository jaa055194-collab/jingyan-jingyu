// Headless R3/W5 fixed-action evidence driver. Runs the same page/scenario/viewport/theme
// against a baseline package (87142df4) and the changed package:
//   node scripts/w5-actions-check.mjs --pkg=. --out=<dir> --prefix=after [--requireInteractions=1]
//        [--width=540] [--height=1200] [--scale=2] [--profile=<warmed scratch profile>]
// The baseline has no W5 objects/actions; it only captures the same annotated scene frames and
// explicitly reports baselineUnsupported. It never claims the baseline performed an interaction.
// The changed package is driven through real taps on the projected objects and the #interact
// button, plus the synthetic W5 host controls (teleport / reload / restart) for recovery steps.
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
const requireInteractions = args.requireInteractions === '1';
const visitor = args.visitor === '1';
const reportPath = args.json ? resolve(args.json) : join(outDir, `${prefix}-w5-actions.json`);
const browser = process.env.EDGE ?? 'C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe';
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
mkdirSync(outDir, { recursive: true });

const { startServer } = await import(pathToFileURL(join(pkg, 'scripts', 'serve.mjs')).href);
const { server, url } = await startServer({ port: 0 });
const page = `${url}web/index.html?demo=1&home=1&cell=ldk&assets=1&quality=high&adaptive=0&theme=light&w5=1${visitor ? '&visitor=1' : ''}`;
const port = 9500 + Math.floor(Math.random() * 400);
const profile = args.profile ? resolve(args.profile) : join(outDir, `edge-profile-${prefix}-w5-${port}`);
const removeProfile = !args.profile;
const child = spawn(browser, [
  '--headless=new', '--no-first-run', '--no-default-browser-check', '--disable-extensions', '--hide-scrollbars', '--mute-audio',
  `--force-device-scale-factor=${scale}`, '--use-angle=swiftshader', '--enable-unsafe-swiftshader', '--ignore-gpu-blocklist',
  `--user-data-dir=${profile}`, `--window-size=${width},${height}`, `--remote-debugging-port=${port}`, page,
], { stdio: 'ignore', windowsHide: true });

const report = {
  page, pkg, width, height, deviceScaleFactor: scale, theme: 'light', quality: 'high', adaptive: false,
  scenario: 'demo=1&home=1&cell=ldk&assets=1&w5=1 synthetic W5 host', steps: [], consoleErrors: [], exceptions: [],
};
let ws;
try {
  let wsUrl = null;
  for (let i = 0; i < 100 && !wsUrl; i += 1) {
    try {
      const list = await (await fetch(`http://127.0.0.1:${port}/json/list`)).json();
      const pages = list.filter((t) => t.type === 'page');
      wsUrl = pages.find((t) => t.url === page)?.webSocketDebuggerUrl ?? null;
    } catch { /* starting */ }
    if (!wsUrl) await sleep(400);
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
  ws = new WebSocket(wsUrl);
  await new Promise((res, rej) => { ws.onopen = res; ws.onerror = rej; });
  ws.onmessage = onMessage;
  const send = (method, params = {}) => new Promise((res) => {
    id += 1;
    pending.set(id, res);
    ws.send(JSON.stringify({ id, method, params }));
  });
  const evaluate = async (expression) => {
    const r = await send('Runtime.evaluate', { expression, returnByValue: true, awaitPromise: true });
    if (r.result?.exceptionDetails) throw new Error(`evaluate failed: ${r.result.exceptionDetails.text ?? 'exception'}`);
    return r.result?.result?.value;
  };
  const state = async () => {
    const raw = await evaluate(`(() => { const d = globalThis.__street3d; if (!d) return null;
      const pick = (f) => { try { return typeof f === 'function' ? f() : null; } catch { return null; } };
      const g = pick(d.interiorGraph);
      return JSON.stringify({
        protocol: d.protocol, scene: pick(d.scene), interior: pick(d.interior),
        graph: g ? { mode: g.mode, shell: g.shell?.children ?? 0, cells: (g.cells ?? []).map((c) => ({ id: c.id, empty: !!c.box?.empty })), objects: g.objects ?? null } : null,
        camera: pick(d.camera), player: pick(d.player), hint: pick(d.hint), selected: pick(d.selected),
        objects: typeof d.objects === 'function' ? d.objects() : null,
        actions: typeof d.actions === 'function' ? d.actions() : null,
        safePoint: typeof d.safePoint === 'function' ? d.safePoint() : null,
        interaction: typeof d.interaction === 'function' ? d.interaction() : null,
      }); })()`);
    return typeof raw === 'string' ? JSON.parse(raw) : null;
  };
  const shot = async (name) => {
    const r = await send('Page.captureScreenshot', { format: 'png' });
    writeFileSync(join(outDir, `${prefix}-${name}.png`), Buffer.from(r.result.data, 'base64'));
  };
  const loaded = async () => {
    const s = await state();
    if (!s || s.scene !== 'home' || !s.interior?.manifest || !s.graph) return false;
    const loadedCells = (s.graph.cells ?? []).filter((c) => !c.empty).length;
    return loadedCells >= (s.interior.cells ?? []).length && s.graph.shell > 0 && s.interior.currentCell === 'ldk';
  };
  const waitLoaded = async (timeout = 90000) => {
    const start = Date.now();
    while (Date.now() - start < timeout) {
      if (await loaded()) return true;
      await sleep(500);
    }
    return false;
  };
  const waitState = async (predicate, description, timeout = 10000) => {
    const start = Date.now();
    let last = null;
    while (Date.now() - start < timeout) {
      last = await state();
      if (last && predicate(last)) return last;
      await sleep(100);
    }
    throw new Error(`timeout waiting for ${description}; last=${JSON.stringify({
      hint: last?.hint, actions: last?.actions, selected: last?.selected, player: last?.player?.interior,
      objects: last?.objects?.map((o) => ({ id: o.objectId, state: o.state, occupiedBySelf: o.occupiedBySelf, heldBySelf: o.heldBySelf, x: o.x, z: o.z })),
    })}`);
  };
  const center = async (elementId) => evaluate(`(() => { const el = document.getElementById('${elementId}'); if (!el || el.hidden) return null; const r = el.getBoundingClientRect(); return { x: r.left + r.width / 2, y: r.top + r.height / 2, disabled: el.disabled === true, text: el.textContent }; })()`);
  const tap = async (p) => {
    // Keep the press/release pair identical to the existing W3 driver; a preceding mouse move can
    // be interpreted as a camera drag by the page's tap threshold on some headless builds.
    await send('Input.dispatchMouseEvent', { type: 'mousePressed', x: p.x, y: p.y, button: 'left', buttons: 1, clickCount: 1 });
    await sleep(70);
    await send('Input.dispatchMouseEvent', { type: 'mouseReleased', x: p.x, y: p.y, button: 'left', buttons: 0, clickCount: 1 });
    await sleep(220);
  };
  const objectScreen = async (id, part = 'center') => {
    const p = await evaluate(`globalThis.__street3d.objectScreen(${JSON.stringify(id)}, ${JSON.stringify(part)})`);
    if (!p?.inView) throw new Error(`object ${id} ${part} not in view: ${JSON.stringify(p)}`);
    return p;
  };
  const selectObject = async (id) => {
    // A projected centre can fall under the stick/button; try the centre, top and bottom of the
    // same real target so the evidence still goes through a canvas tap rather than a DOM shortcut.
    const attempts = [];
    for (const part of ['center', 'top', 'bottom']) {
      let p = null;
      try { p = await objectScreen(id, part); } catch { continue; }
      await tap({ x: p.x, y: p.y });
      const selected = await state();
      const probe = await evaluate(`globalThis.__street3d.pick(${p.x}, ${p.y})`);
      attempts.push({ part, point: p, probe, selected: selected?.selected ?? null });
      if (selected?.selected?.kind === 'object' && selected.selected.id === id) {
        return waitState((s) => s.interaction?.selectedObject === id, `select ${id}`);
      }
    }
    throw new Error(`object ${id} could not be selected by a visible tap: ${JSON.stringify(attempts)}`);
  };
  const tapInteract = async () => {
    const b = await center('interact');
    if (!b || b.disabled) throw new Error(`#interact unavailable: ${JSON.stringify(b)}`);
    await tap({ x: b.x, y: b.y });
    return b;
  };
  const teleport = async (x, z, yaw = 0) => {
    await evaluate(`globalThis.__street3dDemo.w5SetActor(${JSON.stringify({ x, z, yaw })})`);
    await waitState((s) => s.player?.interior && Math.hypot(s.player.interior.x - x, s.player.interior.z - z) < 0.08, `teleport ${x},${z}`);
    await sleep(650);
  };
  // Put the actor one metre on the camera's side of a target, so the target projects in front of
  // the follow camera regardless of the host-provided safe point/room that started the scene.
  const teleportNear = async (x, z, distance = 1) => {
    const s = await state();
    const az = s?.camera?.followView?.az ?? 0;
    await teleport(x + Math.sin(az) * distance, z + Math.cos(az) * distance, 0);
  };
  // Ground points can sit behind the room-clamped chase camera. Try both camera-side signs and
  // return the first projected point that is actually tappable.
  const teleportForGround = async (x, z) => {
    for (const [sign, distance] of [[1, 1], [-1, 1], [1, 0.6], [-1, 0.6], [1, 1.4], [-1, 1.4]]) {
      const s = await state();
      const az = s?.camera?.followView?.az ?? 0;
      await teleport(x + sign * Math.sin(az) * distance, z + sign * Math.cos(az) * distance, 0);
      const point = await evaluate(`globalThis.__street3d.groundScreen(${x}, ${z})`);
      if (point?.inView) return point;
    }
    throw new Error(`ground point ${x},${z} is not tappable from any camera-side position`);
  };
  const groundFromCandidates = async (points) => {
    for (const [x, z] of points) {
      try { return { x, z, point: await teleportForGround(x, z) }; } catch { /* try the next free/collision point */ }
    }
    throw new Error(`none of the ground candidates is tappable: ${JSON.stringify(points)}`);
  };
  const screenGroundForBox = async (box) => evaluate(`(() => {
    const out = [];
    for (let y = 100; y <= 1120; y += 20) for (let x = 20; x <= 520; x += 20) {
      const p = globalThis.__street3d.groundAt(x, y);
      if (p && p.x >= ${box.minX} && p.x <= ${box.maxX} && p.z >= ${box.minZ} && p.z <= ${box.maxZ}) return { x, y, world: p };
    }
    return null;
  })()`);
  const screenGroundWhere = async (predicate, limit = 12) => evaluate(`(() => {
    const test = ${predicate};
    const out = [];
    for (let y = 100; y <= 1120; y += 20) for (let x = 20; x <= 520; x += 20) {
      const p = globalThis.__street3d.groundAt(x, y);
      if (p && test(p)) { out.push({ x, y, world: p }); if (out.length >= ${limit}) return out; }
    }
    return out;
  })()`);
  const placeFromPredicate = async (predicate, expected) => {
    const attempts = [];
    // Start from the room centre so the room-clamped chase camera can see floor pixels; the
    // previous object interaction may have left the actor against a wall.
    await teleport(-4, -3, 0);
    const candidates = await screenGroundWhere(predicate);
    for (const first of candidates) {
      await teleport(first.world.x + 0.8, first.world.z + 0.2, 0);
      const visible = await screenGroundWhere(predicate, 1);
      const exact = await evaluate(`globalThis.__street3d.groundScreen(${first.world.x}, ${first.world.z})`);
      const sample = exact?.inView && exact.y >= 80 ? { x: exact.x, y: exact.y, world: first.world } : (visible[0] ?? null);
      if (!sample) { attempts.push({ first, error: 'no tappable screen pixel after moving actor' }); continue; }
      await tap({ x: sample.x, y: sample.y });
      let result = null;
      try {
        result = await waitState((s) => !s.actions?.pending && s.actions?.lastReceipt?.action === 'item.place'
          && (s.actions.lastReceipt.status === 'completed' || s.actions.lastReceipt.status === 'rejected'), `place receipt for ${predicate}`, 4000);
      } catch (error) {
        attempts.push({ first, sample, error: String(error.message ?? error) });
        continue;
      }
      attempts.push({ first, sample, receipt: result.actions?.lastReceipt, player: result.player?.interior });
      if (expected.reason === undefined || result.actions?.lastReceipt?.reason === expected.reason) return { sample, step: result };
      await sleep(1400); // let a rejected ghost cancel before trying another point
    }
    throw new Error(`no ground point produced ${JSON.stringify(expected)}: ${JSON.stringify(attempts)}`);
  };
  const record = async (step, extra = {}) => {
    const s = await state();
    report.steps.push({ step, state: s, ...extra });
    await shot(step);
    console.error(`[w5-actions] ${prefix} ${step}`);
    return s;
  };

  await send('Page.enable');
  await send('Runtime.enable');
  await send('Emulation.setDeviceMetricsOverride', { width, height, deviceScaleFactor: scale, mobile: false });
  // Start each capture from the synthetic host's canonical snapshot, never a previous run.
  await evaluate(`(() => { try { sessionStorage.removeItem('jingyu-w5-demo-state-v1'); } catch { /* about:blank */ } return true; })()`);
  await send('Page.reload', { ignoreCache: true });
  if (!(await waitLoaded())) throw new Error('interior did not become ready');
  await sleep(2500);
  let s = await state();
  const baselineUnsupported = s?.protocol !== '1.9' || !Array.isArray(s?.objects) || !s?.actions;
  report.baselineUnsupported = baselineUnsupported;
  report.protocol = s?.protocol ?? null;
  await record('0-entered', { note: baselineUnsupported ? '基线同场景；仅作视觉对照' : '入室静帧，未做任何动作' });

  if (baselineUnsupported) {
    // Honest baseline frames: same scene, same viewport/theme, visibly annotated as unsupported.
    await evaluate(`(() => {
      let el = document.getElementById('baseline-evidence-note');
      if (!el) { el = document.createElement('div'); el.id = 'baseline-evidence-note';
        el.style.cssText = 'position:fixed;left:50%;top:10px;transform:translateX(-50%);z-index:20;max-width:86vw;padding:8px 12px;border-radius:10px;background:rgba(120,35,35,.9);color:#fff;font:600 12px/1.4 system-ui,sans-serif;text-align:center;pointer-events:none';
        document.body.appendChild(el); }
      return true; })()`);
    const baselineSteps = [
      ['1-light-on', '基线 87142df4 无灯控 · 仅同场景对照'],
      ['2-seated', '基线 87142df4 无座位交互 · 仅同场景对照'],
      ['2b-stood', '基线 87142df4 无起身动作 · 仅同场景对照'],
      ['3-seat-contention', '基线 87142df4 无占用裁决 · 仅同场景对照'],
      ['4-pickup', '基线 87142df4 无可搬物/持物 · 仅同场景对照'],
      ['5-invalid-place', '基线 87142df4 无落点预检/ghost · 仅同场景对照'],
      ['5b-invalid-cancelled', '基线 87142df4 无落点失败回正 · 仅同场景对照'],
      ['6-valid-place', '基线 87142df4 无合法落点/放下 · 仅同场景对照'],
    ];
    for (const [step, note] of baselineSteps) {
      await evaluate(`document.getElementById('baseline-evidence-note').textContent = ${JSON.stringify(note)}`);
      await record(step, { note, baselineAnnotated: true });
    }
    await send('Page.reload', { ignoreCache: true });
    if (!(await waitLoaded())) throw new Error('baseline did not reload');
    await sleep(2000);
    await evaluate(`(() => {
      const el = document.createElement('div'); el.id = 'baseline-evidence-note';
      el.style.cssText = 'position:fixed;left:50%;top:10px;transform:translateX(-50%);z-index:20;max-width:86vw;padding:8px 12px;border-radius:10px;background:rgba(120,35,35,.9);color:#fff;font:600 12px/1.4 system-ui,sans-serif;text-align:center;pointer-events:none';
      el.textContent = '基线 87142df4 重载后同场景 · 无对象快照/安全点恢复'; document.body.appendChild(el); return true; })()`);
    await record('7-reload-restored', { note: '基线无对象快照/安全点恢复，仅重载后的同场景对照', baselineAnnotated: true });
    await evaluate(`document.getElementById('baseline-evidence-note').textContent = '基线 87142df4 无宿主重启对象恢复 · 仅同场景对照'`);
    await record('8-restart-recovered', { note: '基线无宿主重启对象/安全点恢复，仅同场景对照', baselineAnnotated: true });
    report.summary = {
      baselineUnsupported: true,
      entered: report.steps[0].state?.scene === 'home',
      interactionsPerformed: 0,
      consoleErrors: report.consoleErrors.length,
      exceptions: report.exceptions.length,
      note: '基线 87142df4 无 W5 协议/对象/动作实现；所有基线帧均为标注过的同场景对照，不表示基线能完成这些动作。',
    };
    report.ok = report.summary.entered && report.consoleErrors.length === 0 && report.exceptions.length === 0 && !requireInteractions;
  } else if (visitor) {
    // Authorized visitor perspective: light/seat are allowed, pick/place is never offered.
    await record('visitor-0-entered', { note: '访客授权室内载荷：仅门/灯/座' });
    await teleportNear(-2, -4.5, 1);
    await selectObject('light:ldk:ceiling');
    const visitorLightButton = await tapInteract();
    await waitState((x) => !x.actions?.pending && x.actions?.lastReceipt?.action === 'light.toggle' && x.actions?.lastReceipt?.status === 'completed', 'visitor light receipt');
    await sleep(500);
    await record('visitor-1-light', { buttonBefore: visitorLightButton.text });
    await teleportNear(0.9, -5.7, 1);
    await selectObject('furn:LivingArmchair');
    const visitorSeatButton = await tapInteract();
    await waitState((x) => !x.actions?.pending && x.actions?.lastReceipt?.action === 'seat.sit' && x.actions?.lastReceipt?.status === 'completed', 'visitor sit receipt');
    await sleep(600);
    await record('visitor-2-seat', { buttonBefore: visitorSeatButton.text });
    await tapInteract();
    await waitState((x) => !x.actions?.pending && x.actions?.lastReceipt?.action === 'seat.stand' && x.actions?.lastReceipt?.status === 'completed', 'visitor stand receipt');
    await teleportNear(2, -7.2, 1);
    await selectObject('furn:PlantLivingNE');
    const pickButton = await center('interact');
    await sleep(300);
    const visitorState = await record('visitor-3-pick-forbidden', { buttonBefore: pickButton });
    const checks = {
      visitorHome: visitorState.interaction?.interactionsEnabled === true && visitorState.safePoint?.roomId === 'foyer',
      lightAllowed: visitorState.objects?.find((o) => o.objectId === 'light:ldk:ceiling')?.state === 'on',
      seatAllowed: visitorState.objects?.find((o) => o.objectId === 'furn:LivingArmchair')?.state === 'available',
      pickForbidden: visitorState.actions?.buttonDisabled === true && String(visitorState.hint ?? '').includes('访客不能拿放'),
      noConsoleErrors: report.consoleErrors.length === 0,
      noExceptions: report.exceptions.length === 0,
    };
    report.summary = { ...checks, visitorOk: Object.values(checks).every(Boolean) };
    report.ok = report.summary.visitorOk && !baselineUnsupported;
  } else {
    // 1. Light: tap the projected virtual light, then the #interact button.
    await teleportNear(-2, -4.5, 1);
    await selectObject('light:ldk:ceiling');
    const lightBtn = await tapInteract();
    let step = await waitState((x) => !x.actions?.pending && x.actions?.lastReceipt?.action === 'light.toggle' && x.actions?.lastReceipt?.status === 'completed', 'light toggle receipt');
    await sleep(500);
    await record('1-light-on', { selectedByTap: true, buttonBefore: lightBtn.text, receipt: step.actions?.lastReceipt });

    // 2. Seat: tap the armchair while standing, then the #interact button; sit only after receipt.
    await teleportNear(0.9, -5.7, 1);
    await selectObject('furn:LivingArmchair');
    const sitBtn = await tapInteract();
    step = await waitState((x) => !x.actions?.pending && x.actions?.lastReceipt?.action === 'seat.sit' && x.actions?.lastReceipt?.status === 'completed', 'sit receipt');
    await sleep(650);
    await record('2-seated', { selectedByTap: true, buttonBefore: sitBtn.text, receipt: step.actions?.lastReceipt });

    // 2b. Stand up again via the same button (now labelled 起身).
    const standBtn = await tapInteract();
    step = await waitState((x) => !x.actions?.pending && x.actions?.lastReceipt?.action === 'seat.stand' && x.actions?.lastReceipt?.status === 'completed', 'stand receipt');
    await sleep(600);
    await record('2b-stood', { buttonBefore: standBtn.text, receipt: step.actions?.lastReceipt });

    // 3. Contention: a seat already occupied by someone else rejects with a visible reason.
    await teleportNear(-5.3, -3.42, 1);
    const contentionBeforePlayer = (await state()).player?.interior;
    await selectObject('furn:DineChairS0');
    const contentionBtn = await tapInteract();
    step = await waitState((x) => !x.actions?.pending && x.actions?.lastReceipt?.action === 'seat.sit' && x.actions?.lastReceipt?.status === 'rejected', 'seat contention rejection');
    await sleep(350);
    await record('3-seat-contention', { selectedByTap: true, buttonBefore: contentionBtn.text, receipt: step.actions?.lastReceipt });

    // 4. Pick: flower pot at the original authoritative coordinates, carry pose only after receipt.
    await teleportNear(2, -7.2, 1);
    const pickBeforePlayer = (await state()).player?.interior;
    await selectObject('furn:PlantLivingNE');
    const pickBtn = await tapInteract();
    step = await waitState((x) => !x.actions?.pending && x.actions?.lastReceipt?.action === 'item.pick' && x.actions?.lastReceipt?.status === 'completed', 'pick receipt');
    // Reframe the still-held actor away from the wall so the carried proxy and carry pose are
    // visible in the evidence frame; this is ordinary same-room carrying, not a new authority.
    await teleport(-2, -4.5, 0);
    await sleep(500);
    await record('4-pickup', { selectedByTap: true, buttonBefore: pickBtn.text, receipt: step.actions?.lastReceipt, reframedAfterPick: true });

    // 5. Invalid placement: inject a presentation candidate outside the room, then use the real
    // #interact button; the host still decides and rejects it (no local authority is changed).
    await teleport(2, -7, 0);
    if (!(await evaluate(`globalThis.__street3d.setPlacementCandidate(3.2, -7.3, 0)`))) throw new Error('invalid candidate could not be prepared');
    const invalidButton = await tapInteract();
    step = await waitState((x) => !x.actions?.pending && x.actions?.lastReceipt?.action === 'item.place' && x.actions?.lastReceipt?.status === 'rejected', 'invalid place rejection');
    await record('5-invalid-place', { candidateInjected: true, buttonBefore: invalidButton.text, point: { x: 3.2, z: -7.3 }, receipt: step.actions?.lastReceipt, note: '候选由诊断接口写入 ghost；宿主拒绝 out_of_room，随后 ghost 自动取消，物件仍在原权威位置' });
    await sleep(1500);
    await record('5b-invalid-cancelled', { candidateInjected: true, receipt: step.actions?.lastReceipt, note: 'ghost 已取消；持物态保留，物件仍未移动' });

    // 6. Valid placement: use the demo's known free LDK candidate and the same #interact path;
    // only a completed host receipt moves the item.
    await teleport(-3.2, -4.2, 0);
    if (!(await evaluate(`globalThis.__street3d.setPlacementCandidate(-3.2, -4.2, 0)`))) throw new Error('valid candidate could not be prepared');
    const validButton = await tapInteract();
    step = await waitState((x) => !x.actions?.pending && x.actions?.lastReceipt?.action === 'item.place' && x.actions?.lastReceipt?.status === 'completed', 'valid place receipt');
    await waitState((x) => x.actions?.phase === 'stable' && x.actions?.pose === 'idle', 'valid place release settle', 6000);
    const valid = { sample: { world: { x: -3.2, z: -4.2 } } };
    await record('6-valid-place', { candidateInjected: true, buttonBefore: validButton.text, point: valid.sample.world, receipt: step.actions?.lastReceipt });

    // 7. Page reload (WebView re-entry): authoritative snapshot restores light/objects/safePoint;
    // no pending/held/sit action survives because the fresh page starts from `home`.
    await send('Page.reload', { ignoreCache: true });
    if (!(await waitLoaded())) throw new Error('changed page did not reload');
    await sleep(2200);
    await record('7-reload-restored', { note: '重载后由会话内合成宿主快照恢复灯/花盆位置/安全点；无旧动作' });

    // 8. Disconnect + host restart: pause, increment generation (claims released, held items safe,
    // objects reset) and resume; page applies the new home atomically at the preserved safe point.
    await evaluate(`(() => { const h = globalThis.__street3dDemo; h.pause(); return h.w5Restart(); })()`);
    await sleep(600);
    await evaluate(`globalThis.__street3dDemo.resume()`);
    await sleep(1400);
    step = await state();
    await record('8-restart-recovered', { note: '断线暂停后宿主重启 generation+1；清空旧座位/持物/动作并回到安全点' });

    const byStep = Object.fromEntries(report.steps.map((x) => [x.step, x.state]));
    const objectOf = (state, id) => state?.objects?.find((o) => o.objectId === id);
    const light = objectOf(byStep['1-light-on'], 'light:ldk:ceiling');
    const seat = objectOf(byStep['2-seated'], 'furn:LivingArmchair');
    const seatAfter = objectOf(byStep['2b-stood'], 'furn:LivingArmchair');
    const contested = objectOf(byStep['3-seat-contention'], 'furn:DineChairS0');
    const plantPick = objectOf(byStep['4-pickup'], 'furn:PlantLivingNE');
    const plantInvalid = objectOf(byStep['5-invalid-place'], 'furn:PlantLivingNE');
    const plantValid = objectOf(byStep['6-valid-place'], 'furn:PlantLivingNE');
    const plantReload = objectOf(byStep['7-reload-restored'], 'furn:PlantLivingNE');
    const lightReload = objectOf(byStep['7-reload-restored'], 'light:ldk:ceiling');
    const lightRestart = objectOf(byStep['8-restart-recovered'], 'light:ldk:ceiling');
    const plantRestart = objectOf(byStep['8-restart-recovered'], 'furn:PlantLivingNE');
    const restartActor = byStep['8-restart-recovered']?.player?.interior;
    const reloadActor = byStep['7-reload-restored']?.player?.interior;
    const pickPlayer = byStep['4-pickup']?.player?.interior;
    const checks = {
      entered: byStep['0-entered']?.scene === 'home',
      lightOn: light?.state === 'on' && byStep['1-light-on']?.actions?.lastReceipt?.status === 'completed' && byStep['1-light-on']?.interaction?.visual?.light?.on === true,
      seated: seat?.occupiedBySelf === true && byStep['2-seated']?.actions?.pose === 'sit'
        && Math.hypot((byStep['2-seated']?.player?.interior?.x ?? 99) - 0.9, (byStep['2-seated']?.player?.interior?.z ?? 99) + 5.7) < 0.08,
      stood: !seatAfter?.occupiedBySelf && byStep['2b-stood']?.actions?.pose === 'idle' && byStep['2b-stood']?.actions?.seatedObjectId === null,
      contentionReason: byStep['3-seat-contention']?.actions?.lastReceipt?.reason === 'seat_occupied',
      contentionKeepsStanding: byStep['3-seat-contention']?.actions?.pose === 'idle'
        && Math.hypot((byStep['3-seat-contention']?.player?.interior?.x ?? 0) - (contentionBeforePlayer?.x ?? 99), (byStep['3-seat-contention']?.player?.interior?.z ?? 0) - (contentionBeforePlayer?.z ?? 99)) < 0.1
        && contested?.occupiedBySelf === false && contested?.state === 'occupied',
      contentionText: String(byStep['3-seat-contention']?.hint ?? '').includes('这个座位刚有人坐下'),
      picked: plantPick?.heldBySelf === true && plantPick?.state === 'held' && byStep['4-pickup']?.actions?.heldObjectId === 'furn:PlantLivingNE'
        && byStep['4-pickup']?.actions?.pose === 'carry'
        && Number.isFinite(pickPlayer?.x) && Number.isFinite(pickPlayer?.z),
      pickText: String(byStep['4-pickup']?.hint ?? '').includes('已拿起'),
      invalidReason: byStep['5-invalid-place']?.actions?.lastReceipt?.reason === 'out_of_room',
      invalidGhostRed: byStep['5-invalid-place']?.actions?.ghost?.valid === false && byStep['5-invalid-place']?.interaction?.ghost?.valid === false,
      invalidKeepsAuthority: plantInvalid?.heldBySelf === true && Math.hypot((plantInvalid?.x ?? 0) - 2, (plantInvalid?.z ?? 0) + 7.2) < 0.01
        && byStep['5-invalid-place']?.actions?.heldObjectId === 'furn:PlantLivingNE',
      invalidText: String(byStep['5-invalid-place']?.hint ?? '').includes('这里放不下'),
      invalidGhostCancelled: byStep['5b-invalid-cancelled']?.actions?.ghost === null && plantInvalid?.state === 'held',
      validPlaced: plantValid?.state === 'placed' && plantValid?.heldBySelf === false
        && Math.hypot((plantValid?.x ?? 99) - valid.sample.world.x, (plantValid?.z ?? 99) - valid.sample.world.z) < 0.01
        && byStep['6-valid-place']?.actions?.heldObjectId === null && byStep['6-valid-place']?.actions?.pose === 'idle'
        && byStep['6-valid-place']?.actions?.ghost === null,
      validText: String(byStep['6-valid-place']?.hint ?? '').includes('已放下'),
      reloadRestoresObjects: lightReload?.state === 'on' && plantReload?.state === 'placed'
        && Math.hypot((plantReload?.x ?? 99) - valid.sample.world.x, (plantReload?.z ?? 99) - valid.sample.world.z) < 0.01,
      reloadRestoresSafePoint: Math.hypot((byStep['7-reload-restored']?.safePoint?.x ?? 99) - 10.5, (byStep['7-reload-restored']?.safePoint?.z ?? 99) + 6) < 0.01
        && byStep['7-reload-restored']?.safePoint?.roomId === 'foyer',
      reloadClearsActions: byStep['7-reload-restored']?.actions?.heldObjectId === null && byStep['7-reload-restored']?.actions?.seatedObjectId === null
        && byStep['7-reload-restored']?.actions?.pose === 'idle',
      restartResetsObjects: lightRestart?.state === 'off' && plantRestart?.state === 'placed'
        && Math.hypot((plantRestart?.x ?? 99) - 2, (plantRestart?.z ?? 99) + 7.2) < 0.01,
      restartClearsActions: byStep['8-restart-recovered']?.actions?.heldObjectId === null && byStep['8-restart-recovered']?.actions?.seatedObjectId === null && byStep['8-restart-recovered']?.actions?.pose === 'idle',
      restartKeepsSafePoint: Math.hypot((byStep['8-restart-recovered']?.safePoint?.x ?? 99) - 10.5, (byStep['8-restart-recovered']?.safePoint?.z ?? 99) + 6) < 0.01
        && byStep['8-restart-recovered']?.safePoint?.roomId === 'foyer',
      noConsoleErrors: report.consoleErrors.length === 0,
      noExceptions: report.exceptions.length === 0,
    };
    const actionsOk = Object.entries(checks).filter(([k]) => !k.startsWith('no')).every(([, v]) => v === true);
    report.summary = { ...checks, actionsOk };
    report.ok = checks.entered && !baselineUnsupported && checks.noConsoleErrors && checks.noExceptions && (!requireInteractions || actionsOk);
  }
} catch (e) {
  report.error = String((e && e.stack) || e);
} finally {
  try { ws?.close(); } catch { /* closed */ }
  child.kill();
  try { spawnSync('taskkill', ['/PID', String(child.pid), '/T', '/F'], { stdio: 'ignore' }); } catch { /* gone */ }
  await sleep(500);
  if (removeProfile) { try { rmSync(profile, { recursive: true, force: true }); } catch { /* best effort */ } }
  server.closeAllConnections?.();
  server.close();
}
writeFileSync(reportPath, JSON.stringify(report, null, 2));
console.log(JSON.stringify(report.summary ?? { error: report.error ?? 'unknown' }, null, 2));
process.exitCode = report.ok ? 0 : 1;
