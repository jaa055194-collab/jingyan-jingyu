/// v2.1 E8 客户端内核：公开 VRM（好友可见）资产模型、分片上传、内容寻址缓存与好友解析。
///
/// 与宿主路由 `GET/POST /world/vrm/assets…` 对齐（apps/host/lib/src/world/vrm_module.dart）：
/// 初始化 `{assetId, displayName?}` → 分片 ≤512KiB `{dataBase64}` → 完成 `{sha256, sizeBytes}`；
/// 列表/删除/可见性/下载（下载只允许本人或好友，非好友/拉黑/私有一律 404）。
///
/// 本模块不依赖 Flutter，也不做 HTTP：网络由调用方实现 [VrmAssetUploadApi] /
/// [VrmDownloadApi]；这里保证分片、重试、取消、进度、sha256 校验、LRU 与黑名单语义可单测。
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// 与宿主 `VrmAssetLimits` 对齐（apps/host/lib/src/world/vrm_assets.dart:20-28）。
abstract final class VrmPublicLimits {
  static const int maxModelBytes = 64 * 1024 * 1024;
  static const int maxAssetsPerOwner = 10;
  static const int maxBytesPerOwner = 2 * 1024 * 1024 * 1024;
  static const int chunkBytes = 512 * 1024;
  static const int maxAssetIdLength = 64;
  static const int maxDisplayNameLength = 128;
  static const int sha256HexLength = 64;

  static final RegExp assetIdPattern = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$');
  static final RegExp sha256Pattern = RegExp(r'^[0-9a-f]{64}$');
  static const int defaultCacheBytes = 256 * 1024 * 1024;

  static bool validAssetId(String value) =>
      value.length <= maxAssetIdLength && assetIdPattern.hasMatch(value);

  static bool validSha256(String value) =>
      value.length == sha256HexLength && sha256Pattern.hasMatch(value);

  /// 本机内容寻址标识：直接用 sha256 作为 modelId（页面 v1.5 的 modelId 通道）。
  static String modelIdOf(String sha256Hex) => sha256Hex;
}

/// 可见性（与宿主 wire 值一致）。
enum VrmAssetVisibility {
  private('private'),
  friends('friends');

  const VrmAssetVisibility(this.wire);
  final String wire;

  static VrmAssetVisibility? tryParse(String? raw) {
    for (final value in values) {
      if (value.wire == raw) return value;
    }
    return null;
  }
}

/// 单个公开 VRM 资产（宿主 `/world/vrm/assets` 的 meta）。
class VrmPublicAsset {
  const VrmPublicAsset({
    required this.assetId,
    required this.ownerId,
    required this.sha256,
    required this.sizeBytes,
    required this.visibility,
    required this.createdAt,
    required this.updatedAt,
    this.displayName,
  });

  final String assetId;
  final String ownerId;
  final String sha256;
  final int sizeBytes;
  final VrmAssetVisibility visibility;
  final DateTime createdAt;
  final DateTime updatedAt;
  final String? displayName;

  String get modelId => VrmPublicLimits.modelIdOf(sha256);

  VrmPublicAsset copyWith({VrmAssetVisibility? visibility, DateTime? updatedAt}) =>
      VrmPublicAsset(
        assetId: assetId,
        ownerId: ownerId,
        sha256: sha256,
        sizeBytes: sizeBytes,
        visibility: visibility ?? this.visibility,
        createdAt: createdAt,
        updatedAt: updatedAt ?? this.updatedAt,
        displayName: displayName,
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
      };

