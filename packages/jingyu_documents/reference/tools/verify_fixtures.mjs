#!/usr/bin/env node
// Verifies every reference fixture against the Work Modes browser engine
// (docs/plugins/samples/work-modes/src/engine.js) and the golden samples.
//
// Usage (from anywhere, Node >= 22):
//   node packages/jingyu_documents/reference/tools/verify_fixtures.mjs
//
// Requirements: the work-modes dependencies must be installed
// (docs/plugins/samples/work-modes/node_modules, e.g. npm ci --ignore-scripts).
// This script never writes into the repository; it only reads fixtures and
// compares engine.js behavior against the recorded expectations.
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs';
import { createRequire } from 'node:module';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const REF = path.resolve(HERE, '..');
const REPO = path.resolve(REF, '..', '..', '..');
const WM = path.join(REPO, 'docs', 'plugins', 'samples', 'work-modes');
const engine = await import(pathToFileURL(path.join(WM, 'src', 'engine.js')).href);
const require = createRequire(path.join(WM, 'package.json'));
const JSZip = require('jszip');
const XLSX = require('xlsx');

const readJson = (name) => JSON.parse(fs.readFileSync(path.join(REF, name), 'utf8'));
const readSample = (rel) => new Uint8Array(fs.readFileSync(path.join(REF, rel)));

// ---------------------------------------------------------------------------
// Sentinels ($repeat / $repeatList) used to keep repetitive IR small.
// ---------------------------------------------------------------------------
function expand(value) {
  if (Array.isArray(value)) return value.map(expand);
  if (value && typeof value === 'object') {
    const keys = Object.keys(value);
    if (keys.length === 1 && keys[0] === '$repeat') {
      const { text, count, prefix = '', suffix = '' } = value.$repeat;
      assert.equal(typeof text, 'string');
      assert.ok(Number.isInteger(count) && count >= 0);
      return prefix + text.repeat(count) + suffix;
    }
    if (keys.length === 1 && keys[0] === '$repeatList') {
      const { item, count } = value.$repeatList;
      assert.ok(Number.isInteger(count) && count >= 0);
      const expandedItem = expand(item);
      return Array.from({ length: count }, () => structuredClone(expandedItem));
    }
    const out = {};
    for (const key of keys) out[key] = expand(value[key]);
    return out;
  }
  return value;
}

const pad = (n, width) => String(n).padStart(width, '0');
const totals = { checks: 0, pass: 0, fail: 0 };
const failures = [];
function check(label, fn) {
  totals.checks += 1;
  try {
    fn();
    totals.pass += 1;
  } catch (error) {
    totals.fail += 1;
    failures.push(`${label}: ${error.message.split('\n')[0]}`);
  }
}
async function checkAsync(label, fn) {
  totals.checks += 1;
  try {
    await fn();
    totals.pass += 1;
  } catch (error) {
    totals.fail += 1;
    failures.push(`${label}: ${error.message.split('\n')[0]}`);
  }
}

function capture(fn) {
  try {
    const value = fn();
    return { threw: false, value };
  } catch (error) {
    return { threw: true, name: error?.constructor?.name, message: error?.message };
  }
}
async function captureAsync(fn) {
  try {
    const value = await fn();
    return { threw: false, value };
  } catch (error) {
    return { threw: true, name: error?.constructor?.name, message: error?.message };
  }
}
function assertThrown(r, expected, label) {
  assert.ok(r.threw, `${label}: expected ${expected.name}(${expected.message}), but call succeeded`);
  assert.equal(r.name, expected.name, `${label}: error class`);
  assert.equal(r.message, expected.message, `${label}: error message`);
}

