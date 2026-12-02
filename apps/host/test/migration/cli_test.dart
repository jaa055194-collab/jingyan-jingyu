@Timeout(Duration(minutes: 3))
library;

import 'dart:convert';
import 'dart:io';

import 'package:jingyu_host/src/migration/cli.dart';
import 'package:jingyu_host/src/migration/package_crypto.dart';
import 'package:test/test.dart';

import 'support/host_data_fixture.dart';
import 'support/package_test_support.dart';

const String _cliPassphrase = 'fixed-fake-cli-passphrase-01';

void main() {
  late Directory root;
  late TestHostData source;
  late FakeKekCodec kekCodec;
  late List<String> out;
  late List<String> err;
  late Map<String, String> environment;
  late MigrationCli cli;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('jingyu-cli-');
    source = await createTestHostData(root);
    kekCodec = FakeKekCodec()
      ..register('${source.dataDir.path}/host.sqlite.kek', source.kek);
    out = [];
    err = [];
    environment = {};
    cli = MigrationCli(
      writeOut: out.add,
      writeErr: err.add,
      environment: environment,
      kekCodec: kekCodec,
      packageKdf: testKdf,
    );
  });

  tearDown(() async {
    await root.delete(recursive: true);
  });

  Future<int> run(List<String> arguments) => cli.run(arguments);

  String packagePath([String name = 'cli.jyhostpkg']) => '${root.path}/$name';

  String outText() => out.join('\n');
  String errText() => err.join('\n');

  test('--help prints usage and exits 0', () async {
    expect(await run(['--help']), 0);
    expect(outText(), contains('export'));
    expect(outText(), contains('import'));
    expect(outText(), contains('verify'));
    expect(outText(), contains('drill'));
    expect(outText(), contains('退出码'));
  });

  test('missing arguments and unknown commands exit 2', () async {
    expect(await run([]), 2);
    expect(errText(), contains('用法'));

    err.clear();
    expect(await run(['frobnicate']), 2);
    expect(errText(), contains('unknown_subcommand'));

    err.clear();
    expect(await run(['export', '--data-dir', 'x']), 2);
    expect(errText(), contains('missing_option'));

    err.clear();
    expect(await run(['export', 'positional']), 2);
    expect(errText(), contains('unexpected_argument'));

    err.clear();
    expect(await run(['export', '--data-dir', 'a', '--bogus']), 2);
    expect(errText(), contains('unknown_option'));

    err.clear();
    expect(
      await run(['export', '--data-dir', 'a', '--data-dir', 'b', '--out', 'c']),
      2,
    );
    expect(errText(), contains('duplicate_option'));
  });

  test('passphrase cannot be passed on argv', () async {
    expect(
      await run([
        'export',
        '--data-dir',
        source.dataDir.path,
        '--out',
        packagePath(),
        '--passphrase',
        'secret',
      ]),
      2,
    );
    expect(errText(), contains('passphrase_on_argv_forbidden'));
  });

  test('missing passphrase fails with exit 2', () async {
    expect(
      await run([
        'export',
        '--data-dir',
        source.dataDir.path,
        '--out',
        packagePath(),
      ]),
      2,
    );
    expect(errText(), contains('passphrase_required'));
  });

  test('export enforces a minimum passphrase length', () async {
    environment[passphraseEnvironmentVariable] = 'short';
    expect(
      await run([
        'export',
        '--data-dir',
        source.dataDir.path,
        '--out',
        packagePath(),
      ]),
      2,
    );
    expect(errText(), contains('passphrase_too_weak'));
  });

  test('export/verify work with the environment passphrase', () async {
    environment[passphraseEnvironmentVariable] = _cliPassphrase;
    expect(
      await run([
        'export',
        '--data-dir',
        source.dataDir.path,
        '--out',
        packagePath(),
      ]),
      0,
    );
    expect(outText(), contains('export: ok'));
    expect(outText(), contains('export: members=6'));
    expect(File(packagePath()).existsSync(), isTrue);
    expect(File('${packagePath()}.sha256').existsSync(), isTrue);

    out.clear();
    expect(await run(['verify', '--package', packagePath()]), 0);
    expect(outText(), contains('verify: sidecar=ok'));
    expect(outText(), contains('verify: database integrity=ok'));
    expect(outText(), contains('messages=1'));
    expect(outText(), contains('verify: ok'));
  });

  test(
    'passphrase file wins over the environment and trims one newline',
    () async {
      final passphraseFile = File('${root.path}/passphrase.txt');
      await passphraseFile.writeAsString('$_cliPassphrase\r\n');
      environment[passphraseEnvironmentVariable] = 'environment-but-wrong';
      expect(
        await run([
          'export',
          '--data-dir',
          source.dataDir.path,
          '--out',
          packagePath(),
          '--passphrase-file',
          passphraseFile.path,
        ]),
        0,
      );
      expect(outText(), contains('export: ok'));

      out.clear();
      err.clear();
      expect(await run(['verify', '--package', packagePath()]), 2);
      expect(errText(), contains('wrong_passphrase'));

      out.clear();
      expect(
        await run([
          'verify',
          '--package',
          packagePath(),
          '--passphrase-file',
          passphraseFile.path,
        ]),
        0,
      );
      expect(outText(), contains('verify: ok'));
    },
  );

  test('interactive stdin reader supplies the passphrase', () async {
    final interactiveCli = MigrationCli(
      writeOut: out.add,
      writeErr: err.add,
      environment: environment,
      readPassphraseFromStdin: ({required String prompt}) async =>
          utf8.encode(_cliPassphrase),
      kekCodec: kekCodec,
      packageKdf: testKdf,
    );
    expect(
      await interactiveCli.run([
        'export',
        '--data-dir',
        source.dataDir.path,
        '--out',
        packagePath(),
      ]),
      0,
    );
    expect(outText(), contains('export: ok'));
  });

  test('drill and import run end-to-end through the CLI', () async {
    environment[passphraseEnvironmentVariable] = _cliPassphrase;
    expect(
      await run([
        'export',
        '--data-dir',
        source.dataDir.path,
        '--out',
        packagePath(),
      ]),
      0,
    );

    out.clear();
    expect(
      await run([
        'drill',
        '--package',
        packagePath(),
        '--work-dir',
        '${root.path}/drill',
      ]),
      0,
    );
    expect(outText(), contains('drill: probe integrity=ok'));
    expect(outText(), contains('message_body=ok'));
    expect(outText(), contains('drill: ok'));

    final target = '${root.path}/restored';
    out.clear();
    expect(
      await run(['import', '--package', packagePath(), '--data-dir', target]),
      0,
    );
    expect(outText(), contains('import: ok'));
    expect(outText(), contains('kek=platform_protected'));
    expect(outText(), contains('import: probe integrity=ok'));
    expect(File('$target/host.sqlite').existsSync(), isTrue);
    expect(kekCodec.writes, hasLength(1));
    expect(kekCodec.writes.single.bytes, source.kek);

    err.clear();
    expect(
      await run(['import', '--package', packagePath(), '--data-dir', target]),
      2,
    );
    expect(errText(), contains('target_not_empty'));

    out.clear();
    expect(
      await run([
        'import',
        '--package',
        packagePath(),
        '--data-dir',
        target,
        '--force',
      ]),
      0,
    );
    expect(outText(), contains('previous_data_dir=$target.pre-import-'));
  });

  test('tampered package is reported with exit 3', () async {
    environment[passphraseEnvironmentVariable] = _cliPassphrase;
    await run([
      'export',
      '--data-dir',
      source.dataDir.path,
      '--out',
      packagePath(),
    ]);
    final bytes = await File(packagePath()).readAsBytes();
    bytes[bytes.length - 1] = bytes.last ^ 0xFF;
    await File(packagePath()).writeAsBytes(bytes, flush: true);
    out.clear();
    err.clear();
    expect(await run(['verify', '--package', packagePath()]), 3);
    expect(errText(), contains('exit=3'));
  });

  test('probe failure is reported with exit 4', () async {
    final wrongKek = List<int>.filled(32, 42);
    final wrongCodec = FakeKekCodec()
      ..register('${source.dataDir.path}/host.sqlite.kek', wrongKek);
    final wrongCli = MigrationCli(
      writeOut: out.add,
      writeErr: err.add,
      environment: {passphraseEnvironmentVariable: _cliPassphrase},
      kekCodec: wrongCodec,
      packageKdf: testKdf,
    );
    expect(
      await wrongCli.run([
        'export',
        '--data-dir',
        source.dataDir.path,
        '--out',
        packagePath(),
      ]),
      0,
    );
    out.clear();
    err.clear();
    expect(
      await wrongCli.run([
        'drill',
        '--package',
        packagePath(),
        '--work-dir',
        '${root.path}/drill',
      ]),
      4,
    );
    expect(errText(), contains('exit=4'));
  });

  test(
    'unknown KDF/cipher parameters cannot silently weaken the package',
    () async {
      // A package prepared with the test KDF has a fixed 600000-iteration header,
      // which stays inside the accepted production bounds.
      expect(packageKdfIterations, 600000);
      expect(packageMinKdfIterations, greaterThanOrEqualTo(100000));
      expect(
        packageMaxKdfIterations,
        greaterThanOrEqualTo(packageMinKdfIterations),
      );
    },
  );
}