  factory VrmPublicAsset.fromJson(Object? value) {
    if (value is! Map) throw const FormatException('公开 VRM 资产无效');
    final assetId = value['assetId'];
    final ownerId = value['ownerId'];
    final sha256 = value['sha256'];
    final sizeBytes = value['sizeBytes'];
    final visibility = VrmAssetVisibility.tryParse(value['visibility'] as String?);
    final createdAt = value['createdAt'];
    final updatedAt = value['updatedAt'];
    final created = createdAt is String ? DateTime.tryParse(createdAt) : null;
    final updated = updatedAt is String ? DateTime.tryParse(updatedAt) : null;
    final displayName = value['displayName'];
    if (assetId is! String ||
        !VrmPublicLimits.validAssetId(assetId) ||
        ownerId is! String ||
        ownerId.isEmpty ||
        ownerId.length > 64 ||
        sha256 is! String ||
        !VrmPublicLimits.validSha256(sha256) ||
        sizeBytes is! int ||
        sizeBytes <= 0 ||
        sizeBytes > VrmPublicLimits.maxModelBytes ||
        visibility == null ||
        created == null ||
        updated == null ||
        (displayName != null &&
            (displayName is! String ||
                displayName.length > VrmPublicLimits.maxDisplayNameLength))) {
      throw const FormatException('公开 VRM 资产无效');
    }
    return VrmPublicAsset(
      assetId: assetId,
      ownerId: ownerId,
      sha256: sha256,
      sizeBytes: sizeBytes,
      visibility: visibility,
      createdAt: created.toUtc(),
      updatedAt: updated.toUtc(),
      displayName: displayName as String?,
    );
  }
}

/// 好友的公开 VRM 引用（账号级公开形象；与 per-device active 分离）。
class PublicVrmRef {
  const PublicVrmRef({
    required this.ownerId,
    required this.assetId,
    required this.sha256,
    required this.sizeBytes,
  });

  final String ownerId;
  final String assetId;
  final String sha256;
  final int sizeBytes;

  String get modelId => VrmPublicLimits.modelIdOf(sha256);

  Map<String, Object?> toJson() => {
        'ownerId': ownerId,
        'assetId': assetId,
        'sha256': sha256,
        'sizeBytes': sizeBytes,
      };

  factory PublicVrmRef.fromJson(Object? value) {
    if (value is! Map) throw const FormatException('公开 VRM 引用无效');
    final ownerId = value['ownerId'];
    final assetId = value['assetId'];
    final sha256 = value['sha256'];
    final sizeBytes = value['sizeBytes'];
    if (ownerId is! String ||
        ownerId.isEmpty ||
        assetId is! String ||
        !VrmPublicLimits.validAssetId(assetId) ||
        sha256 is! String ||
        !VrmPublicLimits.validSha256(sha256) ||
        sizeBytes is! int ||
        sizeBytes <= 0) {
      throw const FormatException('公开 VRM 引用无效');
    }
    return PublicVrmRef(ownerId: ownerId, assetId: assetId, sha256: sha256, sizeBytes: sizeBytes);
  }
}

/// 对外可见的公开形象选择（账号级，跨设备；不替代设备本地 active 形象）。
class PublicVrmSelection {
  const PublicVrmSelection({required this.ref, required this.enabled, required this.updatedAt});

  final PublicVrmRef ref;
  final bool enabled;
  final DateTime updatedAt;

  PublicVrmSelection copyWith({bool? enabled, DateTime? updatedAt}) => PublicVrmSelection(
        ref: ref,
        enabled: enabled ?? this.enabled,
        updatedAt: updatedAt ?? this.updatedAt,
      );

  Map<String, Object?> toJson() => {
        'ref': ref.toJson(),
        'enabled': enabled,
        'updatedAt': updatedAt.toUtc().toIso8601String(),
      };

  factory PublicVrmSelection.fromJson(Object? value) {
    if (value is! Map) throw const FormatException('公开形象选择无效');
    final enabled = value['enabled'];
    final updatedAt = value['updatedAt'];
    final updated = updatedAt is String ? DateTime.tryParse(updatedAt) : null;
    if (enabled is! bool || updated == null) throw const FormatException('公开形象选择无效');
    return PublicVrmSelection(ref: PublicVrmRef.fromJson(value['ref']), enabled: enabled, updatedAt: updated.toUtc());
  }
}

/// 选择公开形象前的校验：必须是自己已完成的资产且 sha256 合法。
void validatePublicVrmSelection({
  required VrmPublicAsset asset,
  required String accountId,
}) {
  if (asset.ownerId != accountId) throw const FormatException('只能公开自己的 VRM 资产');
  if (asset.sizeBytes > VrmPublicLimits.maxModelBytes) throw const FormatException('VRM 超过 64 MiB');
  if (!VrmPublicLimits.validSha256(asset.sha256)) throw const FormatException('VRM 哈希无效');
}

