// Builds the bundled interior manifest from the Blender layout metadata
// (D:\jingyu-blender\exports\anchors.json + blend\placement_report.json) plus optional binary
// assets exported by scripts/build-interior-glb.py.
//   node scripts/build-interior-manifest.mjs <anchors.json> <placement_report.json> <out.json> [cellGlbDir]
//
// Coordinate convention: glTF/three.js Y-up ground plane (x, z). Blender's planar y maps to z=-y.
// Doors carry the leaf hinge pivot (hinge) and the direction the panel extends (dir), matching the
// exported `Door*_leaf` node origins so the shell GLB can be animated in place.
import { existsSync, readFileSync, statSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';

const [anchorsPath, placementPath, outPath, glbDir] = process.argv.slice(2);
const anchors = JSON.parse(readFileSync(anchorsPath, 'utf8'));
const placement = JSON.parse(readFileSync(placementPath, 'utf8'));

const rooms = anchors.rooms.map((r) => ({
  id: r.id,
  name: r.id,
  floor: r.floor ?? 'wood',
  minX: r.bounds_m.x[0], maxX: r.bounds_m.x[1],
  minZ: -r.bounds_m.y[1], maxZ: -r.bounds_m.y[0],
}));

// Blender -> glTF: x keeps, planar y -> z = -y (so a panel that extended +y extends -z).
const LEAF_NODES = {
  entry: 'DoorEntry_leaf',
  ldk_corridor: 'DoorLDKcorr_leaf',
  bed2: 'DoorBed2_leaf',
  study: 'DoorStudy_leaf',
  guestbath: 'DoorGuestBath_leaf',
  laundry: 'DoorLaundry_leaf',
  master: 'DoorMaster_leaf',
  masterbath: 'DoorMasterBath_leaf',
  closet: 'DoorCloset_leaf',
};

const doors = anchors.doors.map((d) => {
  const w = d.width;
  const alongX = d.axis === 'x';
  const hinge = alongX
    ? { x: d.center - w / 2, z: -d.line }
    : { x: d.line, z: -d.center + w / 2 };
  const dir = alongX ? { x: 1, z: 0 } : { x: 0, z: -1 };
  return {
    id: d.id,
    connects: d.connects,
    hinge, dir, width: w,
    openDeg: d.open_deg ?? null,
    ...(LEAF_NODES[d.id] ? { leafNode: LEAF_NODES[d.id] } : {}),
  };
});

function roomOf(x, z) {
  return rooms.find((r) => x >= r.minX && x <= r.maxX && z >= r.minZ && z <= r.maxZ) ?? null;
}

const furniture = [];
for (const p of placement) {
  const [minX, minY, minZ] = p.min;
  const [maxX, maxY, maxZ] = p.max;
  const height = maxZ - minZ;
  const area = (maxX - minX) * (maxY - minY);
  if (height < 0.3 || minZ > 1.2 || area < 0.04) continue; // hanging lamps / wall art / tiny props
  const cx = (minX + maxX) / 2;
  const cz = -(minY + maxY) / 2;
  const room = roomOf(cx, cz);
  if (!room) continue;
  furniture.push({
    id: p.name, asset: p.asset, room: room.id,
    minX, maxX, minZ: -maxY, maxZ: -minY, height,
  });
}

const manifest = {
  version: 2,
  units: 'meters',
  source: 'blender sample_flat.blend: per-zone GLB cells + procedural fallback',
  wallHeight: 3.0,
  doorHeight: 2.1,
  rooms, doors, furniture,
};

if (glbDir) {
  const cellDir = join(glbDir, 'cells');
  const candidates = {
    shell: join(cellDir, 'shell.glb'),
    cells: Object.fromEntries(rooms.map((r) => [r.id, join(cellDir, `${r.id}.glb`)])),
  };
  const present = (p) => existsSync(p) && statSync(p).isFile();
  const assets = { shell: null, cells: {}, leafNodes: Object.fromEntries(doors.filter((d) => d.leafNode).map((d) => [d.id, d.leafNode])) };
  if (present(candidates.shell)) assets.shell = 'assets/interior/cells/shell.glb';
  for (const [id, path] of Object.entries(candidates.cells)) {
    if (present(path)) assets.cells[id] = `assets/interior/cells/${id}.glb`;
  }
  if (assets.shell || Object.keys(assets.cells).length > 0) manifest.assets = assets;
}

writeFileSync(outPath, JSON.stringify(manifest, null, 1));
const assetCells = manifest.assets ? Object.keys(manifest.assets.cells).length : 0;
console.log(`rooms=${rooms.length} doors=${doors.length} furniture=${furniture.length} assetCells=${assetCells} -> ${outPath}`);
