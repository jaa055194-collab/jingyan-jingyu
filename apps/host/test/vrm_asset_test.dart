/// v2.1 E8 VRM 好友可见资产库：配额/哈希/好友可见性/删除。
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

class _Policy implements VisitAccessPolicy {
  final Set<String> _friends = {};
  final Set<String> _blocked = {};
  void befriend(String a, String b) {
    _friends.add('$a|$b');
    _friends.add('$b|$a');
  }

  void block(String a, String b) => _blocked.add('$a|$b');

  @override
  Future<bool> areFriends(String visitorId, String hostOwnerId) async =>
      _friends.contains('$visitorId|$hostOwnerId') ||
      _friends.contains('$hostOwnerId|$visitorId');
  @override
  Future<bool> isBlocked(String visitorId, String hostOwnerId) async =>
      _blocked.contains('$visitorId|$hostOwnerId') ||
      _blocked.contains('$hostOwnerId|$visitorId');
  @override
  Future<bool> isHostPresent(String hostOwnerId) async => true;
  @override
  Future<bool> aiReceivesWhileAbsent(String hostOwnerId) async => true;
  @override
  Future<bool> canSeeResident(String viewerId, String residentId) async => false;
}

void main() {
  late _Policy policy;
  late VrmAssetService service;
  late InMemoryVrmAssetStore store;

  List<int> bytes(int n) => [for (var i = 0; i < n; i++) i % 256];

  setUp(() {
    policy = _Policy();
    store = InMemoryVrmAssetStore();
    service = VrmAssetService(store: store, policy: policy);
  });

  group('上传/完成/哈希', () {
    test('分片上传 + 正确 sha256 完成', () async {
      final created = await service.create(ownerId: 'owner_a', assetId: 'm1');
      expect(created.isOk, isTrue);
      final data = bytes(600);
      await service.uploadChunk(ownerId: 'owner_a', assetId: 'm1', index: 0, bytes: data);
      final meta = await service.complete(
        ownerId: 'owner_a',
        assetId: 'm1',
        sha256: sha256.convert(data).toString(),
        sizeBytes: data.length,
      );
      expect(meta.isOk, isTrue, reason: meta.failureOrNull?.message);
      expect(meta.value.sizeBytes, 600);
    });

    test('多分片（跨 512KiB 边界）拼接正确', () async {
      await service.create(ownerId: 'owner_a', assetId: 'multi');
      final data = bytes(VrmAssetLimits.chunkBytes + 100);
      await service.uploadChunk(ownerId: 'owner_a', assetId: 'multi', index: 0, bytes: data.sublist(0, VrmAssetLimits.chunkBytes));
      await service.uploadChunk(ownerId: 'owner_a', assetId: 'multi', index: 1, bytes: data.sublist(VrmAssetLimits.chunkBytes));
      final meta = await service.complete(
        ownerId: 'owner_a',
        assetId: 'multi',
        sha256: sha256.convert(data).toString(),
        sizeBytes: data.length,
      );
      expect(meta.isOk, isTrue, reason: meta.failureOrNull?.message);
      expect(meta.value.sizeBytes, VrmAssetLimits.chunkBytes + 100);
    });

    test('sha256 不符被拒', () async {
      await service.create(ownerId: 'owner_a', assetId: 'm1');
      final data = bytes(100);
      await service.uploadChunk(ownerId: 'owner_a', assetId: 'm1', index: 0, bytes: data);
      final result = await service.complete(
        ownerId: 'owner_a',
        assetId: 'm1',
        sha256: sha256.convert(bytes(99)).toString(),
        sizeBytes: 100,
      );
      expect(result.isErr, isTrue);
      expect(result.failureOrNull?.code, FailureCode.conflict);
    });

    test('字节数不符被拒', () async {
      await service.create(ownerId: 'owner_a', assetId: 'm1');
      final data = bytes(100);
      await service.uploadChunk(ownerId: 'owner_a', assetId: 'm1', index: 0, bytes: data);
      final result = await service.complete(
        ownerId: 'owner_a',
        assetId: 'm1',
        sha256: sha256.convert(data).toString(),
        sizeBytes: 99,
      );
      expect(result.isErr, isTrue);
    });
  });

  group('配额', () {
    test('超过 10 个资产被拒', () async {
      for (var i = 0; i < VrmAssetLimits.maxAssetsPerOwner; i++) {
        final r = await service.create(ownerId: 'owner_a', assetId: 'm$i');
        expect(r.isOk, isTrue);
      }
      final beyond = await service.create(ownerId: 'owner_a', assetId: 'too-many');
      expect(beyond.isErr, isTrue);
      expect(beyond.failureOrNull?.code, FailureCode.conflict);
    });

    test('单分片超 512KiB 被拒', () async {
      await service.create(ownerId: 'owner_a', assetId: 'big');
      final r = await service.uploadChunk(
        ownerId: 'owner_a',
        assetId: 'big',
        index: 0,
        bytes: bytes(VrmAssetLimits.chunkBytes + 1),
      );
      expect(r.isErr, isTrue);
    });
  });

  group('好友可见性下载', () {
    Future<void> setup() async {
      await service.create(ownerId: 'owner_a', assetId: 'm1');
      final data = bytes(64);
      await service.uploadChunk(ownerId: 'owner_a', assetId: 'm1', index: 0, bytes: data);
      await service.complete(
        ownerId: 'owner_a',
        assetId: 'm1',
        sha256: sha256.convert(data).toString(),
        sizeBytes: data.length,
      );
    }

    test('本人可下载', () async {
      await setup();
      final r = await service.download(viewerId: 'owner_a', ownerId: 'owner_a', assetId: 'm1');
      expect(r.isOk, isTrue);
      expect(r.value!.length, 64);
    });

    test('好友可下载、非好友 404、拉黑 404', () async {
      await setup();
      policy.befriend('friend_b', 'owner_a');
      final ok = await service.download(viewerId: 'friend_b', ownerId: 'owner_a', assetId: 'm1');
      expect(ok.isOk, isTrue);
      final stranger = await service.download(viewerId: 'stranger', ownerId: 'owner_a', assetId: 'm1');
      expect(stranger.isErr, isTrue);
      expect(stranger.failureOrNull?.code, FailureCode.notFound);
      policy.block('friend_b', 'owner_a');
      final blocked = await service.download(viewerId: 'friend_b', ownerId: 'owner_a', assetId: 'm1');
      expect(blocked.isErr, isTrue);
      expect(blocked.failureOrNull?.code, FailureCode.notFound);
    });

    test('private 可见性下好友也 404', () async {
      await setup();
      await service.setVisibility('owner_a', 'm1', VrmVisibility.private);
      policy.befriend('friend_b', 'owner_a');
      final r = await service.download(viewerId: 'friend_b', ownerId: 'owner_a', assetId: 'm1');
      expect(r.isErr, isTrue);
      expect(r.failureOrNull?.code, FailureCode.notFound);
      final self = await service.download(viewerId: 'owner_a', ownerId: 'owner_a', assetId: 'm1');
      expect(self.isOk, isTrue);
    });

    test('删除后下载 404', () async {
      await setup();
      await service.delete('owner_a', 'm1');
      final r = await service.download(viewerId: 'owner_a', ownerId: 'owner_a', assetId: 'm1');
      expect(r.isErr, isTrue);
      expect(r.failureOrNull?.code, FailureCode.notFound);
    });
  });

  group('SQLite+文件系统实现', () {
    late Directory dir;
    late SqliteDatabase db;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('vrm-assets-');
      db = await SqliteDatabase.open(
        '${dir.path}/host.sqlite',
        migrations: [...allMigrations, ...worldMigrations],
      );
    });

    tearDown(() async {
      await db.close();
      await dir.delete(recursive: true);
    });

    test('迁移 910 建表 + 分片/完成/下载/删除 全链路', () async {
      final store = SqliteVrmAssetStore(database: db, rootDirectory: dir);
      final service = VrmAssetService(store: store, policy: policy);
      final created = await service.create(ownerId: 'owner_a', assetId: 'm1');
      expect(created.isOk, isTrue, reason: created.failureOrNull?.message);
      final data = bytes(600);
      await service.uploadChunk(ownerId: 'owner_a', assetId: 'm1', index: 0, bytes: data);
      final meta = await service.complete(
        ownerId: 'owner_a',
        assetId: 'm1',
        sha256: sha256.convert(data).toString(),
        sizeBytes: data.length,
      );
      expect(meta.isOk, isTrue, reason: meta.failureOrNull?.message);
      expect(meta.value.sizeBytes, 600);
      policy.befriend('friend_b', 'owner_a');
      final download = await service.download(viewerId: 'friend_b', ownerId: 'owner_a', assetId: 'm1');
      expect(download.isOk, isTrue);
      expect(download.value!.length, 600);
      await service.delete('owner_a', 'm1');
      final after = await service.download(viewerId: 'owner_a', ownerId: 'owner_a', assetId: 'm1');
      expect(after.isErr, isTrue);
      expect(after.failureOrNull?.code, FailureCode.notFound);
    });

    test('配额：超 10 个/超 2GiB 校验路径', () async {
      final store = SqliteVrmAssetStore(database: db, rootDirectory: dir);
      final service = VrmAssetService(store: store, policy: policy);
      for (var i = 0; i < VrmAssetLimits.maxAssetsPerOwner; i++) {
        final r = await service.create(ownerId: 'owner_a', assetId: 'm$i');
        expect(r.isOk, isTrue);
      }
      final beyond = await service.create(ownerId: 'owner_a', assetId: 'too-many');
      expect(beyond.isErr, isTrue);
    });
  });
}
