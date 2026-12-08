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
