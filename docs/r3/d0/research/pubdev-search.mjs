// Scratch: pub.dev package search results for Office format candidates.
import { writeFile, mkdir } from 'node:fs/promises';
import path from 'node:path';

const outDir = path.resolve(process.argv[2]);
await mkdir(outDir, { recursive: true });
const queries = ['pptx', 'powerpoint', 'docx', 'xlsx', 'ooxml', 'spreadsheet', 'excel', 'word document', 'office document'];
const out = {};
for (const q of queries) {
  try {
    const r = await fetch(`https://pub.dev/api/search?q=${encodeURIComponent(q)}`, { signal: AbortSignal.timeout(20000) });
    if (!r.ok) { out[q] = { httpStatus: r.status }; continue; }
    const data = await r.json();
    out[q] = (data.packages ?? []).slice(0, 12).map((p) => p.package);
    console.log(`${q}: ${out[q].join(', ')}`);
  } catch (e) {
    out[q] = { error: String(e?.message ?? e) };
    console.log(`${q}: ERROR ${e?.message ?? e}`);
  }
  await new Promise((r) => setTimeout(r, 300));
}
await writeFile(path.join(outDir, 'search.json'), JSON.stringify(out, null, 2) + '\n', 'utf8');
