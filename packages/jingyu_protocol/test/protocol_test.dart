import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

void main() {
  final at = DateTime.utc(2026, 11, 13, 5, 0, 0);

  group('编解码', () {
    test('sendMessage 往返一致', () {
      final frame = SendMessageFrame(
        id: 'req-1',
        at: at,
        conversationId: 'c1',
        clientMsgId: 'cmid-1',
        kind: MessageKind.text,
        body: const {'text': '刚浇完花'},
      );

      final decoded = decodeFrame(encodeFrame(frame));
      expect(decoded.isOk, isTrue, reason: '${decoded.failureOrNull}');

      final back = decoded.unwrap() as SendMessageFrame;
      expect(back.conversationId, 'c1');
      expect(back.clientMsgId, 'cmid-1');
      expect(back.kind, MessageKind.text);
      expect(back.body['text'], '刚浇完花');
      expect(back.at, at);
    });

    test('syncChunk 保序', () {
      final frame = SyncChunkFrame(
        id: 'req-2',
        at: at,
        conversationId: 'c1',
        messages: [
          {'seq': 1, 'messageId': 'm1'},
          {'seq': 2, 'messageId': 'm2'},
        ],
        hasMore: false,
      );
      final back = decodeFrame(encodeFrame(frame)).unwrap() as SyncChunkFrame;
      expect(back.messages.map((m) => m['seq']), [1, 2]);
      expect(back.hasMore, isFalse);
    });

    test('非法 JSON 返回 invalidArgument', () {
      final result = decodeFrame('{not json');
      expect(result.failureOrNull?.code, FailureCode.invalidArgument);
    });

    test('未知帧类型失败', () {
      final result = decodeFrame(jsonEncode({
        'v': 1,
        'type': 'nope',
        'id': 'x',
        'at': at.toIso8601String(),
        'payload': <String, Object?>{},
      }));
      expect(result.failureOrNull?.code, FailureCode.invalidArgument);
    });

    test('协议版本不符失败', () {
      final result = decodeFrame(jsonEncode({
        'v': 99,
        'type': 'ping',
        'id': 'x',
        'at': at.toIso8601String(),
        'payload': <String, Object?>{},
      }));
      expect(result.failureOrNull?.code, FailureCode.invalidArgument);
    });

    test('缺字段失败而不是填空', () {
      final result = decodeFrame(jsonEncode({
        'v': 1,
        'type': 'message.send',
        'id': 'x',
        'at': at.toIso8601String(),
        'payload': {'conversationId': 'c1'},
      }));
      expect(result.failureOrNull?.code, FailureCode.invalidArgument);
    });

    test('sync.request 的 limit 越界失败', () {
      final result = decodeFrame(jsonEncode({
        'v': 1,
        'type': 'sync.request',
        'id': 'x',
        'at': at.toIso8601String(),
        'payload': {
          'conversationId': 'c1',
          'afterSeq': 0,
          'limit': 5000,
        },
      }));
      expect(result.failureOrNull?.code, FailureCode.invalidArgument);
    });
  });

  group('ai.reply.delta', () {
    test('增量帧往返一致', () {
      final frame = AiReplyDeltaFrame(
        id: 'req-ai-1',
        at: at,
        conversationId: 'c1',
        requestId: 'req-ai-1',
        senderId: 'ai-1',
        delta: '你好',
        done: false,
      );

      final decoded = decodeFrame(encodeFrame(frame));
      expect(decoded.isOk, isTrue, reason: '${decoded.failureOrNull}');

      final back = decoded.unwrap() as AiReplyDeltaFrame;
      expect(back.type, FrameType.aiReplyDelta);
      expect(back.conversationId, 'c1');
      expect(back.requestId, 'req-ai-1');
      expect(back.senderId, 'ai-1');
      expect(back.delta, '你好');
      expect(back.done, isFalse);
      expect(back.errorCode, isNull);
      expect(back.at, at);
    });

    test('终止帧带空增量与错误码', () {
      final frame = AiReplyDeltaFrame(
        id: 'req-ai-2',
        at: at,
        conversationId: 'c1',
        requestId: 'req-ai-2',
        senderId: 'ai-1',
        delta: '',
        done: true,
        errorCode: 'model_unavailable',
      );

      final envelope = frame.toEnvelope();
      expect(envelope['v'], protocolVersion);
      expect(envelope['type'], 'ai.reply.delta');
      expect((envelope['payload']! as Map)['errorCode'], 'model_unavailable');

      final back = decodeFrame(encodeFrame(frame)).unwrap() as AiReplyDeltaFrame;
      expect(back.done, isTrue);
      expect(back.delta, isEmpty);
      expect(back.errorCode, 'model_unavailable');
    });

    test('成功终止帧不带 errorCode 键', () {
      final frame = AiReplyDeltaFrame(
        id: 'req-ai-3',
        at: at,
        conversationId: 'c1',
        requestId: 'req-ai-3',
        senderId: 'ai-1',
        delta: '',
        done: true,
      );
      final payload = frame.toEnvelope()['payload']! as Map<String, Object?>;
      expect(payload.containsKey('errorCode'), isFalse);
      final back = decodeFrame(encodeFrame(frame)).unwrap() as AiReplyDeltaFrame;
      expect(back.errorCode, isNull);
      expect(back.done, isTrue);
    });

    test('缺字段失败而不是填空', () {
      for (final missing in const [
        'conversationId',
        'requestId',
        'senderId',
        'delta',
        'done',
      ]) {
        final payload = <String, Object?>{
          'conversationId': 'c1',
          'requestId': 'r1',
          'senderId': 'ai-1',
          'delta': 'x',
          'done': false,
        }..remove(missing);
        final result = decodeFrame(jsonEncode({
          'v': 1,
          'type': 'ai.reply.delta',
          'id': 'x',
          'at': at.toIso8601String(),
          'payload': payload,
        }));
        expect(
          result.failureOrNull?.code,
          FailureCode.invalidArgument,
          reason: '缺少 $missing 时必须失败',
        );
      }
    });

    test('类型不符失败', () {
      final base = <String, Object?>{
        'v': 1,
        'type': 'ai.reply.delta',
        'id': 'x',
        'at': at.toIso8601String(),
      };
      expect(
        decodeFrame(jsonEncode({
          ...base,
          'payload': {
            'conversationId': 'c1',
            'requestId': 'r1',
            'senderId': 'ai-1',
            'delta': 42,
            'done': false,
          },
        })).failureOrNull?.code,
        FailureCode.invalidArgument,
      );
      expect(
        decodeFrame(jsonEncode({
          ...base,
          'payload': {
            'conversationId': 'c1',
            'requestId': 'r1',
            'senderId': 'ai-1',
            'delta': 'x',
            'done': 'false',
          },
        })).failureOrNull?.code,
        FailureCode.invalidArgument,
      );
      expect(
        decodeFrame(jsonEncode({
          ...base,
          'payload': {
            'conversationId': 'c1',
            'requestId': 'r1',
            'senderId': 'ai-1',
            'delta': 'x',
            'done': false,
            'errorCode': 7,
          },
        })).failureOrNull?.code,
        FailureCode.invalidArgument,
      );
    });

    test('超长增量与标识失败，不截断', () {
      final result = decodeFrame(jsonEncode({
        'v': 1,
        'type': 'ai.reply.delta',
        'id': 'x',
        'at': at.toIso8601String(),
        'payload': {
          'conversationId': 'c1',
          'requestId': 'r1',
          'senderId': 'ai-1',
          'delta': 'x' * (maxAiReplyDeltaLength + 1),
          'done': false,
        },
      }));
      expect(result.failureOrNull?.code, FailureCode.invalidArgument);

      final longRequestId = decodeFrame(jsonEncode({
        'v': 1,
        'type': 'ai.reply.delta',
        'id': 'x',
        'at': at.toIso8601String(),
        'payload': {
          'conversationId': 'c1',
          'requestId': 'r' * (maxAiReplyRequestIdLength + 1),
          'senderId': 'ai-1',
          'delta': 'x',
          'done': false,
        },
      }));
      expect(longRequestId.failureOrNull?.code, FailureCode.invalidArgument);

      final longErrorCode = decodeFrame(jsonEncode({
        'v': 1,
        'type': 'ai.reply.delta',
        'id': 'x',
        'at': at.toIso8601String(),
        'payload': {
          'conversationId': 'c1',
          'requestId': 'r1',
          'senderId': 'ai-1',
          'delta': '',
          'done': true,
          'errorCode': 'e' * (maxAiReplyErrorCodeLength + 1),
        },
      }));
      expect(longErrorCode.failureOrNull?.code, FailureCode.invalidArgument);
    });

    test('只追加：协议版本与既有帧类型不变', () {
      expect(protocolVersion, 1);
      expect(FrameType.aiReplyDelta.wire, 'ai.reply.delta');
      expect(FrameType.tryParse('ai.reply.delta'), FrameType.aiReplyDelta);
      expect(FrameType.tryParse('message.event'), FrameType.messageEvent);
    });
  });

  group('world.snapshot / world.event（仅追加）', () {
    test('快照帧往返一致', () {
      final frame = WorldSnapshotFrame(
        id: 'ws-villa-1',
        at: at,
        spaceId: 'villa',
        epoch: 'e1',
        seq: 1,
        tServer: 1000,
        residents: [
          {
            'residentId': 'ai',
            'spaceId': 'villa',
            'position': {'x': 1.0, 'y': 0.0, 'z': 2.0},
            'motion': 'walk',
            'updatedAt': '2026-12-11T00:00:00.000Z',
          },
        ],
        doors: [
          {'doorId': 'front', 'state': 'open'},
        ],
      );
      final envelope = frame.toEnvelope();
      expect(envelope['v'], protocolVersion);
      expect(envelope['type'], 'world.snapshot');
      final back = decodeFrame(encodeFrame(frame)).unwrap() as WorldSnapshotFrame;
      expect(back.spaceId, 'villa');
      expect(back.epoch, 'e1');
      expect(back.seq, 1);
      expect(back.full, isTrue);
      expect(back.residents.single['residentId'], 'ai');
      expect(back.doors.single['state'], 'open');
    });

    test('事件帧往返一致', () {
      final frame = WorldEventFrame(
        id: 'we-1',
        at: at,
        spaceId: 'villa',
        seq: 2,
        eventId: 'we-1',
        kind: 'door.changed',
        actorId: 'ai',
        doorId: 'front',
        reason: 'open',
      );
      final back = decodeFrame(encodeFrame(frame)).unwrap() as WorldEventFrame;
      expect(back.type, FrameType.worldEvent);
      expect(back.kind, 'door.changed');
      expect(back.doorId, 'front');
      expect(back.reason, 'open');
    });

    test('快照缺字段失败而不是填空', () {
      for (final missing in const ['spaceId', 'epoch', 'seq', 'tServer', 'residents']) {
        final payload = <String, Object?>{
          'spaceId': 'villa',
          'epoch': 'e1',
          'seq': 1,
          'tServer': 1000,
          'residents': <Map<String, Object?>>[],
        }..remove(missing);
        final decoded = decodeFrameMap({
          'v': protocolVersion,
          'id': 'ws',
          'at': at.toUtc().toIso8601String(),
          'type': 'world.snapshot',
          'payload': payload,
        });
        expect(decoded.isErr, isTrue, reason: '缺 $missing 应失败');
      }
    });

    test('快照居民超单帧上限拒绝', () {
      final residents = [
        for (var i = 0; i <= maxWorldResidentsPerSnapshot; i++)
          {'residentId': 'r$i'},
      ];
      final decoded = decodeFrameMap({
        'v': protocolVersion,
        'id': 'ws',
        'at': at.toUtc().toIso8601String(),
        'type': 'world.snapshot',
        'payload': {
          'spaceId': 'villa',
          'epoch': 'e1',
          'seq': 1,
          'tServer': 1000,
          'residents': residents,
        },
      });
      expect(decoded.failureOrNull?.code, FailureCode.invalidArgument);
    });

    test('事件 reason 超长拒绝', () {
      final decoded = decodeFrameMap({
        'v': protocolVersion,
        'id': 'we',
        'at': at.toUtc().toIso8601String(),
        'type': 'world.event',
        'payload': {
          'spaceId': 'villa',
          'seq': 1,
          'eventId': 'we-1',
          'kind': 'door.denied',
          'actorId': 'ai',
          'reason': 'x' * (maxWorldEventReasonLength + 1),
        },
      });
      expect(decoded.failureOrNull?.code, FailureCode.invalidArgument);
    });

    test('只追加：协议版本不变，world 帧类型可解析', () {
      expect(protocolVersion, 1);
      expect(FrameType.worldSnapshot.wire, 'world.snapshot');
      expect(FrameType.worldEvent.wire, 'world.event');
      expect(FrameType.tryParse('world.snapshot'), FrameType.worldSnapshot);
      expect(FrameType.tryParse('message.event'), FrameType.messageEvent);
    });

    test('R3/W2 快照可选字段往返：home/frozen/frozenSince/revoked/reason', () {
      final home = WorldSnapshotFrame(
        id: 'ws-home',
        at: at,
        spaceId: 'villa',
        epoch: 'e1',
        seq: 7,
        tServer: 1234,
        home: true,
        frozen: true,
        frozenSince: 1200,
        residents: const <Map<String, Object?>>[],
        doors: const <Map<String, Object?>>[],
        visits: const <Map<String, Object?>>[],
      );
      final envelope = home.toEnvelope();
      final payload = envelope['payload']! as Map<String, Object?>;
      expect(payload['home'], isTrue);
      expect(payload['frozen'], isTrue);
      expect(payload['frozenSince'], 1200);
      expect(payload.containsKey('revoked'), isFalse);
      expect(payload.containsKey('reason'), isFalse);
      final backHome =
          decodeFrame(encodeFrame(home)).unwrap() as WorldSnapshotFrame;
      expect(backHome.home, isTrue);
      expect(backHome.frozen, isTrue);
      expect(backHome.frozenSince, 1200);
      expect(backHome.revoked, isFalse);
      expect(backHome.reason, isNull);

      final revoked = WorldSnapshotFrame(
        id: 'ws-rev',
        at: at,
        spaceId: 'villa',
        epoch: 'e1',
        seq: 8,
        tServer: 1300,
        home: true,
        revoked: true,
        reason: WorldRevokeReason.invitationRevoked,
        residents: const <Map<String, Object?>>[],
      );
      final backRevoked =
          decodeFrame(encodeFrame(revoked)).unwrap() as WorldSnapshotFrame;
      expect(backRevoked.revoked, isTrue);
      expect(backRevoked.reason, 'invitation_revoked');
      expect(backRevoked.home, isTrue);
      expect(backRevoked.frozen, isFalse);
      expect(backRevoked.frozenSince, isNull);
    });

    test('R3/W2 旧载荷缺省：可选字段不出现、解码默认 false/null', () {
      final payload = <String, Object?>{
        'spaceId': 'villa',
        'epoch': 'e1',
        'seq': 1,
        'tServer': 1000,
        'residents': <Map<String, Object?>>[],
      };
      final decoded = decodeFrameMap({
        'v': protocolVersion,
        'id': 'ws',
        'at': at.toUtc().toIso8601String(),
        'type': 'world.snapshot',
        'payload': payload,
      }).unwrap() as WorldSnapshotFrame;
      expect(decoded.home, isFalse);
      expect(decoded.frozen, isFalse);
      expect(decoded.frozenSince, isNull);
      expect(decoded.revoked, isFalse);
      expect(decoded.reason, isNull);
      final legacy = WorldSnapshotFrame(
        id: 'ws-legacy',
        at: at,
        spaceId: 'villa',
        epoch: 'e1',
        seq: 1,
        tServer: 1000,
        residents: const <Map<String, Object?>>[],
      ).payload();
      for (final key in const [
        'home',
        'frozen',
        'frozenSince',
        'revoked',
        'reason',
      ]) {
        expect(legacy.containsKey(key), isFalse, reason: '默认值不发键 $key');
      }
    });

    test('R3/W2 快照可选字段非法整帧拒绝', () {
      Map<String, Object?> wrap(Map<String, Object?> extra) => {
            'v': protocolVersion,
            'id': 'ws',
            'at': at.toUtc().toIso8601String(),
            'type': 'world.snapshot',
            'payload': <String, Object?>{
              'spaceId': 'villa',
              'epoch': 'e1',
              'seq': 1,
              'tServer': 1000,
              'residents': <Map<String, Object?>>[],
              ...extra,
            },
          };
      expect(
        decodeFrameMap(wrap({'home': 'yes'})).failureOrNull?.code,
        FailureCode.invalidArgument,
      );
      expect(
        decodeFrameMap(wrap({'frozen': true, 'frozenSince': -1}))
            .failureOrNull
            ?.code,
        FailureCode.invalidArgument,
      );
      expect(
        decodeFrameMap(wrap({'frozenSince': 1000})).failureOrNull?.code,
        FailureCode.invalidArgument,
        reason: 'frozenSince 需要 frozen=true',
      );
      expect(
        decodeFrameMap(wrap({'reason': 'visit_ended'})).failureOrNull?.code,
        FailureCode.invalidArgument,
        reason: 'reason 需要 revoked=true',
      );
      expect(
        decodeFrameMap(wrap({
          'revoked': true,
          'reason': 'x' * (maxWorldSnapshotReasonLength + 1),
        })).failureOrNull?.code,
        FailureCode.invalidArgument,
      );
      expect(
        decodeFrameMap(wrap({'revoked': 1})).failureOrNull?.code,
        FailureCode.invalidArgument,
      );
    });

    test('R3/W2 纵深防御：室内帧居民 ≤8；revoked 必须 full 且空内景', () {
      Map<String, Object?> frame(Map<String, Object?> payload) => {
            'v': protocolVersion,
            'id': 'ws',
            'at': at.toUtc().toIso8601String(),
            'type': 'world.snapshot',
            'payload': <String, Object?>{
              'spaceId': 'villa',
              'epoch': 'e1',
              'seq': 1,
              'tServer': 1000,
              'residents': <Map<String, Object?>>[],
              ...payload,
            },
          };
      final eight = [
        for (var i = 0; i < 8; i++) {'residentId': 'r$i'},
      ];
      final nine = [
        for (var i = 0; i < 9; i++) {'residentId': 'r$i'},
      ];
      // 街区帧仍允许最多 32；室内帧（home:true）最多 8。
      expect(decodeFrameMap(frame({'residents': nine})).isOk, isTrue);
      expect(
        decodeFrameMap(frame({'home': true, 'residents': eight})).isOk,
        isTrue,
      );
      expect(
        decodeFrameMap(frame({'home': true, 'residents': nine}))
            .failureOrNull
            ?.code,
        FailureCode.invalidArgument,
      );
      // 合法撤权终止帧。
      expect(
        decodeFrameMap(frame({
          'home': true,
          'revoked': true,
          'full': true,
          'reason': WorldRevokeReason.accessRevoked,
        })).isOk,
        isTrue,
      );
      // 非 full / 非空内景的 revoked 帧拒绝。
      expect(
        decodeFrameMap(frame({'revoked': true, 'full': false}))
            .failureOrNull
            ?.code,
        FailureCode.invalidArgument,
      );
      expect(
        decodeFrameMap(frame({
          'revoked': true,
          'residents': nine.take(1).toList(),
        })).failureOrNull?.code,
        FailureCode.invalidArgument,
      );
      expect(
        decodeFrameMap(frame({
          'revoked': true,
          'doors': [
            {'doorId': 'front', 'state': 'open'},
          ],
        })).failureOrNull?.code,
        FailureCode.invalidArgument,
      );
      expect(
        decodeFrameMap(frame({
          'revoked': true,
          'visits': [
            {'visitId': 'v1'},
          ],
        })).failureOrNull?.code,
        FailureCode.invalidArgument,
      );
    });

    test('R3/W2 world.event 可选 epoch 往返与校验', () {
      final frame = WorldEventFrame(
        id: 'we-e1-1',
        at: at,
        spaceId: 'villa',
        seq: 3,
        eventId: 'we-e1-1',
        kind: 'visit.ended',
        actorId: 'guest',
        visitId: 'visit_1',
        reason: WorldRevokeReason.invitationRevoked,
        epoch: 'e1',
      );
      final envelope = frame.toEnvelope();
      expect((envelope['payload']! as Map<String, Object?>)['epoch'], 'e1');
      final back = decodeFrame(encodeFrame(frame)).unwrap() as WorldEventFrame;
      expect(back.epoch, 'e1');
      expect(back.kind, 'visit.ended');
      expect(back.visitId, 'visit_1');
      expect(back.reason, 'invitation_revoked');

      final legacyPayload = <String, Object?>{
        'spaceId': 'villa',
        'seq': 1,
        'eventId': 'we-1',
        'kind': 'door.changed',
        'actorId': 'ai',
      };
      final legacy = decodeFrameMap({
        'v': protocolVersion,
        'id': 'we',
        'at': at.toUtc().toIso8601String(),
        'type': 'world.event',
        'payload': legacyPayload,
      }).unwrap() as WorldEventFrame;
      expect(legacy.epoch, isNull);
      expect(
        WorldEventFrame(
          id: 'we',
          at: at,
          spaceId: 'villa',
          seq: 1,
          eventId: 'we-1',
          kind: 'door.changed',
          actorId: 'ai',
        ).payload().containsKey('epoch'),
        isFalse,
      );
      for (final bad in <Object?>[1, '', 'x' * 65]) {
        expect(
          decodeFrameMap({
            'v': protocolVersion,
            'id': 'we',
            'at': at.toUtc().toIso8601String(),
            'type': 'world.event',
            'payload': {...legacyPayload, 'epoch': bad},
          }).failureOrNull?.code,
          FailureCode.invalidArgument,
          reason: '非法 epoch=$bad',
        );
      }
    });

    test('R3/W2 常量：同屏上限 8 与原因码固定枚举', () {
      expect(maxWorldHomeResidentsPerSnapshot, 8);
      expect(WorldRevokeReason.visitEnded, 'visit_ended');
      expect(WorldRevokeReason.visitTimedOut, 'visit_timed_out');
      expect(WorldRevokeReason.invitationRevoked, 'invitation_revoked');
      expect(WorldRevokeReason.accessRevoked, 'access_revoked');
    });
  });

  group('message.revision（仅追加）', () {
    MessageRevisionFrame revisionFrame() => MessageRevisionFrame(
      id: 'c1-m2',
      at: at,
      conversationId: 'c1',
      seq: 2,
      messageId: 'c1-m2',
      senderId: 'u1',
      kind: MessageKind.text,
      body: const {'text': '改好的内容'},
      sentAt: DateTime.utc(2026, 1, 1),
      revision: 3,
    );

    test('修订帧往返一致', () {
      final frame = revisionFrame();
      final envelope = frame.toEnvelope();
      expect(envelope['v'], protocolVersion);
      expect(envelope['type'], 'message.revision');
      final back = decodeFrame(encodeFrame(frame)).unwrap();
      expect(back, isA<MessageRevisionFrame>());
      final revision = back as MessageRevisionFrame;
      expect(revision.type, FrameType.messageRevision);
      expect(revision.conversationId, 'c1');
      expect(revision.seq, 2);
      expect(revision.revision, 3);
      expect(revision.body, {'text': '改好的内容'});
    });

    test('消息事件的 revision 可选：旧载荷解析为 0，新载荷保留', () {
      Map<String, Object?> payload({int? revision}) => {
        'conversationId': 'c1',
        'seq': 1,
        'messageId': 'm1',
        'senderId': 'u1',
        'kind': 'text',
        'body': {'text': '正文'},
        'sentAt': at.toUtc().toIso8601String(),
        'revision': ?revision,
      };
      Map<String, Object?> envelope(Map<String, Object?> payload) => {
        'v': protocolVersion,
        'type': 'message.event',
        'id': 'm1',
        'at': at.toUtc().toIso8601String(),
        'payload': payload,
      };
      final legacy = decodeFrameMap(envelope(payload())).unwrap();
      expect((legacy as MessageEventFrame).revision, 0);
      final revised = decodeFrameMap(envelope(payload(revision: 4))).unwrap();
      expect((revised as MessageEventFrame).revision, 4);
      expect(revised.toEnvelope()['payload'], containsPair('revision', 4));
      expect(legacy.toEnvelope()['payload'], isNot(contains('revision')));
    });

    test('修订帧必须带正修订号', () {
      for (final payloadRevision in [null, 0, -1, 'x']) {
        final decoded = decodeFrameMap({
          'v': protocolVersion,
          'type': 'message.revision',
          'id': 'm1',
          'at': at.toUtc().toIso8601String(),
          'payload': {
            'conversationId': 'c1',
            'seq': 1,
            'messageId': 'm1',
            'senderId': 'u1',
            'kind': 'text',
            'body': {'text': '正文'},
            'sentAt': at.toUtc().toIso8601String(),
            'revision': ?payloadRevision,
          },
        });
        expect(
          decoded.failureOrNull?.code,
          FailureCode.invalidArgument,
          reason: 'revision=$payloadRevision',
        );
      }
    });

    test('未知帧类型仍按"未知"拒绝（旧客户端忽略路径不变）', () {
      final decoded = decodeFrameMap({
        'v': protocolVersion,
        'type': 'message.revision.v2',
        'id': 'x',
        'at': at.toUtc().toIso8601String(),
        'payload': const <String, Object?>{},
      });
      expect(decoded.failureOrNull?.code, FailureCode.invalidArgument);
      expect(FrameType.tryParse('message.revision'), FrameType.messageRevision);
      expect(protocolVersion, 1);
    });
  });

  group('错误码', () {
    test('失败分类映射到线上错误码', () {
      expect(ErrorCode.fromFailure(FailureCode.forbidden).wire, 'forbidden');
      expect(
          ErrorCode.fromFailure(FailureCode.budgetExhausted).httpStatus, 429);
      expect(ErrorCode.tryParse('not_found'), ErrorCode.notFound);
      expect(ErrorCode.tryParse('made_up'), isNull);
    });

    test('错误帧不含正文', () {
      final frame = errorFrameFrom(
        const Failure(FailureCode.forbidden, '不可见：消息正文细节'),
        id: 'req-9',
        at: at,
      );
      final envelope = jsonEncode(frame.toEnvelope());
      expect(envelope.contains('正文细节'), isFalse);
      expect(frame.code, 'forbidden');
    });
  });
}
