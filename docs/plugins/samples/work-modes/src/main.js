import { renderAsync } from 'docx-preview';
import {
  buildWorkbookPreviewModel,
  generateOfficeDocument,
} from './engine.js';
import { MODES, composeModePrompt } from './modes.js';

const $ = (selector) => document.querySelector(selector);
const preview = $('#preview');
const status = $('#engine-status');
const studio = $('#document-studio');
const developmentPanel = $('#development-panel');
const registerAction = $('#register-action');
const saveButton = $('#save-document');
const presentButton = $('#present-document');
let activeMode = 'chat';
let activeFormat = 'docx';
let artifact = null;
let generation = 0;
const sdk = window.JingyuPluginBridge && window.JingyuPluginSdk
  ? window.JingyuPluginSdk.createPluginSdk()
  : null;

function clearArtifact(message = '编辑草案后生成；重复生成会应用当前修改。') {
  generation += 1;
  artifact = null;
  saveButton.disabled = true;
  presentButton.disabled = true;
  preview.replaceChildren();
  const empty = document.createElement('div');
  empty.className = 'empty-preview';
  empty.textContent = '还没有文档。选择格式并生成第一份草案。';
  preview.append(empty);
  status.classList.remove('error');
  status.textContent = message;
  for (const button of document.querySelectorAll('[data-generate]')) {
    button.disabled = false;
    button.textContent = `生成 ${{ docx: 'Word', xlsx: 'Excel', pptx: 'PowerPoint' }[button.dataset.generate]} 并预览`;
  }
}

function selectMode(mode) {
  if (!MODES[mode]) return;
  activeMode = mode;
  for (const button of document.querySelectorAll('[data-mode]')) {
    const selected = button.dataset.mode === mode;
    button.classList.toggle('selected', selected);
    button.setAttribute('aria-pressed', String(selected));
  }
  $('#mode-description').textContent = MODES[mode].description;
  $('#skill-text').textContent = composeModePrompt('', mode).trim() || '对话模式不附加任何提示。';
  studio.hidden = mode !== 'work';
  developmentPanel.hidden = mode !== 'development';
  clearArtifact();
}

function selectFormat(format) {
  if (!['docx', 'xlsx', 'pptx'].includes(format)) return;
  activeFormat = format;
  for (const tab of document.querySelectorAll('[data-format]')) {
    tab.setAttribute('aria-selected', String(tab.dataset.format === format));
    $('#panel-docx').hidden = format !== 'docx';
    $('#panel-xlsx').hidden = format !== 'xlsx';
    $('#panel-pptx').hidden = format !== 'pptx';
  }
  clearArtifact();
}

function parseDocx() {
  const paragraphs = $('#docx-body').value.split(/\r?\n/u).filter((line) => line.trim()).map((line) => {
    if (line.startsWith('# ')) return { text: line.slice(2), style: 'heading1' };
    if (line.startsWith('- ')) return { text: line.slice(2), style: 'bullet' };
    return { text: line, style: 'body' };
  });
  return { schemaVersion: 1, kind: 'docx', title: $('#docx-title').value, paragraphs };
}

function parseCell(raw) {
  const value = raw.trim();
  if (value === '') return '';
  if (value.startsWith('=')) return { formula: value.slice(1) };
  if (/^-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?$/u.test(value)) {
    const number = Number(value);
    if (Number.isFinite(number)) return number;
  }
  return raw;
}

function parseXlsx() {
  return {
    schemaVersion: 1,
    kind: 'xlsx',
    sheets: [{
      name: $('#xlsx-sheet').value,
      rows: $('#xlsx-rows').value.split(/\r?\n/u).filter((line) => line.trim()).map((line) => line.split('\t').map(parseCell)),
    }],
  };
}

function parsePptx() {
  const slides = [];
  for (const line of $('#pptx-slides').value.split(/\r?\n/u)) {
    if (line.startsWith('## ')) slides.push({ title: line.slice(3), bullets: [] });
    else if (line.startsWith('- ') && slides.length > 0) slides.at(-1).bullets.push(line.slice(2));
    else if (line.trim()) throw new Error('PPT 每页须以“## 标题”开始，要点须以“- ”开始。');
  }
  return { schemaVersion: 1, kind: 'pptx', slides };
}