// ---------------------------------------------------------------------------
// 1. ir-samples.json: minimal/full accepted samples
// ---------------------------------------------------------------------------
function verifyIrSamples() {
  const file = readJson('ir-samples.json');
  const formats = { docx: 0, xlsx: 0, pptx: 0 };
  for (const sample of file.samples) {
    formats[sample.format] += 1;
    check(`ir-samples/${sample.id} validates`, () => {
      const ir = expand(sample.ir);
      const returned = engine.validateDocumentIr(ir);
      assert.equal(returned, ir, 'validateDocumentIr must return the same input reference');
      assert.equal(sample.ir.kind, sample.format);
    });
  }
  assert.deepEqual(Object.keys(formats), ['docx', 'xlsx', 'pptx']);
  for (const format of Object.keys(formats)) {
    assert.ok(file.samples.some((s) => s.format === format && s.tier === 'minimal'), `${format} minimal`);
    assert.ok(file.samples.some((s) => s.format === format && s.tier === 'full'), `${format} full`);
  }
  return file;
}

// ---------------------------------------------------------------------------
// 2. validation-cases.json: every validateDocumentIr accept/reject case
// ---------------------------------------------------------------------------
function verifyValidationCases() {
  const file = readJson('validation-cases.json');
  const seen = new Set();
  for (const c of file.cases) {
    assert.ok(!seen.has(c.id), `duplicate case id ${c.id}`);
    seen.add(c.id);
    check(`validation/${c.id}`, () => {
      const input = expand(c.input);
      const r = capture(() => engine.validateDocumentIr(input));
      if (c.expect === 'accept') {
        assert.ok(!r.threw, `unexpected ${r.name}: ${r.message}`);
        assert.equal(r.value, input, 'must return the same input reference');
      } else {
        assertThrown(r, c.error, c.id);
      }
    });
  }
  return file;
}

// ---------------------------------------------------------------------------
// 3. preview-cases.json: buildWorkbookPreviewModel
// ---------------------------------------------------------------------------
function verifyPreviewCases() {
  const file = readJson('preview-cases.json');
  const seen = new Set();
  for (const c of file.cases) {
    assert.ok(!seen.has(c.id), `duplicate preview case id ${c.id}`);
    seen.add(c.id);
    check(`preview/${c.id}`, () => {
      const input = expand(c.input);
      const r = capture(() => engine.buildWorkbookPreviewModel(input));
      if (c.expect === 'reject') {
        assertThrown(r, c.error, c.id);
        return;
      }
      assert.ok(!r.threw, `unexpected ${r.name}: ${r.message}`);
      const model = r.value;
      assert.deepStrictEqual(model, expand(c.output));
      // Documented clone/identity semantics: fresh model, sheets, rows and
      // formula objects; primitive cells/names are shared.
      assert.notEqual(model, input, 'model must be a new object');
      assert.notEqual(model.sheets, input.sheets, 'sheets must be a new array');
      assert.ok(!Object.hasOwn(model, 'html'), 'model must not carry an html field');
      assert.deepEqual(Object.keys(model).sort(), ['kind', 'schemaVersion', 'sheets']);
      input.sheets.forEach((sheet, si) => {
        assert.notEqual(model.sheets[si], sheet);
        assert.deepEqual(Object.keys(model.sheets[si]).sort(), ['name', 'rows']);
        sheet.rows.forEach((row, ri) => {
          assert.notEqual(model.sheets[si].rows[ri], row);
          row.forEach((cell, ci) => {
            if (cell && typeof cell === 'object') {
              assert.notEqual(model.sheets[si].rows[ri][ci], cell, 'formula object must be a fresh copy');
            }
          });
        });
      });
    });
  }
  return file;
}

// ---------------------------------------------------------------------------
// 4. operations (readWorkbook / updateWorkbookCell / patchDocxTemplate /
//    generateOfficeDocument) and ZIP safety; implemented below.
// ---------------------------------------------------------------------------
const samplesManifest = fs.existsSync(path.join(REF, 'sample-manifest.json')) ? readJson('sample-manifest.json') : null;

function samplePath(rel) {
  assert.ok(rel.startsWith('samples/'), `sample path must be relative to reference/: ${rel}`);
  return path.join(REF, rel);
}

