/// R3/E2 隔离恢复的归档解密端口（FR-64，§4.4 步骤 2）。
///
/// 归档是 age 密文（`.tar.age`）；身份（私钥）只属于操作者/恢复流程，绝不在
/// 宿主配置里，也不进 argv/env/日志。生产实现 [AgeRestoreDecryptor] 通过
/// stdin 把身份交给配置的绝对路径 `age`；[PlainTarRestoreDecryptor] 只用于
/// 测试与操作者明文演练，**不得**由生产配置选中。
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

/// 解密失败（安全类别码：`age_unavailable` / `age_failed` / `decrypt_failed`）。
class RestoreDecryptException implements Exception {
  const RestoreDecryptException(this.reason, {this.detail});

  final String reason;
  final String? detail;

  @override
  String toString() =>
      'RestoreDecryptException($reason${detail == null ? '' : ': $detail'})';
}

/// 把 [archivePath]（可能是 age 密文或明文 tar）写成 [outputTar] 明文 tar。
abstract interface class RestoreArchiveDecryptor {
  Future<void> decrypt({
    required String archivePath,
    required String outputTar,
  });
}

/// 明文直通：归档本身就是 tar（测试/显式明文演练）。
///
/// 绝不在生产装配中使用：生产归档必须是 `.tar.age`，否则 S4 的"明文不外泄"
/// 边界被破坏。
final class PlainTarRestoreDecryptor implements RestoreArchiveDecryptor {
  const PlainTarRestoreDecryptor();

  @override
  Future<void> decrypt({
    required String archivePath,
    required String outputTar,
  }) async {
    final source = File(archivePath);
    if (!await source.exists()) {
      throw const RestoreDecryptException('archive_missing');
    }
    final target = File(outputTar);
    await target.parent.create(recursive: true);
    final sink = await target.open(mode: FileMode.writeOnly);
    try {
      await sink.writeFrom(await source.readAsBytes());
      await sink.flush();
    } finally {
      await sink.close();
    }
  }
}

/// `age --decrypt --identity - <archive>`：身份只经 stdin 传递。
///
/// 失败/超时/输出不可写都抛 [RestoreDecryptException]；不保留任何部分明文。
final class AgeRestoreDecryptor implements RestoreArchiveDecryptor {
  AgeRestoreDecryptor({
    required this.agePath,
    required List<int> identity,
    this.timeout = const Duration(minutes: 10),
  }) : _identity = Uint8List.fromList(identity);

  final String agePath;
  final Duration timeout;
  final Uint8List _identity;

  @override
  Future<void> decrypt({
    required String archivePath,
    required String outputTar,
  }) async {
    if (agePath.isEmpty || !File(agePath).isAbsolute) {
      throw const RestoreDecryptException('age_unavailable');
    }
    if (!await File(agePath).exists()) {
      throw const RestoreDecryptException('age_unavailable');
    }
    if (_identity.isEmpty) {
      throw const RestoreDecryptException('age_identity_missing');
    }
    final target = File(outputTar);
    await target.parent.create(recursive: true);
    final Process process;
    try {
      process = await Process.start(
        agePath,
        ['--decrypt', '--identity', '-', archivePath],
        environment: {
          if (Platform.environment['SystemRoot'] != null)
            'SystemRoot': Platform.environment['SystemRoot']!,
          if (Platform.environment['TEMP'] != null)
            'TEMP': Platform.environment['TEMP']!,
          if (Platform.environment['TMP'] != null)
            'TMP': Platform.environment['TMP']!,
        },
        includeParentEnvironment: false,
      );
    } on ProcessException {
      throw const RestoreDecryptException('age_unavailable');
    }
    final sink = target.openWrite();
    final stderr = process.stderr.drain<void>();
    final writeStdin = () async {
      process.stdin.add(_identity);
      try {
        await process.stdin.close();
      } on IOException {
        // age 拒绝身份时会提前关闭 stdin；以退出码为准。
      }
    }();
    final pipe = process.stdout.pipe(sink);
    int exitCode;
    try {
      await Future.wait<void>([
        pipe,
        stderr,
        writeStdin,
        process.exitCode.then((_) {}),
      ]).timeout(timeout);
      exitCode = await process.exitCode;
    } on TimeoutException {
      process.kill(ProcessSignal.sigkill);
      try {
        await sink.close();
      } catch (_) {}
      try {
        await target.delete();
      } catch (_) {}
      throw const RestoreDecryptException('age_timeout');
    } catch (_) {
      process.kill(ProcessSignal.sigkill);
      try {
        await sink.close();
      } catch (_) {}
      try {
        await target.delete();
      } catch (_) {}
      throw const RestoreDecryptException('age_failed');
    }
    try {
      await sink.flush();
    } finally {
      await sink.close();
    }
    if (exitCode != 0) {
      try {
        await target.delete();
      } catch (_) {}
      throw RestoreDecryptException('age_failed', detail: 'exit=$exitCode');
    }
  }
}
