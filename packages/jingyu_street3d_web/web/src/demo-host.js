// Synthetic host for ?demo=1 (PROTOCOL.md section 1). It has the shape of Android's Street3DBridge
// object (postMessage plus onmessage): it answers hello with hello-ack, then sends a layout and
// 4 Hz presence. Every id, name and position here is synthetic. Written for this package.
import { PROTOCOL_VERSION } from './protocol.js';
import { preflightPlacement } from './objects.js';

export const DEMO_HZ = 4;
export const DEMO_T0 = 100000;

export const DEMO_SPACES = Object.freeze([
  { spaceId: 'demo-home-1', version: 3, style: 'seaside', mainColor: '#4F8FBF', rooms: [], slot: 0, label: '我的别墅', relation: 'self' },
  { spaceId: 'demo-home-2', version: 1, style: 'forest', rooms: [], slot: 1, label: 'AI 的小屋', relation: 'own_ai' },
  { spaceId: 'demo-home-3', version: 2, style: 'modern', mainColor: '#E07A5F', rooms: [], slot: 2, label: '好友 阿青', relation: 'friend' },
  { spaceId: 'demo-home-4', version: 1, style: 'cyber', rooms: [], slot: 3, label: '霓虹公寓', relation: 'other' },
  { spaceId: 'demo-home-5', version: 1, style: 'chinese_courtyard', rooms: [], slot: 4, label: '青瓦小院', relation: 'friend' },
  { spaceId: 'demo-home-6', version: 1, style: 'seaside', mainColor: '#F2A541', rooms: [], slot: 5, label: '海边小筑', relation: 'other' },
  { spaceId: 'demo-home-7', version: 1, style: 'forest', mainColor: '#7A9E4F', rooms: [], slot: 6, label: '林间木屋', relation: 'other' },
  { spaceId: 'demo-home-8', version: 1, style: 'modern', rooms: [], slot: 7, label: '白色方盒', relation: 'friend' },
]);

// Paths in plot-local metres, all in the front yard (z < 0.5), about 1 m/s. loop: a circle;
// stroll: A to B, wait, back, wait; stay: a fixed point with the given motion. phase is in ms.
// demo-resident-9 has the oldest updatedAt, so with maxResidents 8 it is culled;
// demo-resident-10 lives in a space that is not on the street, so it is unplaced.
export const DEMO_RESIDENTS = Object.freeze([
  { residentId: 'demo-resident-1', spaceId: 'demo-home-1', role: 'self', label: '我', path: { kind: 'stroll', a: [-4, -5.5], b: [2.5, -1.5], period: 18000 } },
  { residentId: 'demo-resident-2', spaceId: 'demo-home-1', role: 'own_ai', label: '小鲸', path: { kind: 'loop', c: [3, -4.5], r: 1.5, period: 9500 } },
  { residentId: 'demo-resident-3', spaceId: 'demo-home-2', role: 'visitor', label: '访客', path: { kind: 'stroll', a: [-3, -2], b: [3.5, -5], period: 17000, phase: 5000 } },
  { residentId: 'demo-resident-4', spaceId: 'demo-home-3', role: 'friend', label: '阿青', path: { kind: 'stay', p: [-1.8, -2.4], motion: 'wave' } },
  { residentId: 'demo-resident-5', spaceId: 'demo-home-4', role: 'other', label: '夜猫', path: { kind: 'loop', c: [-2.5, -3.5], r: 2, period: 12500, phase: 3000 } },
  { residentId: 'demo-resident-6', spaceId: 'demo-home-5', role: 'friend', label: '小满', path: { kind: 'stay', p: [2.6, -2.2], motion: 'sit' } },
  { residentId: 'demo-resident-7', spaceId: 'demo-home-6', role: 'other', label: '阿海', path: { kind: 'stroll', a: [-4.5, -4], b: [1, -6], period: 15000, phase: 9000 } },
  { residentId: 'demo-resident-8', spaceId: 'demo-home-7', role: 'other', label: '松果', path: { kind: 'loop', c: [1.5, -3.5], r: 1.8, period: 11500, phase: 6000 } },
  { residentId: 'demo-resident-9', spaceId: 'demo-home-8', role: 'other', label: '路人', path: { kind: 'stay', p: [0, -4], motion: 'idle' } },
  { residentId: 'demo-resident-10', spaceId: 'demo-home-99', role: 'other', label: '远方', path: { kind: 'stay', p: [0, 0], motion: 'idle' } },
]);

