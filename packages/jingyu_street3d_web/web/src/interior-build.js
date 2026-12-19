// Procedural / real-asset interior renderer: per-room cells (floor, walls, furniture, door leaves)
// plus door entities with a hinge pivot so they swing open/closed.
//
// Two modes share the same API:
//  - assets mode (manifest.assets.shell + cells): the Blender-exported shell GLB is loaded once and
//    per-cell furniture GLBs are streamed as cells load; real door `Door*_leaf` nodes (their origins
//    are the hinges) are rotated in place, so no procedural door panels are drawn.
//  - procedural fallback (no assets, or any load failure): walls/floor/furniture boxes and door
//    panels are built from the manifest, keeping the interior usable when assets are missing.
// Collision is always manifest-driven (see interior.js); the real meshes are visual only.
import * as THREE from 'three';
import { GLTFLoader } from '../vendor/vrm/loaders/GLTFLoader.js';
import { DOOR_THICKNESS, doorAngleRad, loadedCells, wallSegments } from './interior.js';
import { createInflightOnce, disposeOwned } from './interior-assets.js';

const FLOOR_COLORS = { wood: 0xb98d5f, tile: 0xc9cdd2 };
const WALL_COLOR = 0xe8e2d4;
const TRIM_COLOR = 0x9a7b52;

function hashColor(text) {
  let h = 0x811c9dc5;
  for (let i = 0; i < text.length; i++) { h ^= text.charCodeAt(i); h = Math.imul(h, 0x01000193); }
  const palette = [0x8a6f4d, 0x6f8a5d, 0x5d7a8a, 0x8a5d6f, 0x7a6f8a, 0x9a8a5d];
  return palette[(h >>> 0) % palette.length];
}

