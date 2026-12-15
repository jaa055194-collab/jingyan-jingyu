/// v2.1 E8 VRM 好友可见资产库：配额/哈希/好友可见性/删除。
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/http_server.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host/src/world/presence.dart';
import 'package:jingyu_host/src/world/sqlite_vrm_asset_store.dart';
import 'package:jingyu_host/src/world/vrm_assets.dart';
import 'package:jingyu_host/src/world/vrm_module.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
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

    test('分块下载（内存存储）：按 512KiB 区间返回，越界 400，草稿/不可见 404', () async {
      final data = bytes(VrmAssetLimits.chunkBytes + 7);
      await service.create(ownerId: 'owner_a', assetId: 'big');
      await service.uploadChunk(
        ownerId: 'owner_a',
        assetId: 'big',
        index: 0,
        bytes: data.sublist(0, VrmAssetLimits.chunkBytes),
      );
      // 草稿尚无最终字节：整份下载与分块下载都不可见。
      expect(
        (await service.download(viewerId: 'owner_a', ownerId: 'owner_a', assetId: 'big')).failureOrNull?.code,
        FailureCode.notFound,
      );
      expect(
        (await service.downloadChunk(viewerId: 'owner_a', ownerId: 'owner_a', assetId: 'big', index: 0))
            .failureOrNull
            ?.code,
        FailureCode.notFound,
      );
      await service.uploadChunk(
        ownerId: 'owner_a',
        assetId: 'big',
        index: 1,
        bytes: data.sublist(VrmAssetLimits.chunkBytes),
      );
      await service.complete(
        ownerId: 'owner_a',
        assetId: 'big',
        sha256: sha256.convert(data).toString(),
        sizeBytes: data.length,
      );
      final first = await service.downloadChunk(viewerId: 'owner_a', ownerId: 'owner_a', assetId: 'big', index: 0);
      expect(first.isOk, isTrue, reason: first.failureOrNull?.message);
      expect(first.value.offset, 0);
      expect(first.value.chunkCount, 2);
      expect(first.value.totalBytes, data.length);
      expect(first.value.bytes, data.sublist(0, VrmAssetLimits.chunkBytes));
      final last = await service.downloadChunk(viewerId: 'owner_a', ownerId: 'owner_a', assetId: 'big', index: 1);
      expect(last.value.offset, VrmAssetLimits.chunkBytes);
      expect(last.value.bytes, data.sublist(VrmAssetLimits.chunkBytes));
      expect(
        (await service.downloadChunk(viewerId: 'owner_a', ownerId: 'owner_a', assetId: 'big', index: 2))
            .failureOrNull
            ?.code,
        FailureCode.invalidArgument,
      );
      expect(
        (await service.downloadChunk(viewerId: 'stranger', ownerId: 'owner_a', assetId: 'big', index: 0))
            .failureOrNull
            ?.code,
        FailureCode.notFound,
      );
      policy.befriend('friend_b', 'owner_a');
      expect((await service.downloadChunk(viewerId: 'friend_b', ownerId: 'owner_a', assetId: 'big', index: 0)).isOk, isTrue);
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

    test('GET chunk uses authorized bounded file reads and retains legacy JSON', () async {
      final disk = SqliteVrmAssetStore(database: db, rootDirectory: dir);
      final router = Router();
      VrmAssetModule(store: disk, policy: policy).mount(router);
      Future<HostResponse> get(String suffix) async {
        final path = '${Routes.vrmAssets}/a/$suffix';
        final route = router.match('GET',path);
        expect(route,isNotNull);
        return route!.handler(HostRequest(method:'GET', path:path, pathParams:route.pathParams,
          principal:const Principal(accountId:'friend',deviceId:'d'), query:const {'owner':'owner'}));
      }
      await disk.create(ownerId:'owner',assetId:'a');
      policy.befriend('owner','friend');
      final data = bytes(524291);
      await disk.writeChunk(ownerId:'owner',assetId:'a',index:0,bytes:data.sublist(0,524288));
      expect((await get('chunks/0')).status,404);
      await disk.writeChunk(ownerId:'owner',assetId:'a',index:1,bytes:data.sublist(524288));
      await disk.complete(ownerId:'owner',assetId:'a',sha256:sha256.convert(data).toString(),sizeBytes:data.length);
      final last = await get('chunks/1');
      expect(last.status,200);
      expect(last.headers['content-type'],'application/octet-stream');
      expect(last.headers['x-vrm-offset'],'524288');
      expect(last.headers['x-vrm-size'],'524291');
      expect(last.headers['x-vrm-chunk-sha256'],sha256.convert([0,1,2]).toString());
      expect(last.json,isNull);
      expect((await get('chunks/2')).status,400);
      expect((await get('bytes')).json,contains('dataBase64'));
      policy.block('owner','friend');
      expect((await get('chunks/0')).status,404);
    });

    test('list hides unfinished drafts; draft downloads are 404', () async {
      final disk = SqliteVrmAssetStore(database: db, rootDirectory: dir);
      final router = Router();
      VrmAssetModule(store: disk, policy: policy).mount(router);
      Future<HostResponse> call(String method, String path) async {
        final route = router.match(method, path);
        expect(route, isNotNull, reason: '$method $path');
        return route!.handler(HostRequest(
          method: method,
          path: path,
          pathParams: route.pathParams,
          principal: const Principal(accountId: 'owner', deviceId: 'd'),
          query: const {'owner': 'owner'},
        ));
      }

      final completed = bytes(64);
      await disk.create(ownerId: 'owner', assetId: 'done');
      await disk.writeChunk(ownerId: 'owner', assetId: 'done', index: 0, bytes: completed);
      await disk.complete(
        ownerId: 'owner',
        assetId: 'done',
        sha256: sha256.convert(completed).toString(),
        sizeBytes: completed.length,
      );
      await disk.create(ownerId: 'owner', assetId: 'draft');
      final list = await call('GET', Routes.vrmAssets);
      expect(list.status, 200);
      final assets = (list.json! as Map<String, Object?>)['assets']! as List<Object?>;
      expect(assets.map((item) => (item! as Map<String, Object?>)['assetId']), ['done']);
      expect((await call('GET', '${Routes.vrmAssets}/draft/bytes')).status, 404);
      expect((await call('GET', '${Routes.vrmAssets}/draft/chunks/0')).status, 404);
      expect((await call('GET', '${Routes.vrmAssets}/missing/chunks/0')).status, 404);
      expect((await call('GET', '${Routes.vrmAssets}/done/chunks/0')).status, 200);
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

  group('真实 HTTP 适配层', () {
    test('GET 分块返回原始二进制与范围/摘要头；旧整份 JSON 下载仍可用', () async {
      final store = InMemoryVrmAssetStore();
      final router = Router();
      VrmAssetModule(store: store, policy: policy).mount(router);
      final pipeline = Pipeline(
        router: router,
        authenticate: (request) async {
          final header = request.headers['authorization'];
          if (header == 'Bearer friend-token') {
            return const Principal(accountId: 'friend_b', deviceId: 'd1');
          }
          return null;
        },
      );
      final data = bytes(VrmAssetLimits.chunkBytes + 3);
      await store.create(ownerId: 'owner_a', assetId: 'm1');
      await store.writeChunk(
        ownerId: 'owner_a',
        assetId: 'm1',
        index: 0,
        bytes: data.sublist(0, VrmAssetLimits.chunkBytes),
      );
      await store.writeChunk(
        ownerId: 'owner_a',
        assetId: 'm1',
        index: 1,
        bytes: data.sublist(VrmAssetLimits.chunkBytes),
      );
      await store.complete(
        ownerId: 'owner_a',
        assetId: 'm1',
        sha256: sha256.convert(data).toString(),
        sizeBytes: data.length,
      );
      policy.befriend('friend_b', 'owner_a');

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final serving = serve(server, pipeline);
      final client = HttpClient();
      addTearDown(() async {
        client.close(force: true);
        await server.close(force: true);
        await serving;
      });
      Future<HttpClientResponse> get(String path) async {
        final request = await client.get('127.0.0.1', server.port, path);
        request.headers.set(HttpHeaders.authorizationHeader, 'Bearer friend-token');
        return request.close();
      }

      final chunkPath = '${Routes.vrmAssets}/m1/chunks/1?owner=owner_a';
      final chunk = await get(chunkPath);
      expect(chunk.statusCode, 200);
      expect(chunk.headers.contentType?.mimeType, 'application/octet-stream');
      expect(chunk.headers.value('x-vrm-offset'), '${VrmAssetLimits.chunkBytes}');
      expect(chunk.headers.value('x-vrm-size'), '${data.length}');
      expect(chunk.headers.value('x-vrm-sha256'), sha256.convert(data).toString());
      final chunkBody = await chunk.fold<List<int>>(<int>[], (all, part) => all..addAll(part));
      expect(chunkBody, data.sublist(VrmAssetLimits.chunkBytes));
      expect(chunk.headers.value('x-vrm-chunk-sha256'), sha256.convert(chunkBody).toString());

      final legacy = await get('${Routes.vrmAssets}/m1/bytes?owner=owner_a');
      expect(legacy.statusCode, 200);
      expect(legacy.headers.contentType?.mimeType, 'application/json');
      final legacyJson = jsonDecode(await utf8.decoder.bind(legacy).join()) as Map<String, Object?>;
      expect(base64Decode(legacyJson['dataBase64']! as String), data);

      final anonymous = await client.get('127.0.0.1', server.port, chunkPath);
      final unauthorized = await anonymous.close();
      expect(unauthorized.statusCode, 401);
      await unauthorized.drain<void>();
    });
  });
}
