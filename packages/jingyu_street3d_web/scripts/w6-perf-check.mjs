// R3/W6 quality & performance driver. Runs the same scenario against a baseline package and a
// changed package (`--pkg=<package root>`) with the same machine, browser flags and viewport, so
// Before/After raw data stay comparable. It is read-only with respect to the page: a CDP-injected
// probe wraps the page's own requestAnimationFrame(drawFrame) callbacks and WebGL draw calls to
// timestamp actual rendered frames; on v1.8 pages it also collects the page's own 1 Hz stats
// windows (frames/durationMs, raw submit intervals, profile, milestones).
//
//   node scripts/w6-perf-check.mjs --pkg=. --out=<dir> --prefix=before
//        [--scenario=street|home|home-walk|static-entry] [--quality=high|mid|low]
//        [--adaptive=0|1] [--stats=0|1000] [--gpu=swiftshader|d3d11]
//        [--warmup=8000] [--sample=30000] [--width=540] [--height=1200] [--scale=2]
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
const quality = args.quality ?? 'high';
const adaptive = args.adaptive ?? '0';
const stats = args.stats ?? '0';
const gpu = args.gpu ?? 'swiftshader';
const warmupMs = Number(args.warmup ?? 8000);
const sampleMs = Number(args.sample ?? 30000);
const width = Number(args.width ?? 540);
const height = Number(args.height ?? 1200);
const scale = Number(args.scale ?? 2);
const assets = args.assets ?? '1';
const delayCell = args.delayCell ?? '';
const delayMs = Number(args.delayMs ?? 1500);
const tag = args.tag ?? '';
const browser = process.env.EDGE ?? 'C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe';
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
mkdirSync(outDir, { recursive: true });

const { startServer } = await import(pathToFileURL(join(pkg, 'scripts', 'serve.mjs')).href);
const { server, url } = await startServer({ port: 0 });
const isHome = scenario === 'home' || scenario === 'home-walk' || scenario === 'static-entry';
const pageUrl = `${url}web/index.html?demo=1&quality=${quality}&adaptive=${adaptive}`
  + `&stats=${stats}&assets=${assets}`
  + (isHome ? '&home=1&w3=1' : '&street=1');
const port = 9300 + Math.floor(Math.random() * 600);
const profile = join(tmpdir(), `w6-perf-${process.pid}-${Date.now()}`);
const child = spawn(browser, [
  '--headless=new', '--no-first-run', '--no-default-browser-check', '--disable-extensions',
  '--hide-scrollbars', '--mute-audio', `--force-device-scale-factor=${scale}`,
  ...(gpu === 'swiftshader'
    ? ['--use-angle=swiftshader', '--enable-unsafe-swiftshader', '--ignore-gpu-blocklist']
    : ['--ignore-gpu-blocklist', '--enable-gpu', '--use-angle=d3d11']),
  `--user-data-dir=${profile}`, `--window-size=${width},${height}`,
  `--remote-debugging-port=${port}`, pageUrl,
], { stdio: 'ignore', windowsHide: true });

