// Verifies the real interior GLB cells against the bundled manifest: per-cell world bounding boxes
// must sit inside the room bounds, the shell must cover the whole flat, door leaf node origins must
// match the manifest hinges, and the assets must fit the budget (per cell / total / texture size).
// Pure GLB JSON parsing — no three.js, no DOM. Exit code 0 only when every check passes.
//   node scripts/verify-interior-assets.mjs [manifest.json] [assetsRoot]
import { readFileSync, existsSync, statSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';

const manifestPath = resolve(process.argv[2] ?? new URL('../web/assets/interior/manifest.json', import.meta.url).pathname.replace(/^\/([A-Za-z]:)/, '$1'));
// Asset URLs are relative to the package web/ root, not to web/assets/interior/.
const assetsRoot = resolve(process.argv[3] ?? resolve(dirname(manifestPath), '../..'));
const manifest = JSON.parse(readFileSync(manifestPath, 'utf8'));
const BUDGET = { cellMax: 12 * 1024 * 1024, totalMax: 35 * 1024 * 1024, textureMax: 2048 };
const results = { ok: true, checks: [], errors: [] };
const fail = (message) => { results.ok = false; results.errors.push(message); };
const note = (message, extra = {}) => results.checks.push({ message, ...extra });

function parseGlb(path) {
  const bytes = readFileSync(path);
  const dv = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  if (dv.getUint32(0, true) !== 0x46546c67) throw new Error(`not GLB: ${path}`);
  const jsonLen = dv.getUint32(12, true);
  const json = JSON.parse(bytes.subarray(20, 20 + jsonLen).toString('utf8'));
  const binOffset = 20 + jsonLen + 8;
  return { path, bytes, json, binOffset };
}

const I = () => [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1];
function mul(a, b) { // column-major 4x4
  const o = new Array(16).fill(0);
  for (let c = 0; c < 4; c += 1) for (let r = 0; r < 4; r += 1) {
    let s = 0;
    for (let k = 0; k < 4; k += 1) s += a[k * 4 + r] * b[c * 4 + k];
    o[c * 4 + r] = s;
  }
  return o;
}
function nodeMatrix(n) {
  if (n.matrix) return n.matrix.slice();
  const [tx, ty, tz] = n.translation ?? [0, 0, 0];
  const [qx, qy, qz, qw] = n.rotation ?? [0, 0, 0, 1];
  const [sx, sy, sz] = n.scale ?? [1, 1, 1];
  const m = I();
  m[0] = (1 - 2 * (qy * qy + qz * qz)) * sx; m[1] = 2 * (qx * qy + qz * qw) * sx; m[2] = 2 * (qx * qz - qy * qw) * sx;
  m[4] = 2 * (qx * qy - qz * qw) * sy; m[5] = (1 - 2 * (qx * qx + qz * qz)) * sy; m[6] = 2 * (qy * qz + qx * qw) * sy;
  m[8] = 2 * (qx * qz + qy * qw) * sz; m[9] = 2 * (qy * qz - qx * qw) * sz; m[10] = (1 - 2 * (qx * qx + qy * qy)) * sz;
  m[12] = tx; m[13] = ty; m[14] = tz;
  return m;
}
function xform(m, v) {
  return [m[0] * v[0] + m[4] * v[1] + m[8] * v[2] + m[12],
    m[1] * v[0] + m[5] * v[1] + m[9] * v[2] + m[13],
    m[2] * v[0] + m[6] * v[1] + m[10] * v[2] + m[14]];
}
function sceneBBox(glb) {
  const { json } = glb;
  const box = { min: [Infinity, Infinity, Infinity], max: [-Infinity, -Infinity, -Infinity] };
  let tris = 0;
  const visit = (index, parent) => {
    const n = json.nodes[index];
    const m = mul(parent, nodeMatrix(n));
    if (n.mesh !== undefined) {
      for (const prim of json.meshes[n.mesh].primitives ?? []) {
        const ai = prim.attributes?.POSITION;
        if (ai !== undefined) {
          const a = json.accessors[ai];
          if (a.min && a.max) {
            for (const x of [a.min[0], a.max[0]]) for (const y of [a.min[1], a.max[1]]) for (const z of [a.min[2], a.max[2]]) {
              const w = xform(m, [x, y, z]);
              for (let i = 0; i < 3; i += 1) { box.min[i] = Math.min(box.min[i], w[i]); box.max[i] = Math.max(box.max[i], w[i]); }
            }
          }
          if (prim.indices !== undefined) tris += json.accessors[prim.indices].count / 3;
          else tris += a.count / 3;
        }
      }
    }
    for (const c of n.children ?? []) visit(c, m);
  };
  for (const root of json.scenes[json.scene ?? 0].nodes) visit(root, I());
  return { box, tris: Math.round(tris) };
}
function nodeByName(glb, name) {
  const idx = glb.json.nodes.findIndex((n) => n.name === name);
  return idx < 0 ? null : { index: idx, translation: glb.json.nodes[idx].translation ?? [0, 0, 0], rotation: glb.json.nodes[idx].rotation ?? [0, 0, 0, 1] };
}
function maxTexture(glb) {
  const { json, bytes, binOffset } = glb;
  let max = 0;
  for (const img of json.images ?? []) {
    const bv = img.bufferView !== undefined ? json.bufferViews[img.bufferView] : null;
    if (!bv) continue;
    const start = binOffset + (bv.byteOffset ?? 0);
    let w = 0; let h = 0;
    if (img.mimeType === 'image/png') { w = bytes.readUInt32BE(start + 16); h = bytes.readUInt32BE(start + 20); }
    else if (img.mimeType === 'image/jpeg') {
      let p = start + 2;
      while (p < start + bv.byteLength - 4) {
        if (bytes[p] !== 0xff) { p += 1; continue; }
        const marker = bytes[p + 1];
        if (marker >= 0xc0 && marker <= 0xcf && marker !== 0xc4 && marker !== 0xc8 && marker !== 0xcc) {
          h = bytes.readUInt16BE(p + 5); w = bytes.readUInt16BE(p + 7); break;
        }
        p += 2 + bytes.readUInt16BE(p + 2);
      }
    }
    max = Math.max(max, w, h);
  }
  return max;
}

const assets = manifest.assets ?? {};
const roomIds = new Set((manifest.rooms ?? []).map((r) => r.id));
const hinged = (manifest.doors ?? []).filter((d) => d.openDeg !== null && d.openDeg !== undefined);
const arches = (manifest.doors ?? []).filter((d) => d.openDeg === null);
if (roomIds.size !== 12) fail(`expected 12 rooms, got ${roomIds.size}`);
if (hinged.length !== 9) fail(`expected 9 hinged doors, got ${hinged.length}`);
if (arches.length !== 4) fail(`expected 4 openings, got ${arches.length}`);
if (manifest.furniture?.length !== 56) fail(`expected 56 furniture footprints, got ${manifest.furniture?.length}`);
if (Object.keys(assets.cells ?? {}).length !== roomIds.size) fail(`cell count must equal room count (${roomIds.size})`);
const leafMapping = assets.leafNodes ?? {};
for (const d of hinged) {
  if (!Number.isFinite(d.openDeg) || d.openDeg === 0 || Math.abs(d.openDeg) > 90) fail(`door ${d.id} has invalid openDeg=${d.openDeg}`);
  if (!d.leafNode || leafMapping[d.id] !== d.leafNode) fail(`door ${d.id} leafNode mapping mismatch`);
}
for (const d of arches) {
  if (d.leafNode !== undefined || leafMapping[d.id] !== undefined) fail(`opening ${d.id} must not have a leaf`);
}
if (Object.keys(leafMapping).length !== hinged.length) fail(`expected ${hinged.length} leaf mappings, got ${Object.keys(leafMapping).length}`);
const rooms = new Map(manifest.rooms.map((r) => [r.id, r]));
const inside = (box, room, tol) => box.min[0] >= room.minX - tol && box.max[0] <= room.maxX + tol
  && box.min[2] >= room.minZ - tol && box.max[2] <= room.maxZ + tol;
// Wall-mounted items (art, frames, plants) may protrude a little past the room rectangle.
const CELL_TOLERANCE = 0.45;
let total = 0;
const shellPath = assets.shell ? join(assetsRoot, assets.shell) : null;
if (shellPath && existsSync(shellPath)) {
  const glb = parseGlb(shellPath);
  const { box, tris } = sceneBBox(glb);
  const size = statSync(shellPath).size;
  total += size;
  const roomUnion = {
    minX: Math.min(...manifest.rooms.map((r) => r.minX)), maxX: Math.max(...manifest.rooms.map((r) => r.maxX)),
    minZ: Math.min(...manifest.rooms.map((r) => r.minZ)), maxZ: Math.max(...manifest.rooms.map((r) => r.maxZ)),
  };
  const ok = box.min[0] <= roomUnion.minX + 0.35 && box.max[0] >= roomUnion.maxX - 0.35
    && box.min[2] <= roomUnion.minZ + 0.35 && box.max[2] >= roomUnion.maxZ - 0.35;
  if (!ok) fail(`shell bbox ${JSON.stringify(box)} does not cover the flat`);
  note('shell', { bytes: size, tris, box, coversFlat: ok });
  // door leaf pivots: the exported node origin must be the manifest hinge (~8 cm tolerance;
  // runtime rotation is absolute: closed=0, open=openDeg, so GLB baked rotation is not added).
  const exportedLeaves = (glb.json.nodes ?? []).filter((n) => /^Door.*_leaf$/.test(n.name ?? ''));
  if (exportedLeaves.length !== hinged.length) fail(`expected ${hinged.length} exported door leaves, got ${exportedLeaves.length}`);
  for (const door of manifest.doors) {
    const leafName = door.leafNode ?? assets.leafNodes?.[door.id];
    if (!leafName) continue;
    const leaf = nodeByName(glb, leafName);
    if (!leaf) { fail(`door ${door.id}: shell is missing leaf node ${leafName}`); continue; }
    const dx = Math.abs(leaf.translation[0] - door.hinge.x);
    const dz = Math.abs(leaf.translation[2] - door.hinge.z);
    const ok2 = dx <= 0.08 && dz <= 0.08;
    if (!ok2) fail(`door ${door.id}: leaf ${leafName} at (${leaf.translation[0]},${leaf.translation[2]}) vs hinge (${door.hinge.x},${door.hinge.z})`);
    note(`door ${door.id}`, { leafName, translation: leaf.translation, hinge: door.hinge, ok: ok2 });
  }
} else {
  fail('manifest has no usable shell asset (procedural fallback would be used)');
}

let cellCount = 0;
for (const [id, url] of Object.entries(assets.cells ?? {})) {
  const path = join(assetsRoot, url);
  if (!existsSync(path)) { fail(`cell ${id}: missing file ${path}`); continue; }
  const size = statSync(path).size;
  total += size;
  cellCount += 1;
  if (size > BUDGET.cellMax) fail(`cell ${id}: ${(size / 1048576).toFixed(2)} MB exceeds ${BUDGET.cellMax / 1048576} MB`);
  const glb = parseGlb(path);
  const { box, tris } = sceneBBox(glb);
  const tex = maxTexture(glb);
  const room = rooms.get(id);
  const fits = room ? inside(box, room, CELL_TOLERANCE) : false;
  if (!fits) fail(`cell ${id}: bbox ${JSON.stringify(box)} outside room ${JSON.stringify(room)}`);
  if (tex > BUDGET.textureMax) fail(`cell ${id}: texture ${tex}px exceeds ${BUDGET.textureMax}`);
  note(`cell ${id}`, { bytes: size, mb: Math.round(size / 10485.76) / 100, tris, textureMax: tex, box, fitsRoom: fits });
}
if (cellCount === 0) fail('manifest has no cell assets');
if (total > BUDGET.totalMax) fail(`total assets ${(total / 1048576).toFixed(2)} MB exceeds ${BUDGET.totalMax / 1048576} MB`);
note('budget', { totalBytes: total, totalMB: Math.round(total / 10485.76) / 100, cells: cellCount, cellMaxMB: BUDGET.cellMax / 1048576, totalMaxMB: BUDGET.totalMax / 1048576 });

console.log(JSON.stringify(results, null, 1));
process.exitCode = results.ok ? 0 : 1;
