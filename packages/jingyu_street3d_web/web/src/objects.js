// Authoritative object state, placement precheck and reason copy for R3/W5. Pure module: no DOM
// and no three.js, so node --test exercises ordering, receipt projection and UX prechecks.
//
// The host is authoritative. A full object-state/home snapshot is applied by generation and
// layoutVersion; a stale snapshot is ignored and a stale per-object revision inside a newer full
// snapshot cannot rewind that object. interact-state only mutates an object on `completed`.

export const OBJECT_KINDS = Object.freeze(['light', 'seat', 'item']);
export const OBJECT_STATES = Object.freeze({
  light: Object.freeze(['on', 'off']),
  // Movable chairs are both seats and carryable items: held means the chair is in the actor's hands.
  seat: Object.freeze(['available', 'occupied', 'held']),
  item: Object.freeze(['placed', 'held']),
});
export const MAX_OBJECTS = 96;
export const PLACE_RANGE = 1.5;
export const WALL_CLEARANCE = 0.3;
export const FURNITURE_CLEARANCE = 0.3;

export const REASON_TEXT = Object.freeze({
  seat_occupied: '这个座位刚有人坐下',
  item_held: '有人正拿着它',
  object_in_use: '动作进行中，请稍候',
  already_seated: '已经坐下了',
  not_seated: '现在没有坐着',
  not_holding: '手里没有这个物件',
  stale_object_revision: '状态已变化，请重试',
  stale_layout: '房间布局已变化，请重试',
  wrong_room: '物件不在这个房间',
  too_far: '离得太远',
  out_of_room: '这里放不下',
  furniture_collision: '这里放不下',
  door_zone_blocked: '这里放不下',
  object_overlap: '这里放不下',
  no_landing: '这里放不下',
  room_not_found: '这里放不下',
  object_not_found: '找不到这个物件',
  claim_expired: '占用已过期，请重试',
  command_reused: '操作已失效，请重试',
  forbidden: '没有权限做这个动作',
  indoor_requires_invitation: '需要主人邀请才能进入',
  blocked: '已没有互动权限',
  host_absent: '主人不在，稍后再试',
  timeout: '宿主没有回应，请重试',
  pause: '已暂停，动作已取消',
  disconnect: '连接中断，位置已冻结；30 秒内可重连',
  reload: '页面重载，动作已取消',
  host_restart: '宿主已重启，已回到安全点',
});

export function reasonText(reason) {
  return REASON_TEXT[reason] || '现在不能这样做';
}

const isObj = (v) => v !== null && typeof v === 'object' && !Array.isArray(v);
const isNum = (v) => typeof v === 'number' && Number.isFinite(v);
const int = (v) => Number.isInteger(v) && v >= 0;

export function createObjectStore() {
  return { objects: new Map(), layoutVersion: 0, generation: 0 };
}

export function listObjects(store) {
  return store ? [...store.objects.values()] : [];
}

export function getObject(store, objectId) {
  return store?.objects.get(objectId) ?? null;
}

export function objectFlags(object) {
  const occupiedBySelf = object?.occupiedBySelf === true;
  const heldBySelf = object?.heldBySelf === true;
  return {
    mine: occupiedBySelf || heldBySelf,
    occupied: object?.kind === 'seat' && object?.state === 'occupied',
    heldBySelf,
  };
}

function cloneObject(object) { return { ...object }; }

/**
 * Applies a full authoritative snapshot {objects, layoutVersion?, generation?}.
 * Returns { store, applied, staleObjects }. Lower generation/layout is ignored as a whole.
 */
export function replaceObjects(store, snapshot) {
  const source = snapshot && typeof snapshot === 'object' ? snapshot : {};
  const generation = int(source.generation) ? source.generation : store.generation;
  const layoutVersion = int(source.layoutVersion) ? source.layoutVersion : store.layoutVersion;
  if (generation < store.generation || layoutVersion < store.layoutVersion) {
    return { store, applied: false, staleObjects: 0 };
  }
  const newerGeneration = generation > store.generation;
  // A full snapshot replaces the entire set; a stale entry is compared with the old store and
  // skipped, while absent objects are still removed because this message is authoritative.
  const next = new Map();
  let staleObjects = 0;
  for (const raw of Array.isArray(source.objects) ? source.objects : []) {
    if (!isObj(raw) || typeof raw.objectId !== 'string' || raw.objectId.length === 0) continue;
    const previous = store.objects.get(raw.objectId);
    if (previous && !newerGeneration && int(raw.revision) && int(previous.revision) && raw.revision < previous.revision) {
      next.set(raw.objectId, cloneObject(previous));
      staleObjects += 1;
      continue;
    }
    next.set(raw.objectId, cloneObject(raw));
  }
  return {
    store: { objects: next, layoutVersion, generation },
    applied: true,
    staleObjects,
  };
}

