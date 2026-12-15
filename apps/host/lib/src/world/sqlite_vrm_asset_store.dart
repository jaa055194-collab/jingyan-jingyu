/// VRM 资产的 SQLite（元数据）+ 文件系统（字节）实现。
///
/// 布局：`<dataDir>/vrm/<ownerId>/<assetId>.glb`（字节在 media/ 之外，不进媒体备份）；
/// 元数据在 `vrm_assets` 表（迁移 910，`backup_excluded=1` 供备份/导出索引排除）。
library;

import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:crypto/crypto.dart';

import '../storage/database.dart';
import 'vrm_assets.dart';

/// SQLite+文件系统 VRM 资产存储。
final class SqliteVrmAssetStore implements VrmAssetStore {
  SqliteVrmAssetStore({
    required this.database,
    required this.rootDirectory,
  });

  final Database database;

  /// 存储根目录（通常为 `<dataDir>/vrm`）。
  final Directory rootDirectory;

  /// 每个资源的提交队列：分片按到达顺序逐个提交，避免并发重试交错追加。
  final Map<String, Future<void>> _chunkTails = <String, Future<void>>{};

  File _file(String ownerId, String assetId) =>
      File('${rootDirectory.path}/$ownerId/$assetId.glb');

  /// 串行化同一资源的字节操作；失败不会卡住后续排队者。
  Future<T> _serialized<T>(String key, Future<T> Function() body) {
    final previous = _chunkTails[key] ?? Future<void>.value();
    final result = previous.then((_) => body());
    final tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    _chunkTails[key] = tail;
    tail.whenComplete(() {
      if (identical(_chunkTails[key], tail)) _chunkTails.remove(key);
    });
    return result;
  }

  @override
  Future<Result<VrmAssetMeta>> create({
    required String ownerId,
    required String assetId,
    String? displayName,
  }) async {
    final existing = await get(ownerId, assetId);
    final current = existing.valueOrNull;
    if (current != null) {
      // 回执丢失后的重试：草稿资产就是同一次创建；已完成/已写盘仍判冲突。
      if (current.isDraft) return Ok(current);
      return err(FailureCode.conflict, 'asset already exists');
    }
    try {
      final now = DateTime.now().toUtc().toIso8601String();
      await database.query(
        'INSERT INTO vrm_assets '
        '(asset_id, owner_id, sha256, size_bytes, visibility, display_name, backup_excluded, created_at, updated_at) '
        'VALUES (?, ?, \'\', 0, \'friends\', ?, 1, ?, ?)',
        [assetId, ownerId, displayName, now, now],
      );
    } catch (_) {
      // 并发创建落败时再查一次：草稿仍可确认，已完成才是真冲突。
      try {
        final raced = await get(ownerId, assetId);
        final racedMeta = raced.valueOrNull;
        if (racedMeta != null && racedMeta.isDraft) return Ok(racedMeta);
      } catch (_) {
        // 查询也失败：按冲突处理，不再抛出未捕获异常。
      }
      return err(FailureCode.conflict, 'asset already exists');
    }
    final meta = await get(ownerId, assetId);
    if (meta.valueOrNull == null) {
      return err(FailureCode.internal, 'asset unavailable');
    }
    return Ok(meta.value!);
  }

  @override
  Future<Result<void>> writeChunk({
    required String ownerId,
    required String assetId,
    required int index,
    required List<int> bytes,
  }) => _serialized('$ownerId/$assetId', () async {
    final existing = await database.query(
      'SELECT asset_id FROM vrm_assets WHERE owner_id = ? AND asset_id = ? LIMIT 1',
      [ownerId, assetId],
    );
    if (existing.isEmpty) return err(FailureCode.notFound, 'asset not found');
    final file = _file(ownerId, assetId);
    RandomAccessFile? handle;
    try {
      await file.parent.create(recursive: true);
      // 文件本身就是分片台账：长度 = 已连续提交的字节数，区间内容 = 分片摘要。
      // 因此崩溃/重启后无需额外元数据也能判断重复、冲突与缺口。
      final committed = await file.exists() ? await file.length() : 0;
      final start = index * VrmAssetLimits.chunkBytes;
      if (start > committed) {
        // 前面的分片还没到：客户端可补发该分片后继续，属于可恢复冲突。
        return err(FailureCode.conflict, 'chunk gap');
      }
      final onDisk = committed - start;
      var verified = 0;
      if (onDisk > 0) {
        handle = await file.open(mode: FileMode.read);
        await handle.setPosition(start);
        final compared = onDisk < bytes.length ? onDisk : bytes.length;
        final recorded = await handle.read(compared);
        await handle.close();
        handle = null;
        verified = recorded.length;
        if (vrmAssetSha256(recorded) !=
            vrmAssetSha256(bytes.sublist(0, verified))) {
          return err(FailureCode.conflict, 'chunk content mismatch');
        }
        if (verified >= bytes.length) {
          // 同一分片的重复提交（回执丢失）：确认而不重复追加。
          return const Ok(null);
        }
      }
      // 只补齐磁盘上还缺的尾部；崩溃留下的同前缀残片也按同一规则续写。
      handle = await file.open(mode: FileMode.writeOnlyAppend);
      await handle.writeFrom(bytes.sublist(verified));
      await handle.flush();
      return const Ok(null);
    } catch (_) {
      return err(FailureCode.internal, 'chunk write failed');
    } finally {
      // 失败的写入也不能泄漏文件句柄。
      final open = handle;
      if (open != null) {
        try {
          await open.close();
        } catch (_) {}
      }
    }
  });

