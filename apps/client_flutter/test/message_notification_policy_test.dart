import 'package:client_flutter/app/message_notifications.dart';
import 'package:flutter_test/flutter_test.dart';

/// S1 local message-notification policy: pure rules that decide whether one
/// accepted canonical row becomes (or updates) one system notification.
void main() {
  MessageNotificationCandidate? consider(
    MessageNotificationGate gate, {
    String conversationId = 'c1',
    int seq = 1,
    String senderId = 'peer',
    String kindWire = 'text',
    Map<String, Object?> body = const {'text': '你好'},
    String title = '家族群',
    bool foreground = false,
    bool locked = false,
    bool hideBody = false,
    int unread = 1,
  }) =>
      gate.consider(
        conversationId: conversationId,
        seq: seq,
        senderId: senderId,
        selfAccountId: 'owner',
        kindWire: kindWire,
        body: body,
        conversationTitle: title,
        appForeground: foreground,
        locked: locked,
        hideNotificationBody: hideBody,
        unread: unread,
      );

  test('foreground rows are suppressed but still advance the watermark', () {
    final gate = MessageNotificationGate();
    expect(consider(gate, foreground: true), isNull);
    expect(consider(gate), isNull, reason: 'seq 1 was already seen');
  });

  test('background row becomes one candidate with title/body/unread', () {
    final gate = MessageNotificationGate();
    final candidate = consider(gate, unread: 3);
    expect(candidate, isNotNull);
    expect(candidate!.conversationId, 'c1');
    expect(candidate.seq, 1);
    expect(candidate.title, '家族群');
    expect(candidate.body, '你好');
    expect(candidate.unread, 3);
    expect(candidate.toPlatformPayload(), {
      'conversationId': 'c1',
      'title': '家族群',
      'body': '你好',
      'unreadCount': 3,
    });
  });

  test('an empty or whitespace title falls back to a neutral title', () {
    final gate = MessageNotificationGate();
    expect(consider(gate, title: '   ')!.title, '新消息');
  });

  test('non-text kinds use a bounded placeholder instead of inventing text',
      () {
    for (final entry in {
      'image': '图片',
      'file': '文件',
      'audio': '语音',
      'generated_image': '图片',
      'card': '卡片',
    }.entries) {
      final gate = MessageNotificationGate();
      final candidate = consider(
        gate,
        kindWire: entry.key,
        body: const {},
      );
      expect(candidate, isNotNull, reason: entry.key);
      expect(candidate!.body, entry.value, reason: entry.key);
    }
  });

  test('own messages and flash rows are never notified but advance the watermark',
      () {
    final gate = MessageNotificationGate();
    expect(consider(gate, seq: 2, senderId: 'owner'), isNull);
    expect(consider(gate, seq: 2), isNull, reason: 'seq 2 already seen');
    expect(consider(gate, seq: 3, kindWire: 'flash', body: const {}), isNull);
    expect(consider(gate, seq: 3), isNull, reason: 'seq 3 already seen');
    expect(consider(gate, seq: 4), isNotNull);
  });

  test('lock plus hide preference masks only the body', () {
    final lockedHidden = MessageNotificationGate();
    final masked = consider(lockedHidden, locked: true, hideBody: true);
    expect(masked!.body, '新消息');
    expect(masked.title, '家族群');

    final lockedShown = MessageNotificationGate();
    expect(consider(lockedShown, locked: true, hideBody: false)!.body, '你好');

    final unlockedHidden = MessageNotificationGate();
    expect(consider(unlockedHidden, locked: false, hideBody: true)!.body, '你好');
  });

  test('title and body are bounded with an ellipsis', () {
    final gate = MessageNotificationGate();
    final candidate = consider(
      gate,
      title: '群' * 80,
      body: const {'text': '长'},
    );
    expect(candidate!.title.length, lessThanOrEqualTo(64));
    expect(candidate.title.endsWith('…'), isTrue);

    final bodyGate = MessageNotificationGate();
    final longBody = '长' * 300;
    final candidateWithBody = consider(
      bodyGate,
      body: {'text': longBody},
    );
    expect(candidateWithBody!.body.length, lessThanOrEqualTo(160));
    expect(candidateWithBody.body.endsWith('…'), isTrue);
  });

  test('watermarks are independent per conversation and unread is clamped',
      () {
    final gate = MessageNotificationGate();
    expect(consider(gate, conversationId: 'c1', seq: 5, unread: 0)!.unread, 1);
    expect(consider(gate, conversationId: 'c2', seq: 1), isNotNull);
    expect(consider(gate, conversationId: 'c1', seq: 5), isNull);
    expect(consider(gate, conversationId: 'c2', seq: 2), isNotNull);
  });

  test('reset forgets every conversation watermark', () {
    final gate = MessageNotificationGate();
    expect(consider(gate, seq: 9), isNotNull);
    expect(consider(gate, seq: 9), isNull);
    gate.reset();
    expect(consider(gate, seq: 9), isNotNull);
  });

  test('a text body that is not a non-empty string never leaks a raw map', () {
    final gate = MessageNotificationGate();
    final candidate = consider(
      gate,
      body: const {'text': 42},
    );
    expect(candidate!.body, '新消息');
  });

  test('unrequested AI outreach never previews its text', () {
    for (final source in const [
      'owner_model_proactive',
      'owner_rule_greeting',
      'scheduled',
    ]) {
      final gate = MessageNotificationGate();
      final candidate = consider(
        gate,
        body: {'text': '今晚想你了', 'source': source},
      );
      expect(candidate, isNotNull, reason: source);
      expect(candidate!.body, '新消息', reason: source);
    }
  });

  test('ordinary AI replies keep the text preview', () {
    final gate = MessageNotificationGate();
    final candidate = consider(
      gate,
      body: const {'text': '我在呢', 'source': 's2'},
    );
    expect(candidate!.body, '我在呢');
  });
}