function renderWorkbook(ir) {
  const model = buildWorkbookPreviewModel(ir);
  for (const sheet of model.sheets) {
    const title = document.createElement('h3');
    title.className = 'preview-sheet-title';
    title.textContent = sheet.name;
    preview.append(title);
    const table = document.createElement('table');
    const tbody = document.createElement('tbody');
    sheet.rows.forEach((row, rowIndex) => {
      const tr = document.createElement('tr');
      row.forEach((cell) => {
        const node = document.createElement(rowIndex === 0 ? 'th' : 'td');
        if (rowIndex === 0) node.scope = 'col';
        node.textContent = cell && typeof cell === 'object' ? `=${cell.formula}（打开后重算）` : String(cell);
        tr.append(node);
      });
      tbody.append(tr);
    });
    table.append(tbody);
    preview.append(table);
  }
}

function renderPresentation(ir) {
  ir.slides.forEach((slide, index) => {
    const section = document.createElement('section');
    section.className = 'slide-preview';
    section.setAttribute('aria-label', `第${index + 1}页`);
    const title = document.createElement('h3');
    title.textContent = slide.title;
    const list = document.createElement('ul');
    for (const bullet of slide.bullets) {
      const item = document.createElement('li');
      item.textContent = bullet;
      list.append(item);
    }
    section.append(title, list);
    preview.append(section);
  });
}

function setGenerating(button, busy) {
  for (const candidate of document.querySelectorAll('[data-generate]')) candidate.disabled = busy;
  button.textContent = busy ? '正在本地生成…' : `生成 ${{ docx: 'Word', xlsx: 'Excel', pptx: 'PowerPoint' }[activeFormat]} 并预览`;
}

async function generate(button) {
  if (activeMode !== 'work') return;
  const ticket = ++generation;
  setGenerating(button, true);
  status.classList.remove('error');
  status.textContent = '正在本地生成真实 OOXML…';
  try {
    const ir = activeFormat === 'docx' ? parseDocx() : activeFormat === 'xlsx' ? parseXlsx() : parsePptx();
    const bytes = await generateOfficeDocument(ir);
    if (ticket !== generation) return;
    // The bytes are the deliverable. A renderer failure must never discard them
    // or disable saving an otherwise valid document.
    artifact = Object.freeze({ kind: activeFormat.toUpperCase(), bytes, ir });
    saveButton.disabled = sdk === null;
    presentButton.disabled = sdk === null;
    try {
      preview.replaceChildren();
      if (activeFormat === 'docx') {
        await renderAsync(bytes, preview, null, {
          className: 'docx', inWrapper: true, ignoreWidth: false, ignoreHeight: true,
          ignoreFonts: false, breakPages: false, experimental: false,
          renderHeaders: false, renderFooters: false, renderFootnotes: false, renderEndnotes: false,
          useBase64URL: true,
        });
      } else if (activeFormat === 'xlsx') renderWorkbook(ir);
      else renderPresentation(ir);
      if (ticket !== generation) return;
      status.textContent = `已在内存生成 ${artifact.kind}（${(bytes.length / 1024).toFixed(1)} KiB）。当前草案未保存、未发送。`;
    } catch (error) {
      if (ticket !== generation) return;
      status.classList.add('error');
      status.textContent = `已在内存生成 ${artifact.kind}；预览失败，仍可保存真实文档。当前草案未保存、未发送。`;
    }
  } catch (error) {
    if (ticket !== generation) return;
    status.classList.add('error');
    status.textContent = `生成失败：${error instanceof Error ? error.message : '输入或文档结构不受支持'}`;
  } finally {
    if (ticket === generation) setGenerating(button, false);
  }
}

function bytesToBase64(bytes) {
  let binary = '';
  for (let index = 0; index < bytes.length; index += 8192) {
    binary += String.fromCharCode(...bytes.subarray(index, index + 8192));
  }
  return btoa(binary);
}

function documentName(ir) {
  const raw = ir.kind === 'docx' ? ir.title : ir.kind === 'xlsx' ? ir.sheets[0].name : ir.slides[0].title;
  const stem = raw.replace(/[\\/:\u0000-\u001F\u007F]/gu, '').replace(/^\.+/u, '').trim().slice(0, 80) || '鲸言鲸语文档';
  return `${stem}.${ir.kind}`;
}

function previewLines(ir) {
  if (ir.kind === 'docx') return [ir.title, ...ir.paragraphs.map((item) => `${item.style === 'bullet' ? '• ' : ''}${item.text}`)];
  if (ir.kind === 'xlsx') {
    return ir.sheets.flatMap((sheet) => [
      `工作表：${sheet.name}`,
      ...sheet.rows.map((row) => row.map((cell) => cell && typeof cell === 'object' ? `=${cell.formula}` : String(cell)).join(' · ')),
    ]);
  }
  return ir.slides.flatMap((slide, index) => [
    `第${index + 1}页 · ${slide.title}`,
    ...slide.bullets.map((bullet) => `• ${bullet}`),
  ]);
}

