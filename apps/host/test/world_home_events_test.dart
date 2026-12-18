/// R3/W2 增量事件、可靠重放与撤权即时停帧：邀请撤销 / 请出 / 超时 / 晚入续传 /
/// 事件日志有界 gap / 宿主重启 epoch / tick 安全网。
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/world/doors.dart';
import 'package:jingyu_host/src/world/interior_manifest.dart';
import 'package:jingyu_host/src/world/layout_store.dart';
import 'package:jingyu_host/src/world/presence.dart';
import 'package:jingyu_host/src/world/sync.dart';
import 'package:jingyu_host/src/world/world_module.dart';
import 'package:jingyu_host/world_frame_sink.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

import 'world_presence_service_contract.dart';

const String _home = 'owner_b';
const _owner = Principal(accountId: 'owner_b', deviceId: 'owner-phone');
const _ownerPc = Principal(accountId: 'owner_b', deviceId: 'owner-pc');
const _guest = Principal(accountId: 'guest1', deviceId: 'guest1-phone');
const _guest2 = Principal(accountId: 'guest2', deviceId: 'guest2-phone');

class _CaptureSink implements WorldFrameSink {
  final List<({String accountId, String deviceId, int order, Frame frame})>
      delivered =
      <({String accountId, String deviceId, int order, Frame frame})>[];
  int _order = 0;

  @override
  void deliverWorldFrame({
    required String accountId,
    required String deviceId,
    required String encoded,
  }) {
    final decoded = decodeFrame(encoded);
    if (decoded.isErr) return;
    delivered.add((
      accountId: accountId,
      deviceId: deviceId,
      order: ++_order,
      frame: decoded.value,
    ));
  }

  List<Frame> framesOf(String accountId, {String? deviceId}) => [
        for (final d in delivered)
          if (d.accountId == accountId &&
              (deviceId == null || d.deviceId == deviceId))
            d.frame,
      ];

  List<WorldSnapshotFrame> snapshots(
    String accountId,
    String spaceId, {
    String? deviceId,
  }) =>
      [
        for (final d in delivered)
          if (d.accountId == accountId &&
              (deviceId == null || d.deviceId == deviceId) &&
              d.frame is WorldSnapshotFrame &&
              (d.frame as WorldSnapshotFrame).spaceId == spaceId)
            d.frame as WorldSnapshotFrame,
      ];

  List<WorldEventFrame> eventsOf(String accountId, {String? deviceId}) => [
        for (final d in delivered)
          if (d.accountId == accountId &&
              (deviceId == null || d.deviceId == deviceId) &&
              d.frame is WorldEventFrame)
            d.frame as WorldEventFrame,
      ];
}

class _Fixture {
  _Fixture(
    this.clock,
    this.policy,
    this.layouts,
    this.presence,
    this.doors,
    this.module,
    this.sync,
    this.sink,
  );

  final FakeClock clock;
  final FakeVisitAccessPolicy policy;
  final InMemorySpaceLayoutStore layouts;
  final InMemoryPresenceService presence;
  final DoorRegistry doors;
  final WorldModule module;
  final WorldSyncService sync;
  final _CaptureSink sink;
  final Router router = Router();

  static Future<_Fixture> create() async {
    final clock = FakeClock(DateTime.utc(2026, 12, 17, 14));
    final policy = FakeVisitAccessPolicy();
    final layouts = InMemorySpaceLayoutStore(clock: clock);
    final presence = InMemoryPresenceService(clock: clock, policy: policy);
    final module = WorldModule(
      layouts: layouts,
      presence: presence,
      clock: clock,
    );
    final services = HostServices();
    await module.configure(services);
    final sync = services.get<WorldSyncService>();
    final doors = services.get<DoorRegistry>();
    final sink = _CaptureSink();
    sync.attachSink(sink);
    final fixture = _Fixture(
      clock,
      policy,
      layouts,
      presence,
      doors,
      module,
      sync,
      sink,
    );
    module.mount(fixture.router);
    return fixture;
  }

  Future<HostResponse> call(
    String method,
    String path, {
    Principal? principal,
    Object? body,
  }) async {
    final match = router.match(method, path);
    if (match == null) throw StateError('no route $method $path');
    return match.handler(
      HostRequest(
        method: method,
        path: path,
        principal: principal,
        body: body,
        pathParams: match.pathParams,
      ),
    );
  }

