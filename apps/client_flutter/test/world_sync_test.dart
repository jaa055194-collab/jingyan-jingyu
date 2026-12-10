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
  List<Map<String, Object?>>? residents,
  List<Map<String, Object?>>? doors,
}) =>
    {
      'spaceId': space,
      'epoch': epoch,
      'seq': seq,
      'tServer': 1000,
      'full': true,
      'residents': residents ?? [_resident('ai', space)],
      'doors': doors ?? [],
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
  });
}