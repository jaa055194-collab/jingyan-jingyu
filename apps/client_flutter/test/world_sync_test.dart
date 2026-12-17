import 'package:client_flutter/features/world/world_sync.dart';
import 'package:client_flutter/net/world_api.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, Object?> _resident(String id, String space, {String motion = 'idle'}) => {
      'residentId': id,
      'spaceId': space,
      'position': {'x': 1.0, 'y': 0.0, 'z': 2.0},
      'motion': motion,
      'updatedAt': '2026-12-11T00:00:00.000Z',
    };

Map<String, Object?> _snapshot({
  String space = 'villa',
  String epoch = 'e1',
  int seq = 1,
  int tServer = 1000,
  List<Map<String, Object?>>? residents,
  List<Map<String, Object?>>? doors,
  bool home = false,
  bool frozen = false,
  int? frozenSince,
  bool revoked = false,
  String? reason,
}) =>
    {
      'spaceId': space,
      'epoch': epoch,
      'seq': seq,
      'tServer': tServer,
      'full': true,
      'residents': residents ?? [_resident('ai', space)],
      'doors': doors ?? [],
      if (home) 'home': true,
      if (frozen) 'frozen': true,
      'frozenSince': ?frozenSince,
      if (revoked) 'revoked': true,
      'reason': ?reason,
    };

Map<String, Object?> _event(
  String eventId, {
  String space = 'villa',
  int seq = 1,
  String kind = 'door.changed',
  String actorId = 'ai',
  String? epoch,
}) =>
    {
      'spaceId': space,
      'seq': seq,
      'eventId': eventId,
      'kind': kind,
      'actorId': actorId,
      'epoch': ?epoch,
    };

