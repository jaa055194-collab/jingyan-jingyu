@Timeout(Duration(minutes: 5))

/// E2 远端密文副本测试（D14：只上传密文并回读核对 SHA-256）。
library;

import 'dart:convert';
import 'dart:io';

import 'package:jingyu_host/src/lifecycle/backup_remote_sink.dart';
import 'package:test/test.dart';

import 'backup_test_support.dart';

/// 远端密文对象 key（唯一合法形态：`snapshots/<id>.tar.age`）。
const String snapKey = 'snapshots/snap-1.tar.age';

Future<File> ciphertextFile(Directory dir, String name, List<int> bytes) async {
  final file = File('${dir.path}/$name');
  await file.parent.create(recursive: true);
  await file.writeAsBytes(bytes, flush: true);
  return file;
}

void main() {
  late Directory root;
  setUp(() async => root = await Directory.systemTemp.createTemp('jingyu-e2-remote-'));
  tearDown(() async {
    try {
      await root.delete(recursive: true);
    } catch (_) {}
  });

  group('DirectoryRemoteSink', () {
    test('pushes ciphertext only, re-reads and verifies SHA-256', () async {
      final remoteRoot = Directory('${root.path}/remote');
      final sink = DirectoryRemoteSink(rootDirectory: remoteRoot.path);
      final payload = utf8.encode('ciphertext-bytes-not-plaintext');
      final digest = sha256Hex(payload);
      final source = await ciphertextFile(root, 'snapshot.tar.age', payload);

      final result = await sink.pushCiphertext(
        key: snapKey,
        ciphertext: source,
        expectedSha256: digest,
      );
      expect(result.ok, isTrue);
      expect(result.verified, isTrue);
      expect(result.bytes, payload.length);
      expect(result.remoteSha256, digest);
      expect(result.reason, isNull);

      final remoteFile = File('${remoteRoot.path}/$snapKey');
      expect(remoteFile.existsSync(), isTrue);
      expect(await remoteFile.readAsBytes(), payload);
      expect(await sink.sha256Of(snapKey), digest);
      expect(await sink.listKeys(), [snapKey]);
      // 远端目录里只有这一个密文对象，没有临时文件或明文副本。
      final entries = remoteRoot.listSync(recursive: true, followLinks: false);
      final files = entries.whereType<File>().map((f) => f.path).toList();
      expect(files, hasLength(1));
      expect(
        files.single.replaceAll('\\', '/'),
        endsWith('remote/snapshots/snap-1.tar.age'),
      );
    });

    test('source digest mismatch is refused before anything is written', () async {
      final remoteRoot = Directory('${root.path}/remote');
      final sink = DirectoryRemoteSink(rootDirectory: remoteRoot.path);
      final payload = utf8.encode('ciphertext');
      final source = await ciphertextFile(root, 'snapshot.tar.age', payload);

      final result = await sink.pushCiphertext(
        key: snapKey,
        ciphertext: source,
        expectedSha256: 'f' * 64,
      );
      expect(result.ok, isFalse);
      expect(result.verified, isFalse);
      expect(result.reason, 'source_digest_mismatch');
      expect(remoteRoot.existsSync(), isFalse);
    });

    test('missing source file is a real failure', () async {
      final sink = DirectoryRemoteSink(rootDirectory: '${root.path}/remote');
      final result = await sink.pushCiphertext(
        key: snapKey,
        ciphertext: File('${root.path}/missing.tar.age'),
        expectedSha256: '0' * 64,
      );
      expect(result.ok, isFalse);
      expect(result.reason, 'source_missing');
    });

    test('only ciphertext keys are accepted (no plaintext path exists)', () async {
      final sink = DirectoryRemoteSink(rootDirectory: '${root.path}/remote');
      final payload = utf8.encode('ciphertext');
      final source = await ciphertextFile(root, 'snapshot.tar.age', payload);
      for (final key in [
        'snapshots/snap-1.tar',
        'snapshots/snap-1.sqlite',
        'snapshots/snap-1.tar.age.txt',
        '../escape.tar.age',
        'snapshots/../escape.tar.age',
        'evidence/evidence.sqlite',
        'snapshots/sub/dir/snap-1.tar.age',
        'snapshots/snap 1.tar.age',
        '',
      ]) {
        await expectLater(
          sink.pushCiphertext(
            key: key,
            ciphertext: source,
            expectedSha256: sha256Hex(payload),
          ),
          throwsA(
            isA<BackupRemoteException>().having(
              (e) => e.reason,
              'reason',
              'remote_key_invalid',
            ),
          ),
          reason: key,
        );
        await expectLater(
          sink.delete(key),
          throwsA(isA<BackupRemoteException>()),
          reason: key,
        );
        await expectLater(
          sink.sha256Of(key),
          throwsA(isA<BackupRemoteException>()),
          reason: key,
        );
      }
    });

    test('delete is idempotent and listKeys ignores non-ciphertext entries', () async {
      final remoteRoot = Directory('${root.path}/remote');
      final sink = DirectoryRemoteSink(rootDirectory: remoteRoot.path);
      final payload = utf8.encode('ciphertext');
      final source = await ciphertextFile(root, 'snapshot.tar.age', payload);
      await sink.pushCiphertext(
        key: snapKey,
        ciphertext: source,
        expectedSha256: sha256Hex(payload),
      );
      // 非密文文件不进入 key 列表。
      await ciphertextFile(remoteRoot, 'snapshots/snap-2.tar', payload);
      await ciphertextFile(remoteRoot, 'snapshots/notes.txt', payload);
      expect(await sink.listKeys(), [snapKey]);

      await sink.delete(snapKey);
      expect(await sink.listKeys(), isEmpty);
      expect(await sink.sha256Of(snapKey), isNull);
      // 再次删除不存在的对象是幂等成功。
      await sink.delete(snapKey);
    });

    test('snapshot key helper produces a ciphertext-only key', () {
      expect(
        DirectoryRemoteSink.keyForSnapshot('snap-20261204T033000Z-abcdef'),
        'snapshots/snap-20261204T033000Z-abcdef.tar.age',
      );
    });
  });

  group('NoopRemoteSink', () {
    test('is explicitly not configured and never uploads anything', () async {
      const sink = NoopRemoteSink();
      expect(sink.configured, isFalse);
      final payload = utf8.encode('ciphertext');
      final source = await ciphertextFile(root, 'snapshot.tar.age', payload);
      final result = await sink.pushCiphertext(
        key: snapKey,
        ciphertext: source,
        expectedSha256: sha256Hex(payload),
      );
      expect(result.ok, isFalse);
      expect(result.verified, isFalse);
      expect(result.reason, 'remote_disabled');
      expect(await sink.sha256Of(snapKey), isNull);
      expect(await sink.listKeys(), isEmpty);
      await sink.delete(snapKey);
    });
  });
}
