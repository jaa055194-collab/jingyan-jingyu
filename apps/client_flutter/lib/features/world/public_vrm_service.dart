import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:jingyu_client_kit/jingyu_client_kit.dart';

import 'public_vrm_api.dart';
import 'public_vrm_store.dart';

/// v2.1 E8 client service: public-avatar selection (account-level), chunked
/// upload with progress/retry/cancel, and content-addressed friend resolution.
///
/// The selection is a reference only — host `world/avatars` receives
/// `{kind:'vrm', modelId: <sha256>}`; the bytes travel through the dedicated
/// asset routes, never the chat attachment channel.
///
/// R3/W7 撤权：好友开关关闭、解除好友或拉黑时调用 [revokeFriend]/[blockOwner]，
/// 立即中止该拥有者的在途分块读取、丢弃迟到回包、清理受控缓存并持久化撤权表；
/// 重启、换号、断线重连都不能绕过授权（宿主每块仍复核权限，重连后用
/// [reconcileFriends] 按最新好友名单对账）。撤权后解析回退默认形象。
class PublicVrmService {
  PublicVrmService({
    required this.accountId,
    required this.api,
    required Directory cacheDir,
    PublicVrmSelectionStore? selectionStore,
    PublicVrmCache? cache,
  }) : _cacheDir = cacheDir,
       _selectionStore =
           selectionStore ??
           JsonPublicVrmSelectionStore(
             File.fromUri(cacheDir.uri.resolve('selection.json')),
           ),
       _cache =
           cache ?? PublicVrmCache(store: FileVrmPublicCacheStore(cacheDir));

  final String accountId;
  final PublicVrmHostApi api;
  final Directory _cacheDir;
  String roomPath(String digest) =>
      File.fromUri(_cacheDir.uri.resolve('$digest.glb')).path;
  final PublicVrmSelectionStore _selectionStore;
  final PublicVrmCache _cache;

  final Set<String> _blockedOwners = <String>{};
  final Set<String> _revokedOwners = <String>{};
  final Map<String, int> _authorizationGenerations = <String, int>{};

  /// Monotonic per-owner authorization epoch observed by room consumers.
  /// A new epoch is the only same-reference signal that may clear an explicit
  /// refusal or replenish a transient-failure budget without a reconnect.
  int authorizationGeneration(String ownerId) =>
      _authorizationGenerations[ownerId] ?? 0;

  void _advanceAuthorization(String ownerId) {
    _authorizationGenerations[ownerId] = authorizationGeneration(ownerId) + 1;
  }

  /// 正在进行的解析：撤权时按拥有者取消，迟到结果不再落盘。
  final Map<String, Set<VrmDownloadCancellation>> _activeDownloads =
      <String, Set<VrmDownloadCancellation>>{};
  Future<void>? _initializing;

  /// A digest is shared content, not owner-exclusive storage. Resolve and purge
  /// for the same digest are serialized so a late owner removal cannot delete a
  /// file which another owner has just resolved or started referencing.
  final Map<String, Future<void>> _modelOperations = <String, Future<void>>{};

  Future<T> _serializeModel<T>(String modelId, Future<T> Function() operation) {
    final previous = _modelOperations[modelId] ?? Future<void>.value();
    final gate = Completer<void>();
    final queued = previous.catchError((_) {}).then((_) async {
      try {
        return await operation();
      } finally {
        gate.complete();
      }
    });
    _modelOperations[modelId] = gate.future;
    return queued.whenComplete(() {
      if (identical(_modelOperations[modelId], gate.future)) {
        _modelOperations.remove(modelId);
      }
    });
  }

  File _revocationsFile() =>
      File.fromUri(_cacheDir.uri.resolve('revocations.json'));

  Future<void> _ensureState() => _initializing ??= _loadState();

