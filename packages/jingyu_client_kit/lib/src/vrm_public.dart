/// v2.1 E8 客户端内核：公开 VRM（好友可见）资产模型、分片上传、内容寻址缓存与好友解析。
///
/// 与宿主路由 `GET/POST /world/vrm/assets…` 对齐（apps/host/lib/src/world/vrm_module.dart）：
/// 初始化 `{assetId, displayName?}`（只作 ack，返回未完成草稿 [VrmAssetDraft]）→ 分片
/// ≤512KiB `{dataBase64}` → 完成 `{sha256, sizeBytes}`（完成态 [VrmPublicAsset] 保持严格
/// 不变量）；列表/删除/可见性/下载（下载只允许本人或好友，非好友/拉黑/私有一律 404）。
/// 好友下载优先走分块二进制（[VrmChunkDownloadApi]：逐块校验、增量 sha256、原子落位），
/// 只有小文件/旧宿主才回退整份 JSON 的 [VrmDownloadApi]。
///
/// 本模块不依赖 Flutter，也不做 HTTP：网络由调用方实现 [VrmAssetUploadApi] /
/// [VrmDownloadApi] / [VrmChunkDownloadApi]；这里保证分片、重试、取消、进度、sha256 校验、
/// LRU 与黑名单语义可单测。
library;

import 'dart:async';
import 'dart:convert';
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

  /// 旧宿主只提供整份 Base64 JSON 下载；只有不超过该大小的模型才走兼容回退，
  /// 避免把大模型整份读进内存（新宿主走分块二进制下载）。
  static const int legacyJsonDownloadMaxBytes = 4 * 1024 * 1024;

  /// 分块下载的读空闲超时：每收到一块数据就重新计时，慢但持续传输不会被误杀。
  static const Duration chunkIdleTimeout = Duration(seconds: 15);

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

/// 宿主尚未完成的 VRM 资产行（草稿）。
///
/// 宿主 `POST /world/vrm/assets` 在客户端发出首个分片前就落一行草稿
/// （`sha256 == ''` 且 `sizeBytes == 0`），完成校验后才写入最终摘要与大小；
/// 上传中断留下的草稿也可能出现在列表里。完成的 [VrmPublicAsset] 保持严格
/// 不变量（合法 64 位 sha256 且大小在 1..64MiB），草稿由本类型显式解析，
/// 上传的 create 回执只按 ack 处理，不能按完成态解析。
class VrmAssetDraft {
  const VrmAssetDraft({
    required this.assetId,
    required this.ownerId,
    required this.visibility,
    required this.createdAt,
    required this.updatedAt,
    this.displayName,
  });

  final String assetId;
  final String ownerId;
  final VrmAssetVisibility visibility;
  final DateTime createdAt;
  final DateTime updatedAt;
  final String? displayName;

  /// 草稿没有可校验的字节：宿主完成前 sha256 为空、大小为 0。
  bool get isDraft => true;

  Map<String, Object?> toJson() => {
        'assetId': assetId,
        'ownerId': ownerId,
        'sha256': '',
        'sizeBytes': 0,
        'visibility': visibility.wire,
        'createdAt': createdAt.toUtc().toIso8601String(),
        'updatedAt': updatedAt.toUtc().toIso8601String(),
        if (displayName != null) 'displayName': displayName,
      };

  factory VrmAssetDraft.fromJson(Object? value) {
    if (value is! Map) throw const FormatException('公开 VRM 草稿无效');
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
        sha256 != '' ||
        sizeBytes != 0 ||
        visibility == null ||
        created == null ||
        updated == null ||
        (displayName != null &&
            (displayName is! String ||
                displayName.length > VrmPublicLimits.maxDisplayNameLength))) {
      throw const FormatException('公开 VRM 草稿无效');
    }
    return VrmAssetDraft(
      assetId: assetId,
      ownerId: ownerId,
      visibility: visibility,
      createdAt: created.toUtc(),
      updatedAt: updated.toUtc(),
      displayName: displayName as String?,
    );
  }
}

