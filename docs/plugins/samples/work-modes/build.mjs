import { build } from 'esbuild';
import { copyFile, mkdir, readFile, rm, writeFile } from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { MODES } from './src/modes.js';

const root = path.dirname(fileURLToPath(import.meta.url));
const bundle = path.join(root, 'bundle');
const source = path.join(root, 'src');

await rm(path.join(bundle, 'main.js'), { force: true });
await rm(path.join(bundle, 'sdk'), { recursive: true, force: true });
await rm(path.join(bundle, 'THIRD_PARTY_NOTICES.txt'), { force: true });
await rm(path.join(bundle, 'config.schema.json'), { force: true });

await writeFile(path.join(bundle, 'config.schema.json'), `${JSON.stringify({
  type: 'object',
  title: '模式技能',
  description: '宿主只在当前私聊临时附加所选技能；对话模式不读取这些字段。',
  properties: {
    workPrompt: {
      type: 'string',
      title: '工作模式技能',
      default: MODES.work.prompt,
      minLength: 1,
      maxLength: 32768,
    },
    developmentPrompt: {
      type: 'string',
      title: '开发模式技能',
      default: MODES.development.prompt,
      minLength: 1,
      maxLength: 32768,
    },
  },
}, null, 2)}\n`, 'utf8');

await build({
  entryPoints: [path.join(source, 'main.js')],
  outfile: path.join(bundle, 'main.js'),
  bundle: true,
  minify: true,
  sourcemap: false,
  format: 'iife',
  platform: 'browser',
  target: ['chrome110'],
  legalComments: 'inline',
  logLevel: 'info',
});

await mkdir(path.join(bundle, 'sdk'), { recursive: true });
await copyFile(
  path.join(root, '../../sdk/jingyu_plugin_sdk.js'),
  path.join(bundle, 'sdk/jingyu_plugin_sdk.js'),
);

const lock = JSON.parse(await readFile(path.join(root, 'package-lock.json'), 'utf8'));
const runtimePackages = Object.entries(lock.packages ?? {})
  .filter(([key, item]) => key.startsWith('node_modules/') && item.dev !== true && item.license)
  .sort(([left], [right]) => left.localeCompare(right));
const licenses = [];
for (const [key, item] of runtimePackages) {
  const name = key.replace(/^node_modules\//u, '').replace(/\/node_modules\/.+/u, '');
  const packageRoot = path.join(root, key);
  const license = ['LICENSE', 'LICENSE.md', 'LICENSE.txt', 'LICENSE.markdown']
    .map((file) => path.join(packageRoot, file));
  let text;
  for (const candidate of license) {
    try {
      text = await readFile(candidate, 'utf8');
      break;
    } catch (_) { /* try the next conventional license filename */ }
  }
  if (!text) text = `License: ${item.license}\nUpstream: ${item.resolved ?? 'local package'}\n`;
  licenses.push(`${name} ${item.version} — ${item.license}\n${text.replace(/\r\n?/gu, '\n').trim()}\n`);
}

await writeFile(path.join(bundle, 'THIRD_PARTY_NOTICES.txt'), licenses.join('\n---\n\n'), 'utf8');
console.log(`BUNDLE_OK runtime=${runtimePackages.length} packages, output=${path.relative(root, path.join(bundle, 'main.js'))}`);
