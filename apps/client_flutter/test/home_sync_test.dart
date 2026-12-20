import 'package:client_flutter/features/world/home_sync.dart';
import 'package:client_flutter/features/world/world_sync.dart';
import 'package:client_flutter/net/world_api.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, Object?> _resident(
  String id,
  String space, {
  double x = 1.0,
  double z = 2.0,
  String motion = 'idle',
  String? cellId,
  String location = 'indoor',
}) => {
  'residentId': id,
  'spaceId': space,
  'position': {'x': x, 'y': 0.0, 'z': z},
  'motion': motion,
  'updatedAt': '2026-12-17T00:00:00.000Z',
  'location': location,
  'cellId': ?cellId,
};

Map<String, Object?> _snapshot({
  String space = 'home-a',
  String epoch = 'ep1',
  int seq = 1,
  int tServer = 1000,
  List<Map<String, Object?>>? residents,
  List<Map<String, Object?>>? doors,
  bool full = true,
  bool frozen = false,
  int? frozenSince,
  bool revoked = false,
  String? reason,
}) => {
  'spaceId': space,
  'epoch': epoch,
  'seq': seq,
  'tServer': tServer,
  'full': full,
  'home': true,
  'residents': residents ?? [_resident('alice', space)],
  'doors':
      doors ??
      [
        {'doorId': 'front', 'state': 'closed'},
      ],
  if (frozen) 'frozen': true,
  'frozenSince': ?frozenSince,
  if (revoked) 'revoked': true,
  'reason': ?reason,
};

Map<String, Object?> _event(
  String eventId, {
  String space = 'home-a',
  int seq = 1,
  String kind = 'visit.ended',
  String actorId = 'bob',
  String? epoch,
}) => {
  'spaceId': space,
  'seq': seq,
  'eventId': eventId,
  'kind': kind,
  'actorId': actorId,
  'epoch': ?epoch,
};

WorldSubscriptionReceipt _receipt({
  String space = 'home-a',
  String epoch = 'ep1',
  int seq = 1,
  int tServer = 1000,
  bool reset = false,
  int replayed = 0,
  bool gap = false,
  bool frozen = false,
  int? frozenSince,
}) => WorldSubscriptionReceipt.fromJson({
  'spaceId': space,
  'epoch': epoch,
  'seq': seq,
  'tServer': tServer,
  'full': true,
  'reset': reset,
  'replayed': replayed,
  'gap': gap,
  'frozen': frozen,
  'frozenSince': ?frozenSince,
});

/// 可手动推进的测试时钟。
class _Clock {
  _Clock(this.now);

  DateTime now;

  DateTime call() => now;

  void advance(int milliseconds) {
    now = now.add(Duration(milliseconds: milliseconds));
  }
}

Future<void> _pump() => Future<void>.delayed(Duration.zero);

/// 场景指纹：去掉本地接收/发现时刻，便于比较两个控制器收敛出的同一场景。
Map<String, Object?> _scene(HomeViewState state) => state.toJson()
  ..remove('receivedAt')
  ..remove('detectedAt');

