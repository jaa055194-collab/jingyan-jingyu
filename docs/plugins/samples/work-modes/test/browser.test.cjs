const test = require('node:test');
const assert = require('node:assert/strict');
const path = require('node:path');
const { pathToFileURL } = require('node:url');
const { chromium } = require('playwright');

const bundle = path.resolve(__dirname, '../bundle/index.html');

async function withPage(run) {
  const browser = await chromium.launch({
    headless: true,
    channel: process.env.PLAYWRIGHT_CHANNEL || undefined,
  });
  try {
    const page = await browser.newPage({ viewport: { width: 390, height: 844 }, deviceScaleFactor: 1 });
    const errors = [];
    page.on('pageerror', (error) => errors.push(error.message));
    await page.goto(pathToFileURL(bundle).href);
    await run(page);
    assert.deepEqual(errors, []);
  } finally {
    await browser.close();
  }
}

test('mobile workbench defaults to chat and exposes scoped modes', async () => {
  await withPage(async (page) => {
    await page.getByRole('button', { name: '对话模式', exact: true }).waitFor();
    assert.equal(await page.locator('#document-studio').isVisible(), false);
    await page.getByRole('button', { name: '工作模式', exact: true }).click();
    assert.equal(await page.locator('#document-studio').isVisible(), true);
    await page.getByRole('button', { name: '开发模式', exact: true }).click();
    await page.getByText('局部补丁、测试与回滚', { exact: true }).waitFor();
    assert.equal(await page.locator('#document-studio').isVisible(), false);
    await page.getByRole('button', { name: '对话模式', exact: true }).click();
    assert.equal(await page.locator('#document-studio').isVisible(), false);
  });
});

test('DOCX XLSX and PPTX generate real in-memory previews on the mobile page', async () => {
  await withPage(async (page) => {
    await page.getByRole('button', { name: '工作模式', exact: true }).click();
    await page.locator('#docx-title').fill('移动验收 <报告>');
    await page.locator('#docx-body').fill('# 目标\n普通正文\n- 下一步');
    await page.locator('#generate-docx').click();
    await page.locator('#preview').getByText('移动验收 <报告>', { exact: true }).first().waitFor();
    await page.locator('#preview').getByText('普通正文', { exact: true }).waitFor();
    assert.match(await page.locator('#engine-status').textContent(), /已在内存生成.*DOCX/);

    await page.getByRole('tab', { name: 'Excel', exact: true }).click();
    await page.locator('#xlsx-rows').fill('事项\t进度\n插件\t0.8\n<script>alert(1)</script>\t未执行');
    await page.locator('#generate-xlsx').click();
    await page.locator('#preview').getByText('<script>alert(1)</script>', { exact: true }).waitFor();
    assert.equal(await page.locator('#preview script').count(), 0);
    assert.equal(await page.locator('#preview img').count(), 0);

    await page.getByRole('tab', { name: 'PowerPoint', exact: true }).click();
    await page.locator('#pptx-slides').fill('## 项目汇报\n- 目标\n- 进展\n## 下一步\n- 真机验收');
    await page.locator('#generate-pptx').click();
    await page.locator('#preview').getByText('项目汇报', { exact: true }).waitFor();
    await page.locator('#preview').getByText('真机验收', { exact: true }).waitFor();
    assert.match(await page.locator('#engine-status').textContent(), /已在内存生成.*PPTX/);
  });
});

async function installDocumentBridge(page, { rejectDocuments = false } = {}) {
  await page.addInitScript(({ rejectDocuments }) => {
    const listeners = new Set();
    window.__documentBridgeCalls = [];
    window.JingyuPluginBridge = {
      addEventListener(type, listener) { if (type === 'message') listeners.add(listener); },
      removeEventListener(type, listener) { listeners.delete(listener); },
      postMessage(raw) {
        const message = JSON.parse(raw);
        window.__documentBridgeCalls.push(message);
        if (message.id === undefined) return;
        if (rejectDocuments && (message.method === 'document.save' || message.method === 'document.present')) {
          const response = {
            jsonrpc: '2.0', id: message.id,
            error: { code: 'internalError', message: 'synthetic document failure' },
          };
          for (const listener of listeners) listener({ data: JSON.stringify(response) });
          return;
        }
        let result = null;
        if (message.method === 'host.getInfo') {
          result = { bundleId: 'jingyu.work_modes', pluginId: 'jingyu.work_modes.main', platform: 'android', apiVersion: 1 };
        } else if (message.method === 'document.save' || message.method === 'document.present') {
          result = true;
        }
        const response = { jsonrpc: '2.0', id: message.id, result };
        for (const listener of listeners) listener({ data: JSON.stringify(response) });
      },
    };
  }, { rejectDocuments });
}

