/// v2.1 E8 VRM 好友可见（宿主资产库）：上传/分片/完成/列表/删除/可见性/流式下载。
///
/// 硬约束：
/// * 服务端只存**字节 + sha256 + 元数据**，不解析、不渲染、不做授权校验（用户决定）。
/// * 每模型 ≤64MiB、每账号 ≤10 个/≤2GiB；分片 512KiB；超限 fail-closed。
/// * **仅好友可下载**（复用 `VisitAccessPolicy`：`areFriends` + 双向拉黑含 ai_operator 继承），
///   非好友/拉黑 404（不泄露存在性）；删除/拉黑即失效。
/// * 字节落 `<dataDir>/vrm/`，**不**进聊天附件、不**进**共享备份/导出；元数据行带
///   `backup_excluded=1` 供导出/备份索引排除。
library;

import 'dart:async';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';

import 'presence.dart' show VisitAccessPolicy;

/// VRM 资产上限。
abstract final class VrmAssetLimits {
  static const int maxModelBytes = 64 * 1024 * 1024; // 64 MiB
  static const int maxAssetsPerOwner = 10;
  static const int maxBytesPerOwner = 2 * 1024 * 1024 * 1024; // 2 GiB
  static const int chunkBytes = 512 * 1024; // 512 KiB
  static const int maxAssetIdLength = 64;
  static const int maxDisplayNameLength = 128;
  static const int maxSha256Hex = 64;
}

/// 可见性。
enum VrmVisibility {
  private('private'),
  friends('friends');

  const VrmVisibility(this.wire);
  final String wire;

  static VrmVisibility? tryParse(String raw) {
    for (final v in values) {
      if (v.wire == raw) return v;
    }
    return null;
  }
}

/// 资产元数据（审计：上传者/时间/哈希/大小；backup_excluded 供备份索引排除）。
class VrmAssetMeta {
  const VrmAssetMeta({
    required this.assetId,
    required this.ownerId,
    required this.sha256,
    required this.sizeBytes,
    required this.visibility,
    required this.createdAt,
    required this.updatedAt,
    this.displayName,
    this.backupExcluded = true,
  });

  final String assetId;
  final String ownerId;
  final String sha256;
  final int sizeBytes;
  final VrmVisibility visibility;
  final DateTime createdAt;
  final DateTime updatedAt;
  final String? displayName;
  final bool backupExcluded;

  /// True until [VrmAssetMeta.sizeBytes] and [VrmAssetMeta.sha256] are recorded
  /// by `complete`: the row exists but no byte has been committed as final.
  ///
  /// A retried `create` for such an asset is the SAME create whose receipt was
  /// lost (the client only re-creates before it starts sending chunks), so the
  /// store acknowledges it instead of reporting a hard conflict.
  bool get isDraft => sha256.isEmpty && sizeBytes == 0;

  VrmAssetMeta copyWith({VrmVisibility? visibility, DateTime? updatedAt}) =>
      VrmAssetMeta(
        assetId: assetId,
        ownerId: ownerId,
        sha256: sha256,
        sizeBytes: sizeBytes,
        visibility: visibility ?? this.visibility,
        createdAt: createdAt,
        updatedAt: updatedAt ?? this.updatedAt,
        displayName: displayName,
        backupExcluded: backupExcluded,
      );

  Map<String, Object?> toJson() => {
        'assetId': assetId,
        'ownerId': ownerId,
        'sha256': sha256,
        'sizeBytes': sizeBytes,
        'visibility': visibility.wire,
        'createdAt': createdAt.toUtc().toIso8601String(),
        'updatedAt': updatedAt.toUtc().toIso8601String(),
        if (displayName != null) 'displayName': displayName,
        'backupExcluded': backupExcluded,
      };
}

/// 一次授权过的分块下载结果（只含该分块字节，不把整份模型读进内存）。
class VrmDownloadedChunk {
  const VrmDownloadedChunk({
    required this.meta,
    required this.index,
    required this.offset,
    required this.chunkCount,
    required this.bytes,
  });

  final VrmAssetMeta meta;
  final int index;
  final int offset;
  final int chunkCount;
  final List<int> bytes;

  int get totalBytes => meta.sizeBytes;
}

/// 资产存储契约（内存与 SQLite+文件系统双实现共用同一组协议测试）。
abstract interface class VrmAssetStore {
  Future<Result<VrmAssetMeta>> create({required String ownerId, required String assetId, String? displayName});

  Future<Result<void>> writeChunk({
    required String ownerId,
    required String assetId,
    required int index,
    required List<int> bytes,
  });

  Future<Result<VrmAssetMeta>> complete({
    required String ownerId,
    required String assetId,
    required String sha256,
    required int sizeBytes,
  });

