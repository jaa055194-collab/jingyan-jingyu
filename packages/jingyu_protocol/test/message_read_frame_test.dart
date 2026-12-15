import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

/// P2-01：已读上界按账号+会话合并，宿主通过仅追加的 `message.read` 事件下发。
void main() {
  const at = '2026-12-15T00:00:00.000Z';

  Map<String, Object?> envelope(String type, Map<String, Object?> payload) => {
    'v': protocolVersion,
    'type': type,
    'id': 'read-1',
    'at': at,
    'payload': payload,
  };

  test('message.read 事件携带会话与账号合并读位点', () {
    final decoded = decodeFrameMap(
      envelope('message.read', {'conversationId': 'c1', 'accountReadSeq': 4}),
    ).unwrap();
    expect(decoded.type, FrameType.messageRead);
    expect(decoded.toEnvelope()['type'], 'message.read');
    expect(decoded.payload(), {'conversationId': 'c1', 'accountReadSeq': 4});
  });

  test('message.read 帧往返一致并保持只追加协议版本', () {
    final frame = MessageReadFrame(
      id: 'c1-read',
      at: DateTime.utc(2026, 12, 15),
      conversationId: 'c1',
      accountReadSeq: 7,
    );
    final envelope = frame.toEnvelope();
    expect(envelope['v'], protocolVersion);
    expect(envelope['type'], 'message.read');
    expect(envelope['payload'], {'conversationId': 'c1', 'accountReadSeq': 7});
    final back = decodeFrame(encodeFrame(frame)).unwrap();
    expect(back, isA<MessageReadFrame>());
    expect((back as MessageReadFrame).accountReadSeq, 7);
    expect(back.conversationId, 'c1');
  });

  test('message.read 必须带合法字段；非法载荷整帧拒绝', () {
    for (final payload in [
      <String, Object?>{'accountReadSeq': 1},
      <String, Object?>{'conversationId': '', 'accountReadSeq': 1},
      <String, Object?>{'conversationId': 'c1'},
      <String, Object?>{'conversationId': 'c1', 'accountReadSeq': -1},
      <String, Object?>{'conversationId': 'c1', 'accountReadSeq': '1'},
      <String, Object?>{'conversationId': 'c1', 'accountReadSeq': 1.5},
    ]) {
      final decoded = decodeFrameMap(envelope('message.read', payload));
      expect(
        decoded.failureOrNull?.code,
        FailureCode.invalidArgument,
        reason: '$payload',
      );
    }
  });

  test('未知类型仍按未知拒绝，旧客户端忽略已读事件的基础不变', () {
    final decoded = decodeFrameMap(
      envelope('message.read.v2', {'conversationId': 'c1'}),
    );
    expect(decoded.failureOrNull?.code, FailureCode.invalidArgument);
  });
}