/// 上传阶段。
enum VrmUploadPhase { idle, creating, uploading, completing, done, failed, cancelled }

/// 上传失败原因（给 UI 明确文案；不泄露宿主内部错误）。
enum VrmUploadFailure {
  fileTooLarge,
  assetIdInvalid,
  displayNameTooLong,
  quotaExceeded,
  chunkRejected,
  shaMismatch,
  network,
  cancelled,
  server,
}

class VrmUploadException implements Exception {
  const VrmUploadException(this.failure, [this.detail]);
  final VrmUploadFailure failure;
  final String? detail;

  @override
  String toString() => 'VrmUploadException(${failure.name}${detail == null ? '' : ': $detail'})';
}

/// 取消令牌：分片之间与重试等待中检查。
class VrmUploadCancellation {
  bool _cancelled = false;
  bool get isCancelled => _cancelled;
  void cancel() => _cancelled = true;

  void throwIfCancelled() {
    if (_cancelled) throw const VrmUploadException(VrmUploadFailure.cancelled);
  }
}

/// 上传进度（UI 直接消费）。
class VrmUploadProgress {
  const VrmUploadProgress({
    required this.phase,
    required this.uploadedChunks,
    required this.totalChunks,
    required this.sentBytes,
    required this.totalBytes,
    this.attempt = 1,
  });

  final VrmUploadPhase phase;
  final int uploadedChunks;
  final int totalChunks;
  final int sentBytes;
  final int totalBytes;
  final int attempt;

  double get fraction => totalBytes <= 0 ? 0 : sentBytes / totalBytes;
}

/// 宿主上传 API（由 client_flutter 的 WorldApi 实现；这里只定义最小契约）。
abstract interface class VrmAssetUploadApi {
  Future<void> createAsset({required String assetId, String? displayName});

  Future<void> uploadChunk({required String assetId, required int index, required List<int> bytes});

  Future<VrmPublicAsset> completeAsset({
    required String assetId,
    required String sha256,
    required int sizeBytes,
  });
}

/// 好友下载 API（由 client_flutter 的 WorldApi 实现）。
abstract interface class VrmDownloadApi {
  /// 仅本人/好友可取；非好友/拉黑/private 返回 null（宿主 404）。
  Future<Uint8List?> downloadAsset({required PublicVrmRef ref});
}

/// 计算 sha256 hex（crypto 已是 client_kit 依赖，不新增依赖）。
String vrmSha256Hex(List<int> bytes) => sha256.convert(bytes).toString();

/// 分片上传：校验大小/配额/分片，逐片上传，失败按指数退避重试，可取消。
class VrmAssetUploader {
  VrmAssetUploader({
    required this.api,
    this.maxAttempts = 3,
    Future<void> Function(Duration delay)? delay,
  }) : _delay = delay ?? ((duration) => Future<void>.delayed(duration));

  final VrmAssetUploadApi api;
  final int maxAttempts;
  final Future<void> Function(Duration delay) _delay;

