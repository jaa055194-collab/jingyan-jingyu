// Structured procedural interior: room cells, door entities (open/close + collision + passage
// trigger) and furniture placeholders, driven by a bundled manifest derived from the
// single Blender-frame source (web/assets/interior/source.json). Pure module: no DOM, no
// three.js, so node --test drives it directly.
//
// Coordinate contract: Blender Z-up (x, y, z) maps to glTF/three.js Y-up (x, z, -y); the
// ground plane is (x, z). The manifest must not be edited by hand.

export const WALL_THICKNESS = 0.12;
export const DOOR_THICKNESS = 0.06;
export const DOOR_OPEN_SECONDS = 0.6;
export const OPEN_THRESHOLD = 0.5;

const isObj = (v) => v !== null && typeof v === 'object' && !Array.isArray(v);
const isNum = (v) => typeof v === 'number' && Number.isFinite(v);
const inside = (p, r, eps = 1e-6) => isNum(p?.x) && isNum(p?.z)
  && p.x >= r.minX - eps && p.x <= r.maxX + eps && p.z >= r.minZ - eps && p.z <= r.maxZ + eps;

/**
 * Validates a bundled interior manifest; returns { manifest, errors }.
 * Coordinates are glTF/three.js Y-up ground coordinates (Blender planar (x, y) maps to (x, z=-y)).
 * Doors: {id, kind?, connects:[room,room|outside], hinge:{x,z}, dir:{x,z} unit axis along the leaf,
 * width, openDeg} — hinge is the leaf pivot and `dir` the direction the panel extends at rest.
 * Invalid records are reported as errors instead of being silently dropped.
 */
