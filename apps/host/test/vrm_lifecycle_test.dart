// R3/W7：VRM 生命周期、好友可见性与撤权回归。
//
// 覆盖：启动回收过期残片/孤儿文件/失效索引、发布边界与迟到回包、单件/件数/
// 总量配额（可配置）与预占释放、并发创建、跨账号隔离、1/16/64 MiB 分片上传
// 与分块读取，以及读取前/传输中/重启后的好友开关、解除好友、拉黑、重新授权。
library;

import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host/src/world/presence.dart';
import 'package:jingyu_host/src/world/sqlite_vrm_asset_store.dart';
import 'package:jingyu_host/src/world/vrm_assets.dart';
import 'package:jingyu_host/src/world/vrm_module.dart';
import 'package:jingyu_host/src/world/avatars.dart';
import 'package:jingyu_host/src/world/sqlite_avatar_registry.dart';
import 'package:jingyu_host/src/world/world_migrations.dart';
import 'package:test/test.dart';

const int _chunk = VrmAssetLimits.chunkBytes;

List<int> _bytes(int length, {int seed = 7}) => [
  for (var i = 0; i < length; i++) (i * 31 + seed) % 256,
];

String _sha(List<int> bytes) => sha256.convert(bytes).toString();

/// 大文件分块的可重复字节模式：不依赖种子里存整份模型。
List<int> _largeChunk(int index, int length) => [
  for (var i = 0; i < length; i++) (index * 31 + i * 17 + 5) & 0xff,
];

class _DigestSink implements Sink<Digest> {
  Digest? digest;

  @override
  void add(Digest data) => digest = data;

  @override
  void close() {}
}

class _Policy implements VisitAccessPolicy {
  final Set<String> _friends = <String>{};
  final Set<String> _blocked = <String>{};

  void befriend(String a, String b) {
    _friends.add('$a|$b');
    _friends.add('$b|$a');
  }

  void unfriend(String a, String b) {
    _friends.remove('$a|$b');
    _friends.remove('$b|$a');
  }

  void block(String blocker, String blocked) =>
      _blocked.add('$blocker|$blocked');

  void unblock(String blocker, String blocked) =>
      _blocked.remove('$blocker|$blocked');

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
  Future<bool> canSeeResident(String viewerId, String residentId) async =>
      false;
}

final class _Disk {
  _Disk(this.dir, this.db, this.root, this.clock);

  final Directory dir;
  final SqliteDatabase db;
  final Directory root;
  final Clock clock;

  SqliteVrmAssetStore openStore() =>
      SqliteVrmAssetStore(database: db, rootDirectory: root, clock: clock);

  static Future<_Disk> open({required Clock clock}) async {
    final dir = await Directory.systemTemp.createTemp('vrm-w7-');
    final db = await SqliteDatabase.open(
      '${dir.path}/host.sqlite',
      migrations: [...allMigrations, ...worldMigrations],
    );
    return _Disk(dir, db, Directory('${dir.path}/vrm'), clock);
  }

  Future<void> dispose() async {
    await db.close();
    if (await dir.exists()) await dir.delete(recursive: true);
  }
}

Future<void> _uploadComplete(
  VrmAssetService service, {
  required String ownerId,
  required String assetId,
  required List<int> data,
}) async {
  final created = await service.create(ownerId: ownerId, assetId: assetId);
  expect(created.isOk, isTrue, reason: 'create: ${created.failureOrNull}');
  final chunks = (data.length + _chunk - 1) ~/ _chunk;
  for (var index = 0; index < chunks; index++) {
    final start = index * _chunk;
    final end = min(start + _chunk, data.length);
    final written = await service.uploadChunk(
      ownerId: ownerId,
      assetId: assetId,
      index: index,
      bytes: data.sublist(start, end),
    );
    expect(
      written.isOk,
      isTrue,
      reason: 'chunk $index: ${written.failureOrNull}',
    );
  }
  final done = await service.complete(
    ownerId: ownerId,
    assetId: assetId,
    sha256: _sha(data),
    sizeBytes: data.length,
  );
  expect(done.isOk, isTrue, reason: 'complete: ${done.failureOrNull}');
}

