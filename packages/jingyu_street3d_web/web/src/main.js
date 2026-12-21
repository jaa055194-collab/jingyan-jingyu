// Page entry (PROTOCOL.md): connects the host bridge to the three.js street and draws on demand.
// A frame is drawn only while something moves (a camera flight or its damping, residents between
// two presence snapshots, a changed layout), at most 30 per second, and never while paused, hidden
// or without a WebGL context. Written for this package; the renderer, lights, instancing and
// camera framing it drives are adapted from feiyu-room-template (MIT, see CREDITS.md).
import * as THREE from 'three';
import { ACTOR_HEIGHT, ResidentActor } from './actor.js';
import { Bridge, hostTransport } from './bridge.js';
import { CameraRig, overviewView, residentView, villaView, wrap } from './camera.js';
import { createInputController } from './controls.js';
import { createDemoHost } from './demo-host.js';
import { createDoorAuthority, resolveDoorAuthority } from './door-authority.js';
import {
  actionPrecondition, advanceAction, beginAction, cancelAction, createActionState, pendingLabel,
  restoreActionState, settleAction,
} from './fixed-actions.js';
import { buildHome, homeCameraView } from './home.js';
import { SnapshotInterpolator } from './interp.js';
import { moveVector } from './joystick.js';
import { configureLabels } from './label.js';
import { DOOR, VILLA_BOX, assignSlots, localToStreet, plotOf, residentWorldPosition, selectResidents, streetBounds } from './lots.js';
import {
  actionForObject, applyInteraction, createObjectStore, getObject, listObjects, objectFlags,
  objectVisualSpec, playerVisualVisible, preflightPlacement, reasonText, replaceObjects, restoreSafePoint,
} from './objects.js';
import { pickNearest } from './picking.js';
import { createPlayer, reconcilePlayer, rememberPending, stepPlayer } from './player.js';
import {
  PROTOCOL_VERSION, cameraPayload, doorInteractPayload, enterHomePayload, helloPayload, inputPayload, interactPayload, readyPayload, roomChangePayload, statsPayload, summarizeErrors, tapPayload,
  validateDoorState, validateFocus, validateHelloAck, validateHome, validateHomeRoom, validateInteractState, validateLayout, validateObjectStateMessage, validatePlayer, validatePresence, validateTheme, validateVrmModel,
} from './protocol.js';
import { createStage } from './stage.js';
import { adaptRenderScale, QUALITY_PROFILE_VERSION } from './quality.js';
import { createWindowMeter, windowPayload } from './stats.js';
import { buildStreet } from './street.js';
import { buildVilla } from './villa.js';
import { VrmRuntime } from './vrm.js';
import { defaultVrmConfig } from './vrm-model.js';
import { buildInterior } from './interior-build.js';
import {
  createDoorStates, doorLine, doorSpan, interiorWorld, isDoorOpen, loadedCells, passageDoor, roomAt, setDoorTarget, spawnInside, stepDoors, toggleDoor, validateManifest, wallSegments,
} from './interior.js';

const FRAME_MIN_MS = 1000 / 30;
const TAP_SLOP_PX = 10;
const TAP_MAX_MS = 300;
const SHADOW_HEIGHT = 13;
const INPUT_INTERVAL_MS = 200; // at most 5 walking inputs per second
const INTERACT_RANGE = 2.2; // metres to a door or a resident
const FOLLOW_RADIUS = 16;
const FOLLOW_ELEV = 0.62;
const HOME_TARGET_Y = 1.12;
const HOME_ELEV = 0.38;
const DOOR_NAMES = Object.freeze({
  entry: '入户门', ldk_corridor: '客厅—走廊门', bed2: '次卧门', study: '书房门', guestbath: '客卫门',
  laundry: '洗衣房门', master: '主卧门', masterbath: '主卫门', closet: '衣帽间门',
  case_gallery_ldk: '客厅拱门', case_tea_ldk: '茶室拱门', case_foyer_gallery: '门厅拱门', case_tea_foyer: '茶室侧拱门',
});
const REASON_TEXT = Object.freeze({
  indoor_requires_invitation: '需要主人邀请才能进入',
  door_locked: '这扇门现在打不开',
  visit_ended: '拜访已结束',
  visit_timed_out: '拜访已超时',
  invitation_revoked: '邀请已撤销',
  access_revoked: '已没有室内权限',
});

const NOTICE = Object.freeze({
  waiting: '等待宿主',
  webgl: '这台设备无法显示 3D 街区（WebGL 不可用）',
  mismatch: '3D 街区和应用的版本不一致，请更新应用',
  lost: '画面恢复中…',
  failed: '3D 街区出错了，请返回后重试',
});

const container = document.getElementById('stage');
const notice = document.getElementById('notice');
const overviewButton = document.getElementById('overview');
const params = new URLSearchParams(location.search);

const config = { theme: 'light', quality: 'high', maxResidents: 8, statsIntervalMs: 0, adaptiveResolution: true, walk: false, interactions: false, vrm: defaultVrmConfig() };
// The local player (v1.4): walked with the on-screen stick, reported to a host that advertises walk.
const stick = { x: 0, y: 0, active: false, magnitude: 0 };
const stickEl = document.getElementById('stick');
const knobEl = document.getElementById('knob');
const interactEl = document.getElementById('interact');
const hintEl = document.getElementById('hint');
let player = null;
let playerActor = null;
let world = null;
let follow = false;
// Seeded from wall-clock milliseconds so a reloaded page never replays sequence numbers the host
// already accepted for this resident (the host rejects stale intents).
let inputSeq = Date.now();
let lastInput = 0;
let stopInputPending = false;
let wasMoving = false;
// Street and indoor corrections have independent watermarks: a room-change response may use a
// sequence from the host's global walk counter and must not be compared with street corrections.
let lastStreetPlayerSeq = -1;
let lastIndoorPlayerSeq = -1;
const pendingInputs = [];
let selectedTarget = null;
let doorHintOverride = null;
let hintText = '';
let homeResidentSignature = '';
// W5 authoritative interaction state. Presentation context (sit/carry) changes only on a matching
// host receipt or an atomic `home`; object flags/positions come only from full snapshots/receipts.
let objectStore = createObjectStore();
let actionState = createActionState();
let safePoint = null;
let placementGhost = null;
let interactionHint = null; // { text, until, token }
let hintSerial = 0;
let requestSerial = 0;
let interiorYaw = 0;
// A disconnect clears the local seat/hold guess immediately. Object flags stay untouched until a
// new home/object snapshot, but they are not resumed into a pose without an explicit new claim.
let interactionSuspended = false;
let controlGen = null;
const flags = { acked: false, laidOut: false, paused: false, readyPending: false, restoredPending: false };
const villas = new Map(); // spaceId -> { villa, space }; space is the applied layout entry with its slot
const actors = new Map(); // residentId -> ResidentActor, only the residents on screen
const interp = new SnapshotInterpolator();
const perf = { frames: 0, cpuMs: 0, calls: 0, since: 0, cpuPeakMs: 0, callsSum: 0, callsPeak: 0 };
// W6 telemetry: page epoch, render-interval meter, per-entry content milestones and action
// round-trip diagnostics. All of it only records while statsIntervalMs >= 1000 was negotiated;
// with stats off the meter holds no buffers and only cheap timestamp marks remain.
const pageEpoch = performance.now();
const frameMeter = createWindowMeter();
let statsEnabled = false;
let lastStats = null;
let statsSegment = 0;
let statsWindowSeq = 0;
const milestones = {
  pageReadyMs: null, homeReceivedMs: null, shellAttachedMs: null, cellAttachedMs: null,
  firstContentSubmitMs: null, visualConfirmedMs: null, interactiveReadyMs: null,
};
const actions = { submitted: 0, applied: 0, failed: 0, pending: new Map(), samples: [] };

function markMilestone(name, at = performance.now()) {
  if (milestones[name] === null) milestones[name] = Math.round((at - pageEpoch) * 10) / 10;
}

function resetHomeMilestones() {
  for (const key of ['homeReceivedMs', 'shellAttachedMs', 'cellAttachedMs', 'firstContentSubmitMs', 'visualConfirmedMs', 'interactiveReadyMs']) {
    milestones[key] = null;
  }
}

// A new measurement segment starts on pause, hidden, reload/hello, quality change and home entry
// so an interval or frame count never crosses a scene or lifecycle boundary.
function startPerfSegment(at = performance.now()) {
  statsSegment += 1;
  if (statsEnabled) frameMeter.reset(at);
}

function noteActionSubmitted(kind, key = '') {
  if (!statsEnabled) return;
  actions.submitted += 1;
  actions.pending.set(`${kind}:${key}`, performance.now());
  if (actions.pending.size > 32) {
    const oldest = actions.pending.keys().next().value;
    actions.pending.delete(oldest);
    actions.failed += 1;
  }
}

function noteActionApplied(kind, key = '') {
  if (!statsEnabled) return;
  const exact = `${kind}:${key}`;
  let startedAt;
  if (actions.pending.has(exact)) {
    startedAt = actions.pending.get(exact);
    actions.pending.delete(exact);
  } else {
    for (const [k, t] of actions.pending) {
      if (k.startsWith(`${kind}:`)) { startedAt = t; actions.pending.delete(k); break; }
    }
  }
  if (startedAt === undefined) return;
  actions.applied += 1;
  actions.samples.push({ kind, ms: Math.round(Math.max(0, performance.now() - startedAt) * 10) / 10 });
  if (actions.samples.length > 50) actions.samples.shift();
}

function noteActionFailed(kind, key = '') {
  if (!statsEnabled) return;
  const exact = `${kind}:${key}`;
  if (actions.pending.has(exact)) actions.pending.delete(exact);
  else {
    for (const k of actions.pending.keys()) {
      if (k.startsWith(`${kind}:`)) { actions.pending.delete(k); break; }
    }
  }
  actions.failed += 1;
}

// W6: content events of one interior instance. The generation is bumped on every exit, so a late
// shell/cell/fallback event of a disposed interior is ignored. Real content that arrives while the
// on-demand loop is idle (no input, static camera) must still be drawn: redraw and re-fit shadows.
let homeGeneration = 0;

function interiorAssetsListener(generation) {
  return (ev) => {
    if (!ev || typeof ev !== 'object' || generation !== homeGeneration) return;
    if (ev.kind === 'shell') markMilestone('shellAttachedMs');
    if (ev.kind === 'cell' && ev.cellId === currentCell) markMilestone('cellAttachedMs');
    if (sceneMode === 'home' && interior && stage) {
      stage.shadowsDirty();
      requestRender();
    }
  };
}
// Adaptive resolution: frame intervals of consecutive frames, evaluated every two seconds.
const adaptive = { scale: { scale: 1, slow: 0, fast: 0 }, frames: 0, sumMs: 0, since: 0, last: 0 };
const raycaster = new THREE.Raycaster();
const ndc = new THREE.Vector2();
const tmp = new THREE.Vector3();

let bridge = null;
let stage = null;
let street = null;
let home = null;
let homeSnapshot = null;
let sceneMode = 'street';
const homeActors = new Map();
let rig = null;
let bounds = streetBounds([]);
let counts = { shown: 0, culled: 0, unplaced: 0 };
let raf = 0;
let lastFrame = 0;
let statsTimer = null;

// VRM residents (PROTOCOL.md v1.5). The runtime is optional: until it is ready, and whenever it
// reports a fallback, residents are built by the procedural chibi actor instead.
let vrmRuntime = null;
let vrmState = { state: 'loading', source: null, modelId: null, instances: 0, reason: null };
let vrmConfigKey = '';
let vrmStatusSent = '';
let vrmRefreshQueued = false;
const frustum = new THREE.Frustum();
const projection = new THREE.Matrix4();
const viewSphere = new THREE.Sphere();

// Interior cells + doors (PROTOCOL.md v1.6). The manifest is bundled; real per-room GLB meshes are
// a follow-up asset ticket and can replace the procedural cell groups without protocol changes.
const INTERIOR_MANIFEST_URL = new URL('../assets/interior/manifest.json', import.meta.url).href;
let interiorManifest = null;
let interior = null;
let doorStates = null;
let interiorPlayer = null;
let currentCell = null;
let doorAuthority = createDoorAuthority();

// One controller owns every pointer that could move the character. It never touches the camera.
const input = createInputController({ onChange: onInputChange });

function onInputChange(next, reason) {
  Object.assign(stick, next);
  if (knobEl) {
    const k = input.knob;
    knobEl.style.transform = `translate(${k.x}px, ${k.y}px)`;
  }
  if (stick.active && sceneMode === 'street' && !follow) startFollow();
  if (reason && reason !== 'move') {
    if (config.walk) stopInputPending = true;
  }
  requestRender();
  updateHint();
}

function errorText(e) {
  return e && typeof e.message === 'string' ? e.message : String(e);
}

function showNotice(text) {
  notice.textContent = text || '';
  notice.hidden = !text;
}

function lens() {
  return { fov: stage.camera.fov, aspect: stage.camera.aspect };
}

// ?demo=1 runs the synthetic host; ?theme=, ?quality=, ?adaptive=0 and ?vrm= go into its hello-ack.
// ?vrm=0 turns VRM off (chibi A/B), ?vrm=<same-origin path> exercises the host model reference.
function demoConfig() {
  const c = {};
  const theme = params.get('theme');
  const quality = params.get('quality');
  const adaptive = params.get('adaptive');
  const stats = params.get('stats');
  const vrm = params.get('vrm');
  if (theme === 'light' || theme === 'dark') c.theme = theme;
  if (quality === 'high' || quality === 'mid' || quality === 'low') c.quality = quality;
  if (adaptive === '0') c.adaptiveResolution = false;
  // W6 evidence driver: ?stats=1000 turns on the demo host's 1 Hz stats capture.
  if (stats === '1000' || stats === '0') c.statsIntervalMs = Number(stats);
  if (vrm === '0') c.vrm = { enabled: false };
  else if (vrm && vrm !== '1') c.vrm = { url: vrm, modelId: 'demo-local-model' };
  return c;
}

