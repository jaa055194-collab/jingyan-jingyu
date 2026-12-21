import 'dart:convert';

import 'package:client_flutter/app/notifications/notification_intent.dart';
import 'package:client_flutter/app/notifications/push_channel.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';

/// R3/N2 push channel port: strict neutral payload routing, explicit
/// unavailability, the Android bridge adapter and the neutral snapshot shape.
const _pushChannel = MethodChannel(pushChannelName);

Future<void> _inbound(String method, Object? arguments) async {
  final data = const StandardMethodCodec().encodeMethodCall(
    MethodCall(method, arguments),
  );
  await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .handlePlatformMessage(pushChannelName, data, (_) {});
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('PushPayloadRouter', () {
    const router = PushPayloadRouter();

    test('accepts exactly the neutral sync payload as a map or raw JSON', () {
      final hint = router.route(
        {'v': '1', 'kind': 'sync', 'ref': 'pd_12345678'},
        receivedAt: DateTime.utc(2026, 12, 21, 0, 1),
      );
      expect(hint, isNotNull);
      expect(hint!.ref, 'pd_12345678');
      expect(hint.receivedAt, DateTime.utc(2026, 12, 21, 0, 1));

      final fromJson = router.route('{"v":"1","kind":"sync","ref":"pd_12345678"}');
      expect(fromJson?.ref, 'pd_12345678');
    });

    test('drops invalid payloads and anything carrying content', () {
      for (final raw in <Object?>[
        // Content fields alongside a valid neutral core.
        {'v': '1', 'kind': 'sync', 'ref': 'pd_12345678', 'title': '私聊'},
        {'v': '1', 'kind': 'sync', 'ref': 'pd_12345678', 'body': 'secret'},
        {'v': '1', 'kind': 'sync', 'ref': 'pd_12345678', 'accountId': 'alice'},
        {'v': '1', 'kind': 'sync', 'ref': 'pd_12345678', 'conversationId': 'conv-1'},
        // Wrong envelope.
        {'v': '2', 'kind': 'sync', 'ref': 'pd_12345678'},
        {'v': '1', 'kind': 'message', 'ref': 'pd_12345678'},
        {'v': '1', 'kind': 'sync', 'ref': 'short'},
        {'v': '1', 'kind': 'sync', 'ref': 'bad ref'},
        {'v': '1', 'kind': 'sync'},
        {'v': '1', 'kind': 'sync', 'ref': 12345678},
        '{"v":"1","kind":"sync","ref":"pd_12345678","body":"secret"}',
        'not json',
        null,
        42,
        ['v', 'kind', 'ref'],
      ]) {
        expect(
          router.route(raw),
          isNull,
          reason: '$raw must be dropped without a record',
        );
      }
    });
  });

  group('PushChannelState', () {
    test('available requires a known provider and a valid token', () {
      final state = PushChannelState.available(
        provider: PushProviderKind.fcm,
        token: 'vendor-token-1',
      );
      expect(state.available, isTrue);
      expect(state.registration(appVersion: '1.2.3')?.toJson(), {
        'provider': 'fcm',
        'token': 'vendor-token-1',
        'platform': 'android',
        'appVersion': '1.2.3',
      });
      expect(const PushChannelState.unavailable().registration(), isNull);
    });

    test('platform reply parsing is strict and conservative', () {
      final available = PushChannelState.fromPlatform({
        'available': true,
        'provider': 'xiaomi',
        'token': 'vendor-token-2',
        'reason': 'available',
      });
      expect(available.available, isTrue);
      expect(available.provider, PushProviderKind.xiaomi);

      for (final raw in <Object?>[
        null,
        'not a map',
        {'available': false, 'reason': 'vendor_sdk_not_integrated'},
        {'available': true, 'provider': 'unknown', 'token': 'tok'},
        {'available': true, 'provider': 'fcm'},
        {'available': true, 'provider': 'fcm', 'token': 'has space'},
        {'available': true, 'provider': 'fcm', 'token': 'tok', 'extra': 1},
        {'available': 'yes', 'provider': 'fcm', 'token': 'tok'},
      ]) {
        expect(
          PushChannelState.fromPlatform(raw).available,
          isFalse,
          reason: '$raw must not claim an available channel',
        );
      }
    });
  });

  group('UnavailablePushChannelAdapter', () {
    test('is explicitly unavailable, never emits a hint and yields no binding', () async {
      final adapter = UnavailablePushChannelAdapter();
      final hints = <PushIncomingHint>[];
      final subscription = adapter.hints.listen(hints.add);
      await adapter.attach();
      final state = await adapter.initialize();
      expect(state.available, isFalse);
      expect(state.token, isNull);
      expect(state.provider, isNull);
      expect((await adapter.refreshToken()).available, isFalse);
      expect(state.registration(), isNull);
      await Future<void>.delayed(Duration.zero);
      expect(hints, isEmpty);
      await adapter.detach();
      await subscription.cancel();
      await adapter.dispose();
    });
  });

  group('AndroidPushChannelAdapter', () {
    late List<MethodCall> calls;
    late Future<Object?> Function(MethodCall call) responder;

    setUp(() {
      calls = [];
      responder = (call) async => null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_pushChannel, (call) async {
            calls.add(call);
            return responder(call);
          });
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_pushChannel, null);
    });

    test('reports the bridge state and falls back to channelState for token refresh', () async {
      responder = (call) async => call.method == 'refreshToken'
          ? null
          : {
              'available': true,
              'provider': 'fcm',
              'token': 'vendor-token-1',
              'reason': 'available',
            };
      final adapter = AndroidPushChannelAdapter();
      expect((await adapter.initialize()).available, isTrue);
      final refreshed = await adapter.refreshToken();
      expect(refreshed.available, isTrue);
      expect(refreshed.token, 'vendor-token-1');
      expect(
        calls.map((call) => call.method),
        ['channelState', 'refreshToken', 'channelState'],
      );
      await adapter.dispose();
    });

    test('a bridge reporting unavailable never fabricates availability', () async {
      responder = (call) async => {
        'available': false,
        'provider': null,
        'token': null,
        'reason': 'vendor_sdk_not_integrated',
      };
      final adapter = AndroidPushChannelAdapter();
      final state = await adapter.initialize();
      expect(state.available, isFalse);
      expect(state.reason, 'vendor_sdk_not_integrated');
      expect(state.registration(), isNull);
      await adapter.dispose();
    });

    test('emits only strictly neutral hints while attached', () async {
      responder = (call) async => {
        'available': false,
        'reason': 'vendor_sdk_not_integrated',
      };
      final adapter = AndroidPushChannelAdapter();
      final hints = <PushIncomingHint>[];
      final subscription = adapter.hints.listen(hints.add);
      await adapter.initialize();

      // Before attach: dropped.
      await _inbound('hint', {'v': '1', 'kind': 'sync', 'ref': 'pd_12345678'});
      await Future<void>.delayed(Duration.zero);
      expect(hints, isEmpty);

      await adapter.attach();
      await _inbound('hint', {'v': '1', 'kind': 'sync', 'ref': 'pd_12345678'});
      await _inbound('hint', {
        'v': '1',
        'kind': 'sync',
        'ref': 'pd_12345678',
        'body': 'secret',
      });
      await _inbound('hint', '{"v":"1","kind":"sync","ref":"pd_87654321"}');
      await _inbound('other', {'v': '1', 'kind': 'sync', 'ref': 'pd_11111111'});
      await Future<void>.delayed(Duration.zero);
      expect(hints.map((hint) => hint.ref), ['pd_12345678', 'pd_87654321']);

      await adapter.detach();
      await _inbound('hint', {'v': '1', 'kind': 'sync', 'ref': 'pd_22222222'});
      await Future<void>.delayed(Duration.zero);
      expect(hints.map((hint) => hint.ref), ['pd_12345678', 'pd_87654321']);
      await subscription.cancel();
      await adapter.dispose();
    });

    test('a missing native bridge degrades to unavailable', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_pushChannel, null);
      final adapter = AndroidPushChannelAdapter();
      final state = await adapter.initialize();
      expect(state.available, isFalse);
      await adapter.dispose();
    });
  });

  group('PushSnapshotCodec', () {
    NotificationRow row({
      String accountId = 'alice',
      String conversationId = 'conv-1',
      int seq = 1,
      int revision = 0,
      NotificationChannel channel = NotificationChannel.normal,
      String messageId = 'm-1',
      NotificationTarget? target,
      String? dedupeKey,
    }) => NotificationRow(
      rowKey: '${channel.wire}:$conversationId',
      intent: NotificationIntent(
        channel: channel,
        accountId: accountId,
        dedupeKey: dedupeKey ?? messageDedupeKey(accountId, conversationId, seq),
        revision: revision,
        target:
            target ??
            NotificationTarget.conversation(
              conversationId: conversationId,
              messageId: messageId,
              seq: seq,
            ),
        title: '私聊标题',
        body: '绝密正文',
        unread: 7,
      ),
    );

    test('emits only neutral message rows and no title or body', () {
      final now = DateTime.utc(2026, 12, 21).millisecondsSinceEpoch;
      final snapshot = PushSnapshotCodec.build(
        accountId: 'alice',
        generation: 4,
        nowMs: now,
        rows: [
          row(seq: 3, revision: 2, channel: NotificationChannel.proactive, messageId: 'm-3'),
          row(seq: 4, channel: NotificationChannel.task, conversationId: 'conv-2', messageId: 'm-4'),
          // Excluded: another account, empty message id, non-conversation target,
          // wrong dedupe key for the account/conversation/seq.
          row(accountId: 'bob'),
          row(seq: 5, messageId: ''),
          row(target: const NotificationTarget.call('call-1'), seq: 6),
          row(seq: 7, dedupeKey: 'msg:alice:conv-1:99'),
        ],
      );
      expect(snapshot.keys.toSet(), {
        'accountId',
        'generation',
        'publishedAtMs',
        'rows',
      });
      expect(snapshot['accountId'], 'alice');
      expect(snapshot['generation'], 4);
      expect(snapshot['publishedAtMs'], now);
      final rows = snapshot['rows']! as List;
      expect(rows, hasLength(2));
      final first = rows.first as Map<String, Object?>;
      expect(first.keys.toSet(), {
        'intentKey',
        'revision',
        'channel',
        'conversationId',
        'messageId',
        'seq',
        'unread',
        'accountId',
        'expiresAtMs',
      });
      expect(first, {
        'intentKey': 'msg:alice:conv-1:3',
        'revision': 2,
        'channel': 'proactive',
        'conversationId': 'conv-1',
        'messageId': 'm-3',
        'seq': 3,
        'unread': 7,
        'accountId': 'alice',
        'expiresAtMs': now + PushSnapshotCodec.ttlMs,
      });
      expect((rows[1] as Map)['channel'], 'task');
      final encoded = jsonEncode(snapshot);
      expect(encoded.contains('绝密正文'), isFalse);
      expect(encoded.contains('私聊标题'), isFalse);
      expect(encoded.contains('bob'), isFalse);
      expect(encoded.contains('call-1'), isFalse);
    });

    test('a negative generation is clamped to zero', () {
      final snapshot = PushSnapshotCodec.build(
        accountId: 'alice',
        generation: -3,
        nowMs: 1000,
        rows: const [],
      );
      expect(snapshot['generation'], 0);
      expect(snapshot['rows'], isEmpty);
    });
  });

  group('native pending reply', () {
    test('parses receipts, hints and needsSync from the bridge', () {
      final pending = PushNativePending.parse({
        'receipts': [
          {
            'kind': 'displayed',
            'occurredAt': '2026-12-21T00:02:00.000Z',
            'intentKey': 'msg:alice:conv-1:3',
            'revision': 0,
            'conversationId': 'conv-1',
            'messageId': 'm-3',
            'seq': 3,
          },
        ],
        'hints': [
          {'ref': 'pd_12345678', 'hintReceivedAt': '2026-12-21T00:01:00.000Z'},
        ],
        'needsSync': true,
      });
      expect(pending.receipts, hasLength(1));
      expect(pending.receipts.single.kind, PushReceiptKind.displayed);
      expect(pending.receipts.single.intentKey, 'msg:alice:conv-1:3');
      expect(pending.hints.single.ref, 'pd_12345678');
      expect(pending.hints.single.receivedAt, DateTime.utc(2026, 12, 21, 0, 1));
      expect(pending.needsSync, isTrue);
    });

    test('rejects malformed or content-bearing pending replies', () {
      for (final raw in <Object?>[
        null,
        {},
        {'receipts': [], 'hints': [], 'needsSync': 'yes'},
        {'receipts': [], 'hints': [], 'needsSync': false, 'body': 'secret'},
        {
          'receipts': [
            {'kind': 'displayed', 'occurredAt': '2026-12-21T00:02:00.000Z'},
          ],
          'hints': [],
          'needsSync': false,
        },
        {
          'receipts': [],
          'hints': [
            {'ref': 'bad ref', 'hintReceivedAt': '2026-12-21T00:01:00.000Z'},
          ],
          'needsSync': false,
        },
        {
          'receipts': [],
          'hints': [
            {'ref': 'pd_12345678', 'hintReceivedAt': '2026-12-21T00:01:00.000Z', 'title': 'x'},
          ],
          'needsSync': false,
        },
      ]) {
        expect(
          () => PushNativePending.parse(raw),
          throwsFormatException,
          reason: '$raw must be rejected',
        );
      }
    });
  });
}