// Builders for synthetic byte inputs. Recipes are declarative JSON; the
// recipe interpreter below is reference-only (Dart tests synthesize the
// equivalent package with their own ZIP library).
function textOf(spec) {
  if (typeof spec === 'string') return spec;
  if (spec && typeof spec === 'object' && 'repeat' in spec) {
    const { repeat, prefix = '', suffix = '' } = spec;
    return prefix + repeat.text.repeat(repeat.count) + suffix;
  }
  if (spec && typeof spec === 'object' && 'sampleEntry' in spec) {
    return spec.prefix + spec.sampleEntry + spec.suffix;
  }
  throw new Error(`unsupported text spec ${JSON.stringify(spec)}`);
}

async function buildZipBytes(recipe) {
  const zip = new JSZip();
  const compression = recipe.compression || 'DEFLATE';
  for (const folder of recipe.folders || []) zip.folder(folder);
  for (const entry of recipe.entries || []) {
    if (entry.folder) zip.folder(entry.name);
    else zip.file(entry.name, textOf(entry.content), entry.options || {});
  }
  if (recipe.addFiles) {
    const add = recipe.addFiles;
    for (let i = 0; i < add.count; i += 1) zip.file(`${add.prefix}${i}${add.suffix}`, textOf(add.content ?? 'x'));
  }
  const out = await zip.generateAsync({ type: 'uint8array', compression });
  return new Uint8Array(out);
}

async function loadZip(bytes) {
  return JSZip.loadAsync(bytes);
}

async function buildZipPatchSample(recipe) {
  const source = recipe.sampleBytes ? await buildBytes(recipe.sampleBytes) : readSample(recipe.sample);
  const zip = await JSZip.loadAsync(source);
  for (const op of recipe.ops || []) {
    const entry = zip.file(op.entry);
    if (!entry) throw new Error(`recipe: entry not found ${op.entry}`);
    let text = await entry.async('string');
    if (op.regex !== undefined) {
      const regex = new RegExp(op.regex, op.flags || '');
      if (op.replace === undefined) {
        assert.match(text, regex, `recipe regex did not match in ${op.entry}`);
      } else {
        const replacement = textOf(op.replace);
        const next = text.replace(regex, () => replacement);
        assert.notEqual(next, text, `recipe regex replaced nothing in ${op.entry}`);
        text = next;
      }
    } else if (op.find !== undefined) {
      assert.ok(text.includes(op.find), `recipe find not found in ${op.entry}: ${op.find.slice(0, 60)}`);
      text = text.split(op.find).join(textOf(op.replace ?? ''));
    } else {
      throw new Error('recipe op needs regex or find');
    }
    zip.file(op.entry, text);
  }
  for (const adding of recipe.addFiles || []) {
    for (let i = 0; i < adding.count; i += 1) {
      zip.file(`${adding.prefix}${i}${adding.suffix}`, textOf(adding.content ?? 'x'));
    }
  }
  for (const entry of recipe.addEntries || []) {
    if (entry.folder) zip.folder(entry.name);
    else zip.file(entry.name, textOf(entry.content));
  }
  for (const removing of recipe.removeEntries || []) {
    zip.remove(removing);
  }
  return new Uint8Array(await zip.generateAsync({ type: 'uint8array', compression: recipe.compression || 'DEFLATE' }));
}

async function sheetjsWorkbookBytes(recipe) {
  const wb = XLSX.utils.book_new();
  for (const sheet of recipe.sheets) {
    const ws = {};
    if (sheet.ref) ws['!ref'] = sheet.ref;
    for (const cell of sheet.cells || []) {
      ws[cell.r] = { t: cell.t ?? 's', v: cell.v };
      if (cell.f !== undefined) ws[cell.r].f = cell.f;
      if (cell.w !== undefined) ws[cell.r].w = cell.w;
    }
    if (!ws['!ref']) {
      const refs = (sheet.cells || []).map((c) => c.r);
      ws['!ref'] = refs.length ? refs[0] + ':' + refs[refs.length - 1] : 'A1';
    }
    XLSX.utils.book_append_sheet(wb, ws, sheet.name);
  }
  return new Uint8Array(XLSX.write(wb, { type: 'array', bookType: 'xlsx', compression: true }));
}