export function pathAt(path, ms) {
  if (path.kind === 'stay') return { x: path.p[0], z: path.p[1], motion: path.motion };
  const u = ((((ms + (path.phase || 0)) % path.period) + path.period) % path.period) / path.period;
  if (path.kind === 'loop') {
    const a = u * Math.PI * 2;
    return { x: path.c[0] + Math.cos(a) * path.r, z: path.c[1] + Math.sin(a) * path.r, motion: 'walk' };
  }
  let k = 0;
  let motion = 'walk';
  if (u < 0.4) k = u / 0.4;
  else if (u < 0.5) { k = 1; motion = 'idle'; }
  else if (u < 0.9) k = 1 - (u - 0.5) / 0.4;
  else motion = 'idle';
  return { x: path.a[0] + (path.b[0] - path.a[0]) * k, z: path.a[1] + (path.b[1] - path.a[1]) * k, motion };
}

const round3 = (v) => Math.round(v * 1000) / 1000;

// ms: time since the demo started; t: the host's monotonic counter for this message.
export function presencePayload(ms, t, startWallMs, includeStreet = false) {
  return {
    t,
    residents: [
      ...DEMO_RESIDENTS.map((r, i) => {
        const p = pathAt(r.path, ms);
        return {
          residentId: r.residentId, spaceId: r.spaceId,
          x: round3(p.x), y: 0, z: round3(p.z), motion: p.motion,
          updatedAt: new Date(startWallMs - i * 60000).toISOString(),
          label: r.label, role: r.role,
        };
      }),
      ...(includeStreet ? [{
        residentId: 'demo-street-walker', spaceId: 'street',
        x: 24, y: 0, z: 0, motion: 'walk',
        updatedAt: new Date(startWallMs).toISOString(),
        label: '散步的小鲸', role: 'own_ai',
      }] : []),
    ],
  };
}

// ---- W5 synthetic fixed-action authority (demo/evidence only; never used with a real host) ----

const W5_ROOM = Object.freeze({ id: 'ldk', minX: -12.5, maxX: 2.5, minZ: -8, maxZ: 1 });
// Only the manifest furniture that matters for the synthetic LDK landing checks. These are
// existing manifest footprints; the demo never invents geometry outside the manifest.
const W5_FURNITURE = Object.freeze([
  { id: 'CoffeeTable', minX: -1.151, maxX: 0.151, minZ: -2.651, maxZ: -1.349 },
  { id: 'LivingArmchair', minX: 0.281, maxX: 1.519, minZ: -6.339, maxZ: -5.061 },
  { id: 'PlantLivingNE', minX: 1.706, maxX: 2.294, minZ: -7.517, maxZ: -6.883 },
  { id: 'DineChairS0', minX: -5.517, maxX: -5.083, minZ: -3.708, maxZ: -3.132 },
]);
const W5_DOORS = Object.freeze([{ minX: 0.05, maxX: 0.95, minZ: 0.94, maxZ: 1.06 }]);

function initialW5Objects() {
  return [
    { objectId: 'light:ldk:ceiling', kind: 'light', roomId: 'ldk', revision: 1, state: 'off', x: -2, z: -4.5 },
    { objectId: 'furn:LivingArmchair', kind: 'seat', roomId: 'ldk', revision: 1, state: 'available', occupiedBySelf: false, x: 0.9, z: -5.7, yaw: 0.25, slotId: '0' },
    { objectId: 'furn:DineChairS0', kind: 'seat', roomId: 'ldk', revision: 2, state: 'occupied', occupiedBySelf: false, x: -5.3, z: -3.42, yaw: 0, slotId: '0' },
    { objectId: 'furn:PlantLivingNE', kind: 'item', roomId: 'ldk', revision: 1, state: 'placed', heldBySelf: false, x: 2, z: -7.2, yaw: 0 },
  ];
}

/**
 * Creates the synthetic W5 authority snapshot. `previous` + `restart` models a host restart:
 * generation increments, every active claim is released and held items return to their safe
 * placed position, while the last safe point is kept for recovery.
 */
const W5_SAFE_POINT = Object.freeze({ x: 10.5, z: -6, yaw: 0, roomId: 'foyer', cellId: 'foyer' });
const W5_VISITOR_SCOPES = Object.freeze(['door', 'light', 'seat']);