void main() {
  group('WorldSnapshot 解析', () {
    test('合法快照解析居民与门', () {
      final snap = WorldSnapshot.fromJson(_snapshot(
        residents: [_resident('ai', 'villa', motion: 'walk')],
        doors: [
          {'doorId': 'front', 'state': 'open'},
        ],
      ));
      expect(snap.spaceId, 'villa');
      expect(snap.seq, 1);
      expect(snap.residents.single.motion, 'walk');
      expect(snap.doors.single.state, 'open');
    });

    test('非法居民 motion 整帧拒绝', () {
      expect(
        () => WorldSnapshot.fromJson(_snapshot(residents: [
          _resident('ai', 'villa', motion: 'fly'),
        ])),
        throwsFormatException,
      );
    });

    test('缺字段拒绝', () {
      expect(() => WorldSnapshot.fromJson({'spaceId': 'villa'}),
          throwsFormatException);
    });

    test('旧快照缺新可选字段时取默认值', () {
      final snap = WorldSnapshot.fromJson(_snapshot());
      expect(snap.home, isFalse);
      expect(snap.frozen, isFalse);
      expect(snap.frozenSince, isNull);
      expect(snap.revoked, isFalse);
      expect(snap.reason, isNull);
    });

    test('新可选字段 home/frozen/frozenSince/revoked/reason 解析', () {
      final frozen = WorldSnapshot.fromJson(
        _snapshot(home: true, frozen: true, frozenSince: 500),
      );
      expect(frozen.home, isTrue);
      expect(frozen.frozen, isTrue);
      expect(frozen.frozenSince, 500);
      expect(frozen.revoked, isFalse);
      expect(frozen.reason, isNull);

      final revoked = WorldSnapshot.fromJson(_snapshot(
        home: true,
        revoked: true,
        reason: 'invitation_revoked',
        residents: const [],
        doors: const [],
      ));
      expect(revoked.home, isTrue);
      expect(revoked.revoked, isTrue);
      expect(revoked.reason, 'invitation_revoked');
      expect(revoked.frozen, isFalse);
      expect(revoked.frozenSince, isNull);
    });

    test('新可选字段类型/取值非法整帧拒绝', () {
      final bad = <Map<String, Object?>>[
        {..._snapshot(), 'home': 'yes'},
        {..._snapshot(), 'frozen': 1},
        {..._snapshot(), 'frozen': true, 'frozenSince': 'soon'},
        {..._snapshot(), 'frozen': true, 'frozenSince': -1},
        // frozenSince 只能随 frozen=true 出现（与协议层解码一致）。
        {..._snapshot(), 'frozenSince': 500},
        {..._snapshot(), 'revoked': 'yes'},
        {..._snapshot(), 'revoked': true, 'reason': 7},
        {..._snapshot(), 'revoked': true, 'reason': 'x' * 65},
        // reason 只能随 revoked=true 出现（与协议层解码一致）。
        {..._snapshot(), 'reason': 'visit_ended'},
      ];
      for (final payload in bad) {
        expect(
          () => WorldSnapshot.fromJson(payload),
          throwsFormatException,
          reason: '$payload',
        );
      }
    });
  });

  group('WorldActionResult / WorldDoor 解析', () {
    test('动作结果解析', () {
      final r = WorldActionResult.fromJson({
        'kind': 'door.open',
        'spaceId': 'villa',
        'doorId': 'front',
        'doorState': 'open',
        'duplicate': true,
      });
      expect(r.kind, 'door.open');
      expect(r.doorState, 'open');
      expect(r.duplicate, isTrue);
    });

    test('非法动作结果拒绝', () {
      expect(() => WorldActionResult.fromJson({'kind': 'wave'}),
          throwsFormatException);
    });

    test('门状态白名单', () {
      expect(WorldDoor.fromJson({'doorId': 'front', 'state': 'locked'}).state,
          'locked');
      expect(() => WorldDoor.fromJson({'doorId': 'front', 'state': 'ajar'}),
          throwsFormatException);
    });
  });

  group('WorldSyncController 收敛', () {
    test('latest-wins：旧/重复 seq 丢弃', () async {
      final c = WorldSyncController();
      final emitted = <WorldSnapshot>[];
      final sub = c.snapshots.listen(emitted.add);
      c.acceptSnapshot(_snapshot(seq: 5));
      c.acceptSnapshot(_snapshot(seq: 3));
      c.acceptSnapshot(_snapshot(seq: 5));
      c.acceptSnapshot(_snapshot(seq: 6));
      await Future<void>.delayed(Duration.zero);
      expect(emitted.length, 2);
      expect(c.latest('villa')!.seq, 6);
      await sub.cancel();
      await c.dispose();
    });

    test('epoch 变化整空间重置', () async {
      final c = WorldSyncController();
      c.acceptSnapshot(_snapshot(epoch: 'e1', seq: 9));
      c.acceptSnapshot(_snapshot(epoch: 'e2', seq: 1));
      await Future<void>.delayed(Duration.zero);
      expect(c.latest('villa')!.epoch, 'e2');
      expect(c.latest('villa')!.seq, 1);
      await c.dispose();
    });

    test('非法载荷丢弃，不污染场景', () async {
      final c = WorldSyncController();
      final emitted = <WorldSnapshot>[];
      final sub = c.snapshots.listen(emitted.add);
      c.acceptSnapshot({'spaceId': 'villa'}); // 缺字段
      await Future<void>.delayed(Duration.zero);
      expect(emitted, isEmpty);
      expect(c.latest('villa'), isNull);
      await sub.cancel();
      await c.dispose();
    });

    test('事件按 eventId 去重', () async {
      final c = WorldSyncController();
      final emitted = <WorldEvent>[];
      final sub = c.events.listen(emitted.add);
      Map<String, Object?> event(String id) => {
            'spaceId': 'villa',
            'seq': 1,
            'eventId': id,
            'kind': 'door.changed',
            'actorId': 'ai',
          };
      c.acceptEvent(event('x'));
      c.acceptEvent(event('x'));
      c.acceptEvent(event('y'));
      await Future<void>.delayed(Duration.zero);
      expect(emitted.length, 2);
      await sub.cancel();
      await c.dispose();
    });

    test('reset 清空空间状态', () {
      final c = WorldSyncController();
      c.acceptSnapshot(_snapshot());
      expect(c.latest('villa'), isNotNull);
      c.reset();
      expect(c.latest('villa'), isNull);
    });

    test('事件 epoch 解析：缺失为 null，非法 epoch 拒绝', () {
      expect(WorldEvent.fromJson(_event('x', epoch: 'ep-1')).epoch, 'ep-1');
      expect(WorldEvent.fromJson(_event('x')).epoch, isNull);
      for (final raw in <Object?>['', 7, 'e' * 65]) {
        expect(
          () => WorldEvent.fromJson({..._event('x'), 'epoch': raw}),
          throwsFormatException,
          reason: '$raw',
        );
      }
    });

    test('事件 epoch 变化清空去重表（同 eventId 在新 epoch 重新广播）', () async {
      final c = WorldSyncController();
      final emitted = <WorldEvent>[];
      final sub = c.events.listen(emitted.add);
      c.acceptEvent(_event('x', epoch: 'e1'));
      c.acceptEvent(_event('x', epoch: 'e1')); // 同 epoch 重复：丢弃
      c.acceptEvent(_event('x', epoch: 'e2')); // 新 epoch：清表后重新广播
      c.acceptEvent(_event('x', epoch: 'e2')); // 新 epoch 内重复：丢弃
      c.acceptEvent(_event('legacy-1')); // 旧宿主事件（无 epoch）沿用当前表
      c.acceptEvent(_event('legacy-1')); // 重复丢弃
      c.acceptEvent(_event('x', epoch: 'e2')); // 仍在 e2 表内：丢弃
      await Future<void>.delayed(Duration.zero);
      expect(emitted.map((e) => e.eventId).toList(), ['x', 'x', 'legacy-1']);
      expect(emitted.map((e) => e.epoch).toList(), ['e1', 'e2', null]);
      await sub.cancel();
      await c.dispose();
    });

    test('快照 epoch 变化清空事件去重表', () async {
      final c = WorldSyncController();
      final emitted = <WorldEvent>[];
      final sub = c.events.listen(emitted.add);
      c.acceptSnapshot(_snapshot(epoch: 'e1', seq: 1));
      // 先让去重桶切到 e2 并记住 x（场景仍是 e1）。
      c.acceptEvent(_event('x', epoch: 'e2'));
      c.acceptEvent(_event('x', epoch: 'e2')); // 同桶重复：丢弃
      // 场景快照进入 e2：即便去重桶已是 e2，也要清空旧表。
      c.acceptSnapshot(_snapshot(epoch: 'e2', seq: 1));
      c.acceptEvent(_event('x', epoch: 'e2')); // 清表后重新广播
      c.acceptEvent(_event('x', epoch: 'e2')); // 重复丢弃
      await Future<void>.delayed(Duration.zero);
      expect(emitted.length, 2);
      expect(c.latest('villa')!.epoch, 'e2');
      await sub.cancel();
      await c.dispose();
    });

    test('revoked 快照清空空间并广播终止帧，新订阅快照可重建', () async {
      final c = WorldSyncController();
      final emitted = <WorldSnapshot>[];
      final sub = c.snapshots.listen(emitted.add);
      c.acceptSnapshot(_snapshot(epoch: 'e1', seq: 3));
      c.acceptSnapshot(_snapshot(
        epoch: 'e1',
        seq: 4,
        revoked: true,
        reason: 'invitation_revoked',
        residents: const [],
        doors: const [],
      ));
      await Future<void>.delayed(Duration.zero);
      // 终止帧不留在 latest：空间立即从场景消失，但终止帧仍然广播出去。
      expect(c.latest('villa'), isNull);
      expect(c.watchedSpaces, isEmpty);
      expect(emitted.length, 2);
      expect(emitted.last.revoked, isTrue);
      expect(emitted.last.reason, 'invitation_revoked');
      expect(emitted.last.residents, isEmpty);
      // 新订阅（同 epoch 重新计数 seq）从新全量快照重建，不被当旧帧丢弃。
      c.acceptSnapshot(_snapshot(epoch: 'e1', seq: 1));
      await Future<void>.delayed(Duration.zero);
      expect(c.latest('villa')!.seq, 1);
      expect(c.latest('villa')!.revoked, isFalse);
      expect(emitted.length, 3);
      await sub.cancel();
      await c.dispose();
    });

    test('reset 清空事件去重表与 epoch 记录', () async {
      final c = WorldSyncController();
      final emitted = <WorldEvent>[];
      final sub = c.events.listen(emitted.add);
      c.acceptSnapshot(_snapshot());
      c.acceptEvent(_event('x', epoch: 'e1'));
      c.reset();
      expect(c.latest('villa'), isNull);
      // reset 后同一 eventId/epoch 也重新广播（去重表连同 epoch 一并清空）。
      c.acceptEvent(_event('x', epoch: 'e1'));
      c.acceptEvent(_event('x', epoch: 'e1'));
      await Future<void>.delayed(Duration.zero);
      expect(emitted.length, 2);
      await sub.cancel();
      await c.dispose();
    });
  });
}