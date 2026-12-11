import 'dart:typed_data';

import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:test/test.dart';

Uint8List bytesOf(int length, {int seed = 7}) =>
    Uint8List.fromList(List<int>.generate(length, (index) => (index * 31 + seed) & 0xff));

class FakeUploadApi implements VrmAssetUploadApi {
  FakeUploadApi({this.failCreateTimes = 0, this.failChunkAt = const <int, int>{}, this.failCompleteTimes = 0});

  int failCreateTimes;
  final Map<int, int> failChunkAt; // chunk index -> remaining failures
  int failCompleteTimes;
  final List<int> created = <int>[];
  final List<int> chunks = <int>[];
  int completeCalls = 0;
  String? completeSha;
  int? completeSize;

  @override
  Future<void> createAsset({required String assetId, String? displayName}) async {
    created.add(1);
    if (failCreateTimes > 0) {
      failCreateTimes -= 1;
      throw StateError('network create');
    }
  }

  @override
  Future<void> uploadChunk({required String assetId, required int index, required List<int> bytes}) async {
    final remaining = failChunkAt[index] ?? 0;
    if (remaining > 0) {
      failChunkAt[index] = remaining - 1;
      throw StateError('network chunk');
    }
    chunks.add(index);
    expect(bytes.length, lessThanOrEqualTo(VrmPublicLimits.chunkBytes));
  }

  @override
  Future<VrmPublicAsset> completeAsset({required String assetId, required String sha256, required int sizeBytes}) async {
    completeCalls += 1;
    if (failCompleteTimes > 0) {
      failCompleteTimes -= 1;
      throw StateError('network complete');
    }
    completeSha = sha256;
    completeSize = sizeBytes;
    return VrmPublicAsset(
      assetId: assetId,
      ownerId: 'owner-1',
      sha256: sha256,
      sizeBytes: sizeBytes,
      visibility: VrmAssetVisibility.friends,
      createdAt: DateTime.utc(2026, 12, 11),
      updatedAt: DateTime.utc(2026, 12, 11),
    );
  }
}

class FakeDownloadApi implements VrmDownloadApi {
  FakeDownloadApi(this.responses);
  final Map<String, Uint8List?> responses;
  final List<String> requested = <String>[];

  @override
  Future<Uint8List?> downloadAsset({required PublicVrmRef ref}) async {
    requested.add(ref.assetId);
    return responses[ref.assetId];
  }
}

PublicVrmRef refFor(Uint8List bytes, {String ownerId = 'friend-1', String assetId = 'asset-1'}) =>
    PublicVrmRef(ownerId: ownerId, assetId: assetId, sha256: vrmSha256Hex(bytes), sizeBytes: bytes.length);

