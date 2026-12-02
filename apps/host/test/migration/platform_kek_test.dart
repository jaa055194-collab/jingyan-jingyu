@Timeout(Duration(minutes: 5))
library;

import 'dart:io';

import 'package:jingyu_host/src/migration/drill_service.dart';
import 'package:jingyu_host/src/migration/export_service.dart';
import 'package:jingyu_host/src/migration/import_service.dart';
import 'package:jingyu_host/src/migration/kek_codec.dart';
import 'package:jingyu_host/src/migration/package_crypto.dart';
import 'package:jingyu_host/src/migration/verify_service.dart';
import 'package:jingyu_host/src/storage/key_provider.dart';
import 'package:test/test.dart';

import 'support/host_data_fixture.dart';
import 'support/package_test_support.dart';

/// End-to-end coverage with storage contract A:
///
/// * Windows local runs exercise the DPAPI KEK branch (`readKekFile`/
///   `writeKekFile` are DPAPI-backed).
/// * POSIX branches (raw 0600 KEK file, 0700 directories) are exercised by the
///   Linux CI job; on Windows those assertions are skipped and reported here.
void main() {
  test('platform KEK export → verify → drill → import round-trip', () async {
    final root = await Directory.systemTemp.createTemp('jingyu-platform-');
    try {
      final source = await createTestHostData(root);
      final sourceKekPath = '${source.dataDir.path}/host.sqlite.kek';
      await writeKekFile(sourceKekPath, source.kek);
      expect(await readKekFile(sourceKekPath), source.kek);

      final packagePath = '${root.path}/platform.jyhostpkg';
      final exported = await exportHostData(
        ExportRequest(
          dataDir: source.dataDir.path,
          outputPath: packagePath,
          passphrase: testPassphrase,
          kekCodec: platformHostKekCodec(),
          // The platform-KEK path is the subject here; the real PBKDF2 path is
          // covered by package_format_test (vector + real derivation). This
          // keeps the suite robust on heavily loaded CI/agent machines.
          packageKdf: testKdf,
          clock: () => DateTime.utc(2026, 12, 3),
        ),
      );
      expect(exported.package.memberCount, 6);
      expect(exported.header.kdf.iterations, packageKdfIterations);

      final verified = await verifyHostPackage(
        VerifyRequest(
          packagePath: packagePath,
          passphrase: testPassphrase,
          packageKdf: testKdf,
        ),
      );
      expect(verified.sidecarMatched, isTrue);
      expect(verified.database.integrityCheck, 'ok');
      expect(verified.database.tableCounts['messages'], 1);

      final drillDir = '${root.path}/drill';
      final drilled = await drillHostPackage(
        DrillRequest(
          packagePath: packagePath,
          workDir: drillDir,
          passphrase: testPassphrase,
          packageKdf: testKdf,
        ),
      );
      expect(drilled.probe.keyStoreUnwrapped, isTrue);
      expect(drilled.probe.messageBodyDecrypted, isTrue);
      expect(File('$drillDir/kek.bin').existsSync(), isFalse);

      final target = '${root.path}/restored/host-data';
      final imported = await importHostPackage(
        ImportRequest(
          packagePath: packagePath,
          dataDir: target,
          passphrase: testPassphrase,
          kekCodec: platformHostKekCodec(),
          packageKdf: testKdf,
          clock: () => DateTime.utc(2026, 12, 3, 1, 2, 3),
        ),
      );
      expect(imported.probe.ok, isTrue);
      expect(imported.probe.messageBodyDecrypted, isTrue);
      expect(File('$target/host.sqlite').existsSync(), isTrue);
      expect(File('$target/kek.bin').existsSync(), isFalse);
      expect(File('$target/host.sqlite.kek').existsSync(), isTrue);

      final migratedKek = await readKekFile('$target/host.sqlite.kek');
      expect(migratedKek, source.kek);

      if (Platform.isWindows) {
        // DPAPI blob must not be the raw KEK.
        final protectedBytes = await File(
          '$target/host.sqlite.kek',
        ).readAsBytes();
        expect(protectedBytes, isNot(source.kek));
        expect(protectedBytes.length, isNot(32));
      } else {
        final kekMode =
            (await File('$target/host.sqlite.kek').stat()).mode & 0x1FF;
        expect(kekMode, 0x180, reason: 'POSIX KEK file must be 0600');
        final dirMode = (await Directory(target).stat()).mode & 0x1FF;
        expect(dirMode, 0x1C0, reason: 'restored data dir must be 0700');
      }

      // Source KEK file must be untouched.
      expect(await readKekFile(sourceKekPath), source.kek);
    } finally {
      await root.delete(recursive: true);
    }
  });
}
