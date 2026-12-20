import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:test/test.dart';

void main() {
  group('neutral push payload', () {
    test('carries only v/kind/ref and round-trips', () {
      final payload = NeutralPushPayload.sync('pd_0123456789abcdef01234567');
      expect(payload.toJson(), {
        'v': '1',
        'kind': 'sync',
        'ref': 'pd_0123456789abcdef01234567',
      });
      expect(payload.toData(), {
        'v': '1',
        'kind': 'sync',
        'ref': 'pd_0123456789abcdef01234567',
      });
      final decoded = NeutralPushPayload.parseJson(payload.encode());
      expect(decoded.ref, payload.ref);
      expect(
        NeutralPushPayload.fromData(<Object?, Object?>{
          'v': '1',
          'kind': 'sync',
          'ref': 'pd_0123456789abcdef01234567',
        }).ref,
        payload.ref,
      );
    });

    test('rejects any content-bearing or identity-bearing extra field', () {
      for (final extra in [
        {'title': '新消息'},
        {'body': '你好'},
        {'text': '你好'},
        {'accountId': 'acc-1'},
        {'conversationId': 'direct-1'},
        {'deviceId': 'dev-1'},
        {'sender': 'ai'},
        {'aiName': '小满'},
        {'fileName': 'a.txt'},
        {'unread': 3},
        {'messageId': 'm-1'},
      ]) {
        final raw = {
          'v': '1',
          'kind': 'sync',
          'ref': 'pd_0123456789abcdef01234567',
          ...extra,
        };
        expect(
          () => NeutralPushPayload.parse(raw),
          throwsFormatException,
          reason: 'extra field $extra must never enter a vendor payload',
        );
      }
    });

    test('rejects malformed protocol fields and refs', () {
      for (final bad in [
        {'v': '2', 'kind': 'sync', 'ref': 'pd_0123456789abcdef01234567'},
        {'v': 1, 'kind': 'sync', 'ref': 'pd_0123456789abcdef01234567'},
        {'v': '1', 'kind': 'notify', 'ref': 'pd_0123456789abcdef01234567'},
        {'v': '1', 'kind': 'sync', 'ref': 'short'},
        {'v': '1', 'kind': 'sync', 'ref': 'pd 0123456789abcdef01234567'},
        {'v': '1', 'kind': 'sync', 'ref': 'pd:0123456789abcdef01234567'},
        {'v': '1', 'kind': 'sync', 'ref': 'a' * 81},
        {'v': '1', 'kind': 'sync'},
        {'v': '1', 'kind': 'sync', 'ref': null},
        'not-an-object',
        <String>['v', '1'],
      ]) {
        expect(
          () => NeutralPushPayload.parse(bad),
          throwsFormatException,
          reason: 'bad payload $bad',
        );
      }
      expect(() => NeutralPushPayload.sync('bad ref'), throwsFormatException);
      expect(() => NeutralPushPayload.parseJson('{'), throwsFormatException);
      expect(
        () => NeutralPushPayload.fromData(<Object?, Object?>{
          'v': '1',
          'kind': 'sync',
          'ref': 'pd_0123456789abcdef01234567',
          'title': 3,
        }),
        throwsFormatException,
      );
    });
  });

  group('channel mapping mirrors N1', () {
    test('rule greets and proactive sends are proactive; scheduled and agent '
        'write-backs are task; everything else is normal', () {
      expect(
        PushChannelWire.forMessageSource('owner_rule_greeting'),
        PushChannelWire.proactive,
      );
      expect(
        PushChannelWire.forMessageSource('owner_model_proactive'),
        PushChannelWire.proactive,
      );
      expect(
        PushChannelWire.forMessageSource('scheduled'),
        PushChannelWire.task,
      );
      expect(PushChannelWire.forMessageSource('agent'), PushChannelWire.task);
      expect(PushChannelWire.forMessageSource('s1'), PushChannelWire.normal);
      expect(PushChannelWire.forMessageSource('s2'), PushChannelWire.normal);
      expect(PushChannelWire.forMessageSource(null), PushChannelWire.normal);
      expect(
        PushChannelWire.forMessageSource(null, origin: 'owner_ai_reply'),
        PushChannelWire.normal,
      );
      expect(
        PushChannelWire.forMessageSource(null, origin: 'model_proactive'),
        PushChannelWire.proactive,
      );
      expect(
        PushChannelWire.forMessageSource(null, origin: 'scheduled'),
        PushChannelWire.task,
      );
    });

    test('message intent key matches the N1 dedupe key format', () {
      expect(
        pushMessageIntentKey('alice', 'direct-ai', 7),
        'msg:alice:direct-ai:7',
      );
    });
  });

  group('device registration', () {
    test('parses a bounded FCM registration and defaults the platform', () {
      final parsed = PushDeviceRegistration.parse({
        'provider': 'fcm',
        'token': 'fcm-token-abc:123',
      });
      expect(parsed.provider, PushProviderKind.fcm);
      expect(parsed.token, 'fcm-token-abc:123');
      expect(parsed.platform, 'android');
      expect(parsed.appVersion, '');
      expect(parsed.toJson()['provider'], 'fcm');
    });

    test('rejects unknown providers, blank/control/oversized tokens and extra '
        'fields', () {
      for (final bad in [
        {'provider': 'apns', 'token': 't'},
        {'provider': 'fcm', 'token': ''},
        {'provider': 'fcm', 'token': 'has space'},
        {'provider': 'fcm', 'token': 'line\nbreak'},
        {'provider': 'fcm', 'token': 'x' * (pushMaxTokenLength + 1)},
        {'provider': 'fcm', 'token': 'ok', 'extra': 1},
        {'provider': 'fcm'},
        {'token': 'ok'},
        'nope',
      ]) {
        expect(
          () => PushDeviceRegistration.parse(bad),
          throwsFormatException,
          reason: 'bad registration $bad',
        );
      }
    });
  });

  group('receipts', () {
    PushReceiptFact fact(Map<String, Object?> overrides) => PushReceiptFact.parse({
      'kind': 'received',
      'occurredAt': '2026-12-21T07:00:00.000Z',
      ...overrides,
    });

    test('accepts a delivery reference or a full authorised business reference',
        () {
      final byDelivery = fact({'deliveryId': 'pd_0123456789abcdef01234567'});
      expect(byDelivery.hasDeliveryRef, isTrue);
      expect(byDelivery.hasBusinessRef, isFalse);
      expect(byDelivery.occurredAt.isUtc, isTrue);

      final byBusiness = fact({
        'intentKey': 'msg:alice:direct-ai:3',
        'revision': 0,
        'conversationId': 'direct-ai',
        'messageId': 'm-3',
        'seq': 3,
      });
      expect(byBusiness.hasDeliveryRef, isFalse);
      expect(byBusiness.hasBusinessRef, isTrue);
      expect(byBusiness.toJson()['seq'], 3);
    });

    test('rejects partial references, invalid kinds, bad timestamps and '
        'unknown keys', () {
      for (final bad in [
        {'kind': 'received', 'occurredAt': '2026-12-21T07:00:00Z'},
        {
          'kind': 'received',
          'occurredAt': '2026-12-21T07:00:00Z',
          'intentKey': 'msg:alice:direct-ai:3',
          'revision': 0,
          'conversationId': 'direct-ai',
          'seq': 3,
        },
        {
          'kind': 'delivered',
          'occurredAt': '2026-12-21T07:00:00Z',
          'deliveryId': 'pd_0123456789abcdef01234567',
        },
        {
          'kind': 'received',
          'occurredAt': 'yesterday',
          'deliveryId': 'pd_0123456789abcdef01234567',
        },
        {
          'kind': 'received',
          'occurredAt': '1999-01-01T00:00:00Z',
          'deliveryId': 'pd_0123456789abcdef01234567',
        },
        {
          'kind': 'received',
          'occurredAt': '2026-12-21T07:00:00Z',
          'deliveryId': 'not a ref',
        },
        {
          'kind': 'received',
          'occurredAt': '2026-12-21T07:00:00Z',
          'deliveryId': 'pd_0123456789abcdef01234567',
          'title': 'x',
        },
        {
          'kind': 'received',
          'occurredAt': '2026-12-21T07:00:00Z',
          'deliveryId': 'pd_0123456789abcdef01234567',
          'revision': -1,
        },
        {
          'kind': 'received',
          'occurredAt': '2026-12-21T07:00:00Z',
          'intentKey': 'msg:alice:direct-ai:3',
          'revision': 0,
          'conversationId': 'direct-ai',
          'messageId': 'm-3',
          'seq': -1,
        },
      ]) {
        expect(
          () => PushReceiptFact.parse(bad),
          throwsFormatException,
          reason: 'bad receipt $bad',
        );
      }
    });

    test('batch bounds are 1..pushMaxReceiptBatch and unknown keys fail', () {
      final item = {
        'kind': 'displayed',
        'occurredAt': '2026-12-21T07:00:00Z',
        'deliveryId': 'pd_0123456789abcdef01234567',
      };
      expect(
        PushReceiptBatch.parse({
          'receipts': [item],
        }).receipts,
        hasLength(1),
      );
      expect(() => PushReceiptBatch.parse({'receipts': []}), throwsFormatException);
      expect(
        () => PushReceiptBatch.parse({
          'receipts': List.filled(pushMaxReceiptBatch + 1, item),
        }),
        throwsFormatException,
      );
      expect(
        () => PushReceiptBatch.parse({
          'receipts': [item],
          'extra': true,
        }),
        throwsFormatException,
      );
      expect(
        () => PushReceiptBatch.parse({
          'receipts': [item],
          'batch': 1,
        }),
        throwsFormatException,
      );
    });

    test('future device clocks are clamped to host time, past clocks survive',
        () {
      final hostNow = DateTime.utc(2026, 12, 21, 7);
      final ahead = hostNow.add(const Duration(hours: 2));
      expect(sanitizePushOccurredAt(ahead, hostNow), hostNow);
      final withinSkew = hostNow.add(const Duration(minutes: 3));
      expect(sanitizePushOccurredAt(withinSkew, hostNow), withinSkew);
      final past = hostNow.subtract(const Duration(days: 2));
      expect(sanitizePushOccurredAt(past, hostNow), past);
    });
  });

  group('timeline state derivation', () {
    test('facts are independent and highest stage wins', () {
      expect(pushStateFromFacts(), PushDeliveryState.pending);
      expect(pushStateFromFacts(acceptedAt: 1), PushDeliveryState.accepted);
      expect(pushStateFromFacts(acceptedAt: 1, receivedAt: 2),
          PushDeliveryState.received);
      expect(
        pushStateFromFacts(acceptedAt: 1, receivedAt: 2, displayedAt: 3),
        PushDeliveryState.displayed,
      );
      expect(
        pushStateFromFacts(
          acceptedAt: 1,
          receivedAt: 2,
          displayedAt: 3,
          readAt: 4,
        ),
        PushDeliveryState.read,
      );
      // Read may be recorded without earlier facts (current-conversation read).
      expect(pushStateFromFacts(readAt: 4), PushDeliveryState.read);
      // A hint alone never advances the business stage.
      expect(pushStateFromFacts(hintReceivedAt: 5), PushDeliveryState.pending);
    });

    test('terminal states stay terminal', () {
      for (final terminal in [
        'cancelled',
        'superseded',
        'failed',
        'unavailable',
        'unknown',
        'retry',
      ]) {
        expect(
          pushStateFromFacts(acceptedAt: 1, terminalState: terminal),
          PushDeliveryState.parse(terminal),
        );
      }
    });

    test('timeline JSON carries ISO timestamps and nulls for missing facts', () {
      final timeline = PushDeliveryTimeline(
        deliveryId: 'pd_0123456789abcdef01234567',
        intentKey: 'msg:alice:direct-ai:3',
        revision: 0,
        channel: PushChannelWire.normal,
        operation: 'append',
        provider: 'fcm',
        state: PushDeliveryState.accepted,
        conversationId: 'direct-ai',
        messageId: 'm-3',
        seq: 3,
        attempts: 1,
        acceptedAt: 1000,
      );
      final json = timeline.toJson();
      expect(json['state'], 'accepted');
      expect(json['acceptedAt'], isNotNull);
      expect(json['receivedAt'], isNull);
      expect(json['displayedAt'], isNull);
      expect(json['readAt'], isNull);
      expect(jsonEncode(json), isNot(contains('你好')));
    });
  });

  group('gateway failure classification and retry', () {
    test('classifies token, rate limit, auth, transient, unknown and request '
        'failures', () {
      expect(
        classifyPushGatewayFailure(statusCode: 404, errorCode: 'UNREGISTERED'),
        PushGatewayFailure.invalidToken,
      );
      expect(
        classifyPushGatewayFailure(statusCode: 400, errorCode: 'INVALID_ARGUMENT'),
        PushGatewayFailure.invalidRequest,
      );
      expect(
        classifyPushGatewayFailure(statusCode: 429, errorCode: 'QUOTA_EXCEEDED'),
        PushGatewayFailure.rateLimited,
      );
      expect(
        classifyPushGatewayFailure(statusCode: 503, errorCode: 'UNAVAILABLE'),
        PushGatewayFailure.transient,
      );
      expect(
        classifyPushGatewayFailure(statusCode: 401, errorCode: 'UNAUTHENTICATED'),
        PushGatewayFailure.auth,
      );
      expect(
        classifyPushGatewayFailure(statusCode: null, timedOut: true),
        PushGatewayFailure.unknown,
      );
      expect(
        classifyPushGatewayFailure(statusCode: 504),
        PushGatewayFailure.unknown,
      );
      expect(classifyPushGatewayFailure(statusCode: 400), PushGatewayFailure.invalidRequest);
      expect(classifyPushGatewayFailure(statusCode: 500), PushGatewayFailure.transient);
      expect(classifyPushGatewayFailure(statusCode: 429), PushGatewayFailure.rateLimited);
      expect(classifyPushGatewayFailure(), PushGatewayFailure.unknown);
    });

    test('only transient and rate limited failures retry, with bounded '
        'exponential backoff and vendor retry-after', () {
      const transient = PushGatewayFailure.transient;
      expect(pushRetryDelay(1), const Duration(seconds: 30));
      expect(pushRetryDelay(2), const Duration(seconds: 60));
      expect(pushRetryDelay(3), const Duration(minutes: 2));
      expect(pushRetryDelay(4), const Duration(minutes: 4));
      expect(pushRetryDelay(20), pushMaxRetryDelay);
      expect(
        pushRetryDelay(1, retryAfter: const Duration(seconds: 120)),
        const Duration(seconds: 120),
      );
      expect(
        pushRetryDelay(1, retryAfter: const Duration(seconds: 0)),
        const Duration(seconds: 1),
      );
      expect(
        pushRetryDelay(1, retryAfter: const Duration(days: 3)),
        pushMaxRetryAfter,
      );

      final retry = decidePushRetry(failure: transient, failedAttempts: 1);
      expect(retry.retry, isTrue);
      expect(retry.delay, const Duration(seconds: 30));
      expect(retry.invalidateBinding, isFalse);

      final last = decidePushRetry(
        failure: transient,
        failedAttempts: pushMaxAttempts,
      );
      expect(last.retry, isFalse);
      expect(last.delay, isNull);

      final rate = decidePushRetry(
        failure: PushGatewayFailure.rateLimited,
        failedAttempts: 2,
        retryAfter: const Duration(seconds: 45),
      );
      expect(rate.retry, isTrue);
      expect(rate.delay, const Duration(seconds: 45));

      for (final failure in [
        PushGatewayFailure.invalidToken,
        PushGatewayFailure.invalidRequest,
        PushGatewayFailure.auth,
        PushGatewayFailure.unavailable,
        PushGatewayFailure.unknown,
      ]) {
        final decision = decidePushRetry(failure: failure, failedAttempts: 1);
        expect(decision.retry, isFalse, reason: '$failure must not blind-retry');
        expect(decision.delay, isNull);
      }

      final invalid = decidePushRetry(
        failure: PushGatewayFailure.invalidToken,
        failedAttempts: 1,
      );
      expect(invalid.invalidateBinding, isTrue);
      expect(invalid.unavailable, isFalse);

      final unavailable = decidePushRetry(
        failure: PushGatewayFailure.unavailable,
        failedAttempts: 1,
      );
      expect(unavailable.unavailable, isTrue);
      expect(unavailable.invalidateBinding, isFalse);
    });
  });
}
