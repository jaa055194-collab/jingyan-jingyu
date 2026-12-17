// Page entry (PROTOCOL.md): connects the host bridge to the three.js street and draws on demand.
// A frame is drawn only while something moves (a camera flight or its damping, residents between
// two presence snapshots, a changed layout), at most 30 per second, and never while paused, hidden
// or without a WebGL context. Written for this package; the renderer, lights, instancing and
// camera framing it drives are adapted from feiyu-room-template (MIT, see CREDITS.md).
import * as THREE from 'three';
import { ACTOR_HEIGHT, ResidentActor } from './actor.js';
import { Bridge, hostTransport } from './bridge.js';
import { CameraRig, overviewView, residentView, villaView, wrap } from './camera.js';
import { createDemoHost } from './demo-host.js';
import { buildHome, homeCameraView } from './home.js';
import { SnapshotInterpolator } from './interp.js';
import { moveVector, stickVector } from './joystick.js';
import { configureLabels } from './label.js';
import { DOOR, VILLA_BOX, assignSlots, localToStreet, plotOf, residentWorldPosition, selectResidents, streetBounds } from './lots.js';
import { correctPlayer, createPlayer, stepPlayer } from './player.js';
import {
  PROTOCOL_VERSION, cameraPayload, doorInteractPayload, enterHomePayload, helloPayload, inputPayload, readyPayload, roomChangePayload, statsPayload, summarizeErrors, tapPayload,
  validateDoorState, validateFocus, validateHelloAck, validateHome, validateHomeRoom, validateLayout, validatePlayer, validatePresence, validateTheme, validateVrmModel,
} from './protocol.js';
import { createStage } from './stage.js';
import { adaptRenderScale } from './quality.js';
import { buildStreet } from './street.js';
import { buildVilla } from './villa.js';
import { VrmRuntime } from './vrm.js';
import { defaultVrmConfig } from './vrm-model.js';
import { buildInterior } from './interior-build.js';
import {
  createDoorStates, doorLine, doorSpan, interiorWorld, isDoorOpen, loadedCells, passageDoor, roomAt, setDoorTarget, spawnInside, stepDoors, toggleDoor, validateManifest,
} from './interior.js';

const FRAME_MIN_MS = 1000 / 30;
const TAP_SLOP_PX = 10;
const TAP_MAX_MS = 300;
const RESIDENT_TAP_PX = 28;
const SHADOW_HEIGHT = 13;
const INPUT_INTERVAL_MS = 200; // at most 5 walking inputs per second
const INTERACT_RANGE = 2.2; // metres to a villa door or a resident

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

const config = { theme: 'light', quality: 'high', maxResidents: 8, statsIntervalMs: 0, adaptiveResolution: true, walk: false, vrm: defaultVrmConfig() };
// The local player (v1.4): walked with the on-screen stick, reported to a host that advertises walk.
const stick = { x: 0, y: 0, active: false, magnitude: 0 };
const stickEl = document.getElementById('stick');
const knobEl = document.getElementById('knob');
const interactEl = document.getElementById('interact');
let player = null;
let playerActor = null;
let world = null;
let follow = false;
let inputSeq = 0;
let lastInput = 0;
const flags = { acked: false, laidOut: false, paused: false, readyPending: false, restoredPending: false };
const villas = new Map(); // spaceId -> { villa, space }; space is the applied layout entry with its slot
const actors = new Map(); // residentId -> ResidentActor, only the residents on screen
const interp = new SnapshotInterpolator();
const perf = { frames: 0, cpuMs: 0, calls: 0, since: 0 };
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
  const vrm = params.get('vrm');
  if (theme === 'light' || theme === 'dark') c.theme = theme;
  if (quality === 'high' || quality === 'mid' || quality === 'low') c.quality = quality;
  if (adaptive === '0') c.adaptiveResolution = false;
  if (vrm === '0') c.vrm = { enabled: false };
  else if (vrm && vrm !== '1') c.vrm = { url: vrm, modelId: 'demo-local-model' };
  return c;
}

function boot() {
  const transport = hostTransport(window) ?? (params.get('demo') === '1'
    ? createDemoHost({ config: demoConfig(), home: params.get('home') === '1', street: params.get('street') === '1', focus: params.get('focus') })
    : null);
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
  if (!vrmRuntime) vrmRuntime = new VrmRuntime({ onStatus: onVrmStatus });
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
  playerActor.group.visible = sceneMode === 'street';
  playerActor.update({ x: player.x, y: 0, z: player.z, motion: 'idle' }, 0);
  stage.scene.add(playerActor.group);
}