function boundedPreviewLines(ir) {
  const bounded = [];
  let total = 0;
  for (const line of previewLines(ir)) {
    if (bounded.length >= 200 || total >= 16000) break;
    const remaining = 16000 - total;
    const clipped = line.slice(0, remaining);
    bounded.push(clipped);
    total += clipped.length;
  }
  return bounded;
}

function bridgePayload(current, { includePreview = true } = {}) {
  const mime = {
    docx: 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
    xlsx: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
    pptx: 'application/vnd.openxmlformats-officedocument.presentationml.presentation',
  }[current.ir.kind];
  return {
    name: documentName(current.ir), mime, dataBase64: bytesToBase64(current.bytes),
    ...(includePreview ? {
      previewTitle: (current.ir.kind === 'docx' ? current.ir.title : current.ir.kind === 'xlsx' ? current.ir.sheets[0].name : current.ir.slides[0].title).slice(0, 256),
      previewLines: boundedPreviewLines(current.ir),
    } : {}),
  };
}

async function saveArtifact() {
  const current = artifact;
  if (!current || !sdk) return;
  saveButton.disabled = true;
  try {
    if (current.bytes.length > 40 * 1024) {
      status.textContent = '文档超过 40 KiB，请精简内容后再保存。';
      return;
    }
    const saved = await sdk.request('document.save', bridgePayload(current, { includePreview: false }));
    status.textContent = saved === true ? '已通过系统保存对话框保存文档。' : '已取消保存，内存草案仍保留。';
  } catch (_) {
    status.textContent = '文档保存失败，请稍后重试；内存草案仍保留。';
  } finally {
    if (artifact === current) saveButton.disabled = false;
  }
}

async function presentArtifact() {
  const current = artifact;
  if (!current || !sdk) return;
  presentButton.disabled = true;
  try {
    if (current.bytes.length > 40 * 1024) {
      status.textContent = '文档超过 40 KiB，请精简内容后再预览。';
      return;
    }
    const presented = await sdk.request('document.present', bridgePayload(current));
    if (presented === true) {
      status.textContent = '已交给当前私聊进行本机会话预览。';
      await sdk.ui.close();
    } else {
      status.textContent = '当前没有可接收预览的私聊；请先由私聊打开工作台。';
    }
  } catch (_) {
    status.textContent = '会话预览失败，请稍后重试；内存草案仍保留。';
  } finally {
    if (artifact === current) presentButton.disabled = false;
  }
}

saveButton.addEventListener('click', saveArtifact);
presentButton.addEventListener('click', presentArtifact);

for (const button of document.querySelectorAll('[data-mode]')) {
  button.addEventListener('click', () => selectMode(button.dataset.mode));
}
for (const tab of document.querySelectorAll('[data-format]')) {
  tab.addEventListener('click', () => selectFormat(tab.dataset.format));
}
for (const button of document.querySelectorAll('[data-generate]')) {
  button.addEventListener('click', () => generate(button));
}

if (sdk) {
  $('#host-state').textContent = '宿主沙箱已连接';
  registerAction.disabled = false;
  sdk.host.getInfo().then((info) => {
    $('#host-state').textContent = `已连接 · ${info.platform}`;
  }).catch(() => {
    $('#host-state').textContent = '宿主信息不可用';
  });
  registerAction.addEventListener('click', async () => {
    registerAction.disabled = true;
    try {
      await sdk.ui.registerSlot({
        slot: 'conversation.composer.actions', handle: 'work-modes', kind: 'webview',
        entry: 'index.html', title: '模式与文档', order: 10,
      });
      registerAction.textContent = '已注册插件图标（关闭页面后由宿主清理）';
      await sdk.ui.toast('已注册输入区插件图标；当前不是三模式胶囊');
    } catch (_) {
      registerAction.textContent = '注册失败，请检查权限或是否已注册';
    } finally {
      registerAction.disabled = false;
    }
  });
} else {
  $('#host-state').textContent = '浏览器验证 · 无宿主桥';
}

selectMode(activeMode);
selectFormat(activeFormat);
window.addEventListener('pagehide', () => {
  artifact = null;
  generation += 1;
  sdk?.dispose();
});