  Future<Result<List<VrmAssetMeta>>> list(String ownerId);

  Future<Result<VrmAssetMeta?>> get(String ownerId, String assetId);

  Future<Result<void>> delete(String ownerId, String assetId);

  Future<Result<void>> setVisibility(String ownerId, String assetId, VrmVisibility visibility);

  Future<Result<List<int>?>> readBytes(String ownerId, String assetId);

  /// 只读取 `[offset, offset + length)` 区间的字节（下载分块用，不整份读入内存）。
  /// 资产不存在返回 null；文件短于请求区间时返回实际可读的字节，由调用方判长度。
  Future<Result<List<int>?>> readRange(
    String ownerId,
    String assetId, {
    required int offset,
    required int length,
  });

  Future<Result<int>> ownerCount(String ownerId);

  Future<Result<int>> ownerBytes(String ownerId);
}

/// VRM 资产服务：配额/哈希/好友可见性的宿主权威判定。
final class VrmAssetService {
  VrmAssetService({required this.store, required this.policy, this.clock = const SystemClock()});

  final VrmAssetStore store;
  final VisitAccessPolicy policy;
  final Clock clock;

  Future<Result<VrmAssetMeta>> create({
    required String ownerId,
    required String assetId,
    String? displayName,
  }) async {
    if (ownerId.isEmpty || assetId.isEmpty || assetId.length > VrmAssetLimits.maxAssetIdLength) {
      return err(FailureCode.invalidArgument, 'bad id');
    }
    if (displayName != null && displayName.length > VrmAssetLimits.maxDisplayNameLength) {
      return err(FailureCode.invalidArgument, 'display name too long');
    }
    // The quota only applies to a NEW asset. A create retried after its receipt
    // was lost must stay recoverable even for a full library: the asset itself
    // is already there, so counting it again would turn the retry into a
    // failure the client cannot recover from.
    final existing = await store.get(ownerId, assetId);
    if (existing.valueOrNull == null) {
      final count = await store.ownerCount(ownerId);
      if ((count.valueOrNull ?? 0) >= VrmAssetLimits.maxAssetsPerOwner) {
        return err(FailureCode.conflict, 'asset count limit reached');
      }
    }
    return store.create(ownerId: ownerId, assetId: assetId, displayName: displayName);
  }

  Future<Result<void>> uploadChunk({
    required String ownerId,
    required String assetId,
    required int index,
    required List<int> bytes,
  }) async {
    if (index < 0) return err(FailureCode.invalidArgument, 'bad chunk index');
    if (bytes.isEmpty || bytes.length > VrmAssetLimits.chunkBytes) {
      return err(FailureCode.invalidArgument, 'bad chunk size');
    }
    final meta = await store.get(ownerId, assetId);
    if (meta.valueOrNull == null) return err(FailureCode.notFound, 'asset not found');
    final size = (index * VrmAssetLimits.chunkBytes) + bytes.length;
    if (size > VrmAssetLimits.maxModelBytes) {
      return err(FailureCode.conflict, 'model exceeds 64MiB');
    }
    return store.writeChunk(ownerId: ownerId, assetId: assetId, index: index, bytes: bytes);
  }

  Future<Result<VrmAssetMeta>> complete({
    required String ownerId,
    required String assetId,
    required String sha256,
    required int sizeBytes,
  }) async {
    if (sha256.length != VrmAssetLimits.maxSha256Hex ||
        !RegExp(r'^[0-9a-fA-F]+$').hasMatch(sha256)) {
      return err(FailureCode.invalidArgument, 'bad sha256');
    }
    final meta = await store.get(ownerId, assetId);
    if (meta.valueOrNull == null) return err(FailureCode.notFound, 'asset not found');
    final bytes = await store.readBytes(ownerId, assetId);
    if (bytes.valueOrNull == null) {
      return err(FailureCode.conflict, 'bytes missing');
    }
    final data = bytes.value!;
    if (data.length != sizeBytes) {
      return err(FailureCode.conflict, 'size mismatch');
    }
    if (data.length > VrmAssetLimits.maxModelBytes) {
      return err(FailureCode.conflict, 'model exceeds 64MiB');
    }
    final actual = _sha256Hex(data);
    if (actual != sha256.toLowerCase()) {
      return err(FailureCode.conflict, 'sha256 mismatch');
    }
    final total = await store.ownerBytes(ownerId);
    final existing = await store.get(ownerId, assetId);
    final priorBytes = existing.valueOrNull?.sizeBytes ?? 0;
    if ((total.valueOrNull ?? 0) - priorBytes + sizeBytes > VrmAssetLimits.maxBytesPerOwner) {
      return err(FailureCode.conflict, 'account bytes quota exceeded');
    }
    return store.complete(ownerId: ownerId, assetId: assetId, sha256: sha256, sizeBytes: sizeBytes);
  }

