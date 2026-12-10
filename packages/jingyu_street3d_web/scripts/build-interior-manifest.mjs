// Builds the bundled procedural-interior manifest from the Blender layout metadata
// (D:\jingyu-blender\exports\anchors.json + blend\placement_report.json). The real per-room GLB
// meshes are NOT bundled here (size / coordinate validation pending an asset ticket); this manifest
// drives the structured procedural interior (walls / floor / doors / furniture placeholders) and
// uses the same room ids, door ids and furniture footprints so real assets can replace it later.
//   node scripts/build-interior-manifest.mjs <anchors.json> <placement_report.json> <out.json>
import { readFileSync, writeFileSync } from 'node:fs';

const [anchorsPath, placementPath, outPath] = process.argv.slice(2);
const anchors = JSON.parse(readFileSync(anchorsPath, 'utf8'));
const placement = JSON.parse(readFileSync(placementPath, 'utf8'));

// anchors planar (x, y) -> three.js ground (x, z = y). Up is +Y in both.
const rooms = anchors.rooms.map((r) => ({
  id: r.id,
  name: r.id,
  floor: r.floor ?? 'wood',
  minX: r.bounds_m.x[0], maxX: r.bounds_m.x[1],
  minZ: r.bounds_m.y[0], maxZ: r.bounds_m.y[1],
}));

const doors = anchors.doors.map((d) => {
  const w = d.width;
  if (d.axis === 'x') {
    // wall runs along X at z = line; door spans x, hinge at the low-x end.
    return {
      id: d.id, connects: d.connects, axis: 'x', line: d.line,
      hinge: { x: d.center - w / 2, z: d.line }, width: w,
      openDeg: d.open_deg ?? null,
    };
  }
  // wall runs along Z at x = line; door spans z, hinge at the low-z end.
  return {
    id: d.id, connects: d.connects, axis: 'y', line: d.line,
    hinge: { x: d.line, z: d.center - w / 2 }, width: w,
    openDeg: d.open_deg ?? null,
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
  const cz = (minY + maxY) / 2;
  const room = roomOf(cx, cz);
  if (!room) continue;
  furniture.push({
    id: p.name, asset: p.asset, room: room.id,
    minX, maxX, minZ: minY, maxZ: maxY, height,
  });
}

const manifest = {
  version: 1,
  units: 'meters',
  source: 'blender-anchors+placement (procedural stand-in; real GLB pending asset ticket)',
  wallHeight: 3.0,
  doorHeight: 2.1,
  rooms, doors, furniture,
};
writeFileSync(outPath, JSON.stringify(manifest, null, 1));
console.log(`rooms=${rooms.length} doors=${doors.length} furniture=${furniture.length} -> ${outPath}`);