async function buildBytes(spec) {
  const recipe = typeof spec === 'string' ? { builder: 'sample', path: spec } : spec;
  switch (recipe.builder) {
    case 'sample': return readSample(recipe.path);
    case 'bufferSample': {
      const bytes = readSample(recipe.path);
      return Buffer.from(bytes.buffer, bytes.byteOffset, bytes.byteLength);
    }
    case 'empty': return new Uint8Array(0);
    case 'nonUint8': return recipe.value ?? 'x';
    case 'zeros': return new Uint8Array(recipe.length).fill(recipe.fill ?? 0);
    case 'garbage': return new Uint8Array(recipe.bytes ?? [1, 2, 3, 4, 5]);
    case 'zip': return buildZipBytes(recipe);
    case 'zipPatchSample': return buildZipPatchSample(recipe);
    case 'zipExtendSample': {
      const zip = await JSZip.loadAsync(readSample(recipe.sample));
      const add = recipe.addFiles;
      if (add) {
        for (let i = 0; i < add.count; i += 1) zip.file(`${add.prefix}${i}${add.suffix}`, textOf(add.content ?? 'x'));
      }
      for (const entry of recipe.addEntries || []) {
        if (entry.folder) zip.folder(entry.name);
        else zip.file(entry.name, textOf(entry.content));
      }
      for (const entry of recipe.removeEntries || []) zip.remove(entry);
      return new Uint8Array(await zip.generateAsync({ type: 'uint8array', compression: 'DEFLATE' }));
    }
    case 'sheetjs-workbook': return sheetjsWorkbookBytes(recipe);
    default: throw new Error(`unknown bytes builder ${recipe.builder}`);
  }
}

async function entryCount(bytes) {
  return Object.keys((await JSZip.loadAsync(bytes)).files).length;
}

async function readPart(bytes, part) {
  const zip = await JSZip.loadAsync(bytes);
  const entry = zip.file(part);
  if (!entry) throw new Error(`part not found: ${part}`);
  return entry.async('string');
}

function runChecks(label, bytes, checks = []) {
  let zipPromise;
  const getZip = () => (zipPromise ??= JSZip.loadAsync(bytes));
  return (async () => {
    for (const rule of checks) {
      if (rule.kind === 'partContains') {
        const text = await readPart(bytes, rule.part);
        assert.ok(text.includes(rule.value), `${label}: ${rule.part} must contain ${JSON.stringify(rule.value.slice(0, 120))}`);
      } else if (rule.kind === 'partNotContains') {
        const text = await readPart(bytes, rule.part);
        assert.ok(!text.includes(rule.value), `${label}: ${rule.part} must NOT contain ${JSON.stringify(rule.value.slice(0, 120))}`);
      } else if (rule.kind === 'partMatches') {
        const text = await readPart(bytes, rule.part);
        assert.match(text, new RegExp(rule.regex, rule.flags || ''), `${label}: ${rule.part} must match ${rule.regex}`);
      } else if (rule.kind === 'partAbsent') {
        const zip = await getZip();
        assert.equal(zip.file(rule.part), null, `${label}: ${rule.part} must be absent`);
      } else if (rule.kind === 'partPresent') {
        const zip = await getZip();
        assert.ok(zip.file(rule.part), `${label}: ${rule.part} must be present`);
      } else if (rule.kind === 'noPartContains') {
        const zip = await getZip();
        for (const [name, entry] of Object.entries(zip.files)) {
          if (entry.dir) continue;
          const text = await entry.async('string');
          assert.ok(!text.includes(rule.value), `${label}: ${name} must NOT contain ${JSON.stringify(rule.value)}`);
        }
      } else if (rule.kind === 'docxParagraphTexts') {
        const part = rule.part || 'word/document.xml';
        const xml = await readPart(bytes, part);
        const decoded = (s) => s
          .replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&quot;/g, '"')
          .replace(/&apos;/g, "'").replace(/&amp;/g, '&');
        const paragraphs = [...xml.matchAll(/<w:p(?:\s[^>]*)?>([\s\S]*?)<\/w:p>/g)].map((m) =>
          [...m[1].matchAll(/<w:t(?:\s[^>]*)?>([^<]*)<\/w:t>/g)].map((t) => decoded(t[1])).join(''));
        assert.deepStrictEqual(paragraphs, rule.texts, `${label}: ${part} paragraph texts`);
      } else if (rule.kind === 'entryCount') {
        const zip = await getZip();
        assert.equal(Object.keys(zip.files).length, rule.count, `${label}: entry count`);
      } else {
        throw new Error(`unknown check kind ${rule.kind}`);
      }
    }
  })();
}