  /// 上传整份 VRM；返回宿主确认的资产元数据。
  Future<VrmPublicAsset> upload({
    required Uint8List bytes,
    required String assetId,
    String? displayName,
    VrmUploadCancellation? cancellation,
    void Function(VrmUploadProgress progress)? onProgress,
  }) async {
    if (!VrmPublicLimits.validAssetId(assetId)) {
      throw const VrmUploadException(VrmUploadFailure.assetIdInvalid);
    }
    if (bytes.isEmpty || bytes.length > VrmPublicLimits.maxModelBytes) {
      throw const VrmUploadException(VrmUploadFailure.fileTooLarge);
    }
    if (displayName != null && displayName.length > VrmPublicLimits.maxDisplayNameLength) {
      throw const VrmUploadException(VrmUploadFailure.displayNameTooLong);
    }
    final hash = vrmSha256Hex(bytes);
    final totalChunks = (bytes.length + VrmPublicLimits.chunkBytes - 1) ~/ VrmPublicLimits.chunkBytes;
    var sentBytes = 0;
    var uploadedChunks = 0;

    void report(VrmUploadPhase phase, int attempt) => onProgress?.call(VrmUploadProgress(
          phase: phase,
          uploadedChunks: uploadedChunks,
          totalChunks: totalChunks,
          sentBytes: sentBytes,
          totalBytes: bytes.length,
          attempt: attempt,
        ));

    cancellation?.throwIfCancelled();
    report(VrmUploadPhase.creating, 1);
    await _retry(() => api.createAsset(assetId: assetId, displayName: displayName), cancellation, (attempt) => report(VrmUploadPhase.creating, attempt));

    for (var index = 0; index < totalChunks; index++) {
      cancellation?.throwIfCancelled();
      final start = index * VrmPublicLimits.chunkBytes;
      final end = (start + VrmPublicLimits.chunkBytes).clamp(0, bytes.length);
      final chunk = bytes.sublist(start, end);
      var attempt = 0;
      await _retry(
        () => api.uploadChunk(assetId: assetId, index: index, bytes: chunk),
        cancellation,
        (next) {
          attempt = next;
          report(VrmUploadPhase.uploading, next);
        },
      );
      uploadedChunks += 1;
      sentBytes = end;
      report(VrmUploadPhase.uploading, attempt);
    }

    cancellation?.throwIfCancelled();
    report(VrmUploadPhase.completing, 1);
    final asset = await _retry(
      () => api.completeAsset(assetId: assetId, sha256: hash, sizeBytes: bytes.length),
      cancellation,
      (attempt) => report(VrmUploadPhase.completing, attempt),
    );
    if (asset.sha256 != hash || asset.sizeBytes != bytes.length) {
      throw const VrmUploadException(VrmUploadFailure.shaMismatch);
    }
    report(VrmUploadPhase.done, 1);
    return asset;
  }

  Future<T> _retry<T>(
    Future<T> Function() action,
    VrmUploadCancellation? cancellation,
    void Function(int attempt) onAttempt,
  ) async {
    VrmUploadException? last;
    for (var attempt = 1; attempt <= maxAttempts; attempt++) {
      cancellation?.throwIfCancelled();
      onAttempt(attempt);
      try {
        return await action();
      } on VrmUploadException catch (error) {
        last = error;
        if (error.failure == VrmUploadFailure.cancelled) rethrow;
      } catch (error) {
        last = VrmUploadException(_classify(error), error.toString());
      }
      if (attempt < maxAttempts) {
        await _delay(Duration(milliseconds: 200 * (1 << (attempt - 1))));
      }
    }
    throw last ?? const VrmUploadException(VrmUploadFailure.server);
  }

  static VrmUploadFailure _classify(Object error) {
    final text = error.toString().toLowerCase();
    if (text.contains('quota') || text.contains('conflict') || text.contains('limit')) {
      return VrmUploadFailure.quotaExceeded;
    }
    if (text.contains('sha') || text.contains('hash')) return VrmUploadFailure.shaMismatch;
    if (text.contains('chunk')) return VrmUploadFailure.chunkRejected;
    if (text.contains('socket') || text.contains('network') || text.contains('timeout')) {
      return VrmUploadFailure.network;
    }
    return VrmUploadFailure.server;
  }
}

/// 内容寻址缓存条目。
class CachedVrm {
  const CachedVrm({
    required this.modelId,
    required this.ownerId,
    required this.assetId,
    required this.sizeBytes,
    required this.lastUsed,
  });

  final String modelId;
  final String ownerId;
  final String assetId;
  final int sizeBytes;
  final DateTime lastUsed;

  CachedVrm copyWith({DateTime? lastUsed}) => CachedVrm(
        modelId: modelId,
        ownerId: ownerId,
        assetId: assetId,
        sizeBytes: sizeBytes,
        lastUsed: lastUsed ?? this.lastUsed,
      );

  Map<String, Object?> toJson() => {
        'modelId': modelId,
        'ownerId': ownerId,
        'assetId': assetId,
        'sizeBytes': sizeBytes,
        'lastUsed': lastUsed.toUtc().toIso8601String(),
      };

