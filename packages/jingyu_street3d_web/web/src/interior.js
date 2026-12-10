// Structured procedural interior: room cells, door entities (open/close + collision + passage
// trigger) and furniture placeholders, driven by a bundled manifest derived from the Blender
// layout metadata. Pure module: no DOM, no three.js, so node --test drives it directly.
// The real per-room GLB meshes are a follow-up asset ticket; this module's room/door ids and
// furniture footprints match that metadata so meshes can replace the placeholders later.

export const WALL_THICKNESS = 0.12;
export const DOOR_THICKNESS = 0.06;
export const DOOR_OPEN_SECONDS = 0.6;
export const OPEN_THRESHOLD = 0.5;

const isObj = (v) => v !== null && typeof v === 'object' && !Array.isArray(v);
const isNum = (v) => typeof v === 'number' && Number.isFinite(v);

/** Validates a bundled interior manifest; returns { manifest, errors }. */
export function validateManifest(raw) {
  const errors = [];
  if (!isObj(raw)) return { manifest: null, errors: ['interior manifest is not an object'] };
  if (!Array.isArray(raw.rooms) || raw.rooms.length === 0) errors.push('interior.rooms is empty');
  if (!Array.isArray(raw.doors)) errors.push('interior.doors is not an array');
  const rooms = (raw.rooms ?? []).filter((r) => isObj(r) && typeof r.id === 'string'
    && isNum(r.minX) && isNum(r.maxX) && isNum(r.minZ) && isNum(r.maxZ) && r.maxX > r.minX && r.maxZ > r.minZ);
  const ids = new Set(rooms.map((r) => r.id));
  const doors = (raw.doors ?? []).filter((d) => isObj(d) && typeof d.id === 'string'
    && (d.axis === 'x' || d.axis === 'y') && isNum(d.line) && isNum(d.width) && d.width > 0
    && isObj(d.hinge) && isNum(d.hinge.x) && isNum(d.hinge.z)
    && Array.isArray(d.connects) && d.connects.length === 2);
  for (const d of doors) {
    for (const c of d.connects) if (c !== 'outside' && !ids.has(c)) errors.push(`door ${d.id} connects unknown room ${c}`);
  }
  const furniture = (raw.furniture ?? []).filter((f) => isObj(f) && typeof f.id === 'string'
    && isNum(f.minX) && isNum(f.maxX) && isNum(f.minZ) && isNum(f.maxZ) && isNum(f.height));
  return {
    manifest: errors.length ? null : {
      wallHeight: isNum(raw.wallHeight) ? raw.wallHeight : 3,
      doorHeight: isNum(raw.doorHeight) ? raw.doorHeight : 2.1,
      rooms, doors, furniture,
    },
    errors,
  };
}

/** Door runtime states: open fraction 0..1 easing toward target (0 closed, 1 open). */
export function createDoorStates(manifest) {
  const states = new Map();
  for (const d of manifest.doors) {
    const arch = d.openDeg === null || d.openDeg === undefined;
    states.set(d.id, { id: d.id, open: arch ? 1 : 0, target: arch ? 1 : 0, arch, openDeg: d.openDeg ?? 90 });
  }
  return states;
}

export function setDoorTarget(states, doorId, open) {
  const s = states.get(doorId);
  if (!s || s.arch) return false;
  s.target = open ? 1 : 0;
  return true;
}

export function toggleDoor(states, doorId) {
  const s = states.get(doorId);
  if (!s || s.arch) return false;
  s.target = s.target > 0.5 ? 0 : 1;
  return true;
}

/** Advances door easing; returns true while any door is still moving. */
export function stepDoors(states, dt) {
  let busy = false;
  const step = Math.max(0, Number(dt) || 0) / DOOR_OPEN_SECONDS;
  for (const s of states.values()) {
    if (s.arch) continue;
    const d = s.target - s.open;
    if (Math.abs(d) < 1e-3) { s.open = s.target; continue; }
    s.open += Math.sign(d) * Math.min(Math.abs(d), step);
    busy = true;
  }
  return busy;
}

export function doorAngleRad(state) {
  return (state.openDeg * Math.PI / 180) * state.open;
}

export function isDoorOpen(states, doorId) {
  const s = states.get(doorId);
  return !!s && (s.arch || s.open >= OPEN_THRESHOLD);
}

/** The span [lo, hi] of a doorway along its wall axis. */
export function doorSpan(door) {
  return door.axis === 'x'
    ? { lo: door.hinge.x, hi: door.hinge.x + door.width }
    : { lo: door.hinge.z, hi: door.hinge.z + door.width };
}

function openingsOnEdge(manifest, room, edge) {
  // edge: 'minX' | 'maxX' | 'minZ' | 'maxZ'
  const out = [];
  for (const d of manifest.doors) {
    const touches = d.connects.includes(room.id);
    if (!touches) continue;
    if (d.axis === 'x' && (edge === 'minZ' || edge === 'maxZ') && Math.abs(d.line - room[edge]) < 1e-6) {
      const s = doorSpan(d); out.push({ lo: s.lo, hi: s.hi, door: d });
    } else if (d.axis === 'y' && (edge === 'minX' || edge === 'maxX') && Math.abs(d.line - room[edge]) < 1e-6) {
      const s = doorSpan(d); out.push({ lo: s.lo, hi: s.hi, door: d });
    }
  }
  return out.sort((a, b) => a.lo - b.lo);
}