void main() {
  group('VrmPublicAsset / PublicVrmRef JSON', () {
    test('parses host meta and derives modelId from sha256', () {
      final sha = vrmSha256Hex(bytesOf(32));
      final asset = VrmPublicAsset.fromJson({
        'assetId': 'asset-1',
        'ownerId': 'owner-1',
        'sha256': sha,
        'sizeBytes': 32,
        'visibility': 'friends',
        'createdAt': '2026-12-11T00:00:00.000Z',
        'updatedAt': '2026-12-11T00:00:00.000Z',
        'displayName': '我的 VRM',
      });
      expect(asset.visibility, VrmAssetVisibility.friends);
      expect(asset.modelId, sha);
      expect(VrmPublicAsset.fromJson(asset.toJson()).assetId, 'asset-1');
    });

    test('rejects malformed assets and refs', () {
      expect(() => VrmPublicAsset.fromJson(null), throwsFormatException);
      expect(() => VrmPublicAsset.fromJson({'assetId': 'bad id'}), throwsFormatException);
      expect(() => PublicVrmRef.fromJson({'ownerId': 'o', 'assetId': 'a', 'sha256': 'x', 'sizeBytes': 1}), throwsFormatException);
    });

    test('selection JSON round-trip and validation', () {
      final bytes = bytesOf(16);
      final selection = PublicVrmSelection(
        ref: refFor(bytes),
        enabled: true,
        updatedAt: DateTime.utc(2026, 12, 11),
      );
      final parsed = PublicVrmSelection.fromJson(selection.toJson());
      expect(parsed.ref.sha256, selection.ref.sha256);
      expect(parsed.enabled, isTrue);
      final asset = VrmPublicAsset(
        assetId: 'a',
        ownerId: 'someone-else',
        sha256: vrmSha256Hex(bytes),
        sizeBytes: bytes.length,
        visibility: VrmAssetVisibility.friends,
        createdAt: DateTime.utc(2026),
        updatedAt: DateTime.utc(2026),
      );
      expect(() => validatePublicVrmSelection(asset: asset, accountId: 'me'), throwsFormatException);
      validatePublicVrmSelection(asset: asset, accountId: 'someone-else');
    });
  });

  group('VrmAssetUploader', () {
    test('validates size/asset id/display name up front', () async {
      final api = FakeUploadApi();
      final uploader = VrmAssetUploader(api: api, delay: (_) async {});
      await expectLater(
        uploader.upload(bytes: Uint8List(0), assetId: 'asset-1'),
        throwsA(predicate((error) => error is VrmUploadException && error.failure == VrmUploadFailure.fileTooLarge)),
      );
      await expectLater(
        uploader.upload(bytes: bytesOf(4), assetId: 'bad id'),
        throwsA(predicate((error) => error is VrmUploadException && error.failure == VrmUploadFailure.assetIdInvalid)),
      );
      await expectLater(
        uploader.upload(bytes: bytesOf(4), assetId: 'asset-1', displayName: 'x' * 200),
        throwsA(predicate((error) => error is VrmUploadException && error.failure == VrmUploadFailure.displayNameTooLong)),
      );
      expect(api.created, isEmpty);
    });

    test('chunks exactly at 512 KiB, reports progress and verifies the returned hash', () async {
      final bytes = bytesOf(VrmPublicLimits.chunkBytes * 2 + 5);
      final api = FakeUploadApi();
      final uploader = VrmAssetUploader(api: api, delay: (_) async {});
      final progress = <VrmUploadProgress>[];
      final asset = await uploader.upload(bytes: bytes, assetId: 'asset-1', onProgress: progress.add);
      expect(api.chunks, [0, 1, 2]);
      expect(api.completeSha, vrmSha256Hex(bytes));
      expect(api.completeSize, bytes.length);
      expect(asset.sha256, vrmSha256Hex(bytes));
      expect(progress.last.phase, VrmUploadPhase.done);
      expect(progress.last.fraction, 1.0);
      expect(progress.where((item) => item.phase == VrmUploadPhase.uploading).isNotEmpty, isTrue);
    });

    test('retries transient create/chunk/complete failures', () async {
      final bytes = bytesOf(VrmPublicLimits.chunkBytes + 1);
      final api = FakeUploadApi(
        failCreateTimes: 1,
        failChunkAt: <int, int>{1: 1},
        failCompleteTimes: 1,
      );
      final uploader = VrmAssetUploader(api: api, maxAttempts: 3, delay: (_) async {});
      final asset = await uploader.upload(bytes: bytes, assetId: 'asset-1');
      expect(api.created.length, 2);
      expect(api.chunks, [0, 1]);
      expect(api.completeCalls, 2);
      expect(asset.sizeBytes, bytes.length);
    });

    test('gives up after maxAttempts and classifies server errors', () async {
      final api = FakeUploadApi(failCreateTimes: 5);
      final uploader = VrmAssetUploader(api: api, maxAttempts: 2, delay: (_) async {});
      await expectLater(
        uploader.upload(bytes: bytesOf(8), assetId: 'asset-1'),
        throwsA(predicate((error) => error is VrmUploadException && error.failure != VrmUploadFailure.cancelled)),
      );
      expect(api.created.length, 2);
    });

    test('cancellation stops between chunks and rejects the flow', () async {
      final bytes = bytesOf(VrmPublicLimits.chunkBytes * 3);
      final api = FakeUploadApi();
      final cancellation = VrmUploadCancellation();
      final uploader = VrmAssetUploader(api: api, delay: (_) async {});
      var calls = 0;
      await expectLater(
        uploader.upload(
          bytes: bytes,
          assetId: 'asset-1',
          cancellation: cancellation,
          onProgress: (progress) {
            calls += 1;
            if (calls == 3) cancellation.cancel();
          },
        ),
        throwsA(predicate((error) => error is VrmUploadException && error.failure == VrmUploadFailure.cancelled)),
      );
      expect(api.chunks.length, lessThan(3));
    });

    test('rejects a host completion whose sha/size do not match the local file', () async {
      final bytes = bytesOf(64);
      final api = _MismatchedCompleteApi();
      final uploader = VrmAssetUploader(api: api, delay: (_) async {});
      await expectLater(
        uploader.upload(bytes: bytes, assetId: 'asset-1'),
        throwsA(predicate((error) => error is VrmUploadException && error.failure == VrmUploadFailure.shaMismatch)),
      );
    });
  });

  group('PublicVrmCache', () {
    test('stores only sha256-verified bytes and serves them back', () async {
      final cache = PublicVrmCache(store: InMemoryVrmPublicCacheStore());
      final bytes = bytesOf(1024);
      final ref = refFor(bytes);
      expect(await cache.put(ref: ref, bytes: bytes), isTrue);
      expect(await cache.get(ref.modelId), bytes);
      final tampered = Uint8List.fromList(bytes)..[0] ^= 0xff;
      final other = refFor(tampered, assetId: 'asset-2');
      expect(await cache.put(ref: other, bytes: bytes), isFalse);
      expect(await cache.put(ref: other, bytes: tampered), isTrue,
          reason: 'tampered ref sha256 matches the tampered bytes and is stored');
      expect(await cache.get(other.modelId), tampered);
    });

    test('LRU evicts least-recently-used entries when over capacity', () async {
      var now = 0;
      final cache = PublicVrmCache(
        store: InMemoryVrmPublicCacheStore(),
        maxBytes: 200,
        now: () => DateTime.utc(2026, 1, 1).add(Duration(seconds: now++)),
      );
      final first = bytesOf(80, seed: 1);
      final second = bytesOf(80, seed: 2);
      final third = bytesOf(80, seed: 3);
      await cache.put(ref: refFor(first, assetId: 'a'), bytes: first);
      await cache.put(ref: refFor(second, assetId: 'b'), bytes: second);
      await cache.get(refFor(first).modelId); // touch first
      await cache.put(ref: refFor(third, assetId: 'c'), bytes: third);
      expect(cache.totalBytes, lessThanOrEqualTo(200));
      expect(await cache.get(refFor(second).modelId), isNull, reason: 'second should be evicted');
      expect(await cache.get(refFor(first).modelId), first);
      expect(await cache.get(refFor(third).modelId), third);
    });

    test('removeOwner / removeAsset purge references after block or delete', () async {
      final cache = PublicVrmCache(store: InMemoryVrmPublicCacheStore());
      final one = bytesOf(10, seed: 1);
      final two = bytesOf(10, seed: 2);
      await cache.put(ref: refFor(one, ownerId: 'friend-1', assetId: 'a1'), bytes: one);
      await cache.put(ref: refFor(two, ownerId: 'friend-2', assetId: 'a2'), bytes: two);
      expect(await cache.removeOwner('friend-1'), 1);
      expect(cache.modelIds, {refFor(two).modelId});
      expect(await cache.removeAsset('a2'), 1);
      expect(cache.length, 0);
    });
  });

  group('PublicVrmResolver', () {
    test('returns cached model without downloading', () async {
      final bytes = bytesOf(128);
      final cache = PublicVrmCache(store: InMemoryVrmPublicCacheStore());
      final ref = refFor(bytes);
      await cache.put(ref: ref, bytes: bytes);
      final downloader = FakeDownloadApi(<String, Uint8List?>{'asset-1': bytes});
      final resolver = PublicVrmResolver(cache: cache, downloader: downloader);
      final resolution = await resolver.resolve(ref);
      expect(resolution.kind, PublicVrmResolutionKind.cached);
      expect(resolution.modelId, ref.modelId);
      expect(downloader.requested, isEmpty);
    });

    test('downloads, verifies and caches an unknown friend model', () async {
      final bytes = bytesOf(256);
      final ref = refFor(bytes);
      final cache = PublicVrmCache(store: InMemoryVrmPublicCacheStore());
      final downloader = FakeDownloadApi(<String, Uint8List?>{'asset-1': bytes});
      final resolver = PublicVrmResolver(cache: cache, downloader: downloader);
      final resolution = await resolver.resolve(ref);
      expect(resolution.kind, PublicVrmResolutionKind.downloaded);
      expect(await cache.get(ref.modelId), bytes);
    });

    test('falls back to the default VRM when not a friend, blocked, too large or hash mismatch', () async {
      final bytes = bytesOf(32);
      final ref = refFor(bytes);
      final cache = PublicVrmCache(store: InMemoryVrmPublicCacheStore());
      final downloader = FakeDownloadApi(<String, Uint8List?>{'asset-1': null});
      final resolver = PublicVrmResolver(cache: cache, downloader: downloader);
      expect((await resolver.resolve(ref)).kind, PublicVrmResolutionKind.fallbackDefault);

      final blocked = PublicVrmResolver(cache: cache, downloader: downloader, blacklistedOwners: {'friend-1'});
      expect((await blocked.resolve(ref)).kind, PublicVrmResolutionKind.blocked);
      expect(downloader.requested.length, 1, reason: 'blocked owners are never requested');

      final tooLarge = PublicVrmRef(ownerId: 'friend-1', assetId: 'asset-9', sha256: ref.sha256, sizeBytes: VrmPublicLimits.maxModelBytes + 1);
      expect((await resolver.resolve(tooLarge)).kind, PublicVrmResolutionKind.fallbackDefault);

      final other = refFor(bytesOf(32, seed: 99), assetId: 'asset-2');
      final badDownload = FakeDownloadApi(<String, Uint8List?>{'asset-2': bytes});
      final hashMismatch = PublicVrmResolver(cache: cache, downloader: badDownload);
      expect((await hashMismatch.resolve(other)).kind, PublicVrmResolutionKind.fallbackDefault);
    });
  });
}

class _MismatchedCompleteApi implements VrmAssetUploadApi {
  @override
  Future<void> createAsset({required String assetId, String? displayName}) async {}

  @override
  Future<void> uploadChunk({required String assetId, required int index, required List<int> bytes}) async {}

  @override
  Future<VrmPublicAsset> completeAsset({required String assetId, required String sha256, required int sizeBytes}) async {
    final wrong = '0' * 64;
    return VrmPublicAsset(
      assetId: assetId,
      ownerId: 'owner-1',
      sha256: wrong,
      sizeBytes: sizeBytes,
      visibility: VrmAssetVisibility.private,
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
    );
  }
}
