// Scratch: query pub.dev API for Dart candidate packages, recording versions,
// publish dates, licenses (from score tags), dependencies and archive URLs.
import { writeFile, mkdir } from 'node:fs/promises';
import path from 'node:path';

const outDir = path.resolve(process.argv[2]);
await mkdir(outDir, { recursive: true });
const candidates = [
  'archive', 'xml', 'html', 'markdown', 'excel', 'spreadsheet_decoder',
  'docx_template', 'docx', 'pdf', 'crypto', 'image', 'pptx', 'pptxgen',
  'office', 'word', 'docx_creator', 'openxml', 'ooxml', 'spire_doc',
  'syncfusion_flutter_docx', 'syncfusion_flutter_xlsio', 'syncfusion_flutter_pdf',
  'excel_reader', 'xlsx', 'sheet', 'markdown_widget', 'flutter_markdown',
];
const summary = [];
for (const name of candidates) {
  const row = { name };
  try {
    const r = await fetch(`https://pub.dev/api/packages/${encodeURIComponent(name)}`, { signal: AbortSignal.timeout(20000) });
    if (!r.ok) { row.httpStatus = r.status; summary.push(row); continue; }
    const data = await r.json();
    const latest = data.latest;
    row.latestVersion = latest.version;
    row.latestPublished = latest.published;
    row.pubspecLicense = latest.pubspec.license ?? null;
    row.description = latest.pubspec.description ?? null;
    row.homepage = latest.pubspec.homepage ?? null;
    row.repository = latest.pubspec.repository ?? null;
    row.sdk = latest.pubspec.environment ?? null;
    row.dependencies = latest.pubspec.dependencies ?? null;
    row.archiveUrl = latest.archive_url ?? null;
    row.archiveSha256 = latest.archive_sha256 ?? null;
    row.versionCount = data.versions?.length ?? null;
    row.versions = (data.versions ?? []).slice(-6).map((v) => ({ version: v.version, published: v.published }));
    try {
      const s = await fetch(`https://pub.dev/api/packages/${encodeURIComponent(name)}/score`, { signal: AbortSignal.timeout(20000) });
      if (s.ok) {
        const score = await s.json();
        row.score = { likeCount: score.likeCount, popularityScore: score.popularityScore, grantedPoints: score.grantedPoints, maxPoints: score.maxPoints, tags: score.tags };
      }
    } catch (e) { row.scoreError = String(e); }
    await writeFile(path.join(outDir, `${name}.json`), JSON.stringify(data, null, 2) + '\n', 'utf8');
    await writeFile(path.join(outDir, `${name}.score.json`), JSON.stringify(row.score ?? {}, null, 2) + '\n', 'utf8');
  } catch (e) {
    row.error = String(e?.message ?? e);
  }
  summary.push(row);
  console.log(`${row.name} | ${row.latestVersion ?? '-'} | ${row.latestPublished ?? '-'} | license=${row.pubspecLicense ?? '-'} | deps=${JSON.stringify(row.dependencies ?? {})} | ${row.error ?? row.httpStatus ?? 'ok'}`);
  await new Promise((r) => setTimeout(r, 250));
}
await writeFile(path.join(outDir, 'summary.json'), JSON.stringify(summary, null, 2) + '\n', 'utf8');
