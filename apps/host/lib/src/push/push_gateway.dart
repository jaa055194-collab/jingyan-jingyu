import 'dart:async';
import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';

/// One gateway submission. Deliberately carries only the opaque delivery
/// reference, the provider and the vendor token: there is no field for text,
/// account, conversation, message, sender or file names, so an adapter cannot
/// leak business content into a vendor envelope even by mistake.
class PushGatewayRequest {
  const PushGatewayRequest({
    required this.deliveryId,
    required this.provider,
    required this.token,
  });

  /// Opaque host-generated reference; also the neutral payload `ref`.
  final String deliveryId;
  final PushProviderKind provider;
  final String token;
}

/// Result of one gateway submission.
class PushGatewayResult {
  const PushGatewayResult.accepted()
    : accepted = true,
      failure = null,
      retryAfter = null,
      detail = null;

  const PushGatewayResult.failed(
    PushGatewayFailure this.failure, {
    this.retryAfter,
    this.detail,
  }) : accepted = false;

  final bool accepted;
  final PushGatewayFailure? failure;
  final Duration? retryAfter;

  /// Diagnostics only. Never contains a token, payload text or vendor body.
  final String? detail;
}

/// Host-side push gateway port (GPT大人 N2 alignment: "宿主 PushGateway，负责
/// 实际提交、厂商响应解析、错误分类和重试决定").
abstract interface class PushGateway {
  PushProviderKind get provider;

  Future<PushGatewayResult> send(PushGatewayRequest request);
}

/// Explicit default when no vendor credentials/SDK exist: reports
/// `unavailable` without network I/O. The event stream and reconnect diff sync
/// remain the delivery path, and pending deliveries stop retrying.
class UnavailablePushGateway implements PushGateway {
  const UnavailablePushGateway([this.provider = PushProviderKind.fcm]);

  @override
  final PushProviderKind provider;

  @override
  Future<PushGatewayResult> send(PushGatewayRequest request) async =>
      const PushGatewayResult.failed(
        PushGatewayFailure.unavailable,
        detail: 'channel_unavailable',
      );
}

/// Resolves the gateway for one provider. Providers without a configured
/// gateway resolve to [UnavailablePushGateway] for that provider.
class PushGatewayRegistry {
  PushGatewayRegistry({
    Map<PushProviderKind, PushGateway> gateways = const {},
  }) : _gateways = Map.unmodifiable(gateways);

  final Map<PushProviderKind, PushGateway> _gateways;

  PushGateway resolve(PushProviderKind provider) =>
      _gateways[provider] ?? UnavailablePushGateway(provider);

  bool isConfigured(PushProviderKind provider) =>
      _gateways.containsKey(provider);
}

/// Minimal HTTP seam for the FCM reference adapter. The default host composes
/// [UnavailablePushGateway]; tests and a future credentialed deployment inject
/// a sender.
class PushHttpRequest {
  const PushHttpRequest({
    required this.uri,
    required this.headers,
    required this.body,
  });

  final Uri uri;
  final Map<String, String> headers;
  final String body;
}

class PushHttpResponse {
  const PushHttpResponse({
    required this.statusCode,
    required this.body,
    this.headers = const {},
  });

  final int statusCode;
  final String body;
  final Map<String, String> headers;
}

typedef PushHttpSender = Future<PushHttpResponse> Function(PushHttpRequest request);

/// Supplies a short-lived OAuth access token; null means credentials are not
/// configured.
typedef PushAccessTokenProvider = Future<String?> Function();

/// FCM HTTP v1 reference adapter.
///
/// Wire mapping: the request is a data-only message —
/// `{"message":{"token":"<vendor token>","data":{"v":"1","kind":"sync","ref":"<opaque>"},"android":{"priority":"normal"}}}`.
/// It never includes a `notification` block, because a vendor-rendered
/// notification would bypass the N1 local gate. Vendor SDK/business onboarding
/// and real credentials remain 待接入; this adapter is exercised offline with
/// an injected [PushHttpSender].
class FcmHttpV1Gateway implements PushGateway {
  FcmHttpV1Gateway({
    required String projectId,
    required PushAccessTokenProvider accessToken,
    required PushHttpSender sender,
  }) : _projectId = projectId,
       _accessToken = accessToken,
       _sender = sender;