  String enterPath(String spaceId) =>
      Routes.worldSpaceEnter.replaceFirst('{spaceId}', spaceId);
  String subscribePath(String spaceId) =>
      Routes.worldSpaceHomeSubscribe.replaceFirst('{spaceId}', spaceId);
  String revokePath(String spaceId, String visitorId) =>
      Routes.worldSpaceInvitationRevoke
          .replaceFirst('{spaceId}', spaceId)
          .replaceFirst('{visitorId}', visitorId);
  String endPath(String visitId) =>
      Routes.worldVisitEnd.replaceFirst('{visitId}', visitId);
  String timeoutPath(String visitId) =>
      Routes.worldVisitTimeout.replaceFirst('{visitId}', visitId);

  Future<void> claimHome(String ownerId, String spaceId) async {
    final registered = await presence.registerResident(
      residentId: ownerId,
      homeSpaceId: spaceId,
    );
    expect(registered.isOk, isTrue);
    final manifest = InteriorManifest.canonical;
    final saved = await layouts.save(
      spaceId: spaceId,
      expectedVersion: 0,
      style: RoomStyle.modern,
      rooms: [
        for (final id in manifest.roomIds)
          RoomLayout(roomId: id, name: id, furniture: const []),
      ],
      format: SpaceLayoutFormat.manifest,
      manifestVersion: manifest.version,
      manifestSha256: manifest.sha256Hex,
    );
    expect(saved.isOk, isTrue, reason: saved.failureOrNull?.message);
  }

  Future<void> registerGuest(String guestId) async {
    final registered = await presence.registerResident(
      residentId: guestId,
      homeSpaceId: 'villa_$guestId',
    );
    expect(registered.isOk, isTrue);
  }

  Future<VisitSession> visit(
    String guestId,
    VisitLocation location, {
    String? token,
  }) async {
    policy.befriend(guestId, _home);
    for (final old in await presence.activeVisits(_home)) {
      if (old.visitorId == guestId) await presence.endVisit(old.visitId);
    }
    final grant = token ??
        (location == VisitLocation.indoor
            ? (await presence.grantInvitation(
                hostOwnerId: _home,
                visitorId: guestId,
              ))
                .value
            : null);
    final result = await presence.requestVisit(
      visitorId: guestId,
      hostOwnerId: _home,
      location: location,
      invitationToken: location == VisitLocation.indoor ? grant : null,
    );
    expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
    return result.value;
  }

  Future<void> enter(String accountId, String spaceId) async {
    final response = await call(
      'POST',
      enterPath(spaceId),
      principal: Principal(accountId: accountId, deviceId: '$accountId-phone'),
      body: {},
    );
    expect(response.status, 200, reason: '${response.json}');
  }

  Future<void> action(String accountId, String kind, {String? targetId}) async {
    clock.advance(const Duration(milliseconds: 300));
    final response = await call(
      'POST',
      Routes.worldActions,
      principal: Principal(accountId: accountId, deviceId: '$accountId-phone'),
      body: {
        'commandId': 'c-${clock.now().microsecondsSinceEpoch}',
        'kind': kind,
        'spaceId': _home,
        'targetId': ?targetId,
      },
    );
    expect(response.status, 200, reason: '${response.json}');
  }
}

