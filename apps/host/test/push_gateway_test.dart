import 'dart:async';
import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:test/test.dart';

class _Sender {
  _Sender(this.respond);

  final Future<PushHttpResponse> Function(PushHttpRequest request) respond;
  final List<PushHttpRequest> requests = <PushHttpRequest>[];

  Future<PushHttpResponse> call(PushHttpRequest request) {
    requests.add(request);
    return respond(request);
  }
}

FcmHttpV1Gateway _gateway(
  _Sender sender, {
  Future<String?> Function()? token,
  String projectId = 'jingyu-test',
}) => FcmHttpV1Gateway(
  projectId: projectId,
  accessToken: token ?? () async => 'ya29.test-access',
  sender: sender.call,
);

void main() {
  const ref = 'pd_0123456789abcdef01234567';
  const vendorToken = 'vendor-token:abc123';
  const secretText = '秘密正文-小满-文件名.pdf';

  group('FCM HTTP v1 reference adapter', () {
    test('sends a data-only neutral envelope with only v/kind/ref', () async {
      final sender = _Sender(
        (_) async => const PushHttpResponse(statusCode: 200, body: '{}'),
      );
      final gateway = _gateway(sender);
      final result = await gateway.send(
        const PushGatewayRequest(
          deliveryId: ref,
          provider: PushProviderKind.fcm,
          token: vendorToken,
        ),
      );
      expect(result.accepted, isTrue);
      final request = sender.requests.single;
      expect(
        request.uri.toString(),
        'https://fcm.googleapis.com/v1/projects/jingyu-test/messages:send',
      );
      expect(request.headers['authorization'], 'Bearer ya29.test-access');
      expect(request.headers['content-type'], 'application/json');

      final decoded = jsonDecode(request.body) as Map<String, Object?>;
      expect(decoded.keys.toSet(), {'message'});
      final message = decoded['message']! as Map<String, Object?>;
      expect(message.keys.toSet(), {'token', 'data', 'android'});
      expect(message['token'], vendorToken);
      expect(message['data'], {'v': '1', 'kind': 'sync', 'ref': ref});
      expect(
        (message['android']! as Map<String, Object?>).keys.toSet(),
        {'priority'},
      );

      // N2-15: content and business identifiers never enter the vendor body.
      final body = request.body;
      expect(body, isNot(contains('notification')));
      expect(body, isNot(contains(secretText)));
      expect(body, isNot(contains('小满')));
      expect(body, isNot(contains('alice')));
      expect(body, isNot(contains('direct-ai')));
      expect(body, isNot(contains('msg:alice')));
      expect(body, isNot(contains('fileName')));
      expect(body, isNot(contains('title')));
      expect(body, isNot(contains('body')));
      expect(body, isNot(contains('conversationId')));
      expect(body, isNot(contains('messageId')));
      expect(body, isNot(contains('accountId')));
    });

    test('buildMessage rejects nothing but only emits the neutral keys', () {
      final payload = NeutralPushPayload.sync(ref);
      final message = FcmHttpV1Gateway.buildMessage(
        token: vendorToken,
        payload: payload,
      );
      expect(jsonEncode(message), isNot(contains(secretText)));
      expect(
        (message['message']! as Map<String, Object?>)['data'],
        {'v': '1', 'kind': 'sync', 'ref': ref},
      );
    });

    test('maps vendor responses onto the shared failure classes and retry-after',
        () async {
      Future<PushGatewayResult> send(
        PushHttpResponse Function() response,
      ) => _gateway(_Sender((_) async => response())).send(
        const PushGatewayRequest(
          deliveryId: ref,
          provider: PushProviderKind.fcm,
          token: vendorToken,
        ),
      );

      final unregistered = await send(
        () => const PushHttpResponse(
          statusCode: 404,
          body:
              '{"error":{"status":"NOT_FOUND","details":[{"errorCode":"UNREGISTERED"}]}}',
        ),
      );
      expect(unregistered.accepted, isFalse);
      expect(unregistered.failure, PushGatewayFailure.invalidToken);

      final invalid = await send(
        () => const PushHttpResponse(
          statusCode: 400,
          body: '{"error":{"status":"INVALID_ARGUMENT"}}',
        ),
      );
      expect(invalid.failure, PushGatewayFailure.invalidRequest);

      final quota = await send(
        () => const PushHttpResponse(
          statusCode: 429,
          headers: {'retry-after': '45'},
          body: '{"error":{"status":"RESOURCE_EXHAUSTED"}}',
        ),
      );
      expect(quota.failure, PushGatewayFailure.rateLimited);
      expect(quota.retryAfter, const Duration(seconds: 45));

      final unavailable = await send(
        () => const PushHttpResponse(
          statusCode: 503,
          body: '{"error":{"status":"UNAVAILABLE"}}',
        ),
      );
      expect(unavailable.failure, PushGatewayFailure.transient);

      final auth = await send(
        () => const PushHttpResponse(
          statusCode: 401,
          body: '{"error":{"status":"UNAUTHENTICATED"}}',
        ),
      );
      expect(auth.failure, PushGatewayFailure.auth);

      final gatewayTimeout = await send(
        () => const PushHttpResponse(statusCode: 504, body: 'gateway timeout'),
      );
      expect(gatewayTimeout.failure, PushGatewayFailure.unknown);
    });

    test('transport timeout stays unknown; transport error is transient; '
        'missing credentials never calls the transport', () async {
      final timeoutSender = _Sender((_) async => throw TimeoutException('slow'));
      final timedOut = await _gateway(timeoutSender).send(
        const PushGatewayRequest(
          deliveryId: ref,
          provider: PushProviderKind.fcm,
          token: vendorToken,
        ),
      );
      expect(timedOut.failure, PushGatewayFailure.unknown);
      expect(timedOut.detail, 'timeout');

      final brokenSender = _Sender((_) async => throw StateError('socket'));
      final broken = await _gateway(brokenSender).send(
        const PushGatewayRequest(
          deliveryId: ref,
          provider: PushProviderKind.fcm,
          token: vendorToken,
        ),
      );
      expect(broken.failure, PushGatewayFailure.transient);

      final noCreds = _Sender(
        (_) async => const PushHttpResponse(statusCode: 200, body: '{}'),
      );
      final noAuth = await _gateway(
        noCreds,
        token: () async => null,
      ).send(
        const PushGatewayRequest(
          deliveryId: ref,
          provider: PushProviderKind.fcm,
          token: vendorToken,
        ),
      );
      expect(noAuth.failure, PushGatewayFailure.auth);
      expect(noCreds.requests, isEmpty);
    });

    test('rejects a request for another provider without I/O', () async {
      final sender = _Sender(
        (_) async => const PushHttpResponse(statusCode: 200, body: '{}'),
      );
      final result = await _gateway(sender).send(
        const PushGatewayRequest(
          deliveryId: ref,
          provider: PushProviderKind.huawei,
          token: vendorToken,
        ),
      );
      expect(result.failure, PushGatewayFailure.invalidRequest);
      expect(sender.requests, isEmpty);
    });
  });

  group('gateway defaults', () {
    test('unconfigured providers resolve to an explicit unavailable gateway',
        () async {
      final registry = PushGatewayRegistry();
      expect(registry.isConfigured(PushProviderKind.fcm), isFalse);
      for (final provider in PushProviderKind.values) {
        final gateway = registry.resolve(provider);
        expect(gateway, isA<UnavailablePushGateway>());
        expect(gateway.provider, provider);
        final result = await gateway.send(
          PushGatewayRequest(
            deliveryId: ref,
            provider: provider,
            token: vendorToken,
          ),
        );
        expect(result.accepted, isFalse);
        expect(result.failure, PushGatewayFailure.unavailable);
        expect(result.detail, 'channel_unavailable');
      }
    });

    test('a configured gateway is resolved for its provider only', () async {
      final fcm = _gateway(
        _Sender((_) async => const PushHttpResponse(statusCode: 200, body: '{}')),
      );
      final registry = PushGatewayRegistry(
        gateways: {PushProviderKind.fcm: fcm},
      );
      expect(registry.isConfigured(PushProviderKind.fcm), isTrue);
      expect(registry.resolve(PushProviderKind.fcm), same(fcm));
      expect(
        registry.resolve(PushProviderKind.xiaomi),
        isA<UnavailablePushGateway>(),
      );
    });
  });
}
