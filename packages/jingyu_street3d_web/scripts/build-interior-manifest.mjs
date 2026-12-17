// Builds the bundled interior manifest from the single versioned Blender-frame source:
//   node scripts/build-interior-manifest.mjs [source.json] [out.json] [--check]
// Defaults: web/assets/interior/source.json -> web/assets/interior/manifest.json.
// --check verifies the checked-in manifest is byte-identical to the generated output.
// Coordinate contract: Blender Z-up (x, y, z) -> glTF/three.js Y-up (x, z, -y); planar
// Blender (x, y) -> (x, z=-y). Doors carry the leaf hinge pivot (hinge), the unit direction
// the panel extends at rest (dir), width and openDeg; room/door anchors are in the same frame.
import { readFileSync, writeFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import {
  EXPECTED_INTERIOR_COUNTS,
  buildInteriorManifest,
  validateInteriorInventory,
  validateInteriorSource,
} from './lib/interior-manifest.mjs';

const argv = process.argv.slice(2);
const check = argv.includes('--check');
const positional = argv.filter((a) => !a.startsWith('--'));
const defaultSource = fileURLToPath(new URL('../web/assets/interior/source.json', import.meta.url));
const defaultOut = fileURLToPath(new URL('../web/assets/interior/manifest.json', import.meta.url));
const sourcePath = positional[0] ?? defaultSource;
const outPath = positional[1] ?? defaultOut;

const source = JSON.parse(readFileSync(sourcePath, 'utf8'));
const sourceErrors = validateInteriorSource(source);
const inventoryErrors = validateInteriorInventory(source);
const errors = [...sourceErrors, ...inventoryErrors];
if (errors.length > 0) {
  console.error(`interior source invalid:\n- ${errors.join('\n- ')}`);
  process.exit(1);
}
const manifest = buildInteriorManifest(source);
const text = `${JSON.stringify(manifest, null, 1)}\n`;
for (const door of manifest.doors) {
  if (door.openDeg !== null && (door.openDeg === 0 || Math.abs(door.openDeg) > 90)) {
    console.error(`interior door ${door.id} needs a non-zero swing angle within ±90 degrees`);
    process.exit(1);
  }
}
if (check) {
  let current = '';
  try { current = readFileSync(outPath, 'utf8'); } catch { /* missing counts as drift */ }
  if (current !== text) {
    console.error(`interior manifest drift: ${outPath} does not match ${sourcePath}`);
    process.exit(1);
  }
  console.log(`interior manifest in sync: rooms=${manifest.rooms.length} doors=${manifest.doors.filter((d) => d.openDeg !== null).length} arches=${manifest.doors.filter((d) => d.openDeg === null).length} furniture=${manifest.furniture.length}`);
} else {
  writeFileSync(outPath, text);
  console.log(`rooms=${manifest.rooms.length} hingedDoors=${manifest.doors.filter((d) => d.openDeg !== null).length} arches=${manifest.doors.filter((d) => d.openDeg === null).length} furniture=${manifest.furniture.length} expected=${JSON.stringify(EXPECTED_INTERIOR_COUNTS)} -> ${outPath}`);
}
