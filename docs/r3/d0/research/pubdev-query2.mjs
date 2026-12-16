// Scratch: targeted pub.dev metadata for additional Office/RTF candidates
// surfaced by pub.dev search.
import { writeFile, mkdir } from 'node:fs/promises';
import path from 'node:path';

const outDir = path.resolve(process.argv[2]);
await mkdir(outDir, { recursive: true });
const candidates = ['quds_office_engine', 'rtf', 'open_xml', 'excel_plus', 'excel_community', 'panthalassa_parsers', 'quill_delta_docx', 'essential_xlsx', 'flutter_deck_pptx_export', 'neo_office_core_types', 'tessera_xlsx'];
const summary = [];
for (const name of candidates) {
  const row = { name };
  try {
    const r = await fetch(`https://pub.dev/api/packages/${encodeURIComponent(name)}`, { signal: AbortSignal.timeout(20000) });
    if (!r.ok) { row.httpStatus = r.status; summary.push(row); console.log(`${name} | HTTP ${r.status}`); continue; }
    const data = await r.json();
    const latest = data.latest;
    row.latestVersion = latest.version;
    row.latestPublished = latest.published;
    row.description = latest.pubspec.description ?? null;
    row.dependencies = latest.pubspec.dependencies ?? null;
    row.environment = latest.pubspec.environment ?? null;
    row.homepage = latest.pubspec.homepage ?? null;
    row.repository = latest.pubspec.repository ?? null;
    try {
      const s = await fetch(`https://pub.dev/api/packages/${encodeURIComponent(name)}/score`, { signal: AbortSignal.timeout(20000) });
      if (s.ok) {
        const score = await s.json();
        row.likeCount = score.likeCount ?? null;
        row.grantedPoints = score.grantedPoints ?? null;
        row.tags = score.tags ?? [];
      }
    } catch (_) {}
    await writeFile(path.join(outDir, `${name}.json`), JSON.stringify(data, null, 2) + '\n', 'utf8');
    const lic = (row.tags ?? []).filter((t) => t.startsWith('license:'));
    console.log(`${name} | ${row.latestVersion} | ${row.latestPublished?.slice(0, 10)} | lic=${lic.join(',')} | likes=${row.likeCount} | pts=${row.grantedPoints} | deps=${JSON.stringify(row.dependencies ?? {})}`);
  } catch (e) {
    row.error = String(e?.message ?? e);
    console.log(`${name} | ERROR ${row.error}`);
  }
  summary.push(row);
  await new Promise((r) => setTimeout(r, 250));
}
await writeFile(path.join(outDir, 'summary2.json'), JSON.stringify(summary, null, 2) + '\n', 'utf8');