export function createW5State({ previous = null, restart = false, busy = [], actor = null, visitor = false } = {}) {
  const safePoint = previous?.safePoint ? { ...previous.safePoint } : { ...W5_SAFE_POINT };
  const objects = initialW5Objects().map((object) => {
    if (restart || !previous) return object;
    const kept = previous.objects?.find((item) => item.objectId === object.objectId);
    return kept ? { ...kept, occupiedBySelf: false, heldBySelf: false, state: kept.kind === 'seat' && kept.objectId === 'furn:DineChairS0' ? 'occupied' : kept.kind === 'item' ? 'placed' : kept.state } : object;
  });
  const generation = previous ? (previous.generation ?? 0) + (restart ? 1 : 0) : 1;
  const position = actor ?? (previous && !restart ? previous.actor : null) ?? { x: safePoint.x, z: safePoint.z, yaw: safePoint.yaw ?? 0, roomId: safePoint.roomId ?? 'foyer' };
  const isVisitor = visitor || previous?.visitor === true;
  return {
    layoutVersion: 1,
    generation,
    objects,
    safePoint,
    actor: { x: position.x, z: position.z, yaw: position.yaw ?? 0, roomId: position.roomId ?? 'foyer' },
    busy: [...busy],
    claimSeq: previous?.claimSeq ?? 0,
    visitor: isVisitor,
    allowedInteractions: isVisitor ? [...W5_VISITOR_SCOPES] : null,
  };
}

/** Normalises a persisted synthetic snapshot; malformed persisted data falls back to a fresh scene. */
export function restoreW5State(raw) {
  if (!raw || raw.layoutVersion !== 1 || !Array.isArray(raw.objects) || !raw.safePoint) return createW5State();
  const initial = initialW5Objects();
  const objects = initial.map((fallback) => {
    const saved = raw.objects.find((item) => item?.objectId === fallback.objectId);
    return saved && saved.kind === fallback.kind ? { ...fallback, ...saved } : fallback;
  });
  const position = raw.actor && Number.isFinite(raw.actor.x) && Number.isFinite(raw.actor.z)
    ? raw.actor : { x: raw.safePoint.x, z: raw.safePoint.z, yaw: raw.safePoint.yaw ?? 0, roomId: 'ldk' };
  return {
    layoutVersion: 1,
    generation: Number.isInteger(raw.generation) ? raw.generation : 1,
    objects,
    safePoint: { ...raw.safePoint },
    actor: { x: position.x, z: position.z, yaw: position.yaw ?? 0, roomId: position.roomId ?? 'foyer' },
    busy: Array.isArray(raw.busy) ? raw.busy.filter((id) => typeof id === 'string') : [],
    claimSeq: Number.isInteger(raw.claimSeq) ? raw.claimSeq : 0,
    visitor: raw.visitor === true,
    allowedInteractions: raw.visitor === true ? [...W5_VISITOR_SCOPES] : null,
  };
}

/**
 * Pure synthetic host reducer for one page interact request. Returns { state, receipt, changed }.
 * Rejections return the exact same state object; completions update only the authoritative object
 * and (for sit/stand) the actor landing/safe point.
 */
