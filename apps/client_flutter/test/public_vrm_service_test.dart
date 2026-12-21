import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';

import 'package:client_flutter/features/world/public_vrm_api.dart';
import 'package:client_flutter/features/world/public_vrm_service.dart';

class FakePublicHost implements PublicVrmHostApi {
  void Function()? onPublished;
  final Map<String, List<List<int>>> chunks = <String, List<List<int>>>{};
  final Map<String, VrmPublicAsset> completed = <String, VrmPublicAsset>{};
  final Map<String, String?> names = <String, String?>{};
  final Set<String> deleted = <String>{};
  final Map<String, VrmAssetVisibility> visibility = <String, VrmAssetVisibility>{};
  final List<Map<String, Object?>> registered = <Map<String, Object?>>[];
  final Map<String, Uint8List> downloads = <String, Uint8List>{};

  @override
  Future<void> createAsset({required String assetId, String? displayName}) async {
    if (!VrmPublicLimits.validAssetId(assetId)) throw ArgumentError('bad assetId');
    names[assetId] = displayName;
  }

  @override
  Future<void> uploadChunk({required String assetId, required int index, required List<int> bytes}) async {
    chunks.putIfAbsent(assetId, () => <List<int>>[]).add(bytes);
  }

  @override
  Future<VrmPublicAsset> completeAsset({required String assetId, required String sha256, required int sizeBytes}) async {
    final asset = VrmPublicAsset(
      assetId: assetId,
      ownerId: 'owner-1',
      sha256: sha256,
      sizeBytes: sizeBytes,
      visibility: visibility[assetId] ?? VrmAssetVisibility.friends,
      createdAt: DateTime.utc(2026, 12, 11),
      updatedAt: DateTime.utc(2026, 12, 11),
      displayName: names[assetId],
    );
    completed[assetId] = asset;
    onPublished?.call();
    return asset;
  }

  @override
  Future<List<VrmPublicAsset>> ownAssets() async => completed.values.toList();

  @override
  Future<void> deleteAsset(String assetId) async => deleted.add(assetId);

  @override
  Future<void> setVisibility(String assetId, VrmAssetVisibility next) async {
    visibility[assetId] = next;
  }

  @override
  Future<void> registerAvatar({required String kind, required String modelId}) async {
    registered.add(<String, Object?>{'kind': kind, 'modelId': modelId});
  }

  @override
  Future<Uint8List?> downloadAsset({required PublicVrmRef ref}) async => downloads[ref.assetId];

  /// 默认模拟旧宿主（没有分块路由）；[serveChunks] 为真时按新分块协议返回。
  bool serveChunks = false;
  int chunkRequests = 0;
  VrmDownloadFailure? outage;

  @override
  Future<VrmDownloadChunk> downloadChunk({
    required PublicVrmRef ref,
    required int index,
    VrmDownloadCancellation? cancellation,
  }) async {
    chunkRequests += 1;
    if (outage != null) throw VrmDownloadException(outage!);
    final bytes = serveChunks ? downloads[ref.assetId] : null;
    if (bytes == null) throw const VrmDownloadException(VrmDownloadFailure.notFound);
    final offset = index * VrmPublicLimits.chunkBytes;
    final end = (offset + VrmPublicLimits.chunkBytes).clamp(0, bytes.length);
    final chunk = bytes.sublist(offset, end);
    return VrmDownloadChunk(
      offset: offset,
      bytes: chunk,
      totalBytes: bytes.length,
      chunkSha256: vrmSha256Hex(chunk),
      assetSha256: ref.sha256,
    );
  }
}

PublicVrmService serviceWith(FakePublicHost host, Directory temp) => PublicVrmService(
      accountId: 'owner-1',
      api: host,
      cacheDir: Directory.fromUri(temp.uri.resolve('vrm-cache')),
    );

