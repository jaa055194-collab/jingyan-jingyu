// Procedural interior renderer: per-room cells (floor / walls / furniture placeholders) plus door
// entities with a hinge pivot so they swing open/closed. Browser module (three.js); the layout,
// door state and collision logic live in the pure interior.js. Real per-room GLB meshes are a
// follow-up asset ticket and can replace these cell groups without changing the protocol.
import * as THREE from 'three';
import { DOOR_THICKNESS, WALL_THICKNESS, doorAngleRad, doorSpan, loadedCells, wallSegments } from './interior.js';

const FLOOR_COLORS = { wood: 0xb98d5f, tile: 0xc9cdd2 };
const WALL_COLOR = 0xe8e2d4;
const TRIM_COLOR = 0x9a7b52;

function hashColor(text) {
  let h = 0x811c9dc5;
  for (let i = 0; i < text.length; i++) { h ^= text.charCodeAt(i); h = Math.imul(h, 0x01000193); }
  const palette = [0x8a6f4d, 0x6f8a5d, 0x5d7a8a, 0x8a5d6f, 0x7a6f8a, 0x9a8a5d];
  return palette[(h >>> 0) % palette.length];
}

export function buildInterior(manifest, states, { theme = 'light' } = {}) {
  const group = new THREE.Group();
  group.name = 'interior';
  group.userData = { kind: 'interior' };
  const geometry = new THREE.BoxGeometry(1, 1, 1);
  const materials = [];
  const mat = (color, extra = {}) => {
    const m = new THREE.MeshStandardMaterial({ color, roughness: 0.9, metalness: 0, ...extra });
    materials.push(m);
    return m;
  };
  const wallMat = mat(WALL_COLOR);
  const trimMat = mat(TRIM_COLOR);
  const floorMats = { wood: mat(FLOOR_COLORS.wood), tile: mat(FLOOR_COLORS.tile) };
  const furnitureMats = new Map();
  const furnitureMat = (asset) => {
    if (!furnitureMats.has(asset)) furnitureMats.set(asset, mat(hashColor(asset)));
    return furnitureMats.get(asset);
  };

  const cellGroups = new Map();
  const doorNodes = new Map();
  const doorsGroup = new THREE.Group();
  doorsGroup.name = 'interior-doors';
  group.add(doorsGroup);
  let cells = [];

  function box(parent, name, material, x, y, z, sx, sy, sz, kind) {
    const mesh = new THREE.Mesh(geometry, material);
    mesh.name = name;
    mesh.position.set(x, y, z);
    mesh.scale.set(sx, sy, sz);
    mesh.receiveShadow = true;
    mesh.userData = { kind };
    parent.add(mesh);
    return mesh;
  }

  function buildCell(room) {
    const g = new THREE.Group();
    g.name = `cell:${room.id}`;
    g.userData = { kind: 'cell', roomId: room.id };
    const w = room.maxX - room.minX;
    const d = room.maxZ - room.minZ;
    const cx = (room.minX + room.maxX) / 2;
    const cz = (room.minZ + room.maxZ) / 2;
    box(g, `floor:${room.id}`, floorMats[room.floor] ?? floorMats.wood, cx, -0.06, cz, w, 0.12, d, 'floor');
    for (const edge of ['minX', 'maxX', 'minZ', 'maxZ']) {
      for (const s of wallSegments(manifest, room, edge)) {
        box(g, `wall:${room.id}:${edge}`, wallMat, (s.minX + s.maxX) / 2, manifest.wallHeight / 2, (s.minZ + s.maxZ) / 2,
          s.maxX - s.minX, manifest.wallHeight, s.maxZ - s.minZ, 'wall');
      }
    }
    for (const f of manifest.furniture) {
      if (f.room !== room.id) continue;
      const fw = f.maxX - f.minX;
      const fd = f.maxZ - f.minZ;
      const mesh = box(g, `furniture:${f.id}`, furnitureMat(f.asset), (f.minX + f.maxX) / 2, f.height / 2, (f.minZ + f.maxZ) / 2, fw, f.height, fd, 'furniture');
      mesh.userData = { kind: 'furniture', itemId: f.id, assetId: f.asset };
    }
    group.add(g);
    cellGroups.set(room.id, g);
  }

  function buildDoor(door) {
    const hinge = new THREE.Group();
    hinge.name = `door:${door.id}`;
    hinge.position.set(door.hinge.x, 0, door.hinge.z);
    hinge.userData = { kind: 'door', doorId: door.id };
    const s = doorSpan(door);
    const w = s.hi - s.lo;
    const panel = door.axis === 'x'
      ? box(hinge, `door-panel:${door.id}`, trimMat, w / 2, manifest.doorHeight / 2, 0, w, manifest.doorHeight, DOOR_THICKNESS, 'door')
      : box(hinge, `door-panel:${door.id}`, trimMat, 0, manifest.doorHeight / 2, w / 2, DOOR_THICKNESS, manifest.doorHeight, w, 'door');
    panel.userData = { kind: 'door', doorId: door.id };
    panel.castShadow = false;
    doorsGroup.add(hinge);
    doorNodes.set(door.id, { hinge, panel, door });
  }

  function setCells(nextIds) {
    const want = new Set(nextIds);
    for (const [id, g] of cellGroups) {
      if (!want.has(id)) { group.remove(g); cellGroups.delete(id); }
    }
    for (const id of nextIds) {
      if (cellGroups.has(id)) continue;
      const room = manifest.rooms.find((r) => r.id === id);
      if (room) buildCell(room);
    }
    const wantDoors = new Set();
    for (const d of manifest.doors) if (d.connects.some((c) => want.has(c))) wantDoors.add(d.id);
    for (const [id, node] of doorNodes) {
      if (!wantDoors.has(id)) { doorsGroup.remove(node.hinge); doorNodes.delete(id); }
    }
    for (const d of manifest.doors) {
      if (wantDoors.has(d.id) && !doorNodes.has(d.id)) buildDoor(d);
    }
    cells = [...nextIds];
    applyDoorAngles();
  }

  function applyDoorAngles() {
    for (const [id, node] of doorNodes) {
      const s = states.get(id);
      node.hinge.rotation.y = s ? doorAngleRad(s) : 0;
    }
  }

  const interior = {
    group,
    get cells() { return cells; },
    doorPanels: () => [...doorNodes.values()].map((n) => n.panel),
    setCells,
    applyDoorAngles,
    setTheme(mode) {
      const dark = mode === 'dark';
      wallMat.color.setHex(dark ? 0x4a4f58 : WALL_COLOR);
    },
    dispose() {
      group.removeFromParent();
      geometry.dispose();
      for (const m of materials) m.dispose();
      group.clear();
      cellGroups.clear();
      doorNodes.clear();
    },
  };
  setCells(loadedCells(manifest, manifest.rooms[0].id));
  interior.setTheme(theme);
  return interior;
}
