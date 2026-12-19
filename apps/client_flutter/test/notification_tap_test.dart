import 'package:client_flutter/app/notifications/notification_intent.dart';
import 'package:client_flutter/app/notifications/notification_tap.dart';
import 'package:flutter_test/flutter_test.dart';

/// R3/N1 pure tap contract: what the Android bridge hands to Dart.
void main() {
  test('a legacy string payload maps to a conversation-only tap', () {
    final target = NotificationTapTarget.fromPlatformPayload('direct-ai');
    expect(target, isNotNull);
    expect(target!.conversationId, 'direct-ai');
    expect(target.hasLocate, isFalse);
    expect(target.accountId, isEmpty);
    expect(target.channel, isNull);
  });

  test('the N1 map keeps channel, account and locate fields', () {
    final target = NotificationTapTarget.fromPlatformPayload(
      <String, Object?>{
        'conversationId': 'direct-ai',
        'channel': 'proactive',
        'accountId': 'alice',
        'messageId': 'direct-ai-7',
        'seq': 7,
      },
    );
    expect(target, isNotNull);
    expect(target!.conversationId, 'direct-ai');
    expect(target.channel, NotificationChannel.proactive);
    expect(target.accountId, 'alice');
    expect(target.messageId, 'direct-ai-7');
    expect(target.seq, 7);
    expect(target.hasLocate, isTrue);
  });

  test('missing or malformed fields never become a tap target', () {
    expect(NotificationTapTarget.fromPlatformPayload(null), isNull);
    expect(NotificationTapTarget.fromPlatformPayload(''), isNull);
    expect(NotificationTapTarget.fromPlatformPayload(42), isNull);
    expect(
      NotificationTapTarget.fromPlatformPayload(<String, Object?>{}),
      isNull,
    );
    expect(
      NotificationTapTarget.fromPlatformPayload(
        <String, Object?>{'conversationId': 7},
      ),
      isNull,
    );
    final partial = NotificationTapTarget.fromPlatformPayload(
      <String, Object?>{
        'conversationId': 'c',
        'messageId': 'm-1',
        'seq': 0,
        'channel': 'bogus',
      },
    );
    expect(partial, isNotNull);
    expect(partial!.hasLocate, isFalse, reason: 'a locate needs id and seq');
    expect(partial.channel, NotificationChannel.normal);
  });

  test('an open request only locates with both id and seq', () {
    const located = NotificationOpenRequest(
      conversationId: 'c',
      revision: 3,
      messageId: 'm-2',
      seq: 2,
    );
    expect(located.hasLocate, isTrue);
    const conversationOnly = NotificationOpenRequest(
      conversationId: 'c',
      revision: 4,
    );
    expect(conversationOnly.hasLocate, isFalse);
  });
}