// `initialCell` (W6) is the room the interior starts in, so the first cell set is planned once
// instead of "manifest first room, then the real spawn room". `loadAsset` lets the node tests
// inject a loader without a browser (url -> Promise<{ scene }>); production uses the GLTF loader.
export function buildInterior(manifest, states, {
  theme = 'light', assetBase = '', useAssets = true, onAssets = () => {}, initialCell = null, loadAsset = null,
} = {}) {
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
  const doorNodes = new Map(); // procedural fallback door hinges
  const leafNodes = new Map(); // real shell GLB door leaves
  const doorsGroup = new THREE.Group();
  doorsGroup.name = 'interior-doors';
  group.add(doorsGroup);
  const assets = manifest.assets ?? null;
  let assetsMode = !!(useAssets && assets && (assets.shell || Object.keys(assets.cells ?? {}).length));
  let disposed = false;
  let shellScene = null;
  let cells = [];
  const loader = assetsMode ? new GLTFLoader() : null;

  const GLB_TIMEOUT_MS = 25000;
  const loadGlb = (url) => new Promise((resolve, reject) => {
    let settled = false;
    const timer = setTimeout(() => { if (!settled) { settled = true; reject(new Error(`timeout after ${GLB_TIMEOUT_MS} ms: ${url}`)); } }, GLB_TIMEOUT_MS);
    loader.load(assetBase + url, (gltf) => { if (!settled) { settled = true; clearTimeout(timer); resolve(gltf); } }, undefined,
      (err) => { if (!settled) { settled = true; clearTimeout(timer); reject(err); } });
  });
  // W6: one in-flight request per resource. A second request for the same URL (for example the
  // duplicate "first room, then spawn room" plan) joins the same promise instead of reading,
  // decoding and uploading the GLB twice; the joining caller only releases what it did not attach.
  const inflight = createInflightOnce((url) => (loadAsset ? loadAsset(url) : loadGlb(url)));
  const loadAssetOnce = (url) => inflight.once(url);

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

  // ---- procedural fallback geometry ----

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
      const mesh = box(g, `furniture:${f.id}`, furnitureMat(f.asset), (f.minX + f.maxX) / 2, f.height / 2, (f.minZ + f.maxZ) / 2,
        f.maxX - f.minX, f.height, f.maxZ - f.minZ, 'furniture');
      mesh.userData = { kind: 'furniture', itemId: f.id, assetId: f.asset };
    }
    group.add(g);
    cellGroups.set(room.id, g);
    try { onAssets({ kind: 'cell', cellId: room.id, mode: 'procedural' }); } catch { /* listener */ }
  }

  function buildDoor(door) {
    const hinge = new THREE.Group();
    hinge.name = `door:${door.id}`;
    hinge.position.set(door.hinge.x, 0, door.hinge.z);
    hinge.userData = { kind: 'door', doorId: door.id };
    const alongX = door.dir.x !== 0;
    const sign = alongX ? door.dir.x : door.dir.z;
    const ox = alongX ? sign * door.width / 2 : 0;
    const oz = alongX ? 0 : sign * door.width / 2;
    const panel = box(hinge, `door-panel:${door.id}`, trimMat, ox, manifest.doorHeight / 2, oz,
      alongX ? door.width : DOOR_THICKNESS, manifest.doorHeight, alongX ? DOOR_THICKNESS : door.width, 'door');
    panel.userData = { kind: 'door', doorId: door.id };
    panel.castShadow = false;
    doorsGroup.add(hinge);
    doorNodes.set(door.id, { hinge, panel, door });
  }

  function applyDoorAngles() {
    for (const [id, leaf] of leafNodes) {
      const s = states.get(id);
      // W1 door-axis contract: manifest openDeg is the absolute angle around the hinge;
      // GLB leaf nodes may carry an already-baked opening angle (the W0 export did).
      // Never add leaf.baseY: closed must be 0°, and full open must equal openDeg exactly.
      leaf.node.rotation.y = s ? doorAngleRad(s) : 0;
    }
    for (const [id, node] of doorNodes) {
      const s = states.get(id);
      node.hinge.rotation.y = s ? doorAngleRad(s) : 0;
    }
  }

  // ---- real-asset loading ----

  // ---- real-asset ownership (W6) ----
  // A real GLB root owns its geometries, materials and every texture slot of those materials
  // (web/src/interior-assets.js). Shared resources stay alive while another attached root still
  // references them, so a cell that shares a texture with the shell never frees what the shell
  // still draws.

  function attachedRoots() {
    const roots = [];
    if (shellScene) roots.push(shellScene);
    for (const g of cellGroups.values()) roots.push(g);
    return roots;
  }

  function disposeObject(root) {
    return disposeOwned(root, attachedRoots());
  }

  // Any asset failure falls back to the procedural interior for the cells that need it.
  function fallBack(reason) {
    if (!assetsMode || disposed) return;
    assetsMode = false;
    if (shellScene) {
      group.remove(shellScene);
      disposeObject(shellScene);
      shellScene = null;
    }
    leafNodes.clear();
    if (typeof console !== 'undefined') console.warn(`[interior] falling back to the procedural interior: ${reason}`);
    try { onAssets({ kind: 'fallback', mode: 'procedural', reason }); } catch { /* ignore */ }
    for (const id of cells) if (!cellGroups.has(id)) buildCell(manifest.rooms.find((r) => r.id === id));
    const wantDoors = new Set(manifest.doors.filter((d) => d.connects.some((c) => cells.includes(c))).map((d) => d.id));
    for (const id of wantDoors) if (!doorNodes.has(id)) {
      const door = manifest.doors.find((d) => d.id === id);
      if (door) buildDoor(door);
    }
    applyDoorAngles();
  }

  async function loadShell() {
    if (!assets?.shell) { fallBack('no shell asset'); return; }
    try {
      const gltf = await loadAssetOnce(assets.shell);
      const scene = gltf?.scene;
      // Late or duplicate result: release what this call did not attach, never touch a newer scene.
      if (disposed || !assetsMode || shellScene || !scene) {
        if (scene && !scene.userData?.attached) disposeObject(scene);
        return;
      }
      shellScene = scene;
      shellScene.name = 'interior-shell';
      shellScene.userData = { ...(shellScene.userData ?? {}), attached: true };
      group.add(shellScene);
      for (const [doorId, nodeName] of Object.entries(assets.leafNodes ?? {})) {
        const node = shellScene.getObjectByName(nodeName);
        if (node) leafNodes.set(doorId, { node, bakedY: node.rotation.y });
      }
      applyDoorAngles();
      try { onAssets({ kind: 'shell', mode: 'glb', doors: leafNodes.size }); } catch { /* ignore */ }
    } catch (e) {
      // A failure that arrives after exit or after a fallback must not rebuild anything.
      if (disposed || !assetsMode) return;
      fallBack(`shell: ${e?.message ?? e}`);
    }
  }

  async function loadCellAsset(id) {
    const url = assets?.cells?.[id];
    if (!assetsMode || !url) { buildCell(manifest.rooms.find((r) => r.id === id)); return; }
    try {
      const gltf = await loadAssetOnce(url);
      const scene = gltf?.scene;
      // Not wanted any more (exited, switched room, or already attached by the first caller):
      // release only an unattached result.
      if (disposed || !assetsMode || !cells.includes(id) || cellGroups.has(id) || !scene) {
        if (scene && !scene.userData?.attached) disposeObject(scene);
        return;
      }
      const g = scene;
      g.name = `cell:${id}`;
      g.userData = { ...(g.userData ?? {}), kind: 'cell', roomId: id, asset: url, attached: true };
      group.add(g);
      cellGroups.set(id, g);
      try { onAssets({ kind: 'cell', cellId: id, mode: 'glb' }); } catch { /* listener */ }
    } catch (e) {
      // A stale failure never overwrites a newer success and never mounts into a disposed interior.
      if (disposed || !assetsMode || !cells.includes(id) || cellGroups.has(id)) return;
      buildCell(manifest.rooms.find((r) => r.id === id));
    }
  }

  function removeCell(id) {
    const g = cellGroups.get(id);
    if (!g) return;
    group.remove(g);
    cellGroups.delete(id);
    if (g.userData.asset) disposeObject(g);
  }

  function setCells(nextIds) {
    const want = new Set(nextIds);
    for (const id of [...cellGroups.keys()]) if (!want.has(id)) removeCell(id);
    for (const id of nextIds) {
      if (cellGroups.has(id)) continue;
      if (assetsMode) loadCellAsset(id).catch(() => {});
      else buildCell(manifest.rooms.find((r) => r.id === id));
    }
    if (!assetsMode) {
      const wantDoors = new Set();
      for (const d of manifest.doors) if (d.connects.some((c) => want.has(c))) wantDoors.add(d.id);
      for (const [id, node] of doorNodes) {
        if (!wantDoors.has(id)) { doorsGroup.remove(node.hinge); doorNodes.delete(id); }
      }
      for (const d of manifest.doors) if (wantDoors.has(d.id) && !doorNodes.has(d.id)) buildDoor(d);
    }
    cells = [...nextIds];
    applyDoorAngles();
  }

  const interior = {
    group,
    get cells() { return cells; },
    get mode() { return assetsMode ? 'glb' : 'procedural'; },
    doorPanels: () => [...doorNodes.values()].map((n) => n.panel),
    // Diagnostics for the local evidence driver: world bounds of the loaded shell/cells.
    info: () => {
      const boxOf = (root) => {
        const b = new THREE.Box3().setFromObject(root);
        return { min: b.min.toArray().map((v) => Math.round(v * 100) / 100), max: b.max.toArray().map((v) => Math.round(v * 100) / 100), empty: b.isEmpty() };
      };
      return {
        mode: interior.mode,
        inflight: inflight.size,
        disposed,
        shell: shellScene ? { children: shellScene.children.length, box: boxOf(shellScene) } : null,
        leafNodes: leafNodes.size,
        doorLeaves: [...leafNodes.entries()].map(([id, leaf]) => ({
          id,
          angleY: leaf.node.rotation.y,
          bakedY: leaf.bakedY,
          openDeg: states.get(id)?.openDeg ?? null,
        })),
        cells: [...cellGroups.entries()].map(([id, g]) => ({ id, children: g.children.length, box: boxOf(g) })),
      };
    },
    setCells,
    applyDoorAngles,
    setTheme(mode) {
      const dark = mode === 'dark';
      wallMat.color.setHex(dark ? 0x4a4f58 : WALL_COLOR);
    },
    dispose() {
      // Idempotent: a second exit (or a late callback) must not double-free or resurrect anything.
      if (disposed) return;
      disposed = true;
      const real = [shellScene, ...[...cellGroups.values()].filter((g) => g?.userData?.asset)].filter(Boolean);
      for (const root of real) group.remove(root);
      shellScene = null;
      cellGroups.clear();
      doorNodes.clear();
      leafNodes.clear();
      inflight.clear();
      // Nothing is attached any more, so every real-asset resource of this interior can go.
      for (const root of real) disposeObject(root);
      group.removeFromParent();
      group.clear();
      geometry.dispose();
      for (const m of materials) m.dispose();
    },
  };
  const startCell = manifest.rooms.some((r) => r.id === initialCell) ? initialCell : manifest.rooms[0].id;
  setCells(loadedCells(manifest, startCell));
  if (assetsMode) loadShell();
  interior.setTheme(theme);
  return interior;
}