  Future<Result<List<VrmAssetMeta>>> list(String ownerId) => store.list(ownerId);

  Future<Result<void>> delete(String ownerId, String assetId) => store.delete(ownerId, assetId);

  Future<Result<void>> setVisibility(String ownerId, String assetId, VrmVisibility visibility) =>
      store.setVisibility(ownerId, assetId, visibility);

  /// 好友/主人可下载；非好友或拉黑 404（不泄露存在性）。
  Future<Result<List<int>?>> download({
    required String viewerId,
    required String ownerId,
    required String assetId,
  }) async {
    final authorized = await _authorizedMeta(
      viewerId: viewerId,
      ownerId: ownerId,
      assetId: assetId,
    );
    if (authorized.isErr) return Err(authorized.failureOrNull!);
    return store.readBytes(ownerId, assetId);
  }

  /// 授权并读取一个下载分块（≤512KiB）。只读取该区间，不整份加载模型。
  ///
  /// 未完成草稿、不存在、非好友/拉黑/private 一律 404（不泄露存在性）。
  Future<Result<VrmDownloadedChunk>> downloadChunk({
    required String viewerId,
    required String ownerId,
    required String assetId,
    required int index,
  }) async {
    if (index < 0) return err(FailureCode.invalidArgument, 'bad chunk index');
    final authorized = await _authorizedMeta(
      viewerId: viewerId,
      ownerId: ownerId,
      assetId: assetId,
    );
    if (authorized.isErr) return Err(authorized.failureOrNull!);
    final meta = authorized.value;
    final chunkCount = (meta.sizeBytes + VrmAssetLimits.chunkBytes - 1) ~/ VrmAssetLimits.chunkBytes;
    if (index >= chunkCount) return err(FailureCode.invalidArgument, 'chunk index out of range');
    final offset = index * VrmAssetLimits.chunkBytes;
    final remaining = meta.sizeBytes - offset;
    final length = remaining < VrmAssetLimits.chunkBytes ? remaining : VrmAssetLimits.chunkBytes;
    final read = await store.readRange(ownerId, assetId, offset: offset, length: length);
    if (read.isErr) return Err(read.failureOrNull!);
    final data = read.valueOrNull;
    if (data == null || data.length != length) {
      return err(FailureCode.conflict, 'bytes incomplete');
    }
    return Ok(VrmDownloadedChunk(
      meta: meta,
      index: index,
      offset: offset,
      chunkCount: chunkCount,
      bytes: data,
    ));
  }

  /// 下载鉴权并返回完成态元数据；草稿/不存在/不可见统一 notFound。
  Future<Result<VrmAssetMeta>> _authorizedMeta({
    required String viewerId,
    required String ownerId,
    required String assetId,
  }) async {
    final meta = await store.get(ownerId, assetId);
    final record = meta.valueOrNull;
    // 草稿（sha256 空、sizeBytes 0）尚无最终字节，不是可下载资产。
    if (record == null || record.isDraft) return err(FailureCode.notFound, 'asset not found');
    if (viewerId != ownerId) {
      if (record.visibility != VrmVisibility.friends) {
        return err(FailureCode.notFound, 'asset not found');
      }
      if (await _blocked(viewerId, ownerId)) {
        return err(FailureCode.notFound, 'asset not found');
      }
      final friends = await policy.areFriends(viewerId, ownerId);
      if (!friends) return err(FailureCode.notFound, 'asset not found');
    }
    return Ok(record);
  }

  Future<bool> _blocked(String viewerId, String ownerId) async {
    try {
      return await policy.isBlocked(viewerId, ownerId) ||
          await policy.isBlocked(ownerId, viewerId);
    } catch (_) {
      return true; // fail-closed
    }
  }
}

String _sha256Hex(List<int> bytes) => sha256.convert(bytes).toString();

/// 内存实现（契约测试与离线装配用；生产用 SQLite+文件系统，见 `sqlite_vrm_asset_store.dart`）。
final class InMemoryVrmAssetStore implements VrmAssetStore {
  final Map<String, VrmAssetMeta> _meta = <String, VrmAssetMeta>{};
  final Map<String, List<int>> _bytes = <String, List<int>>{};

  /// 每个资源的提交队列：分片按到达顺序逐个提交，避免并发重试交错追加。
  final Map<String, Future<void>> _chunkTails = <String, Future<void>>{};