  Future<void> _loadState() async {
    final file = _revocationsFile();
    if (!await file.exists()) return;
    try {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return;
      final storedAccount = decoded['accountId'];
      if (storedAccount is! String) return;
      if (storedAccount != accountId) {
        // 换号：旧账号的受控缓存与撤权表都不能沿用，清空后按新账号重建。
        await _cache.removeAll();
        _blockedOwners.clear();
        _revokedOwners.clear();
        await _persistRevocations();
        return;
      }
      final revoked = decoded['revoked'];
      if (revoked is Map) {
        for (final entry in revoked.entries) {
          final owner = entry.key;
          if (owner is! String || owner.isEmpty) continue;
          if (entry.value == true) {
            _blockedOwners.add(owner);
          } else {
            _revokedOwners.add(owner);
          }
        }
      }
    } on FormatException {
      // 撤权表损坏：保守处理，清空受控缓存，等待重新向宿主确认权限。
      await _cache.removeAll();
    } on IOException {
      // 读取失败不阻断；宿主仍对每块下载复核权限。
    }
  }

  Future<void> _persistRevocations() async {
    await _cacheDir.create(recursive: true);
    final revoked = <String, bool>{
      for (final owner in _revokedOwners) owner: false,
      for (final owner in _blockedOwners) owner: true,
    };
    await _revocationsFile().writeAsString(
      jsonEncode({'accountId': accountId, 'revoked': revoked}),
      flush: true,
    );
  }

  PublicVrmResolution _deniedResolution(PublicVrmRef ref) {
    if (_blockedOwners.contains(ref.ownerId)) {
      return PublicVrmResolution(
        kind: PublicVrmResolutionKind.blocked,
        ref: ref,
        reason: 'blocked',
      );
    }
    return PublicVrmResolution(
      kind: PublicVrmResolutionKind.fallbackDefault,
      ref: ref,
      reason: 'revoked',
    );
  }

  Future<List<VrmPublicAsset>> ownAssets() => api.ownAssets();

  Future<PublicVrmSelection?> selection() => _selectionStore.read();

  Future<VrmPublicAsset> upload({
    required Uint8List bytes,
    required String assetId,
    String? displayName,
    VrmUploadCancellation? cancellation,
    void Function(VrmUploadProgress progress)? onProgress,
  }) async {
    final uploader = VrmAssetUploader(api: api, maxAttempts: 3);
    try {
      return await uploader.upload(
        bytes: bytes,
        assetId: assetId,
        displayName: displayName,
        cancellation: cancellation,
        onProgress: onProgress,
      );
    } on VrmUploadException catch (error) {
      // 宿主按所有者串行处理完成与取消，只回收尚未发布的草稿。
      if (error.failure == VrmUploadFailure.cancelled) {
        final Object abort = api;
        if (abort is VrmAssetAbortApi) {
          try {
            await abort.abortAsset(assetId);
          } catch (_) {
            // 中止失败不覆盖取消语义；宿主启动回收会清理过期残片。
          }
        }
      }
      rethrow;
    }
  }

  Future<void> setVisibility(
    VrmPublicAsset asset,
    VrmAssetVisibility visibility,
  ) async {
    await api.setVisibility(asset.assetId, visibility);
    final selection = await _selectionStore.read();
    if (selection != null &&
        selection.ref.assetId == asset.assetId &&
        visibility == VrmAssetVisibility.private) {
      await _selectionStore.write(selection.copyWith(enabled: false));
    }
  }

  /// Makes an uploaded asset the account-level public VRM: visibility=friends,
  /// then writes the reference back to the host and persists it locally.
  Future<PublicVrmSelection> selectPublic(VrmPublicAsset asset) async {
    validatePublicVrmSelection(asset: asset, accountId: accountId);
    await api.setVisibility(asset.assetId, VrmAssetVisibility.friends);
    await api.registerAvatar(kind: 'vrm', modelId: asset.modelId);
    final selection = PublicVrmSelection(
      ref: PublicVrmRef(
        ownerId: asset.ownerId,
        assetId: asset.assetId,
        sha256: asset.sha256,
        sizeBytes: asset.sizeBytes,
      ),
      enabled: true,
      updatedAt: DateTime.now().toUtc(),
    );
    await _selectionStore.write(selection);
    return selection;
  }

  Future<void> clearPublic() async {
    final selection = await _selectionStore.read();
    if (selection == null) return;
    await _selectionStore.write(selection.copyWith(enabled: false));
  }