void main() {
  group('邀请撤销：立即停帧清内景', () {
    late _Fixture f;
    late String token;
    late VisitSession visit;

    setUp(() async {
      f = await _Fixture.create();
      await f.claimHome('owner_b', _home);
      await f.registerGuest('guest1');
      token = (await f.presence.grantInvitation(
        hostOwnerId: _home,
        visitorId: 'guest1',
      ))
          .value;
      visit = await f.visit('guest1', VisitLocation.indoor, token: token);
      await f.enter('owner_b', _home);
      await f.enter('guest1', _home);
      await f.sync.tick();
    });

    test('DELETE 撤销：visit.ended + 终止帧（空内景）+ 主人即时更新；停帧且不可再进', () async {
      final ownerBefore = f.sink.snapshots('owner_b', _home).last;
      final guestBefore = f.sink.snapshots('guest1', _home).last;
      final ownerFramesBefore = f.sink.framesOf('owner_b').length;
      final guestFramesBefore = f.sink.framesOf('guest1').length;
      expect(ownerBefore.residents.map((r) => r['residentId']).toSet(),
          {'owner_b', 'guest1'});

      final revoked = await f.call(
        'DELETE',
        f.revokePath(_home, 'guest1'),
        principal: _owner,
      );
      expect(revoked.status, 200);
      final body = revoked.json! as Map<String, Object?>;
      expect(body['spaceId'], _home);
      expect(body['visitorId'], 'guest1');
      expect(body['revokedInvitations'], 1);
      expect(body['endedVisitIds'], [visit.visitId]);

      // 无需 tick：所有通知在同一请求内完成。
      final ownerNew = f.sink.framesOf('owner_b').sublist(ownerFramesBefore);
      final guestNew = f.sink.framesOf('guest1').sublist(guestFramesBefore);
      expect(ownerNew, hasLength(2));
      expect(guestNew, hasLength(2));

      // 1) 两端都先收到 visit.ended 事件（含 epoch、visitId、原因码）。
      final ownerEvent = ownerNew[0] as WorldEventFrame;
      final guestEvent = guestNew[0] as WorldEventFrame;
      for (final event in [ownerEvent, guestEvent]) {
        expect(event.kind, 'visit.ended');
        expect(event.actorId, 'guest1');
        expect(event.visitId, visit.visitId);
        expect(event.reason, WorldRevokeReason.invitationRevoked);
        expect(event.epoch, f.sync.epoch);
        expect(event.eventId, startsWith('we-${f.sync.epoch}-'));
        expect(event.seq, greaterThan(guestBefore.seq));
      }
      expect(ownerEvent.eventId, guestEvent.eventId);

      // 2) 主人立即收到最新全量（访客已离开，不等 250ms tick）。
      final ownerUpdated = ownerNew[1] as WorldSnapshotFrame;
      expect(ownerUpdated.home, isTrue);
      expect(ownerUpdated.revoked, isFalse);
      expect(ownerUpdated.seq, ownerEvent.seq + 1);
      expect(ownerUpdated.residents.map((r) => r['residentId']), ['owner_b']);
      expect(ownerUpdated.doors, ownerBefore.doors);

      // 3) 被撤访客收到终止帧：full、空内景、revoked + 原因码，seq 在更新帧之后。
      final guestRevoked = guestNew[1] as WorldSnapshotFrame;
      expect(guestRevoked.home, isTrue);
      expect(guestRevoked.full, isTrue);
      expect(guestRevoked.revoked, isTrue);
      expect(guestRevoked.reason, WorldRevokeReason.invitationRevoked);
      expect(guestRevoked.residents, isEmpty);
      expect(guestRevoked.doors, isEmpty);
      expect(guestRevoked.visits, isEmpty);
      expect(guestRevoked.seq, ownerUpdated.seq + 1);
      expect(guestRevoked.epoch, f.sync.epoch);

      // 4) 订阅已剪掉：tick 不再向被撤访客发任何帧，主人也不再重复。
      expect(f.sync.homeSubscriberCount, 1);
      await f.sync.tick();
      expect(f.sink.framesOf('guest1').length, guestFramesBefore + 2);
      expect(f.sink.framesOf('owner_b').length, ownerFramesBefore + 2);

      // 5) 被撤访客回到自家；再入室/再订阅/再持旧 token 都失败。
      final record = (await f.presence.record('guest1')).value;
      expect(record.spaceId, 'villa_guest1');
      expect(record.location, isNull);
      final enterAgain = await f.call(
        'POST',
        f.enterPath(_home),
        principal: _guest,
        body: {},
      );
      expect(enterAgain.status, 403);
      final subAgain = await f.call(
        'POST',
        f.subscribePath(_home),
        principal: _guest,
        body: {},
      );
      expect(subAgain.status, 403);
      final oldToken = await f.presence.requestVisit(
        visitorId: 'guest1',
        hostOwnerId: _home,
        location: VisitLocation.indoor,
        invitationToken: token,
      );
      expect(oldToken.isErr, isTrue);
      expect(oldToken.failureOrNull?.code, FailureCode.forbidden);

      // 审计：邀请撤销 + 拜访结束 + 旧 token 被拒。
      final audit = (await f.presence.events(hostOwnerId: _home))
          .map((event) => event.action)
          .toList();
      expect(audit, contains(PresenceEventAction.invitationRevoked));
      expect(audit, contains(PresenceEventAction.visitEnded));
      expect(audit, contains(PresenceEventAction.visitDoorLocked));

      // 幂等：再次撤销返回 0，不产生新帧。
      final again = await f.call(
        'DELETE',
        f.revokePath(_home, 'guest1'),
        principal: _owner,
      );
      expect(again.status, 200);
      final againBody = again.json! as Map<String, Object?>;
      expect(againBody['revokedInvitations'], 0);
      expect(againBody['endedVisitIds'], isEmpty);
      expect(f.sink.framesOf('guest1').length, guestFramesBefore + 2);
    });

    test('未入室的待用邀请撤销：不结束拜访、旧 token 失效', () async {
      await f.registerGuest('guest2');
      f.policy.befriend('guest2', _home);
      final invite = await f.call(
        'POST',
        Routes.worldSpaceInvitations.replaceFirst('{spaceId}', _home),
        principal: _owner,
        body: {'visitorId': 'guest2'},
      );
      expect(invite.status, 200);
      final token2 = (invite.json! as Map<String, Object?>)['token']! as String;

      final revoked = await f.call(
        'DELETE',
        f.revokePath(_home, 'guest2'),
        principal: _owner,
      );
      expect(revoked.status, 200);
      final body = revoked.json! as Map<String, Object?>;
      expect(body['revokedInvitations'], 1);
      expect(body['endedVisitIds'], isEmpty);

      final denied = await f.presence.requestVisit(
        visitorId: 'guest2',
        hostOwnerId: _home,
        location: VisitLocation.indoor,
        invitationToken: token2,
      );
      expect(denied.isErr, isTrue);
      expect(denied.failureOrNull?.code, FailureCode.forbidden);
    });
  });

  group('请出与超时：同样即时停帧清内景', () {
    late _Fixture f;

    setUp(() async {
      f = await _Fixture.create();
      await f.claimHome('owner_b', _home);
      await f.registerGuest('guest1');
      await f.registerGuest('guest2');
      await f.enter('owner_b', _home);
    });

    test('主人 end：reason=visit_ended；访客终止帧后不可再订阅', () async {
      final visit = await f.visit('guest1', VisitLocation.indoor);
      await f.enter('guest1', _home);
      await f.sync.tick();
      final guestFramesBefore = f.sink.framesOf('guest1').length;
      final ownerFramesBefore = f.sink.framesOf('owner_b').length;

      final ended = await f.call(
        'POST',
        f.endPath(visit.visitId),
        principal: _owner,
      );
      expect(ended.status, 200);
      final guestNew = f.sink.framesOf('guest1').sublist(guestFramesBefore);
      final ownerNew = f.sink.framesOf('owner_b').sublist(ownerFramesBefore);
      expect((guestNew[0] as WorldEventFrame).kind, 'visit.ended');
      expect(
        (guestNew[0] as WorldEventFrame).reason,
        WorldRevokeReason.visitEnded,
      );
      final terminal = guestNew[1] as WorldSnapshotFrame;
      expect(terminal.revoked, isTrue);
      expect(terminal.reason, WorldRevokeReason.visitEnded);
      expect(terminal.residents, isEmpty);
      final updated = ownerNew[1] as WorldSnapshotFrame;
      expect(updated.residents.map((r) => r['residentId']), ['owner_b']);
      expect(f.sync.homeSubscriberCount, 1);

      final sub = await f.call(
        'POST',
        f.subscribePath(_home),
        principal: _guest,
        body: {},
      );
      expect(sub.status, 403);
    });

    test('超时 route：reason=visit_timed_out；同样停帧清内景', () async {
      final visit = await f.visit('guest2', VisitLocation.indoor);
      await f.enter('guest2', _home);
      await f.sync.tick();
      final guestFramesBefore = f.sink.framesOf('guest2').length;

      final timedOut = await f.call(
        'POST',
        f.timeoutPath(visit.visitId),
        principal: _owner,
      );
      expect(timedOut.status, 200);
      final guestNew = f.sink.framesOf('guest2').sublist(guestFramesBefore);
      expect(
        (guestNew[0] as WorldEventFrame).reason,
        WorldRevokeReason.visitTimedOut,
      );
      final terminal = guestNew[1] as WorldSnapshotFrame;
      expect(terminal.revoked, isTrue);
      expect(terminal.reason, WorldRevokeReason.visitTimedOut);
      expect(terminal.residents, isEmpty);
      expect(f.sync.homeSubscriberCount, 1);
    });
  });

  group('增量事件与可靠重放', () {
    late _Fixture f;

    setUp(() async {
      f = await _Fixture.create();
      await f.claimHome('owner_b', _home);
      final entered = await f.call(
        'POST',
        f.enterPath(_home),
        principal: _owner,
        body: {},
      );
      expect(entered.status, 200);
    });

    test('晚入/重续：先重放全量快照，再按 seq 升序补发 afterSeq 之后的事件', () async {
      final first = f.sink.snapshots('owner_b', _home).single;
      await f.action('owner_b', WorldActionKind.doorOpen, targetId: 'front');
      await f.action('owner_b', WorldActionKind.doorClose, targetId: 'front');
      await f.action('owner_b', WorldActionKind.wave);

      final resumed = await f.call(
        'POST',
        f.subscribePath(_home),
        principal: _ownerPc,
        body: {'afterSeq': first.seq, 'epoch': f.sync.epoch},
      );
      expect(resumed.status, 200);
      final receipt = resumed.json! as Map<String, Object?>;
      expect(receipt['reset'], isFalse);
      expect(receipt['gap'], isFalse);
      expect(receipt['replayed'], 3);
      expect(receipt['full'], isTrue);
      expect(receipt['epoch'], f.sync.epoch);
      expect(receipt['seq'], greaterThan(first.seq));

      final pcFrames = f.sink.framesOf('owner_b', deviceId: 'owner-pc');
      expect(pcFrames, hasLength(4));
      final snap = pcFrames[0] as WorldSnapshotFrame;
      expect(snap.home, isTrue);
      expect(snap.full, isTrue);
      expect(snap.seq, receipt['seq']);
      final replayed = pcFrames.sublist(1).cast<WorldEventFrame>();
      expect(
        replayed.map((e) => e.kind),
        ['door.changed', 'door.changed', 'action'],
      );
      expect(replayed.map((e) => e.seq), [2, 3, 4]);
      expect(replayed.map((e) => e.eventId).toSet(), hasLength(3));
      for (final event in replayed) {
        expect(event.epoch, f.sync.epoch);
        expect(event.seq, lessThanOrEqualTo(snap.seq));
      }

      // 续传后新事件即时可达；游标推到最新再订阅不重复补发。
      await f.action('owner_b', WorldActionKind.stand);
      final live = f.sink.framesOf('owner_b', deviceId: 'owner-pc').last;
      expect(live, isA<WorldEventFrame>());
      expect((live as WorldEventFrame).seq, greaterThan(snap.seq));
      final latestSeq = live.seq;

      final uptoDate = await f.call(
        'POST',
        f.subscribePath(_home),
        principal: _ownerPc,
        body: {'afterSeq': latestSeq, 'epoch': f.sync.epoch},
      );
      expect((uptoDate.json! as Map<String, Object?>)['replayed'], 0);
      expect((uptoDate.json! as Map<String, Object?>)['gap'], isFalse);
    });

    test('事件日志有界：超出 64 条后 gap=true，仍重放保留的事件', () async {
      const total = 70;
      for (var i = 0; i < total; i++) {
        // R3/W3：门动作只在真实变化时发事件；交替开/关同一扇门产生 70 次真实
        // 变化。旧用例开 70 扇不同的门会撞上每空间 64 扇门的有界上限（不再发
        // 事件），与本次要验证的「事件日志有界」目标无关。
        await f.action(
          'owner_b',
          i.isEven ? WorldActionKind.doorOpen : WorldActionKind.doorClose,
          targetId: 'front',
        );
      }
      // 首帧 seq=1；事件 seq 2..71。保留最近 64 条 => seq 8..71；淘汰至 seq 7。
      final old = await f.call(
        'POST',
        f.subscribePath(_home),
        principal: _ownerPc,
        body: {'afterSeq': 1},
      );
      expect(old.status, 200);
      final oldReceipt = old.json! as Map<String, Object?>;
      expect(oldReceipt['gap'], isTrue);
      expect(oldReceipt['replayed'], 64);
      final oldEvents = f.sink
          .framesOf('owner_b', deviceId: 'owner-pc')
          .whereType<WorldEventFrame>()
          .toList();
      expect(oldEvents.first.seq, 8);
      expect(oldEvents.last.seq, 71);

      // afterSeq 恰为淘汰水位（7）：不算 gap，仍重放 64 条。
      final boundary = await f.call(
        'POST',
        f.subscribePath(_home),
        principal: _ownerPc,
        body: {'afterSeq': 7},
      );
      final boundaryReceipt = boundary.json! as Map<String, Object?>;
      expect(boundaryReceipt['gap'], isFalse);
      expect(boundaryReceipt['replayed'], 64);
    });

    test('宿主重启：新 epoch 重置游标、事件 id 含 epoch，不与旧事件冲突', () async {
      await f.action('owner_b', WorldActionKind.doorOpen, targetId: 'front');
      final oldFrames = f.sink.framesOf('owner_b');
      final oldEvent = oldFrames.whereType<WorldEventFrame>().last;
      expect(oldEvent.eventId, startsWith('we-${f.sync.epoch}-'));

      final restartedSink = _CaptureSink();
      final restarted = WorldSyncService(
        presence: f.presence,
        doors: f.doors,
        clock: f.clock,
        epoch: 'epoch-restart',
      )..attachSink(restartedSink);

      final resumed = await restarted.subscribeHome(
        accountId: 'owner_b',
        deviceId: 'owner-phone',
        spaceId: _home,
        afterSeq: oldEvent.seq,
        epoch: f.sync.epoch,
      );
      expect(resumed.isOk, isTrue);
      final receipt = resumed.value;
      expect(receipt.reset, isTrue);
      expect(receipt.replayed, 0);
      expect(receipt.gap, isFalse);
      expect(receipt.epoch, 'epoch-restart');
      final newFrames = restartedSink.framesOf('owner_b');
      expect(newFrames, hasLength(1));
      final snapshot = newFrames.single as WorldSnapshotFrame;
      expect(snapshot.epoch, 'epoch-restart');
      expect(snapshot.seq, 1, reason: '新进程 seq 从 1 重新开始');

      final acted = await restarted.applyAction(
        accountId: 'owner_b',
        deviceId: 'owner-phone',
        commandId: 'after-restart',
        kind: WorldActionKind.wave,
      );
      expect(acted.isOk, isTrue);
      final newEvent = restartedSink
          .framesOf('owner_b')
          .whereType<WorldEventFrame>()
          .single;
      expect(newEvent.kind, 'action');
      expect(newEvent.epoch, 'epoch-restart');
      expect(newEvent.eventId, startsWith('we-epoch-restart-'));
      expect(newEvent.eventId, isNot(oldEvent.eventId));

      // 新进程同 epoch 的游标可正常续传（事件日志只含新进程事件）。
      final sameEpoch = await restarted.subscribeHome(
        accountId: 'owner_b',
        deviceId: 'owner-phone',
        spaceId: _home,
        afterSeq: 1,
        epoch: 'epoch-restart',
      );
      expect(sameEpoch.value.reset, isFalse);
      expect(sameEpoch.value.replayed, 1);

      // 旧 epoch 游标在新进程不可续传：reset=true，不重放旧进程事件。
      final oldEpoch = await restarted.subscribeHome(
        accountId: 'owner_b',
        deviceId: 'owner-phone',
        spaceId: _home,
        afterSeq: 1,
        epoch: f.sync.epoch,
      );
      expect(oldEpoch.value.reset, isTrue);
      expect(oldEpoch.value.replayed, 0);
    });
  });

  group('tick 安全网与撤权去重', () {
    late _Fixture f;

    setUp(() async {
      f = await _Fixture.create();
      await f.claimHome('owner_b', _home);
      await f.registerGuest('guest1');
      await f.enter('owner_b', _home);
    });

    test('绕过路由的拜访失效：下一 tick 兜底终止并剪掉 watch/室内订阅（不重复通知）', () async {
      final visit = await f.visit('guest1', VisitLocation.indoor);
      await f.enter('guest1', _home);
      final watched = await f.call(
        'POST',
        Routes.worldWatch,
        principal: _guest,
        body: {
          'spaceIds': [_home],
        },
      );
      expect(watched.status, 200);
      await f.sync.tick();
      expect(f.sync.homeSubscriberCount, 2);
      expect(f.sync.watchCount, 1);

      final guestFramesBefore = f.sink.framesOf('guest1').length;
      final ownerFramesBefore = f.sink.framesOf('owner_b').length;
      // 直接结束拜访（不经过路由钩子），模拟策略侧失效；不主动通知。
      final ended = await f.presence.endVisit(visit.visitId);
      expect(ended.isOk, isTrue);

      await f.sync.tick();
      expect(f.sync.homeSubscriberCount, 1);
      expect(f.sync.watchCount, 0);
      final guestNew = f.sink.framesOf('guest1').sublist(guestFramesBefore);
      final revokedFrames = guestNew.whereType<WorldSnapshotFrame>().where(
            (frame) => frame.revoked,
          ).toList();
      expect(revokedFrames, hasLength(1), reason: 'home+watch 只发一个终止帧');
      final terminal = revokedFrames.single;
      expect(terminal.home, isTrue);
      expect(terminal.reason, WorldRevokeReason.accessRevoked);
      expect(terminal.residents, isEmpty);
      final ownerNew = f.sink.framesOf('owner_b').sublist(ownerFramesBefore);
      final updated = ownerNew.whereType<WorldSnapshotFrame>().last;
      expect(updated.residents.map((r) => r['residentId']), ['owner_b']);

      // 已剪掉的订阅不会在后续 tick 再收到任何帧。
      final guestAfter = f.sink.framesOf('guest1').length;
      await f.sync.tick();
      expect(f.sink.framesOf('guest1').length, guestAfter);
    });

    test('visit.ended 只给室内订阅者与被撤访客；watch+室内重叠只投一帧事件', () async {
      final visit = await f.visit('guest1', VisitLocation.indoor);
      await f.enter('guest1', _home);
      // guest1 同时关注该空间（watch 与室内订阅重叠）。
      expect(
        (await f.call(
          'POST',
          Routes.worldWatch,
          principal: _guest,
          body: {
            'spaceIds': [_home],
          },
        ))
            .status,
        200,
      );
      // guest2 仅持小院拜访并 watch 该空间：无权看到他人室内拜访元数据。
      await f.registerGuest('guest2');
      await f.visit('guest2', VisitLocation.yard);
      expect(
        (await f.call(
          'POST',
          Routes.worldWatch,
          principal: _guest2,
          body: {
            'spaceIds': [_home],
          },
        ))
            .status,
        200,
      );
      await f.sync.tick();
      final guest1Before = f.sink.framesOf('guest1').length;
      final guest2Before = f.sink.framesOf('guest2').length;
      final ownerBefore = f.sink.framesOf('owner_b').length;

      final ended = await f.call(
        'POST',
        f.endPath(visit.visitId),
        principal: _owner,
      );
      expect(ended.status, 200);

      // 被撤访客（watch+室内重叠）：恰好 1 个 visit.ended + 1 个 revoked 终止帧。
      final g1 = f.sink.framesOf('guest1').sublist(guest1Before);
      expect(g1, hasLength(2));
      expect(
        g1.whereType<WorldEventFrame>().where((e) => e.kind == 'visit.ended'),
        hasLength(1),
      );
      expect(
        g1.whereType<WorldSnapshotFrame>().where((s) => s.revoked),
        hasLength(1),
      );

      // 主人（室内订阅）：1 个 visit.ended + 更新快照。
      final ow = f.sink.framesOf('owner_b').sublist(ownerBefore);
      expect(ow.whereType<WorldEventFrame>(), hasLength(1));
      expect(
        ow.whereType<WorldSnapshotFrame>().where((s) => s.revoked),
        isEmpty,
      );

      // 仅小院 watch 的旁观者收不到 visit.ended 或撤权帧（只有权限内普通快照）。
      final g2 = f.sink.framesOf('guest2').sublist(guest2Before);
      expect(g2.whereType<WorldEventFrame>(), isEmpty);
      expect(
        g2.whereType<WorldSnapshotFrame>().where((s) => s.revoked),
        isEmpty,
      );
      // guest2 的 watch 未被误剪（小院拜访仍有效）；guest1 的 watch 已被剪掉。
      expect(f.sync.watchCount, 1);
      expect(f.sync.homeSubscriberCount, 1);
    });
  });
}
