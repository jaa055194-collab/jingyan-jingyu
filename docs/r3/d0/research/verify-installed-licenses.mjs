// Scratch: cross-check installed node_modules against package-lock.json declarations.
import { readFile, writeFile, readdir } from 'node:fs/promises';
import { createHash } from 'node:crypto';
import path from 'node:path';

const wm = path.resolve(process.argv[2]);
const outDir = path.resolve(process.argv[3]);
const lock = JSON.parse(await readFile(path.join(wm, 'package-lock.json'), 'utf8'));
const entries = Object.entries(lock.packages ?? {}).filter(([k]) => k.startsWith('node_modules/'));
const rows = [];
for (const [key, locked] of entries) {
  const dir = path.join(wm, key);
  let pj = null;
  try { pj = JSON.parse(await readFile(path.join(dir, 'package.json'), 'utf8')); } catch (e) { pj = { error: String(e.code ?? e) }; }
  let files = [];
  try {
    files = (await readdir(dir)).filter((f) => /^(LICENSE|LICENCE|COPYING|NOTICE)/i.test(f)).sort();
  } catch (e) { files = [`ERR:${e.code ?? e}`]; }
  const licHashes = {};
  for (const f of files.filter((f) => !f.startsWith('ERR:'))) {
    const buf = await readFile(path.join(dir, f));
    licHashes[f] = { bytes: buf.length, sha256: createHash('sha256').update(buf).digest('hex') };
  }
  rows.push({
    key,
    name: key.split('node_modules/').filter(Boolean).pop(),
    installedVersion: pj.version ?? null,
    installedLicense: pj.license ?? null,
    installedLicenseFieldType: typeof pj.license,
    lockedVersion: locked.version,
    lockedLicense: locked.license ?? null,
    dev: locked.dev === true,
    licenseFiles: licHashes,
    repo: pj.repository ?? null,
    homepage: pj.homepage ?? null,
    versionMatch: pj.version === locked.version,
    licenseMatch: (typeof pj.license === 'string' ? pj.license : JSON.stringify(pj.license)) === (locked.license ?? null),
    engines: pj.engines ?? null,
  });
}
await writeFile(path.join(outDir, 'node-modules-license-crosscheck.json'), JSON.stringify(rows, null, 2) + '\n', 'utf8');
for (const r of rows) {
  console.log(`${r.key} | installed=${r.installedVersion} lock=${r.lockedVersion} vMatch=${r.versionMatch} | license=${r.installedLicense} lock=${r.lockedLicense} lMatch=${r.licenseMatch} | files=${Object.keys(r.licenseFiles).join(',') || '-'}`);
}