test('host document bridge saves bytes and presents a bounded local preview', async () => {
  const browser = await chromium.launch({ headless: true, channel: process.env.PLAYWRIGHT_CHANNEL || undefined });
  try {
    const page = await browser.newPage({ viewport: { width: 390, height: 844 } });
    await installDocumentBridge(page);
    await page.goto(pathToFileURL(bundle).href);
    await page.getByRole('button', { name: '工作模式', exact: true }).click();
    await page.locator('#generate-docx').click();
    await page.locator('#save-document').waitFor();
    await page.waitForFunction(() => !document.querySelector('#save-document').disabled);
    await page.locator('#save-document').click();
    await page.waitForFunction(() => window.__documentBridgeCalls.some((call) => call.method === 'document.save'));
    const save = await page.evaluate(() => window.__documentBridgeCalls.find((call) => call.method === 'document.save'));
    assert.match(save.params.name, /\.docx$/);
    assert.match(save.params.mime, /wordprocessingml/);
    assert.ok(save.params.dataBase64.length > 100);
    await page.locator('#present-document').click();
    await page.waitForFunction(() => window.__documentBridgeCalls.some((call) => call.method === 'document.present'));
    const present = await page.evaluate(() => window.__documentBridgeCalls.find((call) => call.method === 'document.present'));
    assert.ok(present.params.previewLines.includes('项目汇报'));
    assert.ok(present.params.dataBase64.length > 100);
    assert.ok(await page.evaluate(() => window.__documentBridgeCalls.some((call) => call.method === 'ui.close')));
  } finally {
    await browser.close();
  }
});

test('document failures stay actionable and payloads respect host bounds', async () => {
  const browser = await chromium.launch({ headless: true, channel: process.env.PLAYWRIGHT_CHANNEL || undefined });
  try {
    const page = await browser.newPage({ viewport: { width: 390, height: 844 } });
    await installDocumentBridge(page, { rejectDocuments: true });
    await page.goto(pathToFileURL(bundle).href);
    await page.getByRole('button', { name: '工作模式', exact: true }).click();
    await page.locator('#docx-title').fill(`报告:${'长'.repeat(300)}`);
    await page.locator('#docx-body').fill(
      Array.from({ length: 201 }, (_, index) => `内容 ${index + 1}`).join('\n'),
    );
    await page.locator('#generate-docx').click();
    await page.locator('#save-document').waitFor();
    await page.waitForFunction(() => !document.querySelector('#save-document').disabled);

    await page.locator('#save-document').click();
    await page.waitForFunction(() => window.__documentBridgeCalls.some((call) => call.method === 'document.save'));
    const save = await page.evaluate(() => window.__documentBridgeCalls.find((call) => call.method === 'document.save'));
    assert.doesNotMatch(save.params.name, /[:\u007F]/u);
    await page.waitForFunction(() => document.querySelector('#engine-status').textContent.match(/文档保存失败/));
    assert.doesNotMatch(await page.locator('#engine-status').textContent(), /宿主不支持/);

    await page.locator('#present-document').click();
    await page.waitForFunction(() => window.__documentBridgeCalls.some((call) => call.method === 'document.present'));
    const present = await page.evaluate(() => window.__documentBridgeCalls.find((call) => call.method === 'document.present'));
    assert.equal(present.params.previewLines.length, 200);
    assert.ok(present.params.previewTitle.length <= 256);
    assert.ok(present.params.previewLines.join('\n').length <= 16000);
    await page.waitForFunction(() => document.querySelector('#engine-status').textContent.match(/会话预览失败/));
    assert.doesNotMatch(await page.locator('#engine-status').textContent(), /宿主不支持/);
  } finally {
    await browser.close();
  }
});

test('preview failure does not discard generated DOCX bytes or block saving', async () => {
  const browser = await chromium.launch({ headless: true, channel: process.env.PLAYWRIGHT_CHANNEL || undefined });
  try {
    const page = await browser.newPage({ viewport: { width: 390, height: 844 } });
    await installDocumentBridge(page);
    await page.addInitScript(() => {
      const original = Element.prototype.replaceChildren;
      Element.prototype.replaceChildren = function (...nodes) {
        if (this.id === 'preview') throw new Error('synthetic preview failure');
        return original.apply(this, nodes);
      };
    });
    await page.goto(pathToFileURL(bundle).href);
    await page.getByRole('button', { name: '工作模式', exact: true }).click();
    await page.locator('#generate-docx').click();
    await page.waitForFunction(() => !document.querySelector('#save-document').disabled);
    assert.match(await page.locator('#engine-status').textContent(), /预览失败.*仍可保存/);
    await page.locator('#save-document').click();
    await page.waitForFunction(() => window.__documentBridgeCalls.some((call) => call.method === 'document.save'));
    const save = await page.evaluate(() => window.__documentBridgeCalls.find((call) => call.method === 'document.save'));
    assert.ok(save.params.dataBase64.length > 100);
    assert.equal(Object.hasOwn(save.params, 'previewLines'), false);
    assert.equal(Object.hasOwn(save.params, 'previewTitle'), false);
  } finally {
    await browser.close();
  }
});

test('save and send remain honestly unavailable without host document grants', async () => {
  await withPage(async (page) => {
    await page.getByRole('button', { name: '工作模式', exact: true }).click();
    await page.getByRole('button', { name: '保存到设备', exact: true }).waitFor();
    assert.equal(await page.getByRole('button', { name: '保存到设备', exact: true }).isDisabled(), true);
    assert.equal(await page.getByRole('button', { name: '预览到对话', exact: true }).isDisabled(), true);
    await page.getByText('仅本次会话', { exact: false }).waitFor();
  });
});
