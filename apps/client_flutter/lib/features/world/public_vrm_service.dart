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
class PublicVrmService {
  PublicVrmService({
    required this.accountId,
    required this.api,
    required Directory cacheDir,
    PublicVrmSelectionStore? selectionStore,
    PublicVrmCache? cache,
  }) : _selectionStore = selectionStore ?? JsonPublicVrmSelectionStore(File.fromUri(cacheDir.uri.resolve('selection.json'))),
        _cache = cache ?? PublicVrmCache(store: FileVrmPublicCacheStore(cacheDir));

  final String accountId;
  final PublicVrmHostApi api;
  final PublicVrmSelectionStore _selectionStore;
  final PublicVrmCache _cache;

  final Set<String> _blockedOwners = <String>{};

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
    final asset = await uploader.upload(
      bytes: bytes,
      assetId: assetId,
      displayName: displayName,
      cancellation: cancellation,
      onProgress: onProgress,
    );
    return asset;
  }

  Future<void> setVisibility(VrmPublicAsset asset, VrmAssetVisibility visibility) async {
    await api.setVisibility(asset.assetId, visibility);
    final selection = await _selectionStore.read();
    if (selection != null && selection.ref.assetId == asset.assetId && visibility == VrmAssetVisibility.private) {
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
  }) async {
    final resolver = PublicVrmResolver(
      cache: _cache,
      downloader: api,
      chunkDownloader: api,
      blacklistedOwners: _blockedOwners,
    );
    return resolver.resolve(ref, cancellation: cancellation, onProgress: onProgress);
  }

  /// A blocked owner is never requested again, and its cached references are purged.
  Future<int> blockOwner(String ownerId) async {
    _blockedOwners.add(ownerId);
    return _cache.removeOwner(ownerId);
  }
}