  @override
  Future<Result<VrmAssetMeta>> complete({
    required String ownerId,
    required String assetId,
    required String sha256,
    required int sizeBytes,
  }) async {
    final existing = await get(ownerId, assetId);
    final current = existing.valueOrNull;
    if (current == null) return err(FailureCode.notFound, 'asset not found');
    final normalized = sha256.toLowerCase();
    if (current.sha256 == normalized && current.sizeBytes == sizeBytes) {
      // 完成回执丢失后的重试：已经是这个结果，直接确认。
      return Ok(current);
    }
    try {
      await database.query(
        'UPDATE vrm_assets SET sha256 = ?, size_bytes = ?, updated_at = ? '
        'WHERE owner_id = ? AND asset_id = ?',
        [normalized, sizeBytes, DateTime.now().toUtc().toIso8601String(), ownerId, assetId],
      );
    } catch (_) {
      return err(FailureCode.internal, 'complete failed');
    }
    final meta = await get(ownerId, assetId);
    if (meta.valueOrNull == null) return err(FailureCode.notFound, 'asset not found');
    return Ok(meta.value!);
  }

  @override
  Future<Result<List<VrmAssetMeta>>> list(String ownerId) async {
    final rows = await database.query(
      'SELECT * FROM vrm_assets WHERE owner_id = ? ORDER BY created_at, asset_id',
      [ownerId],
    );
    return Ok(List.unmodifiable(rows.map(_toMeta).whereType<VrmAssetMeta>().toList()));
  }

  @override
  Future<Result<VrmAssetMeta?>> get(String ownerId, String assetId) async {
    final rows = await database.query(
      'SELECT * FROM vrm_assets WHERE owner_id = ? AND asset_id = ? LIMIT 1',
      [ownerId, assetId],
    );
    if (rows.isEmpty) return const Ok(null);
    return Ok(_toMeta(rows.first));
  }

  @override
  Future<Result<void>> delete(String ownerId, String assetId) async {
    await database.query(
      'DELETE FROM vrm_assets WHERE owner_id = ? AND asset_id = ?',
      [ownerId, assetId],
    );
    final file = _file(ownerId, assetId);
    if (await file.exists()) {
      try {
        await file.delete();
      } catch (_) {}
    }
    return const Ok(null);
  }

  @override
  Future<Result<void>> setVisibility(
      String ownerId, String assetId, VrmVisibility visibility) async {
    await database.query(
      'UPDATE vrm_assets SET visibility = ?, updated_at = ? '
      'WHERE owner_id = ? AND asset_id = ?',
      [visibility.wire, DateTime.now().toUtc().toIso8601String(), ownerId, assetId],
    );
    return const Ok(null);
  }

  @override
  Future<Result<List<int>?>> readBytes(String ownerId, String assetId) async {
    final file = _file(ownerId, assetId);
    if (!await file.exists()) return const Ok(null);
    return Ok(await file.readAsBytes());
  }

  @override
  Future<Result<List<int>?>> readRange(
    String ownerId,
    String assetId, {
    required int offset,
    required int length,
  }) async {
    if (offset < 0 || length < 0) return err(FailureCode.invalidArgument, 'bad range');
    final file = _file(ownerId, assetId);
    if (!await file.exists()) return const Ok(null);
    RandomAccessFile? handle;
    try {
      handle = await file.open(mode: FileMode.read);
      final size = await handle.length();
      final start = offset > size ? size : offset;
      final end = start + length > size ? size : start + length;
      await handle.setPosition(start);
      final data = await handle.read(end - start);
      return Ok(data);
    } catch (_) {
      return err(FailureCode.internal, 'read failed');
    } finally {
      final open = handle;
      if (open != null) {
        try {
          await open.close();
        } catch (_) {}
      }
    }
  }

  @override
  Future<Result<int>> ownerCount(String ownerId) async {
    final rows = await database.query(
      'SELECT COUNT(*) AS n FROM vrm_assets WHERE owner_id = ?',
      [ownerId],
    );
    return Ok((rows.first['n'] as num?)?.toInt() ?? 0);
  }

  @override
  Future<Result<int>> ownerBytes(String ownerId) async {
    final rows = await database.query(
      'SELECT COALESCE(SUM(size_bytes), 0) AS total FROM vrm_assets WHERE owner_id = ?',
      [ownerId],
    );
    return Ok((rows.first['total'] as num?)?.toInt() ?? 0);
  }

  VrmAssetMeta? _toMeta(Map<String, Object?> row) {
    try {
      return VrmAssetMeta(
        assetId: row['asset_id'] as String,
        ownerId: row['owner_id'] as String,
        sha256: row['sha256'] as String,
        sizeBytes: (row['size_bytes'] as num).toInt(),
        visibility: VrmVisibility.tryParse(row['visibility'] as String) ??
            VrmVisibility.friends,
        createdAt: DateTime.parse(row['created_at'] as String),
        updatedAt: DateTime.parse(row['updated_at'] as String),
        displayName: row['display_name'] as String?,
      );
    } catch (_) {
      return null;
    }
  }
}

/// 计算字节 SHA-256（与 vrm_assets.dart 服务层的校验一致）。
String vrmAssetSha256(List<int> bytes) => sha256.convert(bytes).toString();
