const test = require('node:test');
const assert = require('node:assert/strict');

async function load() {
  return import('../src/modes.js');
}

test('chat mode returns the existing persona byte for byte', async () => {
  const { composeModePrompt } = await load();
  const persona = '她的人格：温柔但有边界。\n保留既有行为约定。';
  assert.equal(composeModePrompt(persona, 'chat'), persona);
});

test('work mode appends scoped office writing and reporting skills', async () => {
  const { composeModePrompt, MODES } = await load();
  const persona = '原有人格';
  const result = composeModePrompt(persona, 'work');
  assert.ok(result.startsWith(`${persona}\n\n`));
  for (const expected of ['DOCX', 'XLSX', 'PPTX', '写作', '文案', '汇报']) {
    assert.match(result, new RegExp(expected));
  }
  assert.match(result, /保留.*人格/);
  assert.equal(MODES.chat.label, '对话模式');
  assert.equal(MODES.work.label, '工作模式');
  assert.equal(MODES.development.label, '开发模式');
});

test('development mode includes coding web verification and patch discipline', async () => {
  const { composeModePrompt } = await load();
  const result = composeModePrompt('原有人格', 'development');
  assert.ok(result.startsWith('原有人格\n\n'));
  for (const expected of ['程序开发', '网页制作', '测试', '补丁', '回滚']) {
    assert.match(result, new RegExp(expected));
  }
  assert.doesNotMatch(result, /PptxGenJS|SheetJS/);
});

test('switching back to chat removes every mode contribution', async () => {
  const { composeModePrompt } = await load();
  const persona = '原有人格';
  composeModePrompt(persona, 'work');
  composeModePrompt(persona, 'development');
  assert.equal(composeModePrompt(persona, 'chat'), persona);
});

test('invalid mode and non-string persona are rejected', async () => {
  const { composeModePrompt } = await load();
  assert.throws(() => composeModePrompt('人格', 'unknown'), /未知模式/);
  assert.throws(() => composeModePrompt(null, 'chat'), /人格必须是字符串/);
});