export function reduceW5Interact(state, request) {
  const action = request?.action;
  const objectId = request?.objectId;
  const object = state.objects.find((item) => item.objectId === objectId);
  const reject = (reason, extra = {}) => ({
    state,
    changed: false,
    receipt: {
      requestId: String(request?.requestId ?? ''), commandId: `w5-command-${request?.requestId ?? ''}`,
      action, objectId, status: 'rejected', reason,
      objectRevision: object?.revision ?? 0, layoutVersion: state.layoutVersion,
      ...(object ? { state: object.state } : {}), ...extra,
    },
  });
  if (!object) return reject('object_not_found');
  if (state.visitor && (action === 'item.pick' || action === 'item.place' || !W5_VISITOR_SCOPES.includes(action === 'light.toggle' ? 'light' : 'seat'))) return reject('forbidden');
  if (request?.layoutVersion !== undefined && request.layoutVersion !== state.layoutVersion) return reject('stale_layout');
  if (request?.expectedObjectRevision !== undefined && request.expectedObjectRevision !== object.revision) return reject('stale_object_revision');
  const kindFor = { 'light.toggle': 'light', 'seat.sit': 'seat', 'seat.stand': 'seat', 'item.pick': 'item', 'item.place': 'item' };
  if (!kindFor[action] || kindFor[action] !== object.kind) return reject('invalid_argument');
  if (action === 'seat.sit' && object.state === 'occupied' && object.occupiedBySelf !== true) return reject('seat_occupied');
  if (action === 'seat.sit' && object.occupiedBySelf === true) return reject('already_seated');
  if (action === 'seat.stand' && object.occupiedBySelf !== true) return reject('not_seated');
  if (action === 'item.pick' && object.state === 'held') return reject('item_held');
  if (action === 'item.place' && object.heldBySelf !== true) return reject('not_holding');
  if (state.busy?.includes(objectId)) return reject('object_in_use');

  const actor = state.actor;
  if (action === 'item.pick' && Math.hypot(object.x - actor.x, object.z - actor.z) > 1.5 + 1e-9) return reject('too_far');
  let landing = null;
  if (action === 'item.place') {
    const checked = preflightPlacement({
      target: request.target, actor, room: W5_ROOM,
      item: { objectId, roomId: object.roomId, halfX: 0.3, halfZ: 0.32, furnitureId: objectId.replace(/^furn:/, '') },
      furniture: W5_FURNITURE, objects: state.objects, doorZones: W5_DOORS,
    });
    if (!checked.ok) return reject(checked.reason);
    landing = { roomId: 'ldk', ...checked.landing };
  }

  const nextObject = { ...object, revision: object.revision + 1 };
  let safePoint = state.safePoint;
  let nextActor = actor;
  if (action === 'light.toggle') nextObject.state = object.state === 'on' ? 'off' : 'on';
  if (action === 'seat.sit') {
    nextObject.state = 'occupied';
    nextObject.occupiedBySelf = true;
    landing = { roomId: 'ldk', x: object.x, z: object.z, yaw: object.yaw ?? 0 };
    nextActor = { ...actor, x: object.x, z: object.z, yaw: object.yaw ?? 0 };
    safePoint = { x: object.x, z: object.z, yaw: object.yaw ?? 0, roomId: 'ldk', cellId: 'ldk' };
  } else if (action === 'seat.stand') {
    nextObject.state = 'available';
    nextObject.occupiedBySelf = false;
    const spot = { x: object.x, z: Math.min(W5_ROOM.maxZ - 0.5, object.z + 1.0), yaw: 0 };
    landing = { roomId: 'ldk', ...spot };
    nextActor = { ...actor, ...spot };
    safePoint = { ...spot, roomId: 'ldk', cellId: 'ldk' };
  } else if (action === 'item.pick') {
    nextObject.state = 'held';
    nextObject.heldBySelf = true;
  } else if (action === 'item.place') {
    nextObject.state = 'placed';
    nextObject.heldBySelf = false;
    nextObject.x = landing.x;
    nextObject.z = landing.z;
    if (Number.isFinite(landing.yaw)) nextObject.yaw = landing.yaw;
  }
  const claim = action === 'seat.sit' || action === 'item.pick' ? `claim-${state.claimSeq + 1}` : undefined;
  const next = {
    ...state,
    generation: state.generation,
    objects: state.objects.map((item) => (item.objectId === objectId ? nextObject : item)),
    safePoint,
    actor: nextActor,
    claimSeq: state.claimSeq + (claim ? 1 : 0),
  };
  const receipt = {
    requestId: String(request.requestId ?? ''), commandId: `w5-command-${request.requestId ?? ''}`,
    action, objectId, status: 'completed', state: nextObject.state,
    objectRevision: nextObject.revision, layoutVersion: state.layoutVersion,
  };
  if (claim) receipt.claimId = claim;
  if (landing) receipt.landing = landing;
  return { state: next, receipt, changed: true };
}

