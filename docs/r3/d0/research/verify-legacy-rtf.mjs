// Scratch: verify the D0 legacy RTF sample against today's host RTF contract
// (agent_owner_files.dart:390-409): .rtf name, ASCII-only bytes, starts with
// {\rtf1, ends with } and matches the manifest digest. Also checks that the
// \uN? escapes decode to the expected Chinese text.
import { readFile, writeFile } from 'node:fs/promises';
import { createHash } from 'node:crypto';
import path from 'node:path';

const repo = path.resolve(process.argv[2]);
const samplePath = path.join(repo, 'apps/client_flutter/evidence/r3/batch0/D0/samples/legacy.rtf');
const manifestPath = path.join(repo, 'apps/client_flutter/evidence/r3/batch0/D0/manifest.json');
const inputPath = path.join(repo, 'apps/client_flutter/evidence/r3/batch0/D0/inputs/legacy-rtf.json');
const outPath = path.resolve(process.argv[3]);

const bytes = await readFile(samplePath);
const manifest = JSON.parse(await readFile(manifestPath, 'utf8'));
const input = JSON.parse(await readFile(inputPath, 'utf8'));
const entry = manifest.samples.find((s) => s.format === 'rtf');
const sha256 = createHash('sha256').update(bytes).digest('hex');
const header = [0x7b, 0x5c, 0x72, 0x74, 0x66, 0x31];
const hasHeader = bytes.length >= 6 && header.every((b, i) => bytes[i] === b);
const lastByte = bytes[bytes.length - 1];
const nonAscii = [...bytes].filter((b) => b > 0x7f).length;
const text = bytes.toString('ascii');
// Decode signed 16-bit \uN? escapes (RTF \uN uses signed values; these are positive).
const decoded = text.replace(/\\u(-?\d+)\?/g, (_, n) => {
  const v = Number(n) & 0xffff;
  return v > 0x7fff ? String.fromCharCode(v - 0x10000) : String.fromCharCode(v);
});
const escapedCount = (text.match(/\\u-?\d+\?/g) ?? []).length;
const report = {
  path: 'apps/client_flutter/evidence/r3/batch0/D0/samples/legacy.rtf',
  bytes: bytes.length,
  sha256,
  manifestBytes: entry?.bytes ?? null,
  manifestSha256: entry?.sha256 ?? null,
  manifestMatches: entry?.bytes === bytes.length && entry?.sha256 === sha256,
  inputKind: input.kind,
  inputMime: input.mime,
  inputName: input.name,
  nameEndsWithRtf: input.name.toLowerCase().endsWith('.rtf'),
  mimeMatchesHostAllowlist: input.mime === 'application/rtf',
  hasRtf1Header: hasHeader,
  endsWithCloseBrace: lastByte === 0x7d,
  nonAsciiBytes: nonAscii,
  asciiOnly: nonAscii === 0,
  unicodeEscapeCount: escapedCount,
  decodedText: decoded,
  hostContractPass: hasHeader && lastByte === 0x7d && nonAscii === 0 && input.name.toLowerCase().endsWith('.rtf'),
  inputTextEqualsSample: input.text === text,
};
await writeFile(outPath, JSON.stringify(report, null, 2) + '\n', 'utf8');
console.log(JSON.stringify(report, null, 2));
