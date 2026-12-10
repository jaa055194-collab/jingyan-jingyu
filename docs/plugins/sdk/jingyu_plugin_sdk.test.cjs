const test = require('node:test');
const assert = require('node:assert/strict');
const { createPluginSdk, PluginBridgeError } = require('./jingyu_plugin_sdk.js');

class FakeBridge {
  listeners = new Set();
  posted = [];
  addEventListener(type, listener) {
    if (type === 'message') this.listeners.add(listener);
  }
  removeEventListener(type, listener) {
    this.listeners.delete(listener);
  }
  postMessage(raw) {
    this.posted.push(JSON.parse(raw));
  }
  emit(value) {
    const event = { data: JSON.stringify(value) };
    for (const listener of [...this.listeners]) listener(event);
  }
  respond(request, result) {
    this.emit({ jsonrpc: '2.0', id: request.id, result });
  }
  fail(request, code, message) {
    this.emit({ jsonrpc: '2.0', id: request.id, error: { code, message } });
  }
}

test('request resolves result and rejects structured bridge errors', async () => {
  const bridge = new FakeBridge();
  const sdk = createPluginSdk(bridge);
  const pending = sdk.host.getInfo();
  assert.equal(bridge.posted[0].method, 'host.getInfo');
  bridge.respond(bridge.posted[0], { pluginId: 'demo' });
  assert.deepEqual(await pending, { pluginId: 'demo' });

  const denied = sdk.request('ui.toast', { message: 'x' });
  bridge.fail(bridge.posted[1], -32001, 'denied');
  await assert.rejects(denied, (error) => {
    assert.ok(error instanceof PluginBridgeError);
    assert.equal(error.code, -32001);
    return true;
  });
  sdk.dispose();
});

test('notification emits no id and subscriptions can be removed', async () => {
  const bridge = new FakeBridge();
  const sdk = createPluginSdk(bridge);
  sdk.notify('host.log', { message: 'ready' });
  assert.equal(bridge.posted[0].id, undefined);
  assert.equal(bridge.posted[0].method, 'host.log');

  const seen = [];
  const off = sdk.subscribe('host.ready', (params) => seen.push(params.pluginId));
  bridge.emit({ jsonrpc: '2.0', method: 'host.ready', params: { pluginId: 'a' } });
  off();
  bridge.emit({ jsonrpc: '2.0', method: 'host.ready', params: { pluginId: 'b' } });
  assert.deepEqual(seen, ['a']);
  sdk.dispose();
  assert.equal(bridge.listeners.size, 0);
});

test('storage, settings and slot wrappers use their wire contracts', async () => {
  const bridge = new FakeBridge();
  const sdk = createPluginSdk(bridge, { requestTimeoutMs: 100 });
  const set = sdk.storage.set('theme', 'dark');
  bridge.respond(bridge.posted[0], true);
  assert.equal(await set, true);

  const write = sdk.settings.write({ mode: 'quiet' });
  assert.deepEqual(bridge.posted[1].params, { config: { mode: 'quiet' } });
  bridge.respond(bridge.posted[1], true);
  await write;

  const registrationPromise = sdk.ui.registerSlot({
    slot: 'settings.section', handle: 'settings-demo', kind: 'webview', entry: 'settings.html',
  });
  bridge.respond(bridge.posted[2], { handle: 'settings-demo', slot: 'settings.section' });
  const registration = await registrationPromise;
  const unregister = registration.unregister();
  assert.equal(bridge.posted[3].method, 'ui.unregisterSlot');
  assert.deepEqual(bridge.posted[3].params, { handle: 'settings-demo' });
  bridge.respond(bridge.posted[3], true);
  assert.equal(await unregister, true);
  sdk.dispose();
});

test('document save and present wrappers preserve the bounded wire payload', async () => {
  const bridge = new FakeBridge();
  const sdk = createPluginSdk(bridge, { requestTimeoutMs: 100 });
  const payload = {
    name: 'report.docx',
    mime: 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
    dataBase64: 'UEsDBA==',
    previewTitle: 'Quarterly report',
    previewLines: ['Revenue', 'Costs'],
  };

  const saved = sdk.document.save(payload);
  assert.equal(bridge.posted[0].method, 'document.save');
  assert.deepEqual(bridge.posted[0].params, payload);
  bridge.respond(bridge.posted[0], true);
  assert.equal(await saved, true);

  const presented = sdk.document.present(payload);
  assert.equal(bridge.posted[1].method, 'document.present');
  assert.deepEqual(bridge.posted[1].params, payload);
  bridge.respond(bridge.posted[1], false);
  assert.equal(await presented, false);
  sdk.dispose();
});

test('document picker calls are not killed by the ordinary request timeout', async () => {
  const bridge = new FakeBridge();
  const sdk = createPluginSdk(bridge, { requestTimeoutMs: 5 });
  const saved = sdk.document.save({ name: 'report.docx' });
  await new Promise((resolve) => setTimeout(resolve, 30));
  bridge.respond(bridge.posted[0], true);
  assert.equal(await saved, true);
  sdk.dispose();
});

test('request timeout and dispose never leave a pending promise', async () => {
  const bridge = new FakeBridge();
  const sdk = createPluginSdk(bridge, { requestTimeoutMs: 5 });
  await assert.rejects(sdk.request('host.getInfo'), /timeout/);
  const pending = sdk.request('host.getInfo');
  sdk.dispose();
  await assert.rejects(pending, /closed/);
});