function refreshHomeActors() {
  if (!home || !homeSnapshot) return;
  for (const actor of homeActors.values()) actor.dispose();
  homeActors.clear();
  addHomeActors();
}

function onPageHide() {
  vrmRuntime?.dispose();
  vrmRuntime = null;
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
  stopFrames();
  interp.clear(performance.now());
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

function clearHome() {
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
}

// Camera framing for one interior cell (or the legacy single room).
function frameHome({ redraw = false } = {}) {
  if (!homeSnapshot) return;
  if (interior && currentCell) {
    const room = interiorManifest.rooms.find((r) => r.id === currentCell);
    if (room) {
      const cx = (room.minX + room.maxX) / 2;
      const cz = (room.minZ + room.maxZ) / 2;
      const span = Math.max(room.maxX - room.minX, room.maxZ - room.minZ);
      rig.setBounds({ minX: room.minX, maxX: room.maxX, minZ: room.minZ, maxZ: room.maxZ }, { margin: 0, maxDistance: span * 2 });
      stage.camera.fov = 60;
      stage.camera.updateProjectionMatrix();
      // The real shell has solid walls, so the camera must stand inside the cell: 1.2 m in from
      // the far corner at eye height, looking across the room at the cell centre.
      const inset = Math.min(1.2, span * 0.18);
      const eye = { x: room.maxX - inset, y: 1.7, z: room.maxZ - inset };
      const target = { x: cx, y: 1.0, z: cz };
      const dx = eye.x - target.x; const dy = eye.y - target.y; const dz = eye.z - target.z;
      const radius = Math.max(0.5, Math.hypot(dx, dy, dz));
      const view = { target, radius, az: Math.atan2(dx, dz), elev: Math.asin(Math.max(-1, Math.min(1, dy / radius))) };
      rig.jumpTo(view, { mode: 'home', spaceId: homeSnapshot.space.spaceId, quiet: true });
      stage.fitShadow({ minX: room.minX, maxX: room.maxX, minZ: room.minZ, maxZ: room.maxZ }, 3.2);
      stage.shadowsDirty();
      if (redraw) flags.readyPending = true;
      overviewButton.hidden = true;
      requestRender();
      return;
    }
  }
  if (!home) return;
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
  homeSnapshot = r.home;
  sceneMode = 'home';
  setStreetVisible(false);
  if (interiorManifest) {
    enterInterior();
  } else {
    home = buildHome(r.home.space, { theme: config.theme, roomId: r.home.roomId });
    stage.scene.add(home.group);
    addHomeActors();
  }
  counts = { shown: homeActors.size, culled: 0, unplaced: 0 };
  flags.laidOut = true;
  frameHome({ redraw: true });
}

// Multi-cell interior: build the procedural cells/doors, spawn the player just inside the entry
// door and load the entry cell plus its neighbours.
function enterInterior() {
  doorStates = createDoorStates(interiorManifest);
  interior = buildInterior(interiorManifest, doorStates, { theme: config.theme, useAssets: params.get('assets') !== '0' });
  stage.scene.add(interior.group);
  const entry = interiorManifest.doors.find((d) => d.connects.includes('outside')) ?? interiorManifest.doors[0];
  const defaultCell = entry.connects.find((c) => c !== 'outside') ?? interiorManifest.rooms[0].id;
  // ?cell=<id> (demo/evidence) starts in a given cell next to one of its hinged doors.
  const requested = params.get('cell');
  currentCell = interiorManifest.rooms.some((r) => r.id === requested) ? requested : defaultCell;
  const startDoor = interiorManifest.doors.find((d) => d.openDeg !== null && d.connects.includes(currentCell) && !d.connects.includes('outside'))
    ?? interiorManifest.doors.find((d) => d.connects.includes(currentCell));
  const spawn = startDoor ? spawnInside(interiorManifest, startDoor, currentCell) : spawnInside(interiorManifest, entry, currentCell);
  interior.setCells(loadedCells(interiorManifest, currentCell));
  interiorPlayer = createPlayer(spawn.x, spawn.z);
  if (playerActor) {
    playerActor.group.visible = true;
    playerActor.update({ x: spawn.x, y: 0, z: spawn.z, motion: 'idle' }, 0);
  }
  addHomeActors();
  setControlsVisible(true);
}

// Switch the active cell (door passage or home-room); reload cells and reframe the camera.
function setCell(roomId, { report = true } = {}) {
  if (!interior || !interiorManifest.rooms.some((r) => r.id === roomId)) return false;
  currentCell = roomId;
  interior.setCells(loadedCells(interiorManifest, roomId));
  if (report && bridge && !bridge.dead) bridge.send('room-change', roomChangePayload({ roomId }));
  frameHome({ redraw: true });
  return true;
}

// The own-home residents (self / own_ai) use the same VRM-or-chibi factory as the street.
function addHomeActors() {
  if (!homeSnapshot) return;
  const parent = interior ? interior.group : home?.group;
  if (!parent) return;
  const room = interiorManifest?.rooms.find((r) => r.id === currentCell);
  for (const resident of homeSnapshot.residents) {
    const actor = createResidentActor({
      id: resident.residentId,
      spaceId: resident.spaceId,
      role: resident.role,
      label: resident.label ?? '',
    });
    let x = Math.min(3, Math.max(-3, resident.x));
    let z = Math.min(3, Math.max(-3, resident.z));
    if (room) {
      x = Math.min(room.maxX - 0.6, Math.max(room.minX + 0.6, (room.minX + room.maxX) / 2 + resident.x * 0.3));
      z = Math.min(room.maxZ - 0.6, Math.max(room.minZ + 0.6, (room.minZ + room.maxZ) / 2 + resident.z * 0.3));
    }
    const position = { x, y: 0, z, motion: 'idle' };
    actor.group.position.set(x, 0, z);
    actor.group.userData.spaceId = resident.spaceId;
    actor.update(position, 0);
    homeActors.set(resident.residentId, actor);
    parent.add(actor.group);
  }
}

function onHomeRoom(p, ref) {
  const r = validateHomeRoom(p);
  if (!r.roomId) {
    reportErrors(r.errors, ref);
    return;
  }
  if (interior) {
    if (!setCell(r.roomId, { report: false })) {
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

// host -> page door-state: the host is authoritative (permission for friend doors lives there).
function onDoorState(p, ref) {
  const r = validateDoorState(p);
  if (!r.door) {
    reportErrors(r.errors, ref);
    return;
  }
  reportErrors(r.errors, ref);
  if (!doorStates) return;
  setDoorTarget(doorStates, r.door.doorId, r.door.state === 'open');
  requestRender();
}

// ---- camera ----

function flyOverview() {
  if (!rig) return;
  follow = false;
  rig.flyTo(overviewView(bounds, lens()), { mode: 'overview' });
  syncButton();
  requestRender();
}

function flyVilla(spaceId) {
  const rec = villas.get(spaceId);
  if (!rec) return false;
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
  if (mode === 'overview') bridge.send('camera', cameraPayload('overview'));
  // camera knows only overview and villa: a resident focus reports the villa the resident is at.
  else if (spaceId) bridge.send('camera', cameraPayload('villa', spaceId));
}

function onUserMove() {
  follow = false;
  syncButton();
  refreshResidents();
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
  if (sceneMode === 'home' || !rig || rig.dragging) return;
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
  releaseStick();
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

// Advances the camera and the residents, draws one frame and says whether another one is needed.
function step(now) {
  const dt = lastFrame === 0 ? 0 : Math.min(0.1, (now - lastFrame) / 1000);
  lastFrame = now;
  trackFrameInterval(now);
  const t0 = performance.now();
  let busy = rig.update(now);
  if (sceneMode === 'street') {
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
    if (player && playerActor) {
      const move = moveVector(stick, rig.view.az);
      const bx = player.x;
      const bz = player.z;
      stepPlayer(player, move, dt, world);
      followPlayer(player.x - bx, player.z - bz);
      if (playerActor.update({ x: player.x, y: 0, z: player.z, motion: player.moving ? 'walk' : 'idle' }, dt, { visible: true })) busy = true;
      if (player.moving) busy = true;
      if (config.walk && player.moving && now - lastInput >= INPUT_INTERVAL_MS) {
        lastInput = now;
        inputSeq += 1;
        bridge.send('input', inputPayload({ seq: inputSeq, moveX: move.x, moveZ: move.z, x: player.x, z: player.z }));
      }
    }
  } else if (sceneMode === 'home' && interior && interiorPlayer) {
    // Interior walking: collide with walls / furniture / closed doors of the loaded cells, and
    // switch cell when the player passes through an open doorway.
    const move = moveVector(stick, rig.view.az);
    const world = interiorWorld(interiorManifest, doorStates, interior.cells);
    const before = roomAt(interiorManifest, interiorPlayer.x, interiorPlayer.z);
    stepPlayer(interiorPlayer, move, dt, world);
    const after = roomAt(interiorManifest, interiorPlayer.x, interiorPlayer.z);
    if (after && after !== before && after !== currentCell) {
      const door = passageDoor(interiorManifest, doorStates, before, after);
      if (door) setCell(after);
    }
    if (playerActor) {
      if (playerActor.update({ x: interiorPlayer.x, y: 0, z: interiorPlayer.z, motion: interiorPlayer.moving ? 'walk' : 'idle' }, dt, { visible: true })) busy = true;
    }
    if (interiorPlayer.moving) busy = true;
    if (stepDoors(doorStates, dt)) { interior.applyDoorAngles(); busy = true; }
  }
  stage.setViewDistance(sceneMode === 'home' ? 18 : rig.view.radius);
  perf.calls = stage.render();
  perf.frames += 1;
  perf.cpuMs += performance.now() - t0;
  if (flags.readyPending) {
    flags.readyPending = false;
    bridge.send('ready', readyPayload({ restored: false, spaces: sceneMode === 'home' ? 1 : villas.size, residents: sceneMode === 'home' ? homeActors.size : actors.size }));
  }
  if (flags.restoredPending) {
    flags.restoredPending = false;
    bridge.send('ready', readyPayload({ restored: true, spaces: sceneMode === 'home' ? 1 : villas.size, residents: sceneMode === 'home' ? homeActors.size : actors.size }));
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

function setControlsVisible(visible) {
  if (stickEl) stickEl.hidden = !visible;
  if (interactEl) interactEl.hidden = !visible;
}

// The camera keeps its orbit angles and moves with the player.
function followPlayer(dx, dz) {
  if (!follow || !rig || rig.flight || (dx === 0 && dz === 0)) return;
  rig.controls.target.x += dx;
  rig.controls.target.z += dz;
  stage.camera.position.x += dx;
  stage.camera.position.z += dz;
}

function startFollow() {
  if (!player || !rig) return;
  follow = true;
  // A third-person view from above and behind: high enough to see over fences and hedges.
  if (!rig.flight) rig.flyTo({ target: { x: player.x, y: 0.9, z: player.z }, radius: 16, az: rig.view.az, elev: 0.62 }, { mode: 'free' });
  requestRender();
}

function releaseStick() {
  stick.x = 0;
  stick.y = 0;
  stick.active = false;
  stick.magnitude = 0;
  if (knobEl) knobEl.style.transform = 'translate(0px, 0px)';
}

function bindStick() {
  if (!stickEl) return;
  let pointerId = null;
  const update = (e) => {
    const r = stickEl.getBoundingClientRect();
    const radius = Math.max(1, r.width / 2);
    const dx = e.clientX - (r.left + r.width / 2);
    const dy = e.clientY - (r.top + r.height / 2);
    Object.assign(stick, stickVector(dx, dy, radius));
    const len = Math.hypot(dx, dy) || 1;
    const reach = Math.min(1, len / radius) * Math.max(0, radius - 22);
    if (knobEl) knobEl.style.transform = `translate(${(dx / len) * reach}px, ${(dy / len) * reach}px)`;
    if (stick.active && !follow) startFollow();
    requestRender();
  };
  const end = (e) => {
    if (e.pointerId !== pointerId) return;
    pointerId = null;
    releaseStick();
    requestRender();
  };
  stickEl.addEventListener('pointerdown', (e) => {
    pointerId = e.pointerId;
    try { stickEl.setPointerCapture(e.pointerId); } catch { /* synthetic pointers cannot be captured */ }
    update(e);
    e.preventDefault();
  });
  stickEl.addEventListener('pointermove', (e) => { if (e.pointerId === pointerId) update(e); });
  stickEl.addEventListener('pointerup', end);
  stickEl.addEventListener('pointercancel', end);
}

function onPlayer(p, ref) {
  const r = validatePlayer(p);
  if (!r.player) {
    reportErrors(r.errors, ref);
    return;
  }
  if (!player) return;
  const bx = player.x;
  const bz = player.z;
  if (correctPlayer(player, r.player) > 0) {
    followPlayer(player.x - bx, player.z - bz);
    requestRender();
  }
}

// The nearest thing the interact button can act on: an interior door, a villa door or a resident.
function nearestTarget() {
  if (sceneMode === 'home' && interior && interiorPlayer) {
    let best = null;
    let bestD = INTERACT_RANGE;
    for (const d of interiorManifest.doors) {
      if (d.connects.includes('outside')) continue;
      const span = doorSpan(d);
      const s = span.alongX
        ? { x: (span.lo + span.hi) / 2, z: doorLine(d) }
        : { x: doorLine(d), z: (span.lo + span.hi) / 2 };
      const dist = Math.hypot(s.x - interiorPlayer.x, s.z - interiorPlayer.z);
      if (dist < bestD) { bestD = dist; best = { kind: 'door', id: d.id }; }
    }
    return best;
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

// Interact: interior doors toggle locally and report door-interact; the own villa's front door
// requests entry (enter-home); other taps are reported for the host to interpret.
function onInteract() {
  if (bridge.dead) return;
  if (sceneMode === 'home' && interior && interiorPlayer) {
    const t = nearestTarget();
    if (!t || t.kind !== 'door') return;
    const open = !isDoorOpen(doorStates, t.id);
    toggleDoor(doorStates, t.id);
    interior.applyDoorAngles();
    bridge.send('door-interact', doorInteractPayload({ doorId: t.id, open }));
    requestRender();
    return;
  }
  if (!player || sceneMode !== 'street') return;
  const t = nearestTarget();
  if (!t) return;
  if (t.kind === 'villa') {
    const rec = villas.get(t.id);
    if (rec?.space.relation === 'self') {
      bridge.send('enter-home', enterHomePayload({ spaceId: t.id, doorId: 'entry' }));
    } else {
      bridge.send('tap', tapPayload('villa', t.id));
    }
  } else {
    bridge.send('tap', tapPayload('resident', t.id, actors.get(t.id).group.userData.spaceId));
  }
}

// ---- taps ----

// One finger, moving less than 10 px and lifted within 300 ms; anything else belongs to the camera.
function bindTaps(canvas) {
  const down = new Map();
  let multi = false;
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

// Residents win within 28 px of their middle on screen; otherwise the ray picks a villa's plot.
// Taps on the road or the field are not reported.
function tapAt(clientX, clientY) {
  if (sceneMode === 'home' || !flags.laidOut || bridge.dead) return;
  const rect = stage.canvas.getBoundingClientRect();
  const x = clientX - rect.left;
  const y = clientY - rect.top;
  const camera = stage.camera;
  camera.updateMatrixWorld();
  let best = null;
  let bestD = RESIDENT_TAP_PX;
  for (const actor of actors.values()) {
    tmp.set(0, actor.pickHeight ?? ACTOR_HEIGHT * 0.5, 0);
    actor.group.localToWorld(tmp);
    tmp.project(camera);
    if (tmp.z < -1 || tmp.z > 1) continue;
    const d = Math.hypot(((tmp.x + 1) / 2) * rect.width - x, ((1 - tmp.y) / 2) * rect.height - y);
    if (d < bestD) {
      bestD = d;
      best = actor;
    }
  }
  if (best) {
    bridge.send('tap', tapPayload('resident', best.id, best.group.userData.spaceId));
    return;
  }
  ndc.set((x / rect.width) * 2 - 1, 1 - (y / rect.height) * 2);
  raycaster.setFromCamera(ndc, camera);
  const hit = raycaster.intersectObjects([...villas.values()].map((r) => r.villa.pick), false)[0];
  if (!hit) return;
  const spaceId = hit.object.userData.spaceId;
  bridge.send('tap', tapPayload('villa', spaceId));
  flyVilla(spaceId);
}

// ---- stats ----

function startStats(ms) {
  if (statsTimer !== null) clearInterval(statsTimer);
  statsTimer = null;
  perf.frames = 0;
  perf.cpuMs = 0;
  perf.since = performance.now();
  if (ms >= 1000) statsTimer = setInterval(sendStats, ms);
}

function sendStats() {
  if (bridge.dead) {
    startStats(0);
    return;
  }
  const now = performance.now();
  const secs = Math.max(0.001, (now - perf.since) / 1000);
  const mode = flags.paused ? 'paused' : document.hidden ? 'hidden' : raf !== 0 ? 'running' : 'idle';
  bridge.send('stats', statsPayload({
    fps: perf.frames / secs,
    frameMs: perf.frames > 0 ? perf.cpuMs / perf.frames : 0,
    calls: perf.calls,
    mode,
    pixelRatio: stage.renderer.getPixelRatio(),
    renderScale: stage.renderScale,
    vrm: vrmRuntime ? vrmRuntime.stats() : null,
    ...counts,
  }));
  perf.frames = 0;
  perf.cpuMs = 0;
  perf.since = now;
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
  }),
  interiorGraph: () => {
    if (!interior) return null;
    return { ...(interior.info?.() ?? {}), visible: interior.group.visible, cells: interior.cells };
  },
};

boot();