async function checkAccept(label, c, run) {
  const outcome = await captureAsync(run);
  if (c.expect === 'reject') {
    assertThrown(outcome, c.error, label);
    return;
  }
  assert.ok(!outcome.threw, `${label}: unexpected ${outcome.name}: ${outcome.message}`);
  if (c.assertUint8Array) assert.ok(outcome.value instanceof Uint8Array, `${label}: result must be a Uint8Array`);
  if (c.expectedReadBack !== undefined) {
    const readBack = await engine.readWorkbook(outcome.value);
    assert.deepStrictEqual(readBack, expand(c.expectedReadBack), `${label}: readBack`);
  }
  if (c.expectedReadBackRows !== undefined) {
    const readBack = await engine.readWorkbook(outcome.value);
    assert.deepStrictEqual(readBack.sheets[0].rows, expand(c.expectedReadBackRows), `${label}: readBack rows`);
  }
  if (c.checks) await runChecks(label, outcome.value, c.checks);
  if (c.expectedShape) {
    const rows = outcome.value.sheets[0].rows;
    assert.equal(rows.length, c.expectedShape.rows, `${label}: shape rows`);
    for (const row of rows) assert.equal(row.length, c.expectedShape.cols, `${label}: shape cols`);
  }
  if (c.expectedOutput !== undefined) {
    assert.deepStrictEqual(outcome.value, expand(c.expectedOutput), `${label}: output`);
  }
}

async function verifyOperationFile(fileName) {
  const file = readJson(fileName);
  const seen = new Set();
  for (const c of file.cases) {
    assert.ok(!seen.has(c.id), `duplicate case id ${c.id}`);
    seen.add(c.id);
    await checkAsync(`${fileName.replace('.json', '')}/${c.id}`, async () => {
      if (c.api === 'generateOfficeDocument') {
        await checkAccept(c.id, c, () => engine.generateOfficeDocument(expand(c.input)));
        return;
      }
      const bytes = await buildBytes(c.input.bytes);
      if (c.expectedInputEntries !== undefined) {
        const actual = await entryCount(bytes);
        assert.equal(actual, c.expectedInputEntries, `${c.id}: input entry count`);
      }
      switch (c.api) {
        case 'readWorkbook':
          await checkAccept(c.id, c, () => engine.readWorkbook(bytes));
          break;
        case 'updateWorkbookCell':
          await checkAccept(c.id, c, () => engine.updateWorkbookCell(bytes, expand(c.input.sheetName), expand(c.input.address), expand(c.input.value)));
          break;
        case 'patchDocxTemplate':
          await checkAccept(c.id, c, () => engine.patchDocxTemplate(bytes, expand(c.input.values)));
          break;
        default:
          throw new Error(`unknown api ${c.api}`);
      }
    });
  }
  return file;
}

