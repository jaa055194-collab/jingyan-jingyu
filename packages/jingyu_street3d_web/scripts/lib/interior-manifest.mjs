// R3/W1 single-source interior manifest builder (pure; used by the CLI, node tests and the
// host coordinate contract fixtures). The canonical source is in Blender's Z-up frame; the
// runtime manifest is in glTF/three.js Y-up frame via (x, y, z) -> (x, z, -y), so planar
// Blender (x, y) maps to (x, z = -y).
export const BLENDER_TO_GLTF_MAP = '(x,y,z)->(x,z,-y)';
export const INTERIOR_MANIFEST_VERSION = 3;
export const EXPECTED_INTERIOR_COUNTS = Object.freeze({ rooms: 12, hingedDoors: 9, arches: 4, furniture: 56 });

const isObj = (v) => v !== null && typeof v === 'object' && !Array.isArray(v);
const isNum = (v) => typeof v === 'number' && Number.isFinite(v);
const EPS = 1e-9;
const neg = (v) => (v === 0 ? 0 : -v);

/** Blender Z-up 3D point -> glTF Y-up 3D point: (x, y, z) -> (x, z, -y). */
export function blenderToGltf(point) {
  return { x: point.x, y: point.z ?? 0, z: neg(point.y) };
}

/** Exact inverse of [blenderToGltf]: (x, y, z) -> (x, -z, y). */
export function gltfToBlender(point) {
  return { x: point.x, y: neg(point.z ?? 0), z: point.y ?? 0 };
}

/** Blender planar point (ground x, y; Y-up z dropped) -> glTF ground {x, z}. */
export function blenderPlanarToGltf(point) {
  return { x: point.x, z: neg(point.y) };
}

/** glTF ground {x, z} -> Blender planar {x, y}. */
export function gltfPlanarToBlender(point) {
  return { x: point.x, y: neg(point.z) };
}

/** Product inventory guard for the checked-in source (12 rooms / 9 hinged doors / 4 arches / 56 footprints). */
export function validateInteriorInventory(source) {
  const errors = [];
  if (!isObj(source)) return ['interior source is not an object'];
  const openings = Array.isArray(source.openings) ? source.openings : [];
  const counts = {
    rooms: Array.isArray(source.rooms) ? source.rooms.length : 0,
    hingedDoors: openings.filter((o) => o.kind === 'door').length,
    arches: openings.filter((o) => o.kind === 'arch').length,
    furniture: Array.isArray(source.furniture) ? source.furniture.length : 0,
  };
  for (const key of Object.keys(EXPECTED_INTERIOR_COUNTS)) {
    if (counts[key] !== EXPECTED_INTERIOR_COUNTS[key]) {
      errors.push(`interior inventory ${key}=${counts[key]}, expected ${EXPECTED_INTERIOR_COUNTS[key]}`);
    }
  }
  return errors;
}

