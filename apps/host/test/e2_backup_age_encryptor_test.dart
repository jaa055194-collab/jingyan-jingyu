@Timeout(Duration(minutes: 10))

/// E2 age 加密端口测试：假 runner 覆盖失败路径（真实失败、无明文回退），
/// 默认 runner 的真实 age 加密为显式 opt-in（未提供二进制时明确跳过并标注
/// “unverified”，不静默通过）。另覆盖 `BackupConfig.fromEnvironment` 的公开配置。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:jingyu_host/src/lifecycle/backup_config.dart';
import 'package:jingyu_host/src/lifecycle/backup_encryptor.dart';
import 'package:test/test.dart';

import 'backup_test_support.dart';

class _Recorded {
  String? agePath;
  List<String>? args;
  String? inputSha;
  String? outputPath;
  Duration? timeout;
}

void main() {
  late Directory root;
  setUp(() async => root = await Directory.systemTemp.createTemp('jingyu-e2-age-'));
  tearDown(() async {
    try {
      await root.delete(recursive: true);
    } catch (_) {}
  });

  /// 临时目录内的假 `age` 可执行文件路径（绝不在磁盘根目录创建文件）。
  String agePath(String name) =>
      '${root.path}/${Platform.isWindows ? '$name.exe' : name}';

  /// 让路径通过“存在且是绝对路径”的检查；假 runner 不真正执行它。
  Future<void> touchBinary(String path) async {
    final file = File(path);
    await file.parent.create(recursive: true);
    if (!file.existsSync()) await file.writeAsBytes(const [], flush: true);
  }

  Future<File> tarFile(List<int> bytes) async {
    final file = File('${root.path}/snapshot.tar');
    await file.writeAsBytes(bytes, flush: true);
    return file;
  }

  group('BackupAgeEncryptor (injected runner)', () {
    test('invokes age --encrypt --recipient <public key> and hashes the ciphertext', () async {
      final recorded = _Recorded();
      final binary = agePath('age');
      await touchBinary(binary);
      final encryptor = BackupAgeEncryptor(
        agePath: binary,
        recipientPublicKey: testAgeRecipient,
        runner: ({
          required String agePath,
          required List<String> args,
          required File input,
          required File output,
          required Duration timeout,
        }) async {
          recorded.agePath = agePath;
          recorded.args = args;
          recorded.timeout = timeout;
          final plain = await input.readAsBytes();
          recorded.inputSha = sha256Hex(plain);
          recorded.outputPath = output.path;
          final cipher = <int>[
            ...utf8.encode('age-encryption.org/v1\n'),
            ...utf8.encode('fake-header\n'),
            ...plain.reversed,
          ];
          await output.writeAsBytes(cipher, flush: true);
          return const BackupAgeRunResult(exitCode: 0, stderr: '');
        },
      );
      final plaintext = utf8.encode('tar-like-plaintext-bytes');
      final input = await tarFile(plaintext);
      final out = File('${root.path}/out/snapshot.tar.age');
      final result = await encryptor.encrypt(
        plaintextTar: input,
        ciphertextOutput: out,
      );
      expect(recorded.agePath, binary);
      expect(recorded.args, ['--encrypt', '--recipient', testAgeRecipient]);
      expect(recorded.inputSha, sha256Hex(plaintext));
      expect(recorded.timeout, const Duration(minutes: 30));
      expect(out.existsSync(), isTrue);
      final cipherBytes = await out.readAsBytes();
      expect(result.bytes, cipherBytes.length);
      expect(result.sha256, sha256Hex(cipherBytes));
      expect(
        utf8.decode(cipherBytes.sublist(0, 22)),
        'age-encryption.org/v1\n',
      );
      // 密文头部不是明文内容。
      expect(cipherBytes, isNot(orderedEquals(plaintext)));
    });

    test('non-zero age exit → age_failed, output removed, no plaintext fallback', () async {
      final binary = agePath('age');
      await touchBinary(binary);
      final encryptor = BackupAgeEncryptor(
        agePath: binary,
        recipientPublicKey: testAgeRecipient,
        runner: ({
          required String agePath,
          required List<String> args,
          required File input,
          required File output,
          required Duration timeout,
        }) async {
          // 模拟 age 写出部分输出后失败。
          await output.writeAsBytes(utf8.encode('partial'), flush: true);
          return const BackupAgeRunResult(exitCode: 1, stderr: 'boom');
        },
      );
      final out = File('${root.path}/out/snapshot.tar.age');
      await expectLater(
        encryptor.encrypt(
          plaintextTar: await tarFile(utf8.encode('plain')),
          ciphertextOutput: out,
        ),
        throwsA(
          isA<BackupCryptoException>().having((e) => e.reason, 'reason', 'age_failed'),
        ),
      );
      expect(out.existsSync(), isFalse);
    });

    test('output without the age header → age_output_invalid and removed', () async {
      final binary = agePath('age');
      await touchBinary(binary);
      final encryptor = BackupAgeEncryptor(
        agePath: binary,
        recipientPublicKey: testAgeRecipient,
        runner: ({
          required String agePath,
          required List<String> args,
          required File input,
          required File output,
          required Duration timeout,
        }) async {
          await output.writeAsBytes(utf8.encode('plaintext-pretending'), flush: true);
          return const BackupAgeRunResult(exitCode: 0, stderr: '');
        },
      );
      final out = File('${root.path}/out/snapshot.tar.age');
      await expectLater(
        encryptor.encrypt(
          plaintextTar: await tarFile(utf8.encode('plain')),
          ciphertextOutput: out,
        ),
        throwsA(
          isA<BackupCryptoException>().having(
            (e) => e.reason,
            'reason',
            'age_output_invalid',
          ),
        ),
      );
      expect(out.existsSync(), isFalse);
    });

    test('missing age binary → age_unavailable before any runner call', () async {
      var called = false;
      final encryptor = BackupAgeEncryptor(
        agePath: agePath('missing-age'),
        recipientPublicKey: testAgeRecipient,
        runner: ({
          required String agePath,
          required List<String> args,
          required File input,
          required File output,
          required Duration timeout,
        }) async {
          called = true;
          return const BackupAgeRunResult(exitCode: 0, stderr: '');
        },
      );
      await expectLater(
        encryptor.encrypt(
          plaintextTar: await tarFile(utf8.encode('plain')),
          ciphertextOutput: File('${root.path}/out/snapshot.tar.age'),
        ),
        throwsA(
          isA<BackupCryptoException>().having(
            (e) => e.reason,
            'reason',
            'age_unavailable',
          ),
        ),
      );
      expect(called, isFalse);
    });

    test('invalid recipient public key → age_recipient_invalid', () async {
      final binary = agePath('age');
      await touchBinary(binary);
      final encryptor = BackupAgeEncryptor(
        agePath: binary,
        recipientPublicKey: 'not-an-age-key',
      );
      await expectLater(
        encryptor.encrypt(
          plaintextTar: await tarFile(utf8.encode('plain')),
          ciphertextOutput: File('${root.path}/out/snapshot.tar.age'),
        ),
        throwsA(
          isA<BackupCryptoException>().having(
            (e) => e.reason,
            'reason',
            'age_recipient_invalid',
          ),
        ),
      );
    });

    test('process spawn failure → age_unavailable; timeout → age_timeout', () async {
      final binary = agePath('age');
      await touchBinary(binary);
      final unavailable = BackupAgeEncryptor(
        agePath: binary,
        recipientPublicKey: testAgeRecipient,
        runner: ({
          required String agePath,
          required List<String> args,
          required File input,
          required File output,
          required Duration timeout,
        }) async => throw const ProcessException('age', [], 'spawn failed'),
      );
      await expectLater(
        unavailable.encrypt(
          plaintextTar: await tarFile(utf8.encode('plain')),
          ciphertextOutput: File('${root.path}/out/a.tar.age'),
        ),
        throwsA(
          isA<BackupCryptoException>().having(
            (e) => e.reason,
            'reason',
            'age_unavailable',
          ),
        ),
      );
      final slow = BackupAgeEncryptor(
        agePath: binary,
        recipientPublicKey: testAgeRecipient,
        runner: ({
          required String agePath,
          required List<String> args,
          required File input,
          required File output,
          required Duration timeout,
        }) async => throw TimeoutException('age hung'),
      );
      await expectLater(
        slow.encrypt(
          plaintextTar: await tarFile(utf8.encode('plain')),
          ciphertextOutput: File('${root.path}/out/b.tar.age'),
        ),
        throwsA(
          isA<BackupCryptoException>().having(
            (e) => e.reason,
            'reason',
            'age_timeout',
          ),
        ),
      );
    });
  });

  group('real age (opt-in, evidence boundary: unverified by default)', () {
    test('encrypts a tar with a real age binary when JINGYU_TEST_AGE_BIN/RECIPIENT are provided', () async {
      final ageBin = Platform.environment['JINGYU_TEST_AGE_BIN'];
      final recipient = Platform.environment['JINGYU_TEST_AGE_RECIPIENT'];
      if (ageBin == null ||
          ageBin.isEmpty ||
          recipient == null ||
          recipient.isEmpty ||
          !File(ageBin).existsSync()) {
        markTestSkipped(
          'real age is UNVERIFIED in this environment: set JINGYU_TEST_AGE_BIN '
          '(absolute age executable) and JINGYU_TEST_AGE_RECIPIENT to exercise it; '
          'all other tests use the test encryptor port.',
        );
        return;
      }
      final encryptor = BackupAgeEncryptor(
        agePath: ageBin,
        recipientPublicKey: recipient,
      );
      final input = await tarFile(utf8.encode('real-age-plaintext-tar-bytes' * 64));
      final out = File('${root.path}/real/snapshot.tar.age');
      final result = await encryptor.encrypt(
        plaintextTar: input,
        ciphertextOutput: out,
      );
      expect(out.existsSync(), isTrue);
      expect(result.bytes, greaterThan(0));
      final bytes = await out.readAsBytes();
      expect(utf8.decode(bytes.sublist(0, 22)), 'age-encryption.org/v1\n');
      expect(result.sha256, sha256Hex(bytes));
      // 输出不是明文：长度与内容都不等于输入。
      expect(bytes.length, isNot(input.lengthSync()));
      expect(
        utf8.decode(bytes, allowMalformed: true),
        isNot(contains('real-age-plaintext-tar-bytes')),
      );
      // ignore: avoid_print
      print('REAL AGE ENCRYPTION VERIFIED: ${result.bytes} bytes, sha256=${result.sha256}');
    });
  });

  group('BackupConfig', () {
    test('fromEnvironment parses public config only (no identity/secret fields)', () {
      final data = Platform.isWindows ? r'C:\data' : '/data';
      final backup = Platform.isWindows ? r'D:\backup' : '/backup';
      final age = Platform.isWindows ? r'C:\tools\age.exe' : '/usr/local/bin/age';
      final remote = Platform.isWindows ? r'\\server\share\jingyu' : '/mnt/remote';
      final env = <String, String>{
        'JINGYU_BACKUP_ROOT': backup,
        'JINGYU_AGE_PATH': age,
        'JINGYU_BACKUP_AGE_RECIPIENT': testAgeRecipient,
        'JINGYU_BACKUP_RETENTION_DAYS': '14',
        'JINGYU_BACKUP_REMOTE_DIR': remote,
        'JINGYU_BACKUP_SCHEDULE': '04:15',
        'JINGYU_BACKUP_INCLUDE_VRM': 'true',
        // 身份/私钥即便出现在环境里也不会被读取或保存。
        'JINGYU_AGE_IDENTITY': 'AGE-SECRET-KEY-SHOULD-NEVER-BE-READ',
      };
      final config = BackupConfig.fromEnvironment(env, dataDir: data);
      expect(config.enabled, isTrue);
      expect(config.backupRoot, backup);
      expect(config.resolvedDatabasePath, endsWith('host.sqlite'));
      expect(config.resolvedMediaDir, endsWith('media'));
      expect(config.resolvedVrmDir, endsWith('vrm'));
      expect(config.resolvedEvidenceDir.toLowerCase(), contains('evidence'));
      expect(config.retentionDays, 14);
      expect(config.remoteRoot, remote);
      expect(config.scheduleTime, '04:15');
      expect(config.includeVrm, isTrue);
      expect(config.problems(), isEmpty);
      final json = jsonEncode({
        'backupRoot': config.backupRoot,
        'evidenceDir': config.resolvedEvidenceDir,
        'agePath': config.agePath,
        'recipient': config.recipientPublicKey,
      });
      expect(json, isNot(contains('AGE-SECRET-KEY')));
    });

    test('missing/invalid config is reported as concrete problems (fail closed)', () {
      final data = Platform.isWindows ? r'C:\data' : '/data';
      final backup = Platform.isWindows ? r'D:\backup' : '/backup';
      final age = Platform.isWindows ? r'C:\tools\age.exe' : '/usr/local/bin/age';
      final disabled = BackupConfig(
        dataDir: data,
        backupRoot: backup,
        backupRootExplicit: false,
        enabled: false,
      );
      expect(disabled.problems(), isEmpty);
      // 未提供根目录：备份默认不启用。
      final unset = BackupConfig.fromEnvironment(const {}, dataDir: data);
      expect(unset.enabled, isFalse);
      expect(unset.problems(), isEmpty);

      final missing = BackupConfig(dataDir: data, backupRoot: backup);
      expect(
        missing.problems(),
        containsAll(['age_path_not_absolute', 'age_recipient_invalid']),
      );
      expect(missing.validate, throwsA(isA<BackupConfigException>()));

      final relativeAge = BackupConfig(
        dataDir: data,
        backupRoot: backup,
        agePath: 'tools/age.exe',
        recipientPublicKey: testAgeRecipient,
      );
      expect(relativeAge.problems(), contains('age_path_not_absolute'));

      final evidenceOutside = BackupConfig(
        dataDir: data,
        backupRoot: backup,
        evidenceDir: Platform.isWindows ? r'C:\evidence' : '/evidence',
        agePath: age,
        recipientPublicKey: testAgeRecipient,
      );
      expect(evidenceOutside.problems(), contains('evidence_dir_outside_backup_root'));

      final remoteInside = BackupConfig(
        dataDir: data,
        backupRoot: backup,
        remoteRoot: Platform.isWindows ? r'D:\backup\remote' : '/backup/remote',
        agePath: age,
        recipientPublicKey: testAgeRecipient,
      );
      expect(remoteInside.problems(), contains('remote_root_invalid'));

      final badRetention = BackupConfig(
        dataDir: data,
        backupRoot: backup,
        agePath: age,
        recipientPublicKey: testAgeRecipient,
        retentionDays: 0,
        scheduleTime: '25:00',
      );
      expect(
        badRetention.problems(),
        containsAll(['retention_days_out_of_range', 'schedule_time_invalid']),
      );
    });
  });
}
