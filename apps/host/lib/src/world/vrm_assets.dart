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

/// VRM 可配置配额与草稿生命周期（默认值沿用 [VrmAssetLimits]）。
///
/// 验收要求单件、件数、总量各自可测边界，因此三者都通过本配置注入，而不是
/// 写死在服务里；[draftTtl] 决定中断上传的残片（草稿 + 文件）多久回收。
class VrmAssetQuota {
  const VrmAssetQuota({
    this.maxModelBytes = VrmAssetLimits.maxModelBytes,
    this.maxAssetsPerOwner = VrmAssetLimits.maxAssetsPerOwner,
    this.maxBytesPerOwner = VrmAssetLimits.maxBytesPerOwner,
    this.draftTtl = const Duration(hours: 24),
  }) : assert(maxModelBytes > 0),
       assert(maxAssetsPerOwner > 0),
       assert(maxBytesPerOwner > 0);

  final int maxModelBytes;
  final int maxAssetsPerOwner;
  final int maxBytesPerOwner;
  final Duration draftTtl;

  /// 每个未完成草稿的字节预占：单件上限与账号总量上限的较小值。
  ///
  /// 默认配置下 10 件 × 64 MiB = 640 MiB < 2 GiB，单件与件数先于总量生效；
  /// 需要单独验证总量拒绝时调低 [maxBytesPerOwner] 即可。
  int get draftReservationBytes =>
      maxModelBytes < maxBytesPerOwner ? maxModelBytes : maxBytesPerOwner;
}

/// 启动回收报告（可审计：清了多少残片、孤儿文件与失效索引）。
class VrmRecoveryReport {
  const VrmRecoveryReport({
    this.expiredDrafts = 0,
    this.removedOrphans = 0,
    this.removedInvalidIndex = 0,
  });

  /// 过期或中断上传的草稿（元数据与残片文件均已删除，预占已释放）。
  final int expiredDrafts;

  /// 没有索引行对应的残留文件（崩溃留下的半成品/临时文件）。
  final int removedOrphans;

  /// 已完成但落地字节缺失或长度不符的索引行（已撤下，不再对外分发）。
  final int removedInvalidIndex;

  VrmRecoveryReport plus({
    int expiredDrafts = 0,
    int removedOrphans = 0,
    int removedInvalidIndex = 0,
  }) => VrmRecoveryReport(
    expiredDrafts: this.expiredDrafts + expiredDrafts,
    removedOrphans: this.removedOrphans + removedOrphans,
    removedInvalidIndex: this.removedInvalidIndex + removedInvalidIndex,
  );

  Map<String, Object?> toJson() => {
    'expiredDrafts': expiredDrafts,
    'removedOrphans': removedOrphans,
    'removedInvalidIndex': removedInvalidIndex,
  };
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

  /// 删除超过 [ttl] 未更新的草稿（元数据 + 残片文件），释放其预占。
  /// [ownerId] 为空时处理全部账号；返回清理的草稿数。
  Future<Result<int>> expireDrafts({
    required DateTime now,
    required Duration ttl,
    String? ownerId,
  });

  /// 启动回收：过期草稿残片、无索引残留文件，以及落地字节与索引不一致的
  /// 已完成条目（fail closed，不再对外分发）。
  Future<Result<VrmRecoveryReport>> recover({
    required DateTime now,
    required Duration draftTtl,
  });
}

/// VRM 资产服务：配额/哈希/好友可见性的宿主权威判定。
final class VrmAssetService {
  VrmAssetService({
    required this.store,
    required this.policy,
    this.clock = const SystemClock(),
    this.quota = const VrmAssetQuota(),
  });

  final VrmAssetStore store;
  final VisitAccessPolicy policy;
  final Clock clock;
  final VrmAssetQuota quota;

  /// 同一账号的配额/创建/完成/删除串行化，避免并发创建绕过配额预占。
  final Map<String, Future<void>> _ownerTails = <String, Future<void>>{};

  Future<T> _serializedOwner<T>(String ownerId, Future<T> Function() body) {
    final previous = _ownerTails[ownerId] ?? Future<void>.value();
    final result = previous.then((_) => body());
    final tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    _ownerTails[ownerId] = tail;
    tail.whenComplete(() {
      if (identical(_ownerTails[ownerId], tail)) _ownerTails.remove(ownerId);
    });
    return result;
  }