/** Validate the canonical source; returns a list of human-readable errors (empty = valid). */
export function validateInteriorSource(source) {
  const errors = [];
  if (!isObj(source)) return ['interior source is not an object'];
  if (source.schemaVersion !== 1) errors.push('interior source schemaVersion must be 1');
  if (source.coordinateSystem?.map !== BLENDER_TO_GLTF_MAP) {
    errors.push(`interior source coordinate map must be ${BLENDER_TO_GLTF_MAP}`);
  }
  if (!isNum(source.wallHeight) || source.wallHeight <= 0) errors.push('interior source wallHeight must be > 0');
  if (!isNum(source.doorHeight) || source.doorHeight <= 0) errors.push('interior source doorHeight must be > 0');

  const roomIds = new Set();
  const roomBounds = new Map();
  if (!Array.isArray(source.rooms) || source.rooms.length === 0) {
    errors.push('interior source rooms is empty');
  } else {
    for (const r of source.rooms) {
      if (!isObj(r) || typeof r.id !== 'string' || r.id.length === 0) { errors.push('room has no id'); continue; }
      if (roomIds.has(r.id)) { errors.push(`duplicate room ${r.id}`); continue; }
      if (!isNum(r.minX) || !isNum(r.maxX) || !isNum(r.minY) || !isNum(r.maxY) || r.maxX <= r.minX || r.maxY <= r.minY) {
        errors.push(`room ${r.id} has invalid bounds`);
        continue;
      }
      roomIds.add(r.id);
      roomBounds.set(r.id, r);
    }
  }

  const openingIds = new Set();
  if (!Array.isArray(source.openings)) {
    errors.push('interior source openings is not an array');
  } else {
    for (const o of source.openings) {
      if (!isObj(o) || typeof o.id !== 'string' || o.id.length === 0) { errors.push('opening has no id'); continue; }
      if (openingIds.has(o.id)) { errors.push(`duplicate opening ${o.id}`); continue; }
      openingIds.add(o.id);
      if (o.kind !== 'door' && o.kind !== 'arch') errors.push(`opening ${o.id} has bad kind`);
      if (!Array.isArray(o.connects) || o.connects.length !== 2 || o.connects.some((c) => typeof c !== 'string')) {
        errors.push(`opening ${o.id} has bad connects`);
      } else {
        for (const c of o.connects) if (c !== 'outside' && !roomIds.has(c)) errors.push(`opening ${o.id} connects unknown room ${c}`);
        if (o.connects[0] === o.connects[1]) errors.push(`opening ${o.id} connects a room to itself`);
      }
      if (!isObj(o.hinge) || !isNum(o.hinge.x) || !isNum(o.hinge.y)) errors.push(`opening ${o.id} has bad hinge`);
      if (!isObj(o.dir) || !isNum(o.dir.x) || !isNum(o.dir.y)
        || Math.abs(Math.abs(o.dir.x) + Math.abs(o.dir.y) - 1) > 1e-6) {
        errors.push(`opening ${o.id} dir is not a unit axis`);
      }
      if (!isNum(o.width) || o.width <= 0) errors.push(`opening ${o.id} width must be > 0`);
      if (o.kind === 'door') {
        if (!isNum(o.openDeg) || o.openDeg === 0 || Math.abs(o.openDeg) > 90) errors.push(`opening ${o.id} hinged door needs openDeg in [-90,90] excluding 0`);
        if (typeof o.leafNode !== 'string' || o.leafNode.length === 0) errors.push(`opening ${o.id} hinged door needs leafNode`);
      } else if (o.kind === 'arch' && o.openDeg !== null && o.openDeg !== undefined) {
        errors.push(`opening ${o.id} arch openDeg must be null`);
      }
    }
  }

  const furnitureIds = new Set();
  if (!Array.isArray(source.furniture)) {
    errors.push('interior source furniture is not an array');
  } else {
    for (const f of source.furniture) {
      if (!isObj(f) || typeof f.id !== 'string' || f.id.length === 0) { errors.push('furniture has no id'); continue; }
      if (furnitureIds.has(f.id)) { errors.push(`duplicate furniture ${f.id}`); continue; }
      furnitureIds.add(f.id);
      if (typeof f.room !== 'string' || !roomIds.has(f.room)) { errors.push(`furniture ${f.id} references unknown room ${f.room}`); continue; }
      if (!isNum(f.minX) || !isNum(f.maxX) || !isNum(f.minY) || !isNum(f.maxY)
        || f.maxX <= f.minX || f.maxY <= f.minY || !isNum(f.height) || f.height <= 0) {
        errors.push(`furniture ${f.id} has invalid footprint`);
        continue;
      }
      const room = roomBounds.get(f.room);
      if (f.minX < room.minX - 0.45 || f.maxX > room.maxX + 0.45 || f.minY < room.minY - 0.45 || f.maxY > room.maxY + 0.45) {
        errors.push(`furniture ${f.id} footprint is outside room ${f.room}`);
      }
    }
  }

  if (isObj(source.anchors)) {
    const { entry, rooms, doors } = source.anchors;
    if (!isObj(entry) || !roomIds.has(entry.roomId) || !isNum(entry.x) || !isNum(entry.y)) {
      errors.push('interior source entry anchor is invalid');
    } else {
      const r = roomBounds.get(entry.roomId);
      if (entry.x < r.minX || entry.x > r.maxX || entry.y < r.minY || entry.y > r.maxY) errors.push('interior source entry anchor is outside its room');
    }
    if (!isObj(rooms)) errors.push('interior source room anchors are missing');
    else {
      for (const [id, p] of Object.entries(rooms)) {
        const r = roomBounds.get(id);
        if (!r) { errors.push(`interior source anchor references unknown room ${id}`); continue; }
        if (!isObj(p) || !isNum(p.x) || !isNum(p.y) || p.x < r.minX || p.x > r.maxX || p.y < r.minY || p.y > r.maxY) {
          errors.push(`interior source room anchor ${id} is outside its room`);
        }
      }
      for (const id of roomIds) if (!(id in rooms)) errors.push(`interior source is missing room anchor ${id}`);
    }
    if (!isObj(doors)) errors.push('interior source door anchors are missing');
    else {
      for (const o of Array.isArray(source.openings) ? source.openings : []) {
        const a = doors[o.id];
        if (!isObj(a) || !isObj(a.center) || !isNum(a.center.x) || !isNum(a.center.y) || !isObj(a.sides)) {
          errors.push(`interior source door anchor ${o.id} is invalid`);
          continue;
        }
        for (const roomId of o.connects ?? []) {
          if (roomId === 'outside') continue;
          const r = roomBounds.get(roomId);
          const p = a.sides[roomId];
          if (!r || !isObj(p) || !isNum(p.x) || !isNum(p.y) || p.x < r.minX || p.x > r.maxX || p.y < r.minY || p.y > r.maxY) {
            errors.push(`interior source door anchor ${o.id}/${roomId} is outside its room`);
          }
        }
      }
    }
  } else {
    errors.push('interior source anchors is missing');
  }

  if (source.assets !== undefined && source.assets !== null) {
    if (!isObj(source.assets)) {
      errors.push('interior source assets must be an object');
    } else {
      if (source.assets.shell !== undefined && source.assets.shell !== null && typeof source.assets.shell !== 'string') {
        errors.push('interior source assets.shell must be a string or null');
      }
      if (source.assets.cells !== undefined) {
        if (!isObj(source.assets.cells)) errors.push('interior source assets.cells must be an object');
        else for (const [id, url] of Object.entries(source.assets.cells)) {
          if (!roomIds.has(id)) errors.push(`assets.cells references unknown room ${id}`);
          if (typeof url !== 'string' || !url.startsWith('assets/interior/')) errors.push(`assets.cells.${id} has bad url`);
        }
      }
      if (source.assets.leafNodes !== undefined && !isObj(source.assets.leafNodes)) {
        errors.push('interior source assets.leafNodes must be an object');
      }
    }
  }
  return errors;
}