function boot() {
  let transport = hostTransport(window);
  if (!transport && params.get('demo') === '1') {
    const w5 = params.get('w5') === '1';
    // W5 demo only: sessionStorage simulates the host's persisted object snapshot across a page
    // reload. A real host always owns this snapshot; a browser session never drives production.
    const storageKey = 'jingyu-w5-demo-state-v1';
    const readW5 = () => {
      try { return w5 ? JSON.parse(window.sessionStorage.getItem(storageKey) || 'null') : null; } catch { return null; }
    };
    const writeW5 = (state) => {
      try { if (w5) window.sessionStorage.setItem(storageKey, JSON.stringify(state)); } catch { /* private mode */ }
    };
    transport = createDemoHost({
      config: demoConfig(), home: params.get('home') === '1', street: params.get('street') === '1', focus: params.get('focus'),
      w3: params.get('w3') === '1', w5, visitor: params.get('visitor') === '1',
      loadW5: w5 ? readW5 : null, saveW5: w5 ? writeW5 : null,
    });
    if (w5) globalThis.__street3dDemo = transport;
  }
  if (!transport) {
    showNotice(NOTICE.waiting);
    return;
  }
  bridge = new Bridge(transport, { onMessage: handle });
  try {
    stage = createStage(container, { onContextLost, onContextRestored });
  } catch (e) {
    bridge.error('webgl_unavailable', `cannot create a WebGL context: ${errorText(e)}`, { fatal: true });
    showNotice(NOTICE.webgl);
    return;
  }
  configureLabels({ mipmaps: stage.webgl === 2 });
  try {
    street = buildStreet(stage.scene, { theme: config.theme });
    stage.camera.position.set(-60, 60, -40);
    rig = new CameraRig(stage.camera, stage.canvas, { onArrive, onChange: requestRender, onUserMove });
    updateLimits();
    fitShadow();
    bindTaps(stage.canvas);
    bindStick();
    interactEl?.addEventListener('click', onInteract);
    overviewButton.addEventListener('click', flyOverview);
    window.addEventListener('resize', onResize);
    window.addEventListener('pagehide', onPageHide);
    window.addEventListener('blur', onWindowBlur);
    document.addEventListener('visibilitychange', onVisibility);
  } catch (e) {
    bridge.error('internal', `page setup failed: ${errorText(e)}`, { fatal: true });
    showNotice(NOTICE.failed);
    return;
  }
  startVrm(config.vrm);
  loadInteriorManifest();
  bridge.send('hello', helloPayload({ webgl: stage.webgl }));
}

// The bundled interior manifest is optional: without it the legacy single-room home still works.
function loadInteriorManifest() {
  fetch(INTERIOR_MANIFEST_URL, { cache: 'no-store' })
    .then((r) => (r.ok ? r.json() : null))
    .then((raw) => {
      const v = validateManifest(raw);
      if (v.manifest) {
        interiorManifest = v.manifest;
        // The host may open the home before the manifest resolves; upgrade the legacy room then.
        if (sceneMode === 'home' && homeSnapshot && !interior) upgradeHomeToInterior();
      } else if (raw) {
        bridge?.error('bad_payload', `interior manifest: ${summarizeErrors(v.errors)}`);
      }
    })
    .catch(() => { /* keep the legacy home interior */ });
}

// Replace the legacy single-room interior by the multi-cell one once the manifest is available.
function upgradeHomeToInterior() {
  for (const actor of homeActors.values()) actor.dispose();
  homeActors.clear();
  home?.dispose();
  home = null;
  enterInterior();
  // `home` may arrive before the manifest: apply its atomic door/object restore after the upgrade too.
  for (const door of homeSnapshot?.doors ?? []) applyDoorState(door);
  applyHomeInteraction();
  counts = { shown: homeActors.size, culled: 0, unplaced: 0 };
  frameHome({ redraw: true });
}

// ---- host messages ----

function handle(msg) {
  const p = msg.payload ?? {};
  if (msg.type === 'hello-ack') onHelloAck(p, msg.id);
  else if (msg.type === 'layout') onLayout(p, msg.id);
  else if (msg.type === 'presence') onPresence(p, msg.id);
  else if (msg.type === 'pause') onPause();
  else if (msg.type === 'resume') onResume();
  else if (msg.type === 'theme') onTheme(p, msg.id);
  else if (msg.type === 'focus') onFocus(p, msg.id);
  else if (msg.type === 'home') onHome(p, msg.id);
  else if (msg.type === 'home-room') onHomeRoom(p, msg.id);
  else if (msg.type === 'home-exit') onHomeExit();
  else if (msg.type === 'player') onPlayer(p, msg.id);
  else if (msg.type === 'vrm-model') onVrmModel(p, msg.id);
  else if (msg.type === 'door-state') onDoorState(p, msg.id);
  else if (msg.type === 'home-presence') onHomePresence(p, msg.id);
  else if (msg.type === 'object-state') onObjectState(p, msg.id);
  else if (msg.type === 'interact-state') onInteractState(p, msg.id);
}

function reportErrors(errors, ref) {
  if (errors.length > 0) bridge.error('bad_payload', summarizeErrors(errors), { ref });
}

// ---- VRM residents (PROTOCOL.md v1.5) ----

// Applies a validated vrm config; repeated identical configs are ignored so hello-ack replay and
// a following vrm-model message do not restart the model load.
function applyVrmConfig(vrmConfig) {
  if (!stage) return;
  const next = { ...defaultVrmConfig(), ...(vrmConfig ?? {}) };
  const key = JSON.stringify(next);
  if (key === vrmConfigKey) return;
  vrmConfigKey = key;
  startVrm(next);
}

function startVrm(vrmConfig) {
  if (!vrmRuntime) vrmRuntime = new VrmRuntime({ onStatus: onVrmStatus, onResidentChanged: rebuildHomeActor });
  vrmRuntime.configure(vrmConfig).then(() => {
    requestRender();
  }).catch((e) => {
    // configure never rejects by design; this only guards a bug in the runtime itself.
    bridge?.error('internal', `VRM setup failed: ${errorText(e)}`);
  });
}

function onVrmStatus(status) {
  vrmState = status;
  sendVrmStatus();
  // Rebuild residents from the new availability on the next microtask: createAvatar can fail
  // synchronously and change the state again, and rebuilding from inside a refresh would recurse.
  if (vrmRefreshQueued) return;
  vrmRefreshQueued = true;
  queueMicrotask(() => {
    vrmRefreshQueued = false;
    refreshAllAvatars();
    requestRender();
  });
}

function sendVrmStatus() {
  if (!bridge || bridge.dead || !flags.acked) return;
  const key = `${vrmState.state}|${vrmState.source ?? ''}|${vrmState.modelId ?? ''}|${vrmState.reason ?? ''}|${vrmState.instances}`;
  if (key === vrmStatusSent) return;
  vrmStatusSent = key;
  bridge.send('vrm', {
    state: vrmState.state,
    source: vrmState.source ?? null,
    modelId: vrmState.modelId ?? null,
    instances: vrmState.instances,
    ...(vrmState.reason ? { reason: vrmState.reason } : {}),
  });
}

function onVrmModel(payload, ref) {
  if (payload === null || typeof payload !== 'object' || Array.isArray(payload)) {
    bridge.error('bad_payload', 'vrm-model is not an object', { ref });
    return;
  }
  const r = validateVrmModel(payload, { baseUrl: location.href });
  reportErrors(r.errors, ref);
  if (r.errors.length > 0) return; // keep the current model on a malformed switch
  applyVrmConfig(r.vrm);
}

// The one place residents are built: VRM when the runtime is ready, the procedural chibi otherwise.
function createResidentActor(opts) {
  if (vrmRuntime?.available()) {
    const actor = vrmRuntime.createAvatar(opts);
    if (actor) return actor;
  }
  return new ResidentActor(opts);
}

function refreshAllAvatars() {
  refreshResidents();
  refreshHomeActors();
  refreshPlayerVisual();
}

function refreshPlayerVisual() {
  if (!player || !stage) return;
  const old = playerActor;
  if (old) old.dispose();
  playerActor = createResidentActor({ id: 'local-player', spaceId: 'street', role: 'self', label: '我' });
  // A VRM status refresh may arrive after entering the interior. Never hide the local player
  // there: use its authoritative indoor position/pose instead of the street prediction.
  const inside = sceneMode === 'home' && !!interiorPlayer;
  const position = inside ? interiorPlayer : player;
  playerActor.group.visible = playerVisualVisible(sceneMode, !!interiorPlayer);
  playerActor.update({
    x: position.x, y: 0, z: position.z,
    motion: inside ? actionState.pose : 'idle',
    ...(inside ? { yaw: interiorYaw } : {}),
  }, 0);
  stage.scene.add(playerActor.group);
}

function refreshHomeActors() {
  if (!homeSnapshot) return;
  for (const actor of homeActors.values()) actor.dispose();
  homeActors.clear();
  addHomeActors();
}

function onPageHide() {
  interactionSuspended = true;
  cancelPendingInteraction('disconnect', { clearContext: true, notify: false });
  input.suspend('pagehide');
  vrmRuntime?.dispose();
  vrmRuntime = null;
}

function onWindowBlur() {
  input.suspend('blur');
  requestRender();
}

function onHelloAck(p, ref) {
  const r = validateHelloAck(p, { baseUrl: location.href });
  if (!r.compatible) {
    bridge.error('protocol_mismatch', `host protocol ${String(p.v)} is not 1.x`, { fatal: true, ref });
    stopFrames();
    startStats(0);
    stage.canvas.style.visibility = 'hidden';
    overviewButton.hidden = true;
    showNotice(NOTICE.mismatch);
    return;
  }
  reportErrors(r.errors, ref);
  Object.assign(config, r.config);
  flags.acked = true;
  stage.setQuality(config.quality);
  interior?.setQuality?.(config.quality);
  resetAdaptive();
  if (!config.adaptiveResolution) stage.setRenderScale(1);
  applyTheme(config.theme);
  applyVrmConfig(config.vrm);
  sendVrmStatus();
  startStats(config.statsIntervalMs);
  refreshResidents();
  reframe(true);
  requestRender();
}

function onLayout(p, ref) {
  const r = validateLayout(p);
  if (r.spaces) applyLayout(r.spaces);
  reportErrors(r.errors, ref);
}

// The layout is the whole street: spaces missing from it are removed. A higher version rebuilds a
// villa, the same version only moves and relabels it, and a lower version is ignored.
function applyLayout(spaces) {
  const entries = spaces.map((s) => {
    const rec = villas.get(s.spaceId);
    return rec && s.version < rec.space.version ? { ...rec.space, index: s.index, stale: true } : s;
  });
  const slots = assignSlots(entries);
  const keep = new Set();
  for (const e of entries) {
    const slot = slots.get(e.spaceId);
    if (slot === undefined) continue;
    keep.add(e.spaceId);
    let rec = villas.get(e.spaceId);
    if (!rec || (!e.stale && e.version > rec.space.version)) {
      rec?.villa.dispose();
      const villa = buildVilla({ ...e, slot }, { theme: config.theme });
      villa.group.visible = sceneMode === 'street';
      stage.scene.add(villa.group);
      rec = { villa, space: null };
      villas.set(e.spaceId, rec);
    } else if (!e.stale) {
      rec.villa.setLabel(e.label, e.relation);
    }
    rec.space = { ...(e.stale ? rec.space : e), slot };
    place(rec.villa, slot);
  }
  for (const [id, rec] of villas) {
    if (keep.has(id)) continue;
    rec.villa.dispose();
    villas.delete(id);
  }
  bounds = streetBounds([...villas.values()].map((r) => r.space.slot));
  world = playerWorld();
  ensurePlayer();
  rig.setBounds(bounds);
  fitShadow();
  const first = !flags.laidOut;
  flags.laidOut = true;
  if (first) flags.readyPending = true;
  refreshResidents();
  reframe(first);
  syncButton();
  requestRender();
}

function place(villa, slot) {
  const p = plotOf(slot);
  villa.slot = slot;
  villa.group.position.set(p.x, 0, p.z);
  villa.group.rotation.y = p.theta;
}

// The orbit target may wander 12 m past the street, and the zoom out to 1.5 times the overview.
function updateLimits() {
  rig.setBounds(bounds, { maxDistance: Math.max(150, overviewView(bounds, lens()).radius * 1.5) });
}

function fitShadow() {
  stage.fitShadow({ minX: bounds.minX - 3, maxX: bounds.maxX + 3, minZ: bounds.minZ, maxZ: bounds.maxZ }, SHADOW_HEIGHT);
}

function onPresence(p, ref) {
  const r = validatePresence(p);
  if (!r.residents) {
    reportErrors(r.errors, ref);
    return;
  }
  const now = performance.now();
  const changes = interp.ingest(r.t, r.residents, now);
  reportErrors(r.errors, ref);
  if (!changes) return; // t did not increase: the whole message is dropped
  const swapped = refreshResidents();
  // The host repeats presence at its poll rate even when nobody moves. Draw only when this
  // message can change the picture, so an idle street draws no frames.
  if (changes.changed || swapped || !interp.settledAt(actors.keys(), now)) requestRender();
}

// Keeps an actor for each resident that fits the on-screen limit (PROTOCOL.md section 6).
// The actor is rebuilt when the VRM availability changes, so the same resident switches between a
// VRM instance and the procedural chibi without restarting the page.
// Returns whether any actor was added or removed.
function refreshResidents() {
  if (!rig) return false;
  let swapped = false;
  const wantVrm = !!vrmRuntime?.available();
  const focusSpaceId = rig.mode === 'villa' || rig.mode === 'resident' ? rig.spaceId : null;
  const sel = selectResidents(interp.metas(), {
    maxResidents: config.maxResidents,
    isPlaced: (spaceId) => villas.has(spaceId),
    focusSpaceId,
  });
  counts = { shown: sel.shown.length, culled: sel.culled.length, unplaced: sel.unplaced.length };
  // The local player stands in for the host-driven self resident while walking is on.
  const shown = new Set(player ? sel.shown.filter((id) => interp.meta(id)?.role !== 'self') : sel.shown);
  counts = { shown: shown.size, culled: sel.culled.length + (sel.shown.length - shown.size), unplaced: sel.unplaced.length };
  for (const [id, actor] of actors) {
    const meta = interp.meta(id);
    const rightKind = wantVrm ? actor.visual === 'vrm' : actor.visual !== 'vrm';
    if (shown.has(id) && meta && rightKind && actor.matches(meta)) continue;
    actor.dispose();
    actors.delete(id);
    swapped = true;
  }
  for (const id of shown) {
    if (actors.has(id)) continue;
    const meta = interp.meta(id);
    const actor = createResidentActor({ id, spaceId: meta.spaceId, role: meta.role, label: meta.label ?? '' });
    actor.group.visible = sceneMode === 'street';
    // Place the actor at its interpolated position right away; a resident focus (or a tap) before
    // the first animation frame must not see the default origin.
    const sampleNow = performance.now();
    const s = interp.sample(id, sampleNow);
    if (s) {
      const rec = villas.get(s.spaceId);
      const w = residentWorldPosition(s, rec?.space.slot ?? null);
      actor.group.userData.spaceId = s.spaceId;
      actor.update({ x: w.x, y: w.y, z: w.z, motion: s.motion }, 0);
    }
    actors.set(id, actor);
    stage.scene.add(actor.group);
    swapped = true;
  }
  return swapped;
}

function onPause() {
  flags.paused = true;
  // Explicit disconnect/pause releases the page's seat and hold prediction immediately. The host
  // keeps a 30s visit reconnect window, but a seat is never resumed without a new claim.
  interactionSuspended = true;
  cancelPendingInteraction('disconnect', { clearContext: true, notify: true });
  stopFrames();
  interp.clear(performance.now());
  updateHint();
}

function onResume() {
  flags.paused = false;
  lastFrame = 0;
  requestRender();
}

function onTheme(p, ref) {
  const r = validateTheme(p);
  if (!r.mode) {
    reportErrors(r.errors, ref);
    return;
  }
  config.theme = r.mode;
  applyTheme(r.mode);
  requestRender();
}