/** Projects a completed receipt onto one existing object; rejected receipts change nothing. */
export function applyInteraction(store, receipt) {
  if (!isObj(receipt) || receipt.status !== 'completed' || typeof receipt.objectId !== 'string') {
    return { store, applied: false };
  }
  if (int(receipt.layoutVersion) && receipt.layoutVersion < store.layoutVersion) {
    return { store, applied: false };
  }
  const current = store.objects.get(receipt.objectId);
  if (!current) return { store, applied: false };
  if (int(receipt.objectRevision) && int(current.revision) && receipt.objectRevision < current.revision) {
    return { store, applied: false };
  }
  const next = cloneObject(current);
  if (int(receipt.objectRevision)) next.revision = receipt.objectRevision;
  if (typeof receipt.state === 'string' && OBJECT_STATES[next.kind]?.includes(receipt.state)) next.state = receipt.state;
  if (receipt.action === 'seat.sit') {
    next.state = 'occupied';
    next.occupiedBySelf = true;
  } else if (receipt.action === 'seat.stand') {
    next.state = 'available';
    next.occupiedBySelf = false;
  } else if (receipt.action === 'item.pick') {
    next.state = 'held';
    next.heldBySelf = true;
  } else if (receipt.action === 'item.place') {
    if (!isObj(receipt.landing) || !isNum(receipt.landing.x) || !isNum(receipt.landing.z)) {
      return { store, applied: false };
    }
    // A placed chair is still a seat: available, not an item's placed state.
    next.state = next.kind === 'seat' ? 'available' : 'placed';
    next.heldBySelf = false;
    next.x = receipt.landing.x;
    next.z = receipt.landing.z;
    if (isNum(receipt.landing.yaw)) next.yaw = receipt.landing.yaw;
  } else if (receipt.action === 'light.toggle' && (receipt.state === 'on' || receipt.state === 'off')) {
    next.state = receipt.state;
  } else {
    return { store, applied: false };
  }
  const objects = new Map(store.objects);
  objects.set(next.objectId, next);
  return { store: { ...store, objects }, applied: true };
}

/** The one action the `#interact` button should offer for an object under current authority. */
export function actionForObject(object, { seatedObjectId = null, heldObjectId = null, allowedInteractions = null } = {}) {
  if (!object) return null;
  const allowed = (scope) => !Array.isArray(allowedInteractions) || allowedInteractions.includes(scope);
  if (object.kind === 'light') return allowed('light') ? 'light.toggle' : null;
  if (object.kind === 'seat') {
    if (object.state === 'held') {
      // A carried movable chair is placed like an item; a chair held by someone else is untouchable.
      if (object.heldBySelf !== true) return null;
      if (heldObjectId && heldObjectId !== object.objectId) return null;
      return allowed('item') ? 'item.place' : null;
    }
    // A remote claim must never be resumed by a local guess after disconnect/reload: the page
    // only offers stand when its own authoritative context says it is seated on this slot.
    if (object.occupiedBySelf === true) return seatedObjectId === object.objectId ? 'seat.stand' : null;
    // An occupied seat is still a valid request target: the host owns the contention decision and
    // answers `seat_occupied`; the page never enters a sit pose from this local observation.
    if (seatedObjectId || heldObjectId || !allowed('seat')) return null;
    return 'seat.sit';
  }
  if (object.kind === 'item') {
    if (object.heldBySelf === true) return heldObjectId === object.objectId && allowed('item') ? 'item.place' : null;
    if (heldObjectId || seatedObjectId || object.state !== 'placed' || !allowed('item')) return null;
    return 'item.pick';
  }
  return null;
}

function overlaps(a, b) {
  return a.minX <= b.maxX && a.maxX >= b.minX && a.minZ <= b.maxZ && a.maxZ >= b.minZ;
}

/**
 * Pure client UX precheck for an item landing target. It follows the host's stable reason order
 * (range -> room bounds -> doorway -> furniture -> dynamic objects), never mutates state, and is
 * only a hint: Flutter/host still re-validates the request.
 */
