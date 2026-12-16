// R3/W0 door reproduction: use the shipped interior manifest and the unmodified
// production interior.js. For every hinged door, open it and advance 180 steps of
// 1/60 s, recording the leaf angle and the collision box. Arches are controls only.
//   node scripts/door-record.mjs --pkg=<jingyu_street3d_web dir> --out=<evidence dir>
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

const args = Object.fromEntries(process.argv.slice(2).map((a) => {
  const [k, ...rest] = a.replace(/^--/, '').split('=');
  return [k, rest.join('=') || '1'];
}));
const pkg = resolve(args.pkg ?? '.');
const out = resolve(args.out ?? '.');
mkdirSync(out, { recursive: true });
const {
  createDoorStates, setDoorTarget, stepDoors, doorAngleRad, isDoorOpen,
  doorCollisionBox, OPEN_THRESHOLD,
} = await import(pathToFileURL(join(pkg, 'web', 'src', 'interior.js')).href);
const manifestPath = join(pkg, 'web', 'assets', 'interior', 'manifest.json');
const raw = JSON.parse(readFileSync(manifestPath, 'utf8'));
const hinged = raw.doors.filter((d) => d.openDeg !== null && d.openDeg !== undefined);
const arches = raw.doors.filter((d) => d.openDeg === null || d.openDeg === undefined);
const steps = 180;
const dt = 1 / 60;
const marks = new Set([0, 1, 29, 30, 31, 35, 36, 60, 90, 180]);
const records = [];

for (const door of hinged) {
  const states = createDoorStates(raw);
  const initial = states.get(door.id);
  const closedBox = doorCollisionBox(raw, door, states);
  const samples = [];
  const sample = (step) => ({
    step,
    seconds: Math.round(step * dt * 1000) / 1000,
    openFraction: Math.round(initial.open * 1000) / 1000,
    angleDeg: Math.round(doorAngleRad(initial) * 180 / Math.PI * 1000) / 1000,
    isDoorOpen: isDoorOpen(states, door.id),
    collision: doorCollisionBox(raw, door, states) === null ? 'removed' : 'present',
  });
  samples.push(sample(0));
  setDoorTarget(states, door.id, true);
  let thresholdStep = null;
  for (let i = 1; i <= steps; i += 1) {
    stepDoors(states, dt);
    if (thresholdStep === null && initial.open >= OPEN_THRESHOLD) thresholdStep = i;
    if (marks.has(i)) samples.push(sample(i));
  }
  const opened = sample(steps);
  // Reverse interruption: close again from the fully opened state.
  setDoorTarget(states, door.id, false);
  for (let i = 0; i < steps; i += 1) stepDoors(states, dt);
  const closedAgain = sample(steps);
  records.push({
    id: door.id,
    connects: door.connects,
    hinge: door.hinge,
    dir: door.dir,
    width: door.width,
    openDeg: door.openDeg,
    closedCollision: closedBox,
    thresholdStep,
    thresholdSeconds: thresholdStep === null ? null : thresholdStep * dt,
    opened,
    closedAgain,
    samples,
    zeroAngleButPassable: door.openDeg === 0 && opened.angleDeg === 0 && opened.isDoorOpen && opened.collision === 'removed',
  });
}
const archRecords = arches.map((door) => {
  const states = createDoorStates(raw);
  setDoorTarget(states, door.id, false);
  for (let i = 0; i < steps; i += 1) stepDoors(states, dt);
  return {
    id: door.id,
    connects: door.connects,
    width: door.width,
    isDoorOpen: isDoorOpen(states, door.id),
    collision: doorCollisionBox(raw, door, states) === null ? 'removed' : 'present',
  };
});
const report = {
  baseline: 'main@6268097e6a551c011a4cb4b37730032e11eb8380',
  manifest: 'web/assets/interior/manifest.json',
  manifestVersion: raw.version,
  driver: 'unmodified web/src/interior.js',
  stepSeconds: dt,
  steps,
  openThreshold: OPEN_THRESHOLD,
  hingedCount: hinged.length,
  archCount: arches.length,
  zeroAngleButPassable: records.filter((r) => r.zeroAngleButPassable).map((r) => r.id),
  doors: records,
  arches: archRecords,
};
writeFileSync(join(out, 'door-180-steps.json'), JSON.stringify(report, null, 2));
const lines = [
  '| door | connects | width m | openDeg | angle@180 | isDoorOpen@180 | collision@180 | threshold step | zero-angle passable |',
  '|---|---|---:|---:|---:|---|---|---:|---|',
  ...records.map((r) => `| ${r.id} | ${r.connects.join(' ↔ ')} | ${r.width} | ${r.openDeg} | ${r.opened.angleDeg} | ${r.opened.isDoorOpen} | ${r.opened.collision} | ${r.thresholdStep} | ${r.zeroAngleButPassable ? '**YES**' : 'no'} |`),
  '',
  '| arch (control) | connects | width m | isDoorOpen after close request + 180 steps | collision |',
  '|---|---|---:|---|---|',
  ...archRecords.map((r) => `| ${r.id} | ${r.connects.join(' ↔ ')} | ${r.width} | ${r.isDoorOpen} | ${r.collision} |`),
  '',
];
writeFileSync(join(out, 'door-180-steps.md'), lines.join('\n'));
console.log(JSON.stringify({ hinged: hinged.length, arches: arches.length, zeroAngleButPassable: report.zeroAngleButPassable }, null, 2));