void main() {
  group('启动回收与原子发布', () {
    test('启动回收：过期草稿残片/孤儿文件/失效索引清理，有效资产与活跃草稿保留', () async {
      final clock = FakeClock(DateTime.utc(2026, 12, 21, 12));
      final fx = await _Disk.open(clock: clock);
      addTearDown(fx.dispose);
      final policy = _Policy();
      final store = fx.openStore();
      final service = VrmAssetService(
        store: store,
        policy: policy,
        clock: clock,
      );

      final valid = _bytes(_chunk + 700);
      await _uploadComplete(
        service,
        ownerId: 'owner_a',
        assetId: 'done',
        data: valid,
      );
      final doneFinal = File('${fx.root.path}/owner_a/done.glb');
      final donePart = File('${fx.root.path}/owner_a/done.part');
      expect(doneFinal.existsSync(), isTrue);
      expect(donePart.existsSync(), isFalse, reason: '草稿残片在发布后已改名');

      // 过期草稿：留下残片与索引行，但长时间未续传。
      expect(
        (await service.create(ownerId: 'owner_a', assetId: 'stale')).isOk,
        isTrue,
      );
      expect(
        (await service.uploadChunk(
          ownerId: 'owner_a',
          assetId: 'stale',
          index: 0,
          bytes: _bytes(_chunk),
        )).isOk,
        isTrue,
      );

      // 活跃草稿：刚创建并续传，不能被回收误删。
      expect(
        (await service.create(ownerId: 'owner_a', assetId: 'active')).isOk,
        isTrue,
      );
      expect(
        (await service.uploadChunk(
          ownerId: 'owner_a',
          assetId: 'active',
          index: 0,
          bytes: _bytes(_chunk, seed: 11),
        )).isOk,
        isTrue,
      );

      // 已发布但落地字节被截断的索引行：应被撤下（fail closed）。
      final broken = _bytes(1024, seed: 3);
      await _uploadComplete(
        service,
        ownerId: 'owner_a',
        assetId: 'broken',
        data: broken,
      );
      await File('${fx.root.path}/owner_a/broken.glb').writeAsBytes([1, 2, 3]);

      // 崩溃残留：无索引行的残片与目录。
      File('${fx.root.path}/owner_a/orphan.part').writeAsBytesSync([1, 2, 3]);
      Directory('${fx.root.path}/ghost').createSync(recursive: true);
      File('${fx.root.path}/ghost/x.glb').writeAsBytesSync([4, 5]);

      // 模拟服务停机期间遗留：stale 草稿的存活时间早于回收阈值。
      await fx.db.query(
        "UPDATE vrm_assets SET updated_at = '2026-12-19T00:00:00.000Z' "
        "WHERE owner_id = 'owner_a' AND asset_id = 'stale'",
      );

      final module = VrmAssetModule(store: store, policy: policy, clock: clock);
      await module.start();
      final report = module.lastRecovery!;
      expect(report.expiredDrafts, 1);
      expect(report.removedOrphans, 2);
      expect(report.removedInvalidIndex, 1);

      expect(File('${fx.root.path}/owner_a/stale.part').existsSync(), isFalse);
      expect(File('${fx.root.path}/owner_a/orphan.part').existsSync(), isFalse);
      expect(File('${fx.root.path}/ghost/x.glb').existsSync(), isFalse);
      expect(File('${fx.root.path}/owner_a/broken.glb').existsSync(), isFalse);
      expect((await store.get('owner_a', 'stale')).valueOrNull, isNull);
      expect((await store.get('owner_a', 'broken')).valueOrNull, isNull);
      expect(
        (await service.download(
          viewerId: 'owner_a',
          ownerId: 'owner_a',
          assetId: 'broken',
        )).failureOrNull?.code,
        FailureCode.notFound,
      );

      // 有效资产仍可读；活跃草稿仍可续传并完成。
      policy.befriend('friend_b', 'owner_a');
      final lastChunk = await service.downloadChunk(
        viewerId: 'friend_b',
        ownerId: 'owner_a',
        assetId: 'done',
        index: 1,
      );
      expect(lastChunk.isOk, isTrue, reason: '${lastChunk.failureOrNull}');
      expect(lastChunk.value.bytes, valid.sublist(_chunk));

      final activeTail = _bytes(300, seed: 11);
      expect(
        (await service.uploadChunk(
          ownerId: 'owner_a',
          assetId: 'active',
          index: 1,
          bytes: activeTail,
        )).isOk,
        isTrue,
      );
      final activeData = [..._bytes(_chunk, seed: 11), ...activeTail];
      final activeDone = await service.complete(
        ownerId: 'owner_a',
        assetId: 'active',
        sha256: _sha(activeData),
        sizeBytes: activeData.length,
      );
      expect(activeDone.isOk, isTrue, reason: '${activeDone.failureOrNull}');
    });

    test('发布边界：重启前不可读、取消后迟到分片/完成不发布、触发中断不暴露半成品', () async {
      final clock = FakeClock(DateTime.utc(2026, 12, 21, 12));
      final fx = await _Disk.open(clock: clock);
      addTearDown(fx.dispose);
      final policy = _Policy();
      final service1 = VrmAssetService(
        store: fx.openStore(),
        policy: policy,
        clock: clock,
      );

      final data = _bytes(_chunk + 123);
      expect(
        (await service1.create(ownerId: 'owner_a', assetId: 'resume')).isOk,
        isTrue,
      );
      expect(
        (await service1.uploadChunk(
          ownerId: 'owner_a',
          assetId: 'resume',
          index: 0,
          bytes: data.sublist(0, _chunk),
        )).isOk,
        isTrue,
      );

      // 重启：新存储/服务实例读取同一数据库与目录，完成前没有可读索引。
      final service2 = VrmAssetService(
        store: fx.openStore(),
        policy: policy,
        clock: clock,
      );
      expect(
        (await service2.download(
          viewerId: 'owner_a',
          ownerId: 'owner_a',
          assetId: 'resume',
        )).failureOrNull?.code,
        FailureCode.notFound,
      );
      expect(
        (await service2.downloadChunk(
          viewerId: 'owner_a',
          ownerId: 'owner_a',
          assetId: 'resume',
          index: 0,
        )).failureOrNull?.code,
        FailureCode.notFound,
      );
      // 续传补块并完成后才可读。
      expect(
        (await service2.uploadChunk(
          ownerId: 'owner_a',
          assetId: 'resume',
          index: 1,
          bytes: data.sublist(_chunk),
        )).isOk,
        isTrue,
      );
      final completed = await service2.complete(
        ownerId: 'owner_a',
        assetId: 'resume',
        sha256: _sha(data),
        sizeBytes: data.length,
      );
      expect(completed.isOk, isTrue, reason: '${completed.failureOrNull}');
      final readBack = await service2.download(
        viewerId: 'owner_a',
        ownerId: 'owner_a',
        assetId: 'resume',
      );
      expect(readBack.value, data);

      // 取消/中止后，迟到的分片与完成回包不得发布任何内容。
      final cancelled = _bytes(1024, seed: 5);
      expect(
        (await service2.create(ownerId: 'owner_a', assetId: 'cancelled')).isOk,
        isTrue,
      );
      expect(
        (await service2.uploadChunk(
          ownerId: 'owner_a',
          assetId: 'cancelled',
          index: 0,
          bytes: cancelled,
        )).isOk,
        isTrue,
      );
      expect((await service2.delete('owner_a', 'cancelled')).isOk, isTrue);
      expect(
        (await service2.uploadChunk(
          ownerId: 'owner_a',
          assetId: 'cancelled',
          index: 0,
          bytes: cancelled,
        )).failureOrNull?.code,
        FailureCode.notFound,
      );
      expect(
        (await service2.complete(
          ownerId: 'owner_a',
          assetId: 'cancelled',
          sha256: _sha(cancelled),
          sizeBytes: cancelled.length,
        )).failureOrNull?.code,
        FailureCode.notFound,
      );
      expect(
        (await service2.download(
          viewerId: 'owner_a',
          ownerId: 'owner_a',
          assetId: 'cancelled',
        )).failureOrNull?.code,
        FailureCode.notFound,
      );
      expect(
        File('${fx.root.path}/owner_a/cancelled.glb').existsSync(),
        isFalse,
      );

      // 模拟发布边界中断：字节已改名为 .glb，但索引行仍是草稿（DB 未提交）。
      final crash = _bytes(1024, seed: 9);
      expect(
        (await service2.create(ownerId: 'owner_a', assetId: 'crash')).isOk,
        isTrue,
      );
      expect(
        (await service2.uploadChunk(
          ownerId: 'owner_a',
          assetId: 'crash',
          index: 0,
          bytes: crash,
        )).isOk,
        isTrue,
      );
      final part = File('${fx.root.path}/owner_a/crash.part');
      final glb = File('${fx.root.path}/owner_a/crash.glb');
      await part.rename(glb.path);
      final service3 = VrmAssetService(
        store: fx.openStore(),
        policy: policy,
        clock: clock,
      );
      final recovered = await service3.recover();
      expect(recovered.isOk, isTrue);
      expect(recovered.value.removedOrphans, 1);
      expect(glb.existsSync(), isFalse);
      expect(
        (await service3.download(
          viewerId: 'owner_a',
          ownerId: 'owner_a',
          assetId: 'crash',
        )).failureOrNull?.code,
        FailureCode.notFound,
      );
    });
  });

  group('配额与预占', () {
    test('默认限额沿用 64 MiB / 10 件 / 2 GiB 且可配置', () {
      const defaults = VrmAssetQuota();
      expect(defaults.maxModelBytes, VrmAssetLimits.maxModelBytes);
      expect(defaults.maxAssetsPerOwner, VrmAssetLimits.maxAssetsPerOwner);
      expect(defaults.maxBytesPerOwner, VrmAssetLimits.maxBytesPerOwner);
      expect(defaults.draftTtl, const Duration(hours: 24));
      // 件数 × 单件 = 640 MiB，默认配置下总量上限不会先触发。
      expect(
        defaults.maxAssetsPerOwner * defaults.maxModelBytes,
        lessThan(defaults.maxBytesPerOwner),
      );
    });

    test('单件上限、件数上限与重试幂等', () async {
      final clock = FakeClock(DateTime.utc(2026, 12, 21, 12));
      final service = VrmAssetService(
        store: InMemoryVrmAssetStore(clock: clock),
        policy: _Policy(),
        clock: clock,
        quota: const VrmAssetQuota(
          maxModelBytes: 1024 * 1024,
          maxAssetsPerOwner: 3,
          maxBytesPerOwner: 8 * 1024 * 1024,
        ),
      );
      expect((await service.create(ownerId: 'a', assetId: 'm1')).isOk, isTrue);
      // 恰好 1 MiB 可完成。
      final full = _bytes(1024 * 1024);
      expect(
        (await service.uploadChunk(
          ownerId: 'a',
          assetId: 'm1',
          index: 0,
          bytes: full.sublist(0, _chunk),
        )).isOk,
        isTrue,
      );
      expect(
        (await service.uploadChunk(
          ownerId: 'a',
          assetId: 'm1',
          index: 1,
          bytes: full.sublist(_chunk),
        )).isOk,
        isTrue,
      );
      expect(
        (await service.complete(
          ownerId: 'a',
          assetId: 'm1',
          sha256: _sha(full),
          sizeBytes: full.length,
        )).isOk,
        isTrue,
      );
      // 超过单件上限的分片被拒。
      expect((await service.create(ownerId: 'a', assetId: 'm2')).isOk, isTrue);
      final tooBig = await service.uploadChunk(
        ownerId: 'a',
        assetId: 'm2',
        index: 2,
        bytes: const [1],
      );
      expect(tooBig.isErr, isTrue);
      expect(tooBig.failureOrNull?.code, FailureCode.conflict);
      expect(tooBig.failureOrNull?.message, contains('exceeds'));

      // 件数：已有 m1(完成) + m2(草稿)，还可建第 3 个；第 4 个被拒。
      expect((await service.create(ownerId: 'a', assetId: 'm3')).isOk, isTrue);
      final beyond = await service.create(ownerId: 'a', assetId: 'm4');
      expect(beyond.isErr, isTrue);
      expect(beyond.failureOrNull?.code, FailureCode.conflict);
      expect(beyond.failureOrNull?.message, contains('count limit'));
      // 满额时重试已存在草稿的 create 仍可恢复，且不重复占用名额。
      final retried = await service.create(ownerId: 'a', assetId: 'm3');
      expect(retried.isOk, isTrue);
      expect((await service.list('a')).value, hasLength(3));
    });

    test('总量预占：并发/进行中上传先预占，完成后转实计并释放差额', () async {
      final clock = FakeClock(DateTime.utc(2026, 12, 21, 12));
      final service = VrmAssetService(
        store: InMemoryVrmAssetStore(clock: clock),
        policy: _Policy(),
        clock: clock,
        quota: const VrmAssetQuota(
          maxModelBytes: 1024 * 1024,
          maxAssetsPerOwner: 10,
          maxBytesPerOwner: 2560 * 1024, // 2.5 MiB
        ),
      );
      final small = _bytes(600 * 1024);
      expect((await service.create(ownerId: 'a', assetId: 'a')).isOk, isTrue);
      expect((await service.create(ownerId: 'a', assetId: 'b')).isOk, isTrue);
      // 两个进行中草稿各预占 1 MiB，第三个超出 2.5 MiB 总量。
      final third = await service.create(ownerId: 'a', assetId: 'c');
      expect(third.isErr, isTrue);
      expect(third.failureOrNull?.code, FailureCode.conflict);
      expect(third.failureOrNull?.message, contains('quota'));

      // 完成 A：预占 1 MiB 转为实际 600 KiB，释放 424 KiB 差额。
      expect(
        (await service.uploadChunk(
          ownerId: 'a',
          assetId: 'a',
          index: 0,
          bytes: small.sublist(0, _chunk),
        )).isOk,
        isTrue,
      );
      expect(
        (await service.uploadChunk(
          ownerId: 'a',
          assetId: 'a',
          index: 1,
          bytes: small.sublist(_chunk),
        )).isOk,
        isTrue,
      );
      expect(
        (await service.complete(
          ownerId: 'a',
          assetId: 'a',
          sha256: _sha(small),
          sizeBytes: small.length,
        )).isOk,
        isTrue,
      );
      // 600 KiB + B 预占 1 MiB + C 预占 1 MiB > 2.5 MiB，C 仍被拒。
      expect((await service.create(ownerId: 'a', assetId: 'c')).isErr, isTrue);

      // 完成 B 后：A+B 实际 1.2 MiB，再建 C 预占 1 MiB = 2.2 MiB，可建。
      expect(
        (await service.uploadChunk(
          ownerId: 'a',
          assetId: 'b',
          index: 0,
          bytes: small.sublist(0, _chunk),
        )).isOk,
        isTrue,
      );
      expect(
        (await service.uploadChunk(
          ownerId: 'a',
          assetId: 'b',
          index: 1,
          bytes: small.sublist(_chunk),
        )).isOk,
        isTrue,
      );
      expect(
        (await service.complete(
          ownerId: 'a',
          assetId: 'b',
          sha256: _sha(small),
          sizeBytes: small.length,
        )).isOk,
        isTrue,
      );
      expect((await service.create(ownerId: 'a', assetId: 'c')).isOk, isTrue);
    });

    test('并发创建竞争：同一账号只放行容量允许的数量', () async {
      final clock = FakeClock(DateTime.utc(2026, 12, 21, 12));
      final service = VrmAssetService(
        store: InMemoryVrmAssetStore(clock: clock),
        policy: _Policy(),
        clock: clock,
        quota: const VrmAssetQuota(
          maxModelBytes: 1024 * 1024,
          maxAssetsPerOwner: 10,
          maxBytesPerOwner: 1536 * 1024, // 只容得下一个 1 MiB 预占
        ),
      );
      final results = await Future.wait([
        service.create(ownerId: 'a', assetId: 'left'),
        service.create(ownerId: 'a', assetId: 'right'),
      ]);
      expect(results.where((r) => r.isOk).length, 1);
      expect((await service.list('a')).value, hasLength(1));
    });

    test('失败/取消/超时释放预占与计量幂等', () async {
      final clock = FakeClock(DateTime.utc(2026, 12, 21, 12));
      final store = InMemoryVrmAssetStore(clock: clock);
      final service = VrmAssetService(
        store: store,
        policy: _Policy(),
        clock: clock,
        quota: const VrmAssetQuota(
          maxModelBytes: 1024 * 1024,
          maxAssetsPerOwner: 1,
          maxBytesPerOwner: 4 * 1024 * 1024,
          draftTtl: Duration(hours: 1),
        ),
      );
      // 取消（delete）立即释放名额与字节预占。
      expect((await service.create(ownerId: 'a', assetId: 'one')).isOk, isTrue);
      expect(
        (await service.create(ownerId: 'a', assetId: 'two')).isErr,
        isTrue,
      );
      expect((await service.delete('a', 'one')).isOk, isTrue);
      expect((await service.create(ownerId: 'a', assetId: 'two')).isOk, isTrue);

      // 超时回收：超过草稿存活期的上传残片被清掉并释放名额。
      clock.advance(const Duration(hours: 2));
      expect(
        (await service.create(ownerId: 'a', assetId: 'three')).isOk,
        isTrue,
      );
      expect((await store.get('a', 'two')).valueOrNull, isNull);

      // 完成后重试：只计量一次，不改写结果。
      final data = _bytes(512 * 1024);
      expect((await service.create(ownerId: 'b', assetId: 'm')).isOk, isTrue);
      expect(
        (await service.uploadChunk(
          ownerId: 'b',
          assetId: 'm',
          index: 0,
          bytes: data,
        )).isOk,
        isTrue,
      );
      final first = await service.complete(
        ownerId: 'b',
        assetId: 'm',
        sha256: _sha(data),
        sizeBytes: data.length,
      );
      expect(first.isOk, isTrue);
      final retry = await service.complete(
        ownerId: 'b',
        assetId: 'm',
        sha256: _sha(data),
        sizeBytes: data.length,
      );
      expect(retry.isOk, isTrue);
      expect(retry.value.sizeBytes, data.length);
      expect((await service.list('b')).value, hasLength(1));
      expect((await store.ownerBytes('b')).value, data.length);
      final conflicting = await service.complete(
        ownerId: 'b',
        assetId: 'm',
        sha256: _sha(_bytes(10)),
        sizeBytes: 10,
      );
      expect(conflicting.isErr, isTrue);
      expect(conflicting.failureOrNull?.code, FailureCode.conflict);
    });

    test('跨账号隔离：配额、资产 ID 空间与删除互不影响', () async {
      final clock = FakeClock(DateTime.utc(2026, 12, 21, 12));
      final service = VrmAssetService(
        store: InMemoryVrmAssetStore(clock: clock),
        policy: _Policy(),
        clock: clock,
        quota: const VrmAssetQuota(
          maxModelBytes: 1024 * 1024,
          maxAssetsPerOwner: 1,
          maxBytesPerOwner: 8 * 1024 * 1024,
          draftTtl: Duration(hours: 1),
        ),
      );
      final data = _bytes(1024);
      await _uploadComplete(
        service,
        ownerId: 'owner_a',
        assetId: 'same',
        data: data,
      );
      expect(
        (await service.create(ownerId: 'owner_a', assetId: 'other')).isErr,
        isTrue,
      );

      // B 不被 A 的配额/占用影响，可使用相同 assetId。
      await _uploadComplete(
        service,
        ownerId: 'owner_b',
        assetId: 'same',
        data: data,
      );
      expect((await service.list('owner_a')).value, hasLength(1));
      expect((await service.list('owner_b')).value, hasLength(1));
      expect(
        (await service.download(
          viewerId: 'owner_b',
          ownerId: 'owner_a',
          assetId: 'same',
        )).failureOrNull?.code,
        FailureCode.notFound,
      );
      await service.delete('owner_a', 'same');
      expect(
        (await service.download(
          viewerId: 'owner_b',
          ownerId: 'owner_b',
          assetId: 'same',
        )).isOk,
        isTrue,
      );
      // 重启（新服务共享存储）后配额仍按账号独立计算。
      expect(
        (await service.create(ownerId: 'owner_a', assetId: 'again')).isOk,
        isTrue,
      );
    });

    test('重启回收过期残片后释放配额', () async {
      final clock = FakeClock(DateTime.utc(2026, 12, 21, 12));
      final fx = await _Disk.open(clock: clock);
      addTearDown(fx.dispose);
      final service = VrmAssetService(
        store: fx.openStore(),
        policy: _Policy(),
        clock: clock,
        quota: const VrmAssetQuota(
          maxModelBytes: 1024 * 1024,
          maxAssetsPerOwner: 1,
          maxBytesPerOwner: 4 * 1024 * 1024,
          draftTtl: Duration(hours: 1),
        ),
      );
      expect(
        (await service.create(ownerId: 'a', assetId: 'stale')).isOk,
        isTrue,
      );
      expect(
        (await service.uploadChunk(
          ownerId: 'a',
          assetId: 'stale',
          index: 0,
          bytes: _bytes(1024),
        )).isOk,
        isTrue,
      );
      clock.advance(const Duration(hours: 2));
      final restarted = VrmAssetService(
        store: fx.openStore(),
        policy: _Policy(),
        clock: clock,
        quota: const VrmAssetQuota(
          maxModelBytes: 1024 * 1024,
          maxAssetsPerOwner: 1,
          maxBytesPerOwner: 4 * 1024 * 1024,
          draftTtl: Duration(hours: 1),
        ),
      );
      final recovered = await restarted.recover();
      expect(recovered.value.expiredDrafts, 1);
      expect(File('${fx.root.path}/a/stale.part').existsSync(), isFalse);
      expect(
        (await restarted.create(ownerId: 'a', assetId: 'fresh')).isOk,
        isTrue,
      );
    });
  });

  group('好友可见性与撤权', () {
    test('activation and deletion serialize in either order', () async {
      final clock = FakeClock(DateTime.utc(2026, 12, 21));
      final fx = await _Disk.open(clock: clock);
      addTearDown(fx.dispose);
      final store = fx.openStore();
      final registry = SqliteAvatarRegistry(database: fx.db, clock: clock);
      final service = VrmAssetService(
        store: store,
        policy: _Policy(),
        clock: clock,
      );
      final data = _bytes(128);
      for (final owner in ['owner_a', 'owner_b']) {
        await _uploadComplete(
          service,
          ownerId: owner,
          assetId: 'm',
          data: data,
        );
        final profile = (await registry.register(
          ownerId: owner,
          deviceId: 'device',
          kind: AvatarKind.vrm,
          modelId: _sha(data),
        )).value;
        Future<Result<AvatarProfile>> enable() => registry.enable(
          ownerId: owner,
          deviceId: 'device',
          avatarId: profile.avatarId,
          expectedRevision: 1,
        );
        if (owner == 'owner_a') {
          final activation = enable();
          final deletion = service.delete(owner, 'm');
          expect((await activation).isOk, isTrue);
          expect((await deletion).isErr, isTrue);
          expect((await store.readBytes(owner, 'm')).valueOrNull, data);
        } else {
          expect((await service.delete(owner, 'm')).isOk, isTrue);
          expect((await enable()).isErr, isTrue);
          await service.delete(owner, 'm');
          await service.recover();
          expect((await fx.openStore().ownerBytes(owner)).value, 0);
          expect((await registry.active(owner, 'device')).isErr, isTrue);
        }
      }
    });

    test('abort draft is idempotent and preserves a completed asset', () async {
      final clock = FakeClock(DateTime.utc(2026, 12, 21));
      final fx = await _Disk.open(clock: clock);
      addTearDown(fx.dispose);
      final store = fx.openStore();
      final service = VrmAssetService(
        store: store,
        policy: _Policy(),
        clock: clock,
      );
      final data = _bytes(128);
      await service.create(ownerId: 'a', assetId: 'm');
      await service.uploadChunk(
        ownerId: 'a',
        assetId: 'm',
        index: 0,
        bytes: data,
      );
      final cancel = service.abortDraft('a', 'm');
      final late = service.complete(
        ownerId: 'a',
        assetId: 'm',
        sha256: _sha(data),
        sizeBytes: data.length,
      );
      expect((await cancel).isOk, isTrue);
      expect((await late).isErr, isTrue);
      expect((await service.abortDraft('a', 'm')).isOk, isTrue);
      expect((await store.ownerCount('a')).value, 0);
      await _uploadComplete(service, ownerId: 'a', assetId: 'm', data: data);
      await service.abortDraft('a', 'm');
      expect((await store.ownerBytes('a')).value, data.length);
      expect((await store.readBytes('a', 'm')).valueOrNull, data);
    });

    test('published asset rejects concurrent writes across restart', () async {
      final clock = FakeClock(DateTime.utc(2026, 12, 21));
      final fx = await _Disk.open(clock: clock);
      addTearDown(fx.dispose);
      final data = _bytes(_chunk);
      for (final store in <VrmAssetStore>[
        InMemoryVrmAssetStore(clock: clock),
        fx.openStore(),
      ]) {
        final service = VrmAssetService(
          store: store,
          policy: _Policy(),
          clock: clock,
        );
        await service.create(ownerId: 'a', assetId: 'm');
        await service.uploadChunk(
          ownerId: 'a',
          assetId: 'm',
          index: 0,
          bytes: data,
        );
        final finish = service.complete(
          ownerId: 'a',
          assetId: 'm',
          sha256: _sha(data),
          sizeBytes: data.length,
        );
        final late = service.uploadChunk(
          ownerId: 'a',
          assetId: 'm',
          index: 1,
          bytes: [7],
        );
        expect((await finish).isOk, isTrue);
        expect((await late).isErr, isTrue);
        expect(
          (await store.writeChunk(
            ownerId: 'a',
            assetId: 'm',
            index: 1,
            bytes: [7],
          )).isErr,
          isTrue,
        );
        final reopened = store is InMemoryVrmAssetStore
            ? store
            : fx.openStore();
        await reopened.recover(
          now: clock.now(),
          draftTtl: const Duration(days: 1),
        );
        final bytes = (await reopened.readBytes('a', 'm')).valueOrNull!;
        expect(bytes.length, data.length);
        expect(_sha(bytes), _sha(data));
        expect((await reopened.ownerBytes('a')).value, data.length);
      }
    });
    test(
      'indoor projection isolates viewers and clears only the private model',
      () async {
        final clock = FakeClock(DateTime.utc(2026, 12, 21));
        final fx = await _Disk.open(clock: clock);
        addTearDown(fx.dispose);
        final store = fx.openStore();
        final policy = _Policy();
        final service = VrmAssetService(
          store: store,
          policy: policy,
          clock: clock,
        );
        for (final owner in ['alice', 'bob']) {
          policy.befriend('viewer', owner);
          await _uploadComplete(
            service,
            ownerId: owner,
            assetId: 'm',
            data: _bytes(128),
          );
        }
        final digest = (await store.get('alice', 'm')).valueOrNull!.sha256;
        Future<Map<String, Object>?> project(String viewer, String owner) =>
            service.roomModel(
              viewerId: viewer,
              ownerId: owner,
              activeModelId: digest,
            );
        expect((await project('viewer', 'alice'))?['assetId'], 'm');
        expect(await project('stranger', 'alice'), isNull);
        final other = await project('viewer', 'bob');
        expect(other, isNotNull);
        await service.setVisibility('alice', 'm', VrmVisibility.private);
        expect(await project('viewer', 'alice'), isNull);
        expect(await project('viewer', 'bob'), other);
        expect((await store.ownerBytes('alice')).value, 128);
      },
    );
    test('跨块持有、取消、重启与并发回收', () async {
      final clock = FakeClock(DateTime.utc(2026, 12, 21));
      final fx = await _Disk.open(clock: clock);
      addTearDown(fx.dispose);
      final store = fx.openStore();
      VrmAssetService open() =>
          VrmAssetService(store: store, policy: _Policy(), clock: clock);
      var service = open();
      final bytes = _bytes(_chunk + 1);
      await _uploadComplete(service, ownerId: 'a', assetId: 'm', data: bytes);
      Future<Result<VrmDownloadedChunk>> read(
        int index, {
        bool cancel = false,
      }) => service.downloadChunk(
        ownerId: 'a',
        viewerId: 'a',
        assetId: 'm',
        index: index,
        transfer: 'export',
        cancel: cancel,
      );
      expect((await read(0)).isOk, isTrue);
      expect((await service.delete('a', 'm')).isErr, isTrue);
      expect((await store.ownerBytes('a')).value, bytes.length);
      await read(0, cancel: true);
      expect((await read(1)).isErr, isTrue);
      await read(0);
      expect((await read(5)).isErr, isTrue);
      expect((await read(1)).isErr, isTrue);
      await read(0);
      service = open();
      expect((await read(1)).isErr, isTrue);
      await read(0);
      expect((await read(1)).isOk, isTrue);
      await fx.db.query('''INSERT INTO world_avatars
        (avatar_id, owner_id, device_id, kind, model_id, profile_rev, updated_at)
        SELECT 'active', owner_id, 'device', 'vrm', sha256, 1, updated_at
        FROM vrm_assets WHERE owner_id = 'a' AND asset_id = 'm' ''');
      await fx.db.query(
        "INSERT INTO world_avatar_active VALUES ('a','device','active',1)",
      );
      expect((await service.delete('a', 'm')).isErr, isTrue);
      expect((await store.ownerBytes('a')).value, bytes.length);
      await fx.db.query("DELETE FROM world_avatar_active WHERE owner_id = 'a'");
      final results = await Future.wait(
        List.generate(4, (_) => service.delete('a', 'm')),
      );
      expect(results.every((r) => r.isOk), isTrue);
      expect((await store.ownerBytes('a')).value, 0);
    });
    test('读取前/传输中/重启后：好友开关、解除好友、拉黑、重新授权即时生效', () async {
      final clock = FakeClock(DateTime.utc(2026, 12, 21, 12));
      final fx = await _Disk.open(clock: clock);
      addTearDown(fx.dispose);
      final policy = _Policy();
      final service = VrmAssetService(
        store: fx.openStore(),
        policy: policy,
        clock: clock,
      );
      final data = _bytes(_chunk * 2 + 300);
      await _uploadComplete(
        service,
        ownerId: 'owner_a',
        assetId: 'm',
        data: data,
      );

      Future<Result<VrmDownloadedChunk>> chunk(String viewer, int index) =>
          service.downloadChunk(
            viewerId: viewer,
            ownerId: 'owner_a',
            assetId: 'm',
            index: index,
          );

      // 读取前：非好友 404，不泄露存在性。
      expect(
        (await chunk('friend_b', 0)).failureOrNull?.code,
        FailureCode.notFound,
      );
      policy.befriend('friend_b', 'owner_a');
      final first = await chunk('friend_b', 0);
      expect(first.isOk, isTrue);
      expect(first.value.bytes, data.sublist(0, _chunk));

      // 传输中解除好友：后续分块立即停止分发。
      policy.unfriend('friend_b', 'owner_a');
      expect(
        (await chunk('friend_b', 1)).failureOrNull?.code,
        FailureCode.notFound,
      );
      expect(
        (await service.download(
          viewerId: 'friend_b',
          ownerId: 'owner_a',
          assetId: 'm',
        )).failureOrNull?.code,
        FailureCode.notFound,
      );

      // 重新授权好友：恢复读取。
      policy.befriend('friend_b', 'owner_a');
      expect((await chunk('friend_b', 1)).isOk, isTrue);
      expect((await chunk('friend_b', 2)).isOk, isTrue);

      // 传输中拉黑（主人拉黑访问者，任一方向都生效）。
      expect((await chunk('friend_b', 0)).isOk, isTrue);
      policy.block('owner_a', 'friend_b');
      expect(
        (await chunk('friend_b', 1)).failureOrNull?.code,
        FailureCode.notFound,
      );
      // 解除拉黑但未恢复好友关系：仍不可读。
      policy.unblock('owner_a', 'friend_b');
      policy.unfriend('friend_b', 'owner_a');
      expect(
        (await chunk('friend_b', 0)).failureOrNull?.code,
        FailureCode.notFound,
      );
      policy.befriend('friend_b', 'owner_a');
      expect((await chunk('friend_b', 2)).isOk, isTrue);

      // 可见性切私有：读取中即时 404，切回好友可见后恢复。
      expect((await chunk('friend_b', 0)).isOk, isTrue);
      await service.setVisibility('owner_a', 'm', VrmVisibility.private);
      expect(
        (await chunk('friend_b', 1)).failureOrNull?.code,
        FailureCode.notFound,
      );
      await service.setVisibility('owner_a', 'm', VrmVisibility.friends);
      expect((await chunk('friend_b', 2)).isOk, isTrue);

      // 重启后：未重新授权仍不可读，不能靠新进程绕过授权。
      policy.unfriend('friend_b', 'owner_a');
      final restarted = VrmAssetService(
        store: fx.openStore(),
        policy: policy,
        clock: clock,
      );
      expect(
        (await restarted.downloadChunk(
          viewerId: 'friend_b',
          ownerId: 'owner_a',
          assetId: 'm',
          index: 0,
        )).failureOrNull?.code,
        FailureCode.notFound,
      );
      policy.befriend('friend_b', 'owner_a');
      expect(
        (await restarted.downloadChunk(
          viewerId: 'friend_b',
          ownerId: 'owner_a',
          assetId: 'm',
          index: 0,
        )).isOk,
        isTrue,
      );

      // 主人始终可读自己的资产；删除后立即 404。
      expect((await chunk('owner_a', 0)).isOk, isTrue);
      await restarted.delete('owner_a', 'm');
      expect(
        (await chunk('friend_b', 0)).failureOrNull?.code,
        FailureCode.notFound,
      );
      expect(
        (await chunk('owner_a', 0)).failureOrNull?.code,
        FailureCode.notFound,
      );
    });
  });

  group('1/16/64 MiB 端到端', () {
    for (final mib in const [1, 16, 64]) {
      test('限速分片上传与逐块读取：$mib MiB 字节数与摘要一致', () async {
        final clock = FakeClock(DateTime.utc(2026, 12, 21, 12));
        final fx = await _Disk.open(clock: clock);
        addTearDown(fx.dispose);
        final service = VrmAssetService(
          store: fx.openStore(),
          policy: _Policy(),
          clock: clock,
        );
        final total = mib * 1024 * 1024;
        final chunkCount = (total + _chunk - 1) ~/ _chunk;
        final assetId = 'model-$mib';
        expect(
          (await service.create(ownerId: 'owner_big', assetId: assetId)).isOk,
          isTrue,
        );

        final uploadSink = _DigestSink();
        final uploadDigest = sha256.startChunkedConversion(uploadSink);
        for (var index = 0; index < chunkCount; index++) {
          final start = index * _chunk;
          final length = min(_chunk, total - start);
          final bytes = _largeChunk(index, length);
          uploadDigest.add(bytes);
          final written = await service.uploadChunk(
            ownerId: 'owner_big',
            assetId: assetId,
            index: index,
            bytes: bytes,
          );
          expect(
            written.isOk,
            isTrue,
            reason: 'chunk $index: ${written.failureOrNull}',
          );
          // 限速：每片之间让出，模拟慢速上传并保持逐片落盘。
          await Future<void>.delayed(const Duration(milliseconds: 1));
        }
        uploadDigest.close();
        final expectedSha = uploadSink.digest.toString();

        final completed = await service.complete(
          ownerId: 'owner_big',
          assetId: assetId,
          sha256: expectedSha,
          sizeBytes: total,
        );
        expect(completed.isOk, isTrue, reason: '${completed.failureOrNull}');
        expect(completed.value.sha256, expectedSha);
        expect(completed.value.sizeBytes, total);

        final readSink = _DigestSink();
        final readDigest = sha256.startChunkedConversion(readSink);
        for (var index = 0; index < chunkCount; index++) {
          final start = index * _chunk;
          final length = min(_chunk, total - start);
          final read = await service.downloadChunk(
            viewerId: 'owner_big',
            ownerId: 'owner_big',
            assetId: assetId,
            index: index,
          );
          expect(
            read.isOk,
            isTrue,
            reason: 'read $index: ${read.failureOrNull}',
          );
          final chunk = read.value;
          expect(chunk.offset, start);
          expect(chunk.chunkCount, chunkCount);
          expect(chunk.totalBytes, total);
          expect(chunk.bytes, _largeChunk(index, length));
          readDigest.add(chunk.bytes);
        }
        readDigest.close();
        expect(readSink.digest.toString(), expectedSha);
        expect((await service.list('owner_big')).value.single.sizeBytes, total);
      }, timeout: const Timeout(Duration(minutes: 3)));
    }
  });
}
