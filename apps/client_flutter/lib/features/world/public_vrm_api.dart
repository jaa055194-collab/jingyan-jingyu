import 'dart:typed_data';

import 'package:jingyu_client_kit/jingyu_client_kit.dart';

import '../../net/world_api.dart';

/// Narrow host surface used by [PublicVrmService]: upload/download plus the
/// reference registry and per-owner asset management. [WorldApi] implements it
/// through [WorldPublicVrmApi]; tests can supply an in-memory fake.
abstract interface class PublicVrmHostApi implements VrmAssetUploadApi, VrmDownloadApi, VrmChunkDownloadApi {
  Future<List<VrmPublicAsset>> ownAssets();
  Future<void> deleteAsset(String assetId);
  Future<void> setVisibility(String assetId, VrmAssetVisibility visibility);
  Future<void> registerAvatar({required String kind, required String modelId});
}

/// Binds the kit's upload/download contracts to [WorldApi].
class WorldPublicVrmApi implements PublicVrmHostApi, VrmAssetAbortApi {
  @override
  Future<void> abortAsset(String assetId) => world.abortPublicVrmDraft(assetId);

  WorldPublicVrmApi(this.world);

  final WorldApi world;
  final _transfers = Expando<String>();
  static int _nextTransfer = 0;

  void beginTransfer(VrmDownloadCancellation token) {
    _transfers[token] = '${DateTime.now().microsecondsSinceEpoch}-${_nextTransfer++}';
  }

  Future<void> release(PublicVrmRef ref, VrmDownloadCancellation token) async {
    final transfer = _transfers[token];
    if (transfer == null) return;
    _transfers[token] = null;
    try {
      await world.downloadPublicVrmChunk(ownerId: ref.ownerId, assetId: ref.assetId,
          index: 0, transfer: transfer, cancel: true);
    } catch (_) {
      // A closed transfer returns conflict. Lost requests expire at the host.
    }
  }

  @override
  Future<void> createAsset({required String assetId, String? displayName}) async {
    // Host create only acknowledges the draft row; nothing to return to the
    // uploader (completed meta comes from completeAsset).
    await world.createPublicVrmAsset(assetId: assetId, displayName: displayName);
  }

  @override
  Future<void> uploadChunk({required String assetId, required int index, required List<int> bytes}) =>
      world.uploadPublicVrmChunk(assetId: assetId, index: index, bytes: bytes);

  @override
  Future<VrmPublicAsset> completeAsset({required String assetId, required String sha256, required int sizeBytes}) =>
      world.completePublicVrmAsset(assetId: assetId, sha256: sha256, sizeBytes: sizeBytes);

  @override
  Future<List<VrmPublicAsset>> ownAssets() => world.publicVrmAssets();

  @override
  Future<void> deleteAsset(String assetId) => world.deletePublicVrmAsset(assetId);

  @override
  Future<void> setVisibility(String assetId, VrmAssetVisibility visibility) =>
      world.setPublicVrmVisibility(assetId, visibility);

  @override
  Future<void> registerAvatar({required String kind, required String modelId}) =>
      world.createAvatar(kind: kind, modelId: modelId);

  @override
  Future<Uint8List?> downloadAsset({required PublicVrmRef ref}) =>
      world.downloadPublicVrm(ownerId: ref.ownerId, assetId: ref.assetId);

  @override
  Future<VrmDownloadChunk> downloadChunk({
    required PublicVrmRef ref,
    required int index,
    VrmDownloadCancellation? cancellation,
  }) =>
      world.downloadPublicVrmChunk(
        transfer: cancellation == null ? null : _transfers[cancellation],
        ownerId: ref.ownerId,
        assetId: ref.assetId,
        index: index,
        cancellation: cancellation,
      );
}