  Future<void> deleteAsset(VrmPublicAsset asset) async {
    await api.deleteAsset(asset.assetId);
    await _cache.removeAsset(asset.assetId);
    final selection = await _selectionStore.read();
    if (selection != null && selection.ref.assetId == asset.assetId) {
      await _selectionStore.write(selection.copyWith(enabled: false));
    }
  }

  /// Friend-side resolution: cached (streamed sha256 re-check) → chunked binary
  /// download into a temp cache file (per-chunk + whole-model sha256/size checks,
  /// progress, idle timeout, cancellation) → atomic placement; small models on
  /// old hosts fall back to the legacy JSON body; failures fall back to the
  /// bundled default VRM.
  Future<PublicVrmResolution> resolveFriend(
    PublicVrmRef ref, {
    VrmDownloadCancellation? cancellation,
    void Function(VrmDownloadProgress progress)? onProgress,
  }) =>
      // The resolver touches the file-backed cache (real disk I/O). Running it
      // in the root zone lets widget tests that drive it from fake async still
      // complete the I/O instead of hanging on never-completing file futures.
      Zone.root.run(
        () => _serializeModel(
          ref.modelId,
          () => _resolveFriend(
            ref,
            cancellation: cancellation,
            onProgress: onProgress,
          ),
        ),
      );

  Future<PublicVrmResolution> _resolveFriend(
    PublicVrmRef ref, {
    VrmDownloadCancellation? cancellation,
    void Function(VrmDownloadProgress progress)? onProgress,
  }) async {
    await _ensureState();
    if (_blockedOwners.contains(ref.ownerId) ||
        _revokedOwners.contains(ref.ownerId)) {
      await _cache.removeOwner(ref.ownerId);
      return _deniedResolution(ref);
    }
    final linked = VrmDownloadCancellation();
    void linkCancel() => linked.cancel();
    cancellation?.addAbortListener(linkCancel);
    final active = _activeDownloads.putIfAbsent(
      ref.ownerId,
      () => <VrmDownloadCancellation>{},
    );
    active.add(linked);
    final host = api;
    var completed = false;
    try {
      // A digest verifies bytes, not current permission. Probe the same
      // authenticated route on re-entry, including after a process restart.
      await _cache.load();
      if (_cache.entry(ref.modelId) != null) {
        var authorized = false;
        try {
          final first = await api.downloadChunk(
            ref: ref,
            index: 0,
            cancellation: linked,
          );
          authorized =
              first.assetSha256 == ref.sha256 &&
              first.totalBytes == ref.sizeBytes;
        } on VrmDownloadException catch (error) {
          if (linked.isCancelled ||
              error.failure == VrmDownloadFailure.cancelled) {
            return PublicVrmResolution(
              kind: PublicVrmResolutionKind.fallbackDefault,
              ref: ref,
              reason: 'cancelled',
            );
          }
          if (const {
            VrmDownloadFailure.network,
            VrmDownloadFailure.timeout,
            VrmDownloadFailure.unavailable,
          }.contains(error.failure)) {
            return PublicVrmResolution(
              kind: PublicVrmResolutionKind.fallbackDefault,
              ref: ref,
              reason: error.failure.name,
            );
          }
          if (error.failure == VrmDownloadFailure.notFound &&
              ref.sizeBytes <= VrmPublicLimits.legacyJsonDownloadMaxBytes &&
              !linked.isCancelled) {
            final bytes = await api.downloadAsset(ref: ref);
            authorized = bytes != null && vrmSha256Hex(bytes) == ref.sha256;
          }
        }
        if (!authorized || linked.isCancelled) {
          await _cache.remove(ref.modelId);
          return _deniedResolution(ref);
        }
      }
      final resolver = PublicVrmResolver(
        cache: _cache,
        downloader: api,
        chunkDownloader: api,
        blacklistedOwners: _blockedOwners,
        isRevoked: (ownerId) =>
            _blockedOwners.contains(ownerId) ||
            _revokedOwners.contains(ownerId),
      );
      if (host is WorldPublicVrmApi &&
          _cache.entry(ref.modelId) == null &&
          ref.sizeBytes > VrmPublicLimits.chunkBytes) {
        host.beginTransfer(linked);
      }
      final result = await resolver.resolve(
        ref,
        cancellation: linked,
        onProgress: onProgress,
      );
      // 撤权与完成的竞态：撤权后不得留下可命中的模型或返回 ready 结果。
      if ((linked.isCancelled ||
              _blockedOwners.contains(ref.ownerId) ||
              _revokedOwners.contains(ref.ownerId)) &&
          result.ready) {
        await _cache.removeOwner(ref.ownerId);
        return _deniedResolution(ref);
      }
      if (_blockedOwners.contains(ref.ownerId) &&
          result.kind != PublicVrmResolutionKind.blocked) {
        return _deniedResolution(ref);
      }
      completed = result.ready;
      return result;
    } finally {
      if (!completed && host is WorldPublicVrmApi) {
        await host.release(ref, linked);
      }
      active.remove(linked);
      if (active.isEmpty) _activeDownloads.remove(ref.ownerId);
      cancellation?.removeAbortListener(linkCancel);
    }
  }

