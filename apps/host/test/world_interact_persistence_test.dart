/// R3/W5 交互物 SQLite 持久化/并发：913–915 表结构、抢座只一人（human/AI、
/// 同槽唯一索引）、命令幂等跨重开、落点持久化、controlGen 断线释放、
/// 租约过期、回执清理、撤权清场、跨空间隔离。
library;

import 'dart:io';

import 'package:jingyu_host/src/world/interact_service.dart';
import 'package:jingyu_host/src/world/presence.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

import 'world_interact_test_support.dart';

const _owner = ownerPhone;
const _guest = guestPhone;

Future<void> _placeAll(InteractSqliteWorld w) async {
  await w.place('owner_b', 'owner_b', 'owner_b', 0.9, -4.5);
  await w.place('guest1', 'villa_guest', 'owner_b', 0.9, -4.3);
}

Future<List<Map<String, Object?>>> _activeClaims(InteractSqliteWorld w, {String? objectId}) => w.db.query(
  'SELECT * FROM world_interaction_leases WHERE released_at IS NULL${objectId != null ? ' AND object_id = ?' : ''}',
  objectId == null ? const [] : [objectId],
);

void main() {
  late Directory dir;
  late InteractSqliteWorld w;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('w5-interact-');
    w = await InteractSqliteWorld.open('${dir.path}/host.sqlite');
  });

  tearDown(() async {
    await w.close();
    await dir.delete(recursive: true);
  });

  test('迁移 913–918：表名与 slot/控制代次/行程/拜访暂停列齐全', () async {
    final tables = await w.db.query(
      "SELECT name FROM sqlite_master WHERE type='table' AND name IN "
      "('world_object_state','world_interaction_leases','world_command_receipts',"
      "'world_journeys','world_space_runtime')",
    );
    expect(tables, hasLength(5));
    final versions = await w.db.query(
      'SELECT version FROM schema_migrations WHERE version BETWEEN 913 AND 918 ORDER BY version',
    );
    expect(versions.map((r) => r['version']), [913, 914, 915, 916, 917, 918]);
    final claimCols = await w.db.query('PRAGMA table_info(world_interaction_leases)');
    final names = claimCols.map((r) => r['name']).toSet();
    expect(names, containsAll(<String>{
      'lease_id',
      'space_id',
      'object_id',
      'slot_id',
      'resident_id',
      'action_id',
      'host_epoch',
      'control_gen',
      'expires_ms',
    }));
    final journeyCols = await w.db.query('PRAGMA table_info(world_journeys)');
    expect(journeyCols.map((r) => r['name']), containsAll(<String>{
      'direction',
      'active_ms',
      'checkpoint_id',
      'visit_id',
    }));
    final visitCols = await w.db.query('PRAGMA table_info(world_visits)');
    expect(visitCols.map((r) => r['name']), containsAll(<String>{
      'expires_at',
      'last_seen_at',
      'ended_reason',
      'invitation_token',
      'paused_at',
      'paused_until',
    }));
    final indexes = await w.db.query(
      "SELECT name FROM sqlite_master WHERE type='index' AND name IN "
      "('ux_world_interaction_leases_slot','ux_world_journeys_active_resident')",
    );
    expect(indexes, hasLength(2));
  });

  test('抢座只一人（两账号并发 seat.sit）：恰一成功一 409 seat_occupied，DB 仅一条 active claim', () async {
    await _placeAll(w);
    await w.visit('guest1', 'owner_b');
    final results = await Future.wait([
      w.command(_owner, 'owner_b', 'seat.sit', 'furn:LivingArmchair', commandId: 'c-owner'),
      w.command(_guest, 'owner_b', 'seat.sit', 'furn:LivingArmchair', commandId: 'c-guest'),
    ]);
    final ok = results.where((r) => r.status == 200).toList();
    final failed = results.where((r) => r.status != 200).toList();
    expect(ok, hasLength(1), reason: results.map((r) => '${r.status}:${r.json}').join(' | '));
    expect(failed, hasLength(1));
    expect(failed.single.status, 409);
    expect((failed.single.json! as Map<String, Object?>)['reason'], 'seat_occupied');
    final claims = await _activeClaims(w, objectId: 'furn:LivingArmchair');
    expect(claims, hasLength(1));
    expect(claims.single['slot_id'], '0');
    expect(claims.single['object_id'], 'furn:LivingArmchair');
    expect(claims.single['host_epoch'], w.sync.epoch);
    final objects = await w.db.query(
      'SELECT state, revision FROM world_object_state WHERE space_id = ? AND object_id = ?',
      ['owner_b', 'furn:LivingArmchair'],
    );
    expect(objects.single['state'], 'occupied');
    expect(objects.single['revision'], 1);
  });

  test('human 与 AI actor 共用同一服务：恰一成功一 409，唯一索引兜底', () async {
    await w.place('owner_b', 'owner_b', 'owner_b', 0.9, -4.5);
    await w.place('ai_study', 'owner_b', 'owner_b', 0.9, -4.3);
    const aiActor = InteractActor(kind: 'ai', id: 'ai_study');
    const humanActor = InteractActor(kind: 'account', id: 'owner_b', deviceId: 'owner-phone');
    final results = await Future.wait([
      w.interact.handleCommand(
        spaceId: 'owner_b',
        actor: humanActor,
        commandId: 'human-race',
        action: 'seat.sit',
        objectId: 'furn:LivingArmchair',
        hostEpoch: w.sync.epoch,
      ),
      w.interact.handleCommand(
        spaceId: 'owner_b',
        actor: aiActor,
        commandId: 'ai-race',
        action: 'seat.sit',
        objectId: 'furn:LivingArmchair',
        hostEpoch: w.sync.epoch,
      ),
    ]);
    expect(results.where((r) => r.isOk), hasLength(1));
    expect(results.where((r) => !r.isOk), hasLength(1));
    expect(results.where((r) => !r.isOk).single.json['reason'], 'seat_occupied');
    expect(await _activeClaims(w, objectId: 'furn:LivingArmchair'), hasLength(1));
  });

  test('命令幂等跨重开：同 commandId 返回 duplicate；异 body command_reused；落点跨重开仍在', () async {
    await w.place('owner_b', 'owner_b', 'owner_b', 0.9, -4.5);
    final toggle = await w.command(_owner, 'owner_b', 'light.toggle', 'light:ldk:ceiling', commandId: 'l1');
    expect(toggle.status, 200);
    expect((toggle.json! as Map<String, Object?>)['state'], 'off');

    // 放置植物（持久化落点）。
    await w.place('owner_b', 'owner_b', 'owner_b', 3.0, -5.6, cellId: 'tea');
    final pick = await w.command(_owner, 'owner_b', 'item.pick', 'furn:PlantTea', commandId: 'p1');
    expect(pick.status, 200, reason: '${pick.json}');
    final place = await w.command(
      _owner,
      'owner_b',
      'item.place',
      'furn:PlantTea',
      commandId: 'p2',
      target: const {'x': 3.6, 'z': -6.2},
    );
    expect(place.status, 200, reason: '${place.json}');

    // 重开 DB + 新模块（不执行启动恢复：回执/对象/claim 应原样保留）。
    await w.close();
    w = await InteractSqliteWorld.open('${dir.path}/host.sqlite', clock: w.clock);
    final replay = await w.command(_owner, 'owner_b', 'light.toggle', 'light:ldk:ceiling', commandId: 'l1');
    expect(replay.status, 200);
    expect((replay.json! as Map<String, Object?>)['duplicate'], isTrue);
    expect((replay.json! as Map<String, Object?>)['state'], 'off');
    expect((replay.json! as Map<String, Object?>)['objectRevision'], 1);
    final reused = await w.command(_owner, 'owner_b', 'light.toggle', 'light:tea:ceiling', commandId: 'l1');
    expect(reused.status, 409);
    expect((reused.json! as Map<String, Object?>)['reason'], 'command_reused');

    final placed = await w.db.query(
      'SELECT state, room_id, x, z FROM world_object_state WHERE space_id = ? AND object_id = ?',
      ['owner_b', 'furn:PlantTea'],
    );
    expect(placed.single['state'], 'placed');
    expect(placed.single['room_id'], 'tea');
    expect(placed.single['x'], closeTo(3.6, 1e-9));
    expect(placed.single['z'], closeTo(-6.2, 1e-9));
  });

  test('controlGen：当前代次关闭立即释放并回站点；旧代次关闭忽略；新连接先撤旧租约', () async {
    await w.place('owner_b', 'owner_b', 'owner_b', 0.9, -4.5);
    final gen1 = w.sync.onConnectionOpened(accountId: 'owner_b', deviceId: 'owner-phone');
    expect(gen1, 1);
    await w.sync.pendingConnectionTasks;
    final sit = await w.command(_owner, 'owner_b', 'seat.sit', 'furn:LivingArmchair', commandId: 'c1');
    expect(sit.status, 200, reason: '${sit.json}');
    final claims = await _activeClaims(w, objectId: 'furn:LivingArmchair');
    expect(claims.single['control_gen'], 1);
    expect(claims.single['host_epoch'], w.sync.epoch);

    // 旧代次关闭（不存在/过期代次）→ 0 行。
    w.sync.onConnectionClosed(accountId: 'owner_b', deviceId: 'owner-phone', controlGen: 0);
    await w.sync.pendingConnectionTasks;
    expect(await _activeClaims(w, objectId: 'furn:LivingArmchair'), hasLength(1));

    // 当前代次关闭：立即释放并回站点。
    w.sync.onConnectionClosed(accountId: 'owner_b', deviceId: 'owner-phone', controlGen: 1);
    await w.sync.pendingConnectionTasks;
    expect(await _activeClaims(w, objectId: 'furn:LivingArmchair'), isEmpty);
    final row = await w.db.query(
      'SELECT state FROM world_object_state WHERE space_id = ? AND object_id = ?',
      ['owner_b', 'furn:LivingArmchair'],
    );
    expect(row.single['state'], 'available');
    final record = (await w.presence.record('owner_b')).value;
    expect(record.motion, PresenceMotion.idle);
    expect(record.position.z, isNot(closeTo(-5.7, 0.01)));

    // 新连接先撤旧租约（superseded）。
    final gen2 = w.sync.onConnectionOpened(accountId: 'owner_b', deviceId: 'owner-phone');
    expect(gen2, 2);
    await w.sync.pendingConnectionTasks;
    final sit2 = await w.command(_owner, 'owner_b', 'seat.sit', 'furn:LivingArmchair', commandId: 'c2');
    expect(sit2.status, 200, reason: '${sit2.json}');
    final gen3 = w.sync.onConnectionOpened(accountId: 'owner_b', deviceId: 'owner-phone');
    expect(gen3, 3);
    await w.sync.pendingConnectionTasks;
    expect(await _activeClaims(w, objectId: 'furn:LivingArmchair'), isEmpty);
  });

  test('无心跳 6s 后 tick 释放；heartbeat 保留；回执 TTL 清理', () async {
    await w.place('owner_b', 'owner_b', 'owner_b', 0.9, -4.5);
    final sit = await w.command(_owner, 'owner_b', 'seat.sit', 'furn:LivingArmchair', commandId: 'h1');
    expect(sit.status, 200, reason: '${sit.json}');
    final claimId = (sit.json! as Map<String, Object?>)['claimId']! as String;

    // 心跳续租。
    w.clock.advance(const Duration(seconds: 4));
    final hb = await w.call(
      'POST',
      '/api/v1/world/spaces/owner_b/interactions/heartbeat',
      principal: _owner,
      body: {'claimIds': [claimId]},
    );
    expect(hb.status, 200, reason: '${hb.json}');
    expect(((hb.json! as Map<String, Object?>)['claims']! as List), hasLength(1));
    // 再 3s（共 7s）：租约仍在（hb 续到 +6s）。
    w.clock.advance(const Duration(seconds: 3));
    await w.module.tick();
    expect(await _activeClaims(w, objectId: 'furn:LivingArmchair'), hasLength(1));
    // 再过 4s（租约失效）：tick 释放。
    w.clock.advance(const Duration(seconds: 4));
    await w.module.tick();
    expect(await _activeClaims(w, objectId: 'furn:LivingArmchair'), isEmpty);

    // 回执 TTL：10 分钟后 tick 清理。
    w.clock.advance(const Duration(minutes: 10, seconds: 1));
    await w.module.tick();
    final receipts = await w.db.query('SELECT COUNT(*) AS c FROM world_command_receipts');
    expect(receipts.single['c'], 0);
    // 过期回执不再 duplicate（重新执行）。
    final replay = await w.command(_owner, 'owner_b', 'light.toggle', 'light:ldk:ceiling', commandId: 'h1');
    expect(replay.status, 200);
    expect((replay.json! as Map<String, Object?>)['duplicate'], isNull);
  });

  test('撤邀/拉黑立即撤权并清场：claim 释放、回执清理、旧命令重放不再生效', () async {
    await _placeAll(w);
    await w.visit('guest1', 'owner_b');
    final sit = await w.command(_guest, 'owner_b', 'seat.sit', 'furn:LivingArmchair', commandId: 'g1');
    expect(sit.status, 200, reason: '${sit.json}');

    // 撤邀（DELETE）：保留独立小院拜访由 presence 决定；claim 与回执清场。
    final revoked = await w.call(
      'DELETE',
      '/api/v1/world/spaces/owner_b/invitations/guest1',
      principal: _owner,
    );
    expect(revoked.status, 200);
    expect(await _activeClaims(w, objectId: 'furn:LivingArmchair'), isEmpty);
    final receipts = await w.db.query(
      "SELECT COUNT(*) AS c FROM world_command_receipts WHERE account_id = 'guest1'",
    );
    expect(receipts.single['c'], 0);
    // 旧命令重放：不再返回 duplicate，且无权。
    final replay = await w.command(_guest, 'owner_b', 'seat.sit', 'furn:LivingArmchair', commandId: 'g1');
    expect(replay.status, 403);

    // 拉黑：访客重连被拒（enterHome fail-closed）。
    w.policy.block('guest1', 'owner_b');
    final denied = await w.enter(_guest, 'owner_b');
    expect(denied.status, 403);
    expect((denied.json! as Map<String, Object?>)['reason'], 'blocked');
  });

  test('跨空间隔离：同一对象在两个空间各自占用/释放；非 owner/未授权 403', () async {
    await _placeAll(w);
    await w.place('owner_c', 'owner_c', 'owner_c', 0.9, -4.5);
    final first = await w.command(_owner, 'owner_b', 'seat.sit', 'furn:LivingArmchair', commandId: 'b1');
    expect(first.status, 200, reason: '${first.json}');
    final second = await w.command(ownerCPhone, 'owner_c', 'seat.sit', 'furn:LivingArmchair', commandId: 'c1');
    expect(second.status, 200, reason: '${second.json}');
    expect(await _activeClaims(w), hasLength(2));
    final denied = await w.command(ownerCPhone, 'owner_b', 'seat.sit', 'furn:LivingArmchair', commandId: 'c2');
    expect(denied.status, 403);
    expect((denied.json! as Map<String, Object?>)['reason'], 'indoor_requires_invitation');
    final noAuth = await w.command(_guest, 'owner_c', 'seat.sit', 'furn:LivingArmchair', commandId: 'g1');
    expect(noAuth.status, 403);
  });

  test('快照/事件：occupiedBySelf 按观看者计算，事件 actorId 脱敏为 spaceId', () async {
    await _placeAll(w);
    await w.visit('guest1', 'owner_b');
    // 先订阅再操作：事件在订阅后才可投递；tick 后才收敛新快照。
    await w.enter(_owner, 'owner_b');
    await w.enter(_guest, 'owner_b');
    final sit = await w.command(_owner, 'owner_b', 'seat.sit', 'furn:LivingArmchair', commandId: 'c1');
    expect(sit.status, 200, reason: '${sit.json}');
    await w.module.tick();
    final ownerFrames = w.sink.snapshots('owner_b', 'owner_b');
    expect(ownerFrames, isNotEmpty);
    final ownerObjects = ownerFrames.last.objects;
    final chair = ownerObjects.firstWhere((o) => o['objectId'] == 'furn:LivingArmchair');
    expect(chair['state'], 'occupied');
    expect(chair['occupiedBySelf'], isTrue);
    expect(chair.containsKey('residentId'), isFalse);
    final guestObjects = w.sink.snapshots('guest1', 'owner_b').last.objects;
    expect(guestObjects.firstWhere((o) => o['objectId'] == 'furn:LivingArmchair').containsKey('occupiedBySelf'), isFalse);
    final seatEvents = w.sink.delivered
        .where(
          (d) =>
              d.accountId == 'owner_b' &&
              d.frame is WorldEventFrame &&
              (d.frame as WorldEventFrame).kind == 'seat.occupied',
        )
        .map((d) => d.frame as WorldEventFrame)
        .toList();
    expect(seatEvents, hasLength(1));
    expect(seatEvents.single.actorId, 'owner_b');
    expect(seatEvents.single.objectId, 'furn:LivingArmchair');
    expect(seatEvents.single.objectRevision, 1);
  });
}