function applyTheme(mode) {
  stage.setTheme(mode);
  street.setTheme(mode);
  home?.setTheme(mode);
  for (const { villa } of villas.values()) villa.setTheme(mode);
  document.body.classList.toggle('theme-dark', mode === 'dark');
}

function onFocus(p, ref) {
  const r = validateFocus(p);
  if (!r.focus) {
    reportErrors(r.errors, ref);
    return;
  }
  const { kind, id } = r.focus;
  if (kind === 'overview') {
    flyOverview();
  } else if (kind === 'villa') {
    if (!flyVilla(id)) bridge.error('bad_payload', `focus: space ${id} is not on the street`, { ref });
  } else {
    const actor = actors.get(id);
    if (!actor) {
      bridge.error('bad_payload', `focus: resident ${id} is not on screen`, { ref });
      return;
    }
    follow = false;
    rig.stopChase();
    rig.flyTo(residentView(actor.group.position, rig.view.az), { mode: 'resident', spaceId: actor.group.userData.spaceId, id });
    syncButton();
    requestRender();
  }
}

// ---- own-home interior ----

function setStreetVisible(visible) {
  street.group.visible = visible;
  for (const { villa } of villas.values()) villa.group.visible = visible;
  for (const actor of actors.values()) actor.group.visible = visible;
  if (playerActor) playerActor.group.visible = visible;
  setControlsVisible(visible && !!player);
}

function setControlsVisible(visible) {
  if (stickEl) stickEl.hidden = !visible;
  if (interactEl) interactEl.hidden = !visible;
  input.setEnabled(visible);
  if (!visible) {
    if (hintEl) hintEl.hidden = true;
    hintText = '';
  } else {
    updateHint();
  }
}

function setHint(text) {
  if (!hintEl) return;
  const next = text || '';
  if (next === hintText) return;
  hintText = next;
  hintEl.textContent = next;
  hintEl.hidden = !next;
}

// ---- W5 fixed-action presentation helpers ----

const ROOM_NAMES = Object.freeze({
  ldk: '客厅', corridor: '走廊', bed2: '次卧', study: '书房', guestbath: '客卫', laundry: '洗衣房',
  master: '主卧', masterbath: '主卫', closet: '衣帽间', gallery: '画廊', foyer: '门厅', tea: '茶室',
});
const FURNITURE_NAMES = Object.freeze({
  LivingArmchair: '扶手椅', DineChairS0: '餐椅', PlantLivingNE: '花盆', PlantLivingNW: '花盆',
  CoffeeTable: '圆茶几', LivingSideTable: '边桌', Stool0: '吧凳', Stool1: '吧凳', Stool2: '吧凳',
});

function objectLabel(object) {
  if (!object) return '物件';
  if (object.kind === 'light') return `${ROOM_NAMES[object.roomId] ?? '房间'}的灯`;
  const furnitureId = object.objectId.startsWith('furn:') ? object.objectId.slice(5) : object.objectId;
  return FURNITURE_NAMES[furnitureId] ?? (object.kind === 'seat' ? '座椅' : '物件');
}

function interactionActionFor(object) {
  return actionForObject(object, {
    seatedObjectId: actionState.seatedObjectId,
    heldObjectId: actionState.heldObjectId,
    allowedInteractions: homeSnapshot?.visitor ? homeSnapshot.allowedInteractions : null,
  });
}

function interactionScopeAllowed(action) {
  if (!homeSnapshot?.visitor) return true;
  const scope = action.startsWith('light.') ? 'light' : action.startsWith('seat.') ? 'seat' : 'item';
  return Array.isArray(homeSnapshot.allowedInteractions) && homeSnapshot.allowedInteractions.includes(scope);
}

function objectContext() {
  const objects = listObjects(objectStore);
  const seat = objects.find((o) => o.kind === 'seat' && o.occupiedBySelf === true);
  // A movable chair is a seat by kind but can still be carried like an item.
  const held = objects.find((o) => o.heldBySelf === true && o.state === 'held');
  return { seatedObjectId: seat?.objectId ?? null, heldObjectId: held?.objectId ?? null };
}

function setInteractionNotice(text, ms = 3200) {
  if (!text) { interactionHint = null; return; }
  const token = ++hintSerial;
  interactionHint = { text, until: performance.now() + ms, token };
  setTimeout(() => {
    if (interactionHint?.token === token) {
      interactionHint = null;
      updateHint();
      requestRender();
    }
  }, ms + 30);
}

function syncInteractionVisuals() {
  if (!interior || !interiorManifest) return;
  const selectedId = selectedTarget?.kind === 'object' ? selectedTarget.id : null;
  const actor = interiorPlayer ? { x: interiorPlayer.x, z: interiorPlayer.z, yaw: interiorYaw } : null;
  interior.setInteractionObjects(listObjects(objectStore), { selectedId, heldId: actionState.heldObjectId, actor });
  interior.setGhost(placementGhost);
}

function landInteriorActor(landing) {
  if (!landing || !interiorPlayer || !interior || !interiorManifest) return;
  if (landing.roomId && landing.roomId !== currentCell && interiorManifest.rooms.some((room) => room.id === landing.roomId)) {
    setCell(landing.roomId, { report: false });
  }
  interiorPlayer.x = landing.x;
  interiorPlayer.z = landing.z;
  interiorPlayer.moving = false;
  if (Number.isFinite(landing.yaw)) interiorYaw = landing.yaw;
  if (playerActor) {
    playerActor.update({ x: interiorPlayer.x, y: 0, z: interiorPlayer.z, motion: actionState.pose, yaw: interiorYaw }, 0);
  }
}

function cancelPendingInteraction(reason, { clearContext = false, notify = true } = {}) {
  const hadPending = !!actionState.pending;
  if (hadPending) noteActionFailed('interact', actionState.pending.requestId);
  if (hadPending || clearContext) {
    actionState = cancelAction(actionState, reason, { clearContext });
    placementGhost = null;
    interior?.setGhost(null);
    syncInteractionVisuals();
    if (notify) setInteractionNotice(reasonText(reason));
  }
}

function actionLabelFor(action, object) {
  if (action === 'light.toggle') return object?.state === 'on' ? '关灯' : '开灯';
  if (action === 'seat.sit') return '坐下';
  if (action === 'seat.stand') return '起身';
  if (action === 'item.pick') return '拿起';
  if (action === 'item.place') return '放下';
  if (object?.kind === 'seat' && object.state === 'occupied') return '座位已有人';
  if (object?.state === 'held') return '物件被拿起';
  return '不可用';
}

function updateInteractionButton() {
  if (!interactEl) return;
  let label = '互动';
  let disabled = bridge?.dead === true || interactionSuspended;
  if (actionState.pending) {
    label = pendingLabel(actionState.pending.action);
    disabled = true;
  } else if (actionState.seatedObjectId) {
    label = '起身';
  } else if (actionState.heldObjectId) {
    label = '放下';
  } else if (selectedTarget?.kind === 'object') {
    const object = getObject(objectStore, selectedTarget.id);
    const action = interactionActionFor(object);
    label = actionLabelFor(action, object);
    if (!action || !config.interactions) disabled = true;
  }
  if (interactEl.textContent !== label) interactEl.textContent = label;
  interactEl.disabled = disabled;
}

function applyHomeInteraction() {
  if (!homeSnapshot) return;
  objectStore = createObjectStore();
  objectStore = replaceObjects(objectStore, {
    objects: homeSnapshot.objects ?? [],
    layoutVersion: homeSnapshot.layoutVersion ?? 0,
    generation: homeSnapshot.generation ?? 0,
  }).store;
  safePoint = restoreSafePoint(homeSnapshot.safePoint, null);
  controlGen = homeSnapshot.controlGen ?? null;
  interactionSuspended = false;
  actionState = restoreActionState(objectContext());
  placementGhost = null;
  interior?.setGhost(null);
  if (actionState.seatedObjectId) {
    const seat = getObject(objectStore, actionState.seatedObjectId);
    if (seat && seat.roomId === currentCell && Number.isFinite(seat.x) && Number.isFinite(seat.z)) {
      landInteriorActor({ roomId: seat.roomId, x: seat.x, z: seat.z, yaw: seat.yaw ?? interiorYaw });
    }
  } else if (playerActor && interiorPlayer) {
    playerActor.update({ x: interiorPlayer.x, y: 0, z: interiorPlayer.z, motion: actionState.pose, yaw: interiorYaw }, 0);
  }
  syncInteractionVisuals();
}

function reconcileObjectContext() {
  if (actionState.pending || interactionSuspended) return;
  const context = objectContext();
  let seated = actionState.seatedObjectId;
  let held = actionState.heldObjectId;
  if (seated && !context.seatedObjectId) seated = null;
  if (held && !context.heldObjectId) held = null;
  if (seated !== actionState.seatedObjectId || held !== actionState.heldObjectId) {
    actionState = restoreActionState({ seatedObjectId: seated, heldObjectId: held });
  }
}

function clearHome() {
  // Invalidate this interior's callbacks before anything is disposed.
  homeGeneration += 1;
  input.clear('home');
  follow = false;
  rig?.stopChase();
  pendingInputs.length = 0;
  lastStreetPlayerSeq = -1;
  lastIndoorPlayerSeq = -1;
  doorAuthority = createDoorAuthority();
  homeResidentSignature = '';
  selectedTarget = null;
  doorHintOverride = null;
  objectStore = createObjectStore();
  actionState = createActionState();
  safePoint = null;
  placementGhost = null;
  interactionHint = null;
  interactionSuspended = false;
  controlGen = null;
  interiorYaw = 0;
  for (const actor of homeActors.values()) actor.dispose();
  homeActors.clear();
  home?.dispose();
  home = null;
  interior?.dispose();
  interior = null;
  doorStates = null;
  interiorPlayer = null;
  currentCell = null;
  homeSnapshot = null;
  vrmRuntime?.residentModels.clear();
}

// Camera framing for one interior cell (or the legacy single room). The interior follows the
// player with a room-constrained, occlusion-aware third-person camera; the legacy room keeps the
// original fixed view.
function frameHome({ redraw = false, resetCamera = false } = {}) {
  if (!homeSnapshot) return;
  if (interior && currentCell) {
    const room = interiorManifest.rooms.find((r) => r.id === currentCell);
    if (room) {
      stage.camera.fov = 60;
      stage.camera.updateProjectionMatrix();
      stage.fitShadow({ minX: room.minX, maxX: room.maxX, minZ: room.minZ, maxZ: room.maxZ }, 3.2);
      stage.shadowsDirty();
      startInteriorChase(resetCamera);
      if (redraw) flags.readyPending = true;
      overviewButton.hidden = true;
      requestRender();
      return;
    }
  }
  if (!home) return;
  follow = false;
  rig.stopChase();
  rig.setBounds({ minX: -0.5, maxX: 0.5, minZ: 0.2, maxZ: 1.2 }, { margin: 0, maxDistance: 6 });
  const view = homeCameraView(lens());
  stage.camera.fov = view.fov;
  stage.camera.updateProjectionMatrix();
  rig.jumpTo(view, { mode: 'home', spaceId: homeSnapshot.space.spaceId, quiet: true });
  stage.fitShadow({ minX: -4.5, maxX: 4.5, minZ: -4.5, maxZ: 4.5 }, 3.2);
  stage.shadowsDirty();
  if (redraw) flags.readyPending = true;
  overviewButton.hidden = true;
  requestRender();
}

function onHome(p, ref) {
  const r = validateHome(p);
  reportErrors(r.errors, ref);
  if (!r.home) return;
  clearHome();
  resetHomeMilestones();
  markMilestone('homeReceivedMs');
  startPerfSegment();
  noteActionApplied('enter-home');
  homeSnapshot = r.home;
  syncRoomModels(homeSnapshot.residents);
  sceneMode = 'home';
  setStreetVisible(false);
  if (interiorManifest) {
    enterInterior();
    // Atomic re-entry restore: the host may include the current door/object/safePoint state in `home`.
    for (const door of r.home.doors ?? []) applyDoorState(door);
    applyHomeInteraction();
  } else {
    home = buildHome(r.home.space, { theme: config.theme, roomId: r.home.roomId });
    stage.scene.add(home.group);
    addHomeActors();
  }
  counts = { shown: homeActors.size, culled: 0, unplaced: 0 };
  flags.laidOut = true;
  frameHome({ redraw: true, resetCamera: true });
  updateHint();
  requestRender();
}

// Multi-cell interior: build the procedural cells/doors, spawn the player just inside the entry
// door and load the entry cell plus its neighbours.
function enterInterior() {
  doorStates = createDoorStates(interiorManifest);
  doorAuthority = createDoorAuthority();
  const entry = interiorManifest.doors.find((d) => d.connects.includes('outside')) ?? interiorManifest.doors[0];
  const defaultCell = entry.connects.find((c) => c !== 'outside') ?? interiorManifest.rooms[0].id;
  // Host-selected room first, then the recovered safe point's room; ?cell= is an explicit
  // demo/evidence override only (the real host never needs a page-side room hint).
  const safe = restoreSafePoint(homeSnapshot?.safePoint, null);
  const requested = [params.get('cell'), safe?.roomId, safe?.cellId, homeSnapshot?.roomId].find((id) => interiorManifest.rooms.some((r) => r.id === id));
  currentCell = requested ?? defaultCell;
  // W6: the real spawn room is known before the interior is built, so its first cell set is
  // planned once (no "first manifest room, then the real room" double load).
  const generation = homeGeneration;
  interior = buildInterior(interiorManifest, doorStates, {
    theme: config.theme,
    useAssets: params.get('assets') !== '0',
    initialCell: currentCell,
    quality: config.quality,
    onAssets: interiorAssetsListener(generation),
  });
  stage.scene.add(interior.group);
  const startDoor = interiorManifest.doors.find((d) => d.openDeg !== null && d.connects.includes(currentCell) && !d.connects.includes('outside'))
    ?? interiorManifest.doors.find((d) => d.connects.includes(currentCell));
  const doorSpawn = startDoor ? spawnInside(interiorManifest, startDoor, currentCell) : spawnInside(interiorManifest, entry, currentCell);
  const safeHere = safe && Number.isFinite(safe.x) && Number.isFinite(safe.z)
    && (!safe.roomId || safe.roomId === currentCell) && (!safe.cellId || safe.cellId === currentCell);
  const spawn = safeHere ? { x: safe.x, z: safe.z } : doorSpawn;
  interiorYaw = safeHere && Number.isFinite(safe.yaw) ? safe.yaw : 0;
  interiorPlayer = createPlayer(spawn.x, spawn.z);
  if (playerActor) {
    playerActor.group.visible = true;
    playerActor.update({ x: spawn.x, y: 0, z: spawn.z, motion: 'idle', yaw: interiorYaw }, 0);
  }
  addHomeActors();
  setControlsVisible(true);
  syncInteractionVisuals();
}