  String _key(String ownerId, String assetId) => '$ownerId/$assetId';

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
    final key = _key(ownerId, assetId);
    final current = _meta[key];
    if (current != null) {
      // 回执丢失后的重试：草稿资产就是同一次创建；已完成/已写盘仍判冲突。
      if (current.isDraft) return Ok(current);
      return err(FailureCode.conflict, 'asset already exists');
    }
    final now = DateTime.now().toUtc();
    _meta[key] = VrmAssetMeta(
      assetId: assetId,
      ownerId: ownerId,
      sha256: '',
      sizeBytes: 0,
      visibility: VrmVisibility.friends,
      createdAt: now,
      updatedAt: now,
      displayName: displayName,
    );
    return Ok(_meta[key]!);
  }

  @override
  Future<Result<void>> writeChunk({
    required String ownerId,
    required String assetId,
    required int index,
    required List<int> bytes,
  }) => _serialized(_key(ownerId, assetId), () async {
    final key = _key(ownerId, assetId);
    if (!_meta.containsKey(key)) return err(FailureCode.notFound, 'asset not found');
    final existing = _bytes[key] ?? <int>[];
    final start = index * VrmAssetLimits.chunkBytes;
    if (start > existing.length) {
      // 前面的分片还没到：客户端可补发该分片后继续，属于可恢复冲突。
      return err(FailureCode.conflict, 'chunk gap');
    }
    final committed = existing.length - start;
    if (committed > 0) {
      final compared = committed < bytes.length ? committed : bytes.length;
      final recorded = existing.sublist(start, start + compared);
      if (_sha256Hex(recorded) != _sha256Hex(bytes.sublist(0, compared))) {
        return err(FailureCode.conflict, 'chunk content mismatch');
      }
      if (compared >= bytes.length) {
        // 同一分片的重复提交（回执丢失）：确认而不重复写入。
        return const Ok(null);
      }
    }
    // 只补齐磁盘上还缺的尾部；崩溃留下的同前缀残片也按同一规则续写。
    final buffer = List<int>.of(existing)..addAll(bytes.sublist(committed));
    _bytes[key] = buffer;
    return const Ok(null);
  });

  @override
  Future<Result<VrmAssetMeta>> complete({
    required String ownerId,
    required String assetId,
    required String sha256,
    required int sizeBytes,
  }) async {
    final key = _key(ownerId, assetId);
    final current = _meta[key];
    if (current == null) return err(FailureCode.notFound, 'asset not found');
    if (current.sha256 == sha256.toLowerCase() &&
        current.sizeBytes == sizeBytes) {
      // 完成回执丢失后的重试：已经是这个结果，直接确认。
      return Ok(current);
    }
    _meta[key] = VrmAssetMeta(
      assetId: assetId,
      ownerId: ownerId,
      sha256: sha256.toLowerCase(),
      sizeBytes: sizeBytes,
      visibility: current.visibility,
      createdAt: current.createdAt,
      updatedAt: DateTime.now().toUtc(),
      displayName: current.displayName,
    );
    return Ok(_meta[key]!);
  }

  @override
  Future<Result<List<VrmAssetMeta>>> list(String ownerId) async {
    final out = _meta.values.where((m) => m.ownerId == ownerId).toList()
      ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
    return Ok(List.unmodifiable(out));
  }

  @override
  Future<Result<VrmAssetMeta?>> get(String ownerId, String assetId) async =>
      Ok(_meta[_key(ownerId, assetId)]);

  @override
  Future<Result<void>> delete(String ownerId, String assetId) async {
    _meta.remove(_key(ownerId, assetId));
    _bytes.remove(_key(ownerId, assetId));
    return const Ok(null);
  }

  @override
  Future<Result<void>> setVisibility(
      String ownerId, String assetId, VrmVisibility visibility) async {
    final key = _key(ownerId, assetId);
    final current = _meta[key];
    if (current == null) return err(FailureCode.notFound, 'asset not found');
    _meta[key] = current.copyWith(visibility: visibility);
    return const Ok(null);
  }

  @override
  Future<Result<List<int>?>> readBytes(String ownerId, String assetId) async =>
      Ok(_bytes[_key(ownerId, assetId)]);

  @override
  Future<Result<List<int>?>> readRange(
    String ownerId,
    String assetId, {
    required int offset,
    required int length,
  }) async {
    if (offset < 0 || length < 0) return err(FailureCode.invalidArgument, 'bad range');
    final data = _bytes[_key(ownerId, assetId)];
    if (data == null) return const Ok(null);
    final start = offset > data.length ? data.length : offset;
    final end = start + length > data.length ? data.length : start + length;
    return Ok(List<int>.of(data.sublist(start, end)));
  }

  @override
  Future<Result<int>> ownerCount(String ownerId) async =>
      Ok(_meta.values.where((m) => m.ownerId == ownerId).length);

  @override
  Future<Result<int>> ownerBytes(String ownerId) async {
    var total = 0;
    for (final m in _meta.values) {
      if (m.ownerId == ownerId) total += m.sizeBytes;
    }
    return Ok(total);
  }
}

