/// R3/E2 可选远端密文副本端口（FR-64）。
///
/// 硬约束：端口**只接受密文**（key 必须是 `snapshots/<id>.tar.age`），不存在
/// 上传明文的任何方法；推送后回读并核对 SHA-256。远端不可用/摘要不符是真实
/// 失败（`remote_verified=0`），本地副本不受影响，绝不降级为明文上传。
///
/// `DirectoryRemoteSink` 是唯一实现的“远端”形态（目录模拟）；真实远端服务
/// 属于已批准的未验证边界（evidence boundary）。
library;

import 'dart:io';

import 'package:crypto/crypto.dart';

/// 远端操作失败（安全类别码）。
class BackupRemoteException implements Exception {
  const BackupRemoteException(this.reason);

  final String reason;

  @override
  String toString() => 'BackupRemoteException($reason)';
}

/// 推送结果。
class BackupRemotePushResult {
  const BackupRemotePushResult({
    required this.ok,
    required this.verified,
    required this.bytes,
    this.remoteSha256,
    this.reason,
  });

  final bool ok;

  /// 回读远端对象后的 SHA-256 与期望一致。
  final bool verified;
  final int bytes;
  final String? remoteSha256;
  final String? reason;
}

/// 远端密文副本端口。
abstract interface class BackupRemoteSink {
  /// 是否已配置（`NoopRemoteSink` 为 false）。
  bool get configured;

  /// 推送**密文**并回读校验 SHA-256。
  Future<BackupRemotePushResult> pushCiphertext({
    required String key,
    required File ciphertext,
    required String expectedSha256,
  });

  /// 删除远端对象（不存在视为成功，幂等）。
  Future<void> delete(String key);

  /// 远端对象当前 SHA-256；不存在返回 null。
  Future<String?> sha256Of(String key);

  /// 列出现有密文对象 key。
  Future<List<String>> listKeys();
}

/// 未配置远端时的默认实现：所有操作都是显式的“未配置”，绝不上传任何内容。
class NoopRemoteSink implements BackupRemoteSink {
  const NoopRemoteSink();

  @override
  bool get configured => false;

  @override
  Future<BackupRemotePushResult> pushCiphertext({
    required String key,
    required File ciphertext,
    required String expectedSha256,
  }) async => const BackupRemotePushResult(
    ok: false,
    verified: false,
    bytes: 0,
    reason: 'remote_disabled',
  );

  @override
  Future<void> delete(String key) async {}

  @override
  Future<String?> sha256Of(String key) async => null;

  @override
  Future<List<String>> listKeys() async => const [];
}

/// 目录型远端副本（ciphertext-only）：只接受 `snapshots/<id>.tar.age`。
class DirectoryRemoteSink implements BackupRemoteSink {
  DirectoryRemoteSink({required String rootDirectory})
    : _root = Directory(rootDirectory).absolute;

  final Directory _root;

  static final RegExp _keyPattern = RegExp(
    r'^snapshots/[A-Za-z0-9_-]{1,120}\.tar\.age$',
  );

  /// 快照密文 key。
  static String keyForSnapshot(String snapshotId) =>
      'snapshots/$snapshotId.tar.age';

  @override
  bool get configured => true;

  File _fileFor(String key) {
    if (!_keyPattern.hasMatch(key)) {
      throw const BackupRemoteException('remote_key_invalid');
    }
    final sep = Platform.pathSeparator;
    return File('${_root.path}$sep${key.split('/').join(sep)}');
  }

  @override
  Future<BackupRemotePushResult> pushCiphertext({
    required String key,
    required File ciphertext,
    required String expectedSha256,
  }) async {
    final target = _fileFor(key);
    if (!await ciphertext.exists()) {
      return const BackupRemotePushResult(
        ok: false,
        verified: false,
        bytes: 0,
        reason: 'source_missing',
      );
    }
    final sourceDigest = await _sha256File(ciphertext);
    if (sourceDigest != expectedSha256.toLowerCase()) {
      return const BackupRemotePushResult(
        ok: false,
        verified: false,
        bytes: 0,
        reason: 'source_digest_mismatch',
      );
    }
    final size = await ciphertext.length();
    final temp = File(
      '${target.path}.tmp-${DateTime.now().microsecondsSinceEpoch}',
    );
    try {
      await target.parent.create(recursive: true);
      await ciphertext.copy(temp.path);
      final handle = await temp.open(mode: FileMode.append);
      try {
        await handle.flush();
      } finally {
        await handle.close();
      }
      if (await target.exists()) await target.delete();
      await temp.rename(target.path);
    } catch (_) {
      try {
        if (await temp.exists()) await temp.delete();
      } catch (_) {
        // 清理失败不覆盖真实失败类别。
      }
      return const BackupRemotePushResult(
        ok: false,
        verified: false,
        bytes: 0,
        reason: 'remote_write_failed',
      );
    }
    // 回读核对：远端对象必须与期望密文摘要逐字节一致。
    final remoteDigest = await _sha256File(target);
    if (remoteDigest != expectedSha256.toLowerCase()) {
      try {
        await target.delete();
      } catch (_) {
        // 摘要不符的远端对象已尝试删除；真实原因照实返回。
      }
      return BackupRemotePushResult(
        ok: false,
        verified: false,
        bytes: size,
        remoteSha256: remoteDigest,
        reason: 'remote_sha256_mismatch',
      );
    }
    return BackupRemotePushResult(
      ok: true,
      verified: true,
      bytes: size,
      remoteSha256: remoteDigest,
    );
  }

  @override
  Future<void> delete(String key) async {
    final target = _fileFor(key);
    if (await target.exists()) {
      await target.delete();
    }
  }

  @override
  Future<String?> sha256Of(String key) async {
    final target = _fileFor(key);
    if (!await target.exists()) return null;
    return _sha256File(target);
  }

  @override
  Future<List<String>> listKeys() async {
    final dir = Directory('${_root.path}${Platform.pathSeparator}snapshots');
    if (!await dir.exists()) return const [];
    final keys = <String>[];
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is! File) continue;
      final name = entity.uri.pathSegments.isEmpty
          ? ''
          : entity.uri.pathSegments.last;
      final key = 'snapshots/$name';
      if (_keyPattern.hasMatch(key)) keys.add(key);
    }
    keys.sort();
    return keys;
  }

  static Future<String> _sha256File(File file) async {
    final digest = await sha256.bind(file.openRead()).single;
    return digest.toString();
  }
}
