const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

async function modes() { return import('../src/modes.js'); }

test('bundle exposes bounded declarative work and development prompts from one source', async () => {
  const { MODES } = await modes();
  const manifest = JSON.parse(fs.readFileSync(path.join(__dirname, '../bundle/plugin.json'), 'utf8'));
  const entry = manifest.plugins[0];
  assert.equal(entry.configSchema, 'config.schema.json');
  const schema = JSON.parse(fs.readFileSync(path.join(__dirname, '../bundle/config.schema.json'), 'utf8'));
  assert.equal(schema.type, 'object');
  assert.equal(schema.properties.workPrompt.default, MODES.work.prompt);
  assert.equal(schema.properties.developmentPrompt.default, MODES.development.prompt);
  assert.equal(schema.properties.workPrompt.maxLength, 32768);
  assert.equal(schema.properties.developmentPrompt.maxLength, 32768);
  assert.equal(Object.hasOwn(schema.properties, 'chatPrompt'), false);
  assert.ok(entry.permissions.includes('document.write'));
  assert.ok(entry.permissions.includes('document.present'));
});