function buildAnchors(source) {
  const anchors = source.anchors;
  if (!isObj(anchors)) throw new Error('interior source anchors is missing');
  const entry = { roomId: anchors.entry.roomId, x: anchors.entry.x, z: -anchors.entry.y };
  const rooms = {};
  for (const [id, p] of Object.entries(anchors.rooms)) rooms[id] = { x: p.x, z: -p.y };
  const doors = {};
  for (const [id, d] of Object.entries(anchors.doors)) {
    const sides = {};
    for (const [roomId, p] of Object.entries(d.sides)) sides[roomId] = { x: p.x, z: -p.y };
    doors[id] = { center: { x: d.center.x, z: -d.center.y }, sides };
  }
  return { entry, rooms, doors };
}

/**
 * Build the runtime Y-up manifest from the single Blender-frame source. Throws on any source
 * validation error so a malformed source can never silently produce a partial manifest.
 */
export function buildInteriorManifest(source) {
  const errors = validateInteriorSource(source);
  if (errors.length > 0) throw new Error(`invalid interior source: ${errors.join('; ')}`);

  const rooms = source.rooms.map((r) => ({
    id: r.id,
    name: r.name ?? r.id,
    floor: r.floor ?? 'wood',
    minX: r.minX,
    maxX: r.maxX,
    minZ: -r.maxY,
    maxZ: -r.minY,
  }));
  const doors = source.openings.map((o) => ({
    id: o.id,
    kind: o.kind,
    connects: [...o.connects],
    hinge: blenderPlanarToGltf(o.hinge),
    dir: blenderPlanarToGltf(o.dir),
    width: o.width,
    openDeg: o.kind === 'arch' ? null : o.openDeg,
    ...(o.leafNode ? { leafNode: o.leafNode } : {}),
  }));
  const furniture = source.furniture.map((f) => ({
    id: f.id,
    asset: f.asset,
    room: f.room,
    minX: f.minX,
    maxX: f.maxX,
    minZ: -f.maxY,
    maxZ: -f.minY,
    height: f.height,
  }));
  const manifest = {
    version: INTERIOR_MANIFEST_VERSION,
    units: source.units ?? 'meters',
    source: 'interior source.json (Blender Z-up layout frame)',
    coordinateSystem: { ...source.coordinateSystem },
    wallHeight: source.wallHeight,
    doorHeight: source.doorHeight,
    counts: {
      rooms: rooms.length,
      hingedDoors: doors.filter((d) => d.openDeg !== null).length,
      arches: doors.filter((d) => d.openDeg === null).length,
      furniture: furniture.length,
    },
    license: source.license ? JSON.parse(JSON.stringify(source.license)) : undefined,
    provenance: source.provenance ? JSON.parse(JSON.stringify(source.provenance)) : undefined,
    rooms,
    doors,
    anchors: buildAnchors(source),
    furniture,
  };
  if (manifest.license === undefined) delete manifest.license;
  if (manifest.provenance === undefined) delete manifest.provenance;
  if (source.assets) manifest.assets = JSON.parse(JSON.stringify(source.assets));
  return manifest;
}