// Switch the active cell (door passage or home-room); clear held input so it cannot carry across
// rooms, reload cells and reframe the camera. `reposition` moves the player into the new room (a
// host-requested home-room switch); walking through a doorway already put the player there.
function setCell(roomId, { report = true, reposition = false } = {}) {
  if (!interior || !interiorManifest.rooms.some((r) => r.id === roomId)) return false;
  input.clear('room_switch');
  selectedTarget = null;
  doorHintOverride = null;
  pendingInputs.length = 0;
  if (actionState.pending) cancelPendingInteraction('pause', { notify: true });
  placementGhost = null;
  currentCell = roomId;
  interior.setCells(loadedCells(interiorManifest, roomId));
  interior.setSelectedObject(null);
  interior.setGhost(null);
  if (reposition && interiorPlayer) {
    const room = interiorManifest.rooms.find((r) => r.id === roomId);
    const anchor = interiorManifest.anchors?.rooms?.[roomId];
    let point = anchor;
    if (!point && room) {
      const door = interiorManifest.doors.find((d) => d.connects.includes(roomId));
      point = door ? spawnInside(interiorManifest, door, roomId) : { x: (room.minX + room.maxX) / 2, z: (room.minZ + room.maxZ) / 2 };
    }
    if (point) {
      interiorPlayer.x = point.x;
      interiorPlayer.z = point.z;
      interiorPlayer.moving = false;
      if (playerActor) playerActor.update({ x: point.x, y: 0, z: point.z, motion: 'idle' }, 0);
    }
  }
  if (report && bridge && !bridge.dead) bridge.send('room-change', roomChangePayload({ roomId }));
  frameHome({ redraw: true, resetCamera: true });
  return true;
}

// Positions home residents: self is the local player inside the multi-cell interior, so only the
// other residents/own AIs are drawn as actors. Coordinates are room-local in the host frame; keep
// them when they fall inside the loaded current room, otherwise place them safely inside it.
function placeHomeResident(resident, room) {
  if (!room) return { x: Math.min(3, Math.max(-3, resident.x)), z: Math.min(3, Math.max(-3, resident.z)) };
  const inside = resident.x >= room.minX + 0.5 && resident.x <= room.maxX - 0.5
    && resident.z >= room.minZ + 0.5 && resident.z <= room.maxZ - 0.5;
  if (inside) return { x: resident.x, z: resident.z };
  return {
    x: Math.min(room.maxX - 0.6, Math.max(room.minX + 0.6, (room.minX + room.maxX) / 2 + resident.x * 0.3)),
    z: Math.min(room.maxZ - 0.6, Math.max(room.minZ + 0.6, (room.minZ + room.maxZ) / 2 + resident.z * 0.3)),
  };
}

// The home residents (own_ai / self in the legacy room) use the same VRM-or-chibi factory.
function addHomeActors() {
  if (!homeSnapshot) return;
  const parent = interior ? interior.group : home?.group;
  if (!parent) return;
  const room = interiorManifest?.rooms.find((r) => r.id === currentCell);
  for (const resident of homeSnapshot.residents) {
    if (interior && resident.role === 'self') continue;
    if (interior && homeSnapshot.viewerId && resident.residentId === homeSnapshot.viewerId) continue;
    if (homeActors.has(resident.residentId)) continue;
    const actor = createResidentActor({
      id: resident.residentId,
      spaceId: resident.spaceId,
      role: resident.role,
      label: resident.label ?? '',
    });
    const { x, z } = placeHomeResident(resident, room);
    const position = { x, y: 0, z, motion: resident.motion ?? 'idle' };
    actor.group.position.set(x, 0, z);
    actor.group.userData.spaceId = resident.spaceId;
    actor.update(position, 0);
    homeActors.set(resident.residentId, actor);
    parent.add(actor.group);
  }
}

// Updates home residents from a host `home-presence` snapshot without rebuilding the room:
// existing actors move to their new cell-local positions, removed residents are disposed.
function rebuildHomeActor(id) {
  if (!homeSnapshot || sceneMode !== 'home') return;
  const previous = homeActors.get(id);
  if (!previous) return;
  previous.dispose();
  homeActors.delete(id);
  applyHomeResidents(homeSnapshot.residents);
}

function syncRoomModels(residents) {
  vrmRuntime?.residentModels.applyPresence(residents, (ref, signal) =>
    vrmRuntime.loadRoomModel(ref, signal));
}

function applyHomeResidents(list) {
  if (!homeSnapshot || sceneMode !== 'home') return;
  const parent = interior ? interior.group : home?.group;
  if (!parent) return;
  const room = interior && currentCell ? interiorManifest.rooms.find((r) => r.id === currentCell) : null;
  const keep = new Set();
  for (const resident of list) {
    if (interior && resident.role === 'self') continue;
    if (interior && homeSnapshot.viewerId && resident.residentId === homeSnapshot.viewerId) continue;
    keep.add(resident.residentId);
    const { x, z } = placeHomeResident(resident, room);
    let actor = homeActors.get(resident.residentId);
    if (!actor) {
      actor = createResidentActor({ id: resident.residentId, spaceId: resident.spaceId, role: resident.role, label: resident.label ?? '' });
      actor.group.userData.spaceId = resident.spaceId;
      homeActors.set(resident.residentId, actor);
      parent.add(actor.group);
    }
    actor.update({ x, y: 0, z, motion: resident.motion ?? 'idle' }, 0);
  }
  for (const [id, actor] of [...homeActors]) {
    if (keep.has(id)) continue;
    actor.dispose();
    homeActors.delete(id);
  }
  counts = { shown: homeActors.size, culled: 0, unplaced: 0 };
  requestRender();
}

function onHomePresence(p, ref) {
  if (sceneMode !== 'home') return;
  const r = validatePresence({ t: Number.isFinite(p?.t) ? p.t : 1, residents: p?.residents });
  reportErrors(r.errors, ref);
  if (!r.residents) return;
  const residentRoles = homeSnapshot?.visitor ? ['self', 'own_ai', 'friend', 'visitor'] : ['self', 'own_ai'];
  const residents = r.residents
    .filter((resident) => resident.spaceId === homeSnapshot?.space.spaceId && residentRoles.includes(resident.role))
    .slice(0, config.maxResidents);
  const signature = residents.map((r) => `${r.residentId}|${r.role}|${r.label ?? ''}|${r.x.toFixed(2)}|${r.z.toFixed(2)}|${r.motion}`).join(';');
  const projected = JSON.stringify([signature, residents.map(r => r.publicVrm ?? null)]);
  if (projected === homeResidentSignature) return;
  homeResidentSignature = projected;
  if (homeSnapshot) homeSnapshot = { ...homeSnapshot, residents };
  syncRoomModels(residents);
  applyHomeResidents(residents);
}

function onHomeRoom(p, ref) {
  const r = validateHomeRoom(p);
  if (!r.roomId) {
    reportErrors(r.errors, ref);
    return;
  }
  if (interior) {
    if (r.roomId === currentCell) {
      // The host/client may echo a room change the page already made. Re-anchoring the player
      // here would teleport it back to the room centre, so an already-current cell is a no-op.
      updateHint();
      requestRender();
      return;
    }
    if (!setCell(r.roomId, { report: false, reposition: true })) {
      bridge.error('bad_payload', `home-room: room ${r.roomId} is not an interior cell`, { ref });
    }
    return;
  }
  if (!home) {
    reportErrors(r.errors, ref);
    return;
  }
  if (!home.setRoom(r.roomId)) {
    bridge.error('bad_payload', `home-room: room ${r.roomId} is not in the own home`, { ref });
    return;
  }
  frameHome({ redraw: true });
}

function onHomeExit() {
  if (sceneMode !== 'home') return;
  clearHome();
  sceneMode = 'street';
  stage.camera.fov = 50;
  stage.camera.updateProjectionMatrix();
  setStreetVisible(true);
  if (playerActor && player) playerActor.update({ x: player.x, y: 0, z: player.z, motion: 'idle' }, 0);
  updateLimits();
  fitShadow();
  stage.shadowsDirty();
  flags.readyPending = flags.laidOut;
  reframe(true);
  refreshResidents();
  syncButton();
  requestRender();
}

// Applies one host-authoritative door object. Revisions are per door and monotonic; a lower
// revision is a stale echo. `locked` is a denial hint: it restores the last authoritative
// open/closed target (the host leaves the object untouched), so an optimistic local toggle can
// never leave the panel/collision wrong. `pendingClose` keeps the door open for an occupant.
function applyDoorState(door) {
  if (!doorStates || !door) return false;
  const resolved = resolveDoorAuthority(doorAuthority, door);
  if (!resolved.apply) return false;
  setDoorTarget(doorStates, door.doorId, resolved.target);
  if (resolved.denial) {
    doorHintOverride = { doorId: door.doorId, text: REASON_TEXT[door.reason] || '这扇门现在打不开' };
  } else if (resolved.pendingClose) {
    doorHintOverride = { doorId: door.doorId, text: '门口有人，稍后自动关门' };
  } else if (doorHintOverride?.doorId === door.doorId) {
    doorHintOverride = null;
  }
  return true;
}

// host -> page door-state: the host is authoritative (permission for friend doors lives there).
function onDoorState(p, ref) {
  const r = validateDoorState(p);
  if (!r.door) {
    reportErrors(r.errors, ref);
    return;
  }
  reportErrors(r.errors, ref);
  if (!applyDoorState(r.door)) return;
  noteActionApplied('door', r.door.doorId);
  interior?.applyDoorAngles();
  updateHint();
  requestRender();
}

// ---- W5 authoritative objects and fixed actions ----

// host -> page object-state: a full snapshot. Stale generation/layout is ignored as a whole and a
// stale per-object revision cannot rewind an entry. Pending actions keep their presentation until
// their own receipt; a released claim clears a stale local pose after a reconnect/recovery.
function onObjectState(p, ref) {
  const r = validateObjectStateMessage(p);
  reportErrors(r.errors, ref);
  if (!Array.isArray(p?.objects) || r.layoutVersion === null || r.generation === null) return;
  const applied = replaceObjects(objectStore, { objects: r.objects, layoutVersion: r.layoutVersion, generation: r.generation });
  if (!applied.applied) return;
  objectStore = applied.store;
  reconcileObjectContext();
  if (selectedTarget?.kind === 'object' && !getObject(objectStore, selectedTarget.id)) selectedTarget = null;
  if (!actionState.heldObjectId) { placementGhost = null; interior?.setGhost(null); }
  if (actionState.seatedObjectId) {
    const seat = getObject(objectStore, actionState.seatedObjectId);
    if (seat && seat.roomId === currentCell) { /* the host owns safePoint; keep the home value */ }
  }
  syncInteractionVisuals();
  updateInteractionButton();
  updateHint();
  requestRender();
}

// host -> page interact-state: the terminal receipt for the one pending request. Late receipts
// with an old/absent requestId are dropped; only a matching completed receipt lands/claims/moves.
function onInteractState(p, ref) {
  const r = validateInteractState(p);
  reportErrors(r.errors, ref);
  if (!r.receipt) return;
  const receipt = r.receipt;
  const pending = actionState.pending;
  if (!pending) return;
  if (receipt.requestId && receipt.requestId !== pending.requestId) return;
  if (receipt.action !== pending.action || receipt.objectId !== pending.objectId) return;
  // GPT delta: an echo from an older object/control generation is a late packet, not a result for
  // the current claim. A newer object generation is accepted; the full object-state follows it.
  if (Number.isInteger(receipt.generation) && receipt.generation < objectStore.generation) return;
  if (Number.isInteger(receipt.controlGen) && controlGen !== null && receipt.controlGen !== controlGen) return;
  if (Number.isInteger(receipt.controlGen) && controlGen === null) controlGen = receipt.controlGen;
  if (Number.isInteger(receipt.generation) && receipt.generation > objectStore.generation) {
    objectStore = { ...objectStore, generation: receipt.generation };
  }
  const requestId = pending.requestId;
  const now = performance.now();
  const settled = settleAction(actionState, receipt, now);
  if (!settled.applied) return;
  actionState = settled.state;
  if (receipt.status === 'completed') {
    objectStore = applyInteraction(objectStore, receipt).store;
    noteActionApplied('interact', requestId);
    placementGhost = null;
    interior?.setGhost(null);
    if (receipt.action === 'seat.sit') {
      if (receipt.landing) landInteriorActor(receipt.landing);
      setInteractionNotice('已坐下');
    } else if (receipt.action === 'seat.stand') {
      if (receipt.landing) landInteriorActor(receipt.landing);
      setInteractionNotice('已起身');
    } else if (receipt.action === 'item.pick') {
      selectedTarget = null;
      interior?.setSelectedObject(null);
      setInteractionNotice('已拿起，点地面选择落点', 4200);
    } else if (receipt.action === 'item.place') {
      setInteractionNotice('已放下');
    } else if (receipt.action === 'light.toggle') {
      setInteractionNotice(receipt.state === 'on' ? '已开灯' : '已关灯');
    }
  } else {
    noteActionFailed('interact', requestId);
    if (receipt.action === 'item.place' && placementGhost) {
      // Show the rejected ghost in red briefly, then cancel it. The item stays at its authoritative
      // position and the actor recovers to carry; nothing local is moved.
      placementGhost = { ...placementGhost, valid: false, reject: true, expiresAt: now + 5000 };
      interior?.setGhost(placementGhost);
    } else {
      placementGhost = null;
      interior?.setGhost(null);
    }
    setInteractionNotice(reasonText(receipt.reason), 6000);
  }
  syncInteractionVisuals();
  updateInteractionButton();
  updateHint();
  requestRender();
}

function placementPrecheck(held, target) {
  if (!interiorManifest || !interiorPlayer || !held) return { ok: false, reason: 'no_landing', landing: null };
  const room = interiorManifest.rooms.find((r) => r.id === currentCell);
  if (!room) return { ok: false, reason: 'room_not_found', landing: null };
  const spec = objectVisualSpec(held, interiorManifest);
  const doorZones = [];
  for (const door of interiorManifest.doors) {
    if (!door.connects.includes(currentCell)) continue;
    const span = doorSpan(door);
    const line = doorLine(door);
    doorZones.push(span.alongX
      ? { minX: span.lo, maxX: span.hi, minZ: line - 0.08, maxZ: line + 0.08 }
      : { minX: line - 0.08, maxX: line + 0.08, minZ: span.lo, maxZ: span.hi });
  }
  return preflightPlacement({
    target, actor: { x: interiorPlayer.x, z: interiorPlayer.z, roomId: currentCell },
    room: { id: room.id, minX: room.minX, maxX: room.maxX, minZ: room.minZ, maxZ: room.maxZ },
    item: { objectId: held.objectId, roomId: held.roomId, halfX: spec.halfX, halfZ: spec.halfZ, furnitureId: spec.furnitureId },
    furniture: interiorManifest.furniture, objects: listObjects(objectStore), doorZones,
  });
}