export function preflightPlacement({
  target, actor, room, item = {}, furniture = [], objects = [], doorZones = [], range = PLACE_RANGE,
} = {}) {
  if (!isObj(target) || !isNum(target.x) || !isNum(target.z)) return { ok: false, reason: 'no_landing', landing: null };
  if (!room || actor?.roomId !== room.id || (item.roomId && item.roomId !== room.id)) return { ok: false, reason: 'wrong_room', landing: null };
  if (Math.hypot(target.x - actor.x, target.z - actor.z) > range + 1e-9) return { ok: false, reason: 'too_far', landing: null };
  const halfX = isNum(item.halfX) ? item.halfX : 0.25;
  const halfZ = isNum(item.halfZ) ? item.halfZ : 0.25;
  const box = { minX: target.x - halfX, maxX: target.x + halfX, minZ: target.z - halfZ, maxZ: target.z + halfZ };
  if (box.minX < room.minX + WALL_CLEARANCE || box.maxX > room.maxX - WALL_CLEARANCE
    || box.minZ < room.minZ + WALL_CLEARANCE || box.maxZ > room.maxZ - WALL_CLEARANCE) {
    return { ok: false, reason: 'out_of_room', landing: null };
  }
  for (const zone of doorZones) {
    if (isObj(zone) && overlaps(box, {
      minX: zone.minX - 0.3, maxX: zone.maxX + 0.3, minZ: zone.minZ - 0.3, maxZ: zone.maxZ + 0.3,
    })) return { ok: false, reason: 'door_zone_blocked', landing: null };
  }
  for (const f of furniture) {
    if (!isObj(f) || (item.furnitureId && f.id === item.furnitureId)) continue;
    if (overlaps(box, {
      minX: f.minX - FURNITURE_CLEARANCE, maxX: f.maxX + FURNITURE_CLEARANCE,
      minZ: f.minZ - FURNITURE_CLEARANCE, maxZ: f.maxZ + FURNITURE_CLEARANCE,
    })) return { ok: false, reason: 'furniture_collision', landing: null };
  }
  for (const other of objects) {
    if (!isObj(other) || other.objectId === item.objectId || other.state === 'held' || other.kind === 'light') continue;
    if (other.roomId !== room.id || !isNum(other.x) || !isNum(other.z)) continue;
    const ox = isNum(other.halfX) ? other.halfX : 0.25;
    const oz = isNum(other.halfZ) ? other.halfZ : 0.25;
    if (overlaps(box, {
      minX: other.x - ox - FURNITURE_CLEARANCE, maxX: other.x + ox + FURNITURE_CLEARANCE,
      minZ: other.z - oz - FURNITURE_CLEARANCE, maxZ: other.z + oz + FURNITURE_CLEARANCE,
    })) return { ok: false, reason: 'object_overlap', landing: null };
  }
  const landing = { x: target.x, z: target.z };
  if (isNum(target.yaw)) landing.yaw = target.yaw;
  return { ok: true, reason: null, landing };
}

/** Validates a persisted/restored safe point; malformed values fall back without inventing motion. */
export function restoreSafePoint(safePoint, fallback = null) {
  const clean = (p) => {
    if (!isObj(p) || !isNum(p.x) || !isNum(p.z)) return null;
    const out = { x: p.x, z: p.z };
    if (isNum(p.yaw)) out.yaw = p.yaw;
    if (typeof p.roomId === 'string') out.roomId = p.roomId;
    if (typeof p.cellId === 'string') out.cellId = p.cellId;
    return out;
  };
  return clean(safePoint) ?? clean(fallback);
}

/**
 * Presentation footprint for an authoritative object. It only uses coordinates and manifest
 * furniture that already exist; the renderer never invents geometry outside the manifest.
 */
export function objectVisualSpec(object, manifest = null) {
  const furnitureId = typeof object?.objectId === 'string' && object.objectId.startsWith('furn:')
    ? object.objectId.slice('furn:'.length) : null;
  const furniture = furnitureId && Array.isArray(manifest?.furniture)
    ? manifest.furniture.find((f) => f.id === furnitureId) ?? null : null;
  const fallbackX = furniture ? (furniture.minX + furniture.maxX) / 2 : 0;
  const fallbackZ = furniture ? (furniture.minZ + furniture.maxZ) / 2 : 0;
  const x = isNum(object?.x) ? object.x : fallbackX;
  const z = isNum(object?.z) ? object.z : fallbackZ;
  const yaw = isNum(object?.yaw) ? object.yaw : 0;
  const halfX = furniture ? Math.round((furniture.maxX - furniture.minX) * 500) / 1000 : 0.26;
  const halfZ = furniture ? Math.round((furniture.maxZ - furniture.minZ) * 500) / 1000 : 0.26;
  const height = furniture && isNum(furniture.height) ? furniture.height : object?.kind === 'light' ? 0.35 : 0.8;
  return {
    objectId: object?.objectId ?? '', kind: object?.kind ?? 'item', roomId: object?.roomId ?? '',
    furnitureId, asset: furniture?.asset ?? null, x, z, yaw, halfX, halfZ, height,
    canonicalX: fallbackX, canonicalZ: fallbackZ,
    moved: Math.hypot(x - fallbackX, z - fallbackZ) > 0.15,
  };
}

/** Player visibility must survive a VRM refresh while the local player is inside an interior. */
export function playerVisualVisible(sceneMode, hasInteriorPlayer) {
  return sceneMode === 'street' || (sceneMode === 'home' && hasInteriorPlayer === true);
}

/** Quality-bounded local light and emissive values for a light object (no post-processing). */
export function lightVisualProfile(quality, on) {  const intensity = { low: 1.0, mid: 3.0, high: 6.0 }[quality] ?? 6.0;
  return {
    on: on === true,
    intensity: on === true ? intensity : 0,
    emissive: on === true ? 2.4 : 0.04,
    color: 0xffd58a,
  };
}
