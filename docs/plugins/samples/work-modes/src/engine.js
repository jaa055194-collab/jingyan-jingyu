import {
  Document,
  HeadingLevel,
  Packer,
  Paragraph,
  PatchType,
  TextRun,
  patchDocument,
} from 'docx';
import PptxGenJS from 'pptxgenjs';
import JSZip from 'jszip';
import * as XLSX from 'xlsx';

const MAX_TEXT = 50_000;
const MAX_ROWS = 5_000;
const MAX_COLUMNS = 256;
const MAX_SLIDES = 100;

function text(value, field, { allowEmpty = true } = {}) {
  if (typeof value !== 'string' || (!allowEmpty && value.trim() === '')) {
    throw new TypeError(`${field}必须是${allowEmpty ? '' : '非空'}字符串`);
  }
  if (value.length > MAX_TEXT) throw new RangeError(`${field}内容过长`);
  if (/[\u0000-\u0008\u000B\u000C\u000E-\u001F]/u.test(value)) {
    throw new TypeError(`${field}包含不支持的XML控制字符`);
  }
  return value;
}

function finiteInteger(value, field, maximum) {
  if (!Number.isInteger(value) || value < 1 || value > maximum) {
    throw new RangeError(`${field}必须在1至${maximum}之间`);
  }
  return value;
}

function validateDocx(ir) {
  text(ir.title, 'DOCX标题', { allowEmpty: false });
  if (!Array.isArray(ir.paragraphs) || ir.paragraphs.length > 2_000) {
    throw new RangeError('DOCX段落必须是至多2000项的数组');
  }
  for (const paragraph of ir.paragraphs) {
    if (!paragraph || typeof paragraph !== 'object') throw new TypeError('DOCX段落格式无效');
    text(paragraph.text, 'DOCX段落');
    if (!['body', 'heading1', 'bullet'].includes(paragraph.style ?? 'body')) {
      throw new RangeError('DOCX段落样式不受支持');
    }
  }
}

function validateFormula(value) {
  if (!value || typeof value !== 'object' || Array.isArray(value) ||
      Object.keys(value).length !== 1 || typeof value.formula !== 'string') {
    throw new TypeError('单元格只支持文本、有限数字或{formula}对象');
  }
  text(value.formula, '单元格公式', { allowEmpty: false });
}

