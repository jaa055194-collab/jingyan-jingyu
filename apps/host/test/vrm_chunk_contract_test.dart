// P1-06: one chunk-upload contract, run against BOTH VrmAssetStore
// implementations (memory, and SQLite metadata + real files in a temp dir).
//
// The client retries the same chunk index up to three times
// (`VrmAssetUploader.maxAttempts`), and a lost receipt is indistinguishable from
// a lost write on the wire: the server may already have appended the bytes. The
// store therefore has to be idempotent per chunk — a repeated identical chunk is
// acknowledged, a conflicting one is refused — so a retry can never grow the
// file and fail the length/SHA-256 check at `complete`.
//
// Every case below ends with exactly one byte blob whose length and SHA-256
// equal the source's.
library;

import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host/src/world/presence.dart';
import 'package:jingyu_host/src/world/sqlite_vrm_asset_store.dart';
import 'package:jingyu_host/src/world/vrm_assets.dart';
import 'package:jingyu_host/src/world/world_migrations.dart';
import 'package:test/test.dart';

const String _owner = 'owner_a';
const String _asset = 'model-1';

List<int> _bytes(int length, {int seed = 7}) => [
  for (var i = 0; i < length; i++) (i * 31 + seed) % 256,
];

String _sha(List<int> bytes) => sha256.convert(bytes).toString();

int get _chunk => VrmAssetLimits.chunkBytes;

/// One isolated store plus the operations a restart or a filesystem audit needs.
final class _Fixture {
  _Fixture({
    required this.store,
    required this.reopen,
    required this.artifacts,
    required this.dispose,
  });

  final VrmAssetStore store;

  /// A fresh store instance over the same durable state, as after a process
  /// restart.
  final Future<VrmAssetStore> Function() reopen;

  /// The byte blobs the store persisted: exactly one per completed asset.
  final Future<List<String>> Function() artifacts;

  final Future<void> Function() dispose;
}

class _Policy implements VisitAccessPolicy {
  @override
  Future<bool> areFriends(String visitorId, String hostOwnerId) async => false;
  @override
  Future<bool> isBlocked(String visitorId, String hostOwnerId) async => false;
  @override
  Future<bool> isHostPresent(String hostOwnerId) async => true;
  @override
  Future<bool> aiReceivesWhileAbsent(String hostOwnerId) async => true;
  @override
  Future<bool> canSeeResident(String viewerId, String residentId) async =>
      false;
}

void main() {
  _runContract('in-memory store', () async {
    final store = InMemoryVrmAssetStore();
    return _Fixture(
      store: store,
      reopen: () async => store,
      artifacts: () async =>
          (await store.readBytes(_owner, _asset)).valueOrNull == null
          ? []
          : ['$_owner/$_asset'],
      dispose: () async {},
    );
  });

  _runContract('SQLite + filesystem store', () async {
    final dir = await Directory.systemTemp.createTemp('vrm-chunk-contract-');
    final db = await SqliteDatabase.open(
      '${dir.path}/host.sqlite',
      migrations: [...allMigrations, ...worldMigrations],
    );
    final root = Directory('${dir.path}/vrm');
    return _Fixture(
      store: SqliteVrmAssetStore(database: db, rootDirectory: root),
      reopen: () async =>
          SqliteVrmAssetStore(database: db, rootDirectory: root),
      artifacts: () async {
        if (!root.existsSync()) return [];
        return [
          for (final entity in root.listSync(recursive: true))
            if (entity is File) entity.path,
        ];
      },
      dispose: () async {
        await db.close();
        await dir.delete(recursive: true);
      },
    );
  });
}