  /// 启动/按需回收过期草稿残片与孤儿文件。
  Future<Result<VrmRecoveryReport>> recover() =>
      store.recover(now: clock.now().toUtc(), draftTtl: quota.draftTtl);

  Future<void> _expireOwner(String ownerId) async {
    await store.expireDrafts(
      now: clock.now().toUtc(),
      ttl: quota.draftTtl,
      ownerId: ownerId,
    );
  }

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
    return _serializedOwner(ownerId, () async {
      await _expireOwner(ownerId);
      // The quota only applies to a NEW asset. A create retried after its
      // receipt was lost must stay recoverable even for a full library: the
      // asset itself is already there, so counting it again would turn the
      // retry into a failure the client cannot recover from.
      final existing = await store.get(ownerId, assetId);
      final current = existing.valueOrNull;
      if (current != null) {
        if (current.isDraft) return Ok(current);
        return err(FailureCode.conflict, 'asset already exists');
      }
      final listed = await store.list(ownerId);
      if (listed.isErr) return Err(listed.failureOrNull!);
      final metas = listed.value;
      if (metas.length >= quota.maxAssetsPerOwner) {
        return err(FailureCode.conflict, 'asset count limit reached');
      }
      // 预占：已完成资产按实际大小计入，未完成草稿各按单件上限预占，
      // 保证并发/进行中的上传不会在完成时超总量。
      var completedBytes = 0;
      var drafts = 0;
      for (final meta in metas) {
        if (meta.isDraft) {
          drafts += 1;
        } else {
          completedBytes += meta.sizeBytes;
        }
      }
      final projected = completedBytes + (drafts + 1) * quota.draftReservationBytes;
      if (projected > quota.maxBytesPerOwner) {
        return err(FailureCode.conflict, 'account bytes quota exceeded');
      }
      return store.create(ownerId: ownerId, assetId: assetId, displayName: displayName);
    });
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
    return _serializedOwner(ownerId, () async {
      final meta = await store.get(ownerId, assetId);
      if (meta.valueOrNull == null) return err(FailureCode.notFound, 'asset not found');
      final current = meta.valueOrNull!;
      if (!current.isDraft) {
        // Lost acknowledgements may be replayed, but published bytes are immutable.
        final offset = index * VrmAssetLimits.chunkBytes;
        final remaining = current.sizeBytes - offset;
        final expected = remaining < VrmAssetLimits.chunkBytes
            ? remaining : VrmAssetLimits.chunkBytes;
        if (bytes.length == expected) {
          final read = await store.readRange(ownerId, assetId, offset: offset, length: expected);
          if (read.isErr) return Err(read.failureOrNull!);
          final saved = read.valueOrNull;
          if (saved != null && _sha256Hex(saved) == _sha256Hex(bytes)) {
            return const Ok(null);
          }
        }
        return err(FailureCode.conflict, 'published asset');
      }
      final size = (index * VrmAssetLimits.chunkBytes) + bytes.length;
      if (size > quota.maxModelBytes) {
        return err(FailureCode.conflict, 'model exceeds 64MiB');
      }
      return store.writeChunk(ownerId: ownerId, assetId: assetId, index: index, bytes: bytes);
    });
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
    if (sizeBytes <= 0 || sizeBytes > quota.maxModelBytes) {
      return err(FailureCode.conflict, sizeBytes <= 0 ? 'bad size' : 'model exceeds 64MiB');
    }
    return _serializedOwner(ownerId, () async {
      await _expireOwner(ownerId);
      final meta = await store.get(ownerId, assetId);
      final current = meta.valueOrNull;
      if (current == null) return err(FailureCode.notFound, 'asset not found');
      // 重试已完成的结果：幂等确认，不重复计量、不重复发布。
      if (!current.isDraft) {
        if (current.sha256 == sha256.toLowerCase() && current.sizeBytes == sizeBytes) {
          return Ok(current);
        }
        return err(FailureCode.conflict, 'asset already completed');
      }
      final listed = await store.list(ownerId);
      if (listed.isErr) return Err(listed.failureOrNull!);
      // 总量复核：本资产当前只是按上限预占的草稿，转为实际大小后仍不能超总量。
      var completedBytes = 0;
      for (final other in listed.value) {
        if (other.isDraft) continue;
        if (other.ownerId == ownerId && other.assetId == assetId) continue;
        completedBytes += other.sizeBytes;
      }
      if (completedBytes + sizeBytes > quota.maxBytesPerOwner) {
        return err(FailureCode.conflict, 'account bytes quota exceeded');
      }
      // 存储层在同一资源的串行队列内核对长度/摘要，原子落位后再发布索引。
      return store.complete(
        ownerId: ownerId,
        assetId: assetId,
        sha256: sha256,
        sizeBytes: sizeBytes,
      );
    });
  }

  Future<Result<List<VrmAssetMeta>>> list(String ownerId) async {
    await _expireOwner(ownerId);
    return store.list(ownerId);
  }

  // Process-local leases expire after interrupted transfers. Restart closes
  // all readers, so a continuation must restart at block zero.
  final _leases = <(String, String, String, String), (String, DateTime)>{};

  void _expireReads() {
    final now = clock.now();
    _leases.removeWhere((_, lease) => !lease.$2.isAfter(now));
  }

  Future<Result<void>> abortDraft(String ownerId, String assetId) =>
      _serializedOwner(ownerId, () async {
        final current = await store.get(ownerId, assetId);
        if (current.isErr) return Err(current.failureOrNull!);
        if (current.valueOrNull?.isDraft != true) return const Ok(null);
        return store.delete(ownerId, assetId);
      });

  Future<Result<void>> delete(String ownerId, String assetId) =>
      _serializedOwner(ownerId, () async {
        _expireReads();
        if (_leases.keys.any((key) => key.$1 == ownerId && key.$2 == assetId)) {
          return err(FailureCode.conflict, 'download active');
        }
        final current = await store.get(ownerId, assetId);
        if (current.isErr) return Err(current.failureOrNull!);
        if (current.valueOrNull == null) return const Ok(null);
        return store.delete(ownerId, assetId);
      });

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
    String? transfer,
    bool cancel = false,
    required String viewerId,
    required String ownerId,
    required String assetId,
    required int index,
  }) => _serializedOwner(ownerId, () async {
    _expireReads();
    final key = (ownerId, assetId, viewerId, transfer ?? '');
    final previous = _leases[key];
    if (transfer != null && (transfer.isEmpty || transfer.length > 80)) {
      return err(FailureCode.invalidArgument, 'invalid transfer');
    }
    if (cancel || (transfer != null && index != 0 && previous == null)) {
      _leases.remove(key);
      return err(FailureCode.conflict, 'transfer closed');
    }
    var retain = false;
    try {
      final result = await _readChunk(viewerId: viewerId, ownerId: ownerId,
          assetId: assetId, index: index);
      if (result.isErr || transfer == null) return result;
      final chunk = result.value;
      if (previous != null && previous.$1 != chunk.meta.sha256) {
        return err(FailureCode.conflict, 'version changed');
      }
      if (index + 1 < chunk.chunkCount) {
        _leases[key] = (chunk.meta.sha256, clock.now().add(const Duration(minutes: 2)));
        retain = true;
      }
      return result;
    } finally {
      if (!retain) _leases.remove(key);
    }
  });

  Future<Result<VrmDownloadedChunk>> _readChunk({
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
    final checked = await _authorizedMeta(viewerId: viewerId, ownerId: ownerId, assetId: assetId);
    if (checked.isErr || checked.value.sha256 != meta.sha256) {
      return err(FailureCode.notFound, 'asset not found');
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
  /// Resolve an active room model for one authenticated viewer. Never attach
  /// this projection to a shared room snapshot.
  Future<Map<String, Object>?> roomModel({
    required String viewerId,
    required String ownerId,
    required String activeModelId,
  }) async {
    if (activeModelId.isEmpty || ownerId == viewerId) return null;
    final assets = await store.list(ownerId);
    if (assets.isErr) return null;
    for (final asset in assets.value) {
      if (asset.isDraft || asset.sha256 != activeModelId) continue;
      final checked = await _authorizedMeta(
        viewerId: viewerId,
        ownerId: ownerId,
        assetId: asset.assetId,
      );
      if (checked.isErr || checked.value.sha256 != activeModelId) continue;
      return {
        'ownerId': ownerId,
        'assetId': asset.assetId,
        'sha256': activeModelId,
        'sizeBytes': checked.value.sizeBytes,
      };
    }
    return null;
  }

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
  InMemoryVrmAssetStore({this.clock = const SystemClock()});

  final Clock clock;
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
    final now = clock.now().toUtc();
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
    if (_meta[key]?.isDraft == false) {
      final offset = index * VrmAssetLimits.chunkBytes;
      final saved = _bytes[key];
      if (saved != null && index >= 0 && offset < saved.length) {
        final end = (offset + VrmAssetLimits.chunkBytes).clamp(0, saved.length);
        if (bytes.length == end - offset &&
            _sha256Hex(saved.sublist(offset, end)) == _sha256Hex(bytes)) {
          return const Ok(null);
        }
      }
      return err(FailureCode.conflict, 'published asset');
    }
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
    // 草稿每次续传都刷新存活时间，进行中的上传不会被残片回收误删。
    final current = _meta[key];
    if (current != null && current.isDraft) {
      _meta[key] = current.copyWith(updatedAt: clock.now().toUtc());
    }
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
    final normalized = sha256.toLowerCase();
    if (!current.isDraft) {
      if (current.sha256 == normalized && current.sizeBytes == sizeBytes) {
        // 完成回执丢失后的重试：已经是这个结果，直接确认。
        return Ok(current);
      }
      return err(FailureCode.conflict, 'asset already completed');
    }
    if (sizeBytes <= 0) return err(FailureCode.invalidArgument, 'bad size');
    final bytes = _bytes[key];
    if (bytes == null) return err(FailureCode.conflict, 'bytes missing');
    if (bytes.length != sizeBytes) {
      return err(FailureCode.conflict, 'size mismatch');
    }
    if (_sha256Hex(bytes) != normalized) {
      return err(FailureCode.conflict, 'sha256 mismatch');
    }
    if (current.sha256 == normalized && current.sizeBytes == sizeBytes) {
      // 完成回执丢失后的重试：已经是这个结果，直接确认。
      return Ok(current);
    }
    _meta[key] = VrmAssetMeta(
      assetId: assetId,
      ownerId: ownerId,
      sha256: normalized,
      sizeBytes: sizeBytes,
      visibility: current.visibility,
      createdAt: current.createdAt,
      updatedAt: clock.now().toUtc(),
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

  @override
  Future<Result<int>> expireDrafts({
    required DateTime now,
    required Duration ttl,
    String? ownerId,
  }) async {
    final cutoff = now.toUtc().subtract(ttl);
    final victims = <String>[];
    for (final entry in _meta.entries) {
      final meta = entry.value;
      if (!meta.isDraft) continue;
      if (ownerId != null && meta.ownerId != ownerId) continue;
      if (meta.updatedAt.toUtc().isBefore(cutoff)) victims.add(entry.key);
    }
    for (final key in victims) {
      _meta.remove(key);
      _bytes.remove(key);
    }
    return Ok(victims.length);
  }

  @override
  Future<Result<VrmRecoveryReport>> recover({
    required DateTime now,
    required Duration draftTtl,
  }) async {
    final expired = await expireDrafts(now: now, ttl: draftTtl);
    var removedInvalid = 0;
    var removedOrphans = 0;
    final invalid = <String>[];
    for (final entry in _meta.entries) {
      final meta = entry.value;
      if (meta.isDraft) continue;
      final bytes = _bytes[entry.key];
      if (bytes == null || bytes.length != meta.sizeBytes) {
        invalid.add(entry.key);
      }
    }
    for (final key in invalid) {
      _meta.remove(key);
      _bytes.remove(key);
      removedInvalid += 1;
    }
    final orphans = _bytes.keys
        .where((key) => !_meta.containsKey(key))
        .toList();
    for (final key in orphans) {
      _bytes.remove(key);
      removedOrphans += 1;
    }
    return Ok(VrmRecoveryReport(
      expiredDrafts: expired.valueOrNull ?? 0,
      removedOrphans: removedOrphans,
      removedInvalidIndex: removedInvalid,
    ));
  }
}
