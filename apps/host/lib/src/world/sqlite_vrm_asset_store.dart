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

  File _file(String ownerId, String assetId) =>
      File('${rootDirectory.path}/$ownerId/$assetId.glb');

  @override
  Future<Result<VrmAssetMeta>> create({
    required String ownerId,
    required String assetId,
    String? displayName,
  }) async {
    final now = DateTime.now().toUtc().toIso8601String();
    try {
      await database.query(
        'INSERT INTO vrm_assets '
        '(asset_id, owner_id, sha256, size_bytes, visibility, display_name, backup_excluded, created_at, updated_at) '
        'VALUES (?, ?, \'\', 0, \'friends\', ?, 1, ?, ?)',
        [assetId, ownerId, displayName, now, now],
      );
    } catch (e) {
      return err(FailureCode.conflict, 'asset already exists');
    }
    final meta = await get(ownerId, assetId);
    return Ok(meta.value!);
  }

  @override
  Future<Result<void>> writeChunk({
    required String ownerId,
    required String assetId,
    required int index,
    required List<int> bytes,
  }) async {
    final file = _file(ownerId, assetId);
    try {
      await file.parent.create(recursive: true);
      final raf = await file.open(mode: FileMode.writeOnlyAppend);
      // 仅支持按序追加分片（与客户端分片上传顺序一致）。
      await raf.writeFrom(bytes);
      await raf.close();
      return const Ok(null);
    } catch (_) {
      return err(FailureCode.internal, 'chunk write failed');
    }
  }

  @override
  Future<Result<VrmAssetMeta>> complete({
    required String ownerId,
    required String assetId,
    required String sha256,
    required int sizeBytes,
  }) async {
    try {
      await database.query(
        'UPDATE vrm_assets SET sha256 = ?, size_bytes = ?, updated_at = ? '
        'WHERE owner_id = ? AND asset_id = ?',
        [sha256.toLowerCase(), sizeBytes, DateTime.now().toUtc().toIso8601String(), ownerId, assetId],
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