function validateXlsx(ir) {
  if (!Array.isArray(ir.sheets) || ir.sheets.length < 1 || ir.sheets.length > 16) {
    throw new RangeError('XLSX必须包含1至16个工作表');
  }
  const names = new Set();
  for (const sheet of ir.sheets) {
    if (!sheet || typeof sheet !== 'object') throw new TypeError('工作表格式无效');
    const name = text(sheet.name, '工作表名称', { allowEmpty: false });
    if (name.length > 31 || /[\\/*?:[\]]/u.test(name) || names.has(name)) {
      throw new RangeError('工作表名称重复、过长或包含保留字符');
    }
    names.add(name);
    if (!Array.isArray(sheet.rows) || sheet.rows.length > MAX_ROWS) {
      throw new RangeError('工作表行数超出限制');
    }
    for (const row of sheet.rows) {
      if (!Array.isArray(row) || row.length > MAX_COLUMNS) {
        throw new RangeError('工作表列数超出限制');
      }
      for (const cell of row) {
        if (cell === '' || cell === null || cell === undefined) continue;
        if (typeof cell === 'string') text(cell, '单元格文本');
        else if (typeof cell === 'number') {
          if (!Number.isFinite(cell)) throw new TypeError('单元格数字必须有限');
        } else validateFormula(cell);
      }
    }
  }
}

function validatePptx(ir) {
  if (!Array.isArray(ir.slides) || ir.slides.length < 1) {
    throw new RangeError('PPTX至少一张幻灯片');
  }
  if (ir.slides.length > MAX_SLIDES) throw new RangeError('PPTX幻灯片数量超出限制');
  for (const slide of ir.slides) {
    if (!slide || typeof slide !== 'object') throw new TypeError('幻灯片格式无效');
    text(slide.title, '幻灯片标题', { allowEmpty: false });
    if (!Array.isArray(slide.bullets) || slide.bullets.length > 50) {
      throw new RangeError('幻灯片要点数量超出限制');
    }
    for (const bullet of slide.bullets) text(bullet, '幻灯片要点');
  }
}

export function validateDocumentIr(ir) {
  if (!ir || typeof ir !== 'object' || Array.isArray(ir)) throw new TypeError('文档IR必须是对象');
  if (ir.schemaVersion !== 1) throw new RangeError('文档IR版本不受支持');
  if (!['docx', 'xlsx', 'pptx'].includes(ir.kind)) throw new RangeError('文档类型不受支持');
  const validator = { docx: validateDocx, xlsx: validateXlsx, pptx: validatePptx }[ir.kind];
  validator(ir);
  return ir;
}

function expectKind(ir, kind) {
  validateDocumentIr(ir);
  if (ir.kind !== kind) throw new RangeError(`文档类型不匹配：期望${kind}`);
}

async function createDocx(ir) {
  const children = [
    new Paragraph({
      heading: HeadingLevel.TITLE,
      children: [new TextRun({ text: ir.title, bold: true })],
    }),
    ...ir.paragraphs.map((item) => new Paragraph({
      heading: item.style === 'heading1' ? HeadingLevel.HEADING_1 : undefined,
      bullet: item.style === 'bullet' ? { level: 0 } : undefined,
      children: [new TextRun(item.text)],
    })),
  ];
  const document = new Document({
    creator: 'Jingyu Work Modes Mini Engine',
    title: ir.title,
    description: 'Generated locally from the versioned Work Modes IR.',
    sections: [{ children }],
  });
  const blob = await Packer.toBlob(document);
  return new Uint8Array(await blob.arrayBuffer());
}

function sheetFromRows(rows) {
  const worksheet = {};
  let lastRow = 0;
  let lastColumn = 0;
  rows.forEach((row, rowIndex) => {
    lastRow = Math.max(lastRow, rowIndex);
    row.forEach((cell, columnIndex) => {
      if (cell === '' || cell === null || cell === undefined) return;
      lastColumn = Math.max(lastColumn, columnIndex);
      const address = XLSX.utils.encode_cell({ r: rowIndex, c: columnIndex });
      if (typeof cell === 'string') worksheet[address] = { t: 's', v: cell };
      else if (typeof cell === 'number') worksheet[address] = { t: 'n', v: cell };
      else worksheet[address] = { t: 'n', f: cell.formula };
    });
  });
  worksheet['!ref'] = XLSX.utils.encode_range({
    s: { r: 0, c: 0 },
    e: { r: lastRow, c: lastColumn },
  });
  return worksheet;
}

function workbookFromIr(ir) {
  const workbook = XLSX.utils.book_new();
  for (const sheet of ir.sheets) {
    XLSX.utils.book_append_sheet(workbook, sheetFromRows(sheet.rows), sheet.name);
  }
  return workbook;
}

function workbookBytes(workbook) {
  const output = XLSX.write(workbook, {
    type: 'array',
    bookType: 'xlsx',
    compression: true,
  });
  return output instanceof Uint8Array ? output : new Uint8Array(output);
}

function cellModel(cell) {
  if (!cell) return '';
  if (cell.f !== undefined) return { formula: cell.f };
  if (typeof cell.v === 'string' || typeof cell.v === 'number') return cell.v;
  if (cell.v === undefined || cell.v === null) return '';
  throw new RangeError('工作表包含不受支持的单元格类型');
}

async function assertSafeZipPackage(bytes) {
  const zip = await JSZip.loadAsync(bytes);
  const entries = Object.entries(zip.files);
  if (entries.length > 512) throw new RangeError('OOXML包条目数超出512项限制');
  let total = 0;
  const seen = new Set();
  for (const [name, entry] of entries) {
    const original = typeof entry.unsafeOriginalName === 'string' ? entry.unsafeOriginalName : name;
    const normalized = original.replaceAll('\\', '/');
    if (normalized.startsWith('/') || /^[A-Za-z]:/u.test(normalized) || normalized.split('/').includes('..')) {
      throw new RangeError('OOXML包包含不安全路径');
    }
    const key = name.toLocaleLowerCase('en-US');
    if (seen.has(key)) throw new RangeError('OOXML包包含重复条目');
    seen.add(key);
    const size = entry.dir ? 0 : entry?._data?.uncompressedSize;
    if (!Number.isSafeInteger(size) || size < 0) throw new RangeError('OOXML包条目大小不可读');
    if (size > 16 * 1024 * 1024) throw new RangeError('OOXML包单条解压大小超出16MiB限制');
    total += size;
    if (total > 64 * 1024 * 1024) throw new RangeError('OOXML包总解压大小超出64MiB限制');
  }
  if (bytes.length > 0 && total / bytes.length > 100) throw new RangeError('OOXML包压缩比超出100倍限制');
  return zip;
}

export async function readWorkbook(bytes) {
  if (!(bytes instanceof Uint8Array) || bytes.length === 0 || bytes.length > 16 * 1024 * 1024) {
    throw new RangeError('XLSX字节为空或超出16MiB限制');
  }
  await assertSafeZipPackage(bytes);
  const workbook = XLSX.read(bytes, {
    type: 'array',
    cellFormula: true,
    cellText: false,
    cellDates: false,
  });
  if (workbook.SheetNames.length < 1 || workbook.SheetNames.length > 16) {
    throw new RangeError('工作表数量超出限制');
  }
  const sheets = workbook.SheetNames.map((name) => {
    const worksheet = workbook.Sheets[name];
    const range = worksheet['!ref'] ? XLSX.utils.decode_range(worksheet['!ref']) : { s: { r: 0, c: 0 }, e: { r: 0, c: 0 } };
    if (range.e.r >= MAX_ROWS || range.e.c >= MAX_COLUMNS) throw new RangeError('工作表尺寸超出限制');
    const rows = [];
    for (let rowIndex = range.s.r; rowIndex <= range.e.r; rowIndex += 1) {
      const row = [];
      for (let columnIndex = range.s.c; columnIndex <= range.e.c; columnIndex += 1) {
        row.push(cellModel(worksheet[XLSX.utils.encode_cell({ r: rowIndex, c: columnIndex })]));
      }
      rows.push(row);
    }
    return { name, rows };
  });
  const result = { schemaVersion: 1, kind: 'xlsx', sheets };
  validateDocumentIr(result);
  return result;
}

export async function updateWorkbookCell(bytes, sheetName, address, value) {
  text(sheetName, '工作表名称', { allowEmpty: false });
  if (typeof address !== 'string' || !/^[A-Z]{1,3}[1-9][0-9]*$/u.test(address)) {
    throw new RangeError('单元格地址无效');
  }
  const decoded = XLSX.utils.decode_cell(address);
  if (decoded.r >= MAX_ROWS || decoded.c >= MAX_COLUMNS) throw new RangeError('单元格地址超出限制');
  validateXlsx({ sheets: [{ name: sheetName, rows: [[value]] }] });
  if (!(bytes instanceof Uint8Array) || bytes.length === 0 || bytes.length > 16 * 1024 * 1024) {
    throw new RangeError('XLSX字节为空或超出16MiB限制');
  }
  await assertSafeZipPackage(bytes);
  const workbook = XLSX.read(bytes, { type: 'array', cellFormula: true, cellText: false });
  if (!workbook.SheetNames.includes(sheetName)) throw new RangeError('工作表不存在');
  const worksheet = workbook.Sheets[sheetName];
  if (typeof value === 'string') worksheet[address] = { t: 's', v: value };
  else if (typeof value === 'number') worksheet[address] = { t: 'n', v: value };
  else worksheet[address] = { t: 'n', f: value.formula };
  const range = worksheet['!ref'] ? XLSX.utils.decode_range(worksheet['!ref']) : { s: decoded, e: decoded };
  range.s.r = Math.min(range.s.r, decoded.r);
  range.s.c = Math.min(range.s.c, decoded.c);
  range.e.r = Math.max(range.e.r, decoded.r);
  range.e.c = Math.max(range.e.c, decoded.c);
  worksheet['!ref'] = XLSX.utils.encode_range(range);
  return workbookBytes(workbook);
}

async function createPptx(ir) {
  const presentation = new PptxGenJS();
  presentation.layout = 'LAYOUT_WIDE';
  presentation.author = 'Jingyu Work Modes Mini Engine';
  presentation.company = 'Jingyu';
  presentation.subject = 'Generated locally from the versioned Work Modes IR';
  presentation.title = ir.slides[0].title;
  presentation.lang = 'zh-CN';
  presentation.theme = {
    headFontFace: 'Aptos Display',
    bodyFontFace: 'Aptos',
    lang: 'zh-CN',
  };
  for (const item of ir.slides) {
    const slide = presentation.addSlide();
    slide.background = { color: 'F7F8FA' };
    slide.addText(item.title, {
      x: 0.65, y: 0.55, w: 12, h: 0.7,
      margin: 0, fontSize: 28, bold: true, color: '18212F',
      breakLine: false, fit: 'shrink',
    });
    const runs = item.bullets.map((bullet) => ({
      text: bullet,
      options: { bullet: { indent: 18 }, breakLine: true },
    }));
    if (runs.length > 0) {
      slide.addText(runs, {
        x: 0.85, y: 1.65, w: 11.5, h: 4.8,
        margin: 0.05, fontSize: 20, color: '2E3A48',
        breakLine: false, fit: 'shrink', paraSpaceAfter: 12,
      });
    }
  }
  const output = await presentation.write({ outputType: 'uint8array', compression: true });
  return output instanceof Uint8Array ? output : new Uint8Array(output);
}

export async function patchDocxTemplate(bytes, values) {
  if (!(bytes instanceof Uint8Array) || bytes.length === 0 || bytes.length > 16 * 1024 * 1024) {
    throw new RangeError('DOCX模板字节为空或超出16MiB限制');
  }
  await assertSafeZipPackage(bytes);
  if (!values || typeof values !== 'object' || Array.isArray(values)) {
    throw new TypeError('模板补丁必须是对象');
  }
  const patches = {};
  for (const [key, value] of Object.entries(values)) {
    if (!/^[A-Za-z][A-Za-z0-9_-]{0,63}$/u.test(key)) throw new RangeError('模板占位符名称无效');
    text(value, `模板补丁${key}`);
    patches[key] = { type: PatchType.PARAGRAPH, children: [new TextRun(value)] };
  }
  const output = await patchDocument({
    outputType: 'uint8array',
    data: bytes,
    patches,
    keepOriginalStyles: true,
  });
  return output instanceof Uint8Array ? output : new Uint8Array(output);
}

export async function generateOfficeDocument(ir) {
  validateDocumentIr(ir);
  if (ir.kind === 'docx') return createDocx(ir);
  if (ir.kind === 'xlsx') return workbookBytes(workbookFromIr(ir));
  return createPptx(ir);
}

export function buildWorkbookPreviewModel(ir) {
  expectKind(ir, 'xlsx');
  return {
    schemaVersion: 1,
    kind: 'xlsx',
    sheets: ir.sheets.map((sheet) => ({
      name: sheet.name,
      rows: sheet.rows.map((row) => row.map((cell) => (
        cell && typeof cell === 'object' ? { formula: cell.formula } : cell
      ))),
    })),
  };
}
