@Timeout(Duration(minutes: 3))
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:jingyu_host/src/migration/drill_service.dart';
import 'package:jingyu_host/src/migration/export_service.dart';
import 'package:jingyu_host/src/migration/import_service.dart';
import 'package:jingyu_host/src/migration/migration_errors.dart';
import 'package:jingyu_host/src/migration/package_crypto.dart';
import 'package:jingyu_host/src/migration/package_format.dart';
import 'package:jingyu_host/src/migration/verify_service.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

import 'support/host_data_fixture.dart';
import 'support/package_test_support.dart';

void main() {
  late Directory root;
  late TestHostData source;
  late FakeKekCodec kekCodec;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('jingyu-migrate-');
    source = await createTestHostData(root);
    kekCodec = FakeKekCodec()
      ..register('${source.dataDir.path}/host.sqlite.kek', source.kek);
  });

  tearDown(() async {
    await root.delete(recursive: true);
  });

  String packagePath([String name = 'backup.jyhostpkg']) =>
      '${root.path}/$name';

  Future<ExportResult> exportPackage({
    String name = 'backup.jyhostpkg',
    bool online = false,
    bool includeLogs = false,
    FakeKekCodec? codec,
  }) => exportHostData(
    ExportRequest(
      dataDir: source.dataDir.path,
      outputPath: packagePath(name),
      passphrase: testPassphrase,
      kekCodec: codec ?? kekCodec,
      online: online,
      includeLogs: includeLogs,
      packageKdf: testKdf,
      clock: () => DateTime.utc(2026, 12, 3),
    ),
  );

  test(
    'export writes a verified package without sidecars or raw KEK file',
    () async {
      final result = await exportPackage();

      expect(result.package.memberCount, 6);
      expect(result.mediaFileCount, 2);
      expect(result.logFileCount, 0);
      expect(result.database.integrityCheck, 'ok');
      expect(result.database.tableCounts['account'], 2);
      expect(result.database.tableCounts['device'], 1);
      expect(result.database.tableCounts['messages'], 1);
      expect(result.database.tableCounts['attachments'], 0);
      expect(result.database.tableCounts['key_store'], 1);
      expect(result.header.source.dataDirName, 'host-data');
      expect(result.header.database.integrityCheck, 'ok');
      expect(result.package.sidecarPath, isNotNull);
      expect(await File(result.package.sidecarPath!).exists(), isTrue);
      final sidecarText = await File(
        result.package.sidecarPath!,
      ).readAsString();
      expect(
        sidecarText.split(RegExp(r'\s+')).first,
        result.package.packageSha256,
      );
      expect(await sha256FileHex(packagePath()), result.package.packageSha256);

      final reader = await PackageReader.open(
        packagePath(),
        passphrase: testPassphrase,
        packageKdf: testKdf,
      );
      try {
        final manifest = await reader.readManifest();
        final paths = manifest.members.map((member) => member.path).toSet();
        expect(paths, {
          'host.sqlite',
          'kek.bin',
          'host.env',
          'voice-vendor.json',
          'media/acc-owner/att-fixture-1',
          'media/acc-owner/nested/att-fixture-2',
        });
        for (final forbidden in [
          'host.sqlite-wal',
          'host.sqlite-shm',
          'host.sqlite.kek',
          'host.sqlite.kek.lock',
        ]) {
          expect(paths, isNot(contains(forbidden)));
        }
        final members = await reader.readAllMembers();
        expect(members['kek.bin'], source.kek);
      } finally {
        await reader.close();
      }
    },
  );

  test('--include-logs adds logs/** and top-level *.log files', () async {
    final result = await exportPackage(includeLogs: true);
    expect(result.logFileCount, 2);
    expect(result.package.memberCount, 8);
    final reader = await PackageReader.open(
      packagePath(),
      passphrase: testPassphrase,
      packageKdf: testKdf,
    );
    try {
      final manifest = await reader.readManifest();
      final paths = manifest.members.map((member) => member.path).toSet();
      expect(
        paths,
        containsAll(['logs/2026-12-03-host.log', 'logs/init-server.out.log']),
      );
    } finally {
      await reader.close();
    }
  });

  test('verify, drill and import round-trip the full host data set', () async {
    await exportPackage();

    final verified = await verifyHostPackage(
      VerifyRequest(
        packagePath: packagePath(),
        passphrase: testPassphrase,
        packageKdf: testKdf,
      ),
    );
    expect(verified.sidecarMatched, isTrue);
    expect(verified.database.integrityCheck, 'ok');
    expect(verified.database.tableCounts['messages'], 1);
    expect(verified.memberCount, 6);
    expect(verified.header.source.platform, Platform.operatingSystem);

    final drillDir = '${root.path}/drill';
    final drilled = await drillHostPackage(
      DrillRequest(
        packagePath: packagePath(),
        workDir: drillDir,
        passphrase: testPassphrase,
        packageKdf: testKdf,
      ),
    );
    expect(drilled.probe.ok, isTrue);
    expect(drilled.probe.keyStoreUnwrapped, isTrue);
    expect(drilled.probe.messageBodyDecrypted, isTrue);
    expect(drilled.probe.messageCount, 1);
    expect(drilled.probe.accountCount, 2);
    expect(File('$drillDir/host.sqlite').existsSync(), isTrue);
    expect(File('$drillDir/host.env').existsSync(), isTrue);
    // The raw KEK must never be written to the drill directory.
    expect(File('$drillDir/kek.bin').existsSync(), isFalse);
    expect(File('$drillDir/host.sqlite.kek').existsSync(), isFalse);

    final target = '${root.path}/restored/host-data';
    final imported = await importHostPackage(
      ImportRequest(
        packagePath: packagePath(),
        dataDir: target,
        passphrase: testPassphrase,
        kekCodec: kekCodec,
        packageKdf: testKdf,
        clock: () => DateTime.utc(2026, 12, 3, 1, 2, 3),
      ),
    );
    expect(imported.targetDir, target);
    expect(imported.preImportDir, isNull);
    expect(imported.probe.ok, isTrue);
    expect(imported.probe.messageBodyDecrypted, isTrue);
    expect(File('$target/host.sqlite').existsSync(), isTrue);
    expect(File('$target/host.env').existsSync(), isTrue);
    expect(File('$target/voice-vendor.json').existsSync(), isTrue);
    expect(
      File('$target/media/acc-owner/nested/att-fixture-2').existsSync(),
      isTrue,
    );
    expect(File('$target/kek.bin').existsSync(), isFalse);
    expect(File('$target/host.sqlite-wal').existsSync(), isFalse);
    expect(File('$target/host.sqlite-shm').existsSync(), isFalse);
    // The platform KEK is written inside the staging directory and moves with
    // it; a real codec protects the same file at the final path after rename.
    expect(kekCodec.writes, hasLength(1));
    expect(kekCodec.writes.single.bytes, source.kek);
    expect(kekCodec.writes.single.path, endsWith('host.sqlite.kek'));
    expect(kekCodec.writes.single.path, contains('.jingyu-import-'));

    // Prove the restored database is readable with the migrated KEK and the
    // stored message body decrypts with the original DEK.
    final opened = SqliteDatabase.open('$target/host.sqlite');
    final restored = await opened;
    try {
      final rows = await restored.query(
        'SELECT message_id, body FROM messages ORDER BY rowid LIMIT 1',
      );
      final messageId = rows.single['message_id']! as String;
      final kekCipher = AesGcmColumnCipher(source.kek);
      final dekCipher = AesGcmColumnCipher(source.dek);
      try {
        final keyRows = await restored.query(
          'SELECT wrapped_dek FROM key_store WHERE id = ?',
          ['primary'],
        );
        final unwrapped = kekCipher.decrypt(
          keyRows.single['wrapped_dek']! as String,
          aad: 'key_store:wrapped_dek:primary',
        );
        expect(unwrapped.isErr, isFalse);
        expect(base64Decode(unwrapped.value), source.dek);
        final body = dekCipher.decrypt(
          rows.single['body']! as String,
          aad: 'messages:body:$messageId',
        );
        expect(body.isErr, isFalse);
        expect(jsonDecode(body.value), {'text': 'fixture message body'});
      } finally {
        kekCipher.dispose();
        dekCipher.dispose();
      }
    } finally {
      await restored.close();
    }
  });

  test('import refuses a non-empty target without --force', () async {
    await exportPackage();
    final target = Directory('${root.path}/restored');
    await target.create();
    final marker = File('${target.path}/keep.txt');
    await marker.writeAsString('keep');

    await expectLater(
      () => importHostPackage(
        ImportRequest(
          packagePath: packagePath(),
          dataDir: target.path,
          passphrase: testPassphrase,
          kekCodec: kekCodec,
          packageKdf: testKdf,
        ),
      ),
      throwsA(
        isA<MigrationException>()
            .having((error) => error.code, 'code', 'target_not_empty')
            .having((error) => error.exitCode, 'exitCode', 2),
      ),
    );
    expect(await marker.readAsString(), 'keep');
    expect(await target.list().length, 1);
  });

  test(
    'import --force preserves the old directory with a UTC suffix',
    () async {
      await exportPackage();
      final target = Directory('${root.path}/restored');
      await target.create();
      await File('${target.path}/keep.txt').writeAsString('old data');

      final imported = await importHostPackage(
        ImportRequest(
          packagePath: packagePath(),
          dataDir: target.path,
          passphrase: testPassphrase,
          kekCodec: kekCodec,
          force: true,
          packageKdf: testKdf,
          clock: () => DateTime.utc(2026, 12, 3, 1, 2, 3),
        ),
      );
      expect(
        imported.preImportDir,
        '${target.path}.pre-import-20261203T010203Z',
      );
      expect(
        await File('${imported.preImportDir!}/keep.txt').readAsString(),
        'old data',
      );
      expect(File('${target.path}/host.sqlite').existsSync(), isTrue);
      expect(imported.probe.ok, isTrue);
    },
  );

  test('import refuses a target that is an existing file', () async {
    await exportPackage();
    final target = File('${root.path}/not-a-dir');
    await target.writeAsString('x');
    await expectLater(
      () => importHostPackage(
        ImportRequest(
          packagePath: packagePath(),
          dataDir: target.path,
          passphrase: testPassphrase,
          kekCodec: kekCodec,
          packageKdf: testKdf,
        ),
      ),
      throwsA(
        isA<MigrationException>().having(
          (error) => error.code,
          'code',
          'target_is_file',
        ),
      ),
    );
    expect(await target.readAsString(), 'x');
    final leftovers = await root
        .list()
        .where((entity) => entity.path.contains('.jingyu-import-'))
        .toList();
    expect(leftovers, isEmpty);
  });

  test('wrong passphrase leaves the target untouched', () async {
    await exportPackage();
    final target = '${root.path}/restored';
    await expectLater(
      () => importHostPackage(
        ImportRequest(
          packagePath: packagePath(),
          dataDir: target,
          passphrase: utf8.encode('wrong-fixed-fake-passphrase'),
          kekCodec: kekCodec,
          packageKdf: testKdf,
        ),
      ),
      throwsA(
        isA<MigrationException>().having(
          (error) => error.kind,
          'kind',
          MigrationFailureKind.passphrase,
        ),
      ),
    );
    expect(Directory(target).existsSync(), isFalse);
  });

  test('tampered package fails closed and creates no target', () async {
    await exportPackage();
    final bytes = await File(packagePath()).readAsBytes();
    bytes[bytes.length - 1] = bytes.last ^ 0xFF;
    await File(packagePath()).writeAsBytes(bytes, flush: true);
    final target = '${root.path}/restored';
    await expectLater(
      () => importHostPackage(
        ImportRequest(
          packagePath: packagePath(),
          dataDir: target,
          passphrase: testPassphrase,
          kekCodec: kekCodec,
          packageKdf: testKdf,
        ),
      ),
      throwsA(
        isA<MigrationException>()
            .having(
              (error) => error.kind,
              'kind',
              MigrationFailureKind.corrupted,
            )
            .having((error) => error.exitCode, 'exitCode', 3),
      ),
    );
    expect(Directory(target).existsSync(), isFalse);
    final leftovers = await root
        .list()
        .where((entity) => entity.path.contains('.jingyu-import-'))
        .toList();
    expect(leftovers, isEmpty);
  });

  test('does not follow extra members outside the host layout', () async {
    // Forge a package whose manifest contains a member outside the allow-list.
    final material = preparePackageKey(testPassphrase, kdf: testKdf);
    final header = testHeader(material: material);
    final forged = '${root.path}/forged.jyhostpkg';
    await writeRawPackage(
      packagePath: forged,
      header: header,
      material: material,
      members: [RawMember('evil.txt', utf8.encode('pwn'))],
    );
    material.destroy();
    final target = '${root.path}/restored';
    await expectLater(
      () => importHostPackage(
        ImportRequest(
          packagePath: forged,
          dataDir: target,
          passphrase: testPassphrase,
          kekCodec: kekCodec,
          packageKdf: testKdf,
        ),
      ),
      throwsA(
        isA<MigrationException>().having(
          (error) => error.code,
          'code',
          'member_not_allowed',
        ),
      ),
    );
    expect(Directory(target).existsSync(), isFalse);
  });

  test(
    'package with a mismatched KEK fails the probe with exit code 4',
    () async {
      final wrongKek = Uint8List.fromList(List<int>.filled(32, 42));
      final wrongCodec = FakeKekCodec()
        ..register('${source.dataDir.path}/host.sqlite.kek', wrongKek);
      await exportPackage(codec: wrongCodec);
      final drillDir = '${root.path}/drill';
      await expectLater(
        () => drillHostPackage(
          DrillRequest(
            packagePath: packagePath(),
            workDir: drillDir,
            passphrase: testPassphrase,
            packageKdf: testKdf,
          ),
        ),
        throwsA(
          isA<MigrationException>()
              .having(
                (error) => error.kind,
                'kind',
                MigrationFailureKind.probeFailed,
              )
              .having((error) => error.exitCode, 'exitCode', 4),
        ),
      );
      final target = '${root.path}/restored';
      await expectLater(
        () => importHostPackage(
          ImportRequest(
            packagePath: packagePath(),
            dataDir: target,
            passphrase: testPassphrase,
            kekCodec: kekCodec,
            packageKdf: testKdf,
          ),
        ),
        throwsA(
          isA<MigrationException>().having(
            (error) => error.kind,
            'kind',
            MigrationFailureKind.probeFailed,
          ),
        ),
      );
      expect(Directory(target).existsSync(), isFalse);
    },
  );

  test('non-online export refuses a non-empty WAL; --online succeeds', () async {
    // Simulate a running host: keep a WAL-mode connection open with an
    // uncheckpointed write.
    final running = await SqliteDatabase.open(source.databasePath);
    await running.execute(
      'INSERT INTO audit_log (at, actor_id, action, target_kind, target_id, meta) '
      "VALUES ('2026-12-03T00:00:00Z', 'fixture', 'test', 'kind', 'id', '{}')",
    );
    try {
      await expectLater(
        () => exportPackage(name: 'stopped.jyhostpkg'),
        throwsA(
          isA<MigrationException>()
              .having(
                (error) => error.code,
                'code',
                'host_running_requires_online',
              )
              .having((error) => error.exitCode, 'exitCode', 2),
        ),
      );
      expect(File(packagePath('stopped.jyhostpkg')).existsSync(), isFalse);

      final online = await exportPackage(
        name: 'online.jyhostpkg',
        online: true,
      );
      expect(online.database.integrityCheck, 'ok');
      expect(online.database.tableCounts['audit_log'], 1);
    } finally {
      await running.close();
    }
  });

  test('verify rejects a mismatched .sha256 sidecar', () async {
    await exportPackage();
    final sidecar = File('${packagePath()}.sha256');
    await sidecar.writeAsString(
      '${List<String>.filled(64, '0').join()}  backup.jyhostpkg\n',
      flush: true,
    );
    await expectLater(
      () => verifyHostPackage(
        VerifyRequest(
          packagePath: packagePath(),
          passphrase: testPassphrase,
          packageKdf: testKdf,
        ),
      ),
      throwsA(
        isA<MigrationException>().having(
          (error) => error.code,
          'code',
          'sidecar_mismatch',
        ),
      ),
    );
  });
}