  /// 该 owner 当前是否被本地拉黑或撤权（解析会返回默认形象）。
  bool isDenied(String ownerId) =>
      _blockedOwners.contains(ownerId) || _revokedOwners.contains(ownerId);

  /// 该 owner 是否被本机拉黑。本机拉黑只能由本机解除，宿主的好友关系与
  /// 共享状态都不足以覆盖它。
  bool isLocallyBlocked(String ownerId) => _blockedOwners.contains(ownerId);

  /// 拉黑 owner：永不请求其模型，取消在途读取并清理受控缓存。
  /// [retain] 在执行每个摘要锁时重新判断；当前仍被其他房间居民引用的
  /// 共享摘要不得删除。resolveFriend 使用同一把摘要锁，避免检查与删除竞态。
  Future<int> purgeRoomOwner(
    String ownerId, {
    bool Function(String modelId)? retain,
  }) async {
    if (ownerId == accountId) return 0;
    for (final token
        in _activeDownloads[ownerId]?.toList() ??
            const <VrmDownloadCancellation>[]) {
      token.cancel();
    }
    await _cache.load();
    final candidates = <String>[
      for (final modelId in _cache.modelIds)
        if (_cache.entry(modelId)?.ownerId == ownerId) modelId,
    ];
    var purged = 0;
    for (final modelId in candidates) {
      purged += await _serializeModel(modelId, () async {
        await _cache.load();
        final entry = _cache.entry(modelId);
        if (entry == null ||
            entry.ownerId != ownerId ||
            (retain?.call(modelId) ?? false)) {
          return 0;
        }
        await _cache.remove(modelId);
        return 1;
      });
    }
    return purged;
  }

  Future<int> blockOwner(String ownerId) =>
      revokeFriend(ownerId, blocked: true);

  /// Removes only the block. Friendship/sharing remains revoked until a later
  /// [reconcileFriends] observes an effective friendship; unblocking by itself
  /// never permits a model request or restores cached bytes.
  Future<int> unblockOwner(String ownerId) async {
    await _ensureState();
    if (!_blockedOwners.remove(ownerId)) return 0;
    _revokedOwners.add(ownerId);
    _advanceAuthorization(ownerId);
    for (final token
        in _activeDownloads[ownerId]?.toList() ??
            const <VrmDownloadCancellation>[]) {
      token.cancel();
    }
    final purged = await _cache.removeOwner(ownerId);
    await _persistRevocations();
    return purged;
  }

  /// 好友开关关闭/解除好友：立即中止在途读取、丢弃迟到回包、清理受控缓存并
  /// 持久化撤权；解析会回退默认形象，直到 [restoreFriend] 重新授权。
  Future<int> revokeFriend(String ownerId, {bool blocked = false}) async {
    await _ensureState();
    if (blocked) {
      _blockedOwners.add(ownerId);
      _revokedOwners.remove(ownerId);
    } else {
      if (!_blockedOwners.contains(ownerId)) _revokedOwners.add(ownerId);
    }
    // Every explicit revocation is also an invalidation event. Advancing even
    // on a duplicate call prevents an already captured host grant from being
    // applied after the newer revocation.
    _advanceAuthorization(ownerId);
    final active = _activeDownloads[ownerId];
    if (active != null) {
      for (final token in active.toList()) {
        token.cancel();
      }
    }
    final purged = await _cache.removeOwner(ownerId);
    await _persistRevocations();
    return purged;
  }