// The returned object stands in for Street3DBridge. host.received keeps the last 200 page
// messages (the smoke test reads it); host.send / pause / resume let tests act as the host.
export function createDemoHost({
  hz = DEMO_HZ, config = {}, home = false, street = false, focus = null, vrm = null, w3 = false,
  w5 = false, visitor = false, loadW5 = null, saveW5 = null,
  now = () => performance.now(), wallNow = () => Date.now(),
  every = (fn, ms) => setInterval(fn, ms), cancel = (id) => clearInterval(id),
  deliver = (fn) => queueMicrotask(fn),
} = {}) {
  const t0 = now();
  const startWall = wallNow();
  let timer = null;
  let seq = 0;
  let lastT = 0;
  let w5State = w5 ? (loadW5 ? restoreW5State(loadW5()) : createW5State({ visitor })) : null;
  if (w5 && visitor && w5State) w5State = { ...w5State, visitor: true, allowedInteractions: [...W5_VISITOR_SCOPES] };
  const persistW5 = () => { if (w5 && saveW5) { try { saveW5(JSON.parse(JSON.stringify(w5State))); } catch { /* storage may be unavailable */ } } };
  const host = {
    onmessage: null,
    received: [],
    postMessage(json) {
      let msg = null;
      try { msg = JSON.parse(json); } catch { return; }
      host.received.push(msg);
      if (host.received.length > 200) host.received.shift();
      if (msg && msg.type === 'hello') start();
      else if (msg && msg.type === 'input') onInput(msg.payload);
      else if (msg && msg.type === 'enter-home') onEnterHome(msg.payload);
      else if (msg && msg.type === 'door-interact') onDoorInteract(msg.payload);
      else if (msg && msg.type === 'room-change') onRoomChange(msg.payload);
      else if (msg && msg.type === 'interact') onInteractW5(msg.payload);
    },
    send(type, payload = {}) { emit(type, payload); },
    pause() { stop(); emit('pause', {}); },
    resume() { emit('resume', {}); presence(); run(); },
    stop,
    // W5 synthetic-host controls, used by node tests and the evidence driver only.
    w5Snapshot: () => (w5State ? JSON.parse(JSON.stringify(w5State)) : null),
    w5Occupy(objectId, occupied = true) {
      if (!w5State) return false;
      const target = w5State.objects.find((o) => o.objectId === objectId);
      if (!target || target.kind !== 'seat') return false;
      w5State = {
        ...w5State,
        objects: w5State.objects.map((o) => (o.objectId === objectId
          ? { ...o, revision: o.revision + 1, state: occupied ? 'occupied' : 'available', occupiedBySelf: false }
          : o)),
      };
      persistW5();
      emitObjectState();
      return true;
    },
    w5Busy(objectId, busy = true) {
      if (!w5State) return false;
      const set = new Set(w5State.busy);
      if (busy) set.add(objectId); else set.delete(objectId);
      w5State = { ...w5State, busy: [...set] };
      persistW5();
      return true;
    },
    w5SetActor({ x, z, yaw = 0 } = {}) {
      if (!w5State || !Number.isFinite(x) || !Number.isFinite(z)) return false;
      w5State = { ...w5State, actor: { x, z, yaw, roomId: 'ldk' } };
      persistW5();
      seq += 1;
      emit('player', { seq, x, z, yaw, indoor: true, cellId: 'ldk' });
      return true;
    },
    w5Restart() {
      if (!w5State) return false;
      w5State = createW5State({ previous: w5State, restart: true });
      persistW5();
      emit('home', homePayload());
      return true;
    },
  };
  function emit(type, payload) {
    seq += 1;
    const json = JSON.stringify({ v: 1, type, id: `demo-${seq}`, ts: Math.round(wallNow()), payload });
    deliver(() => { if (typeof host.onmessage === 'function') host.onmessage({ data: json }); });
  }
  function hostT() {
    lastT = Math.max(lastT + 1, Math.round(DEMO_T0 + now() - t0));
    return lastT;
  }
  function presence() {
    const t = hostT();
    emit('presence', presencePayload(t - DEMO_T0, t, startWall, street));
  }
  // v1.4: the demo host has no physics; it echoes the page's predicted position as authoritative.
  function onInput(payload) {
    const pos = payload && payload.pos;
    if (!pos || !Number.isFinite(pos.x) || !Number.isFinite(pos.z)) return;
    emit('player', { seq: Number.isInteger(payload.seq) ? payload.seq : 0, x: pos.x, z: pos.z });
  }
  // v1.6: the demo host grants entry to the own home and echoes door requests as door-state.
  // `w3` (evidence only) adds v1.7 object revisions and restores one open door on entry.
  const openDoors = new Set(w3 ? ['ldk_corridor'] : []);
  const doorRevisions = new Map(w3 ? [['ldk_corridor', 3]] : []);
  function homePayload() {
    const visitorHome = !!(w5 && (visitor || w5State?.visitor));
    const rooms = [
      { roomId: 'living', name: '客厅', furniture: [
        { itemId: 'demo-sofa', assetId: 'preset:seaside:sofa', x: 0, y: 0, z: 0, rotation: 0 },
        { itemId: 'demo-table', assetId: 'preset:seaside:table', x: 1.5, y: 2, z: 0, rotation: 90 },
      ] },
      { roomId: 'study', name: '书房', furniture: [
        { itemId: 'demo-desk', assetId: 'preset:seaside:desk', x: 4, y: 0, z: 0, rotation: 180 },
      ] },
    ];
    return {
      space: { ...(visitorHome ? DEMO_SPACES[2] : DEMO_SPACES[0]), rooms },
      residents: visitorHome ? [
        { residentId: 'demo-resident-3', spaceId: 'demo-home-3', x: -1, y: 0, z: -1, motion: 'idle', role: 'friend', label: '阿青' },
        { residentId: 'demo-resident-2', spaceId: 'demo-home-3', x: 2, y: 0, z: 1, motion: 'idle', role: 'own_ai', label: '小鲸' },
        { residentId: 'demo-viewer', spaceId: 'demo-home-3', x: 0, y: 0, z: 0, motion: 'idle', role: 'visitor', label: '我' },
      ] : [
        { residentId: 'demo-resident-1', spaceId: 'demo-home-1', x: -2, y: 0, z: -1, motion: 'idle', role: 'self', label: '我' },
        { residentId: 'demo-resident-2', spaceId: 'demo-home-1', x: 2, y: 0, z: 1, motion: 'idle', role: 'own_ai', label: '小鲸' },
      ],
      localDefault: !visitorHome,
      roomId: w5 ? 'ldk' : 'living',
      ...(w3 ? { doors: [{ doorId: 'ldk_corridor', state: 'open', revision: 3 }] } : {}),
      ...(w5 ? {
        objects: JSON.parse(JSON.stringify(w5State.objects)),
        safePoint: { ...w5State.safePoint },
        layoutVersion: w5State.layoutVersion,
        generation: w5State.generation,
        ...(visitorHome ? {
          viewerId: 'demo-viewer', hostSpaceId: 'demo-home-3', allowedInteractions: [...W5_VISITOR_SCOPES],
          epoch: 4, controlGen: 1,
        } : {}),
      } : {}),
    };
  }
  function emitObjectState() {
    if (!w5 || !w5State) return;
    emit('object-state', {
      layoutVersion: w5State.layoutVersion,
      generation: w5State.generation,
      objects: JSON.parse(JSON.stringify(w5State.objects)),
    });
  }
  function onInteractW5(payload) {
    if (!w5 || !w5State || !payload || typeof payload !== 'object') return;
    const result = reduceW5Interact(w5State, payload);
    w5State = result.state;
    persistW5();
    emit('interact-state', result.receipt);
    if (result.changed) emitObjectState();
  }
  function onEnterHome() {
    emit('home', homePayload());
  }
  function onDoorInteract(payload) {
    const doorId = payload && typeof payload.doorId === 'string' ? payload.doorId : '';
    if (!doorId) return;
    const wantOpen = typeof payload.open === 'boolean' ? payload.open : !openDoors.has(doorId);
    if (wantOpen) openDoors.add(doorId); else openDoors.delete(doorId);
    const state = { doorId, state: wantOpen ? 'open' : 'closed' };
    if (w3) {
      const revision = (doorRevisions.get(doorId) ?? 0) + 1;
      doorRevisions.set(doorId, revision);
      state.revision = revision;
    }
    emit('door-state', state);
  }
  function onRoomChange(payload) {
    // The demo host has no presence cells; it accepts the report without replying.
    void payload;
  }
  function stop() {
    if (timer !== null) { cancel(timer); timer = null; }
  }
  function run() {
    stop();
    timer = every(presence, Math.round(1000 / hz));
  }
  function start() {
    stop();
    emit('hello-ack', {
      v: PROTOCOL_VERSION,
      config: {
        theme: 'light', quality: 'high', maxResidents: 8, statsIntervalMs: 0, walk: true,
        ...(w5 ? { interactions: true } : {}),
        ...(vrm ? { vrm } : {}),
        ...config,
      },
    });
    emit('layout', { spaces: DEMO_SPACES });
    if (home) {
      emit('home', homePayload());
      return;
    }
    presence();
    run();
    // ?focus=<spaceId> flies the camera to one villa, so a screenshot can show a close-up.
    // ?focus=resident:<residentId> flies to one resident instead (VRM close-up evidence).
    if (focus) {
      let payload = typeof focus === 'string' ? { kind: 'villa', id: focus } : focus;
      if (typeof focus === 'string' && focus.startsWith('resident:')) {
        payload = { kind: 'resident', id: focus.slice('resident:'.length) };
      }
      emit('focus', payload);
    }
  }
  return host;
}