// Sends one fixed action; no local authority changes until the matching interact-state arrives.
function requestAction(action, object, { target = null, precheck = null } = {}) {
  if (!bridge || bridge.dead || !object) return false;
  if (interactionSuspended) {
    setInteractionNotice(reasonText('disconnect'));
    updateHint();
    return false;
  }
  if (!config.interactions) {
    setInteractionNotice('当前版本不支持物件互动', 3600);
    updateHint();
    return false;
  }
  if (!interactionScopeAllowed(action)) {
    setInteractionNotice(reasonText('forbidden'));
    updateHint();
    return false;
  }
  const requestId = `req-${++requestSerial}`;
  const request = { requestId, action, objectId: object.objectId };
  const precondition = actionPrecondition(actionState, request);
  if (precondition) {
    setInteractionNotice(reasonText(precondition));
    updateHint();
    return false;
  }
  if ((action === 'seat.sit' || action === 'item.pick') && interiorPlayer) {
    const dist = Math.hypot(interiorPlayer.x - (object.x ?? 0), interiorPlayer.z - (object.z ?? 0));
    if (dist > 1.5 + 1e-9) {
      setInteractionNotice(reasonText('too_far'));
      updateHint();
      return false;
    }
  }
  if (action === 'item.place' && (!target || !Number.isFinite(target.x) || !Number.isFinite(target.z))) {
    setInteractionNotice('先点地面选择落点', 3000);
    updateHint();
    return false;
  }
  const started = beginAction(actionState, request, performance.now());
  if (!started.ok) {
    setInteractionNotice(reasonText(started.reason));
    updateHint();
    return false;
  }
  actionState = started.state;
  let payloadTarget = null;
  if (action === 'item.place') {
    const spec = objectVisualSpec(object, interiorManifest);
    const yaw = Number.isFinite(target.yaw) ? target.yaw : interiorYaw;
    payloadTarget = { x: target.x, z: target.z, yaw };
    placementGhost = {
      x: target.x, z: target.z, yaw, valid: precheck?.ok !== false, reason: precheck?.reason ?? null,
      halfX: spec.halfX, halfZ: spec.halfZ, expiresAt: 0,
    };
    interior?.setGhost(placementGhost);
  }
  bridge.send('interact', interactPayload({
    requestId, action, objectId: object.objectId,
    ...(payloadTarget ? { target: payloadTarget } : {}),
    ...(action.startsWith('seat.') ? { slotId: object.slotId ?? '0' } : {}),
    expectedObjectRevision: object.revision,
    layoutVersion: objectStore.layoutVersion,
    generation: objectStore.generation,
    ...(controlGen !== null ? { controlGen } : {}),
  }));
  noteActionSubmitted('interact', requestId);
  syncInteractionVisuals();
  updateHint();
  requestRender();
  return true;
}

function submitPlacement(target) {
  if (actionState.pending || !actionState.heldObjectId) return;
  const held = getObject(objectStore, actionState.heldObjectId);
  if (!held) return;
  const yaw = Number.isFinite(target.yaw) ? target.yaw : interiorYaw;
  const checked = placementPrecheck(held, { x: target.x, z: target.z, yaw });
  requestAction('item.place', held, { target: { x: target.x, z: target.z, yaw }, precheck: checked });
}

function tapGroundForPlacement(clientX, clientY) {
  if (!actionState.heldObjectId || actionState.pending) return;
  const ray = tapRay(clientX, clientY);
  if (!ray || ray.dir.y >= -1e-4) return;
  const t = -ray.origin.y / ray.dir.y;
  if (!Number.isFinite(t) || t <= 0 || t > 16) return;
  const x = Math.round((ray.origin.x + ray.dir.x * t) * 1000) / 1000;
  const z = Math.round((ray.origin.z + ray.dir.z * t) * 1000) / 1000;
  submitPlacement({ x, z, yaw: interiorYaw });
}

// ---- camera ----

function flyOverview() {
  if (!rig) return;
  follow = false;
  rig.stopChase();
  rig.flyTo(overviewView(bounds, lens()), { mode: 'overview' });
  syncButton();
  requestRender();
}

function flyVilla(spaceId) {
  const rec = villas.get(spaceId);
  if (!rec) return false;
  follow = false;
  rig.stopChase();
  rig.flyTo(villaView(rec.space.slot, rec.villa.height, lens()), { mode: 'villa', spaceId });
  syncButton();
  requestRender();
  return true;
}

// The host hears about every finished flight it can act on, never about re-framing.
function onArrive({ mode, spaceId, quiet }) {
  syncButton();
  if (sceneMode === 'street') refreshResidents();
  if (quiet || mode === 'home') return;
  noteActionApplied('tap');
  if (mode === 'overview') bridge.send('camera', cameraPayload('overview'));
  // camera knows only overview and villa: a resident focus reports the villa the resident is at.
  else if (spaceId) bridge.send('camera', cameraPayload('villa', spaceId));
}

function onUserMove() {
  follow = false;
  syncButton();
  refreshResidents();
}

// World-space blockers for the street follow camera and ray picking: the villa building volumes
// (not the whole plots), so the camera looks over the yard and near the facade without clipping
// through a house.
function villaBuildingBox(rec) {
  if (!rec?.space) return null;
  const slot = rec.space.slot;
  const a = localToStreet(slot, VILLA_BOX.xMin, 0, VILLA_BOX.zMin);
  const b = localToStreet(slot, VILLA_BOX.xMax, 0, VILLA_BOX.zMax);
  const height = Number.isFinite(rec.villa?.height) ? rec.villa.height : 6;
  return {
    minX: Math.min(a.x, b.x), maxX: Math.max(a.x, b.x),
    minZ: Math.min(a.z, b.z), maxZ: Math.max(a.z, b.z),
    minY: 0, maxY: height,
  };
}

function streetObstacles() {
  const boxes = [];
  for (const rec of villas.values()) {
    const box = villaBuildingBox(rec);
    if (box) boxes.push(box);
  }
  return boxes;
}

// Room-confined blockers for the interior follow camera: current room walls (as the room bounds),
// loaded-cell furniture taller than 0.75 m, and the ceiling. The camera never leaves the current
// cell, so it cannot look through a solid outer wall.
function interiorCameraWorld(room) {
  const cells = new Set(interior?.cells ?? [currentCell]);
  const boxes = [];
  for (const f of interiorManifest.furniture) {
    if (!cells.has(f.room) || f.height < 0.75) continue;
    boxes.push({ minX: f.minX, maxX: f.maxX, minZ: f.minZ, maxZ: f.maxZ, minY: 0, maxY: f.height });
  }
  return {
    bounds: {
      minX: room.minX, maxX: room.maxX, minZ: room.minZ, maxZ: room.maxZ,
      minY: 0.12, maxY: interiorManifest.wallHeight - 0.12,
    },
    obstacles: boxes,
    padding: 0.24,
    clearance: 0.3,
    minRadius: 1.8,
  };
}

// Follows the player inside the current cell. `reset` starts a fresh view from the far corner of
// the room; otherwise the player's current orbit angles and zoom are kept while the target moves.
function startInteriorChase(reset = false) {
  if (!rig || !interiorPlayer || !currentCell || !interiorManifest) return;
  const room = interiorManifest.rooms.find((r) => r.id === currentCell);
  if (!room) return;
  const target = { x: interiorPlayer.x, y: HOME_TARGET_Y, z: interiorPlayer.z };
  const world = interiorCameraWorld(room);
  if (reset || !rig.chase) {
    const span = Math.max(room.maxX - room.minX, room.maxZ - room.minZ);
    const radius = Math.min(5.4, Math.max(3.0, span * 0.62));
    const inset = Math.min(1.0, span * 0.15);
    // Put the camera in the room corner farthest from the player so it looks across the room
    // (and the player) instead of into the nearest wall.
    const corners = [
      { x: room.minX + inset, z: room.minZ + inset },
      { x: room.minX + inset, z: room.maxZ - inset },
      { x: room.maxX - inset, z: room.minZ + inset },
      { x: room.maxX - inset, z: room.maxZ - inset },
    ];
    const distTo = (c) => Math.hypot(c.x - interiorPlayer.x, c.z - interiorPlayer.z);
    const eye = corners.reduce((best, c) => (distTo(c) > distTo(best) ? c : best), corners[0]);
    const az = Math.atan2(eye.x - interiorPlayer.x, eye.z - interiorPlayer.z);
    follow = true;
    rig.startChase({ target, az, elev: HOME_ELEV, radius, ...world });
  } else {
    follow = true;
    rig.setChaseTarget(target.x, target.y, target.z);
    rig.setChaseWorld(world);
  }
}

function syncButton() {
  const mode = rig.flight ? rig.flight.mode : rig.mode;
  overviewButton.hidden = sceneMode === 'home' || !flags.laidOut || bridge.dead || mode === 'overview';
}

function sameView(a, b) {
  return Math.hypot(a.target.x - b.target.x, a.target.z - b.target.z) < 0.05
    && Math.abs(Math.log(a.radius / b.radius)) < 0.005
    && Math.abs(wrap(a.az - b.az)) < 0.005
    && Math.abs(a.elev - b.elev) < 0.005;
}

// After a layout change or a resize, keeps the overview or the focused villa framed. A flight the
// host or the user asked for finishes first; a dragged camera stays where it is.
function reframe(jump) {
  if (sceneMode === 'home' || !rig || rig.dragging || rig.chase) return;
  const f = rig.flight;
  if (f && !f.quiet) return;
  const mode = f ? f.mode : rig.mode;
  const spaceId = f ? f.spaceId : rig.spaceId;
  let view = null;
  if (mode === 'overview') {
    view = overviewView(bounds, lens());
  } else if (mode === 'villa') {
    const rec = villas.get(spaceId);
    if (!rec) {
      flyOverview();
      return;
    }
    view = villaView(rec.space.slot, rec.villa.height, lens());
  }
  if (!view || sameView(view, f ? f.to : rig.view)) return;
  const meta = { mode, spaceId, quiet: true };
  if (jump) rig.jumpTo(view, meta);
  else rig.flyTo(view, meta);
}

// ---- frames ----

function resetAdaptive() {
  adaptive.scale = { scale: 1, slow: 0, fast: 0 };
  adaptive.frames = 0;
  adaptive.sumMs = 0;
  adaptive.since = 0;
  adaptive.last = 0;
}

// Only consecutive frames count: a pause, a hidden tab or an idle street starts a new window.
function trackFrameInterval(now) {
  if (!config.adaptiveResolution) {
    adaptive.last = 0;
    return;
  }
  if (adaptive.last !== 0 && now - adaptive.last < 250) {
    adaptive.frames += 1;
    adaptive.sumMs += now - adaptive.last;
  } else {
    adaptive.frames = 0;
    adaptive.sumMs = 0;
    adaptive.since = now;
  }
  adaptive.last = now;
  if (adaptive.frames < 10 || now - adaptive.since < 2000) return;
  adaptive.scale = adaptRenderScale(adaptive.scale, adaptive.sumMs / adaptive.frames);
  if (adaptive.scale.scale !== stage.renderScale) {
    stage.setRenderScale(adaptive.scale.scale);
    requestRender();
  }
  adaptive.frames = 0;
  adaptive.sumMs = 0;
  adaptive.since = now;
}

function canRender() {
  return flags.acked && !flags.paused && !document.hidden && !stage.lost && !bridge.dead;
}

function requestRender() {
  if (raf === 0 && stage && canRender()) raf = requestAnimationFrame(drawFrame);
}

function stopFrames() {
  if (raf !== 0) cancelAnimationFrame(raf);
  raf = 0;
  adaptive.last = 0;
  input.clear('stopFrames');
  if (statsEnabled) {
    statsSegment += 1;
    frameMeter.reset(null);
  }
}

function drawFrame(now) {
  raf = 0;
  if (!canRender()) return;
  if (lastFrame !== 0 && now - lastFrame < FRAME_MIN_MS - 3) {
    raf = requestAnimationFrame(drawFrame);
    return;
  }
  let busy = false;
  try {
    busy = step(now);
  } catch (e) {
    bridge.error('internal', `drawing a frame failed: ${errorText(e)}`);
  }
  if (busy) requestRender();
}

// Sends one bounded walking intent (moving or an explicit stop) and remembers the predicted
// position at that sequence so a correction answering it keeps later unacknowledged motion.
function sendWalkInput(now, moveX, moveZ, x, z, { indoor = false, cellId = null } = {}) {
  if (!bridge || bridge.dead || !config.walk) return;
  lastInput = now;
  inputSeq += 1;
  rememberPending(pendingInputs, { seq: inputSeq, x, z });
  bridge.send('input', inputPayload({ seq: inputSeq, moveX, moveZ, x, z, indoor, cellId }));
  noteActionSubmitted('input', inputSeq);
}

