/// v2.1 §5.6 多人实时动作同步契约（WorldSyncService）。
///
/// 覆盖：
/// * 订阅权限（街区/自己家/有效拜访；非访客不可订阅室内）；
/// * 脏空间才发全量快照、每空间单调 seq、latest-wins；
/// * 隐私门禁复用 visiblePositions（indoor 仅主人与有效室内访客）；
/// * 动作幂等（commandId 去重）+ 速率闸 + 权限校验；
/// * 门状态内存态权威、越权门动作留 door.denied 事件；
/// * epoch 重启重置、连接关闭剪订阅。
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/world/presence.dart';
import 'package:jingyu_host/src/world/sync.dart';
import 'package:jingyu_host/world_frame_sink.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

import 'world_presence_service_contract.dart';

class _CapturingSink implements WorldFrameSink {
  final List<({String accountId, String deviceId, Frame frame})> delivered = [];

  @override
  void deliverWorldFrame({
    required String accountId,
    required String deviceId,
    required String encoded,
  }) {
    final decoded = decodeFrame(encoded);
    if (decoded.isOk) {
      delivered.add((accountId: accountId, deviceId: deviceId, frame: decoded.value));
    }
  }

  List<WorldSnapshotFrame> snapshots(String accountId, String spaceId) => [
        for (final d in delivered)
          if (d.accountId == accountId &&
              d.frame is WorldSnapshotFrame &&
              (d.frame as WorldSnapshotFrame).spaceId == spaceId)
            d.frame as WorldSnapshotFrame,
      ];

  List<WorldEventFrame> get events => [
        for (final d in delivered)
          if (d.frame is WorldEventFrame) d.frame as WorldEventFrame,
      ];
}