/// 解析 `GET /world/vrm/assets` 的单个条目：草稿行（宿主完成前 `sha256 == ''`
/// 且 `sizeBytes == 0`）校验形状后返回 null 供调用方跳过；完成态保持
/// [VrmPublicAsset] 的严格校验；其它畸形条目抛 [FormatException]。
VrmPublicAsset? vrmPublicAssetFromListEntry(Object? value) {
  if (value is Map && value['sha256'] == '' && value['sizeBytes'] == 0) {
    VrmAssetDraft.fromJson(value);
    return null;
  }
  return VrmPublicAsset.fromJson(value);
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

/// 上传中止能力（可选）：取消/失败时通知宿主删除草稿与残片，释放预占。
///
/// 宿主收到中止后，迟到到达的分片或完成回包只会得到 notFound，不会发布半成品。
abstract interface class VrmAssetAbortApi {
  Future<void> abortAsset(String assetId);
}

/// 好友下载 API（由 client_flutter 的 WorldApi 实现）。
abstract interface class VrmDownloadApi {
  /// 仅本人/好友可取；非好友/拉黑/private 返回 null（宿主 404）。
  ///
  /// 这是旧协议（整份 Base64 JSON）的兼容回退路径，只用于小文件或旧宿主：
  /// 实现必须对正文大小设上限（[VrmPublicLimits.legacyJsonDownloadMaxBytes]），
  /// 不能让大模型整份进内存。新宿主/大文件走 [VrmChunkDownloadApi]。
  Future<Uint8List?> downloadAsset({required PublicVrmRef ref});
}

/// 下载失败原因（给解析器回退与 UI 文案用）。
enum VrmDownloadFailure {
  /// 调用方取消（[VrmDownloadCancellation]）。
  cancelled,

  /// 读空闲超时（按进度重置，持续传输不会触发）。
  timeout,

  /// 网络/连接中断。
  network,

  /// 宿主不可用或拒绝（鉴权、服务端错误等）。
  unavailable,

  /// 宿主没有该资产/路由，或非好友/拉黑/private（宿主不泄露区别）。
  notFound,

  /// 宿主响应超出允许大小或编码不受支持。
  tooLarge,

  /// 响应头/分块范围与预期协议不符。
  protocol,

  /// 分块或整份摘要/长度校验失败。
  integrity,
}

class VrmDownloadException implements Exception {
  const VrmDownloadException(this.failure, [this.detail]);
  final VrmDownloadFailure failure;
  final String? detail;

  @override
  String toString() => 'VrmDownloadException(${failure.name}${detail == null ? '' : ': $detail'})';
}

/// 下载取消令牌：分块之间、等待与传输中检查；传输实现可注册中止回调。
class VrmDownloadCancellation {
  bool _cancelled = false;
  final Set<void Function()> _abort = <void Function()>{};

  bool get isCancelled => _cancelled;

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    final listeners = _abort.toList();
    _abort.clear();
    for (final listener in listeners) {
      try {
        listener();
      } catch (_) {
        // 中止回调只负责尽快断开传输；失败不影响取消语义。
      }
    }
  }

  /// 传输实现注册中止回调（例如取消底层 HTTP 请求/流订阅）。
  void addAbortListener(void Function() listener) {
    if (_cancelled) {
      listener();
      return;
    }
    _abort.add(listener);
  }

  void removeAbortListener(void Function() listener) => _abort.remove(listener);

  void throwIfCancelled() {
    if (_cancelled) throw const VrmDownloadException(VrmDownloadFailure.cancelled);
  }
}

/// 下载进度（UI 可直接消费）。
class VrmDownloadProgress {
  const VrmDownloadProgress({
    required this.receivedBytes,
    required this.totalBytes,
    required this.chunkIndex,
    required this.chunkCount,
  });

  final int receivedBytes;
  final int totalBytes;
  final int chunkIndex;
  final int chunkCount;