// Advances the camera and the residents, draws one frame and says whether another one is needed.
function step(now) {
  const dt = lastFrame === 0 ? 0 : Math.min(0.1, (now - lastFrame) / 1000);
  lastFrame = now;
  trackFrameInterval(now);
  const t0 = performance.now();
  let busy = false;
  if (sceneMode === 'street') {
    if (player && playerActor) {
      // The stick only ever moves the character; the camera follows separately below.
      const move = moveVector(stick, rig.view.az);
      stepPlayer(player, move, dt, world);
      if (playerActor.update({ x: player.x, y: 0, z: player.z, motion: player.moving ? 'walk' : 'idle' }, dt, { visible: true })) busy = true;
      if (player.moving) busy = true;
      if (config.walk) {
        if (player.moving && now - lastInput >= INPUT_INTERVAL_MS) {
          stopInputPending = false;
          sendWalkInput(now, move.x, move.z, player.x, player.z);
        } else if (!player.moving && (stopInputPending || wasMoving) && now - lastInput >= INPUT_INTERVAL_MS) {
          stopInputPending = false;
          sendWalkInput(now, 0, 0, player.x, player.z);
        }
        if (stopInputPending || (wasMoving && !player.moving)) busy = true;
      }
      wasMoving = player.moving;
      if (follow && rig.chase) {
        rig.setChaseTarget(player.x, 0.95, player.z);
        rig.setChaseWorld({ bounds: null, obstacles: streetObstacles(), padding: 0.3, clearance: 0.35, minRadius: 2.2 });
        // Keep the short entry flight aimed at the moving player so its arrival never snaps back
        // to where the player stood when the stick was first touched.
        if (rig.flight?.to?.target) {
          rig.flight.to.target.x = player.x;
          rig.flight.to.target.y = 0.95;
          rig.flight.to.target.z = player.z;
        }
      }
    }
    busy = rig.update(now) || busy;
    updateFrustum();
    for (const [id, actor] of actors) {
      const s = interp.sample(id, now);
      if (!s) continue;
      const rec = villas.get(s.spaceId);
      if (s.spaceId !== 'street' && !rec) continue;
      const w = residentWorldPosition(s, rec?.space.slot ?? null);
      actor.group.userData.spaceId = s.spaceId;
      const visible = onScreen(w.x, w.y, w.z);
      if (actor.update({ x: w.x, y: w.y, z: w.z, motion: s.motion }, dt, { visible })) busy = true;
      // Off-screen motion does not request frames: the next camera move or presence message
      // catches the resident up from the time-stamped snapshots.
      if (!s.settled && visible) busy = true;
    }
  } else if (sceneMode === 'home' && interior && interiorPlayer) {
    // W5: advance presentation timers (never authority) and cancel a rejected ghost after its
    // short red feedback window. A pending action or an authoritative sit locks walking.
    const pendingBefore = actionState.pending;
    const advanced = advanceAction(actionState, now);
    if (advanced !== actionState) {
      actionState = advanced;
      if (pendingBefore && !actionState.pending) {
        noteActionFailed('interact', pendingBefore.requestId);
        placementGhost = null;
        interior.setGhost(null);
        setInteractionNotice(reasonText(actionState.lastReceipt?.reason || 'timeout'));
      }
      busy = true;
    }
    if (placementGhost?.reject && now >= placementGhost.expiresAt) {
      placementGhost = null;
      interior.setGhost(null);
      busy = true;
    } else if (placementGhost?.reject) {
      busy = true; // keep drawing until the red rejection marker is cancelled
    }
    // Interior walking: collide with walls / furniture / closed doors of the loaded cells, and
    // switch cell when the player passes through an open doorway. The same stick only moves the
    // character; the third-person chase camera follows inside the current room.
    const movementLocked = !!actionState.pending || !!actionState.seatedObjectId;
    const move = movementLocked ? { x: 0, z: 0 } : moveVector(stick, rig.view.az);
    const world = interiorWorld(interiorManifest, doorStates, interior.cells);
    const before = roomAt(interiorManifest, interiorPlayer.x, interiorPlayer.z);
    const beforeX = interiorPlayer.x;
    const beforeZ = interiorPlayer.z;
    stepPlayer(interiorPlayer, move, dt, world);
    let after = roomAt(interiorManifest, interiorPlayer.x, interiorPlayer.z);
    // Carrying stays inside the current room: a doorway crossing is rolled back, not a silent
    // cross-room transport (host only accepts same-room placements).
    if (actionState.heldObjectId && after && after !== before) {
      interiorPlayer.x = beforeX;
      interiorPlayer.z = beforeZ;
      interiorPlayer.moving = false;
      after = before;
      setInteractionNotice('手里拿着东西，先放下再换房间', 2600);
    }
    let switched = false;
    if (after && after !== before && after !== currentCell) {
      const door = passageDoor(interiorManifest, doorStates, before, after);
      if (door) {
        setCell(after, { report: true });
        selectedTarget = null;
        switched = true;
      }
    }
    if (switched) {
      // setCell cleared the stick: never replay this frame's stale move into the new room. The
      // room-change message itself is the host's transition intent and already stops walking.
      interiorPlayer.moving = false;
      wasMoving = false;
      stopInputPending = false;
    }
    if (playerActor) {
      const motion = interiorPlayer.moving ? 'walk' : actionState.pose;
      const sample = { x: interiorPlayer.x, y: 0, z: interiorPlayer.z, motion };
      if (!interiorPlayer.moving) sample.yaw = interiorYaw;
      if (playerActor.update(sample, dt, { visible: true })) busy = true;
      if (interiorPlayer.moving) interiorYaw = playerActor.heading;
    }
    if (interiorPlayer.moving) busy = true;
    if (actionState.heldObjectId) interior.setHeldActor({ x: interiorPlayer.x, z: interiorPlayer.z, yaw: interiorYaw });
    if (config.walk && !switched) {
      if (interiorPlayer.moving && now - lastInput >= INPUT_INTERVAL_MS) {
        stopInputPending = false;
        sendWalkInput(now, move.x, move.z, interiorPlayer.x, interiorPlayer.z, { indoor: true, cellId: currentCell });
      } else if (!interiorPlayer.moving && (stopInputPending || wasMoving) && now - lastInput >= INPUT_INTERVAL_MS) {
        stopInputPending = false;
        sendWalkInput(now, 0, 0, interiorPlayer.x, interiorPlayer.z, { indoor: true, cellId: currentCell });
      }
      if (stopInputPending || (wasMoving && !interiorPlayer.moving)) busy = true;
    }
    wasMoving = interiorPlayer.moving;
    const room = interiorManifest.rooms.find((r) => r.id === currentCell);
    if (room && rig.chase) {
      rig.setChaseTarget(interiorPlayer.x, HOME_TARGET_Y, interiorPlayer.z);
      rig.setChaseWorld(interiorCameraWorld(room));
    }
    busy = rig.update(now) || busy;
    if (stepDoors(doorStates, dt)) { interior.applyDoorAngles(); busy = true; }
  } else {
    busy = rig.update(now) || busy;
  }
  updateHint();
  stage.setViewDistance(sceneMode === 'home' ? 18 : rig.view.radius);
  perf.calls = stage.render();
  const submittedAt = performance.now();
  const stepMs = submittedAt - t0;
  perf.frames += 1;
  perf.cpuMs += stepMs;
  if (stepMs > perf.cpuPeakMs) perf.cpuPeakMs = stepMs;
  perf.callsSum += perf.calls;
  if (perf.calls > perf.callsPeak) perf.callsPeak = perf.calls;
  if (statsEnabled) frameMeter.mark(submittedAt);
  if (flags.readyPending) {
    flags.readyPending = false;
    markMilestone('pageReadyMs', submittedAt);
    bridge.send('ready', readyPayload({ restored: false, spaces: sceneMode === 'home' ? 1 : villas.size, residents: sceneMode === 'home' ? homeActors.size : actors.size }));
  }
  if (flags.restoredPending) {
    flags.restoredPending = false;
    markMilestone('pageReadyMs', submittedAt);
    bridge.send('ready', readyPayload({ restored: true, spaces: sceneMode === 'home' ? 1 : villas.size, residents: sceneMode === 'home' ? homeActors.size : actors.size }));
  }
  // W6 content-ready milestone: the first submitted frame that includes the real shell and the
  // current room cell (never the old single-room placeholder while the manifest is still loading).
  if (sceneMode === 'home' && milestones.firstContentSubmitMs === null && currentCell
    && milestones.shellAttachedMs !== null && milestones.cellAttachedMs !== null) {
    markMilestone('firstContentSubmitMs', submittedAt);
    markMilestone('interactiveReadyMs', submittedAt);
    requestAnimationFrame(() => markMilestone('visualConfirmedMs'));
  }
  return busy;
}

// Off-screen VRM residents pause their pose, humanoid and springbone work (plan v2.1 section 9.2);
// the chibi ignores the visibility flag because it is cheap. One frustum test per frame, radius
// generous enough for the label and every pose.
function updateFrustum() {
  const camera = stage.camera;
  camera.updateMatrixWorld();
  projection.multiplyMatrices(camera.projectionMatrix, camera.matrixWorldInverse);
  frustum.setFromProjectionMatrix(projection);
}

function onScreen(x, y, z, radius = 1.6) {
  viewSphere.center.set(x, y + radius * 0.5, z);
  viewSphere.radius = radius;
  return frustum.intersectsSphere(viewSphere);
}

function onResize() {
  if (!stage || stage.lost) return;
  stage.resize();
  if (sceneMode === 'home') {
    frameHome();
    return;
  }
  updateLimits();
  reframe(true);
  requestRender();
}

function onVisibility() {
  if (document.hidden) {
    stopFrames();
  } else {
    lastFrame = 0;
    requestRender();
  }
}

// three.js keeps every geometry, material and texture in memory and uploads them again after a
// restore, so the next frame redraws the street from the layout and presence already held here.
function onContextLost() {
  stopFrames();
  bridge.error('context_lost', 'WebGL context lost, waiting for it to be restored');
  if (!bridge.dead) showNotice(NOTICE.lost);
}

function onContextRestored() {
  showNotice(null);
  if (flags.laidOut && !flags.readyPending) flags.restoredPending = true;
  lastFrame = 0;
  requestRender();
}

// ---- local player (PROTOCOL.md v1.4) ----

function playerWorld() {
  const boxes = [...villas.values()].map((r) => {
    const a = localToStreet(r.space.slot, VILLA_BOX.xMin, 0, VILLA_BOX.zMin);
    const b = localToStreet(r.space.slot, VILLA_BOX.xMax, 0, VILLA_BOX.zMax);
    return { minX: Math.min(a.x, b.x), maxX: Math.max(a.x, b.x), minZ: Math.min(a.z, b.z), maxZ: Math.max(a.z, b.z) };
  });
  return { minX: bounds.minX, maxX: bounds.maxX, minZ: bounds.minZ, maxZ: bounds.maxZ, boxes };
}

// The player appears with the first layout, in the front yard of the own villa when there is one.
function ensurePlayer() {
  if (player || !world || !stage) return;
  const self = [...villas.values()].find((r) => r.space.relation === 'self');
  const start = self ? localToStreet(self.space.slot, 0, 0, -3) : { x: bounds.minX + 10, z: 0 };
  player = createPlayer(start.x, start.z);
  playerActor = createResidentActor({ id: 'local-player', spaceId: 'street', role: 'self', label: '我' });
  playerActor.group.visible = sceneMode === 'street';
  playerActor.update({ x: player.x, y: 0, z: player.z, motion: 'idle' }, 0);
  stage.scene.add(playerActor.group);
  setControlsVisible(sceneMode === 'street');
}

// Starts following the street player with an occlusion-aware third-person orbit. The camera
// begins with a short flight to the follow view, then tracks the player every frame.
function startFollow() {
  if (!player || !rig || sceneMode !== 'street' || follow) {
    requestRender();
    return;
  }
  follow = true;
  const view = rig.view;
  const target = { x: player.x, y: 0.95, z: player.z };
  rig.startChase({
    target, az: view.az, elev: FOLLOW_ELEV, radius: FOLLOW_RADIUS,
    bounds: null, obstacles: streetObstacles(), padding: 0.3, clearance: 0.35, minRadius: 2.2,
  });
  rig.flyTo({ target: { ...target }, radius: FOLLOW_RADIUS, az: view.az, elev: FOLLOW_ELEV }, { mode: 'free' });
  syncButton();
  requestRender();
}

// Window-level pointer ownership: the stick only moves the character; extra fingers, losing
// focus, capture loss and room switches clear the input (R3/W3).
function bindStick() {
  if (!stickEl) return;
  const rectOf = () => stickEl.getBoundingClientRect();
  const isStick = (target) => !!stickEl && (target === stickEl || stickEl.contains(target));
  window.addEventListener('pointerdown', (e) => {
    if (e.pointerType === 'mouse' && e.button > 0) return;
    const started = !stickEl.hidden && input.pointerDown({
      pointerId: e.pointerId, x: e.clientX, y: e.clientY, onStick: isStick(e.target), rect: rectOf(),
    });
    if (started) {
      try { stickEl.setPointerCapture(e.pointerId); } catch { /* synthetic pointers cannot be captured */ }
      if (e.cancelable) e.preventDefault();
    }
  }, true);
  window.addEventListener('pointermove', (e) => {
    if (e.pointerId !== input.activePointerId) return;
    input.pointerMove({ pointerId: e.pointerId, x: e.clientX, y: e.clientY, rect: rectOf() });
  }, true);
  window.addEventListener('pointerup', (e) => input.pointerUp({ pointerId: e.pointerId, cancel: false }), true);
  window.addEventListener('pointercancel', (e) => input.pointerUp({ pointerId: e.pointerId, cancel: true }), true);
  stickEl.addEventListener('lostpointercapture', (e) => input.lostCapture({ pointerId: e.pointerId }));
}

function onPlayer(p, ref) {
  const r = validatePlayer(p);
  if (!r.player) {
    reportErrors(r.errors, ref);
    return;
  }
  const correction = r.player;
  const indoor = correction.indoor === true;
  const lastSeq = indoor ? lastIndoorPlayerSeq : lastStreetPlayerSeq;
  // A stale correction never rewinds a newer prediction, and a correction that does not apply to
  // this scene must not consume its scope's watermark.
  if (correction.seq < lastSeq) return;
  if (indoor) {
    if (sceneMode !== 'home' || !interiorPlayer || !interiorManifest) return;
    lastIndoorPlayerSeq = correction.seq;
    // The host may answer with a globally bumped sequence (for example after a room change).
    // Keep future page inputs above it instead of replaying an accepted sequence.
    inputSeq = Math.max(inputSeq, correction.seq);
    if (correction.cellId && correction.cellId !== currentCell
      && interiorManifest.rooms.some((room) => room.id === correction.cellId)) {
      // A rejected room change may send the old cell back: switch cells without reporting and
      // let the authoritative position below pull the locally-crossed player back.
      setCell(correction.cellId, { report: false });
    }
    const result = reconcilePlayer(interiorPlayer, correction, pendingInputs);
    if (Number.isFinite(correction.yaw)) interiorYaw = correction.yaw;
    if (playerActor) {
      const sample = {
        x: interiorPlayer.x, y: 0, z: interiorPlayer.z,
        motion: interiorPlayer.moving ? 'walk' : actionState.pose,
      };
      if (!interiorPlayer.moving) sample.yaw = interiorYaw;
      playerActor.update(sample, 0);
    }
    if (actionState.heldObjectId) interior.setHeldActor({ x: interiorPlayer.x, z: interiorPlayer.z, yaw: interiorYaw });
    noteActionApplied('input', correction.seq);
    if (result.distance > 0 || result.snapped || correction.cellId) {
      requestRender();
      updateHint();
    }
    return;
  }
  if (!player || sceneMode !== 'street') return;
  lastStreetPlayerSeq = correction.seq;
  inputSeq = Math.max(inputSeq, correction.seq);
  const result = reconcilePlayer(player, correction, pendingInputs);
  noteActionApplied('input', correction.seq);
  if (result.distance > 0 || result.snapped) {
    requestRender();
    updateHint();
  }
}

function doorLabel(doorId) {
  return DOOR_NAMES[doorId] || '门';
}

function doorCenter(door) {
  const span = doorSpan(door);
  return span.alongX
    ? { x: (span.lo + span.hi) / 2, z: doorLine(door) }
    : { x: doorLine(door), z: (span.lo + span.hi) / 2 };
}

function nearestInteriorDoor() {
  if (!interior || !interiorManifest || !interiorPlayer) return null;
  let best = null;
  let bestD = INTERACT_RANGE;
  for (const d of interiorManifest.doors) {
    if (d.connects.includes('outside')) continue;
    const c = doorCenter(d);
    const dist = Math.hypot(c.x - interiorPlayer.x, c.z - interiorPlayer.z);
    if (dist < bestD) { bestD = dist; best = d; }
  }
  return best;
}

function selectionText(selected) {
  if (!selected) return '';
  if (selected.kind === 'door') {
    if (doorAuthority.locked.get(selected.id)) return `已锁定 · ${doorLabel(selected.id)}`;
    return `${isDoorOpen(doorStates, selected.id) ? '关门' : '开门'} · ${doorLabel(selected.id)}`;
  }
  if (selected.kind === 'object') {
    const object = getObject(objectStore, selected.id);
    if (!object) return '';
    const action = interactionActionFor(object);
    if (action) return `${actionLabelFor(action, object)} · ${objectLabel(object)}`;
    if (object.kind === 'seat' && object.state === 'occupied') return `座位已有人 · ${objectLabel(object)}`;
    if (object.state === 'held') return `物件被拿起 · ${objectLabel(object)}`;
    if (homeSnapshot?.visitor && object.kind === 'item') return `访客不能拿放 · ${objectLabel(object)}`;
    return `暂不可用 · ${objectLabel(object)}`;
  }
  if (selected.kind === 'furniture') return '查看 · 家具';
  if (selected.kind === 'resident') return `互动 · ${selected.label || '居民'}`;
  return '';
}

