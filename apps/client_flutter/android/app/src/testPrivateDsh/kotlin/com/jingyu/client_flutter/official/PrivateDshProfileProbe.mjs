// Private, opt-in regression probe. Never uses the caller's DSH_HOME or account.
import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import { once } from 'node:events';
import {
  copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync,
  rmSync, symlinkSync, unlinkSync, writeFileSync,
} from 'node:fs';
import { createServer } from 'node:net';
import { tmpdir } from 'node:os';
import { basename, dirname, join, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const self = fileURLToPath(import.meta.url);
const plain = 'jingyu-probe-plain';
const layer = 'jingyu-probe-layer';
const read = file => JSON.parse(readFileSync(file, 'utf8'));
const url = path => pathToFileURL(path).href;
const packageRoot = prefix => join(prefix, 'node_modules', '@deepseek-ai');
function command(phase) {
  switch (phase) {
    case 'add': return ['add', 'file:./' + plain, 'file:./' + layer];
    case 'remove': return ['remove', plain, layer];
    case 'list': return ['list'];
    default: throw new Error('unexpected package operation');
  }
}

// Each preparation runs on a fresh Node heap with the real local-web preload.
// Package operations use DSH's CLI implementation and the supplied pnpm.
async function child(phase) {
  const { DSH_HOME: home, JY_PREFIX: prefix, JY_PNPM: pnpm, JY_TEMP: dir } = process.env;
  assert.equal(home, join(dir, 'profile-home'));
  assert.equal(realpathSync(process.cwd()), realpathSync(dir));
  const profile = join(home, 'profiles', 'web');
  const modules = packageRoot(prefix);
  const boot = await import(url(join(modules, 'dsh/lib/profile-boot.js')));
  if (phase === 'web') {
    const prepared = boot.prepareProfile('web');
    assert.equal(realpathSync(prepared.dir), realpathSync(profile));
    const active = prepared.layers.some(entry => entry.packageName === layer);
    assert.equal(active, process.env.JY_EXPECT === 'yes', 'unexpected resolved bundle state');
    return;
  }
  const { runPluginCommand } = await import(url(join(modules, 'dsh-plugin-manager/lib/types/operations.js')));
  const result = await runPluginCommand(
    { profile: 'web', dir: profile, installAnchor: boot.INSTALL_ANCHOR, cwd: dir },
    command(phase),
    { command: process.execPath, args: [pnpm], execution: 'cli', outputBytes: 4096, idleTimeoutMs: 120000 },
  );
  if (result.exitCode !== 0) {
    const code = result.output?.match(/ERR_PNPM_[A-Z0-9_]+/)?.[0] ?? 'package_operation_failed';
    throw new Error(phase + ': ' + code + ' (' + result.exitCode + ')');
  }
}

// Only the guest mode starts a server. Never echo its output or launch URL.
// Stop precisely the child created for this pass, without scanning processes.
async function guestBoot(env) {
  const server = createServer();
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  const port = server.address().port;
  await new Promise(resolve => server.close(resolve));
  const proc = spawn('/usr/local/bin/dsh', [
    'web', '--patch', '/etc/dsh-app/dsh-web.patch.yml', '--host', '127.0.0.1',
    '--port', String(port), '--no-open',
  ], { env, cwd: env.JY_TEMP, stdio: ['ignore', 'pipe', 'ignore'] });
  const stopped = once(proc, 'exit');
  let timer;
  try {
    await new Promise((resolve, reject) => {
      timer = setTimeout(() => reject(new Error('guest startup timeout')), 300000);
      stopped.then(() => reject(new Error('guest exited before readiness')), reject);
      let tail = '';
      proc.stdout.on('data', data => {
        tail = (tail + data.toString()).slice(-4096);
        if (tail.includes('dsh web: http://127.0.0.1:' + port + '/')) resolve();
      });
    });
  } finally {
    clearTimeout(timer);
    if (proc.pid && proc.exitCode === null && proc.signalCode === null) {
      proc.kill('SIGTERM');
      const force = setTimeout(() => proc.kill('SIGKILL'), 15000);
      try { await stopped; } finally { clearTimeout(force); }
    }
  }
}

async function run() {
  const [mode, stage, boots] = process.argv.slice(2);
  const guest = mode === '--guest';
  assert.ok(guest || (mode === '--stage' && stage && boots),
    'Use --guest inside a private runtime, or --stage <ABI work directory> <boot directory>');
  const prefix = guest ? '/opt/dsh' : resolve(stage, 'dsh-prefix');
  const pnpm = guest ? '/usr/local/lib/node_modules/pnpm/bin/pnpm.mjs'
    : resolve(stage, 'pnpm-prefix/node_modules/pnpm/bin/pnpm.mjs');
  const parent = realpathSync(guest ? '/tmp' : tmpdir());
  const dir = mkdtempSync(join(parent, 'jy-profile-check-'));
  const home = join(dir, 'profile-home');
  const profile = join(home, 'profiles', 'web');
  const preload = guest ? '/opt/dsh-go/local-web.mjs' : join(dir, 'dsh-go/local-web.mjs');
  const win = process.platform === 'win32';
  const env = {
    PATH: guest ? '/usr/local/bin:/opt/node/bin:/usr/bin:/bin' : dirname(process.execPath),
    ...(win && { SystemRoot: process.env.SystemRoot, ComSpec: process.env.ComSpec }),
    HOME: dir, USERPROFILE: dir, APPDATA: dir, LOCALAPPDATA: dir, XDG_CACHE_HOME: dir,
    TEMP: dir, TMP: dir, TMPDIR: dir, DSH_HOME: home, PNPM_HOME: join(dir, 'pnpm-home'),
    JY_TEMP: dir, JY_PREFIX: prefix, JY_PNPM: pnpm,
    LANG: 'C.UTF-8', NODE_OPTIONS: '--dns-result-order=ipv4first',
    CI: 'true', npm_config_offline: 'true', pnpm_config_offline: 'true',
    npm_config_ignore_scripts: 'true', pnpm_config_ignore_scripts: 'true',
    npm_config_registry: 'http://127.0.0.1:9/', pnpm_config_registry: 'http://127.0.0.1:9/',
    npm_config_userconfig: join(dir, 'empty.npmrc'), pnpm_config_store_dir: join(dir, 'store'),
  };
  const runChild = (phase, installed = false) => {
    const cli = guest && phase !== 'web';
    const args = cli ? ['plugin', '--profile', 'web', ...command(phase)]
      : [...(phase === 'web' ? ['--import=' + url(preload)] : []), self, phase];
    const result = spawnSync(cli ? '/usr/local/bin/dsh' : process.execPath, args, {
      env: { ...env, JY_EXPECT: installed ? 'yes' : 'no' },
      cwd: dir, encoding: 'utf8', timeout: 180000, windowsHide: true,
    });
    if (result.status !== 0) {
      const code = result.stderr?.match(/(?:ERR_PNPM_[A-Z0-9_]+|EACCES|ENOENT|EPERM|ERR_MODULE_NOT_FOUND)/)?.[0];
      throw new Error(phase + ' failed: ' + (code ?? result.error?.code ?? result.status));
    }
  };
  function check(installed) {
    const manifest = read(join(profile, 'package.json'));
    for (const name of [plain, layer]) {
      assert.equal(Object.hasOwn(manifest.dependencies ?? {}, name), installed, name + ' dependency');
      const path = join(profile, 'node_modules', name, 'package.json');
      assert.equal(existsSync(path), installed, name + ' installation');
      if (installed) assert.equal(read(path).version, '1.0.0');
    }
    assert.equal(manifest.dsh.profile.bundles.includes(plain), false);
    assert.equal(manifest.dsh.profile.bundles.includes(layer), installed);
  }
  let linked = false;
  try {
    if (!guest) {
      mkdirSync(dirname(preload));
      for (const file of ['local-web.mjs', 'boot-cache.mjs']) {
        copyFileSync(join(resolve(boots), file), join(dirname(preload), file));
      }
      symlinkSync(prefix, join(dir, 'dsh'), win ? 'junction' : 'dir');
      linked = true;
    }
    for (const name of [plain, layer]) {
      const path = join(dir, name);
      mkdirSync(path);
      const manifest = { name, version: '1.0.0', private: true };
      if (name === layer) {
        manifest.dsh = { bundle: { patch: './probe.patch.yml' } };
        writeFileSync(join(path, 'probe.patch.yml'), '[]\n');
      }
      writeFileSync(join(path, 'package.json'), JSON.stringify(manifest));
    }
    runChild('web');
    check(false);
    runChild('add');
    check(true);
    runChild('list');
    check(true);
    console.log('PASS install plain dependency and active bundle');
    for (const installed of [true, false]) {
      if (!installed) {
        runChild('remove');
        check(false);
        console.log('PASS explicit removal');
      }
      for (let pass = 1; pass <= 2; pass++) {
        if (guest) await guestBoot(env);
        runChild('web', installed);
        check(installed);
        runChild('list');
        check(installed);
        console.log('PASS', guest ? 'engine' : 'profile', pass, installed ? 'retained' : 'not restored');
      }
    }
  } finally {
    if (linked) unlinkSync(join(dir, 'dsh'));
    const resolved = realpathSync(dir);
    assert.ok(dirname(resolved) === parent && basename(resolved).startsWith('jy-profile-check-'));
    rmSync(resolved, { recursive: true, force: true });
  }
}

if (process.env.JY_TEMP && ['web', 'add', 'remove', 'list'].includes(process.argv[2])) {
  await child(process.argv[2]);
} else {
  await run();
}
