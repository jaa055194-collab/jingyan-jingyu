/// v2.1 E8 VRM 好友可见资产库模块：上传/分片/完成/列表/删除/可见性/下载路由。
///
/// 与 stream_hub/world_module 解耦（独立模块，勿改那两个文件）。身份取自认证
/// principal，ownerId 永远取账号本身；下载用查询参数里的 owner 做好友可见性判定。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'presence.dart' show VisitAccessPolicy;
import 'vrm_assets.dart';

/// VRM 资产模块（独立挂载，不改 world_module/stream_hub）。
class VrmAssetModule extends HostModule {
  VrmAssetModule({
    VrmAssetStore? store,
    this.policy,
    this.clock = const SystemClock(),
    this.quota = const VrmAssetQuota(),
  }) : _store = store ?? InMemoryVrmAssetStore() {
    _service = VrmAssetService(
      store: _store,
      policy: policy ?? _NoopPolicy(),
      clock: clock,
      quota: quota,
    );
  }

  final VrmAssetStore _store;
  final VisitAccessPolicy? policy;
  final Clock clock;
  final VrmAssetQuota quota;
  late final VrmAssetService _service;
  VrmAssetService get assets => _service;

  /// 最近一次启动回收的报告（未启动/尚未回收时为空）。
  VrmRecoveryReport? lastRecovery;

  @override
  String get name => 'vrm';

  @override
  List<String> get dependsOn => const <String>['social'];

  @override
  Future<void> configure(HostServices services) async {
    services.provide<VrmAssetStore>(_store, owner: name);
  }

  @override
  Future<void> start() async {
    // 启动回收：过期上传残片、孤儿文件，以及落地字节与索引不一致的条目。
    final result = await _service.recover();
    lastRecovery = result.valueOrNull;
  }

  @override
  void mount(Router router) {
    router.post(Routes.vrmAssets, _create);
    router.get(Routes.vrmAssets, _list);
    router.post(Routes.vrmAssetChunks, _chunk);
    router.post(Routes.vrmAssetComplete, _complete);
    router.delete(Routes.vrmAsset, _delete);
    router.delete('${Routes.vrmAsset}/draft', _abortDraft);
    router.put(Routes.vrmAssetVisibility, _visibility);
    router.get(Routes.vrmAssetBytes, _download);
    // 有界分块下载：与上传分片同一路径（GET 与 POST 不冲突），按 512KiB 区间只读
    // 该块，返回原始二进制。旧客户端仍走上面的整份 JSON 下载，不受影响。
    router.get(Routes.vrmAssetChunks, _downloadChunk);
  }

  Future<HostResponse> _unauth() async =>
      HostResponse.failure(const Failure(FailureCode.unauthenticated, 'authentication required'));

  Future<HostResponse> _bad() async =>
      HostResponse.failure(const Failure(FailureCode.invalidArgument, 'bad request'));

  Future<HostResponse> _notFound() async =>
      HostResponse.failure(const Failure(FailureCode.notFound, 'not found'));