// One consistent hint derived from the same authoritative door state, player position and
// nearest target that drive collision and interaction on every device.
function updateHint() {
  updateInteractionButton();
  if (sceneMode === 'home' && interior && interiorPlayer) {
    if (stick.active) { setHint(''); return; }
    if (interactionSuspended) {
      setHint(reasonText('disconnect'));
      return;
    }
    if (interactionHint) {
      if (performance.now() < interactionHint.until) { setHint(interactionHint.text); return; }
      interactionHint = null;
    }
    if (selectedTarget?.kind === 'door') {
      // A door selection is proximity-bound: walking away retires it so it can never pin a hint.
      const selected = interiorManifest.doors.find((d) => d.id === selectedTarget.id);
      const center = selected ? doorCenter(selected) : null;
      if (!center || Math.hypot(center.x - interiorPlayer.x, center.z - interiorPlayer.z) > INTERACT_RANGE) {
        selectedTarget = null;
        interior.setSelectedObject(null);
      }
    }
    if (selectedTarget?.kind === 'object' && !getObject(objectStore, selectedTarget.id)) {
      selectedTarget = null;
      interior.setSelectedObject(null);
    }
    if (doorHintOverride) {
      const near = nearestInteriorDoor();
      if (near && near.id === doorHintOverride.doorId) {
        setHint(doorHintOverride.text);
        return;
      }
      // A denial/pending-close notice belongs to its door: walking away retires it instead of
      // leaving a permanent banner over every other room.
      doorHintOverride = null;
    }
    if (actionState.pending) {
      setHint(pendingLabel(actionState.pending.action));
      return;
    }
    if (actionState.heldObjectId) {
      setHint('点地面选择落点');
      return;
    }
    if (selectedTarget?.kind === 'object') {
      setHint(selectionText(selectedTarget));
      return;
    }
    if (actionState.seatedObjectId) {
      setHint('已坐下 · 点「起身」');
      return;
    }
    const door = nearestInteriorDoor();
    if (door) {
      setHint(doorAuthority.locked.get(door.id)
        ? `已锁定 · ${doorLabel(door.id)}`
        : `${isDoorOpen(doorStates, door.id) ? '关门' : '开门'} · ${doorLabel(door.id)}`);
      return;
    }
    if (selectedTarget) { setHint(selectionText(selectedTarget)); return; }
    setHint('');
    return;
  }
  if (sceneMode === 'street' && player) {
    if (stick.active) { setHint(''); return; }
    const target = nearestTarget();
    if (target?.kind === 'villa') {
      const rec = villas.get(target.id);
      const name = rec?.space.label ?? rec?.space.spaceId ?? '';
      setHint(rec?.space.relation === 'self' ? '进入我的家' : rec?.space.relation === 'friend' ? `拜访 ${name}` : `查看 ${name}`);
      return;
    }
    if (target?.kind === 'resident') {
      const meta = interp.meta(target.id);
      setHint(`互动 · ${meta?.label || '居民'}`);
      return;
    }
    if (selectedTarget) { setHint(selectionText(selectedTarget)); return; }
  }
  setHint('');
}

// The nearest thing the interact button can act on: an interior door, a villa door or a resident.
function nearestTarget() {
  if (sceneMode === 'home' && interior && interiorPlayer) {
    const door = nearestInteriorDoor();
    return door ? { kind: 'door', id: door.id } : null;
  }
  if (!player) return null;
  let best = null;
  let bestD = INTERACT_RANGE;
  for (const [spaceId, rec] of villas) {
    const d = localToStreet(rec.space.slot, DOOR.x, 0, DOOR.z);
    const dist = Math.hypot(d.x - player.x, d.z - player.z);
    if (dist < bestD) {
      bestD = dist;
      best = { kind: 'villa', id: spaceId };
    }
  }
  for (const [id, actor] of actors) {
    const p = actor.group.position;
    const dist = Math.hypot(p.x - player.x, p.z - player.z);
    if (dist < Math.min(bestD, 2)) {
      bestD = dist;
      best = { kind: 'resident', id };
    }
  }
  return best;
}

// Optimistic local toggle followed by the host-authoritative door-state; a denial/pending close
// arrives as a later door-state and is rendered from that, never from local guesswork alone.
function toggleDoorFromPage(doorId) {
  if (doorAuthority.locked.get(doorId)) {
    doorHintOverride = { doorId, text: '门已锁定，暂时打不开' };
    selectedTarget = { kind: 'door', id: doorId };
    updateHint();
    return;
  }
  const open = !isDoorOpen(doorStates, doorId);
  toggleDoor(doorStates, doorId);
  interior.applyDoorAngles();
  doorHintOverride = null;
  selectedTarget = { kind: 'door', id: doorId };
  if (bridge && !bridge.dead) {
    bridge.send('door-interact', doorInteractPayload({ doorId, open }));
    noteActionSubmitted('door', doorId);
  }
  updateHint();
  requestRender();
}

// Interact: in the interior the selected object / seated / held context takes priority over the
// nearest door. Object actions go through the fixed-action machine and wait for the host receipt.
function onInteract() {
  if (bridge.dead) return;
  if (sceneMode === 'home' && interior && interiorPlayer) {
    if (actionState.pending) return;
    if (actionState.seatedObjectId) {
      const seat = getObject(objectStore, actionState.seatedObjectId);
      if (seat) requestAction('seat.stand', seat);
      return;
    }
    if (actionState.heldObjectId) {
      if (placementGhost) submitPlacement({ x: placementGhost.x, z: placementGhost.z, yaw: placementGhost.yaw });
      else setInteractionNotice('点地面选择落点', 3000);
      updateHint();
      return;
    }
    if (selectedTarget?.kind === 'object') {
      const object = getObject(objectStore, selectedTarget.id);
      if (object) {
        const action = interactionActionFor(object);
        if (action) requestAction(action, object);
        else if (homeSnapshot?.visitor && object.kind === 'item') setInteractionNotice(reasonText('forbidden'));
        else if (object.kind === 'seat' && object.state === 'occupied') setInteractionNotice(reasonText('seat_occupied'));
        else if (object.state === 'held') setInteractionNotice(reasonText('item_held'));
        else setInteractionNotice('现在不能这样做');
        updateHint();
        return;
      }
    }
    const t = nearestTarget();
    if (!t || t.kind !== 'door') return;
    toggleDoorFromPage(t.id);
    return;
  }
  if (!player || sceneMode !== 'street') return;
  const t = nearestTarget();
  if (!t) return;
  if (t.kind === 'villa') {
    const rec = villas.get(t.id);
    if (rec?.space.relation === 'self') {
      bridge.send('enter-home', enterHomePayload({ spaceId: t.id, doorId: 'entry' }));
      noteActionSubmitted('enter-home', t.id);
    } else {
      bridge.send('tap', tapPayload('villa', t.id));
      noteActionSubmitted('tap', t.id);
    }
  } else {
    bridge.send('tap', tapPayload('resident', t.id, actors.get(t.id).group.userData.spaceId));
    noteActionSubmitted('tap', t.id);
  }
}

// ---- taps ----

// One finger, moving less than 10 px and lifted within 300 ms; anything else belongs to the camera.
function bindTaps(canvas) {
  const down = new Map();
  let multi = false;
  const reset = () => { down.clear(); multi = false; };
  window.addEventListener('blur', reset);
  canvas.addEventListener('pointerdown', (e) => {
    if (down.size > 0) multi = true;
    down.set(e.pointerId, { x: e.clientX, y: e.clientY, t: performance.now(), far: false, button: e.button });
  });
  canvas.addEventListener('pointermove', (e) => {
    const d = down.get(e.pointerId);
    if (d && Math.hypot(e.clientX - d.x, e.clientY - d.y) >= TAP_SLOP_PX) d.far = true;
  });
  const end = (e, cancelled) => {
    const d = down.get(e.pointerId);
    down.delete(e.pointerId);
    const single = !multi;
    if (down.size === 0) multi = false;
    if (!d || cancelled || !single || d.far || d.button > 0) return;
    if (performance.now() - d.t >= TAP_MAX_MS) return;
    if (Math.hypot(e.clientX - d.x, e.clientY - d.y) >= TAP_SLOP_PX) return;
    tapAt(e.clientX, e.clientY);
  };
  canvas.addEventListener('pointerup', (e) => end(e, false));
  canvas.addEventListener('pointercancel', (e) => end(e, true));
}

// A ray through the tap point in world space, shared by every pick target (R3/W3).
function tapRay(clientX, clientY) {
  const rect = stage.canvas.getBoundingClientRect();
  if (rect.width <= 0 || rect.height <= 0) return null;
  const x = clientX - rect.left;
  const y = clientY - rect.top;
  ndc.set((x / rect.width) * 2 - 1, 1 - (y / rect.height) * 2);
  stage.camera.updateMatrixWorld();
  raycaster.setFromCamera(ndc, stage.camera);
  return {
    origin: { x: raycaster.ray.origin.x, y: raycaster.ray.origin.y, z: raycaster.ray.origin.z },
    dir: { x: raycaster.ray.direction.x, y: raycaster.ray.direction.y, z: raycaster.ray.direction.z },
  };
}

// All interior pick targets: doors, W5 objects, non-interactive furniture and other residents.
function interiorTargets() {
  const targets = [];
  const cells = new Set(interior?.cells ?? [currentCell]);
  for (const d of interiorManifest.doors) {
    if (!d.connects.some((c) => cells.has(c))) continue;
    const span = doorSpan(d);
    const line = doorLine(d);
    const box = span.alongX
      ? { minX: span.lo, maxX: span.hi, minY: 0, maxY: interiorManifest.doorHeight, minZ: line - 0.24, maxZ: line + 0.24 }
      : { minX: line - 0.24, maxX: line + 0.24, minY: 0, maxY: interiorManifest.doorHeight, minZ: span.lo, maxZ: span.hi };
    targets.push({ id: d.id, kind: 'door', box, label: doorLabel(d.id) });
  }
  const interactiveFurniture = new Set();
  for (const object of listObjects(objectStore)) {
    if (!cells.has(object.roomId)) continue;
    if (object.heldBySelf === true || object.state === 'held') continue;
    const spec = objectVisualSpec(object, interiorManifest);
    if (spec.kind === 'light') {
      // A small ceiling fixture sphere: the virtual light must not occlude floor objects behind it.
      targets.push({
        id: object.objectId, kind: 'object', label: objectLabel(object),
        sphere: { x: spec.x, y: Math.max(1.8, interiorManifest.wallHeight - 0.42), z: spec.z, r: 0.2 },
      });
      continue;
    }
    targets.push({
      id: object.objectId, kind: 'object', label: objectLabel(object),
      box: { minX: spec.x - spec.halfX - 0.08, maxX: spec.x + spec.halfX + 0.08, minY: 0, maxY: Math.max(0.45, spec.height || 0.9) + 0.08, minZ: spec.z - spec.halfZ - 0.08, maxZ: spec.z + spec.halfZ + 0.08 },
    });
    if (spec.furnitureId) interactiveFurniture.add(spec.furnitureId);
  }
  for (const f of interiorManifest.furniture) {
    if (!cells.has(f.room) || f.height < 0.18 || interactiveFurniture.has(f.id)) continue;
    targets.push({
      id: f.id, kind: 'furniture', label: '家具',
      box: { minX: f.minX, maxX: f.maxX, minY: 0, maxY: f.height, minZ: f.minZ, maxZ: f.maxZ },
    });
  }
  for (const [id, actor] of homeActors) {
    const p = actor.group.position;
    targets.push({
      id, kind: 'resident', label: actor.labelText || '居民',
      sphere: { x: p.x, y: p.y + (actor.pickHeight ?? ACTOR_HEIGHT * 0.5), z: p.z, r: 0.72 },
    });
  }
  return targets;
}

function interiorWallOccluders() {
  const walls = [];
  const cells = new Set(interior?.cells ?? [currentCell]);
  for (const room of interiorManifest.rooms) {
    if (!cells.has(room.id)) continue;
    for (const edge of ['minX', 'maxX', 'minZ', 'maxZ']) {
      for (const segment of wallSegments(interiorManifest, room, edge)) {
        walls.push({ ...segment, minY: 0, maxY: interiorManifest.wallHeight });
      }
    }
  }
  return walls;
}

function tapInterior(clientX, clientY) {
  if (!interior || !interiorManifest || !interiorPlayer) return;
  // While holding an item, a tap proposes a landing on the ground; local precheck is only UX.
  if (actionState.heldObjectId) {
    tapGroundForPlacement(clientX, clientY);
    return;
  }
  const ray = tapRay(clientX, clientY);
  if (!ray) return;
  const targets = interiorTargets();
  const occluders = interiorWallOccluders();
  // Object taps win over the virtual ceiling light and a resident in front of them: the light is
  // a thin fixture and must never make a visible seat/item unselectable.
  const objectTargets = targets.filter((target) => target.kind === 'object' && !String(target.id).startsWith('light:'));
  let hit = pickNearest(ray.origin, ray.dir, objectTargets, { maxDistance: 9, occluders });
  if (!hit) hit = pickNearest(ray.origin, ray.dir, targets.filter((target) => target.kind === 'object' && String(target.id).startsWith('light:')), { maxDistance: 9, occluders });
  if (!hit) hit = pickNearest(ray.origin, ray.dir, targets.filter((target) => target.kind !== 'object'), { maxDistance: 9, occluders });
  if (!hit) {
    selectedTarget = null;
    interior.setSelectedObject(null);
    updateHint();
    return;
  }
  const target = hit.target;
  selectedTarget = { kind: target.kind, id: target.id, label: target.label };
  if (target.kind === 'object') {
    interior.setSelectedObject(target.id);
    updateHint();
    requestRender();
    return;
  }
  interior.setSelectedObject(null);
  if (target.kind === 'door') {
    const door = interiorManifest.doors.find((d) => d.id === target.id);
    const center = door ? doorCenter(door) : null;
    if (center && Math.hypot(center.x - interiorPlayer.x, center.z - interiorPlayer.z) <= INTERACT_RANGE) {
      toggleDoorFromPage(target.id);
      return;
    }
  }
  updateHint();
  requestRender();
}