  factory CachedVrm.fromJson(Object? value) {
    if (value is! Map) throw const FormatException('缓存索引无效');
    final modelId = value['modelId'];
    final ownerId = value['ownerId'];
    final assetId = value['assetId'];
    final sizeBytes = value['sizeBytes'];
    final lastUsed = value['lastUsed'];
    final used = lastUsed is String ? DateTime.tryParse(lastUsed) : null;
    if (modelId is! String ||
        !VrmPublicLimits.validSha256(modelId) ||
        ownerId is! String ||
        assetId is! String ||
        sizeBytes is! int ||
        used == null) {
      throw const FormatException('缓存索引无效');
    }
    return CachedVrm(modelId: modelId, ownerId: ownerId, assetId: assetId, sizeBytes: sizeBytes, lastUsed: used.toUtc());
  }
}

/// 缓存存储契约（内存用于测试；client_flutter 用文件实现）。
abstract interface class VrmPublicCacheStore {
  Future<List<CachedVrm>> entries();
  Future<Uint8List?> read(String modelId);
  Future<void> write(CachedVrm entry, Uint8List bytes);
  Future<void> delete(String modelId);
}

/// 内容寻址 LRU 缓存：按 sha256 校验后才落盘；超容量逐出最久未用。
class PublicVrmCache {
  PublicVrmCache({
    required this.store,
    this.maxBytes = VrmPublicLimits.defaultCacheBytes,
    DateTime Function()? now,
  }) : _now = now ?? (() => DateTime.now().toUtc());

  final VrmPublicCacheStore store;
  final int maxBytes;
  final DateTime Function() _now;
  final Map<String, CachedVrm> _index = <String, CachedVrm>{};
  bool _loaded = false;

  Future<void> load() async {
    if (_loaded) return;
    _index
      ..clear()
      ..addEntries((await store.entries()).map((entry) => MapEntry(entry.modelId, entry)));
    _loaded = true;
  }

  int get totalBytes => _index.values.fold<int>(0, (sum, entry) => sum + entry.sizeBytes);
  int get length => _index.length;
  Set<String> get modelIds => Set.unmodifiable(_index.keys);
  CachedVrm? entry(String modelId) => _index[modelId];

  /// 校验 sha256 后写入；哈希不符或超上限直接拒绝（不缓存）。
  Future<bool> put({
    required PublicVrmRef ref,
    required Uint8List bytes,
  }) async {
    await load();
    if (bytes.isEmpty || bytes.length > maxBytes) return false;
    if (vrmSha256Hex(bytes) != ref.sha256) return false;
    final entry = CachedVrm(
      modelId: ref.modelId,
      ownerId: ref.ownerId,
      assetId: ref.assetId,
      sizeBytes: bytes.length,
      lastUsed: _now(),
    );
    _index[entry.modelId] = entry;
    await store.write(entry, bytes);
    await _evict(keep: entry.modelId);
    return true;
  }

  Future<Uint8List?> get(String modelId) async {
    await load();
    final cached = _index[modelId];
    if (cached == null) return null;
    final bytes = await store.read(modelId);
    if (bytes == null || vrmSha256Hex(bytes) != modelId) {
      await remove(modelId);
      return null;
    }
    _index[modelId] = cached.copyWith(lastUsed: _now());
    return bytes;
  }

  Future<void> remove(String modelId) async {
    await load();
    _index.remove(modelId);
    await store.delete(modelId);
  }

  /// 拉黑/删除资产后清理引用相关缓存。
  Future<int> removeOwner(String ownerId) async {
    await load();
    final victims = _index.values.where((entry) => entry.ownerId == ownerId).map((entry) => entry.modelId).toList();
    for (final modelId in victims) {
      await remove(modelId);
    }
    return victims.length;
  }

  Future<int> removeAsset(String assetId) async {
    await load();
    final victims = _index.values.where((entry) => entry.assetId == assetId).map((entry) => entry.modelId).toList();
    for (final modelId in victims) {
      await remove(modelId);
    }
    return victims.length;
  }

  Future<void> _evict({String? keep}) async {
    if (totalBytes <= maxBytes) return;
    final sorted = _index.values.toList()..sort((a, b) => a.lastUsed.compareTo(b.lastUsed));
    for (final entry in sorted) {
      if (totalBytes <= maxBytes) break;
      if (entry.modelId == keep) continue;
      await remove(entry.modelId);
    }
  }
}