  Future<HostResponse> _create(HostRequest request) async {
    final principal = request.principal;
    if (principal == null) return _unauth();
    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>>) return HostResponse.failure(body.failure);
    final json = body.value;
    if (json.keys.toSet().difference(const {'assetId', 'displayName'}).isNotEmpty) {
      return _bad();
    }
    final assetId = json['assetId'];
    final displayName = json['displayName'];
    if (assetId is! String || (displayName != null && displayName is! String)) {
      return _bad();
    }
    final result = await _service.create(
      ownerId: principal.accountId,
      assetId: assetId,
      displayName: displayName as String?,
    );
    return HostResponse.fromResult(result, (meta) => meta.toJson());
  }

  Future<HostResponse> _chunk(HostRequest request) async {
    final principal = request.principal;
    if (principal == null) return _unauth();
    final assetId = request.pathParams['assetId'] ?? '';
    final indexRaw = request.pathParams['index'] ?? '';
    final index = int.tryParse(indexRaw);
    if (index == null) return _bad();
    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>>) return HostResponse.failure(body.failure);
    final json = body.value;
    if (json.keys.toSet().difference(const {'dataBase64'}).isNotEmpty) return _bad();
    final data = json['dataBase64'];
    if (data is! String) return _bad();
    late final List<int> bytes;
    try {
      bytes = base64Decode(data);
    } on FormatException {
      return _bad();
    }
    final result = await _service.uploadChunk(
      ownerId: principal.accountId,
      assetId: assetId,
      index: index,
      bytes: bytes,
    );
    return HostResponse.fromResult(result, (_) => const {'ok': true});
  }

  Future<HostResponse> _complete(HostRequest request) async {
    final principal = request.principal;
    if (principal == null) return _unauth();
    final assetId = request.pathParams['assetId'] ?? '';
    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>>) return HostResponse.failure(body.failure);
    final json = body.value;
    if (json.keys.toSet().difference(const {'sha256', 'sizeBytes'}).isNotEmpty) {
      return _bad();
    }
    final sha256 = json['sha256'];
    final sizeBytes = json['sizeBytes'];
    if (sha256 is! String || sizeBytes is! int) return _bad();
    final result = await _service.complete(
      ownerId: principal.accountId,
      assetId: assetId,
      sha256: sha256,
      sizeBytes: sizeBytes,
    );
    return HostResponse.fromResult(result, (meta) => meta.toJson());
  }

  Future<HostResponse> _list(HostRequest request) async {
    final principal = request.principal;
    if (principal == null) return _unauth();
    final result = await _service.list(principal.accountId);
    return HostResponse.fromResult(
      result,
      // 草稿行（尚未完成校验）不是可用资产：不进入 wire 列表，旧客户端按完成态
      // 严格解析列表时也不会被一条中断的上传整体阻断。完成态格式不变。
      (metas) => {
        'assets': [
          for (final meta in metas)
            if (!meta.isDraft) meta.toJson(),
        ],
      },
    );
  }

  Future<HostResponse> _abortDraft(HostRequest request) async {
    final principal = request.principal;
    if (principal == null) return _unauth();
    final result = await _service.abortDraft(principal.accountId, request.pathParams['assetId'] ?? '');
    return HostResponse.fromResult(result, (_) => const {'ok': true});
  }

  Future<HostResponse> _delete(HostRequest request) async {
    final principal = request.principal;
    if (principal == null) return _unauth();
    final assetId = request.pathParams['assetId'] ?? '';
    final result = await _service.delete(principal.accountId, assetId);
    return HostResponse.fromResult(result, (_) => const {'ok': true});
  }

  Future<HostResponse> _visibility(HostRequest request) async {
    final principal = request.principal;
    if (principal == null) return _unauth();
    final assetId = request.pathParams['assetId'] ?? '';
    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>>) return HostResponse.failure(body.failure);
    final json = body.value;
    if (json.keys.toSet().difference(const {'visibility'}).isNotEmpty) return _bad();
    final raw = json['visibility'];
    final visibility = raw is String ? VrmVisibility.tryParse(raw) : null;
    if (visibility == null) return _bad();
    final result = await _service.setVisibility(principal.accountId, assetId, visibility);
    return HostResponse.fromResult(result, (_) => const {'ok': true});
  }

  Future<HostResponse> _download(HostRequest request) async {
    final principal = request.principal;
    if (principal == null) return _unauth();
    final assetId = request.pathParams['assetId'] ?? '';
    final ownerId = request.query['owner'] ?? '';
    if (ownerId.isEmpty) return _bad();
    final result = await _service.download(
      viewerId: principal.accountId,
      ownerId: ownerId,
      assetId: assetId,
    );
    if (result.isErr) {
      final failure = result.failureOrNull!;
      // 非好友/拉黑/不存在统一 404，不泄露存在性。
      if (failure.code == FailureCode.notFound) return _notFound();
      return HostResponse.failure(failure);
    }
    final bytes = result.valueOrNull;
    if (bytes == null) return _notFound();
    return HostResponse.ok({
      'assetId': assetId,
      'ownerId': ownerId,
      'sizeBytes': bytes.length,
      'dataBase64': base64Encode(bytes),
    });
  }

  /// GET `/world/vrm/assets/{assetId}/chunks/{index}?owner=`：只读该区间（≤512KiB）
  /// 的二进制响应；鉴权与整份下载一致（未完成草稿/非好友/拉黑/私有/不存在 404）。
  Future<HostResponse> _downloadChunk(HostRequest request) async {
    final principal = request.principal;
    if (principal == null) return _unauth();
    final assetId = request.pathParams['assetId'] ?? '';
    final index = int.tryParse(request.pathParams['index'] ?? '');
    if (index == null || index < 0) return _bad();
    final ownerId = request.query['owner'] ?? '';
    if (ownerId.isEmpty) return _bad();
    final result = await _service.downloadChunk(
      transfer: request.query['transfer'],
      cancel: request.query['cancel'] == '1',
      viewerId: principal.accountId,
      ownerId: ownerId,
      assetId: assetId,
      index: index,
    );
    if (result.isErr) {
      final failure = result.failureOrNull!;
      // 非好友/拉黑/草稿/不存在统一 404，不泄露存在性。
      if (failure.code == FailureCode.notFound) return _notFound();
      return HostResponse.failure(failure);
    }
    final chunk = result.value;
    return HostResponse(
      200,
      bytes: Uint8List.fromList(chunk.bytes),
      headers: {
        'content-type': 'application/octet-stream',
        'cache-control': 'no-store',
        'x-content-type-options': 'nosniff',
        'x-vrm-asset-id': assetId,
        'x-vrm-owner-id': ownerId,
        'x-vrm-index': '${chunk.index}',
        'x-vrm-offset': '${chunk.offset}',
        'x-vrm-size': '${chunk.totalBytes}',
        'x-vrm-chunk-count': '${chunk.chunkCount}',
        'x-vrm-chunk-sha256': sha256.convert(chunk.bytes).toString(),
        'x-vrm-sha256': chunk.meta.sha256,
      },
    );
  }
}

/// 模块未接社交策略时的兜底：一律无好友（fail-closed），下载仅本人可见。
class _NoopPolicy implements VisitAccessPolicy {
  @override
  Future<bool> areFriends(String visitorId, String hostOwnerId) async => false;
  @override
  Future<bool> isBlocked(String visitorId, String hostOwnerId) async => false;
  @override
  Future<bool> isHostPresent(String hostOwnerId) async => true;
  @override
  Future<bool> aiReceivesWhileAbsent(String hostOwnerId) async => true;
  @override
  Future<bool> canSeeResident(String viewerId, String residentId) async => false;
}
