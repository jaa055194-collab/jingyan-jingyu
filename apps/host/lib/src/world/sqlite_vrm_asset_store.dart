/// VRM 资产的 SQLite（元数据）+ 文件系统（字节）实现。
///
/// 布局：`<dataDir>/vrm/<ownerId>/<assetId>.part`（上传中的草稿残片）与
/// `<dataDir>/vrm/<ownerId>/<assetId>.glb`（校验完成并发布的最终文件）；
/// 字节在 media/ 之外，不进媒体备份；元数据在 `vrm_assets` 表（迁移 910，
/// `backup_excluded=1` 供备份/导出索引排除）。
///
/// 原子发布顺序：草稿分片全部落在 `.part` → `complete` 串行核对总长度与
/// SHA-256 → 同目录原子改名 `.part` → `.glb` → 同一事务语义更新索引行
/// （sha256/size_bytes 写入即发布）。任何一步中断都只留下草稿 + 残片或孤儿
/// 文件，读者始终读不到未完成内容；首次发布失败时不存在可读索引。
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
    this.clock = const SystemClock(),
  });

  final Database database;

  /// 存储根目录（通常为 `<dataDir>/vrm`）。
  final Directory rootDirectory;
  final Clock clock;

  /// 每个资源的提交队列：分片/完成/删除按到达顺序逐个执行，避免并发重试交错。
  final Map<String, Future<void>> _chunkTails = <String, Future<void>>{};

  File _finalFile(String ownerId, String assetId) =>
      File('${rootDirectory.path}/$ownerId/$assetId.glb');

  File _partFile(String ownerId, String assetId) =>
      File('${rootDirectory.path}/$ownerId/$assetId.part');

  /// 串行化同一资源的字节与索引操作；失败不会卡住后续排队者。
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

  Future<VrmAssetMeta?> _metaRow(String ownerId, String assetId) async {
    final rows = await database.query(
      'SELECT * FROM vrm_assets WHERE owner_id = ? AND asset_id = ? LIMIT 1',
      [ownerId, assetId],
    );
    if (rows.isEmpty) return null;
    return _toMeta(rows.first);
  }

  Future<void> _deleteQuietly(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  /// 流式计算文件 SHA-256，并显式关闭句柄（Windows 下改名需要先释放句柄）。
  Future<String> _sha256OfFile(File file) async {
    final handle = await file.open(mode: FileMode.read);
    final capture = _DigestSinkCapture();
    final digest = sha256.startChunkedConversion(capture);
    try {
      final length = await handle.length();
      var offset = 0;
      while (offset < length) {
        final chunk = await handle.read(512 * 1024);
        if (chunk.isEmpty) break;
        digest.add(chunk);
        offset += chunk.length;
      }
      digest.close();
      return capture.digest?.toString() ?? '';
    } finally {
      await handle.close();
    }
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
      final now = clock.now().toUtc().toIso8601String();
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
    final meta = await _metaRow(ownerId, assetId);
    if (meta == null) return err(FailureCode.notFound, 'asset not found');
    if (!meta.isDraft) {
      final offset = index * VrmAssetLimits.chunkBytes;
      final remaining = meta.sizeBytes - offset;
      final length = remaining < VrmAssetLimits.chunkBytes ? remaining : VrmAssetLimits.chunkBytes;
      if (index < 0 || length <= 0 || bytes.length != length) {
        return err(FailureCode.conflict, 'published asset');
      }
      RandomAccessFile? reader;
      try {
        reader = await _finalFile(ownerId, assetId).open(mode: FileMode.read);
        await reader.setPosition(offset);
        final saved = await reader.read(length);
        if (saved.length == length && sha256.convert(saved) == sha256.convert(bytes)) {
          return const Ok(null);
        }
        return err(FailureCode.conflict, 'published asset');
      } on FileSystemException {
        return err(FailureCode.internal, 'read failed');
      } finally {
        await reader?.close();
      }
    }
    final file = _partFile(ownerId, assetId);
    RandomAccessFile? handle;
    var appended = false;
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
      await handle.close();
      handle = null;
      appended = true;
      if (meta.isDraft && appended) {
        // 草稿续传刷新存活时间：进行中的上传不会被残片回收误删。
        await database.query(
          'UPDATE vrm_assets SET updated_at = ? WHERE owner_id = ? AND asset_id = ?',
          [clock.now().toUtc().toIso8601String(), ownerId, assetId],
        );
      }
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
  }) => _serialized('$ownerId/$assetId', () async {
    final current = await _metaRow(ownerId, assetId);
    if (current == null) return err(FailureCode.notFound, 'asset not found');
    final normalized = sha256.toLowerCase();
    if (!current.isDraft) {
      // 完成回执丢失后的重试：已经是这个结果就幂等确认；否则判冲突。
      if (current.sha256 == normalized && current.sizeBytes == sizeBytes) {
        return Ok(current);
      }
      return err(FailureCode.conflict, 'asset already completed');
    }
    if (sizeBytes <= 0) return err(FailureCode.invalidArgument, 'bad size');
    final part = _partFile(ownerId, assetId);
    if (!await part.exists()) {
      return err(FailureCode.conflict, 'bytes missing');
    }
    final length = await part.length();
    if (length != sizeBytes) {
      return err(FailureCode.conflict, 'size mismatch');
    }
    String actual;
    try {
      actual = await _sha256OfFile(part);
    } catch (_) {
      return err(FailureCode.internal, 'complete failed');
    }
    if (actual != normalized) {
      return err(FailureCode.conflict, 'sha256 mismatch');
    }
    // 原子发布：先在同目录改名落位最终字节，再写索引。失败时回滚改名，
    // 索引保持草稿态，对外不可读；恢复流程会回收残片。
    final target = _finalFile(ownerId, assetId);
    try {
      await target.parent.create(recursive: true);
      if (await target.exists()) await target.delete();
      await part.rename(target.path);
    } catch (_) {
      return err(FailureCode.internal, 'complete failed');
    }
    try {
      await database.query(
        'UPDATE vrm_assets SET sha256 = ?, size_bytes = ?, updated_at = ? '
        'WHERE owner_id = ? AND asset_id = ?',
        [
          normalized,
          sizeBytes,
          clock.now().toUtc().toIso8601String(),
          ownerId,
          assetId,
        ],
      );
    } catch (_) {
      // 索引未发布：把已改名的字节退回草稿残片，保持"首次失败无可读索引"。
      try {
        await target.rename(part.path);
      } catch (_) {
        await _deleteQuietly(target);
      }
      return err(FailureCode.internal, 'complete failed');
    }
    final meta = await get(ownerId, assetId);
    if (meta.valueOrNull == null) return err(FailureCode.notFound, 'asset not found');
    return Ok(meta.value!);
  });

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
  Future<Result<void>> delete(String ownerId, String assetId) =>
      _serialized('$ownerId/$assetId', () async {
        final removed = await database.transaction((tx) async {
          final refs = await tx.query(
            '''SELECT 1 FROM world_avatar_active a
               JOIN world_avatars v USING(owner_id, device_id, avatar_id)
               JOIN vrm_assets m ON m.owner_id = v.owner_id AND m.sha256 = v.model_id
               WHERE m.owner_id = ? AND m.asset_id = ? AND v.kind = 'vrm' LIMIT 1''',
            [ownerId, assetId],
          );
          if (refs.isNotEmpty) return false;
          await tx.query(
            'DELETE FROM vrm_assets WHERE owner_id = ? AND asset_id = ?',
            [ownerId, assetId],
          );
          return true;
        });
        if (!removed) return err(FailureCode.conflict, 'avatar in use');
        await _deleteQuietly(_partFile(ownerId, assetId));
        await _deleteQuietly(_finalFile(ownerId, assetId));
        return const Ok(null);
      });

  @override
  Future<Result<void>> setVisibility(
      String ownerId, String assetId, VrmVisibility visibility) async {
    await database.query(
      'UPDATE vrm_assets SET visibility = ?, updated_at = ? '
      'WHERE owner_id = ? AND asset_id = ?',
      [visibility.wire, clock.now().toUtc().toIso8601String(), ownerId, assetId],
    );
    return const Ok(null);
  }

  @override
  Future<Result<List<int>?>> readBytes(String ownerId, String assetId) =>
      _serialized('$ownerId/$assetId', () async {
    final meta = await _metaRow(ownerId, assetId);
    if (meta == null) return const Ok(null);
    final file =
        meta.isDraft ? _partFile(ownerId, assetId) : _finalFile(ownerId, assetId);
    if (!await file.exists()) return const Ok(null);
    return Ok(await file.readAsBytes());
  });

  @override
  Future<Result<List<int>?>> readRange(
    String ownerId,
    String assetId, {
    required int offset,
    required int length,
  }) => _serialized('$ownerId/$assetId', () async {
    if (offset < 0 || length < 0) return err(FailureCode.invalidArgument, 'bad range');
    // 下载分块只读已发布文件；草稿/未完成永不分发。
    final meta = await _metaRow(ownerId, assetId);
    if (meta == null || meta.isDraft) return const Ok(null);
    final file = _finalFile(ownerId, assetId);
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
  });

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

  @override
  Future<Result<int>> expireDrafts({
    required DateTime now,
    required Duration ttl,
    String? ownerId,
  }) async {
    final cutoff = now.toUtc().subtract(ttl).toIso8601String();
    final rows = ownerId == null
        ? await database.query(
            'SELECT owner_id, asset_id FROM vrm_assets '
            "WHERE sha256 = '' AND size_bytes = 0 AND updated_at < ?",
            [cutoff],
          )
        : await database.query(
            'SELECT owner_id, asset_id FROM vrm_assets '
            "WHERE owner_id = ? AND sha256 = '' AND size_bytes = 0 AND updated_at < ?",
            [ownerId, cutoff],
          );
    var removed = 0;
    for (final row in rows) {
      final owner = row['owner_id'] as String;
      final asset = row['asset_id'] as String;
      final deleted = await _serialized('$owner/$asset', () async {
        // 二次确认仍是过期草稿（期间可能有分片刷新/完成）。
        final current = await _metaRow(owner, asset);
        if (current == null || !current.isDraft) return false;
        if (!current.updatedAt.toUtc().isBefore(now.toUtc().subtract(ttl))) {
          return false;
        }
        await database.query(
          'DELETE FROM vrm_assets WHERE owner_id = ? AND asset_id = ?',
          [owner, asset],
        );
        await _deleteQuietly(_partFile(owner, asset));
        await _deleteQuietly(_finalFile(owner, asset));
        return true;
      });
      if (deleted) removed += 1;
    }
    return Ok(removed);
  }

  @override
  Future<Result<VrmRecoveryReport>> recover({
    required DateTime now,
    required Duration draftTtl,
  }) async {
    var report = const VrmRecoveryReport();
    final expired = await expireDrafts(now: now, ttl: draftTtl);
    if (expired.isErr) return Err(expired.failureOrNull!);
    report = report.plus(expiredDrafts: expired.valueOrNull ?? 0);

    // 已发布索引与落地字节复核：缺失或长度不符即撤下索引（fail closed）。
    final rows = await database.query(
      'SELECT owner_id, asset_id, sha256, size_bytes FROM vrm_assets',
    );
    final expected = <String>{};
    var invalid = 0;
    for (final row in rows) {
      final owner = row['owner_id'] as String;
      final asset = row['asset_id'] as String;
      final sha = row['sha256'] as String;
      final size = (row['size_bytes'] as num?)?.toInt() ?? 0;
      final isDraft = sha.isEmpty && size == 0;
      if (isDraft) {
        expected.add('$owner/$asset.part');
        continue;
      }
      final finalFile = _finalFile(owner, asset);
      var valid = false;
      if (await finalFile.exists()) {
        try {
          valid = await finalFile.length() == size && await _sha256OfFile(finalFile) == sha;
        } catch (_) {
          valid = false;
        }
      }
      if (!valid) {
        await database.query(
          'DELETE FROM vrm_assets WHERE owner_id = ? AND asset_id = ?',
          [owner, asset],
        );
        await _deleteQuietly(finalFile);
        invalid += 1;
        continue;
      }
      expected.add('$owner/$asset.glb');
    }
    report = report.plus(removedInvalidIndex: invalid);

    // 孤儿文件：没有对应索引行的残片/临时文件/已撤下文件的残留。
    var orphans = 0;
    if (await rootDirectory.exists()) {
      await for (final entity in rootDirectory.list(recursive: true, followLinks: false)) {
        if (entity is! File) continue;
        final normalized = entity.path.replaceAll('\\', '/');
        final root = rootDirectory.path.replaceAll('\\', '/').replaceAll(RegExp(r'/+$'), '');
        final relative = normalized.startsWith('$root/')
            ? normalized.substring(root.length + 1)
            : entity.uri.pathSegments.last;
        if (expected.contains(relative)) continue;
        await _deleteQuietly(entity);
        orphans += 1;
      }
    }
    report = report.plus(removedOrphans: orphans);
    return Ok(report);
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

class _DigestSinkCapture implements Sink<Digest> {
  Digest? digest;

  @override
  void add(Digest data) => digest = data;

  @override
  void close() {}
}