void main() {
  test('committed receipt wins cancellation during response delivery', () async {
    final token = VrmUploadCancellation();
    final host = FakePublicHost()..onPublished = token.cancel;
    final temp = await Directory.systemTemp.createTemp('receipt-race');
    addTearDown(() => temp.delete(recursive: true));
    final data = Uint8List.fromList([1, 2, 3]);
    final result = await serviceWith(host, temp).upload(
      bytes: data, assetId: vrmSha256Hex(data), cancellation: token,
    );
    expect(host.completed[result.assetId], result);
    expect(host.deleted, isEmpty);
  });

  test('upload splits into chunks and returns a sha256-addressed asset', () async {
    final host = FakePublicHost();
    final temp = await Directory.systemTemp.createTemp('vrm-e8-test');
    addTearDown(() => temp.delete(recursive: true));
    final service = serviceWith(host, temp);
    final bytes = Uint8List.fromList(List<int>.generate(VrmPublicLimits.chunkBytes * 2 + 11, (i) => i & 0xff));
    final progress = <VrmUploadProgress>[];
    final asset = await service.upload(bytes: bytes, assetId: vrmSha256Hex(bytes), displayName: 'a.vrm', onProgress: progress.add);
    expect(host.chunks[vrmSha256Hex(bytes)]!.length, 3);
    expect(asset.sha256, vrmSha256Hex(bytes));
    expect(asset.modelId, vrmSha256Hex(bytes));
    expect(progress.last.phase, VrmUploadPhase.done);
    expect(progress.last.fraction, 1.0);
  });

  test('selectPublic writes back reference and persists account-level selection', () async {
    final host = FakePublicHost();
    final temp = await Directory.systemTemp.createTemp('vrm-e8-select');
    addTearDown(() => temp.delete(recursive: true));
    final service = serviceWith(host, temp);
    final bytes = Uint8List.fromList([1, 2, 3, 4]);
    final asset = await service.upload(bytes: bytes, assetId: vrmSha256Hex(bytes));
    final selection = await service.selectPublic(asset);
    expect(selection.enabled, isTrue);
    expect(selection.ref.sha256, asset.sha256);
    expect(host.registered.single['kind'], 'vrm');
    expect(host.registered.single['modelId'], asset.sha256);
    expect((await service.selection())!.ref.modelId, asset.sha256);
    expect(host.visibility[asset.assetId], VrmAssetVisibility.friends);
  });

  test('selectPublic refuses another account asset', () async {
    final host = FakePublicHost();
    final temp = await Directory.systemTemp.createTemp('vrm-e8-other');
    addTearDown(() => temp.delete(recursive: true));
    final service = serviceWith(host, temp);
    final asset = VrmPublicAsset(
      assetId: 'other',
      ownerId: 'not-owner',
      sha256: vrmSha256Hex([1, 2, 3]),
      sizeBytes: 3,
      visibility: VrmAssetVisibility.private,
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
    );
    await expectLater(service.selectPublic(asset), throwsFormatException);
  });

  test('visibility=private disables the public selection', () async {
    final host = FakePublicHost();
    final temp = await Directory.systemTemp.createTemp('vrm-e8-private');
    addTearDown(() => temp.delete(recursive: true));
    final service = serviceWith(host, temp);
    final bytes = Uint8List.fromList([9, 8, 7]);
    final asset = await service.upload(bytes: bytes, assetId: vrmSha256Hex(bytes));
    await service.selectPublic(asset);
    await service.setVisibility(asset, VrmAssetVisibility.private);
    expect((await service.selection())!.enabled, isFalse);
  });

  test('delete removes host asset and purges its cache and selection', () async {
    final host = FakePublicHost();
    final temp = await Directory.systemTemp.createTemp('vrm-e8-delete');
    addTearDown(() => temp.delete(recursive: true));
    final service = serviceWith(host, temp);
    final bytes = Uint8List.fromList([5, 6, 7, 8]);
    final asset = await service.upload(bytes: bytes, assetId: vrmSha256Hex(bytes));
    await service.selectPublic(asset);
    await service.deleteAsset(asset);
    expect(host.deleted, contains(asset.assetId));
    expect((await service.selection())!.enabled, isFalse);
    final resolution = await service.resolveFriend(PublicVrmRef(
      ownerId: asset.ownerId,
      assetId: asset.assetId,
      sha256: asset.sha256,
      sizeBytes: asset.sizeBytes,
    ));
    expect(resolution.kind, PublicVrmResolutionKind.fallbackDefault);
  });

  test('resolveFriend downloads then caches; a blocked owner is never requested and its cache is purged', () async {
    final host = FakePublicHost();
    final temp = await Directory.systemTemp.createTemp('vrm-e8-friend');
    addTearDown(() => temp.delete(recursive: true));
    final service = serviceWith(host, temp);
    final bytes = Uint8List.fromList([1, 3, 5]);
    host.downloads['friend-asset'] = bytes;
    final ref = PublicVrmRef(ownerId: 'friend-1', assetId: 'friend-asset', sha256: vrmSha256Hex(bytes), sizeBytes: bytes.length);
    final first = await service.resolveFriend(ref);
    expect(first.kind, PublicVrmResolutionKind.downloaded);
    final second = await service.resolveFriend(ref);
    expect(second.kind, PublicVrmResolutionKind.cached);
    expect(await service.blockOwner('friend-1'), 1);
    final third = await service.resolveFriend(ref);
    expect(third.kind, PublicVrmResolutionKind.blocked);
  });

  test('offline revalidation keeps bytes hidden until reauthorized and block survives stale lists', () async {
    final host = FakePublicHost()..serveChunks = true;
    final temp = await Directory.systemTemp.createTemp('vrm-outage');
    addTearDown(() => temp.delete(recursive: true));
    final service = serviceWith(host, temp);
    final bytes = Uint8List.fromList([2, 3]);
    host.downloads['asset'] = bytes;
    final ref = PublicVrmRef(ownerId: 'friend', assetId: 'asset', sha256: vrmSha256Hex(bytes), sizeBytes: 2);
    expect((await service.resolveFriend(ref)).ready, isTrue);
    for (final failure in [VrmDownloadFailure.network, VrmDownloadFailure.timeout, VrmDownloadFailure.unavailable]) {
      host.outage = failure;
      final result = await service.resolveFriend(ref);
      expect(result.ready, isFalse);
      expect(result.reason, failure.name);
    }
    host.outage = null;
    expect((await service.resolveFriend(ref)).kind, PublicVrmResolutionKind.cached);
    expect(await service.blockOwner('friend'), 1);
    await service.revokeFriend('friend');
    await service.reconcileFriends(['friend']);
    expect((await service.resolveFriend(ref)).kind, PublicVrmResolutionKind.blocked);
    await service.restoreFriend('friend');
    expect((await service.resolveFriend(ref)).kind, PublicVrmResolutionKind.downloaded);
  });

  test('resolveFriend streams chunks into the file cache, then serves a verified cache hit', () async {
    final host = FakePublicHost()..serveChunks = true;
    final temp = await Directory.systemTemp.createTemp('vrm-e8-stream');
    addTearDown(() => temp.delete(recursive: true));
    final service = serviceWith(host, temp);
    final bytes = Uint8List.fromList(List<int>.generate(VrmPublicLimits.chunkBytes + 9, (i) => (i * 13) & 0xff));
    host.downloads['friend-asset'] = bytes;
    final ref = PublicVrmRef(ownerId: 'friend-1', assetId: 'friend-asset', sha256: vrmSha256Hex(bytes), sizeBytes: bytes.length);
    final progress = <VrmDownloadProgress>[];
    final first = await service.resolveFriend(ref, onProgress: progress.add);
    expect(first.kind, PublicVrmResolutionKind.downloaded, reason: first.reason);
    expect(host.chunkRequests, 2);
    expect(progress.map((item) => item.chunkIndex), [1, 2]);
    expect(progress.last.fraction, 1.0);
    final cache = Directory.fromUri(temp.uri.resolve('vrm-cache'));
    final entries = (await cache.list().toList()).map((entity) => entity.uri.pathSegments.last).toList()..sort();
    expect(entries, ['${ref.modelId}.glb', 'index.json']);
    expect((await File.fromUri(cache.uri.resolve('${ref.modelId}.glb')).readAsBytes()), bytes);

    // Re-entry checks permission with one chunk, then verifies local bytes.
    final second = await service.resolveFriend(ref);
    expect(second.kind, PublicVrmResolutionKind.cached);
    expect(host.chunkRequests, 3);
    expect(await service.reconcileFriends([]), 1);
    expect((await service.resolveFriend(ref)).ready, isFalse);
    await service.reconcileFriends(['friend-1']);
    expect((await service.resolveFriend(ref)).ready, isTrue);
    host.downloads.clear();
    expect(await serviceWith(host, temp).reconcileFriends(['friend-1']), 1);
    expect((await serviceWith(host, temp).resolveFriend(ref)).ready, isFalse);
    expect(await File.fromUri(cache.uri.resolve('${ref.modelId}.glb')).exists(), isFalse);
  });
}