export function validateManifest(raw) {
  const errors = [];
  if (!isObj(raw)) return { manifest: null, errors: ['interior manifest is not an object'] };
  if (raw.version !== undefined && raw.version !== 2 && raw.version !== 3) {
    errors.push(`interior manifest version ${raw.version} is not supported`);
  }
  if (!Array.isArray(raw.rooms) || raw.rooms.length === 0) errors.push('interior.rooms is empty');
  if (!Array.isArray(raw.doors)) errors.push('interior.doors is not an array');
  if (raw.furniture !== undefined && !Array.isArray(raw.furniture)) errors.push('interior.furniture is not an array');

  const rooms = [];
  const roomById = new Map();
  for (const [i, r] of (Array.isArray(raw.rooms) ? raw.rooms : []).entries()) {
    if (!isObj(r) || typeof r.id !== 'string' || r.id.length === 0) { errors.push(`interior.rooms[${i}] has no id`); continue; }
    if (roomById.has(r.id)) { errors.push(`duplicate room ${r.id}`); continue; }
    if (!isNum(r.minX) || !isNum(r.maxX) || !isNum(r.minZ) || !isNum(r.maxZ) || r.maxX <= r.minX || r.maxZ <= r.minZ) {
      errors.push(`room ${r.id} has invalid bounds`);
      continue;
    }
    const room = { ...r };
    rooms.push(room);
    roomById.set(r.id, room);
  }
  const ids = new Set(roomById.keys());

  const doors = [];
  const doorIds = new Set();
  for (const [i, d] of (Array.isArray(raw.doors) ? raw.doors : []).entries()) {
    if (!isObj(d) || typeof d.id !== 'string' || d.id.length === 0) { errors.push(`interior.doors[${i}] has no id`); continue; }
    if (doorIds.has(d.id)) { errors.push(`duplicate door ${d.id}`); continue; }
    let ok = true;
    if (!isObj(d.hinge) || !isNum(d.hinge.x) || !isNum(d.hinge.z)) { errors.push(`door ${d.id} has bad hinge`); ok = false; }
    if (!isObj(d.dir) || !isNum(d.dir.x) || !isNum(d.dir.z) || Math.abs(Math.abs(d.dir.x) + Math.abs(d.dir.z) - 1) > 1e-6) {
      errors.push(`door ${d.id} dir is not a unit axis`);
      ok = false;
    }
    if (!isNum(d.width) || d.width <= 0) { errors.push(`door ${d.id} has bad width`); ok = false; }
    if (!Array.isArray(d.connects) || d.connects.length !== 2 || d.connects.some((c) => typeof c !== 'string')) {
      errors.push(`door ${d.id} has bad connects`);
      ok = false;
    } else {
      for (const c of d.connects) if (c !== 'outside' && !ids.has(c)) { errors.push(`door ${d.id} connects unknown room ${c}`); ok = false; }
      if (d.connects[0] === d.connects[1]) { errors.push(`door ${d.id} connects a room to itself`); ok = false; }
    }
    if (d.openDeg !== undefined && d.openDeg !== null && !isNum(d.openDeg)) { errors.push(`door ${d.id} has bad openDeg`); ok = false; }
    if (d.kind !== undefined && d.kind !== 'door' && d.kind !== 'arch') { errors.push(`door ${d.id} has bad kind`); ok = false; }
    if (ok) {
      doorIds.add(d.id);
      doors.push({ ...d, connects: [...d.connects] });
    }
  }
  if (Array.isArray(raw.doors) && raw.doors.length === 0 && raw.rooms?.length > 0) {
    // A rooms-only manifest is structurally valid (the mini fixtures use it to test no-door cases).
  }

  const furniture = [];
  for (const [i, f] of (raw.furniture ?? []).entries()) {
    if (!isObj(f) || typeof f.id !== 'string' || f.id.length === 0) { errors.push(`interior.furniture[${i}] has no id`); continue; }
    if (!isNum(f.minX) || !isNum(f.maxX) || !isNum(f.minZ) || !isNum(f.maxZ) || !isNum(f.height) || f.maxX <= f.minX || f.maxZ <= f.minZ) {
      errors.push(`furniture ${f.id} has invalid footprint`);
      continue;
    }
    if (typeof f.room !== 'string' || !ids.has(f.room)) { errors.push(`furniture ${f.id} references unknown room ${f.room}`); continue; }
    furniture.push({ ...f });
  }

  let anchors = null;
  if (raw.anchors !== undefined) {
    if (!isObj(raw.anchors) || !isObj(raw.anchors.rooms) || !isObj(raw.anchors.doors) || !isObj(raw.anchors.entry)) {
      errors.push('interior anchors are malformed');
    } else {
      const aRooms = {};
      for (const [roomId, p] of Object.entries(raw.anchors.rooms)) {
        const room = roomById.get(roomId);
        if (!room) { errors.push(`anchor references unknown room ${roomId}`); continue; }
        if (!inside(p, room)) { errors.push(`anchor for room ${roomId} is outside its bounds`); continue; }
        aRooms[roomId] = { x: p.x, z: p.z };
      }
      for (const roomId of ids) if (!(roomId in aRooms)) errors.push(`missing anchor for room ${roomId}`);
      const entryRoom = roomById.get(raw.anchors.entry.roomId);
      if (!entryRoom) errors.push('entry anchor references unknown room');
      else if (!inside(raw.anchors.entry, entryRoom)) errors.push('entry anchor is outside its room');
      const aDoors = {};
      for (const door of doors) {
        const a = raw.anchors.doors[door.id];
        if (!isObj(a) || !isObj(a.center) || !isObj(a.sides)) { errors.push(`missing anchor for door ${door.id}`); continue; }
        const sides = {};
        let ok = true;
        for (const roomId of door.connects) {
          if (roomId === 'outside') continue;
          const p = a.sides[roomId];
          if (!isObj(p) || !inside(p, roomById.get(roomId))) {
            errors.push(`door anchor ${door.id}/${roomId} is missing or outside its room`);
            ok = false;
          } else sides[roomId] = { x: p.x, z: p.z };
        }
        if (ok) aDoors[door.id] = { center: { x: a.center.x, z: a.center.z }, sides };
      }
      for (const key of Object.keys(raw.anchors.doors)) {
        if (!doorIds.has(key)) errors.push(`anchor references unknown door ${key}`);
      }
      anchors = { entry: { roomId: raw.anchors.entry.roomId, x: raw.anchors.entry.x, z: raw.anchors.entry.z }, rooms: aRooms, doors: aDoors };
    }
  }

  const assets = isObj(raw.assets) ? {
    shell: typeof raw.assets.shell === 'string' ? raw.assets.shell : null,
    cells: isObj(raw.assets.cells)
      ? Object.fromEntries(Object.entries(raw.assets.cells).filter(([id, url]) => ids.has(id) && typeof url === 'string'))
      : {},
    leafNodes: isObj(raw.assets.leafNodes) ? raw.assets.leafNodes : {},
  } : null;
  return {
    manifest: errors.length ? null : {
      version: raw.version ?? 2,
      wallHeight: isNum(raw.wallHeight) ? raw.wallHeight : 3,
      doorHeight: isNum(raw.doorHeight) ? raw.doorHeight : 2.1,
      coordinateSystem: isObj(raw.coordinateSystem) ? raw.coordinateSystem : null,
      license: isObj(raw.license) ? raw.license : null,
      counts: isObj(raw.counts) ? raw.counts : null,
      provenance: isObj(raw.provenance) ? raw.provenance : null,
      rooms, doors, furniture, anchors, assets,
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

/** The leaf span [lo, hi] of a doorway, projected on the axis the panel extends along. */
export function doorSpan(door) {
  const alongX = door.dir.x !== 0;
  const a = alongX ? door.hinge.x : door.hinge.z;
  const b = a + (alongX ? door.dir.x : door.dir.z) * door.width;
  return { lo: Math.min(a, b), hi: Math.max(a, b), a, b, alongX };
}

/** Perpendicular wall coordinate of the doorway (constant z for x-aligned leaves). */
export function doorLine(door) {
  return door.dir.x !== 0 ? door.hinge.z : door.hinge.x;
}

function openingsOnEdge(manifest, room, edge) {
  // edge: 'minX' | 'maxX' | 'minZ' | 'maxZ'
  const out = [];
  for (const d of manifest.doors) {
    if (!d.connects.includes(room.id)) continue;
    const span = doorSpan(d);
    const fixed = doorLine(d);
    const onEdge = span.alongX
      ? ((edge === 'minZ' || edge === 'maxZ') && Math.abs(fixed - room[edge]) < 1e-6)
      : ((edge === 'minX' || edge === 'maxX') && Math.abs(fixed - room[edge]) < 1e-6);
    if (onEdge) out.push({ lo: span.lo, hi: span.hi, door: d });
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
  const span = doorSpan(door);
  const line = doorLine(door);
  return span.alongX
    ? { minX: span.lo, maxX: span.hi, minZ: line - DOOR_THICKNESS / 2, maxZ: line + DOOR_THICKNESS / 2 }
    : { minX: line - DOOR_THICKNESS / 2, maxX: line + DOOR_THICKNESS / 2, minZ: span.lo, maxZ: span.hi };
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
  const span = doorSpan(door);
  const mid = (span.lo + span.hi) / 2;
  const line = doorLine(door);
  const inset = 0.8;
  if (span.alongX) {
    const z = line <= room.minZ + 1e-6 ? room.minZ + inset : room.maxZ - inset;
    return { x: mid, z };
  }
  const x = line <= room.minX + 1e-6 ? room.minX + inset : room.maxX - inset;
  return { x, z: mid };
}