  double get fraction => totalBytes <= 0 ? 0 : receivedBytes / totalBytes;
}

/// 宿主分块下载返回的单个分块（≤512 KiB，不把整份模型读进内存）。
class VrmDownloadChunk {
  const VrmDownloadChunk({
    required this.offset,
    required this.bytes,
    required this.totalBytes,
    required this.chunkSha256,
    this.assetSha256,
  });

  /// 本块在整份模型中的字节偏移。
  final int offset;

  /// 本块原始字节。
  final List<int> bytes;

  /// 宿主声明的整份模型大小。
  final int totalBytes;

  /// 宿主声明的本块 sha256（hex）。
  final String chunkSha256;

  /// 宿主声明的整份模型 sha256（hex；旧替身可缺省）。与引用摘要不一致时立即拒绝。
  final String? assetSha256;
}

/// 有界分块下载 API（由 client_flutter 的 WorldApi 实现）。
///
/// 宿主没有分块路由（旧宿主）或资产不可见时抛 [VrmDownloadException]
/// （`notFound`），调用方再按小文件预算回退到旧 JSON 协议。
abstract interface class VrmChunkDownloadApi {
  Future<VrmDownloadChunk> downloadChunk({
    required PublicVrmRef ref,
    required int index,
    VrmDownloadCancellation? cancellation,
  });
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
        final value = await action();
        // 取消在请求在途时生效：结果返回后立即按取消处理，避免"取消后迟到
        // 回包"继续推进完成/发布。
        cancellation?.throwIfCancelled();
        return value;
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

/// 流式缓存写入句柄：分块写入临时位置，校验通过后原子落位到内容寻址文件。
abstract interface class VrmPublicCacheWriter {
  /// 追加一块字节到临时数据（不改变已提交的缓存）。
  Future<void> add(List<int> chunk);

  /// 全部字节已校验：把临时数据原子落位并写入索引。
  Future<void> commit(CachedVrm entry);

  /// 丢弃临时数据（失败/取消）；可重复调用。
  Future<void> abort();
}

/// 缓存存储契约（内存用于测试；client_flutter 用文件实现）。
abstract interface class VrmPublicCacheStore {
  Future<List<CachedVrm>> entries();
  Future<Uint8List?> read(String modelId);
  Future<void> write(CachedVrm entry, Uint8List bytes);
  Future<void> delete(String modelId);

  /// 打开流式写入句柄：临时数据与最终内容寻址文件同目录，便于原子改名。
  Future<VrmPublicCacheWriter> openWrite(String modelId);

  /// 以流的方式读取已缓存模型（校验/加载不要求整份进内存）；缺失返回 null。
  Future<Stream<List<int>>?> openRead(String modelId);
}

/// 流式写入缓存的结果。
enum VrmCachePutResult {
  /// 摘要与长度均一致，已原子落位。
  stored,

  /// 整份 sha256 与引用不一致（未缓存）。
  hashMismatch,

  /// 字节数与引用 sizeBytes 不一致（未缓存）。
  sizeMismatch,

  /// 超过模型上限或缓存容量（未缓存）。
  tooLarge,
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

