import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:jingyu_host/src/storage/key_provider.dart';
import 'package:test/test.dart';

final _isWindows = Platform.isWindows;

Uint8List _sampleKek([int seed = 0]) =>
    Uint8List.fromList(List<int>.generate(32, (i) => (i * 13 + seed) % 256));

/// POSIX permission bits (low 9 bits of `st_mode`).
Future<int> _permissions(String path) async =>
    (await FileStat.stat(path)).mode & 0x1ff;

Future<void> _chmod(String path, String mode) async {
  final result = await Process.run('chmod', [mode, path]);
  if (result.exitCode != 0) {
    fail('chmod $mode $path failed: ${result.stderr}');
  }
}

void main() {
  late Directory dir;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('jingyu-kek-');
  });
  tearDown(() async {
    if (await dir.exists()) {
      await dir.delete(recursive: true);
    }
  });

  group('platformKekProtector', () {
    test('wrap/unwrap round-trips a 32-byte KEK', () async {
      final protector = platformKekProtector();
      final kek = _sampleKek();
      final wrapped = await protector.wrap(kek);
      if (_isWindows) {
        // DPAPI must never leave the raw KEK in the wrapped blob.
        expect(wrapped, isNot(orderedEquals(kek)));
      } else {
        // POSIX has no OS wrapping; the 0600 file mode is the boundary.
        expect(wrapped, orderedEquals(kek));
      }
      expect(await protector.unwrap(wrapped), orderedEquals(kek));
    });
  });

  group('defaultKeyProvider', () {
    test('selects the platform KEK provider and default file name', () {
      final provider = defaultKeyProvider('${dir.path}/host.sqlite');
      if (_isWindows) {
        expect(provider, isA<DpapiKeyProvider>());
        expect(
          (provider as DpapiKeyProvider).path,
          '${dir.path}/host.sqlite.kek',
        );
      } else {
        expect(provider, isA<FileKekKeyProvider>());
        expect(
          (provider as FileKekKeyProvider).path,
          '${dir.path}/host.sqlite.kek',
        );
      }
    });
  });

  group('readKekFile/writeKekFile (current platform)', () {
    test('round-trips the KEK through the platform protection', () async {
      final path = '${dir.path}/nested/data/host.sqlite.kek';
      final kek = _sampleKek(3);
      await writeKekFile(path, kek);
      expect(await readKekFile(path), orderedEquals(kek));
    });

    test('rejects a KEK that is not exactly 32 bytes', () async {
      final path = '${dir.path}/host.sqlite.kek';
      await expectLater(writeKekFile(path, Uint8List(31)), throwsArgumentError);
      await expectLater(writeKekFile(path, Uint8List(33)), throwsArgumentError);
      expect(await File(path).exists(), isFalse);
    });

    test('missing KEK file fails closed', () async {
      await expectLater(
        readKekFile('${dir.path}/missing.kek'),
        throwsStateError,
      );
    });
  });

  group('Windows DPAPI protection', () {
    test('stored bytes are DPAPI protected, not the raw KEK', () async {
      final path = '${dir.path}/host.sqlite.kek';
      final kek = _sampleKek(5);
      await writeKekFile(path, kek);
      final persisted = await File(path).readAsBytes();
      expect(persisted, isNot(orderedEquals(kek)));
      expect(base64Encode(persisted), isNot(contains(base64Encode(kek))));
      expect(await readKekFile(path), orderedEquals(kek));
    });

    test(
      'corrupted or truncated DPAPI blobs fail closed without rewrite',
      () async {
        final path = '${dir.path}/host.sqlite.kek';
        await writeKekFile(path, _sampleKek(7));
        final corrupted = Uint8List.fromList(await File(path).readAsBytes())
          ..[0] ^= 0xff;
        await File(path).writeAsBytes(corrupted, flush: true);
        await expectLater(readKekFile(path), throwsStateError);
        expect(await File(path).readAsBytes(), orderedEquals(corrupted));
        await File(path).writeAsBytes(<int>[1, 2, 3], flush: true);
        await expectLater(readKekFile(path), throwsStateError);
        expect(await File(path).readAsBytes(), orderedEquals(<int>[1, 2, 3]));
      },
    );

    test('FileKekKeyProvider rejects Windows', () async {
      await expectLater(
        FileKekKeyProvider(path: '${dir.path}/host.sqlite.kek').loadKek(),
        throwsUnsupportedError,
      );
    });
  }, skip: _isWindows ? false : 'DPAPI requires Windows');

  group('POSIX raw KEK file protection', () {
    test(
      'generates a 0600 KEK file in a 0700 directory and reloads it',
      () async {
        final path = '${dir.path}/data/host.sqlite.kek';
        final first = await FileKekKeyProvider(path: path).loadKek();
        expect(first.length, 32);
        expect(
          await _permissions(path),
          0x180,
          reason: 'KEK file must be 0600',
        );
        expect(
          await _permissions('${dir.path}/data'),
          0x1c0,
          reason: 'KEK parent directory must be 0700',
        );
        expect(await File(path).readAsBytes(), orderedEquals(first));
        final second = await FileKekKeyProvider(path: path).loadKek();
        expect(second, orderedEquals(first));
      },
    );

    test('concurrent first loads return the same generated KEK', () async {
      final path = '${dir.path}/host.sqlite.kek';
      final keys = await Future.wait([
        FileKekKeyProvider(path: path).loadKek(),
        FileKekKeyProvider(path: path).loadKek(),
      ]);
      expect(keys[0], orderedEquals(keys[1]));
    });

    test('writeKekFile/readKekFile round-trip a raw 0600 file', () async {
      final path = '${dir.path}/a/b/host.sqlite.kek';
      final kek = _sampleKek(7);
      await writeKekFile(path, kek);
      expect(await _permissions(path), 0x180);
      expect(await _permissions('${dir.path}/a'), 0x1c0);
      expect(await File(path).readAsBytes(), orderedEquals(kek));
      expect(await readKekFile(path), orderedEquals(kek));
    });

    test('existing KEK files with group permissions fail closed', () async {
      final path = '${dir.path}/host.sqlite.kek';
      final existing = _sampleKek(11);
      await File(path).writeAsBytes(existing, flush: true);
      await _chmod(path, '0644');
      await expectLater(
        FileKekKeyProvider(path: path).loadKek(),
        throwsStateError,
      );
      await expectLater(readKekFile(path), throwsStateError);
      expect(
        await File(path).readAsBytes(),
        orderedEquals(existing),
        reason: 'fail-closed loading must never overwrite the KEK file',
      );
    });

    test('existing KEK files with the wrong length fail closed', () async {
      final path = '${dir.path}/host.sqlite.kek';
      final existing = List<int>.generate(16, (i) => i);
      await File(path).writeAsBytes(existing, flush: true);
      await _chmod(path, '0600');
      await expectLater(
        FileKekKeyProvider(path: path).loadKek(),
        throwsStateError,
      );
      await expectLater(readKekFile(path), throwsStateError);
      expect(await File(path).readAsBytes(), orderedEquals(existing));
    });

    test('symlinked KEK paths fail closed', () async {
      final target = File('${dir.path}/real.kek');
      await target.writeAsBytes(List<int>.filled(32, 9), flush: true);
      await _chmod(target.path, '0600');
      final link = Link('${dir.path}/host.sqlite.kek');
      await link.create(target.path);
      await expectLater(
        FileKekKeyProvider(path: link.path).loadKek(),
        throwsStateError,
      );
      await expectLater(readKekFile(link.path), throwsStateError);
    });

    test('writeKekFile replaces an existing file with 0600', () async {
      final path = '${dir.path}/host.sqlite.kek';
      await File(path).writeAsBytes(List<int>.filled(32, 1), flush: true);
      await _chmod(path, '0644');
      final kek = _sampleKek(13);
      await writeKekFile(path, kek);
      expect(await _permissions(path), 0x180);
      expect(await File(path).readAsBytes(), orderedEquals(kek));
    });

    test('files with permissions wider than 0600 fail closed', () async {
      final path = '${dir.path}/host.sqlite.kek';
      await File(path).writeAsBytes(List<int>.filled(32, 2), flush: true);
      await _chmod(path, '0700');
      await expectLater(
        FileKekKeyProvider(path: path).loadKek(),
        throwsStateError,
      );
      await expectLater(readKekFile(path), throwsStateError);
    });

    test('DpapiKeyProvider rejects POSIX platforms', () async {
      await expectLater(
        DpapiKeyProvider(path: '${dir.path}/host.sqlite.kek').loadKek(),
        throwsUnsupportedError,
      );
    });
  }, skip: _isWindows ? 'POSIX-only behaviour; Linux CI covers this' : false);
}
