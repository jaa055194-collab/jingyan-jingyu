const test = require('node:test');
const assert = require('node:assert/strict');
const JSZip = require('jszip');

async function load() {
  return import('../src/engine.js');
}

function validDocx() {
  return {
    schemaVersion: 1,
    kind: 'docx',
    title: '项目汇报 <Q4> & 风险',
    paragraphs: [
      { text: '目标：完成安卓离线文档。', style: 'heading1' },
      { text: '进展：生成、修改、预览。', style: 'body' },
      { text: '下一步：真机验收。', style: 'bullet' },
    ],
  };
}

function validXlsx() {
  return {
    schemaVersion: 1,
    kind: 'xlsx',
    sheets: [{
      name: '汇报',
      rows: [
        ['事项', '负责人', '进度'],
        ['插件包', '小明', 0.8],
        ['特殊字符 <&>', '小红', 1],
      ],
    }],
  };
}

function validPptx() {
  return {
    schemaVersion: 1,
    kind: 'pptx',
    slides: [
      { title: '项目汇报 <Q4>', bullets: ['目标', '进展 & 风险'] },
      { title: '下一步', bullets: ['真机验收'] },
    ],
  };
}

async function zipText(bytes, path) {
  const zip = await JSZip.loadAsync(bytes);
  const file = zip.file(path);
  assert.ok(file, `${path} should exist`);
  return file.async('string');
}

test('DOCX generation emits a real OOXML package with escaped text', async () => {
  const { generateOfficeDocument } = await load();
  const bytes = await generateOfficeDocument(validDocx());
  const zip = await JSZip.loadAsync(bytes);
  assert.ok(zip.file('[Content_Types].xml'));
  assert.ok(zip.file('_rels/.rels'));
  assert.ok(zip.file('word/document.xml'));
  const xml = await zipText(bytes, 'word/document.xml');
  assert.match(xml, /项目汇报 &lt;Q4&gt; &amp; 风险/);
  assert.doesNotMatch(xml, /<Q4>/);
  assert.equal((await generateOfficeDocument(validDocx())).constructor, Uint8Array);
});

test('DOCX controlled template patches placeholders and escapes replacement text', async () => {
  const { generateOfficeDocument, patchDocxTemplate } = await load();
  const template = validDocx();
  template.paragraphs = [{ text: '{{name}}：{{action}}', style: 'body' }];
  const bytes = await generateOfficeDocument(template);
  const patched = await patchDocxTemplate(bytes, { name: '小明 <&>', action: '提交汇报' });
  const xml = await zipText(patched, 'word/document.xml');
  assert.match(xml, /小明 &lt;&amp;&gt;/);
  assert.match(xml, /提交汇报/);
  assert.doesNotMatch(xml, /\{\{name\}\}|\{\{action\}\}/);
});

test('XLSX generation round trips rows and edits a cell without evaluating formulas', async () => {
  const { generateOfficeDocument, readWorkbook, updateWorkbookCell } = await load();
  const bytes = await generateOfficeDocument(validXlsx());
  const zip = await JSZip.loadAsync(bytes);
  assert.ok(zip.file('[Content_Types].xml'));
  assert.ok(zip.file('xl/workbook.xml'));
  assert.ok(zip.file('xl/worksheets/sheet1.xml'));
  const workbook = await readWorkbook(bytes);
  assert.deepEqual(workbook.sheets[0].rows[1], ['插件包', '小明', 0.8]);
  const changed = await updateWorkbookCell(bytes, '汇报', 'B2', '小丽');
  const reread = await readWorkbook(changed);
  assert.deepEqual(reread.sheets[0].rows[1], ['插件包', '小丽', 0.8]);
});

test('PPTX generation emits slides with escaped title and bullets', async () => {
  const { generateOfficeDocument } = await load();
  const bytes = await generateOfficeDocument(validPptx());
  const zip = await JSZip.loadAsync(bytes);
  assert.ok(zip.file('[Content_Types].xml'));
  assert.ok(zip.file('ppt/presentation.xml'));
  assert.ok(zip.file('ppt/slides/slide1.xml'));
  assert.ok(zip.file('ppt/slides/slide2.xml'));
  const xml = await zipText(bytes, 'ppt/slides/slide1.xml');
  assert.match(xml, /项目汇报 &lt;Q4&gt;/);
  assert.match(xml, /进展 &amp; 风险/);
});

test('IR validation rejects wrong kinds oversized content and unsupported values', async () => {
  const { validateDocumentIr, buildWorkbookPreviewModel } = await load();
  assert.throws(() => buildWorkbookPreviewModel(validDocx()), /不匹配/);
  assert.throws(() => validateDocumentIr({ ...validDocx(), paragraphs: [{ text: 'x'.repeat(50001) }] }), /过长/);
  assert.throws(() => validateDocumentIr({ ...validDocx(), paragraphs: [{ text: 'valid\u0001invalid' }] }), /控制字符/);
  assert.throws(() => validateDocumentIr({ ...validXlsx(), sheets: [{ name: 'x', rows: [[{ html: '<img>' }]] }] }), /单元格/);
  assert.throws(() => validateDocumentIr({ ...validPptx(), slides: [] }), /至少一张/);
});

test('formula text is stored as a formula without a fabricated cached result', async () => {
  const { generateOfficeDocument, readWorkbook } = await load();
  const input = validXlsx();
  input.sheets[0].rows.push(['合计', '', { formula: 'SUM(C2:C3)' }]);
  const bytes = await generateOfficeDocument(input);
  const xml = await zipText(bytes, 'xl/worksheets/sheet1.xml');
  assert.match(xml, /<f>SUM\(C2:C3\)<\/f>/);
  assert.doesNotMatch(xml, /<f>SUM\(C2:C3\)<\/f><v>/);
  const workbook = await readWorkbook(bytes);
  assert.deepEqual(workbook.sheets[0].rows[3][2], { formula: 'SUM(C2:C3)' });
});

test('XLSX reader rejects ZIP bombs and unsafe entry paths before parsing XML', async () => {
  const { readWorkbook } = await load();
  const bomb = new JSZip();
  bomb.file('xl/workbook.xml', '<workbook/>');
  bomb.file('xl/worksheets/sheet1.xml', ' '.repeat(17 * 1024 * 1024));
  const bombBytes = await bomb.generateAsync({ type: 'uint8array', compression: 'DEFLATE' });
  assert.ok(bombBytes.length < 1024 * 1024);
  await assert.rejects(readWorkbook(bombBytes), /解压|16MiB/);

  const traversal = new JSZip();
  traversal.file('../outside.xml', '<xml/>');
  traversal.file('xl/workbook.xml', '<workbook/>');
  const traversalBytes = await traversal.generateAsync({ type: 'uint8array' });
  await assert.rejects(readWorkbook(traversalBytes), /路径/);
});

test('malicious preview text remains plain text in the preview model', async () => {
  const { buildWorkbookPreviewModel } = await load();
  const model = buildWorkbookPreviewModel({
    ...validXlsx(),
    sheets: [{ name: '<img src=x onerror=alert(1)>', rows: [['<script>alert(1)</script>']] }],
  });
  assert.equal(model.sheets[0].name, '<img src=x onerror=alert(1)>');
  assert.equal(model.sheets[0].rows[0][0], '<script>alert(1)</script>');
  assert.equal(Object.hasOwn(model, 'html'), false);
});