void _runContract(String name, Future<_Fixture> Function() open) {
  group(name, () {
    late _Fixture fixture;
    late VrmAssetStore store;

    setUp(() async {
      fixture = await open();
      store = fixture.store;
    });

    tearDown(() => fixture.dispose());

    Future<void> expectComplete(List<int> source) async {
      final meta = await store.complete(
        ownerId: _owner,
        assetId: _asset,
        sha256: _sha(source),
        sizeBytes: source.length,
      );
      expect(meta.isOk, isTrue, reason: '${meta.failureOrNull}');
      expect(meta.value.sizeBytes, source.length);
      expect(meta.value.sha256, _sha(source));
      final bytes = await store.readBytes(_owner, _asset);
      expect(
        bytes.value,
        source,
        reason: 'bytes must be the source, exactly once',
      );
      expect(await fixture.artifacts(), hasLength(1));
    }

    test(
      'multi-chunk upload completes with the source length and SHA-256',
      () async {
        final source = _bytes(_chunk * 2 + 1234);
        expect(
          (await store.create(ownerId: _owner, assetId: _asset)).isOk,
          isTrue,
        );
        for (var index = 0; index < 3; index++) {
          final start = index * _chunk;
          final end = (start + _chunk).clamp(0, source.length);
          final written = await store.writeChunk(
            ownerId: _owner,
            assetId: _asset,
            index: index,
            bytes: source.sublist(start, end),
          );
          expect(
            written.isOk,
            isTrue,
            reason: 'chunk $index: ${written.failureOrNull}',
          );
        }
        await expectComplete(source);
      },
    );

    test(
      'a create whose receipt was lost is acknowledged, not a conflict',
      () async {
        final created = await store.create(ownerId: _owner, assetId: _asset);
        expect(created.isOk, isTrue);
        final retried = await store.create(ownerId: _owner, assetId: _asset);
        expect(retried.isOk, isTrue, reason: '${retried.failureOrNull}');
        expect(retried.value.toJson(), created.value.toJson());
        expect((await store.list(_owner)).value, hasLength(1));
      },
    );

    test('a chunk whose receipt was lost is appended exactly once', () async {
      final source = _bytes(_chunk + 512);
      await store.create(ownerId: _owner, assetId: _asset);
      final first = source.sublist(0, _chunk);
      final second = source.sublist(_chunk);

      expect(
        (await store.writeChunk(
          ownerId: _owner,
          assetId: _asset,
          index: 0,
          bytes: first,
        )).isOk,
        isTrue,
      );
      // The receipt for chunk 0 was lost, so the client retries it verbatim.
      final retry = await store.writeChunk(
        ownerId: _owner,
        assetId: _asset,
        index: 0,
        bytes: first,
      );
      expect(
        retry.isOk,
        isTrue,
        reason: 'identical retry: ${retry.failureOrNull}',
      );
      expect(
        (await store.writeChunk(
          ownerId: _owner,
          assetId: _asset,
          index: 1,
          bytes: second,
        )).isOk,
        isTrue,
      );
      await expectComplete(source);
    });

    test(
      'a chunk retried after complete is acknowledged and changes nothing',
      () async {
        final source = _bytes(_chunk + 64);
        await store.create(ownerId: _owner, assetId: _asset);
        await store.writeChunk(
          ownerId: _owner,
          assetId: _asset,
          index: 0,
          bytes: source.sublist(0, _chunk),
        );
        await store.writeChunk(
          ownerId: _owner,
          assetId: _asset,
          index: 1,
          bytes: source.sublist(_chunk),
        );
        await expectComplete(source);

        // Lost receipts: the same chunk and the same completion are replayed.
        final chunkRetry = await store.writeChunk(
          ownerId: _owner,
          assetId: _asset,
          index: 1,
          bytes: source.sublist(_chunk),
        );
        expect(chunkRetry.isOk, isTrue, reason: '${chunkRetry.failureOrNull}');
        final completeRetry = await store.complete(
          ownerId: _owner,
          assetId: _asset,
          sha256: _sha(source),
          sizeBytes: source.length,
        );
        expect(
          completeRetry.isOk,
          isTrue,
          reason: '${completeRetry.failureOrNull}',
        );
        expect(completeRetry.value.sha256, _sha(source));
        expect(completeRetry.value.sizeBytes, source.length);
        await expectComplete(source);
      },
    );

    test(
      'conflicting content at an index already written is refused',
      () async {
        final source = _bytes(_chunk + 32);
        await store.create(ownerId: _owner, assetId: _asset);
        await store.writeChunk(
          ownerId: _owner,
          assetId: _asset,
          index: 0,
          bytes: source.sublist(0, _chunk),
        );
        final tampered = List<int>.of(source.sublist(0, _chunk));
        tampered[17] ^= 0xff;
        final conflict = await store.writeChunk(
          ownerId: _owner,
          assetId: _asset,
          index: 0,
          bytes: tampered,
        );
        expect(conflict.isErr, isTrue);
        expect(conflict.failureOrNull?.code, FailureCode.conflict);

        // The original bytes were not disturbed: the upload still completes.
        await store.writeChunk(
          ownerId: _owner,
          assetId: _asset,
          index: 1,
          bytes: source.sublist(_chunk),
        );
        await expectComplete(source);
      },
    );

    test('an out-of-order chunk is refused until the gap is filled', () async {
      final source = _bytes(_chunk + 8);
      await store.create(ownerId: _owner, assetId: _asset);
      final gap = await store.writeChunk(
        ownerId: _owner,
        assetId: _asset,
        index: 1,
        bytes: source.sublist(_chunk),
      );
      expect(gap.isErr, isTrue, reason: 'a missing predecessor is not a write');
      expect(gap.failureOrNull?.code, FailureCode.conflict);
      expect(
        await fixture.artifacts(),
        isEmpty,
        reason: 'a refused chunk must not create bytes on disk',
      );

      await store.writeChunk(
        ownerId: _owner,
        assetId: _asset,
        index: 0,
        bytes: source.sublist(0, _chunk),
      );
      await store.writeChunk(
        ownerId: _owner,
        assetId: _asset,
        index: 1,
        bytes: source.sublist(_chunk),
      );
      await expectComplete(source);
    });

    test(
      'an upload continues after a restart without duplicating a chunk',
      () async {
        final source = _bytes(_chunk * 2 + 99);
        await store.create(ownerId: _owner, assetId: _asset);
        await store.writeChunk(
          ownerId: _owner,
          assetId: _asset,
          index: 0,
          bytes: source.sublist(0, _chunk),
        );
        await store.writeChunk(
          ownerId: _owner,
          assetId: _asset,
          index: 1,
          bytes: source.sublist(_chunk, _chunk * 2),
        );

        // New process: the durable chunk state is whatever reached the disk.
        store = await fixture.reopen();
        // The client cannot know which receipts survived, so it replays the last
        // chunk before continuing.
        final replay = await store.writeChunk(
          ownerId: _owner,
          assetId: _asset,
          index: 1,
          bytes: source.sublist(_chunk, _chunk * 2),
        );
        expect(replay.isOk, isTrue, reason: 'replay: ${replay.failureOrNull}');
        final tail = await store.writeChunk(
          ownerId: _owner,
          assetId: _asset,
          index: 2,
          bytes: source.sublist(_chunk * 2),
        );
        expect(tail.isOk, isTrue, reason: 'tail: ${tail.failureOrNull}');
        await expectComplete(source);
      },
    );

    test('a retried create survives the per-owner asset quota', () async {
      // A lost create receipt must stay recoverable even for an owner whose
      // library is already full: the asset exists, so the quota does not apply.
      final service = VrmAssetService(store: store, policy: _Policy());
      for (var i = 0; i < VrmAssetLimits.maxAssetsPerOwner; i++) {
        final created = await service.create(
          ownerId: _owner,
          assetId: 'asset-$i',
        );
        expect(created.isOk, isTrue, reason: '${created.failureOrNull}');
      }
      final retried = await service.create(ownerId: _owner, assetId: 'asset-0');
      expect(retried.isOk, isTrue, reason: '${retried.failureOrNull}');
      final beyond = await service.create(
        ownerId: _owner,
        assetId: 'asset-new',
      );
      expect(beyond.isErr, isTrue, reason: 'a NEW asset still hits the quota');
      expect(beyond.failureOrNull?.code, FailureCode.conflict);
    });
  });
}