/** Deterministic room/door anchor route graph over a generated manifest. */
export function buildRouteGraph(manifest) {
  const adjacency = new Map();
  const anchorNode = (key) => (key === 'entry' ? 'entry' : key === 'room' ? 'room' : null);
  const addEdge = (a, b) => {
    if (!adjacency.has(a)) adjacency.set(a, []);
    if (!adjacency.has(b)) adjacency.set(b, []);
    if (!adjacency.get(a).includes(b)) {
      adjacency.get(a).push(b);
      adjacency.get(b).push(a);
    }
  };
  const addNode = (id) => { if (!adjacency.has(id)) adjacency.set(id, []); };
  const nameOf = (kind, value) => {
    if (kind === 'entry') return 'entry';
    if (kind === 'room') return `room:${value}`;
    if (kind === 'door') return `door:${value.door}:${value.room}`;
    throw new Error(`unknown anchor kind ${kind}`);
  };
  addNode('entry');
  for (const room of manifest.rooms) { addNode(`room:${room.id}`); }
  for (const door of manifest.doors) {
    for (const roomId of door.connects) {
      if (roomId !== 'outside') addNode(nameOf('door', { door: door.id, room: roomId }));
    }
  }
  // Entry anchor <-> entry-door foyer side; room anchor <-> each incident door side.
  for (const door of manifest.doors) {
    const roomSides = door.connects.filter((c) => c !== 'outside');
    for (const roomId of roomSides) {
      const sideNode = nameOf('door', { door: door.id, room: roomId });
      addEdge(sideNode, nameOf('room', roomId));
      if (door.id === 'entry') addEdge('entry', sideNode);
    }
    if (roomSides.length === 2) {
      addEdge(nameOf('door', { door: door.id, room: roomSides[0] }), nameOf('door', { door: door.id, room: roomSides[1] }));
    }
  }
  addEdge('entry', nameOf('room', manifest.anchors.entry.roomId));

  const route = (from, to) => {
    if (!adjacency.has(from) || !adjacency.has(to)) return null;
    if (from === to) return [from];
    const prev = new Map([[from, null]]);
    const queue = [from];
    for (let head = 0; head < queue.length; head += 1) {
      const cur = queue[head];
      for (const next of adjacency.get(cur)) {
        if (prev.has(next)) continue;
        prev.set(next, cur);
        if (next === to) {
          const path = [next];
          for (let p = cur; p !== null; p = prev.get(p)) path.push(p);
          return path.reverse();
        }
        queue.push(next);
      }
    }
    return null;
  };
  return {
    adjacency,
    roomIds: manifest.rooms.map((r) => r.id),
    doorIds: manifest.doors.map((d) => d.id),
    anchorNode: (key) => (key === 'entry' ? 'entry' : key === 'room:entry' ? 'entry' : adjacency.has(key) ? key : null),
    route,
  };
}
