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
import { lightVisualProfile, objectVisualSpec } from './objects.js';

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
  theme = 'light', assetBase = '', useAssets = true, onAssets = () => {}, initialCell = null, loadAsset = null, quality = 'high',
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

  // ---- W5 interaction objects: lights, seats and movable items (presentation only) ----
  // All coordinates/state come from the host. Proxies reuse manifest footprints and exist only
  // when the exported GLB has no matching furniture node; no post-processing is introduced.
  const interactionGroup = new THREE.Group();
  interactionGroup.name = 'interaction-objects';
  const interactionObjectLayer = new THREE.Group();
  const interactionHelperLayer = new THREE.Group();
  interactionGroup.add(interactionObjectLayer, interactionHelperLayer);
  group.add(interactionGroup);
  let qualityTier = quality;
  let interactionState = { objects: [], selectedId: null, heldId: null, actor: null };
  const interactionObjects = new Map();
  const hiddenRealNodes = new Set();
  const interactionGeometries = [];
  const interactionMaterials = new Map();
  const helperGeometries = [];
  let ghostState = null;
  let selectionHelper = null;
  let ghostGroup = null;
  let ghostMesh = null;
  let ghostEdges = null;
  {
    selectionHelper = new THREE.Box3Helper(new THREE.Box3(), 0xffd166);
    selectionHelper.name = 'object-selection';
    selectionHelper.material.depthTest = false;
    selectionHelper.material.transparent = true;
    selectionHelper.visible = false;
    interactionHelperLayer.add(selectionHelper);
    const ghostBox = new THREE.BoxGeometry(1, 1, 1);
    const ghostEdgeGeometry = new THREE.EdgesGeometry(ghostBox);
    helperGeometries.push(ghostBox, ghostEdgeGeometry);
    ghostGroup = new THREE.Group();
    ghostGroup.name = 'placement-ghost';
    ghostGroup.visible = false;
    ghostMesh = new THREE.Mesh(ghostBox, new THREE.MeshBasicMaterial({ color: 0x4fd18b, transparent: true, opacity: 0.32, depthWrite: false }));
    ghostEdges = new THREE.LineSegments(ghostEdgeGeometry, new THREE.LineBasicMaterial({ color: 0x4fd18b, transparent: true, opacity: 0.95, depthTest: false }));
    ghostMesh.scale.y = 0.05;
    ghostEdges.scale.y = 0.05;
    ghostGroup.add(ghostMesh, ghostEdges);
    interactionHelperLayer.add(ghostGroup);
  }

  function interactionMaterial(color, extra = {}) {
    const key = `${color}|${extra.emissive ?? ''}|${extra.emissiveIntensity ?? ''}|${extra.roughness ?? ''}`;
    let material = interactionMaterials.get(key);
    if (!material) {
      material = new THREE.MeshStandardMaterial({ color, roughness: 0.78, metalness: 0, ...extra });
      interactionMaterials.set(key, material);
      materials.push(material);
    }
    return material;
  }

  function unitGeometry() { return geometry; }

  function proxyBox(parent, name, material, x, y, z, sx, sy, sz) {
    const mesh = new THREE.Mesh(unitGeometry(), material);
    mesh.name = name;
    mesh.position.set(x, y, z);
    mesh.scale.set(sx, sy, sz);
    mesh.castShadow = false;
    mesh.receiveShadow = true;
    parent.add(mesh);
    return mesh;
  }

  function buildSeatProxy(spec, object) {
    const g = new THREE.Group();
    g.name = `object-proxy:${object.objectId}`;
    const wood = interactionMaterial(0x9a6a4b);
    const cushion = interactionMaterial(0xc58f64);
    const w = Math.max(0.46, spec.halfX * 2);
    const d = Math.max(0.46, spec.halfZ * 2);
    const h = Math.max(0.62, Math.min(1.25, spec.height || 0.92));
    proxyBox(g, 'seat', cushion, 0, h * 0.46, 0, w * 0.84, h * 0.18, d * 0.78);
    proxyBox(g, 'back', cushion, 0, h * 0.76, -d * 0.34, w * 0.84, h * 0.5, d * 0.14);
    for (const [ix, iz] of [[-1, -1], [1, -1], [-1, 1], [1, 1]]) {
      proxyBox(g, 'leg', wood, ix * w * 0.34, h * 0.19, iz * d * 0.3, 0.07, h * 0.38, 0.07);
    }
    if (w > 0.9) {
      proxyBox(g, 'arm-l', wood, -w * 0.45, h * 0.58, 0, 0.08, h * 0.42, d * 0.72);
      proxyBox(g, 'arm-r', wood, w * 0.45, h * 0.58, 0, 0.08, h * 0.42, d * 0.72);
    }
    return g;
  }

  function buildItemProxy(spec, object) {
    const g = new THREE.Group();
    g.name = `object-proxy:${object.objectId}`;
    const wood = interactionMaterial(0xa8663f);
    const pot = interactionMaterial(0xb96d4b);
    const leaf = interactionMaterial(0x4f8f5c);
    const w = Math.max(0.24, spec.halfX * 2);
    const d = Math.max(0.24, spec.halfZ * 2);
    const asset = spec.asset ?? '';
    const isPlant = /potted_plant|plant/i.test(asset) || /plant/i.test(spec.furnitureId ?? '');
    if (isPlant) {
      const h = Math.max(0.6, spec.height || 1.2);
      proxyBox(g, 'pot', pot, 0, h * 0.1, 0, w * 0.52, h * 0.2, d * 0.52);
      proxyBox(g, 'stem', wood, 0, h * 0.42, 0, 0.055, h * 0.48, 0.055);
      const leafY = h * 0.72;
      for (const [dx, dy, rr] of [[-0.18, 0, 0.55], [0.16, 0.06, -0.5], [0, 0.18, 0.15]]) {
        const m = proxyBox(g, 'leaf', leaf, dx * w, leafY + dy * h, 0.02, w * 0.46, h * 0.16, d * 0.42);
        m.rotation.z = rr;
      }
    } else {
      const topH = 0.09;
      proxyBox(g, 'top', wood, 0, Math.max(0.42, (spec.height || 0.7) - topH / 2), 0, w, topH, d);
      for (const [ix, iz] of [[-1, -1], [1, -1], [-1, 1], [1, 1]]) {
        proxyBox(g, 'leg', wood, ix * w * 0.36, Math.max(0.42, (spec.height || 0.7) - topH) / 2, iz * d * 0.36, 0.06, Math.max(0.42, (spec.height || 0.7) - topH), 0.06);
      }
    }
    return g;
  }

  function buildLightFixture(spec, object) {
    const g = new THREE.Group();
    g.name = `object-proxy:${object.objectId}`;
    const profile = lightVisualProfile(qualityTier, object.state === 'on');
    const material = interactionMaterial(0xffe6b0, {
      emissive: profile.color, emissiveIntensity: profile.emissive, roughness: 0.6,
    });
    const shadeGeometry = new THREE.SphereGeometry(0.22, 12, 8);
    interactionGeometries.push(shadeGeometry);
    const shade = new THREE.Mesh(shadeGeometry, material);
    shade.name = 'lamp-shade';
    shade.scale.set(1, 0.72, 1);
    g.add(shade);
    const light = new THREE.PointLight(profile.color, profile.intensity, 5.5, 2);
    light.name = 'lamp-point';
    light.castShadow = false;
    g.add(light);
    g.position.set(spec.x, Math.max(1.8, (manifest.wallHeight || 3) - 0.42), spec.z);
    g.userData.light = { objectId: object.objectId, on: profile.on, intensity: profile.intensity, emissive: profile.emissive, color: profile.color };
    return g;
  }

  function computeSpec(object) {
    const spec = objectVisualSpec(object, manifest);
    return spec;
  }

  // Real GLB furniture node matching a manifest footprint (kept untouched unless the object moves
  // or is held; missing nodes use the manifest-sized proxy above).
  function realNodesFor(spec) {
    if (!spec.furnitureId || spec.kind === 'light') return [];
    const found = [];
    // Furniture is spatially grouped into a cell GLB that may be a neighbour (the LDK plant is in
    // tea.glb), so search every attached cell/shell root by world-space footprint instead of room.
    const roots = [...cellGroups.values()];
    if (shellScene) roots.push(shellScene);
    for (const root of roots) {
      root.updateMatrixWorld(true);
      root.traverse((node) => {
        if (!node.isMesh || hiddenRealNodes.has(node)) return;
        const box = new THREE.Box3().setFromObject(node);
        if (box.isEmpty()) return;
        const size = box.getSize(new THREE.Vector3());
        const cx = (box.min.x + box.max.x) / 2;
        const cz = (box.min.z + box.max.z) / 2;
        if (Math.abs(cx - spec.canonicalX) > spec.halfX + 0.22 || Math.abs(cz - spec.canonicalZ) > spec.halfZ + 0.22) return;
        if (size.x > Math.max(2.2, spec.halfX * 2 + 1.2) || size.z > Math.max(2.2, spec.halfZ * 2 + 1.2)) return;
        if (size.y > 2.6) return;
        found.push(node);
      });
    }
    return [...new Set(found)];
  }

  function disposeObjectLayer() {
    for (const node of hiddenRealNodes) node.visible = true;
    hiddenRealNodes.clear();
    interactionObjectLayer.clear();
    interactionObjects.clear();
    for (const g of interactionGeometries.splice(0)) g.dispose();
  }

  function applyHeldTransform() {
    const actor = interactionState.actor;
    for (const [id, entry] of interactionObjects) {
      if (entry.kind === 'light') continue;
      const object = interactionState.objects.find((o) => o.objectId === id);
      const held = interactionState.heldId === id;
      const root = entry.root;
      if (!root) continue; // a canonical real GLB node has no proxy to move
      if (held && actor && Number.isFinite(actor.x) && Number.isFinite(actor.z)) {
        const yaw = Number.isFinite(actor.yaw) ? actor.yaw : 0;
        root.position.set(actor.x + Math.sin(yaw) * 0.52, 0.6, actor.z + Math.cos(yaw) * 0.52);
        root.rotation.y = yaw;
      } else {
        root.position.set(entry.spec.x, 0, entry.spec.z);
        root.rotation.y = entry.spec.yaw;
      }
      entry.x = Math.round(root.position.x * 1000) / 1000;
      entry.z = Math.round(root.position.z * 1000) / 1000;
      entry.y = Math.round(root.position.y * 1000) / 1000;
    }
  }

  function rebuildInteractionObjects() {
    disposeObjectLayer();
    for (const object of interactionState.objects) {
      if (!object || typeof object.objectId !== 'string') continue;
      const spec = computeSpec(object);
      const inLoadedCell = cellGroups.has(spec.roomId);
      if (spec.kind === 'light') {
        const root = buildLightFixture(spec, object);
        root.visible = inLoadedCell;
        interactionObjectLayer.add(root);
        interactionObjects.set(object.objectId, { kind: 'light', root, spec, object, x: spec.x, z: spec.z, y: 0 });
        continue;
      }
      const realNodes = realNodesFor(spec);
      const held = interactionState.heldId === object.objectId;
      const needProxy = realNodes.length === 0 || spec.moved || held;
      if (realNodes.length > 0 && (needProxy || held)) {
        for (const node of realNodes) { node.visible = false; hiddenRealNodes.add(node); }
      }
      let root = null;
      if (needProxy) {
        root = spec.kind === 'seat' ? buildSeatProxy(spec, object) : buildItemProxy(spec, object);
        root.visible = inLoadedCell;
        interactionObjectLayer.add(root);
      }
      interactionObjects.set(object.objectId, { kind: spec.kind, root, spec, object, realNodes, x: spec.x, z: spec.z, y: 0 });
    }
    applyHeldTransform();
    updateSelectionHelper();
  }

  function updateSelectionHelper() {
    if (!selectionHelper) return;
    const id = interactionState.selectedId;
    const object = interactionState.objects.find((o) => o.objectId === id);
    if (!object) {
      selectionHelper.visible = false;
      return;
    }
    const spec = computeSpec(object);
    const yTop = spec.kind === 'light' ? Math.max(1.8, (manifest.wallHeight || 3) - 0.15) : Math.max(0.45, spec.height || 0.9);
    const yBottom = spec.kind === 'light' ? Math.max(1.3, yTop - 0.6) : 0.03;
    selectionHelper.box.min.set(spec.x - spec.halfX - 0.08, yBottom, spec.z - spec.halfZ - 0.08);
    selectionHelper.box.max.set(spec.x + spec.halfX + 0.08, yTop + 0.08, spec.z + spec.halfZ + 0.08);
    selectionHelper.visible = true;
  }

  function setGhost(target) {
    if (!ghostGroup) return;
    if (!target || !Number.isFinite(target.x) || !Number.isFinite(target.z)) {
      ghostGroup.visible = false;
      ghostState = null;
      return;
    }
    const valid = target.valid !== false;
    const color = valid ? 0x4fd18b : 0xe25b5b;
    ghostState = { x: target.x, z: target.z, valid };
    ghostGroup.position.set(target.x, 0.035, target.z);
    ghostGroup.scale.set(Math.max(0.2, (target.halfX ?? 0.28) * 2), 1, Math.max(0.2, (target.halfZ ?? 0.28) * 2));
    ghostMesh.material.color.setHex(color);
    ghostEdges.material.color.setHex(color);
    ghostGroup.visible = true;
  }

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
    rebuildInteractionObjects();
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
      rebuildInteractionObjects();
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
    rebuildInteractionObjects();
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
    // W5 authoritative object presentation (light/seat/item, selection and placement ghost).
    setInteractionObjects(objects, { selectedId = null, heldId = null, actor = null } = {}) {
      interactionState = {
        objects: Array.isArray(objects) ? objects.map((object) => ({ ...object })) : [],
        selectedId, heldId, actor: actor ? { ...actor } : null,
      };
      rebuildInteractionObjects();
    },
    setSelectedObject(id) {
      interactionState.selectedId = id ?? null;
      updateSelectionHelper();
    },
    setHeldActor(actor) {
      interactionState.actor = actor && Number.isFinite(actor.x) && Number.isFinite(actor.z)
        ? { x: actor.x, z: actor.z, yaw: actor.yaw ?? 0 } : null;
      applyHeldTransform();
    },
    setGhost,
    setQuality(q) {
      qualityTier = q;
      if (interactionState.objects.length > 0) rebuildInteractionObjects();
    },
    objectInfo() {
      const light = interactionObjects.get([...interactionObjects.keys()].find((id) => interactionObjects.get(id).kind === 'light'));
      return {
        light: light ? { objectId: light.object.objectId, x: light.x, z: light.z, ...light.root.userData.light } : null,
        proxies: [...interactionObjects.entries()].filter(([, entry]) => entry.root && entry.kind !== 'light').map(([objectId, entry]) => ({
          objectId, kind: entry.kind, x: entry.x, z: entry.z, y: entry.y, visible: entry.root.visible,
        })),
        heldId: interactionState.heldId,
        selectedId: interactionState.selectedId,
        selectionVisible: !!selectionHelper?.visible,
        ghost: ghostState ? { ...ghostState, visible: !!ghostGroup?.visible } : null,
        objects: [...interactionObjects.entries()].map(([objectId, entry]) => ({
          objectId, kind: entry.kind, realNodes: entry.realNodes?.length ?? 0, proxy: !!entry.root,
          x: entry.x, z: entry.z, y: entry.y,
        })),
      };
    },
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
      disposeObjectLayer();
      for (const g of helperGeometries.splice(0)) g.dispose();
      selectionHelper?.material?.dispose?.();
      ghostMesh?.material?.dispose?.();
      ghostEdges?.material?.dispose?.();
      selectionHelper = null;
      ghostGroup = null;
      ghostMesh = null;
      ghostEdges = null;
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