// Raycast pick: nearest target wins. Exterior residents are spheres at body height and villas are
// their building volumes; taps on the road/yard ground hit nothing and are not reported. A small
// screen-space resident tolerance remains as a fallback when the ray misses a far-away body.
// Interior taps pick doors/furniture/residents; a nearby door toggles, anything else is the hint.
function screenResidentAt(clientX, clientY) {
  const rect = stage.canvas.getBoundingClientRect();
  const x = clientX - rect.left;
  const y = clientY - rect.top;
  const camera = stage.camera;
  camera.updateMatrixWorld();
  let best = null;
  let bestD = 28;
  for (const actor of actors.values()) {
    tmp.set(0, actor.pickHeight ?? ACTOR_HEIGHT * 0.5, 0);
    actor.group.localToWorld(tmp);
    tmp.project(camera);
    if (tmp.z < -1 || tmp.z > 1) continue;
    const d = Math.hypot(((tmp.x + 1) / 2) * rect.width - x, ((1 - tmp.y) / 2) * rect.height - y);
    if (d < bestD) { bestD = d; best = actor; }
  }
  return best;
}

function tapAt(clientX, clientY) {
  if (!flags.laidOut || bridge.dead || !stage) return;
  if (sceneMode === 'home') {
    tapInterior(clientX, clientY);
    return;
  }
  if (!player) return;
  const ray = tapRay(clientX, clientY);
  if (!ray) return;
  const targets = [];
  for (const [id, actor] of actors) {
    const p = actor.group.position;
    targets.push({
      id, kind: 'resident', label: interp.meta(id)?.label || '居民',
      sphere: { x: p.x, y: p.y + (actor.pickHeight ?? ACTOR_HEIGHT * 0.5), z: p.z, r: 0.78 },
    });
  }
  for (const [spaceId, rec] of villas) {
    const box = villaBuildingBox(rec);
    if (box) targets.push({ id: spaceId, kind: 'villa', box });
  }
  const hit = pickNearest(ray.origin, ray.dir, targets, { maxDistance: Math.max(60, rig.view.radius + 80) });
  if (!hit) {
    const resident = screenResidentAt(clientX, clientY);
    selectedTarget = null;
    updateHint();
    if (resident) {
      bridge.send('tap', tapPayload('resident', resident.id, resident.group.userData.spaceId));
      noteActionSubmitted('tap', resident.id);
    }
    return;
  }
  selectedTarget = null;
  if (hit.target.kind === 'resident') {
    bridge.send('tap', tapPayload('resident', hit.target.id, actors.get(hit.target.id).group.userData.spaceId));
    noteActionSubmitted('tap', hit.target.id);
    return;
  }
  bridge.send('tap', tapPayload('villa', hit.target.id));
  noteActionSubmitted('tap', hit.target.id);
  flyVilla(hit.target.id);
}

// ---- stats ----

function resetPerfWindow(now) {
  perf.frames = 0;
  perf.cpuMs = 0;
  perf.cpuPeakMs = 0;
  perf.callsSum = 0;
  perf.callsPeak = 0;
  perf.since = now;
}

function startStats(ms) {
  if (statsTimer !== null) clearInterval(statsTimer);
  statsTimer = null;
  const now = performance.now();
  const enabled = Number.isFinite(ms) && ms >= 1000;
  resetPerfWindow(now);
  if (!enabled) {
    statsEnabled = false;
    frameMeter.release();
    lastStats = null;
    return;
  }
  statsEnabled = true;
  lastStats = null;
  statsSegment += 1;
  statsWindowSeq = 0;
  frameMeter.reset(now);
  statsTimer = setInterval(sendStats, ms);
}

function sendStats() {
  if (bridge.dead) {
    startStats(0);
    return;
  }
  const now = performance.now();
  const elapsedMs = now - perf.since;
  const secs = Math.max(0.001, elapsedMs / 1000);
  const frames = perf.frames;
  // 30 fps acceptance uses drawn frames over the actual active window (tool/perf): a window with
  // no drawn frames is idle/paused/hidden and never enters the active denominator.
  const mode = flags.paused ? 'paused' : document.hidden ? 'hidden' : frames > 0 ? 'running' : 'idle';
  const win = frameMeter.take();
  const windowBlock = windowPayload(win.intervalsUs, win.dropped, elapsedMs, {
    windowSeq: ++statsWindowSeq,
    segment: statsSegment,
    frames,
    durationMs: Math.max(0, Math.round(elapsedMs)),
    renderedFrames: frames,
    cpuStepMeanMs: frames > 0 ? perf.cpuMs / frames : null,
    cpuStepPeakMs: frames > 0 ? perf.cpuPeakMs : null,
    callsMean: frames > 0 ? perf.callsSum / frames : null,
    callsPeak: perf.callsPeak,
    triangles: stage.renderer.info.render.triangles,
    geometries: stage.renderer.info.memory.geometries,
    textures: stage.renderer.info.memory.textures,
    programs: stage.renderer.info.programs?.length ?? 0,
  });
  const eff = stage.effective();
  const vrm = vrmRuntime ? vrmRuntime.stats() : null;
  const info = interior?.info?.();
  const heapUsedMb = typeof performance !== 'undefined' && performance.memory
    ? performance.memory.usedJSHeapSize / (1024 * 1024)
    : undefined;
  const payload = statsPayload({
    fps: frames / secs,
    frameMs: frames > 0 ? perf.cpuMs / frames : 0,
    calls: perf.calls,
    mode,
    pixelRatio: eff.pixelRatio,
    renderScale: eff.renderScale,
    vrm,
    ...counts,
    heapUsedMb,
    window: windowBlock,
    profile: {
      quality: eff.quality,
      profileVersion: QUALITY_PROFILE_VERSION,
      adaptiveResolution: config.adaptiveResolution === true,
      pixelRatio: eff.pixelRatio,
      renderScale: eff.renderScale,
      bufferWidth: eff.bufferWidth,
      bufferHeight: eff.bufferHeight,
      antialias: eff.antialias,
      shadowMapSize: eff.profile.shadowMapSize,
      pageEpochMs: pageEpoch,
    },
    assets: {
      mode: sceneMode === 'home' ? (info?.mode === 'glb' || info?.mode === 'procedural' ? info.mode : 'legacy') : 'none',
      shellReady: !!info?.shell,
      currentCellReady: !!(currentCell && info?.cells?.some((c) => c.id === currentCell)),
      loadedCells: info?.cells?.length ?? 0,
      doorLeaves: Array.isArray(info?.doorLeaves) ? info.doorLeaves.length : 0,
      loadedVrm: !!vrmRuntime?.available?.(),
      visibleActors: sceneMode === 'home' ? homeActors.size : actors.size,
      vrmInstances: vrm?.instances ?? vrmState?.instances ?? 0,
    },
    milestones: { ...milestones },
    actions: {
      submitted: actions.submitted,
      applied: actions.applied,
      failed: actions.failed,
      pending: actions.pending.size,
      samples: actions.samples.splice(0),
    },
  });
  lastStats = payload;
  bridge.send('stats', payload);
  actions.submitted = 0;
  actions.applied = 0;
  actions.failed = 0;
  resetPerfWindow(now);
}

function projectToScreen(x, y, z) {
  if (!stage?.camera) return null;
  const rect = stage.canvas.getBoundingClientRect();
  if (rect.width <= 0 || rect.height <= 0) return null;
  stage.camera.updateMatrixWorld();
  const v = new THREE.Vector3(x, y, z).project(stage.camera);
  return {
    x: Math.round(((v.x + 1) / 2) * rect.width * 10) / 10,
    y: Math.round(((1 - v.y) / 2) * rect.height * 10) / 10,
    inView: v.z >= -1 && v.z <= 1 && Math.abs(v.x) <= 1 && Math.abs(v.y) <= 1,
  };
}

function objectScreen(objectId, part = 'center') {
  const object = getObject(objectStore, objectId);
  if (!object) return null;
  const spec = objectVisualSpec(object, interiorManifest);
  const height = Math.max(0.45, spec.height || 0.8);
  const y = spec.kind === 'light' ? Math.max(1.8, (interiorManifest?.wallHeight ?? 3) - (part === 'top' ? 0.25 : part === 'bottom' ? 0.6 : 0.42))
    : part === 'top' ? height * 0.86 : part === 'bottom' ? 0.1 : Math.min(1.1, height * 0.58);
  return projectToScreen(spec.x, y, spec.z);
}

// Read-only diagnostics for the local smoke/evidence scripts (not part of the bridge protocol).
globalThis.__street3d = {
  protocol: PROTOCOL_VERSION,
  vrm: () => ({ ...vrmState, available: !!vrmRuntime?.available() }),
  actors: () => [...actors.values()].map((actor) => ({ id: actor.id, visual: actor.visual ?? 'chibi', role: actor.role, pickHeight: actor.pickHeight ?? null })),
  counts: () => ({ ...counts }),
  scene: () => sceneMode,
  interior: () => ({
    manifest: !!interiorManifest,
    cells: interior ? interior.cells : null,
    mode: interior ? interior.mode : null,
    currentCell,
    doorsOpen: doorStates ? [...doorStates.values()].filter((s) => s.open >= 0.5).map((s) => s.id) : null,
    doors: interiorManifest ? interiorManifest.doors.map((d) => ({ id: d.id, connects: d.connects, hinge: d.hinge, dir: d.dir, width: d.width, openDeg: d.openDeg })) : null,
    player: interiorPlayer ? { x: interiorPlayer.x, z: interiorPlayer.z } : null,
  }),
  camera: () => ({
    mode: rig?.mode, spaceId: rig?.spaceId,
    target: rig?.controls?.target?.toArray?.() ?? null,
    position: stage?.camera?.position?.toArray?.() ?? null,
    follow: !!rig?.chase,
    followView: rig?.chase ? { az: rig.chase.az, elev: rig.chase.elev, radius: rig.chase.radius } : null,
  }),
  player: () => ({
    street: player ? { x: player.x, z: player.z, moving: player.moving } : null,
    interior: interiorPlayer ? { x: interiorPlayer.x, z: interiorPlayer.z, moving: interiorPlayer.moving, cell: currentCell } : null,
    lastSeq: { street: lastStreetPlayerSeq, indoor: lastIndoorPlayerSeq },
    pendingInputs: pendingInputs.length,
    stick: { ...stick },
  }),
  hint: () => hintText,
  input: () => ({ activePointerId: input.activePointerId, pointerCount: input.pointerCount, enabled: input.enabled }),
  doors: () => (doorStates ? [...doorStates.values()].map((s) => ({
    id: s.id, target: s.target, open: s.open, revision: doorAuthority.revisions.get(s.id) ?? null,
  })) : null),
  selected: () => (selectedTarget ? { ...selectedTarget } : null),
  // W5 read-only diagnostics: authoritative objects, action presentation, recovery point and UI.
  objects: () => listObjects(objectStore).map((object) => ({
    ...object, ...objectFlags(object), screen: objectScreen(object.objectId),
  })),
  actions: () => ({
    pending: actionState.pending ? { ...actionState.pending } : null,
    phase: actionState.phase,
    pose: actionState.pose,
    seatedObjectId: actionState.seatedObjectId,
    heldObjectId: actionState.heldObjectId,
    landing: actionState.landing ? { ...actionState.landing } : null,
    lastReceipt: actionState.lastReceipt ? { ...actionState.lastReceipt } : null,
    ghost: placementGhost ? { ...placementGhost } : null,
    interactionsEnabled: config.interactions === true,
    button: interactEl?.textContent ?? null,
    buttonDisabled: interactEl?.disabled === true,
    requestSerial,
  }),
  safePoint: () => (safePoint ? { ...safePoint } : null),
  objectScreen: (id, part) => objectScreen(id, part),
  // Read-only pick probe for the evidence driver; it never mutates selection or authority.
  pick: (clientX, clientY) => {
    const ray = tapRay(clientX, clientY);
    if (!ray) return null;
    const targets = interiorTargets();
    const occluders = interiorWallOccluders();
    const hit = pickNearest(ray.origin, ray.dir, targets.filter((target) => target.kind === 'object' && !String(target.id).startsWith('light:')), { maxDistance: 9, occluders })
      ?? pickNearest(ray.origin, ray.dir, targets.filter((target) => target.kind === 'object' && String(target.id).startsWith('light:')), { maxDistance: 9, occluders })
      ?? pickNearest(ray.origin, ray.dir, targets.filter((target) => target.kind !== 'object'), { maxDistance: 9, occluders });
    return { targets: targets.map((target) => ({ id: target.id, kind: target.kind })), hit: hit ? { id: hit.target.id, kind: hit.target.kind, distance: hit.distance } : null };
  },
  groundScreen: (x, z) => projectToScreen(x, 0.03, z),
  // Read-only ray/ground probe used to find a real tappable landing pixel in evidence runs.
  groundAt: (clientX, clientY) => {
    const ray = tapRay(clientX, clientY);
    if (!ray || ray.dir.y >= -1e-4) return null;
    const t = -ray.origin.y / ray.dir.y;
    if (!Number.isFinite(t) || t <= 0 || t > 16) return null;
    return { x: ray.origin.x + ray.dir.x * t, z: ray.origin.z + ray.dir.z * t };
  },
  furnitureBoxes: () => (interiorManifest?.furniture ?? []).map((f) => ({
    id: f.id, room: f.room, minX: f.minX, maxX: f.maxX, minZ: f.minZ, maxZ: f.maxZ,
  })),
  // W5 evidence candidates: presentation-only UX input. The host still revalidates every target;
  // this never changes an object or a seat and only feeds the normal #interact request path.
  candidatePlacements: () => [{ id: 'ldk.place.a', roomId: 'ldk', x: -3.2, z: -4.2, yaw: 0 }],
  setPlacementCandidate: (x, z, yaw = 0) => {
    if (!interior || !actionState.heldObjectId || !Number.isFinite(x) || !Number.isFinite(z)) return false;
    const held = getObject(objectStore, actionState.heldObjectId);
    if (!held) return false;
    const spec = objectVisualSpec(held, interiorManifest);
    placementGhost = { x, z, yaw, valid: true, reason: null, halfX: spec.halfX, halfZ: spec.halfZ, expiresAt: 0 };
    interior.setGhost(placementGhost);
    return true;
  },
  interaction: () => ({
    interactionsEnabled: config.interactions === true,
    button: interactEl?.textContent ?? null,
    buttonDisabled: interactEl?.disabled === true,
    selectedObject: selectedTarget?.kind === 'object' ? selectedTarget.id : null,
    ghost: placementGhost ? { ...placementGhost } : null,
    visual: interior?.objectInfo?.() ?? null,
  }),
  // W6 diagnostics: the effective render profile, capture state, content milestones and the
  // last stats envelope that was actually sent to the host.
  profile: () => (stage ? stage.effective() : null),
  // W6 release evidence: three.js resource counters (renderer-owned objects + programs).
  memory: () => (stage ? {
    geometries: stage.renderer.info.memory.geometries,
    textures: stage.renderer.info.memory.textures,
    programs: stage.renderer.info.programs?.length ?? 0,
  } : null),
  telemetry: () => ({
    enabled: statsEnabled, segment: statsSegment, windowSeq: statsWindowSeq,
    milestones: { ...milestones }, lastStats,
  }),
  interiorGraph: () => {
    if (!interior) return null;
    return { ...(interior.info?.() ?? {}), objects: interior.objectInfo?.() ?? null, visible: interior.group.visible, cells: interior.cells };
  },
};

boot();