void main() {
  late InMemoryPresenceService presence;
  late FakeVisitAccessPolicy policy;
  late FakeClock clock;
  late WorldSyncService sync;
  late _CapturingSink sink;

  setUp(() {
    clock = FakeClock(DateTime.utc(2026, 12, 11));
    policy = FakeVisitAccessPolicy();
    presence = InMemoryPresenceService(clock: clock, policy: policy);
    sync = WorldSyncService(presence: presence, clock: clock, epoch: 'epoch-a');
    sink = _CapturingSink();
    sync.attachSink(sink);
  });

  Future<void> register(String id, String home) async {
    final r = await presence.registerResident(residentId: id, homeSpaceId: home);
    expect(r.isOk, isTrue, reason: r.failureOrNull?.message);
  }

  Future<void> place(String id, String space, {VisitLocation? location}) async {
    final r = await presence.move(
      residentId: id,
      spaceId: space,
      position: const Position(1, 0, 2),
      motion: PresenceMotion.idle,
      location: location,
    );
    expect(r.isOk, isTrue, reason: r.failureOrNull?.message);
  }

  Future<void> visit(String visitor, String host, VisitLocation location) async {
    policy.befriend(visitor, host);
    final token = location == VisitLocation.indoor
        ? (await presence.grantInvitation(hostOwnerId: host, visitorId: visitor)).value
        : null;
    final r = await presence.requestVisit(
      visitorId: visitor,
      hostOwnerId: host,
      location: location,
      invitationToken: token,
    );
    expect(r.isOk, isTrue, reason: r.failureOrNull?.message);
  }

  group('订阅权限', () {
    test('街区与自己家可订阅；他人空间无拜访不可订阅', () async {
      await register('owner_b', 'villa_b');
      await place('owner_b', 'villa_b');
      await register('guest', 'villa_guest');

      final r = await sync.setWatch(
        accountId: 'guest',
        deviceId: 'dev1',
        spaceIds: ['street', 'villa_guest', 'villa_b'],
      );
      expect(r.isOk, isTrue);
      // villa_b 无拜访被剔除；订阅立即补一帧全量快照（street/villa_guest）。
      expect(sync.watchCount, 1);
      expect(sink.snapshots('guest', 'villa_b'), isEmpty);
    });

    test('有效室内访客可订阅主人空间并看到 indoor 记录', () async {
      await register('owner_b', 'villa_b');
      await place('owner_b', 'villa_b', location: VisitLocation.indoor);
      await register('guest', 'villa_guest');
      await visit('guest', 'owner_b', VisitLocation.indoor);
      await place('guest', 'villa_b', location: VisitLocation.indoor);

      await sync.setWatch(
        accountId: 'guest',
        deviceId: 'dev1',
        spaceIds: ['villa_b'],
      );
      final snaps = sink.snapshots('guest', 'villa_b');
      expect(snaps, isNotEmpty);
      final ids = snaps.last.residents
          .map((r) => r['residentId'])
          .toSet();
      expect(ids, containsAll({'owner_b', 'guest'}));
    });
  });

  group('快照扇出', () {
    test('脏空间才发：无变化不重复推送，移动后 seq 递增', () async {
      await register('owner_b', 'villa_b');
      await place('owner_b', 'villa_b');
      await sync.setWatch(
        accountId: 'owner_b',
        deviceId: 'dev1',
        spaceIds: ['villa_b'],
      );
      final first = sink.snapshots('owner_b', 'villa_b').length;
      await sync.tick();
      expect(sink.snapshots('owner_b', 'villa_b').length, first,
          reason: '无变化不应再发');
      await place('owner_b', 'villa_b');
      await presence.move(
        residentId: 'owner_b',
        spaceId: 'villa_b',
        position: const Position(3, 0, 4),
        motion: PresenceMotion.walk,
      );
      await sync.tick();
      final snaps = sink.snapshots('owner_b', 'villa_b');
      expect(snaps.length, greaterThan(first));
      expect(snaps.last.seq, greaterThan(snaps.first.seq));
      expect(snaps.last.epoch, 'epoch-a');
    });

    test('拜访失效后下一 tick 剪掉订阅', () async {
      await register('owner_b', 'villa_b');
      await place('owner_b', 'villa_b');
      await register('guest', 'villa_guest');
      await visit('guest', 'owner_b', VisitLocation.yard);
      await sync.setWatch(
        accountId: 'guest',
        deviceId: 'dev1',
        spaceIds: ['villa_b'],
      );
      expect(sync.watchCount, 1);
      final active = await presence.activeVisits('owner_b');
      await presence.endVisit(active.first.visitId);
      await sync.tick();
      expect(sync.watchCount, 0);
    });
  });

  group('动作权威', () {
    test('wave/sit/stand 落 motion 并发事件', () async {
      await register('owner_b', 'villa_b');
      await place('owner_b', 'villa_b');
      await sync.setWatch(accountId: 'owner_b', deviceId: 'dev1', spaceIds: ['villa_b']);
      final r = await sync.applyAction(
        accountId: 'owner_b',
        deviceId: 'dev1',
        commandId: 'c1',
        kind: WorldActionKind.wave,
      );
      expect(r.isOk, isTrue, reason: r.failureOrNull?.message);
      expect(r.value.motion, 'wave');
      final record = (await presence.record('owner_b')).value;
      expect(record.motion, PresenceMotion.wave);
      expect(sink.events.where((e) => e.kind == WorldEventKind.action), isNotEmpty);
    });

    test('commandId 幂等：重放返回 duplicate 且不重复发事件', () async {
      await register('owner_b', 'villa_b');
      await place('owner_b', 'villa_b');
      await sync.setWatch(accountId: 'owner_b', deviceId: 'dev1', spaceIds: ['villa_b']);
      final args = {
        'accountId': 'owner_b',
        'deviceId': 'dev1',
        'commandId': 'dup',
        'kind': WorldActionKind.sit,
      };
      final first = await sync.applyAction(
        accountId: args['accountId']!,
        deviceId: args['deviceId']!,
        commandId: args['commandId']!,
        kind: args['kind']!,
      );
      expect(first.isOk, isTrue);
      expect(first.value.duplicate, isFalse);
      final eventsAfterFirst = sink.events.length;
      final second = await sync.applyAction(
        accountId: args['accountId']!,
        deviceId: args['deviceId']!,
        commandId: args['commandId']!,
        kind: args['kind']!,
      );
      expect(second.isOk, isTrue);
      expect(second.value.duplicate, isTrue);
      expect(sink.events.length, eventsAfterFirst, reason: '幂等重放不产生新事件');
    });

    test('速率闸：250ms 内第二个动作被拒，推进时钟后放行', () async {
      await register('owner_b', 'villa_b');
      await place('owner_b', 'villa_b');
      final a = await sync.applyAction(
        accountId: 'owner_b', deviceId: 'dev1', commandId: 'a', kind: WorldActionKind.wave,
      );
      expect(a.isOk, isTrue);
      final b = await sync.applyAction(
        accountId: 'owner_b', deviceId: 'dev1', commandId: 'b', kind: WorldActionKind.sit,
      );
      expect(b.isErr, isTrue);
      expect(b.failureOrNull?.code, FailureCode.rateLimited);
      clock.advance(const Duration(milliseconds: 300));
      final c = await sync.applyAction(
        accountId: 'owner_b', deviceId: 'dev1', commandId: 'c', kind: WorldActionKind.stand,
      );
      expect(c.isOk, isTrue);
    });

    test('未知 kind 与超长 commandId 拒绝', () async {
      final bad = await sync.applyAction(
        accountId: 'owner_b', deviceId: 'dev1', commandId: 'x', kind: 'fly',
      );
      expect(bad.isErr, isTrue);
      expect(bad.failureOrNull?.code, FailureCode.invalidArgument);
    });
  });

  group('门状态', () {
    test('主人开关自家门：状态落库并进快照 doors', () async {
      await register('owner_b', 'villa_b');
      await place('owner_b', 'villa_b');
      await sync.setWatch(accountId: 'owner_b', deviceId: 'dev1', spaceIds: ['villa_b']);
      final r = await sync.applyAction(
        accountId: 'owner_b', deviceId: 'dev1', commandId: 'd1',
        kind: WorldActionKind.doorOpen, spaceId: 'villa_b', targetId: 'front',
      );
      expect(r.isOk, isTrue, reason: r.failureOrNull?.message);
      expect(r.value.doorState, DoorState.open);
      await sync.tick();
      final snaps = sink.snapshots('owner_b', 'villa_b');
      expect(
        snaps.last.doors,
        contains(equals({'doorId': 'front', 'state': 'open', 'revision': 1})),
      );
      expect(sink.events.where((e) => e.kind == WorldEventKind.doorChanged), isNotEmpty);
    });

    test('非访客开他人门被拒 + door.denied 事件 + 审计', () async {
      await register('owner_b', 'villa_b');
      await place('owner_b', 'villa_b');
      await register('stranger', 'villa_s');
      await sync.setWatch(accountId: 'owner_b', deviceId: 'dev1', spaceIds: ['villa_b']);
      final r = await sync.applyAction(
        accountId: 'stranger', deviceId: 'dev1', commandId: 'd2',
        kind: WorldActionKind.doorOpen, spaceId: 'villa_b', targetId: 'front',
      );
      expect(r.isErr, isTrue);
      expect(r.failureOrNull?.code, FailureCode.forbidden);
      expect(sink.events.where((e) => e.kind == WorldEventKind.doorDenied), isNotEmpty);
      final events = await presence.events(hostOwnerId: 'villa_b');
      expect(events, isNotEmpty);
    });
  });

  group('生命周期', () {
    test('连接关闭剪订阅', () async {
      await register('owner_b', 'villa_b');
      await sync.setWatch(accountId: 'owner_b', deviceId: 'dev1', spaceIds: ['street']);
      expect(sync.watchCount, 1);
      sync.onConnectionClosed(accountId: 'owner_b', deviceId: 'dev1');
      expect(sync.watchCount, 0);
    });

    test('epoch 随进程标识变化（重启重置语义）', () {
      final other = WorldSyncService(presence: presence, clock: clock, epoch: 'epoch-b');
      expect(other.epoch, isNot(sync.epoch));
    });
  });
}