/// R3/E2 归档加密端口与真实 `age` 实现（FR-64）。
///
/// 宿主只持有**收件人公钥**；`age` 身份（私钥）只在恢复/演练端，绝不出现在
/// 配置、参数或日志里。加密失败/二进制缺失是**真实失败**（返回
/// `age_unavailable`/`age_failed`），绝不回退为明文归档。
///
/// `BackupAgeEncryptor` 通过 [BackupAgeRunner] 注入进程调用，测试可替换为
/// 记账型假实现（验证参数/输入/输出/退出码语义），默认实现真正调用 `age`。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

/// 加密失败（安全类别码）。
class BackupCryptoException implements Exception {
  const BackupCryptoException(this.reason);

  /// `age_unavailable` | `age_failed` | `age_output_invalid` |
  /// `age_recipient_invalid` | `age_timeout`。
  final String reason;

  @override
  String toString() => 'BackupCryptoException($reason)';
}

/// 加密结果：密文 SHA-256 与字节数。
class BackupEncryptResult {
  const BackupEncryptResult({required this.sha256, required this.bytes});

  final String sha256;
  final int bytes;
}

/// 归档加密端口（明文 tar → 密文 `.tar.age`，只写密文输出）。
abstract interface class BackupEncryptorPort {
  Future<BackupEncryptResult> encrypt({
    required File plaintextTar,
    required File ciphertextOutput,
  });
}

/// `age` 进程运行结果。
class BackupAgeRunResult {
  const BackupAgeRunResult({required this.exitCode, required this.stderr});

  final int exitCode;
  final String stderr;
}

/// `age` 进程调用器：真实实现调用配置的 `age` 可执行文件。
typedef BackupAgeRunner =
    Future<BackupAgeRunResult> Function({
      required String agePath,
      required List<String> args,
      required File input,
      required File output,
      required Duration timeout,
    });

/// 真实 `age` 收件人加密实现（`age --encrypt --recipient <public key>`）。
class BackupAgeEncryptor implements BackupEncryptorPort {
  BackupAgeEncryptor({
    required String agePath,
    required String recipientPublicKey,
    BackupAgeRunner? runner,
    this.timeout = const Duration(minutes: 30),
  }) : _agePath = agePath,
       _recipient = recipientPublicKey,
       _runner = runner ?? _defaultRunner;

  final String _agePath;
  final String _recipient;
  final BackupAgeRunner _runner;
  final Duration timeout;

  static const String ageHeader = 'age-encryption.org/v1\n';
  static final RegExp _recipientPattern = RegExp(r'^age1[0-9a-z]{58}$');
  static final RegExp _absolutePattern = RegExp(r'^(/|[A-Za-z]:[\\/]|\\\\)');

  @override
  Future<BackupEncryptResult> encrypt({
    required File plaintextTar,
    required File ciphertextOutput,
  }) async {
    if (!_recipientPattern.hasMatch(_recipient)) {
      throw const BackupCryptoException('age_recipient_invalid');
    }
    final agePath = _agePath;
    if (!_absolutePattern.hasMatch(agePath)) {
      throw const BackupCryptoException('age_unavailable');
    }
    if (Platform.isWindows && !agePath.toLowerCase().endsWith('.exe')) {
      throw const BackupCryptoException('age_unavailable');
    }
    if (!await File(agePath).exists()) {
      throw const BackupCryptoException('age_unavailable');
    }
    if (!await plaintextTar.exists()) {
      throw const BackupCryptoException('age_failed');
    }
    if (await ciphertextOutput.exists()) {
      await ciphertextOutput.delete();
    }
    await ciphertextOutput.parent.create(recursive: true);
    BackupAgeRunResult result;
    try {
      result = await _runner(
        agePath: agePath,
        args: ['--encrypt', '--recipient', _recipient],
        input: plaintextTar,
        output: ciphertextOutput,
        timeout: timeout,
      );
    } on BackupCryptoException {
      await _removeQuietly(ciphertextOutput);
      rethrow;
    } on ProcessException {
      await _removeQuietly(ciphertextOutput);
      throw const BackupCryptoException('age_unavailable');
    } on TimeoutException {
      await _removeQuietly(ciphertextOutput);
      throw const BackupCryptoException('age_timeout');
    } catch (_) {
      await _removeQuietly(ciphertextOutput);
      throw const BackupCryptoException('age_failed');
    }
    if (result.exitCode != 0) {
      await _removeQuietly(ciphertextOutput);
      throw const BackupCryptoException('age_failed');
    }
    if (!await ciphertextOutput.exists()) {
      throw const BackupCryptoException('age_output_invalid');
    }
    final bytes = await ciphertextOutput.length();
    if (bytes <= ageHeader.length) {
      await _removeQuietly(ciphertextOutput);
      throw const BackupCryptoException('age_output_invalid');
    }
    // 只读取文件头校验 age 魔数，不把整份密文读入内存。
    final handle = await ciphertextOutput.open(mode: FileMode.read);
    try {
      final head = await handle.read(ageHeader.length);
      if (!_hasAgeHeader(head)) {
        await handle.close();
        await _removeQuietly(ciphertextOutput);
        throw const BackupCryptoException('age_output_invalid');
      }
    } finally {
      await handle.close();
    }
    final digest = await sha256.bind(ciphertextOutput.openRead()).single;
    return BackupEncryptResult(sha256: digest.toString(), bytes: bytes);
  }

  static bool _hasAgeHeader(List<int> head) {
    final expected = ascii.encode(ageHeader);
    if (head.length < expected.length) return false;
    for (var i = 0; i < expected.length; i++) {
      if (head[i] != expected[i]) return false;
    }
    return true;
  }

  static Future<void> _removeQuietly(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {
      // 清理失败不覆盖原始失败类别；暂存目录随后整体丢弃。
    }
  }

  /// 默认运行器：明文 tar 从 stdin 进入 `age`，密文字节从 stdout 流式写文件。
  static Future<BackupAgeRunResult> _defaultRunner({
    required String agePath,
    required List<String> args,
    required File input,
    required File output,
    required Duration timeout,
  }) async {
    final process = await Process.start(agePath, args, runInShell: false);
    final stderrFuture = process.stderr
        .transform(utf8.decoder)
        .join()
        .catchError((Object _) => '');
    final sink = output.openWrite();
    final stdoutFuture = process.stdout.pipe(sink).catchError((Object _) {});
    final stdinFuture = input.openRead().pipe(process.stdin).catchError((Object _) {});
    int exitCode;
    try {
      exitCode = await process.exitCode.timeout(timeout);
    } on TimeoutException {
      process.kill();
      exitCode = -1;
    }
    await stdinFuture;
    await stdoutFuture;
    await sink.close().catchError((Object _) {});
    final stderrText = await stderrFuture;
    return BackupAgeRunResult(exitCode: exitCode, stderr: stderrText);
  }
}