void main() {
  group('HomeSyncController 初始快照与 latest-wins', () {
    test('迟到接入先收全量快照，再按 2–5Hz 帧 latest-wins', () async {
      final clock = _Clock(DateTime.utc(2026, 12, 17, 12));
      final c = HomeSyncController(now: clock.call);
      final states = <HomeViewState>[];
      final sub = c.states.listen(states.add);

      // 迟到接入：初始全量快照（2 位居民 + 2 扇门）。
      c.acceptSnapshot(
        _snapshot(
          seq: 1,
          tServer: 1000,
          residents: [
            _resident('alice', 'home-a', x: 1, z: 2),
            _resident('bob', 'home-a', x: 3, z: 4, cellId: 'living'),
          ],
          doors: [
            {'doorId': 'front', 'state': 'closed'},
            {'doorId': 'back', 'state': 'open'},
          ],
        ),
      );
      await _pump();
      expect(states, hasLength(1));
      final first = c.state!;
      expect(first.spaceId, 'home-a');
      expect(first.epoch, 'ep1');
      expect(first.seq, 1);
      expect(first.tServer, 1000);
      expect(first.residents.map((r) => r.residentId).toList(), [
        'alice',
        'bob',
      ]);
      expect(first.doors.map((d) => d.state).toList(), ['closed', 'open']);
      expect(first.revoked, isFalse);
      expect(first.frozen, isFalse);
      expect(first.frozenAt, isNull);
      expect(first.detectedAt, isNull);
      expect(first.revoked, isFalse);
      expect(first.receivedAt, clock.now);

      // 5Hz 一帧：alice 移动、bob 离开（全量快照含义：不在列表即离开）。
      clock.advance(200);
      c.acceptSnapshot(
        _snapshot(
          seq: 2,
          tServer: 1200,
          residents: [_resident('alice', 'home-a', x: 2.5, z: 2.0)],
        ),
      );
      await _pump();
      expect(c.state!.seq, 2);
      expect(c.state!.residents.single.residentId, 'alice');
      expect(c.state!.residents.single.x, 2.5);
      expect(c.state!.receivedAt, clock.now);
      expect(states, hasLength(2));

      // 乱序/重复：旧 seq 与同 seq 重复帧都被丢弃，不产生新状态。
      clock.advance(200);
      c.acceptSnapshot(_snapshot(seq: 1, tServer: 900));
      c.acceptSnapshot(_snapshot(seq: 2, tServer: 1200));
      await _pump();
      expect(states, hasLength(2));
      expect(c.state!.seq, 2);
      expect(c.state!.residents.single.x, 2.5);
      expect(c.state!.tServer, 1200);

      // 下一帧 seq 3 正常推进。
      clock.advance(200);
      c.acceptSnapshot(
        _snapshot(
          seq: 3,
          tServer: 1400,
          residents: [_resident('alice', 'home-a', x: 3.0, z: 2.0)],
        ),
      );
      await _pump();
      expect(states, hasLength(3));
      expect(states.last.seq, 3);
      expect(c.state!.seq, 3);
      expect(c.state!.residents.single.x, 3.0);
      await sub.cancel();
      await c.dispose();
    });

    test('跨房间更新：同一居民的 cellId 随快照切换', () async {
      final clock = _Clock(DateTime.utc(2026, 12, 17, 12));
      final c = HomeSyncController(now: clock.call);
      c.acceptSnapshot(
        _snapshot(
          seq: 1,
          residents: [_resident('alice', 'home-a', cellId: 'living')],
        ),
      );
      expect(c.state!.residents.single.cellId, 'living');

      clock.advance(250);
      c.acceptSnapshot(
        _snapshot(
          seq: 2,
          tServer: 1250,
          residents: [
            _resident('alice', 'home-a', x: 5.0, z: -1.0, cellId: 'kitchen'),
          ],
        ),
      );
      expect(c.state!.seq, 2);
      expect(c.state!.residents.single.cellId, 'kitchen');
      expect(c.state!.residents.single.x, 5.0);

      clock.advance(250);
      c.acceptSnapshot(
        _snapshot(
          seq: 3,
          tServer: 1500,
          residents: [
            _resident('alice', 'home-a', x: 1.0, z: 2.0, cellId: 'living'),
          ],
        ),
      );
      expect(c.state!.seq, 3);
      expect(c.state!.residents.single.cellId, 'living');
      await c.dispose();
    });

    test('epoch 变化视为宿主重启：seq 重新计数也按新全量快照重置', () async {
      final clock = _Clock(DateTime.utc(2026, 12, 17, 12));
      final c = HomeSyncController(now: clock.call);
      c.acceptSnapshot(
        _snapshot(
          epoch: 'ep1',
          seq: 9,
          residents: [_resident('alice', 'home-a', x: 9.0)],
        ),
      );
      c.acceptSnapshot(
        _snapshot(
          epoch: 'ep2',
          seq: 1,
          tServer: 500,
          residents: [_resident('bob', 'home-a', x: 0.5)],
        ),
      );
      expect(c.state!.epoch, 'ep2');
      expect(c.state!.seq, 1);
      expect(c.state!.residents.single.residentId, 'bob');
      expect(c.state!.residents.single.x, 0.5);

      c.acceptSnapshot(
        _snapshot(
          epoch: 'ep2',
          seq: 2,
          tServer: 700,
          residents: [_resident('bob', 'home-a', x: 0.7)],
        ),
      );
      expect(c.state!.seq, 2);
      expect(c.state!.residents.single.x, 0.7);
      await c.dispose();
    });
  });

  group('事件去重（epoch + eventId）', () {
    test('重放/乱序事件不重复广播，不倒退场景；epoch 变化清空去重表', () async {
      final clock = _Clock(DateTime.utc(2026, 12, 17, 12));
      final c = HomeSyncController(now: clock.call);
      final events = <WorldEvent>[];
      final sub = c.events.listen(events.add);
      c.acceptSnapshot(_snapshot(seq: 10, epoch: 'ep1'));
      await _pump();

      c.acceptEvent(_event('we-ep1-1', seq: 8, epoch: 'ep1'));
      c.acceptEvent(_event('we-ep1-1', seq: 8, epoch: 'ep1')); // 重放重复：丢弃
      c.acceptEvent(
        _event('we-ep1-2', seq: 9, epoch: 'ep1'),
      ); // 乱序旧 seq：仍作为提示广播
      c.acceptEvent(_event('we-ep1-2', seq: 9, epoch: 'ep1')); // 重复：丢弃
      await _pump();
      expect(events.map((e) => e.eventId).toList(), ['we-ep1-1', 'we-ep1-2']);
      // 事件只是提示：状态没有被回退。
      expect(c.state!.seq, 10);
      expect(c.state!.epoch, 'ep1');

      // 宿主重启/新 epoch：去重表清空，即使 eventId 与旧 epoch 相同也重新广播。
      c.acceptEvent(_event('we-ep1-2', seq: 1, epoch: 'ep2'));
      c.acceptEvent(_event('we-ep1-2', seq: 1, epoch: 'ep2')); // 新 epoch 内重复：丢弃
      await _pump();
      expect(events.map((e) => e.eventId).toList(), [
        'we-ep1-1',
        'we-ep1-2',
        'we-ep1-2',
      ]);
      expect(events.last.epoch, 'ep2');
      // 事件 epoch 与场景 epoch 不一致：仍广播（hint），场景保持不变。
      expect(c.state!.epoch, 'ep1');
      expect(c.state!.seq, 10);

      // 旧宿主（无 epoch）事件：legacy 桶，按 eventId 去重。
      c.acceptEvent(_event('legacy-1'));
      c.acceptEvent(_event('legacy-1'));
      await _pump();
      expect(events.where((e) => e.eventId == 'legacy-1'), hasLength(1));
      expect(events.last.epoch, isNull);
      await sub.cancel();
      await c.dispose();
    });
  });

  group('撤权', () {
    test('revoked 清空内景并广播撤权；同订阅后续帧被忽略，新 epoch 重建', () async {
      final clock = _Clock(DateTime.utc(2026, 12, 17, 12));
      final c = HomeSyncController(now: clock.call);
      final states = <HomeViewState>[];
      final revocations = <HomeRevocation>[];
      final stateSub = c.states.listen(states.add);
      final revSub = c.revocations.listen(revocations.add);

      c.acceptSnapshot(
        _snapshot(
          seq: 1,
          residents: [
            _resident('alice', 'home-a'),
            _resident('bob', 'home-a', cellId: 'living'),
          ],
          doors: [
            {'doorId': 'front', 'state': 'open'},
          ],
        ),
      );
      await _pump();
      expect(states, hasLength(1));

      clock.advance(100);
      c.acceptSnapshot(
        _snapshot(
          seq: 2,
          tServer: 1100,
          residents: const [],
          doors: const [],
          revoked: true,
          reason: 'invitation_revoked',
        ),
      );
      await _pump();
      final revoked = c.state!;
      expect(revoked.revoked, isTrue);
      expect(revoked.revokeReason, 'invitation_revoked');
      expect(revoked.residents, isEmpty);
      expect(revoked.doors, isEmpty);
      expect(revoked.frozen, isFalse);
      expect(revoked.frozenAt, isNull);
      expect(revoked.detectedAt, isNull);
      expect(revoked.seq, 2);
      expect(revoked.epoch, 'ep1');
      // 状态流也广播清空后的 revoked 状态，供室内视图立刻清场。
      expect(states, hasLength(2));
      expect(states.last.revoked, isTrue);
      expect(revocations, hasLength(1));
      expect(
        revocations.single,
        const HomeRevocation(
          spaceId: 'home-a',
          epoch: 'ep1',
          seq: 2,
          reason: 'invitation_revoked',
        ),
      );

      // 同一订阅的重复/更旧终止帧：不重复广播撤权。
      c.acceptSnapshot(
        _snapshot(
          seq: 2,
          residents: const [],
          doors: const [],
          revoked: true,
          reason: 'invitation_revoked',
        ),
      );
      c.acceptSnapshot(
        _snapshot(
          seq: 1,
          residents: const [],
          doors: const [],
          revoked: true,
          reason: 'visit_ended',
        ),
      );
      await _pump();
      expect(revocations, hasLength(1));
      expect(states, hasLength(2));
      expect(c.state!.revokeReason, 'invitation_revoked');

      // 同 epoch 下 seq 不大于终止帧、或非 full 的非撤权帧：仍被撤权锁忽略。
      c.acceptSnapshot(
        _snapshot(
          seq: 3,
          full: false,
          residents: [_resident('alice', 'home-a')],
        ),
      );
      c.acceptSnapshot(
        _snapshot(seq: 2, residents: [_resident('alice', 'home-a')]),
      );
      c.acceptSnapshot(
        _snapshot(seq: 1, residents: [_resident('alice', 'home-a')]),
      );
      await _pump();
      expect(states, hasLength(2));
      expect(c.state!.revoked, isTrue);
      expect(c.state!.residents, isEmpty);

      // 撤权后的本地超时/断连不再冻结，也不再广播。
      clock.advance(5000);
      c.tick();
      c.onConnectionLost();
      await _pump();
      expect(states, hasLength(2));

      // 新 epoch（新订阅/宿主重启）的新全量快照：解除锁定并重建场景。
      clock.advance(100);
      c.acceptSnapshot(
        _snapshot(
          epoch: 'ep2',
          seq: 1,
          tServer: 2000,
          residents: [_resident('alice', 'home-a')],
        ),
      );
      await _pump();
      expect(c.state!.epoch, 'ep2');
      expect(c.state!.seq, 1);
      expect(c.state!.revoked, isFalse);
      expect(c.state!.revokeReason, isNull);
      expect(c.state!.residents.single.residentId, 'alice');
      expect(states, hasLength(3));
      await stateSub.cancel();
      await revSub.cancel();
      await c.dispose();
    });

    test('同 epoch 的更大 seq 全量快照（新订阅）与回执均可解除撤权锁', () async {
      final clock = _Clock(DateTime.utc(2026, 12, 17, 12));
      final c = HomeSyncController(now: clock.call);
      c.acceptSnapshot(_snapshot(seq: 5));
      c.acceptSnapshot(
        _snapshot(
          seq: 6,
          residents: const [],
          doors: const [],
          revoked: true,
          reason: 'visit_ended',
        ),
      );
      expect(c.state!.revoked, isTrue);

      // 同 epoch：更大 seq 的 full 非撤权快照 = 新订阅首帧（先于回执到达，
      // 必须被接受）。
      c.acceptSnapshot(
        _snapshot(
          seq: 7,
          tServer: 1500,
          residents: [_resident('alice', 'home-a', x: 4.0)],
        ),
      );
      expect(c.state!.revoked, isFalse);
      expect(c.state!.seq, 7);
      expect(c.state!.residents.single.x, 4.0);

      // 再次撤权；这次由 reset 回执解除：回执清空旧状态并解除锁，不捏造居民。
      c.acceptSnapshot(
        _snapshot(
          seq: 8,
          residents: const [],
          doors: const [],
          revoked: true,
          reason: 'access_revoked',
        ),
      );
      expect(c.state!.revoked, isTrue);
      c.acceptReceipt(_receipt(epoch: 'ep1', seq: 9, reset: true));
      expect(c.state, isNull);
      expect(c.stateFor('home-a'), isNull);
      c.acceptSnapshot(
        _snapshot(
          seq: 9,
          tServer: 1600,
          residents: [_resident('alice', 'home-a', x: 5.0)],
        ),
      );
      expect(c.state!.revoked, isFalse);
      expect(c.state!.seq, 9);
      expect(c.state!.residents.single.x, 5.0);
      await c.dispose();
    });
  });

  group('acceptReceipt', () {
    test('不捏造居民；epoch 不同或 reset 清空相对回执过期的旧状态；旧 epoch 在途帧被忽略', () async {
      final clock = _Clock(DateTime.utc(2026, 12, 17, 12));
      final c = HomeSyncController(now: clock.call);
      final states = <HomeViewState>[];
      final sub = c.states.listen(states.add);

      // 新订阅回执先到（快照还没到）：没有任何场景状态，也不广播。
      c.acceptReceipt(_receipt(epoch: 'ep1', seq: 1));
      await _pump();
      expect(c.state, isNull);
      expect(states, isEmpty);

      c.acceptSnapshot(_snapshot(seq: 1, epoch: 'ep1'));
      expect(c.state!.seq, 1);
      await _pump();
      expect(states, hasLength(1));

      // 回执 epoch 变化（宿主重启）：旧场景作废。
      c.acceptReceipt(_receipt(epoch: 'ep2', seq: 1));
      expect(c.state, isNull);
      expect(c.stateFor('home-a'), isNull);
      // 旧 epoch 的在途快照不得把场景回填成过期帧。
      c.acceptSnapshot(_snapshot(seq: 9, epoch: 'ep1'));
      expect(c.state, isNull);
      // 新 epoch 快照正常重建。
      c.acceptSnapshot(
        _snapshot(
          seq: 1,
          epoch: 'ep2',
          residents: [_resident('carol', 'home-a')],
        ),
      );
      expect(c.state!.epoch, 'ep2');
      expect(c.state!.residents.single.residentId, 'carol');
      await _pump();
      expect(states, hasLength(2));

      // reset 回执清空当前状态（同一 epoch 也清）；清空本身不广播伪造状态。
      c.acceptReceipt(_receipt(epoch: 'ep2', seq: 2, reset: true));
      expect(c.state, isNull);
      await _pump();
      expect(states, hasLength(2));

      // 新快照重建。
      c.acceptSnapshot(_snapshot(seq: 3, epoch: 'ep2'));
      expect(c.state!.seq, 3);
      expect(c.state!.epoch, 'ep2');
      await _pump();
      expect(states, hasLength(3));
      await sub.cancel();
      await c.dispose();
    });

    test('reset 回执保留先到的同 epoch 最新快照，只清相对回执过期的旧状态', () async {
      final clock = _Clock(DateTime.utc(2026, 12, 17, 12));
      final c = HomeSyncController(now: clock.call);
      final states = <HomeViewState>[];
      final sub = c.states.listen(states.add);

      // 宿主重启后客户端带旧 epoch 重订：新 epoch 的全量快照先于回执到达。
      c.acceptSnapshot(
        _snapshot(
          epoch: 'ep2',
          seq: 5,
          tServer: 5000,
          residents: [_resident('alice', 'home-a', x: 1.5)],
        ),
      );
      await _pump();
      expect(c.state!.epoch, 'ep2');
      expect(c.state!.seq, 5);
      expect(c.state!.residents.single.x, 1.5);

      // 回执 reset=true、同 epoch、seq 与已收到的快照一致：状态就是回执所指的
      // 新场景，必须保留（不能被 reset 清掉）。
      c.acceptReceipt(_receipt(epoch: 'ep2', seq: 5, reset: true));
      await _pump();
      expect(c.state, isNotNull);
      expect(c.state!.epoch, 'ep2');
      expect(c.state!.seq, 5);
      expect(c.state!.revoked, isFalse);
      expect(c.state!.residents.single.residentId, 'alice');
      expect(c.state!.residents.single.x, 1.5);
      expect(states, hasLength(1));

      // 回执 seq 比已有状态新（对应快照还没到）：旧状态相对回执过期，清空等待
      // 新快照重建。
      c.acceptReceipt(_receipt(epoch: 'ep2', seq: 6, reset: true));
      expect(c.state, isNull);
      c.acceptSnapshot(
        _snapshot(
          epoch: 'ep2',
          seq: 6,
          tServer: 5200,
          residents: [_resident('alice', 'home-a', x: 2.0)],
        ),
      );
      expect(c.state!.seq, 6);
      expect(c.state!.residents.single.x, 2.0);
      await _pump();
      expect(states, hasLength(2));

      // 已撤权的旧状态即使同 epoch、seq 不小于回执也清。
      c.acceptSnapshot(
        _snapshot(
          epoch: 'ep2',
          seq: 7,
          residents: const [],
          doors: const [],
          revoked: true,
          reason: 'visit_ended',
        ),
      );
      expect(c.state!.revoked, isTrue);
      c.acceptReceipt(_receipt(epoch: 'ep2', seq: 7, reset: true));
      expect(c.state, isNull);

      // 非 reset 回执、同 epoch：状态先保留（不清空已有画面），等流上新快照按
      // seq 覆盖。
      c.acceptSnapshot(
        _snapshot(
          epoch: 'ep2',
          seq: 8,
          tServer: 5600,
          residents: [_resident('alice', 'home-a', x: 3.0)],
        ),
      );
      c.acceptReceipt(_receipt(epoch: 'ep2', seq: 9, reset: false));
      expect(c.state, isNotNull);
      expect(c.state!.seq, 8);
      expect(c.state!.residents.single.x, 3.0);
      c.acceptSnapshot(
        _snapshot(
          epoch: 'ep2',
          seq: 9,
          tServer: 5800,
          residents: [_resident('alice', 'home-a', x: 4.0)],
        ),
      );
      expect(c.state!.seq, 9);
      expect(c.state!.residents.single.x, 4.0);
      await sub.cancel();
      await c.dispose();
    });
  });

  group('离线冻结', () {
    test(
      '快照 frozen+frozenSince 设置 frozenAt；缺 frozenSince 用 tServer；恢复帧解冻',
      () async {
        final clock = _Clock(DateTime.utc(2026, 12, 17, 12));
        final c = HomeSyncController(now: clock.call);
        final states = <HomeViewState>[];
        final sub = c.states.listen(states.add);

        c.acceptSnapshot(
          _snapshot(seq: 1, tServer: 5100, frozen: true, frozenSince: 5000),
        );
        await _pump();
        expect(c.state!.frozen, isTrue);
        expect(
          c.state!.frozenAt,
          DateTime.fromMillisecondsSinceEpoch(5000, isUtc: true),
        );
        expect(c.state!.frozenAt!.isUtc, isTrue);
        expect(c.state!.detectedAt, clock.now);
        expect(c.state!.seq, 1);
        expect(c.state!.residents.single.residentId, 'alice');

        // 冻结帧缺 frozenSince：以快照 tServer 作为权威冻结时刻。
        clock.advance(100);
        c.acceptSnapshot(_snapshot(seq: 2, tServer: 6000, frozen: true));
        expect(c.state!.seq, 2);
        expect(c.state!.frozen, isTrue);
        expect(
          c.state!.frozenAt,
          DateTime.fromMillisecondsSinceEpoch(6000, isUtc: true),
        );
        expect(c.state!.detectedAt, clock.now);
        await _pump();
        expect(states, hasLength(2));

        // 冻结期间 tick/断连不重复广播、不改变状态。
        clock.advance(5000);
        c.tick();
        c.onConnectionLost();
        await _pump();
        expect(states, hasLength(2));
        expect(c.state!.frozen, isTrue);
        expect(
          c.state!.frozenAt,
          DateTime.fromMillisecondsSinceEpoch(6000, isUtc: true),
        );

        // 恢复帧：解冻并清空 frozenAt/detectedAt。
        clock.advance(100);
        final unfreezeAt = clock.now;
        c.acceptSnapshot(
          _snapshot(
            seq: 3,
            tServer: 7000,
            residents: [_resident('alice', 'home-a', x: 9.0)],
          ),
        );
        await _pump();
        expect(c.state!.frozen, isFalse);
        expect(c.state!.frozenAt, isNull);
        expect(c.state!.detectedAt, isNull);
        expect(c.state!.seq, 3);
        expect(c.state!.residents.single.x, 9.0);
        expect(c.state!.receivedAt, unfreezeAt);
        expect(states, hasLength(3));
        await sub.cancel();
        await c.dispose();
      },
    );

    test('tick：超过 staleAfter 无帧则冻结（frozenAt=最后 tServer，detectedAt=本地时刻），不重复广播，新快照解冻', () async {
      final clock = _Clock(DateTime.utc(2026, 12, 17, 12));
      final c = HomeSyncController(now: clock.call); // 默认 staleAfter = 1500ms
      expect(c.staleAfter, const Duration(milliseconds: 1500));
      final states = <HomeViewState>[];
      final sub = c.states.listen(states.add);

      c.acceptSnapshot(
        _snapshot(
          seq: 4,
          tServer: 4200,
          residents: [
            _resident('alice', 'home-a', x: 1.0),
            _resident('bob', 'home-a', x: 2.0),
          ],
        ),
      );
      await _pump();
      expect(states, hasLength(1));
      final receivedAt = clock.now;

      // 恰好 1500ms：未超过阈值，不冻结。
      clock.advance(1500);
      c.tick();
      await _pump();
      expect(c.state!.frozen, isFalse);
      expect(states, hasLength(1));

      // 1501ms > 1500ms：本地判定冻结。
      clock.advance(1);
      c.tick();
      await _pump();
      final frozen = c.state!;
      expect(frozen.frozen, isTrue);
      expect(
        frozen.frozenAt,
        DateTime.fromMillisecondsSinceEpoch(4200, isUtc: true),
      );
      expect(frozen.detectedAt, clock.now);
      // 其余字段保持不变（不倒退 seq/居民/接收时刻）。
      expect(frozen.seq, 4);
      expect(frozen.tServer, 4200);
      expect(frozen.residents.map((r) => r.residentId).toList(), [
        'alice',
        'bob',
      ]);
      expect(frozen.receivedAt, receivedAt);
      expect(states, hasLength(2));

      // 重复 tick / 断连不再重复广播。
      clock.advance(10);
      c.tick();
      clock.advance(10);
      c.onConnectionLost();
      await _pump();
      expect(states, hasLength(2));

      // 下一个非冻结快照解冻并刷新 receivedAt。
      clock.advance(300);
      final unfreezeAt = clock.now;
      c.acceptSnapshot(
        _snapshot(
          seq: 5,
          tServer: 4600,
          residents: [
            _resident('alice', 'home-a', x: 3.0),
            _resident('bob', 'home-a', x: 2.0),
          ],
        ),
      );
      await _pump();
      expect(c.state!.frozen, isFalse);
      expect(c.state!.frozenAt, isNull);
      expect(c.state!.detectedAt, isNull);
      expect(c.state!.seq, 5);
      expect(c.state!.residents.first.x, 3.0);
      expect(c.state!.receivedAt, unfreezeAt);
      expect(states, hasLength(3));
      await sub.cancel();
      await c.dispose();
    });

    test('tick/onConnectionLost 接受显式时刻参数（不依赖注入时钟）', () async {
      final clock = _Clock(DateTime.utc(2026, 12, 17, 12));
      final c = HomeSyncController(now: clock.call);
      c.acceptSnapshot(_snapshot(seq: 1, tServer: 1000));
      final at = DateTime.utc(2026, 12, 17, 12, 0, 2);
      c.tick(at);
      expect(c.state!.frozen, isTrue);
      expect(
        c.state!.frozenAt,
        DateTime.fromMillisecondsSinceEpoch(1000, isUtc: true),
      );
      expect(c.state!.detectedAt, at);
      await c.dispose();

      final clock2 = _Clock(DateTime.utc(2026, 12, 17, 12));
      final c2 = HomeSyncController(now: clock2.call);
      c2.acceptSnapshot(_snapshot(seq: 1, tServer: 2000));
      final lostAt = DateTime.utc(2026, 12, 17, 12, 0, 0, 120);
      c2.onConnectionLost(lostAt);
      expect(c2.state!.frozen, isTrue);
      expect(
        c2.state!.frozenAt,
        DateTime.fromMillisecondsSinceEpoch(2000, isUtc: true),
      );
      expect(c2.state!.detectedAt, lostAt);
      await c2.dispose();
    });

    test(
      'onConnectionLost 立即冻结（frozenAt=最后 tServer，detectedAt=本地时刻）',
      () async {
        final clock = _Clock(DateTime.utc(2026, 12, 17, 12));
        final c = HomeSyncController(now: clock.call);
        final states = <HomeViewState>[];
        final sub = c.states.listen(states.add);
        c.acceptSnapshot(
          _snapshot(
            seq: 2,
            tServer: 2500,
            residents: [_resident('alice', 'home-a')],
          ),
        );
        await _pump();

        clock.advance(40); // 远小于 staleAfter：不靠超时，立即冻结。
        c.onConnectionLost();
        await _pump();
        expect(c.state!.frozen, isTrue);
        expect(
          c.state!.frozenAt,
          DateTime.fromMillisecondsSinceEpoch(2500, isUtc: true),
        );
        expect(c.state!.detectedAt, clock.now);
        expect(c.state!.seq, 2);
        expect(c.state!.residents.single.residentId, 'alice');
        expect(states, hasLength(2));

        // 重复调用与后续 tick 都不重复广播。
        c.onConnectionLost();
        c.tick();
        await _pump();
        expect(states, hasLength(2));

        // 下一个快照解冻。
        clock.advance(600);
        c.acceptSnapshot(
          _snapshot(
            seq: 3,
            tServer: 3100,
            residents: [_resident('alice', 'home-a', x: 7.0)],
          ),
        );
        expect(c.state!.frozen, isFalse);
        expect(c.state!.seq, 3);
        expect(c.state!.residents.single.x, 7.0);
        await sub.cancel();
        await c.dispose();
      },
    );
  });

  group('owner / visitor 收敛', () {
    test('两个控制器喂入等价帧收敛到同一场景（居民/位置/cellId/motion/门/seq/epoch）', () async {
      final ownerClock = _Clock(DateTime.utc(2026, 12, 17, 12));
      final visitorClock = _Clock(DateTime.utc(2026, 12, 17, 12, 0, 1));
      final owner = HomeSyncController(now: ownerClock.call);
      final visitor = HomeSyncController(now: visitorClock.call);
      final ownerEvents = <WorldEvent>[];
      final visitorEvents = <WorldEvent>[];
      final os = owner.events.listen(ownerEvents.add);
      final vs = visitor.events.listen(visitorEvents.add);

      // 同一发布序列：发布方对 owner/visitor 的 home 帧 seq/epoch/doors/residents
      // 相同（居民是 viewer 无关的共享投影）。
      final frames = <Map<String, Object?>>[
        _snapshot(
          seq: 7,
          epoch: 'ep1',
          tServer: 7000,
          residents: [
            _resident(
              'owner-ai',
              'home-a',
              x: 1.0,
              z: 2.0,
              motion: 'walk',
              cellId: 'living',
            ),
            _resident(
              'visitor-ai',
              'home-a',
              x: 3.0,
              z: 4.0,
              motion: 'idle',
              cellId: 'living',
            ),
          ],
          doors: [
            {'doorId': 'front', 'state': 'closed'},
            {'doorId': 'back', 'state': 'locked'},
          ],
        ),
        _snapshot(
          seq: 8,
          epoch: 'ep1',
          tServer: 7200,
          residents: [
            _resident(
              'owner-ai',
              'home-a',
              x: 1.4,
              z: 2.2,
              motion: 'walk',
              cellId: 'living',
            ),
            _resident(
              'visitor-ai',
              'home-a',
              x: 3.2,
              z: 4.1,
              motion: 'sit',
              cellId: 'kitchen',
            ),
          ],
          doors: [
            {'doorId': 'front', 'state': 'open'},
            {'doorId': 'back', 'state': 'locked'},
          ],
        ),
        _snapshot(
          seq: 9,
          epoch: 'ep1',
          tServer: 7400,
          residents: [
            _resident(
              'owner-ai',
              'home-a',
              x: 1.6,
              z: 2.4,
              motion: 'sit',
              cellId: 'kitchen',
            ),
            _resident(
              'visitor-ai',
              'home-a',
              x: 3.2,
              z: 4.1,
              motion: 'sit',
              cellId: 'kitchen',
            ),
          ],
          doors: [
            {'doorId': 'front', 'state': 'open'},
            {'doorId': 'back', 'state': 'open'},
          ],
        ),
      ];
      final event = _event(
        'we-ep1-3',
        seq: 9,
        epoch: 'ep1',
        kind: 'visit.ended',
        actorId: 'visitor-ai',
      );
      for (final frame in frames) {
        owner.acceptSnapshot(frame);
        visitor.acceptSnapshot(frame);
        ownerClock.advance(200);
        visitorClock.advance(200);
      }
      owner.acceptEvent(event);
      visitor.acceptEvent(event);

      expect(owner.state, isNotNull);
      expect(visitor.state, isNotNull);
      expect(_scene(owner.state!), _scene(visitor.state!));

      // 场景内容逐项核对。
      final scene = owner.state!;
      expect(scene.epoch, 'ep1');
      expect(scene.seq, 9);
      expect(scene.tServer, 7400);
      expect(scene.residents.map((r) => r.residentId).toList(), [
        'owner-ai',
        'visitor-ai',
      ]);
      expect(scene.residents.map((r) => r.x).toList(), [1.6, 3.2]);
      expect(scene.residents.map((r) => r.z).toList(), [2.4, 4.1]);
      expect(scene.residents.map((r) => r.cellId).toList(), [
        'kitchen',
        'kitchen',
      ]);
      expect(scene.residents.map((r) => r.motion).toList(), ['sit', 'sit']);
      expect(scene.doors.map((d) => d.toJson()).toList(), [
        {'doorId': 'front', 'state': 'open'},
        {'doorId': 'back', 'state': 'open'},
      ]);

      await _pump();
      expect(ownerEvents.map((e) => e.eventId).toList(), ['we-ep1-3']);
      expect(visitorEvents.map((e) => e.eventId).toList(), ['we-ep1-3']);

      // 本地时钟不同，但本地判定冻结的权威时刻（tServer）与场景仍一致。
      final tickAt = DateTime.utc(2026, 12, 17, 12, 0, 10);
      owner.tick(tickAt);
      visitor.tick(tickAt);
      expect(owner.state!.frozen, isTrue);
      expect(visitor.state!.frozen, isTrue);
      expect(owner.state!.frozenAt, visitor.state!.frozenAt);
      expect(
        owner.state!.frozenAt,
        DateTime.fromMillisecondsSinceEpoch(7400, isUtc: true),
      );
      expect(_scene(owner.state!), _scene(visitor.state!));
      // 各自的本地接收/发现时刻按各自时钟记录。
      expect(
        owner.state!.receivedAt,
        DateTime.utc(2026, 12, 17, 12, 0, 0, 400),
      );
      expect(
        visitor.state!.receivedAt,
        DateTime.utc(2026, 12, 17, 12, 0, 1, 400),
      );
      await os.cancel();
      await vs.cancel();
      await owner.dispose();
      await visitor.dispose();
    });
  });

  group('reset 与非法载荷', () {
    test('reset 清空状态、事件去重表、撤权锁与 epoch 记录', () async {
      final clock = _Clock(DateTime.utc(2026, 12, 17, 12));
      final c = HomeSyncController(now: clock.call);
      final events = <WorldEvent>[];
      final sub = c.events.listen(events.add);

      c.acceptSnapshot(_snapshot(seq: 4, epoch: 'ep1'));
      c.acceptEvent(_event('we-ep1-1', epoch: 'ep1'));
      c.acceptSnapshot(
        _snapshot(
          seq: 5,
          epoch: 'ep1',
          residents: const [],
          doors: const [],
          revoked: true,
          reason: 'visit_ended',
        ),
      );
      expect(c.state!.revoked, isTrue);

      c.reset();
      expect(c.state, isNull);
      expect(c.stateFor('home-a'), isNull);
      expect(c.spaces, isEmpty);

      // 去重表已清空：同一事件重新广播（随后重复仍被去重）。
      c.acceptEvent(_event('we-ep1-1', epoch: 'ep1'));
      c.acceptEvent(_event('we-ep1-1', epoch: 'ep1'));
      await _pump();
      expect(events.map((e) => e.eventId).toList(), ['we-ep1-1', 'we-ep1-1']);

      // 撤权锁与 epoch 记录已清空：同 epoch、更小 seq 的非撤权快照也能重建。
      c.acceptSnapshot(
        _snapshot(
          seq: 1,
          epoch: 'ep1',
          residents: [_resident('alice', 'home-a')],
        ),
      );
      expect(c.state!.revoked, isFalse);
      expect(c.state!.seq, 1);
      expect(c.state!.residents.single.residentId, 'alice');
      await sub.cancel();
      await c.dispose();
    });

    test('非法载荷静默忽略，不污染场景也不广播', () async {
      final clock = _Clock(DateTime.utc(2026, 12, 17, 12));
      final c = HomeSyncController(now: clock.call);
      final states = <HomeViewState>[];
      final events = <WorldEvent>[];
      final revocations = <HomeRevocation>[];
      final s1 = c.states.listen(states.add);
      final s2 = c.events.listen(events.add);
      final s3 = c.revocations.listen(revocations.add);

      c.acceptSnapshot(_snapshot(seq: 3, tServer: 3000));
      await _pump();
      expect(c.state!.seq, 3);

      final invalidSnapshots = <Map<String, Object?>>[
        {'spaceId': 'home-a'},
        _snapshot(
          seq: 4,
          residents: [_resident('alice', 'home-a', motion: 'fly')],
        ),
        {..._snapshot(seq: 4), 'frozen': 'yes'},
        {..._snapshot(seq: 4), 'frozen': true, 'frozenSince': -1},
        {..._snapshot(seq: 4), 'frozenSince': 100},
        {..._snapshot(seq: 4), 'revoked': 'yes'},
        {..._snapshot(seq: 4), 'revoked': true, 'reason': 7},
        {..._snapshot(seq: 4), 'revoked': true, 'reason': 'x' * 65},
        {..._snapshot(seq: 4), 'epoch': ''},
        {..._snapshot(seq: 4), 'seq': -1},
      ];
      for (final payload in invalidSnapshots) {
        expect(
          () => c.acceptSnapshot(payload),
          returnsNormally,
          reason: '$payload',
        );
      }
      final invalidEvents = <Map<String, Object?>>[
        {'spaceId': 'home-a'},
        {..._event('bad', epoch: 'ep1'), 'epoch': ''},
        {..._event('bad', epoch: 'ep1'), 'epoch': 7},
        {..._event('bad'), 'kind': 3},
        {..._event('bad'), 'seq': 'one'},
      ];
      for (final payload in invalidEvents) {
        expect(
          () => c.acceptEvent(payload),
          returnsNormally,
          reason: '$payload',
        );
      }
      await _pump();
      expect(states, hasLength(1));
      expect(events, isEmpty);
      expect(revocations, isEmpty);
      expect(c.state!.seq, 3);
      expect(c.state!.residents.single.residentId, 'alice');
      expect(c.state!.revoked, isFalse);
      await s1.cancel();
      await s2.cancel();
      await s3.cancel();
      await c.dispose();
    });

    test('不同空间独立收敛，撤权只影响对应空间', () async {
      final clock = _Clock(DateTime.utc(2026, 12, 17, 12));
      final c = HomeSyncController(now: clock.call);
      c.acceptSnapshot(_snapshot(space: 'home-a', epoch: 'ep1', seq: 1));
      c.acceptSnapshot(
        _snapshot(
          space: 'home-b',
          epoch: 'ep1',
          seq: 1,
          residents: [_resident('carol', 'home-b')],
        ),
      );
      expect(c.stateFor('home-a')!.residents.single.residentId, 'alice');
      expect(c.stateFor('home-b')!.residents.single.residentId, 'carol');
      // state 读取最近触及的空间。
      expect(c.state!.spaceId, 'home-b');

      c.acceptSnapshot(
        _snapshot(
          space: 'home-a',
          epoch: 'ep1',
          seq: 2,
          residents: const [],
          doors: const [],
          revoked: true,
          reason: 'visit_ended',
        ),
      );
      expect(c.stateFor('home-a')!.revoked, isTrue);
      expect(c.stateFor('home-a')!.residents, isEmpty);
      expect(c.stateFor('home-b')!.revoked, isFalse);
      expect(c.stateFor('home-b')!.residents.single.residentId, 'carol');

      // home-b 仍在正常推进。
      c.acceptSnapshot(
        _snapshot(
          space: 'home-b',
          epoch: 'ep1',
          seq: 2,
          tServer: 2000,
          residents: [_resident('carol', 'home-b', x: 6.0)],
        ),
      );
      expect(c.stateFor('home-b')!.seq, 2);
      expect(c.stateFor('home-b')!.residents.single.x, 6.0);
      await c.dispose();
    });
  });

  group('R3/W3 routeWorldStreamFrame', () {
    Map<String, Object?> streetSnapshot(String space, int seq) => {
      'spaceId': space,
      'epoch': 'ep1',
      'seq': seq,
      'tServer': 1000 + seq,
      'full': true,
      'residents': [_resident('alice', space, location: 'indoor')],
    };

    test(
      'home:true snapshots reach only home sync; street frames only world sync',
      () {
        final world = WorldSyncController();
        final home = HomeSyncController();

        routeWorldStreamFrame(
          'world.snapshot',
          _snapshot(space: 'home-a', seq: 2),
          worldSync: world,
          homeSync: home,
        );
        expect(home.stateFor('home-a')?.seq, 2);
        expect(world.latest('home-a'), isNull);

        routeWorldStreamFrame(
          'world.snapshot',
          streetSnapshot('street', 1),
          worldSync: world,
          homeSync: home,
        );
        expect(world.latest('street')?.seq, 1);
        expect(home.stateFor('street'), isNull);

        // A home:false frame for the same space as the home subscription must
        // not overwrite the interior state in the home controller.
        routeWorldStreamFrame(
          'world.snapshot',
          {...streetSnapshot('home-a', 9)},
          worldSync: world,
          homeSync: home,
        );
        expect(world.latest('home-a')?.seq, 9);
        expect(home.stateFor('home-a')?.seq, 2);
        expect(home.stateFor('home-a')!.residents.single.spaceId, 'home-a');
      },
    );

    test(
      'events are routed to home sync only for home-synced spaces',
      () async {
        final world = WorldSyncController();
        final home = HomeSyncController();
        final homeEvents = <String>[];
        final worldEvents = <String>[];
        final homeSub = home.events.listen((e) => homeEvents.add(e.eventId));
        final worldSub = world.events.listen((e) => worldEvents.add(e.eventId));
        addTearDown(() async {
          await homeSub.cancel();
          await worldSub.cancel();
          await home.dispose();
          await world.dispose();
        });

        routeWorldStreamFrame(
          'world.snapshot',
          _snapshot(space: 'home-a', seq: 2),
          worldSync: world,
          homeSync: home,
        );
        routeWorldStreamFrame(
          'world.event',
          _event('e-home', space: 'home-a', epoch: 'ep1'),
          worldSync: world,
          homeSync: home,
        );
        routeWorldStreamFrame(
          'world.event',
          _event('e-street', space: 'street', epoch: 'ep1'),
          worldSync: world,
          homeSync: home,
        );
        await Future<void>.delayed(Duration.zero);
        expect(homeEvents, ['e-home']);
        expect(worldEvents, ['e-home', 'e-street']);
      },
    );
  });

  group('R3/W3 local freeze cause (reconnect recovery)', () {
    test('isFrozenByConnection tracks local timeout/loss, not host-frozen snapshots', () async {
      final c = HomeSyncController();
      expect(c.isFrozenByConnection('home-a'), isFalse);

      // Host snapshot marked frozen: the host is still online and pushing.
      c.acceptSnapshot(
        _snapshot(seq: 1, tServer: 1000, frozen: true, frozenSince: 900),
      );
      expect(c.state!.frozen, isTrue);
      expect(c.isFrozenByConnection('home-a'), isFalse);

      // A fresh frame (even host-frozen) clears the local marker.
      c.acceptSnapshot(_snapshot(seq: 2, tServer: 2000));
      expect(c.isFrozenByConnection('home-a'), isFalse);

      // Local stale timeout -> connection freeze.
      c.tick(DateTime.now().add(const Duration(seconds: 10)));
      expect(c.state!.frozen, isTrue);
      expect(c.isFrozenByConnection('home-a'), isTrue);

      c.acceptSnapshot(
        _snapshot(seq: 3, tServer: 3000, frozen: true, frozenSince: 2500),
      );
      expect(c.isFrozenByConnection('home-a'), isFalse);

      // Connection loss -> local freeze. A resubscribe receipt keeps the marker
      // (its initial snapshot has not arrived yet); the snapshot clears it.
      c.acceptSnapshot(_snapshot(seq: 4, tServer: 4000));
      c.onConnectionLost();
      expect(c.state!.frozen, isTrue);
      expect(c.isFrozenByConnection('home-a'), isTrue);
      c.acceptReceipt(_receipt(seq: 5));
      expect(c.isFrozenByConnection('home-a'), isTrue);
      c.acceptSnapshot(_snapshot(seq: 5, tServer: 5000));
      expect(c.state!.frozen, isFalse);
      expect(c.isFrozenByConnection('home-a'), isFalse);

      // A new connection loss or reset ends/clears the local freeze state.
      c.onConnectionLost();
      expect(c.isFrozenByConnection('home-a'), isTrue);
      c.reset();
      expect(c.isFrozenByConnection('home-a'), isFalse);
      await c.dispose();
    });
  });

  group('R3/W5 对象全量 / 恢复代次收敛', () {
    final objects = [
      {
        'objectId': 'light:ldk:ceiling',
        'kind': 'light',
        'roomId': 'ldk',
        'revision': 1,
        'state': 'on',
      },
      {
        'objectId': 'furn:seat-1',
        'kind': 'seat',
        'roomId': 'ldk',
        'revision': 2,
        'state': 'occupied',
        'occupiedBySelf': true,
      },
    ];

    test('snapshot objects and generation converge with latest-wins', () async {
      final c = HomeSyncController(now: _Clock(DateTime.utc(2026, 12, 17, 12)).call);
      c.acceptSnapshot({
        ..._snapshot(seq: 1),
        'objects': objects,
        'generation': 3,
      });
      expect(c.state!.objectsKnown, isTrue);
      expect(c.state!.objects, hasLength(2));
      expect(c.state!.objects.last.occupiedBySelf, isTrue);
      expect(c.state!.generation, 3);

      // A duplicate/older seq is still dropped as a whole.
      c.acceptSnapshot({
        ..._snapshot(seq: 1),
        'objects': const <Object?>[],
        'generation': 9,
      });
      expect(c.state!.objects, hasLength(2));
      expect(c.state!.generation, 3);

      // A newer snapshot replaces the whole set, including an empty list.
      c.acceptSnapshot({
        ..._snapshot(seq: 2, tServer: 2000),
        'objects': const <Object?>[],
        'generation': 4,
      });
      expect(c.state!.objects, isEmpty);
      expect(c.state!.objectsKnown, isTrue);
      expect(c.state!.generation, 4);
      await c.dispose();
    });

    test('older host snapshots without objects keep the previous set', () async {
      final c = HomeSyncController(now: _Clock(DateTime.utc(2026, 12, 17, 12)).call);
      c.acceptSnapshot({
        ..._snapshot(seq: 1),
        'objects': objects,
        'generation': 3,
      });
      c.acceptSnapshot(_snapshot(seq: 2, tServer: 2000));
      expect(c.state!.objectsKnown, isTrue);
      expect(c.state!.objects, hasLength(2));
      expect(c.state!.generation, 3);
      await c.dispose();
    });

    test('revoked frame clears objects and freezes objectsKnown', () async {
      final c = HomeSyncController(now: _Clock(DateTime.utc(2026, 12, 17, 12)).call);
      c.acceptSnapshot({
        ..._snapshot(seq: 1),
        'objects': objects,
        'generation': 3,
      });
      c.acceptSnapshot(
        _snapshot(seq: 2, tServer: 2000, revoked: true, reason: 'blocked'),
      );
      expect(c.state!.revoked, isTrue);
      expect(c.state!.revokeReason, 'blocked');
      expect(c.state!.objects, isEmpty);
      expect(c.state!.objectsKnown, isFalse);
      expect(c.state!.generation, 3);
      await c.dispose();
    });

    test('freeze keeps the objects and generation intact', () async {
      final clock = _Clock(DateTime.utc(2026, 12, 17, 12));
      final c = HomeSyncController(now: clock.call);
      c.acceptSnapshot({
        ..._snapshot(seq: 1, tServer: 1000),
        'objects': objects,
        'generation': 3,
      });
      clock.advance(2000);
      c.tick();
      expect(c.state!.frozen, isTrue);
      expect(c.state!.objects, hasLength(2));
      expect(c.state!.objectsKnown, isTrue);
      expect(c.state!.generation, 3);
      await c.dispose();
    });

    test('object events keep objectId/objectRevision/claimId', () async {
      final c = HomeSyncController(now: _Clock(DateTime.utc(2026, 12, 17, 12)).call);
      final events = <WorldEvent>[];
      final sub = c.events.listen(events.add);
      c.acceptEvent({
        'spaceId': 'home-a',
        'seq': 7,
        'eventId': 'ev-1',
        'kind': 'seat.occupied',
        'actorId': 'home-a',
        'objectId': 'furn:seat-1',
        'objectRevision': 5,
        'claimId': 'claim-1',
        'epoch': 'ep1',
      });
      await _pump();
      expect(events.single.kind, 'seat.occupied');
      expect(events.single.objectId, 'furn:seat-1');
      expect(events.single.objectRevision, 5);
      expect(events.single.claimId, 'claim-1');
      // Invalid object fields reject the whole event.
      c.acceptEvent({
        'spaceId': 'home-a',
        'seq': 8,
        'eventId': 'ev-2',
        'kind': 'seat.occupied',
        'actorId': 'home-a',
        'objectRevision': -1,
      });
      await _pump();
      expect(events, hasLength(1));
      await sub.cancel();
      await c.dispose();
    });
  });
}
