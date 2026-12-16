// Scratch: extract runtime (non-dev) package versions, licenses, resolved URLs and
// integrity from work-modes package-lock.json; emit JSON + markdown for the audit.
import { readFile, writeFile } from 'node:fs/promises';
import path from 'node:path';

const root = path.resolve(process.argv[2]);
const lock = JSON.parse(await readFile(path.join(root, 'package-lock.json'), 'utf8'));
const pkg = JSON.parse(await readFile(path.join(root, 'package.json'), 'utf8'));
const entries = Object.entries(lock.packages ?? {}).filter(([k]) => k.startsWith('node_modules/'));
const runtime = entries.filter(([, v]) => v.dev !== true);
const dev = entries.filter(([, v]) => v.dev === true);
const rows = runtime.map(([k, v]) => {
  const here = k.split('node_modules/').filter(Boolean).pop();
  return {
    path: k,
    name: here,
    version: v.version,
    license: v.license ?? null,
    resolved: v.resolved ?? null,
    integrity: v.integrity ?? null,
    dev: v.dev === true,
    optional: v.optional === true,
    peer: v.peer === true,
    dependencies: v.dependencies ?? null,
  };
}).sort((a, b) => a.name.localeCompare(b.name));
const out = {
  lockfileVersion: lock.lockfileVersion,
  rootDeclared: pkg.dependencies,
  overrides: pkg.overrides ?? null,
  totalEntries: entries.length,
  runtimeCount: runtime.length,
  devCount: dev.length,
  runtime: rows,
  dev: dev.map(([k, v]) => ({ path: k, name: k.replace(/^node_modules\//u, ''), version: v.version, license: v.license ?? null, resolved: v.resolved ?? null })),
};
const outDir = path.resolve(process.argv[3]);
await writeFile(path.join(outDir, 'work-modes-lock-extract.json'), JSON.stringify(out, null, 2) + '\n', 'utf8');
console.log(`lockfileVersion=${out.lockfileVersion} runtime=${out.runtimeCount} dev=${out.devCount}`);
for (const r of rows) console.log(`${r.name}@${r.version}\t${r.license ?? 'NO-LICENSE'}\t${r.resolved ?? '-'}`);