/// 解析结果：好友 public VRM 可用、回退默认 VRM 或明确不回退（被拉黑）。
enum PublicVrmResolutionKind { cached, downloaded, fallbackDefault, blocked }

class PublicVrmResolution {
  const PublicVrmResolution({required this.kind, this.modelId, this.ref, this.reason});

  final PublicVrmResolutionKind kind;
  final String? modelId;
  final PublicVrmRef? ref;
  final String? reason;

  bool get ready => kind == PublicVrmResolutionKind.cached || kind == PublicVrmResolutionKind.downloaded;
  String? get fallbackModelId => ready ? modelId : null;
}

/// 好友公开 VRM 解析：缓存命中 → 下载 → sha 校验 → 缓存；失败/超限/拉黑回退默认 VRM。
///
/// 默认 VRM 由页面 v1.5 的随包 `default.glb` 承担；本类只返回应使用的 modelId（默认返回 null，
/// 由调用方沿用内置默认 VRM）。
class PublicVrmResolver {
  PublicVrmResolver({
    required this.cache,
    required this.downloader,
    this.blacklistedOwners = const <String>{},
  });

  final PublicVrmCache cache;
  final VrmDownloadApi downloader;
  final Set<String> blacklistedOwners;

  Future<PublicVrmResolution> resolve(PublicVrmRef ref) async {
    if (blacklistedOwners.contains(ref.ownerId)) {
      return PublicVrmResolution(kind: PublicVrmResolutionKind.blocked, ref: ref, reason: 'blocked');
    }
    if (ref.sizeBytes > VrmPublicLimits.maxModelBytes) {
      return const PublicVrmResolution(kind: PublicVrmResolutionKind.fallbackDefault, reason: 'too-large');
    }
    final cached = await cache.get(ref.modelId);
    if (cached != null) {
      return PublicVrmResolution(kind: PublicVrmResolutionKind.cached, modelId: ref.modelId, ref: ref);
    }
    try {
      final bytes = await downloader.downloadAsset(ref: ref);
      if (bytes == null) {
        return const PublicVrmResolution(kind: PublicVrmResolutionKind.fallbackDefault, reason: 'not-friend');
      }
      final stored = await cache.put(ref: ref, bytes: bytes);
      if (!stored) {
        return const PublicVrmResolution(kind: PublicVrmResolutionKind.fallbackDefault, reason: 'hash-mismatch');
      }
      return PublicVrmResolution(kind: PublicVrmResolutionKind.downloaded, modelId: ref.modelId, ref: ref);
    } catch (error) {
      return PublicVrmResolution(
        kind: PublicVrmResolutionKind.fallbackDefault,
        reason: 'download-failed: $error',
      );
    }
  }
}

/// 内存缓存存储（测试/离线装配用）。
class InMemoryVrmPublicCacheStore implements VrmPublicCacheStore {
  final Map<String, CachedVrm> _entries = <String, CachedVrm>{};
  final Map<String, Uint8List> _bytes = <String, Uint8List>{};

  @override
  Future<List<CachedVrm>> entries() async => List<CachedVrm>.of(_entries.values);

  @override
  Future<Uint8List?> read(String modelId) async => _bytes[modelId];

  @override
  Future<void> write(CachedVrm entry, Uint8List bytes) async {
    _entries[entry.modelId] = entry;
    _bytes[entry.modelId] = Uint8List.fromList(bytes);
  }

  @override
  Future<void> delete(String modelId) async {
    _entries.remove(modelId);
    _bytes.remove(modelId);
  }
}

/// 账号级公开形象选择的本地持久化契约（client_flutter 用 JSON 文件实现）。
abstract interface class PublicVrmSelectionStore {
  Future<PublicVrmSelection?> read();
  Future<void> write(PublicVrmSelection? selection);
}

/// 内存实现（测试/离线）。
class InMemoryPublicVrmSelectionStore implements PublicVrmSelectionStore {
  PublicVrmSelection? _selection;

  @override
  Future<PublicVrmSelection?> read() async => _selection;

  @override
  Future<void> write(PublicVrmSelection? selection) async => _selection = selection;
}
