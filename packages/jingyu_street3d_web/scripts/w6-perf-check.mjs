// R3/W6 quality & performance driver. Runs the same scenario against a baseline package and a
// changed package (`--pkg=<package root>`) with the same machine, browser flags and viewport, so
// Before/After raw data stay comparable.
//
// The driver is the host: it injects a synthetic `Street3DBridge` before the page loads and wires
// it to the package's own demo host (`web/src/demo-host.js`), so the page runs exactly as it does
// in the app's WebView and the driver can send `home` / `home-exit` rounds. Everything it measures
// is read-only with respect to the page: a CDP-injected probe wraps the page's own
// requestAnimationFrame(drawFrame) callbacks, WebGL draw calls, `fetch` and texture/buffer
// creation to timestamp real work; on v1.8 pages it also collects the page's own 1 Hz stats windows.
//
//   node scripts/w6-perf-check.mjs --pkg=. --out=<dir> --prefix=before
//        [--scenario=street|home|home-walk|static-entry|rounds] [--rounds=20]
//        [--quality=high|mid|low] [--adaptive=0|1] [--stats=0|1000] [--gpu=swiftshader|d3d11]
//        [--warmup=8000] [--sample=30000] [--width=390] [--height=844] [--scale=2]
//        [--delay-cell=foyer] [--delay-ms=1500] [--assets=1] [--tag=]
// Environment labels in the report: edge-swiftshader / edge-hardware. Neither is an Android
// device: real-device 30 fps, PSS, temperature and dual-device action P95 stay 待验.
import { spawn } from 'node:child_process';
import { mkdirSync, rmSync, writeFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { tmpdir } from 'node:os';

const args = Object.fromEntries(process.argv.slice(2).map((a) => {
  const [k, ...rest] = a.replace(/^--/, '').split('=');
  return [k, rest.join('=') || '1'];
}));
const pkg = resolve(args.pkg ?? '.');
const outDir = resolve(args.out ?? '.');
const prefix = args.prefix ?? 'after';
const scenario = args.scenario ?? 'street';
const rounds = Number(args.rounds ?? 20);
const quality = args.quality ?? 'high';
const adaptive = args.adaptive ?? '0';
const stats = args.stats ?? '0';
const gpu = args.gpu ?? 'swiftshader';
const warmupMs = Number(args.warmup ?? 8000);
const sampleMs = Number(args.sample ?? 30000);
const width = Number(args.width ?? 390);
const height = Number(args.height ?? 844);
const scale = Number(args.scale ?? 2);
const assets = args.assets ?? '1';
// Both spellings are accepted; the documented flags use hyphens.
const delayCell = args['delay-cell'] ?? args.delayCell ?? '';
const delayMs = Number(args['delay-ms'] ?? args.delayMs ?? 1500);
const tag = args.tag ?? '';
const browser = process.env.EDGE ?? 'C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe';
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
mkdirSync(outDir, { recursive: true });
const nameBase = `${prefix}-${scenario}-${quality}${tag ? `-${tag}` : ''}`;

// Synthetic own home, identical to web/src/demo-host.js homePayload() (v1.7 door objects included).
const HOME = {
  space: {
    spaceId: 'demo-home-1', version: 3, style: 'seaside', mainColor: '#4F8FBF',
    slot: 0, label: '我的别墅', relation: 'self',
    rooms: [
      { roomId: 'living', name: '客厅', furniture: [
        { itemId: 'demo-sofa', assetId: 'preset:seaside:sofa', x: 0, y: 0, z: 0, rotation: 0 },
        { itemId: 'demo-table', assetId: 'preset:seaside:table', x: 1.5, y: 2, z: 0, rotation: 90 },
      ] },
      { roomId: 'study', name: '书房', furniture: [
        { itemId: 'demo-desk', assetId: 'preset:seaside:desk', x: 4, y: 0, z: 0, rotation: 180 },
      ] },
    ],
  },
  residents: [
    { residentId: 'demo-resident-1', spaceId: 'demo-home-1', x: -2, y: 0, z: -1, motion: 'idle', role: 'self', label: '我' },
    { residentId: 'demo-resident-2', spaceId: 'demo-home-1', x: 2, y: 0, z: 1, motion: 'idle', role: 'own_ai', label: '小鲸' },
  ],
  localDefault: true,
  doors: [{ doorId: 'ldk_corridor', state: 'open', revision: 3 }],
};

const { startServer } = await import(pathToFileURL(join(pkg, 'scripts', 'serve.mjs')).href);
const { server, url } = await startServer({ port: 0 });
const pageUrl = `${url}web/index.html?assets=${assets}`;
const port = 9300 + Math.floor(Math.random() * 600);
const profile = join(tmpdir(), `w6-perf-${process.pid}-${Date.now()}`);
const child = spawn(browser, [
  '--headless=new', '--no-first-run', '--no-default-browser-check', '--disable-extensions',
  '--hide-scrollbars', '--mute-audio', `--force-device-scale-factor=${scale}`,
  ...(gpu === 'swiftshader'
    ? ['--use-angle=swiftshader', '--enable-unsafe-swiftshader', '--ignore-gpu-blocklist']
    : ['--ignore-gpu-blocklist', '--enable-gpu', '--use-angle=d3d11']),
  `--user-data-dir=${profile}`, `--window-size=${width},${height}`,
  `--remote-debugging-port=${port}`, 'about:blank',
], { stdio: 'ignore', windowsHide: true });

const HOST = `
(() => {
  const queue = [];
  const bridge = {
    onmessage: null,
    postMessage(json) { if (globalThis.__w6Host) globalThis.__w6Host.postMessage(json); else queue.push(json); },
  };
  globalThis.Street3DBridge = bridge;
  import('/web/src/demo-host.js').then((mod) => {
    const host = mod.createDemoHost({
      config: { quality: ${JSON.stringify(quality)}, adaptiveResolution: ${adaptive === '1'}, statsIntervalMs: ${Number(stats)} },
      home: false, street: true, w3: true,
    });
    host.onmessage = (ev) => { if (bridge.onmessage) bridge.onmessage({ data: ev.data }); };
    globalThis.__w6Host = host;
    for (const json of queue.splice(0)) host.postMessage(json);
  }).catch((e) => { globalThis.__w6HostError = String(e); });
})();
true;
`;

const PROBE = `
globalThis.__probe = { frames: [], drawFrames: [], heap: [], longtasks: [], paint: {}, firstRenderMs: null,
  gl: { texturesCreated: 0, texturesDeleted: 0, buffersCreated: 0, buffersDeleted: 0 },
  textureEvents: [], fetches: [] };
(() => {
  const p = globalThis.__probe;
  // Display rAF cadence (independent of the page's own code).
  let last = 0;
  const tick = (t) => {
    if (last !== 0 && p.frames.length < 60000) p.frames.push(Math.round((t - last) * 100) / 100);
    last = t;
    requestAnimationFrame(tick);
  };
  requestAnimationFrame(tick);
  // Actual rendered WebGL frames: wrap the page's own requestAnimationFrame(drawFrame) callbacks
  // and mark the first draw call inside each callback.
  let inDraw = false;
  let frameMarked = false;
  const origRAF = window.requestAnimationFrame.bind(window);
  window.requestAnimationFrame = function wrappedRAF(cb) {
    if (typeof cb === 'function' && cb.name === 'drawFrame') {
      const wrapped = function (t) {
        inDraw = true;
        frameMarked = false;
        try { return cb(t); } finally { inDraw = false; }
      };
      return origRAF(wrapped);
    }
    return origRAF(cb);
  };
  const hookProto = (Ctor, gl) => {
    if (!Ctor) return;
    const proto = Ctor.prototype;
    if (proto.__w6Hooked) return;
    proto.__w6Hooked = true;
    for (const name of ['drawElements', 'drawArrays', 'drawElementsInstanced', 'drawArraysInstanced']) {
      const orig = proto[name];
      if (typeof orig !== 'function') continue;
      proto[name] = function () {
        if (inDraw && !frameMarked) {
          frameMarked = true;
          const now = performance.now();
          if (p.drawFrames.length < 60000) p.drawFrames.push(Math.round(now * 100) / 100);
          if (p.firstRenderMs === null) p.firstRenderMs = Math.round(now * 100) / 100;
        }
        return orig.apply(this, arguments);
      };
    }
    for (const [name, key] of [['createTexture', 'texturesCreated'], ['deleteTexture', 'texturesDeleted'],
      ['createBuffer', 'buffersCreated'], ['deleteBuffer', 'buffersDeleted']]) {
      const orig = proto[name];
      if (typeof orig !== 'function') continue;
      proto[name] = function () {
        gl[key] += 1;
        if (key === 'texturesCreated' && p.textureEvents.length < 2000) p.textureEvents.push(Math.round(performance.now() * 100) / 100);
        return orig.apply(this, arguments);
      };
    }
  };
  hookProto(globalThis.WebGL2RenderingContext, p.gl);
  hookProto(globalThis.WebGLRenderingContext, p.gl);
  // When each GLB response arrived (the page's loader uses fetch). A delayed cell is held back
  // by delaying its request start, so the real content lands after the first frames.
  const origFetch = window.fetch ? window.fetch.bind(window) : null;
  if (origFetch) {
    window.fetch = function (input, init) {
      const u = typeof input === 'string' ? input : (input && input.url) || '';
      const delayed = ${JSON.stringify(delayCell)} && u.includes(${JSON.stringify(delayCell)}) && u.endsWith('.glb');
      const go = () => origFetch(input, init).then((res) => {
        if (u.endsWith('.glb') && p.fetches.length < 500) p.fetches.push({ url: u.slice(u.lastIndexOf('/') + 1), t: Math.round(performance.now() * 100) / 100, delayed: !!delayed });
        return res;
      });
      return delayed ? new Promise((resolve) => setTimeout(() => go().then(resolve), ${delayMs})) : go();
    };
  }
  setInterval(() => {
    if (performance.memory) p.heap.push({ t: Math.round(performance.now()), used: performance.memory.usedJSHeapSize, total: performance.memory.totalJSHeapSize });
  }, 1000);
  try {
    new PerformanceObserver((list) => { for (const e of list.getEntries()) p.longtasks.push({ t: Math.round(e.startTime), d: Math.round(e.duration) }); }).observe({ entryTypes: ['longtask'] });
    new PerformanceObserver((list) => { for (const e of list.getEntries()) p.paint[e.name] = Math.round(e.startTime * 100) / 100; }).observe({ type: 'paint', buffered: true });
  } catch {}
  p.reset = () => { p.frames = []; p.drawFrames = []; p.heap = []; p.longtasks = []; return true; };
  p.scene = () => globalThis.__street3d ? { scene: globalThis.__street3d.scene(), counts: globalThis.__street3d.counts(), interior: globalThis.__street3d.interior() } : null;
})();
true;
`;

const report = {
  runId: `${nameBase}-${gpu}-${Date.now()}`,
  pageUrl, pkg, scenario, quality, adaptiveResolution: adaptive === '1', statsIntervalMs: Number(stats),
  environment: gpu === 'swiftshader' ? 'edge-swiftshader' : 'edge-hardware',
  viewport: { width, height, deviceScaleFactor: scale, theme: 'light' },
  steps: [], consoleErrors: [], exceptions: [], glbRequests: [], rounds: [], pageStats: [], probe: null, summary: null,
};
let ws;
const cleanup = () => {
  try { ws?.close(); } catch {}
  try { child.kill(); } catch {}
  try { server.closeAllConnections?.(); server.close(); } catch {}
  try { rmSync(profile, { recursive: true, force: true }); } catch {}
};
process.on('exit', cleanup);

let id = 0;
const pending = new Map();
const screencastFrames = [];
const send = (method, params = {}) => new Promise((ok, fail) => {
  const mid = ++id;
  pending.set(mid, { ok, fail });
  ws.send(JSON.stringify({ id: mid, method, params }));
});
const evaluate = async (expression) => {
  const r = await send('Runtime.evaluate', { expression, returnByValue: true, awaitPromise: true });
  if (r.exceptionDetails) return null;
  return r.result?.value;
};
const shot = async (name) => {
  const r = await send('Page.captureScreenshot', { format: 'png' });
  writeFileSync(join(outDir, `${nameBase}-${name}.png`), Buffer.from(r.data, 'base64'));
};

try {
  let wsUrl = null;
  for (let i = 0; i < 120 && !wsUrl; i += 1) {
    try {
      const list = await (await fetch(`http://127.0.0.1:${port}/json/list`)).json();
      const target = list.find((t) => t.type === 'page');
      wsUrl = target?.webSocketDebuggerUrl ?? null;
    } catch { /* starting */ }
    if (!wsUrl) await sleep(500);
  }
  if (!wsUrl) throw new Error('no DevTools target');
  ws = new WebSocket(wsUrl);
  await new Promise((res, rej) => { ws.onopen = res; ws.onerror = rej; });
  ws.onmessage = (ev) => {
    const m = JSON.parse(ev.data);
    if (m.id && pending.has(m.id)) {
      const { ok, fail } = pending.get(m.id);
      pending.delete(m.id);
      m.error ? fail(new Error(JSON.stringify(m.error))) : ok(m.result);
      return;
    }
    if (m.method === 'Runtime.consoleAPICalled' && (m.params.type === 'error' || m.params.type === 'warning')) {
      report.consoleErrors.push(`${m.params.type}: ${(m.params.args ?? []).map((a) => a.value ?? a.description ?? '').join(' ').slice(0, 300)}`);
    } else if (m.method === 'Runtime.exceptionThrown') {
      report.exceptions.push(String(m.params.exceptionDetails?.exception?.description ?? m.params.exceptionDetails?.text ?? '').slice(0, 500));
    } else if (m.method === 'Network.requestWillBeSent') {
      const u = m.params.request?.url ?? '';
      if (u.endsWith('.glb')) report.glbRequests.push({ url: u.slice(u.lastIndexOf('/') + 1), wall: Math.round(Date.now()) });
    } else if (m.method === 'Page.screencastFrame') {
      screencastFrames.push({ wall: Date.now(), data: m.params.data });
      send('Page.screencastFrameAck', { sessionId: m.params.sessionId }).catch(() => {});
    }
  };
  await send('Page.enable');
  await send('Runtime.enable');
  await send('Network.enable');
  // Force the exact CSS viewport and device pixel ratio. The rendered buffer is width×scale × height×scale.
  await send('Emulation.setDeviceMetricsOverride', { width, height, deviceScaleFactor: scale, mobile: false });
  await send('Page.addScriptToEvaluateOnNewDocument', { source: HOST });
  await send('Page.addScriptToEvaluateOnNewDocument', { source: PROBE });
  await send('Page.navigate', { url: pageUrl });

  const navStart = Date.now();
  const state = async () => {
    const raw = await evaluate(`(() => { const d = globalThis.__street3d; if (!d) return null; const t = d.telemetry ? d.telemetry() : null;
      return JSON.stringify({ scene: d.scene(), counts: d.counts(), interior: d.interior(), profile: d.profile ? d.profile() : null,
        memory: d.memory ? d.memory() : null, telemetry: t ? { enabled: t.enabled, milestones: t.milestones } : null }); })()`);
    try { return typeof raw === 'string' ? JSON.parse(raw) : null; } catch { return null; }
  };
  const waitFor = async (cond, timeoutMs = 20000) => {
    const end = Date.now() + timeoutMs;
    while (Date.now() < end) {
      if (await cond()) return true;
      await sleep(200);
    }
    return false;
  };
  const streetReady = async () => {
    const s = await state();
    return s?.scene === 'street' && (s?.counts?.shown ?? -1) >= 0;
  };
  const homeReady = async () => {
    const s = await state();
    return s?.scene === 'home' && !!s?.interior?.manifest && !!s?.interior?.currentCell;
  };
  // While the page is inside the home the real host stops street presence polling, so the
  // driver stops it too; otherwise 4 Hz presence would keep the on-demand loop awake and the
  // "does real content appear by itself?" question could not be answered.
  const sendHome = async () => {
    const sent = await evaluate(`(() => { const h = globalThis.__w6Host; if (!h) return 'no-host'; h.send('home', ${JSON.stringify(HOME)}); h.stop(); return 'ok'; })()`);
    if (sent === 'no-host') report.steps.push({ step: 'host-error', error: await evaluate('globalThis.__w6HostError ?? null') });
  };
  const sendHomeExit = () => evaluate(`(() => { const h = globalThis.__w6Host; if (!h) return 'no-host'; h.send('home-exit', {}); h.resume(); return 'ok'; })()`);
  const pageMemory = async () => {
    const raw = await evaluate(`(() => { const d = globalThis.__street3d; const m = d && d.memory ? d.memory() : null; const gl = globalThis.__probe.gl;
      return JSON.stringify({ page: m, glTexturesLive: gl.texturesCreated - gl.texturesDeleted, glBuffersLive: gl.buffersCreated - gl.buffersDeleted,
        glTexturesCreated: gl.texturesCreated, glTexturesDeleted: gl.texturesDeleted, glBuffersCreated: gl.buffersCreated, glBuffersDeleted: gl.buffersDeleted,
        heapUsed: performance.memory ? performance.memory.usedJSHeapSize : null }); })()`);
    try { return typeof raw === 'string' ? JSON.parse(raw) : null; } catch { return null; }
  };

  let s = null;
  let readyMs = null;
  const isHomeScenario = scenario === 'home' || scenario === 'home-walk' || scenario === 'static-entry';
  readyMs = (await waitFor(streetReady)) ? Date.now() - navStart : null;
  s = await state();
  report.steps.push({ step: 'street-ready', readyMs, state: s });
  if (isHomeScenario) {
    // Cold entry from the street: the user confirms entering the home.
    await sendHome();
    const entered = await waitFor(homeReady);
    report.steps.push({ step: 'home-entered', entered, enteredMs: Date.now() - navStart });
    await sleep(2500);
  } else {
    await sleep(1000);
  }
  // A screenshot can wake the compositor by itself, so the static-entry measurement takes its
  // first capture only after the probe snapshot.
  if (scenario !== 'static-entry') await shot('ready');
  const seenWindows = new Map();
  const pollStats = async () => {
    const t = await evaluate(`(() => { const t = globalThis.__street3d?.telemetry?.(); return t && t.lastStats ? JSON.stringify(t.lastStats) : null; })()`);
    if (!t) return;
    try {
      const parsed = JSON.parse(t);
      const key = `${parsed.window?.segment ?? 0}:${parsed.window?.windowSeq ?? 0}`;
      if (parsed.window && !seenWindows.has(key)) seenWindows.set(key, parsed);
    } catch {}
  };
  let sampler = null;
  const startSampler = () => { sampler = setInterval(() => { pollStats().catch(() => {}); }, 300); };

  if (scenario === 'static-entry') {
    // No input at all: the current cell GLB is delayed past the first frames; does the real
    // content still appear by itself? A screencast records what the compositor presented
    // without forcing a page frame, so the last presented frame is the honest picture.
    startSampler();
    await send('Page.startScreencast', { format: 'png', everyNthFrame: 1 });
    await sleep(Math.max(delayMs + 4000, 6000));
    await pollStats();
    if (sampler !== null) clearInterval(sampler);
    await send('Page.stopScreencast');
    // Everything below this point (the screenshot) can itself wake the compositor, so the
    // "did the page draw by itself?" question is answered from the probe taken before it.
    report.probePreShot = await probeData();
    const timeOrigin = Number(await evaluate('performance.timeOrigin')) || 0;
    const pre = report.probePreShot ?? {};
    const lastAssetT = pre.fetches?.length ? Math.max(...pre.fetches.map((f) => f.t)) : null;
    const framesAfterAssets = lastAssetT === null ? null : screencastFrames.filter((f) => f.wall > timeOrigin + lastAssetT).length;
    const lastFrame = screencastFrames.at(-1) ?? null;
    if (lastFrame) writeFileSync(join(outDir, `${nameBase}-static-stale.png`), Buffer.from(lastFrame.data, 'base64'));
    report.screencast = { frames: screencastFrames.length, framesAfterAssets, lastFrameWall: lastFrame?.wall ?? null, timeOrigin };
    await shot('static');
    const after = await state();
    const info = await evaluate(`(() => { const d = globalThis.__street3d; return d && d.interiorGraph ? JSON.stringify(d.interiorGraph()) : null; })()`);
    report.steps.push({ step: 'static-entry-result', state: after, graph: info ? JSON.parse(info) : null, memory: await pageMemory() });
    report.probe = await probeData();
    report.pageStats = [...seenWindows.values()];
    report.summary = summarize(report, { staticEntry: true });
  } else if (scenario === 'rounds') {
    startSampler();
    await sleep(1500);
    for (let round = 1; round <= rounds; round += 1) {
      const before = report.glbRequests.length;
      await sendHome();
      const entered = await waitFor(homeReady);
      await sleep(1500);
      const inHome = await pageMemory();
      const graph = await evaluate(`(() => { const d = globalThis.__street3d; return d && d.interiorGraph ? JSON.stringify(d.interiorGraph()) : null; })()`);
      await sendHomeExit();
      const exited = await waitFor(streetReady);
      await sleep(700);
      const afterExit = await pageMemory();
      report.rounds.push({
        round, entered, exited, inHome, afterExit,
        glb: report.glbRequests.slice(before).map((r) => r.url),
        cells: graph ? (JSON.parse(graph).cells ?? []).map((c) => c.id) : null,
      });
      if ([1, 5, 10, rounds].includes(round)) await shot(`round${round}`);
    }
    await sleep(5000);
    report.steps.push({ step: 'rounds-end', memory: await pageMemory() });
    if (sampler !== null) clearInterval(sampler);
    report.probe = await probeData();
    report.pageStats = [...seenWindows.values()];
    report.summary = summarize(report, {});
  } else {
    await sleep(warmupMs);
    await evaluate('globalThis.__probe.reset()');
    // Page-emitted windows are only collected from the sample window on (not the warmup).
    await pollStats();
    startSampler();
    const sampleStart = Date.now();
    let stick = null;
    if (scenario === 'home-walk') {
      stick = await evaluate(`(() => { const el = document.getElementById('stick'); if (!el || el.hidden) return null; const r = el.getBoundingClientRect(); return { x: r.left + r.width / 2, y: r.top + r.height / 2 }; })()`);
    }
    if (stick) {
      await send('Input.dispatchMouseEvent', { type: 'mousePressed', x: stick.x, y: stick.y, button: 'left', buttons: 1, clickCount: 1 });
      let step = 0;
      while (Date.now() - sampleStart < sampleMs) {
        const angle = (step * Math.PI) / 4;
        await send('Input.dispatchMouseEvent', { type: 'mouseMoved', x: stick.x + Math.cos(angle) * 48, y: stick.y + Math.sin(angle) * 48, button: 'left', buttons: 1 });
        step += 1;
        await sleep(300);
      }
      await send('Input.dispatchMouseEvent', { type: 'mouseReleased', x: stick.x + 48, y: stick.y, button: 'left', buttons: 0, clickCount: 1 });
      await sleep(400);
    } else {
      await sleep(sampleMs);
    }
    await pollStats();
    await shot('end');
    if (sampler !== null) clearInterval(sampler);
    report.probe = await probeData();
    report.pageStats = [...seenWindows.values()];
    const finalState = await state();
    report.steps.push({ step: 'sample-end', sampleMs: Date.now() - sampleStart, state: finalState, memory: await pageMemory() });
    report.summary = summarize(report, { sampleMs: Date.now() - sampleStart });
  }
  const out = join(outDir, `${nameBase}.json`);
  writeFileSync(out, JSON.stringify(report, null, 2));
  console.log(JSON.stringify(report.summary, null, 2));
  console.log(`report: ${out}`);
} finally {
  cleanup();
}

async function probeData() {
  const raw = await evaluate('JSON.stringify({ frames: globalThis.__probe.frames, drawFrames: globalThis.__probe.drawFrames, heap: globalThis.__probe.heap, longtasks: globalThis.__probe.longtasks, paint: globalThis.__probe.paint, firstRenderMs: globalThis.__probe.firstRenderMs, gl: globalThis.__probe.gl, textureEvents: globalThis.__probe.textureEvents, fetches: globalThis.__probe.fetches })');
  try { return JSON.parse(raw); } catch { return null; }
}

function summarize(rep, { sampleMs = 0, staticEntry = false } = {}) {
  const p = rep.probe ?? {};
  const meanOf = (a) => (a.length ? a.reduce((x, y) => x + y, 0) / a.length : null);
  const pctOf = (sorted, q) => (sorted.length ? sorted[Math.min(sorted.length - 1, Math.floor(q * sorted.length))] : null);
  const ts = (p.drawFrames ?? []).slice().sort((a, b) => a - b);
  const intervals = [];
  for (let i = 1; i < ts.length; i += 1) {
    const d = ts[i] - ts[i - 1];
    if (d > 0 && d < 5000) intervals.push(d);
  }
  intervals.sort((a, b) => a - b);
  const activeSpan = ts.length > 1 ? ts[ts.length - 1] - ts[0] : 0;
  const slowCount = Math.max(1, Math.ceil(intervals.length * 0.01));
  const slowMean = meanOf(intervals.slice(-slowCount));
  const heap = p.heap ?? [];
  const windows = rep.pageStats.filter((w) => w.window);
  const running = windows.filter((w) => w.mode === 'running' && w.window.durationMs > 0);
  const activeFrames = running.reduce((a, w) => a + w.window.frames, 0);
  const activeMs = running.reduce((a, w) => a + w.window.durationMs, 0);
  const allIntervalsUs = running.flatMap((w) => w.window.intervalsUs ?? []).filter((v) => Number.isFinite(v) && v > 0).sort((a, b) => a - b);
  const usSlowN = Math.max(1, Math.ceil(allIntervalsUs.length * 0.01));
  const usSlowMean = usSlowN ? allIntervalsUs.slice(-usSlowN).reduce((a, b) => a + b, 0) / usSlowN : null;
  const usSum = allIntervalsUs.reduce((a, b) => a + b, 0);
  const pctUs = (q) => (allIntervalsUs.length ? allIntervalsUs[Math.max(0, Math.ceil(q * allIntervalsUs.length) - 1)] / 1000 : null);
  const latestStats = rep.pageStats.at(-1) ?? null;
  const lastDraw = ts.length ? ts[ts.length - 1] : null;
  const lastTexture = (p.textureEvents ?? []).length ? p.textureEvents[p.textureEvents.length - 1] : null;
  const cellFetch = (p.fetches ?? []).filter((f) => !f.url.includes('default.glb'));
  const lastCellResponse = cellFetch.length ? cellFetch[cellFetch.length - 1].t : null;
  const gl = p.gl ?? {};
  const roundRows = (rep.rounds ?? []).map((r) => ({
    round: r.round,
    glTexturesLiveAfterExit: r.afterExit?.glTexturesLive ?? null,
    glBuffersLiveAfterExit: r.afterExit?.glBuffersLive ?? null,
    pageTexturesAfterExit: r.afterExit?.page?.textures ?? null,
    pageGeometriesAfterExit: r.afterExit?.page?.geometries ?? null,
    heapUsedAfterExit: r.afterExit?.heapUsed ?? null,
    glb: r.glb,
  }));
  const first = roundRows[0] ?? null;
  const last = roundRows.at(-1) ?? null;
  return {
    environment: rep.environment,
    gpu,
    viewport: rep.viewport,
    scenario: rep.scenario, quality: rep.quality, adaptiveResolution: rep.adaptiveResolution, statsIntervalMs: rep.statsIntervalMs,
    sampleMs,
    // External read-only probe (works on baseline and after alike).
    renderedFrames: Math.max(0, ts.length - 1),
    renderActiveSpanMs: activeSpan,
    renderFps: activeSpan > 0 ? ((ts.length - 1) * 1000) / activeSpan : null,
    renderP50IntervalMs: pctOf(intervals, 0.5),
    renderP95IntervalMs: pctOf(intervals, 0.95),
    renderP99IntervalMs: pctOf(intervals, 0.99),
    renderOnePercentLowFps: slowMean ? 1000 / slowMean : null,
    firstRenderMs: p.firstRenderMs ?? null,
    fcpMs: p.paint?.['first-contentful-paint'] ?? null,
    heapUsedPeakMb: heap.length ? Math.max(...heap.map((h) => h.used)) / (1024 * 1024) : null,
    longTasks: (p.longtasks ?? []).length,
    longTaskTotalMs: (p.longtasks ?? []).reduce((a, b) => a + b.d, 0),
    // WebGL object accounting (version-agnostic): created minus deleted textures/buffers.
    glTexturesCreated: gl.texturesCreated ?? null,
    glTexturesDeleted: gl.texturesDeleted ?? null,
    glTexturesLive: (gl.texturesCreated ?? 0) - (gl.texturesDeleted ?? 0),
    glBuffersLive: (gl.buffersCreated ?? 0) - (gl.buffersDeleted ?? 0),
    lastDrawAtMs: lastDraw,
    lastTextureCreatedAtMs: lastTexture,
    lastCellResponseAtMs: lastCellResponse,
    // Did a frame get drawn after the last texture upload (i.e. with the real content)?
    redrewAfterContentUpload: lastDraw !== null && lastTexture !== null ? lastDraw > lastTexture : null,
    // Page-emitted v1.8 stats windows (null/empty on baseline pages without the v1.8 blocks).
    pageWindows: windows.length,
    pageRunningWindows: running.length,
    pageActiveFrames: activeFrames,
    pageActiveMs: activeMs,
    pageAcceptanceFps: activeMs > 0 ? (1000 * activeFrames) / activeMs : null,
    pageIntervalSamples: allIntervalsUs.length,
    pageP50Ms: pctUs(0.5), pageP95Ms: pctUs(0.95), pageP99Ms: pctUs(0.99),
    pageSlow1MeanMs: usSlowMean === null ? null : Math.round(usSlowMean) / 1000,
    pageLow1Fps: allIntervalsUs.length >= 100 && usSlowMean ? Math.round((1e6 / usSlowMean) * 1000) / 1000 : null,
    pageIntervalFps: usSum > 0 ? Math.round(((allIntervalsUs.length * 1e6) / usSum) * 1000) / 1000 : null,
    pageEffectiveProfile: latestStats?.profile ?? null,
    pageMilestones: latestStats?.milestones ?? null,
    pageAssets: latestStats?.assets ?? null,
    pageActions: latestStats?.actions ?? null,
    glbRequests: rep.glbRequests.map((r) => r.url),
    glbRequestCounts: rep.glbRequests.reduce((acc, r) => { acc[r.url] = (acc[r.url] ?? 0) + 1; return acc; }, {}),
    rounds: roundRows.length ? {
      count: roundRows.length,
      first, last,
      glTextureGrowth: first && last ? last.glTexturesLiveAfterExit - first.glTexturesLiveAfterExit : null,
      glBufferGrowth: first && last ? last.glBuffersLiveAfterExit - first.glBuffersLiveAfterExit : null,
      pageTextureGrowth: first && last && first.pageTexturesAfterExit !== null && last.pageTexturesAfterExit !== null
        ? last.pageTexturesAfterExit - first.pageTexturesAfterExit : null,
      rows: roundRows,
    } : null,
    staticEntry: staticEntry ? (() => {
      const pre = rep.probePreShot ?? null;
      const preTexture = pre?.textureEvents?.length ? pre.textureEvents[pre.textureEvents.length - 1] : null;
      const preDraws = pre && preTexture !== null ? (pre.drawFrames ?? []).filter((t) => t > preTexture) : null;
      const lastAsset = pre?.fetches?.length ? Math.max(...pre.fetches.map((f) => f.t)) : null;
      const drawsAfterAssets = pre && lastAsset !== null ? (pre.drawFrames ?? []).filter((t) => t > lastAsset) : null;
      return {
        graph: rep.steps.find((x) => x.step === 'static-entry-result')?.graph ?? null,
        memory: rep.steps.find((x) => x.step === 'static-entry-result')?.memory ?? null,
        delayed: (pre?.fetches ?? []).filter((f) => f.delayed).map((f) => ({ url: f.url, atMs: f.t })),
        pageMilestones: latestStats?.milestones ?? null,
        lastAssetResponseBeforeScreenshotMs: lastAsset,
        drawsAfterAssetsBeforeScreenshot: drawsAfterAssets ? drawsAfterAssets.length : null,
        firstDrawAfterAssetsMs: drawsAfterAssets && drawsAfterAssets.length ? drawsAfterAssets[0] : null,
        redrewAfterAssetsArrived: drawsAfterAssets ? drawsAfterAssets.length > 0 : null,
        lastTextureBeforeScreenshotMs: preTexture,
        drawsAfterUploadBeforeScreenshot: preDraws ? preDraws.length : null,
        firstDrawAfterUploadMs: preDraws && preDraws.length ? preDraws[0] : null,
        redrewAfterContentUpload: preDraws ? preDraws.length > 0 : null,
        screencastFrames: rep.screencast?.frames ?? null,
        screencastFramesAfterAssets: rep.screencast?.framesAfterAssets ?? null,
      };
    })() : null,
    consoleErrors: rep.consoleErrors,
    exceptions: rep.exceptions,
  };
}