const PROBE = `
globalThis.__probe = { frames: [], drawFrames: [], heap: [], longtasks: [], paint: {}, firstRenderMs: null };
(() => {
  const p = globalThis.__probe;
  let last = 0;
  const tick = (t) => {
    if (last !== 0 && p.frames.length < 60000) p.frames.push(Math.round((t - last) * 100) / 100);
    last = t;
    requestAnimationFrame(tick);
  };
  requestAnimationFrame(tick);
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
  const hookProto = (proto) => {
    if (!proto) return;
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
  };
  hookProto(globalThis.WebGL2RenderingContext && WebGL2RenderingContext.prototype);
  hookProto(globalThis.WebGLRenderingContext && WebGLRenderingContext.prototype);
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
  runId: `${prefix}-${scenario}-${quality}-${gpu}-${tag || Date.now()}`,
  pageUrl, pkg, scenario, quality, adaptiveResolution: adaptive === '1', statsIntervalMs: Number(stats),
  environment: gpu === 'swiftshader' ? 'edge-swiftshader' : 'edge-hardware',
  viewport: { width, height, deviceScaleFactor: scale, theme: 'light' },
  steps: [], consoleErrors: [], exceptions: [], glbRequests: [], pageStats: [], probe: null, summary: null,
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
  writeFileSync(join(outDir, `${prefix}-${scenario}-${quality}${tag ? `-${tag}` : ''}-${name}.png`), Buffer.from(r.data, 'base64'));
};

try {
  let wsUrl = null;
  for (let i = 0; i < 120 && !wsUrl; i += 1) {
    try {
      const list = await (await fetch(`http://127.0.0.1:${port}/json/list`)).json();
      const target = list.find((t) => t.type === 'page' && t.url.startsWith(url));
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
      if (u.endsWith('.glb')) report.glbRequests.push({ url: u.slice(u.lastIndexOf('/') + 1), ts: Math.round(m.params.timestamp * 1000) });
    } else if (m.method === 'Fetch.requestPaused') {
      const u = m.params.request?.url ?? '';
      setTimeout(() => { send('Fetch.continueRequest', { requestId: m.params.requestId }).catch(() => {}); }, delayMs);
      report.steps.push({ step: 'delayed-glb', url: u.slice(u.lastIndexOf('/') + 1), delayMs });
    }
  };
  await send('Page.enable');
  await send('Runtime.enable');
  await send('Network.enable');
  // Force the exact CSS viewport and device pixel ratio (the window-size flag alone can be
  // resized by the headless window manager). The rendered buffer is width×scale × height×scale.
  await send('Emulation.setDeviceMetricsOverride', { width, height, deviceScaleFactor: scale, mobile: false });
  if (delayCell) {
    await send('Fetch.enable', { patterns: [{ urlPattern: `*${delayCell}.glb*`, requestStage: 'Request' }] });
  }
  await send('Page.addScriptToEvaluateOnNewDocument', { source: PROBE });
  await send('Page.navigate', { url: pageUrl });

  const navStart = Date.now();
  const state = async () => {
    const raw = await evaluate(`(() => { const d = globalThis.__street3d; if (!d) return null; const t = d.telemetry ? d.telemetry() : null;
      return JSON.stringify({ scene: d.scene(), counts: d.counts(), interior: d.interior(), profile: d.profile ? d.profile() : null, telemetry: t ? { enabled: t.enabled, milestones: t.milestones } : null }); })()`);
    try { return typeof raw === 'string' ? JSON.parse(raw) : null; } catch { return null; }
  };
  let s = null;
  let readyMs = null;
  for (let i = 0; i < 240; i += 1) {
    s = await state();
    const ok = isHome
      ? s?.scene === 'home' && !!s?.interior?.manifest && !!s?.interior?.currentCell
      : s?.scene === 'street' && (s?.counts?.shown ?? 0) > 0;
    if (ok) { readyMs = Date.now() - navStart; break; }
    await sleep(250);
  }
  report.steps.push({ step: 'scene-ready', readyMs, state: s });
  await sleep(isHome ? 2500 : 1000);
  await shot('ready');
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
    // No input at all: wait for the delayed cell, then check what the page shows by itself.
    startSampler();
    await sleep(Math.max(delayMs + 2500, 4000));
    await pollStats();
    if (sampler !== null) clearInterval(sampler);
    await shot('static');
    const after = await state();
    const info = await evaluate(`(() => { const d = globalThis.__street3d; return d && d.interiorGraph ? JSON.stringify(d.interiorGraph()) : null; })()`);
    report.steps.push({ step: 'static-entry-result', state: after, graph: info ? JSON.parse(info) : null });
    report.probe = await probeData();
    report.pageStats = [...seenWindows.values()];
    report.summary = summarize(report, { staticEntry: true });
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
    report.steps.push({ step: 'sample-end', sampleMs: Date.now() - sampleStart, state: finalState });
    report.summary = summarize(report, { sampleMs: Date.now() - sampleStart });
  }
  const out = join(outDir, `${prefix}-${scenario}-${quality}${tag ? `-${tag}` : ''}.json`);
  writeFileSync(out, JSON.stringify(report, null, 2));
  console.log(JSON.stringify(report.summary, null, 2));
  console.log(`report: ${out}`);
} finally {
  cleanup();
}

async function probeData() {
  const raw = await evaluate('JSON.stringify({ frames: globalThis.__probe.frames, drawFrames: globalThis.__probe.drawFrames, heap: globalThis.__probe.heap, longtasks: globalThis.__probe.longtasks, paint: globalThis.__probe.paint, firstRenderMs: globalThis.__probe.firstRenderMs })');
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
  // Page-emitted v1.8 windows (after only): 30 fps acceptance = drawn frames / active wall time.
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
    staticEntry: staticEntry ? {
      graph: rep.steps.find((x) => x.step === 'static-entry-result')?.graph ?? null,
      delayed: rep.steps.filter((x) => x.step === 'delayed-glb'),
      pageMilestones: latestStats?.milestones ?? null,
    } : null,
    consoleErrors: rep.consoleErrors,
    exceptions: rep.exceptions,
  };
}