  /// 重新授权好友：解除本地撤权标记，下一次解析重新向宿主取块并逐块鉴权。
  Future<void> restoreFriend(String ownerId) async {
    await _ensureState();
    _blockedOwners.remove(ownerId);
    _revokedOwners.remove(ownerId);
    // Also advances after a host-side refusal that was never entered in the
    // local revocation table: the caller is explicitly attesting a new grant.
    _advanceAuthorization(ownerId);
    await _persistRevocations();
  }

  /// 生产好友路由确认了与 [ownerId] 的有效好友关系：这是唯一可以清除「宿主
  /// 拒绝」但不属于本机操作的新授权依据。本机拉黑永不被宿主好友关系覆盖；
  /// 其余情况丢弃本地撤权标记并前进授权代次，室内下一次解析会用同一引用重新
  /// 经宿主逐块鉴权（字节仍由宿主按当前共享状态决定是否给出）。
  ///
  /// 返回清除掉的本地撤权标记数（0 表示本来就没有本地撤权，或本机拉黑）。
  Future<int> confirmHostGrant(
    String ownerId, {
    int? expectedAuthorizationGeneration,
  }) async {
    await _ensureState();
    if (_blockedOwners.contains(ownerId)) return 0;
    if (expectedAuthorizationGeneration != null &&
        authorizationGeneration(ownerId) != expectedAuthorizationGeneration) {
      // A revocation present when the poll started is legitimate to reauthorize.
      // Only a newer mutation invalidates the captured route response; every
      // explicit revoke (including a duplicate) advances this generation.
      return 0;
    }
    final wasRevoked = _revokedOwners.remove(ownerId);
    _advanceAuthorization(ownerId);
    for (final token
        in _activeDownloads[ownerId]?.toList() ??
            const <VrmDownloadCancellation>[]) {
      token.cancel();
    }
    await _persistRevocations();
    return wasRevoked ? 1 : 0;
  }

  /// 删除单个模型摘要的受控缓存（换版时定向清理旧引用，不取消该 owner 的
  /// 新在途读取，也不动同 owner 的其他缓存条目）。
  Future<void> forgetCachedModel(String modelId) =>
      _serializeModel(modelId, () async {
        await _cache.load();
        await _cache.remove(modelId);
      });

  /// 断线重连/好友列表刷新后对账：不在最新好友名单中的缓存拥有者立即撤权清理。
  Future<int> reconcileFriends(Iterable<String> friendOwnerIds) async {
    await _ensureState();
    final allowed = friendOwnerIds.toSet();
    for (final owner in _revokedOwners.intersection(allowed)) {
      // A production friend-list read is a trusted grant: it may clear a host
      // refusal and advance the epoch, but it never overrides a local block.
      await confirmHostGrant(owner);
    }
    await _cache.load();
    final cachedOwners = <String>{..._activeDownloads.keys};
    var purged = 0;
    for (final modelId in _cache.modelIds.toList()) {
      final entry = _cache.entry(modelId);
      if (entry == null || entry.ownerId == accountId) continue;
      cachedOwners.add(entry.ownerId);
      if (allowed.contains(entry.ownerId)) {
        final ref = PublicVrmRef(
          ownerId: entry.ownerId,
          assetId: entry.assetId,
          sha256: entry.modelId,
          sizeBytes: entry.sizeBytes,
        );
        final resolution = await resolveFriend(ref);
        if (!resolution.ready) purged++;
      }
    }
    for (final owner in cachedOwners) {
      if (owner == accountId || allowed.contains(owner)) continue;
      purged += await revokeFriend(owner);
    }
    return purged;
  }
}