// ---------------------------------------------------------------------------
// 5. js-value-cases.json: expressions that need undefined / NaN / Infinity /
//    sparse arrays / explicit undefined keys / Buffer / ArrayBuffer.
// ---------------------------------------------------------------------------
async function verifyJsOnlyCases() {
  const file = readJson('js-value-cases.json');
  const seen = new Set();
  for (const c of file.cases) {
    assert.ok(!seen.has(c.id), `duplicate js-only case id ${c.id}`);
    seen.add(c.id);
    await checkAsync(`js-only/${c.id}`, async () => {
      const fn = new Function('engine', 'bytes', 'Buffer', `return (${c.expression});`);
      const outcome = await captureAsync(() => fn(engine, (rel) => readSample(rel), Buffer));
      if (c.expect === 'reject') {
        assertThrown(outcome, c.error, c.id);
      } else {
        assert.ok(!outcome.threw, `unexpected ${outcome.name}: ${outcome.message}`);
        if (c.expectedJson !== undefined) {
          assert.deepStrictEqual(JSON.parse(JSON.stringify(outcome.value)), expand(c.expectedJson), `${c.id}: JSON value`);
        }
      }
    });
  }
  return file;
}

// ---------------------------------------------------------------------------
// 5. golden samples + manifest
// ---------------------------------------------------------------------------
async function verifySamples() {
  if (!samplesManifest) return { checked: 0, skipped: true };
  const manifest = samplesManifest;
  for (const sample of manifest.samples) {
    await checkAsync(`sample/${sample.id}`, async () => {
      const bytes = readSample(sample.path);
      const hash = crypto.createHash('sha256').update(bytes).digest('hex');
      assert.equal(hash, sample.sha256, 'stored sample sha256');
      assert.ok(bytes.length > 0);
      if (sample.deterministic === false) {
        // Timestamped metadata: document the nondeterministic entries/fields.
        assert.ok(sample.nondeterministicParts.length > 0);
      }
      await runChecks(`sample/${sample.id}`, bytes, sample.checks || []);
      if (sample.expectedReadBack !== undefined) {
        assert.deepStrictEqual(await engine.readWorkbook(bytes), expand(sample.expectedReadBack), `${sample.id}: readBack`);
      }
      if (sample.writeCheck) {
        const ir = expand(readJson('ir-samples.json').samples.find((s) => s.id === sample.writeCheck.irSample).ir);
        const generated = new Uint8Array(await engine.generateOfficeDocument(ir));
        const generatedZip = await JSZip.loadAsync(generated);
        const storedZip = await JSZip.loadAsync(bytes);
        for (const part of sample.writeCheck.sameParts || []) {
          assert.ok(generatedZip.file(part) && storedZip.file(part), `${sample.id}: part ${part}`);
          const a = await generatedZip.file(part).async('nodebuffer');
          const b = await storedZip.file(part).async('nodebuffer');
          assert.equal(Buffer.compare(a, b), 0, `${sample.id}: generated ${part} must equal stored sample`);
        }
        for (const part of sample.writeCheck.ignoreParts || []) {
          assert.ok(generatedZip.file(part), `${sample.id}: generated part ${part}`);
        }
      }
    });
  }
  return { checked: manifest.samples.length };
}

// ---------------------------------------------------------------------------
// main
// ---------------------------------------------------------------------------
const only = process.argv[2];
let irSamples = null;
if (!only || only === 'core' || only === 'all') {
  irSamples = verifyIrSamples();
  verifyValidationCases();
  verifyPreviewCases();
  await verifyJsOnlyCases();
}
for (const name of ['operation-cases.json', 'zip-safety-cases.json']) {
  if ((!only || only === 'operations' || only === 'all') && fs.existsSync(path.join(REF, name))) {
    await verifyOperationFile(name);
  }
}
if ((!only || only === 'operations' || only === 'all') && samplesManifest) {
  await verifySamples();
}

if (irSamples) {
  // Accepted-sample sanity: all three Office kinds, minimal + full tiers.
  for (const format of ['docx', 'xlsx', 'pptx']) {
    assert.ok(irSamples.samples.some((s) => s.format === format && s.tier === 'minimal'));
    assert.ok(irSamples.samples.some((s) => s.format === format && s.tier === 'full'));
  }
}
console.log(`fixtures verified against engine.js: ${totals.pass}/${totals.checks} checks passed, ${totals.fail} failed`);
for (const line of failures) console.log(`  FAIL ${line}`);
if (totals.fail > 0) process.exitCode = 1;
