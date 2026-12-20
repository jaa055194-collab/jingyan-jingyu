/// R3/W5 协议扩展：`world.snapshot` 的 `objects`/`generation`、`world.event`
/// 的对象字段与新 kind、`WorldRevokeReason` 追加、路由常量。
///
/// 仅追加：旧帧（无新字段）继续可解析；新字段严格校验（上限/长度/形状）。
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

void main() {
  test('world.snapshot：objects 空数组也显式写出；revoked 帧不带 objects；codec 接受空数组', () {
    final at = DateTime.utc(2026, 12, 20, 12);
    final frame = WorldSnapshotFrame(
      id: 'f1',
      at: at,
      spaceId: 'owner_b',
      epoch: 'epoch-1',
      seq: 1,
      tServer: 1000,
      residents: const <Map<String, Object?>>[],
      objects: const <Map<String, Object?>>[],
    );
    final payload = frame.payload();
    expect(payload.containsKey('objects'), isTrue);
    expect(payload['objects'], isEmpty);
    final decoded = decodeFrameMap({
      'v': protocolVersion,
      'id': 'f1',
      'at': at.toIso8601String(),
      'type': 'world.snapshot',
      'payload': payload,
    });
    expect(decoded.isOk, isTrue, reason: decoded.failureOrNull?.message);
    expect((decoded.value as WorldSnapshotFrame).objects, isEmpty);

    final revoked = WorldSnapshotFrame(
      id: 'f2',
      at: at,
      spaceId: 'owner_b',
      epoch: 'epoch-1',
      seq: 2,
      tServer: 1000,
      residents: const <Map<String, Object?>>[],
      revoked: true,
      reason: WorldRevokeReason.visitEnded,
    );
    expect(revoked.payload().containsKey('objects'), isFalse);
  });

  test('WorldInteractReasons 常量稳定（含 host_absent/action_not_supported/slot_not_found）', () {
    expect(WorldInteractReasons.hostAbsent, 'host_absent');
    expect(WorldInteractReasons.actionNotSupported, 'action_not_supported');
    expect(WorldInteractReasons.slotNotFound, 'slot_not_found');
    expect(WorldInteractReasons.seatOccupied, 'seat_occupied');
  });

  final at = DateTime.utc(2026, 12, 20, 12);
  Result<Frame> decodeRaw(Map<String, Object?> payload, {String type = 'world.snapshot'}) =>
      decodeFrameMap({
        'v': protocolVersion,
        'id': 'f1',
        'at': at.toIso8601String(),
        'type': type,
        'payload': payload,
      });

  Map<String, Object?> snapshotPayload({
    Object? objects,
    Object? generation,
    bool revoked = false,
  }) {
    final payload = <String, Object?>{
      'spaceId': 'owner_b',
      'epoch': 'e1',
      'seq': 3,
      'tServer': 1000,
      'residents': <Object?>[],
      'doors': <Object?>[],
      'visits': <Object?>[],
      if (revoked) 'revoked': true,
      if (revoked) 'reason': 'blocked',
    };
    if (objects != null) payload['objects'] = objects;
    if (generation != null) payload['generation'] = generation;
    return payload;
  }

  Map<String, Object?> objectJson({
    String objectId = 'furn:StudyChair',
    String kind = 'seat',
    String roomId = 'study',
    int revision = 2,
    String state = 'occupied',
    Map<String, Object?> extra = const <String, Object?>{},
  }) => <String, Object?>{
    'objectId': objectId,
    'kind': kind,
    'roomId': roomId,
    'revision': revision,
    'state': state,
    ...extra,
  };

  group('world.snapshot objects/generation', () {
    test('新字段往返一致（self 标记/坐标/代次；不含占用者身份）', () {
      final objects = <Map<String, Object?>>[
        objectJson(
          objectId: 'light:study:ceiling',
          kind: 'light',
          state: 'on',
          revision: 1,
        ),
        objectJson(
          extra: {'occupiedBySelf': true, 'x': 1.0, 'z': 2.0, 'yaw': 0.0},
        ),
        objectJson(
          objectId: 'furn:PlantTea',
          kind: 'item',
          roomId: 'tea',
          state: 'held',
          revision: 4,
          extra: {'heldBySelf': true, 'x': 3.0, 'z': -6.0, 'yaw': 0.0},
        ),
      ];
      final frame = WorldSnapshotFrame(
        id: 'ws-owner_b-3',
        at: at,
        spaceId: 'owner_b',
        epoch: 'e1',
        seq: 3,
        tServer: 1000,
        residents: const <Map<String, Object?>>[],
        objects: objects,
        generation: 2,
      );
      final payload = frame.toEnvelope()['payload']! as Map<String, Object?>;
      expect(payload['generation'], 2);
      expect((payload['objects']! as List).length, 3);
      final back = decodeFrame(encodeFrame(frame)).unwrap() as WorldSnapshotFrame;
      expect(back.generation, 2);
      expect(back.objects.length, 3);
      expect(back.objects[1]['objectId'], 'furn:StudyChair');
      expect(back.objects[1]['occupiedBySelf'], isTrue);
      expect(back.objects[2]['heldBySelf'], isTrue);
      expect(back.objects[0].containsKey('x'), isFalse);
      // 不泄露占用者身份：对象 JSON 里没有 residentId/holderId 字段。
      for (final object in back.objects) {
        expect(object.containsKey('residentId'), isFalse);
        expect(object.containsKey('holderId'), isFalse);
      }
    });

    test('旧帧（无 objects/generation）兼容：缺省空列表/null', () {
      final decoded = decodeRaw(snapshotPayload());
      expect(decoded.isOk, isTrue);
      final frame = decoded.unwrap() as WorldSnapshotFrame;
      expect(frame.objects, isEmpty);
      expect(frame.generation, isNull);
    });

    test('objects 上限 96：96 通过、97 拒绝', () {
      final ok = [
        for (var i = 0; i < maxWorldSnapshotObjects; i++)
          objectJson(objectId: 'furn:F$i', kind: 'item', state: 'placed'),
      ];
      expect(decodeRaw(snapshotPayload(objects: ok, generation: 0)).isOk, isTrue);
      final tooMany = [
        for (var i = 0; i <= maxWorldSnapshotObjects; i++)
          objectJson(objectId: 'furn:F$i', kind: 'item', state: 'placed'),
      ];
      expect(
        decodeRaw(snapshotPayload(objects: tooMany)).failureOrNull?.code,
        FailureCode.invalidArgument,
      );
    });

    test('对象字段严格：未知字段/坏 kind/坏 state/坏 objectId/非布尔 self 标记拒绝', () {
      final badCases = <Object?>[
        [objectJson(extra: {'residentId': 'leak'})],
        [objectJson(kind: 'sofa')],
        [objectJson(state: 'broken')],
        [objectJson(objectId: 'bad id!')],
        [objectJson(extra: {'occupiedBySelf': 'yes'})],
        [objectJson(extra: {'heldBySelf': true})], // state=occupied 不能 heldBySelf
        [objectJson(objectId: 'light:study:ceiling', kind: 'light', state: 'on', extra: {'x': 1.0, 'z': 2.0})],
        [objectJson(extra: {'x': 1.0})], // x/z 必须成对
        [objectJson(extra: {'revision': -1})],
        ['not-an-object'],
      ];
      for (final objects in badCases) {
        final decoded = decodeRaw(snapshotPayload(objects: objects));
        expect(
          decoded.failureOrNull?.code,
          FailureCode.invalidArgument,
          reason: '$objects',
        );
      }
    });

    test('generation 非负整数；负数/字符串拒绝', () {
      for (final bad in <Object?>[-1, '3', 1.5]) {
        final decoded = decodeRaw(snapshotPayload(generation: bad));
        expect(
          decoded.failureOrNull?.code,
          FailureCode.invalidArgument,
          reason: '$bad',
        );
      }
    });

    test('revoked 终止帧不得携带 objects（非空或空数组均拒绝）', () {
      for (final objects in <Object?>[
        <Object?>[objectJson()],
        <Object?>[],
      ]) {
        final decoded = decodeRaw(snapshotPayload(objects: objects, revoked: true));
        expect(
          decoded.failureOrNull?.code,
          FailureCode.invalidArgument,
          reason: '$objects',
        );
      }
      final ok = decodeRaw(snapshotPayload(revoked: true));
      expect(ok.isOk, isTrue);
      expect((ok.unwrap() as WorldSnapshotFrame).objects, isEmpty);
    });

    test('revoked 帧可带 generation（无 objects）', () {
      final decoded = decodeRaw(snapshotPayload(revoked: true, generation: 5));
      expect(decoded.isOk, isTrue);
      final frame = decoded.unwrap() as WorldSnapshotFrame;
      expect(frame.revoked, isTrue);
      expect(frame.generation, 5);
      expect(frame.objects, isEmpty);
    });
  });

  group('world.event 对象字段与新 kind', () {
    Map<String, Object?> eventPayload({
      String kind = 'seat.occupied',
      Map<String, Object?> extra = const <String, Object?>{},
    }) => <String, Object?>{
      'spaceId': 'owner_b',
      'seq': 9,
      'eventId': 'we-e1-1',
      'kind': kind,
      'actorId': 'owner_b',
      'epoch': 'e1',
      ...extra,
    };

    test('seat.occupied/seat.released/object.changed 带 objectId/objectRevision/claimId 往返', () {
      for (final kind in const ['seat.occupied', 'seat.released', 'object.changed']) {
        final frame = WorldEventFrame(
          id: 'we-e1-1',
          at: at,
          spaceId: 'owner_b',
          seq: 9,
          eventId: 'we-e1-1',
          kind: kind,
          actorId: 'owner_b',
          reason: 'seat.sit',
          epoch: 'e1',
          objectId: 'furn:StudyChair',
          objectRevision: 3,
          claimId: 'claim_1',
        );
        final back = decodeFrame(encodeFrame(frame)).unwrap() as WorldEventFrame;
        expect(back.kind, kind);
        expect(back.objectId, 'furn:StudyChair');
        expect(back.objectRevision, 3);
        expect(back.claimId, 'claim_1');
        expect(back.epoch, 'e1');
      }
    });

    test('对象事件缺 objectId/objectRevision 拒绝', () {
      for (final extra in <Map<String, Object?>>[
        {'objectRevision': 1},
        {'objectId': 'furn:StudyChair'},
      ]) {
        final decoded = decodeRaw(
          eventPayload(extra: extra),
          type: 'world.event',
        );
        expect(
          decoded.failureOrNull?.code,
          FailureCode.invalidArgument,
          reason: '$extra',
        );
      }
    });

    test('旧事件（无对象字段）与新 revoke reason 兼容', () {
      final old = decodeRaw(
        eventPayload(kind: 'visit.ended', extra: {'reason': 'blocked'}),
        type: 'world.event',
      );
      expect(old.isOk, isTrue);
      final frame = old.unwrap() as WorldEventFrame;
      expect(frame.objectId, isNull);
      expect(frame.objectRevision, isNull);
      expect(frame.claimId, isNull);
      expect(frame.reason, 'blocked');
      expect(WorldRevokeReason.blocked, 'blocked');
      expect(WorldRevokeReason.hostRestart, 'host_restart');
      expect(WorldRevokeReason.visitEnded, 'visit_ended');
      expect(WorldRevokeReason.visitTimedOut, 'visit_timed_out');
      expect(WorldRevokeReason.invitationRevoked, 'invitation_revoked');
      expect(WorldRevokeReason.accessRevoked, 'access_revoked');
    });

    test('objectRevision/objectId/claimId 非法拒绝', () {
      final badRevision = decodeRaw(
        eventPayload(extra: {'objectId': 'furn:StudyChair', 'objectRevision': -1}),
        type: 'world.event',
      );
      expect(badRevision.failureOrNull?.code, FailureCode.invalidArgument);
      final badObjectId = decodeRaw(
        eventPayload(extra: {'objectId': 'bad id', 'objectRevision': 1}),
        type: 'world.event',
      );
      expect(badObjectId.failureOrNull?.code, FailureCode.invalidArgument);
      final badClaim = decodeRaw(
        eventPayload(extra: {
          'objectId': 'furn:StudyChair',
          'objectRevision': 1,
          'claimId': 'c' * (maxWorldClaimIdLength + 1),
        }),
        type: 'world.event',
      );
      expect(badClaim.failureOrNull?.code, FailureCode.invalidArgument);
    });

    test('新 kind 常量与动作常量一致', () {
      expect(WorldInteractActions.lightToggle, 'light.toggle');
      expect(WorldInteractActions.seatSit, 'seat.sit');
      expect(WorldInteractActions.seatStand, 'seat.stand');
      expect(WorldInteractActions.itemPick, 'item.pick');
      expect(WorldInteractActions.itemPlace, 'item.place');
      expect(WorldObjectKinds.all, containsAll(['light', 'seat', 'item']));
      expect(WorldObjectStates.all, contains('held'));
    });
  });

  group('R3/W5 路由常量', () {
    test('interactions / heartbeat / recovery 前缀正确', () {
      expect(
        Routes.worldInteractions,
        '/api/v1/world/spaces/{spaceId}/interactions',
      );
      expect(
        Routes.worldInteractHeartbeat,
        '/api/v1/world/spaces/{spaceId}/interactions/heartbeat',
      );
      expect(
        Routes.worldSpaceRecovery,
        '/api/v1/world/spaces/{spaceId}/recovery',
      );
    });
  });

  test('严格 JSON：encode 后的新帧可被 jsonDecode 往返', () {
    final frame = WorldEventFrame(
      id: 'we-1',
      at: at,
      spaceId: 's',
      seq: 1,
      eventId: 'we-1',
      kind: 'object.changed',
      actorId: 's',
      objectId: 'light:foyer:ceiling',
      objectRevision: 2,
      reason: 'light.toggle',
    );
    final encoded = encodeFrame(frame);
    final decoded = decodeFrame(encoded);
    expect(decoded.isOk, isTrue);
    expect(encoded, contains('"object.changed"'));
  });
}