  /// 流式写入：回调把分块交给临时写入句柄，边写边算整份 sha256 与字节数；只有
  /// 两者都与 [ref] 一致时才原子落位并更新索引。回调抛出的异常（取消/网络）会
  /// 清理临时数据后原样抛出；摘要/长度不符返回对应结果且不缓存。
  Future<VrmCachePutResult> putStreamed({
    required PublicVrmRef ref,
    required Future<void> Function(VrmPublicCacheWriter writer) write,
  }) async {
    await load();
    if (!VrmPublicLimits.validSha256(ref.sha256)) return VrmCachePutResult.hashMismatch;
    if (ref.sizeBytes <= 0 ||
        ref.sizeBytes > VrmPublicLimits.maxModelBytes ||
        ref.sizeBytes > maxBytes) {
      return VrmCachePutResult.tooLarge;
    }
    final writer = await store.openWrite(ref.modelId);
    var committed = false;
    try {
      final hash = _CountingCacheWriter(writer, ref.sizeBytes);
      await write(hash);
      if (hash.count != ref.sizeBytes) {
        await writer.abort();
        return VrmCachePutResult.sizeMismatch;
      }
      if (hash.digest != ref.sha256) {
        await writer.abort();
        return VrmCachePutResult.hashMismatch;
      }
      final entry = CachedVrm(
        modelId: ref.modelId,
        ownerId: ref.ownerId,
        assetId: ref.assetId,
        sizeBytes: ref.sizeBytes,
        lastUsed: _now(),
      );
      await writer.commit(entry);
      committed = true;
      _index[entry.modelId] = entry;
      await _evict(keep: entry.modelId);
      return VrmCachePutResult.stored;
    } catch (_) {
      if (!committed) {
        try {
          await writer.abort();
        } catch (_) {
          // 清理失败不覆盖原始取消/网络异常。
        }
      }
      rethrow;
    }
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

  /// 缓存命中校验：以流的方式重算已存文件的 sha256，不把整份模型读进内存。
  /// 文件缺失或摘要不符时删除该条目并返回 false。
  Future<bool> verify(String modelId) async {
    await load();
    final cached = _index[modelId];
    if (cached == null) return false;
    final stream = await store.openRead(modelId);
    if (stream == null) {
      await remove(modelId);
      return false;
    }
    final sink = _DigestCapture();
    final conversion = sha256.startChunkedConversion(sink);
    try {
      await for (final chunk in stream) {
        conversion.add(chunk);
      }
      conversion.close();
    } catch (_) {
      // 读盘失败按缓存未命中处理（删索引，后续重下）。
      await remove(modelId);
      return false;
    }
    if (sink.digest?.toString() != modelId) {
      await remove(modelId);
      return false;
    }
    _index[modelId] = cached.copyWith(lastUsed: _now());
    return true;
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

  /// 清空全部受控缓存（换号/恢复默认形象时使用）。
  Future<int> removeAll() async {
    await load();
    final victims = _index.keys.toList();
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

/// 好友公开 VRM 解析：缓存命中 → 分块下载（有界内存）→ 逐块/整份校验 → 原子落位缓存；
/// 旧宿主或小文件回退旧 JSON 协议；失败/超限/拉黑回退默认 VRM。
///
/// 默认 VRM 由页面 v1.5 的随包 `default.glb` 承担；本类只返回应使用的 modelId（默认返回 null，
/// 由调用方沿用内置默认 VRM）。
class PublicVrmResolver {
  PublicVrmResolver({
    required this.cache,
    required this.downloader,
    this.chunkDownloader,
    this.blacklistedOwners = const <String>{},
    this.isRevoked,
  });

  final PublicVrmCache cache;
  final VrmDownloadApi downloader;

  /// 分块二进制下载（新宿主）。为空时只走旧 JSON 回退（小文件/旧测试替身）。
  final VrmChunkDownloadApi? chunkDownloader;
  final Set<String> blacklistedOwners;

  /// 额外的撤权判定（解除好友/好友开关关闭等）。命中时不得使用缓存、不得发起
  /// 下载，进行中的读取要中止并丢弃迟到结果。
  final bool Function(String ownerId)? isRevoked;

  bool _revoked(PublicVrmRef ref) => isRevoked?.call(ref.ownerId) ?? false;

  Future<PublicVrmResolution> resolve(
    PublicVrmRef ref, {
    VrmDownloadCancellation? cancellation,
    void Function(VrmDownloadProgress progress)? onProgress,
  }) async {
    if (blacklistedOwners.contains(ref.ownerId)) {
      return PublicVrmResolution(kind: PublicVrmResolutionKind.blocked, ref: ref, reason: 'blocked');
    }
    if (_revoked(ref)) {
      await cache.removeOwner(ref.ownerId);
      return PublicVrmResolution(kind: PublicVrmResolutionKind.fallbackDefault, ref: ref, reason: 'revoked');
    }
    if (ref.sizeBytes <= 0 || !VrmPublicLimits.validSha256(ref.sha256)) {
      return const PublicVrmResolution(kind: PublicVrmResolutionKind.fallbackDefault, reason: 'invalid-ref');
    }
    if (ref.sizeBytes > VrmPublicLimits.maxModelBytes) {
      return const PublicVrmResolution(kind: PublicVrmResolutionKind.fallbackDefault, reason: 'too-large');
    }
    // 缓存命中只流式复核已存文件的 sha256，不整份读入内存。
    if (await cache.verify(ref.modelId)) {
      return PublicVrmResolution(kind: PublicVrmResolutionKind.cached, modelId: ref.modelId, ref: ref);
    }
    final chunked = chunkDownloader;
    if (chunked != null) {
      final resolution = await _resolveChunked(ref, chunked, cancellation, onProgress);
      if (resolution != null) return resolution;
      // 分块路由不可用（旧宿主 404，与"非好友/拉黑/private"在宿主侧不可区分）。
      // 只有小文件才肯走整份 JSON 回退，避免旧宿主大模型整份进内存。
      if (ref.sizeBytes > VrmPublicLimits.legacyJsonDownloadMaxBytes) {
        return const PublicVrmResolution(
          kind: PublicVrmResolutionKind.fallbackDefault,
          reason: 'unavailable',
        );
      }
    }
    return _resolveLegacy(ref, onProgress);
  }

  /// 分块下载并流式写入缓存。返回 null 表示宿主没有分块路由/资产不可见（可尝试旧回退）。
  Future<PublicVrmResolution?> _resolveChunked(
    PublicVrmRef ref,
    VrmChunkDownloadApi chunks,
    VrmDownloadCancellation? cancellation,
    void Function(VrmDownloadProgress progress)? onProgress,
  ) async {
    final chunkBytes = VrmPublicLimits.chunkBytes;
    final chunkCount = (ref.sizeBytes + chunkBytes - 1) ~/ chunkBytes;
    try {
      final result = await cache.putStreamed(ref: ref, write: (writer) async {
        var index = 0;
        var received = 0;
        while (received < ref.sizeBytes) {
          cancellation?.throwIfCancelled();
          if (_revoked(ref)) throw const _RevokedAccess();
          final offset = index * chunkBytes;
          final remaining = ref.sizeBytes - offset;
          final expectedLength = remaining < chunkBytes ? remaining : chunkBytes;
          final VrmDownloadChunk chunk;
          try {
            chunk = await chunks.downloadChunk(ref: ref, index: index, cancellation: cancellation);
          } on VrmDownloadException catch (error) {
            if (error.failure == VrmDownloadFailure.notFound && index == 0) {
              throw const _ChunkRouteUnavailable();
            }
            rethrow;
          }
          // 迟到的分块回包：读取期间被撤权就丢弃，不写入临时缓存。
          if (_revoked(ref)) throw const _RevokedAccess();
          if (chunk.offset != offset ||
              chunk.bytes.length != expectedLength ||
              chunk.totalBytes != ref.sizeBytes) {
            throw const VrmDownloadException(VrmDownloadFailure.protocol, '分块范围与引用不一致');
          }
          if (chunk.assetSha256 != null && chunk.assetSha256 != ref.sha256) {
            throw const VrmDownloadException(VrmDownloadFailure.integrity, '资产摘要与引用不一致');
          }
          if (vrmSha256Hex(chunk.bytes) != chunk.chunkSha256) {
            throw const VrmDownloadException(VrmDownloadFailure.integrity, '分块摘要不符');
          }
          await writer.add(chunk.bytes);
          received += chunk.bytes.length;
          index += 1;
          onProgress?.call(VrmDownloadProgress(
            receivedBytes: received,
            totalBytes: ref.sizeBytes,
            chunkIndex: index,
            chunkCount: chunkCount,
          ));
        }
      });
      if (_revoked(ref)) {
        // 提交缓存与撤权竞态：撤权后不得留下可命中的受控缓存。
        await cache.remove(ref.modelId);
        return PublicVrmResolution(kind: PublicVrmResolutionKind.fallbackDefault, ref: ref, reason: 'revoked');
      }
      return switch (result) {
        VrmCachePutResult.stored =>
          PublicVrmResolution(kind: PublicVrmResolutionKind.downloaded, modelId: ref.modelId, ref: ref),
        VrmCachePutResult.hashMismatch =>
          const PublicVrmResolution(kind: PublicVrmResolutionKind.fallbackDefault, reason: 'hash-mismatch'),
        VrmCachePutResult.sizeMismatch =>
          const PublicVrmResolution(kind: PublicVrmResolutionKind.fallbackDefault, reason: 'size-mismatch'),
        VrmCachePutResult.tooLarge =>
          const PublicVrmResolution(kind: PublicVrmResolutionKind.fallbackDefault, reason: 'too-large'),
      };
    } on _ChunkRouteUnavailable {
      return null;
    } on _RevokedAccess {
      await cache.remove(ref.modelId);
      return PublicVrmResolution(kind: PublicVrmResolutionKind.fallbackDefault, ref: ref, reason: 'revoked');
    } on VrmDownloadException catch (error) {
      if (error.failure == VrmDownloadFailure.cancelled) {
        if (_revoked(ref)) {
          await cache.remove(ref.modelId);
          return PublicVrmResolution(kind: PublicVrmResolutionKind.fallbackDefault, ref: ref, reason: 'revoked');
        }
        return const PublicVrmResolution(kind: PublicVrmResolutionKind.fallbackDefault, reason: 'cancelled');
      }
      return PublicVrmResolution(
        kind: PublicVrmResolutionKind.fallbackDefault,
        reason: 'download-failed: $error',
      );
    } catch (error) {
      return PublicVrmResolution(
        kind: PublicVrmResolutionKind.fallbackDefault,
        reason: 'download-failed: $error',
      );
    }
  }

  /// 旧协议兼容回退（整份字节）：仅小文件/旧宿主；同样校验长度与 sha256。
  Future<PublicVrmResolution> _resolveLegacy(
    PublicVrmRef ref,
    void Function(VrmDownloadProgress progress)? onProgress,
  ) async {
    if (_revoked(ref)) {
      return PublicVrmResolution(kind: PublicVrmResolutionKind.fallbackDefault, ref: ref, reason: 'revoked');
    }
    try {
      final bytes = await downloader.downloadAsset(ref: ref);
      if (bytes == null) {
        return const PublicVrmResolution(kind: PublicVrmResolutionKind.fallbackDefault, reason: 'not-friend');
      }
      if (_revoked(ref)) {
        await cache.removeOwner(ref.ownerId);
        return PublicVrmResolution(kind: PublicVrmResolutionKind.fallbackDefault, ref: ref, reason: 'revoked');
      }
      if (bytes.length != ref.sizeBytes || vrmSha256Hex(bytes) != ref.sha256) {
        return const PublicVrmResolution(kind: PublicVrmResolutionKind.fallbackDefault, reason: 'hash-mismatch');
      }
      final stored = await cache.put(ref: ref, bytes: bytes);
      if (!stored) {
        return const PublicVrmResolution(kind: PublicVrmResolutionKind.fallbackDefault, reason: 'hash-mismatch');
      }
      if (_revoked(ref)) {
        await cache.removeOwner(ref.ownerId);
        return PublicVrmResolution(kind: PublicVrmResolutionKind.fallbackDefault, ref: ref, reason: 'revoked');
      }
      onProgress?.call(VrmDownloadProgress(
        receivedBytes: bytes.length,
        totalBytes: ref.sizeBytes,
        chunkIndex: 1,
        chunkCount: 1,
      ));
      return PublicVrmResolution(kind: PublicVrmResolutionKind.downloaded, modelId: ref.modelId, ref: ref);
    } catch (error) {
      return PublicVrmResolution(
        kind: PublicVrmResolutionKind.fallbackDefault,
        reason: 'download-failed: $error',
      );
    }
  }
}

/// 宿主没有分块路由/资产不可见：由调用方决定是否按小文件预算回退旧协议。
class _ChunkRouteUnavailable implements Exception {
  const _ChunkRouteUnavailable();
}

/// 读取期间撤权：中止回写并丢弃迟到结果。
class _RevokedAccess implements Exception {
  const _RevokedAccess();
}

/// 收集分块 sha256 转换的最终摘要。
class _DigestCapture implements Sink<Digest> {
  Digest? digest;

  @override
  void add(Digest data) => digest = data;

  @override
  void close() {}
}

/// 流式写入包装：边写临时句柄边统计字节数并增量计算整份 sha256。
class _CountingCacheWriter implements VrmPublicCacheWriter {
  _CountingCacheWriter(this._inner, this._declaredSize);

  final VrmPublicCacheWriter _inner;
  final int _declaredSize;
  final _DigestCapture _digestSink = _DigestCapture();
  late final ByteConversionSink _hash = sha256.startChunkedConversion(_digestSink);
  int _count = 0;

  int get count => _count;
  String get digest {
    _hash.close();
    return _digestSink.digest?.toString() ?? '';
  }

  @override
  Future<void> add(List<int> chunk) async {
    _count += chunk.length;
    if (_count > _declaredSize) {
      throw const VrmDownloadException(VrmDownloadFailure.integrity, '下载字节数超过声明大小');
    }
    _hash.add(chunk);
    await _inner.add(chunk);
  }

  @override
  Future<void> commit(CachedVrm entry) => _inner.commit(entry);

  @override
  Future<void> abort() => _inner.abort();
}

/// 内存缓存存储（测试/离线装配用）。
class InMemoryVrmPublicCacheStore implements VrmPublicCacheStore {
  final Map<String, CachedVrm> _entries = <String, CachedVrm>{};
  final Map<String, Uint8List> _bytes = <String, Uint8List>{};

  /// 未提交的临时缓冲（落位前不进入 [_bytes]）。
  final Map<String, _MemoryCacheWriter> _writers = <String, _MemoryCacheWriter>{};

  /// 仍处于打开状态的临时写入数（测试断言取消/失败后无泄漏）。
  int get openWriters => _writers.length;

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

  @override
  Future<VrmPublicCacheWriter> openWrite(String modelId) async {
    final writer = _MemoryCacheWriter(this, modelId);
    _writers[modelId] = writer;
    return writer;
  }

  @override
  Future<Stream<List<int>>?> openRead(String modelId) async {
    final bytes = _bytes[modelId];
    if (bytes == null) return null;
    return Stream<List<int>>.value(bytes);
  }

  void _finishWriter(_MemoryCacheWriter writer) {
    if (identical(_writers[writer.modelId], writer)) _writers.remove(writer.modelId);
  }
}

class _MemoryCacheWriter implements VrmPublicCacheWriter {
  _MemoryCacheWriter(this._store, this.modelId);

  final InMemoryVrmPublicCacheStore _store;
  final String modelId;
  final List<int> _buffer = <int>[];
  bool _closed = false;

  @override
  Future<void> add(List<int> chunk) async {
    if (_closed) throw StateError('cache writer closed');
    _buffer.addAll(chunk);
  }

  @override
  Future<void> commit(CachedVrm entry) async {
    if (_closed) throw StateError('cache writer closed');
    _closed = true;
    await _store.write(entry, Uint8List.fromList(_buffer));
    _buffer.clear();
    _store._finishWriter(this);
  }

  @override
  Future<void> abort() async {
    _closed = true;
    _buffer.clear();
    _store._finishWriter(this);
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