/** Wall segments (axis-aligned boxes) for one room edge, minus door/arch openings. */
export function wallSegments(manifest, room, edge) {
  const horizontal = edge === 'minZ' || edge === 'maxZ';
  const lo = horizontal ? room.minX : room.minZ;
  const hi = horizontal ? room.maxX : room.maxZ;
  const fixed = room[edge];
  const openings = openingsOnEdge(manifest, room, edge);
  const segments = [];
  let cursor = lo;
  const push = (a, b) => {
    if (b - a < 1e-4) return;
    segments.push(horizontal
      ? { minX: a, maxX: b, minZ: fixed - WALL_THICKNESS / 2, maxZ: fixed + WALL_THICKNESS / 2 }
      : { minX: fixed - WALL_THICKNESS / 2, maxX: fixed + WALL_THICKNESS / 2, minZ: a, maxZ: b });
  };
  for (const o of openings) {
    push(cursor, Math.max(cursor, o.lo));
    cursor = Math.max(cursor, o.hi);
  }
  push(cursor, hi);
  return segments;
}

/** Collision box of a closed door (open doors let the player pass). */
export function doorCollisionBox(manifest, door, states) {
  if (isDoorOpen(states, door.id)) return null;
  const s = doorSpan(door);
  return door.axis === 'x'
    ? { minX: s.lo, maxX: s.hi, minZ: door.line - DOOR_THICKNESS / 2, maxZ: door.line + DOOR_THICKNESS / 2 }
    : { minX: door.line - DOOR_THICKNESS / 2, maxX: door.line + DOOR_THICKNESS / 2, minZ: s.lo, maxZ: s.hi };
}

/** Rooms to keep loaded: the current cell plus every room a door connects it to. */
export function loadedCells(manifest, currentId) {
  const set = new Set([currentId]);
  for (const d of manifest.doors) {
    if (d.connects.includes(currentId)) for (const c of d.connects) if (c !== 'outside') set.add(c);
  }
  return [...set];
}

/**
 * Collision world for the loaded cells: outer/inner wall segments, furniture footprints and
 * closed doors. Bounds are the union of loaded rooms so the player cannot leave the interior.
 */
export function interiorWorld(manifest, states, cellIds) {
  const cells = new Set(cellIds);
  const rooms = manifest.rooms.filter((r) => cells.has(r.id));
  const boxes = [];
  let minX = Infinity; let maxX = -Infinity; let minZ = Infinity; let maxZ = -Infinity;
  for (const r of rooms) {
    minX = Math.min(minX, r.minX); maxX = Math.max(maxX, r.maxX);
    minZ = Math.min(minZ, r.minZ); maxZ = Math.max(maxZ, r.maxZ);
    for (const edge of ['minX', 'maxX', 'minZ', 'maxZ']) boxes.push(...wallSegments(manifest, r, edge));
  }
  for (const f of manifest.furniture) {
    if (!cells.has(f.room)) continue;
    boxes.push({ minX: f.minX, maxX: f.maxX, minZ: f.minZ, maxZ: f.maxZ });
  }
  for (const d of manifest.doors) {
    if (!d.connects.some((c) => cells.has(c))) continue;
    const box = doorCollisionBox(manifest, d, states);
    if (box) boxes.push(box);
  }
  return { minX, maxX, minZ, maxZ, boxes };
}

export function roomAt(manifest, x, z) {
  const r = manifest.rooms.find((room) => x >= room.minX && x <= room.maxX && z >= room.minZ && z <= room.maxZ);
  return r ? r.id : null;
}

/**
 * Door passage trigger: when the player's room changes, return the open door between the old and
 * new room (null when the change is not through a door, e.g. an open arch counts as a door too).
 */
export function passageDoor(manifest, states, fromId, toId) {
  if (!fromId || !toId || fromId === toId) return null;
  for (const d of manifest.doors) {
    if (d.connects.includes(fromId) && d.connects.includes(toId) && isDoorOpen(states, d.id)) return d;
  }
  return null;
}

/** Spawn point just inside a door, on the `intoRoom` side. */
export function spawnInside(manifest, door, intoRoom) {
  const room = manifest.rooms.find((r) => r.id === intoRoom);
  if (!room) return { x: 0, z: 0 };
  const s = doorSpan(door);
  const mid = (s.lo + s.hi) / 2;
  const inset = 0.8;
  if (door.axis === 'x') {
    const z = door.line <= room.minZ + 1e-6 ? room.minZ + inset : room.maxZ - inset;
    return { x: mid, z };
  }
  const x = door.line <= room.minX + 1e-6 ? room.minX + inset : room.maxX - inset;
  return { x, z: mid };
}
