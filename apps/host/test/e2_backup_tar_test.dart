@Timeout(Duration(minutes: 5))

/// E2 tar 归档层测试：ustar 严格读取、白名单成员、确定性写入、路径安全与损坏拒绝。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:jingyu_host/src/lifecycle/backup_tar.dart';
import 'package:test/test.dart';

import 'backup_test_support.dart';

void main() {
  late Directory root;
  setUp(() async => root = await Directory.systemTemp.createTemp('jingyu-e2-tar-'));
  tearDown(() async {
    try {
      await root.delete(recursive: true);
    } catch (_) {}
  });

  Future<File> sampleTar(
    String name, {
    List<BackupTarMember>? members,
  }) async {
    final file = File('${root.path}/$name');
    await writeBackupTar(
      file,
      members ??
          [
            BackupTarMember.bytes(
              backupManifestMember,
              utf8.encode('{"schemaVersion":1}'),
            ),
            BackupTarMember.bytes('media/att-1', utf8.encode('hello media')),
            BackupTarMember.bytes(
              'vrm/owner-1/asset-1',
              List<int>.generate(1500, (i) => i % 251),
            ),
            BackupTarMember.bytes(
              backupDatabaseMember,
              utf8.encode('sqlite-bytes'),
            ),
          ],
    );
    return file;
  }

  group('tar writer/reader', () {
    test('round-trips whitelisted members with canonical order and digests', () async {
      final archive = await sampleTar('ok.tar');
      final members = await inspectBackupTar(archive);
      expect(
        members.keys.toList(),
        [
          backupDatabaseMember,
          backupManifestMember,
          'media/att-1',
          'vrm/owner-1/asset-1',
        ],
      );
      expect(members[backupDatabaseMember]!.size, utf8.encode('sqlite-bytes').length);
      expect(
        members[backupDatabaseMember]!.sha256,
        sha256Hex(utf8.encode('sqlite-bytes')),
      );
      expect(members['media/att-1']!.sha256, sha256Hex(utf8.encode('hello media')));
      expect(members['vrm/owner-1/asset-1']!.size, 1500);

      final out = Directory('${root.path}/out');
      await extractBackupTar(archive, out);
      expect(await File('${out.path}/host.sqlite').readAsString(), 'sqlite-bytes');
      expect(
        await File('${out.path}/media/att-1').readAsString(),
        'hello media',
      );
      expect(
        await File('${out.path}/vrm/owner-1/asset-1').readAsBytes(),
        List<int>.generate(1500, (i) => i % 251),
      );
      // 只解出白名单路径（无多余文件、无路径穿越）。
      expect(
        out
            .listSync(recursive: true, followLinks: false)
            .whereType<File>()
            .length,
        4,
      );
    });

    test('extract with `only` extracts just the selected member', () async {
      final archive = await sampleTar('only.tar');
      final out = Directory('${root.path}/only-out');
      await extractBackupTar(archive, out, only: {'manifest.json'});
      expect(
        out
            .listSync(recursive: true, followLinks: false)
            .whereType<File>()
            .map((f) => f.path),
        ['${out.path}${Platform.pathSeparator}manifest.json'],
      );
    });

    test('writer output is deterministic (fixed headers/mtime/order)', () async {
      final first = await sampleTar('det1.tar');
      final second = await sampleTar('det2.tar');
      expect(await first.readAsBytes(), await second.readAsBytes());
      // 512 字节块对齐。
      expect(await first.length() % 512, 0);
    });

    test('writer refuses non-whitelisted or duplicate members', () async {
      await expectLater(
        writeBackupTar(File('${root.path}/bad1.tar'), [
          BackupTarMember.bytes('evidence/evidence.sqlite', const [1]),
        ]),
        throwsA(
          isA<BackupTarException>().having((e) => e.reason, 'reason', 'archive_members'),
        ),
      );
      await expectLater(
        writeBackupTar(File('${root.path}/bad2.tar'), [
          BackupTarMember.bytes('media/a', const [1]),
          BackupTarMember.bytes('media/a', const [2]),
        ]),
        throwsA(
          isA<BackupTarException>().having(
            (e) => e.reason,
            'reason',
            'archive_duplicate_member',
          ),
        ),
      );
    });
  });

  group('adversarial member names', () {
    test('isBackupMemberName accepts only the generated whitelist shapes', () {
      for (final name in [
        'host.sqlite',
        'host.sqlite.kek',
        'manifest.json',
        'media/att-1',
        'media/Ab_9-z',
        'vrm/owner-1/asset-1',
      ]) {
        expect(isBackupMemberName(name), isTrue, reason: name);
      }
      for (final name in [
        '',
        'host.sqlite-wal',
        'media/../escape',
        'media/a/b',
        'media/',
        'vrm/only-owner',
        'vrm/a/b/c',
        'evidence/evidence.sqlite',
        '/etc/passwd',
        r'media\evil',
        'media/a b',
        'media/.hidden',
        'other/file',
        'media/a/../b',
      ]) {
        expect(isBackupMemberName(name), isFalse, reason: name);
      }
    });

    test('generated member helpers', () {
      expect(backupMediaMember('att-1'), 'media/att-1');
      expect(backupVrmMember('owner-1', 'asset-1'), 'vrm/owner-1/asset-1');
    });
  });

  group('corruption is rejected fail-closed', () {
    test('truncated archive', () async {
      final archive = await sampleTar('trunc.tar');
      final bytes = await archive.readAsBytes();
      final truncated = File('${root.path}/trunc2.tar');
      await truncated.writeAsBytes(bytes.sublist(0, bytes.length - 512), flush: true);
      await expectLater(
        inspectBackupTar(truncated),
        throwsA(
          isA<BackupTarException>().having((e) => e.reason, 'reason', 'archive_trailing_data'),
        ),
      );
      // 非 512 对齐 → 截断。
      final misaligned = File('${root.path}/misaligned.tar');
      await misaligned.writeAsBytes(bytes.sublist(0, bytes.length - 7), flush: true);
      await expectLater(
        inspectBackupTar(misaligned),
        throwsA(
          isA<BackupTarException>().having((e) => e.reason, 'reason', 'archive_truncated'),
        ),
      );
    });

    test('non-whitelisted member name in a crafted archive', () async {
      final archive = await sampleTar('name.tar');
      final bytes = Uint8List.fromList(await archive.readAsBytes());
      // 把第一个成员名从 host.sqlite 改成同长度的 "evil" 填充（校验和同步重算）。
      const replacement = 'evil';
      bytes.fillRange(0, replacement.length, 0);
      for (var i = 0; i < replacement.length; i++) {
        bytes[i] = replacement.codeUnitAt(i);
      }
      bytes[148] = 0x20;
      bytes[149] = 0x20;
      bytes[150] = 0x20;
      bytes[151] = 0x20;
      bytes[152] = 0x20;
      bytes[153] = 0x20;
      bytes[154] = 0x20;
      bytes[155] = 0x20;
      var checksum = 0;
      for (var i = 0; i < 512; i++) {
        checksum += bytes[i];
      }
      final sum = checksum.toRadixString(8).padLeft(6, '0');
      for (var i = 0; i < 6; i++) {
        bytes[148 + i] = sum.codeUnitAt(i);
      }
      bytes[154] = 0;
      bytes[155] = 0x20;
      final crafted = File('${root.path}/name2.tar');
      await crafted.writeAsBytes(bytes, flush: true);
      await expectLater(
        inspectBackupTar(crafted),
        throwsA(
          isA<BackupTarException>().having((e) => e.reason, 'reason', 'archive_members'),
        ),
      );
    });

    test('symlink typeflag and header checksum corruption', () async {
      final archive = await sampleTar('type.tar');
      final original = await archive.readAsBytes();

      // typeflag '2'（符号链接）→ 拒绝，即使校验和重算。
      final symlink = Uint8List.fromList(original);
      symlink[156] = 0x32;
      symlink[148] = 0x20;
      for (var i = 149; i < 156; i++) {
        symlink[i] = 0x20;
      }
      var checksum = 0;
      for (var i = 0; i < 512; i++) {
        checksum += symlink[i];
      }
      final sum = checksum.toRadixString(8).padLeft(6, '0');
      for (var i = 0; i < 6; i++) {
        symlink[148 + i] = sum.codeUnitAt(i);
      }
      symlink[154] = 0;
      symlink[155] = 0x20;
      final symlinkFile = File('${root.path}/symlink.tar');
      await symlinkFile.writeAsBytes(symlink, flush: true);
      await expectLater(
        inspectBackupTar(symlinkFile),
        throwsA(
          isA<BackupTarException>().having((e) => e.reason, 'reason', 'archive_members'),
        ),
      );

      // 篡改头部一个字节但不更新校验和 → archive_checksum。
      final badChecksum = Uint8List.fromList(original);
      badChecksum[0] = badChecksum[0] ^ 0x01;
      final badFile = File('${root.path}/checksum.tar');
      await badFile.writeAsBytes(badChecksum, flush: true);
      await expectLater(
        inspectBackupTar(badFile),
        throwsA(
          isA<BackupTarException>().having((e) => e.reason, 'reason', 'archive_checksum'),
        ),
      );
    });

    test('trailing data after the two zero blocks is rejected', () async {
      final archive = await sampleTar('trail.tar');
      final bytes = await archive.readAsBytes();
      final trailing = File('${root.path}/trailing.tar');
      await trailing.writeAsBytes([...bytes, ...List<int>.filled(512, 0)], flush: true);
      await expectLater(
        inspectBackupTar(trailing),
        throwsA(isA<BackupTarException>()),
      );
    });

    test('payload flip is detected by manifest comparison, not silently accepted', () async {
      final archive = await sampleTar('flip.tar');
      final bytes = Uint8List.fromList(await archive.readAsBytes());
      // 翻转第一个成员数据区（host.sqlite 内容）的一个字节。
      final index = bytes.indexOf(utf8.encode('sqlite-bytes')[0]) + 7;
      // 找到 "sqlite-bytes" 的准确位置。
      final text = latin1.decode(bytes);
      final pos = text.indexOf('sqlite-bytes');
      expect(pos, greaterThan(0));
      final target = pos + 0;
      bytes[target] = bytes[target] ^ 0x20;
      final flipped = File('${root.path}/flipped.tar');
      await flipped.writeAsBytes(bytes, flush: true);
      final members = await inspectBackupTar(flipped);
      expect(members[backupDatabaseMember]!.sha256, isNot(sha256Hex(utf8.encode('sqlite-bytes'))));
      expect(index, greaterThan(0));
    });
  });
}