  final String _projectId;
  final PushAccessTokenProvider _accessToken;
  final PushHttpSender _sender;

  @override
  PushProviderKind get provider => PushProviderKind.fcm;

  Uri get endpoint =>
      Uri.parse('https://fcm.googleapis.com/v1/projects/$_projectId/messages:send');

  /// The exact vendor envelope. Only the three neutral payload keys plus the
  /// vendor token leave the host.
  static Map<String, Object?> buildMessage({
    required String token,
    required NeutralPushPayload payload,
  }) => {
    'message': {
      'token': token,
      'data': payload.toData(),
      'android': {'priority': 'normal'},
    },
  };

  @override
  Future<PushGatewayResult> send(PushGatewayRequest request) async {
    if (request.provider != PushProviderKind.fcm) {
      return const PushGatewayResult.failed(
        PushGatewayFailure.invalidRequest,
        detail: 'provider_mismatch',
      );
    }
    final String? access;
    try {
      access = await _accessToken();
    } catch (_) {
      return const PushGatewayResult.failed(
        PushGatewayFailure.auth,
        detail: 'access_token_unavailable',
      );
    }
    if (access == null || access.isEmpty) {
      return const PushGatewayResult.failed(
        PushGatewayFailure.auth,
        detail: 'no_access_token',
      );
    }
    final payload = NeutralPushPayload.sync(request.deliveryId);
    final PushHttpResponse response;
    try {
      response = await _sender(
        PushHttpRequest(
          uri: endpoint,
          headers: {
            'authorization': 'Bearer $access',
            'content-type': 'application/json',
          },
          body: jsonEncode(
            buildMessage(token: request.token, payload: payload),
          ),
        ),
      );
    } on TimeoutException {
      return const PushGatewayResult.failed(
        PushGatewayFailure.unknown,
        detail: 'timeout',
      );
    } catch (_) {
      return const PushGatewayResult.failed(
        PushGatewayFailure.transient,
        detail: 'transport_error',
      );
    }
    if (response.statusCode >= 200 && response.statusCode < 300) {
      return const PushGatewayResult.accepted();
    }
    final parsed = _parseFcmError(response.body);
    final failure = classifyPushGatewayFailure(
      statusCode: response.statusCode,
      errorCode: parsed.code ?? parsed.status,
    );
    return PushGatewayResult.failed(
      failure,
      retryAfter: _parseRetryAfter(response.headers),
      detail: parsed.status ?? parsed.code ?? 'http_${response.statusCode}',
    );
  }

  static ({String? status, String? code}) _parseFcmError(String body) {
    if (body.isEmpty || body.length > 32 * 1024) return (status: null, code: null);
    try {
      final decoded = jsonDecode(body);
      if (decoded is! Map) return (status: null, code: null);
      final error = decoded['error'];
      if (error is! Map) return (status: null, code: null);
      final status = error['status'];
      String? code;
      final details = error['details'];
      if (details is List) {
        for (final detail in details) {
          if (detail is Map && detail['errorCode'] is String) {
            code = detail['errorCode'] as String;
            break;
          }
        }
      }
      return (
        status: status is String ? status : null,
        code: code,
      );
    } on FormatException {
      return (status: null, code: null);
    }
  }

  static Duration? _parseRetryAfter(Map<String, String> headers) {
    String? raw;
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() == 'retry-after') {
        raw = entry.value.trim();
        break;
      }
    }
    if (raw == null || raw.isEmpty) return null;
    final seconds = int.tryParse(raw);
    if (seconds != null) return Duration(seconds: seconds);
    try {
      final at = DateTime.parse(raw);
      final delta = at.toUtc().difference(DateTime.now().toUtc());
      return delta.isNegative ? Duration.zero : delta;
    } on FormatException {
      return null;
    }
  }
}
