/// R3/N2 push API adapter: device binding, receipt upload and delivery
/// timeline reads against the host push routes.
///
/// Wire shape is camelCase JSON with ISO-8601 UTC timestamps. Every response is
/// parsed strictly and bounded: an unexpected field, a wrong type, an
/// out-of-range index or a timestamp outside the shared timeline window is a
/// [FormatException], never silently coerced. No message text, title or body
/// passes through this adapter; receipts and timelines carry neutral metadata
/// only.
library;

import 'dart:async';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'host_connection.dart';

Never _bad(String key) => throw FormatException('invalid_field: $key');

String _text(Object? value, String key, {int maxLength = 512}) {
  if (value is! String || value.isEmpty || value.length > maxLength) {
    _bad(key);
  }
  for (final unit in value.codeUnits) {
    if (unit < 0x20 || unit == 0x7F) _bad(key);
  }
  return value;
}

String? _optionalText(Object? value, String key, {int maxLength = 512}) {
  if (value == null) return null;
  return _text(value, key, maxLength: maxLength);
}

Map<String, Object?> _object(Object? value, String key) {
  if (value is! Map) _bad(key);
  final out = <String, Object?>{};
  for (final entry in value.entries) {
    if (entry.key is! String) _bad(key);
    out[entry.key as String] = entry.value;
  }
  return out;
}

void _onlyKeys(Map<String, Object?> map, Set<String> allowed) {
  for (final key in map.keys) {
    if (!allowed.contains(key)) _bad(key);
  }
}

int _int(Object? value, String key, {int min = 0}) {
  if (value is! int || value < min) _bad(key);
  return value;
}

int? _optionalInt(Object? value, String key, {int min = 0}) {
  if (value == null) return null;
  return _int(value, key, min: min);
}

int? _optionalEpoch(Object? value, String key) {
  if (value == null) return null;
  final raw = _text(value, key, maxLength: 40);
  final parsed = DateTime.tryParse(raw);
  if (parsed == null) _bad(key);
  final ms = parsed.toUtc().millisecondsSinceEpoch;
  if (ms < pushTimelineEpochMs || ms >= pushTimelineCeilingMs) _bad(key);
  return ms;
}

// ---------------------------------------------------------------------------
// Device binding
// ---------------------------------------------------------------------------

/// One device push binding returned by `PUT/DELETE /push/devices/current`.
///
/// `generation` is the host-side binding generation: a re-registration or token
/// rotation starts a new generation and the previous one's late facts must not
/// be attributed to it. `state` is `active` or `unregistered`.
class PushDeviceBinding {
  const PushDeviceBinding({
    required this.accountId,
    required this.deviceId,
    required this.provider,
    required this.generation,
    required this.state,
    this.platform = 'android',
    this.appVersion = '',
    this.registeredAt = '',
    this.updatedAt = '',
    this.invalidatedAt = '',
  });

  final String accountId;
  final String deviceId;

  /// Vendor provider wire (`fcm|huawei|xiaomi|oppo|vivo|honor`).
  final String provider;
  final int generation;
  final String state;
  final String platform;
  final String appVersion;
  final String registeredAt;
  final String updatedAt;
  final String invalidatedAt;

  bool get isActive =>
      state == 'active' &&
      accountId.isNotEmpty &&
      deviceId.isNotEmpty &&
      generation >= 0;

  bool get isUnregistered => state == 'unregistered';

  static const Set<String> _keys = {
    'accountId',
    'deviceId',
    'provider',
    'generation',
    'state',
    'platform',
    'appVersion',
    'registeredAt',
    'updatedAt',
    'invalidatedAt',
  };

  Map<String, Object?> toJson() => {
    'accountId': accountId,
    'deviceId': deviceId,
    'provider': provider,
    'generation': generation,
    'state': state,
    'platform': platform,
    'appVersion': appVersion,
    'registeredAt': registeredAt,
    'updatedAt': updatedAt,
    if (invalidatedAt.isNotEmpty) 'invalidatedAt': invalidatedAt,
  };

  /// Strict parse. [partial] accepts the minimal `unregistered` shape a DELETE
  /// response may carry (`state` plus optional identity fields); a registration
  /// response must carry every binding field.
  static PushDeviceBinding parse(Object? json, {bool partial = false}) {
    final map = _object(json, 'binding');
    _onlyKeys(map, _keys);
    final state = _text(map['state'], 'state', maxLength: 32);
    if (state != 'active' && state != 'unregistered') _bad('state');
    final provider = map['provider'];
    if (provider != null && PushProviderKind.tryParse(provider) == null) {
      _bad('provider');
    }
    // A registration response and any active binding in a DELETE response
    // must carry every identity field; only an `unregistered` binding may be a
    // minimal shape.
    final requireFull = !partial || state == 'active';
    if (requireFull) {
      if (provider == null) _bad('provider');
      _text(map['accountId'], 'accountId');
      _text(map['deviceId'], 'deviceId');
      _text(map['platform'] ?? 'android', 'platform', maxLength: 32);
      _text(map['registeredAt'], 'registeredAt', maxLength: 64);
      _text(map['updatedAt'], 'updatedAt', maxLength: 64);
      if (state == 'active') {
        _int(map['generation'], 'generation');
      } else {
        _optionalInt(map['generation'], 'generation');
      }
    } else {
      _optionalText(map['accountId'], 'accountId');
      _optionalText(map['deviceId'], 'deviceId');
      _optionalText(map['platform'], 'platform', maxLength: 32);
      _optionalText(map['appVersion'], 'appVersion', maxLength: 64);
      _optionalText(map['registeredAt'], 'registeredAt', maxLength: 64);
      _optionalText(map['updatedAt'], 'updatedAt', maxLength: 64);
      _optionalInt(map['generation'], 'generation');
    }
    _optionalText(map['appVersion'], 'appVersion', maxLength: 64);
    _optionalText(map['invalidatedAt'], 'invalidatedAt', maxLength: 64);
    return PushDeviceBinding(
      accountId: (map['accountId'] as String?) ?? '',
      deviceId: (map['deviceId'] as String?) ?? '',
      provider: (provider as String?) ?? '',
      generation: (map['generation'] as int?) ?? 0,
      state: state,
      platform: (map['platform'] as String?) ?? 'android',
      appVersion: (map['appVersion'] as String?) ?? '',
      registeredAt: (map['registeredAt'] as String?) ?? '',
      updatedAt: (map['updatedAt'] as String?) ?? '',
      invalidatedAt: (map['invalidatedAt'] as String?) ?? '',
    );
  }
}

/// One per-receipt result of `POST /api/v1/push/receipts`.
enum PushReceiptResultStatus {
  recorded('recorded'),
  duplicate('duplicate'),
  rejected('rejected');

  const PushReceiptResultStatus(this.wire);

  final String wire;

  static PushReceiptResultStatus? tryParse(Object? value) {
    for (final status in values) {
      if (status.wire == value) return status;
    }
    return null;
  }
}

class PushReceiptResult {
  const PushReceiptResult({
    required this.index,
    required this.status,
    this.deliveryId,
    this.kind,
    this.state,
  });

  /// Index into the submitted batch (0-based).
  final int index;
  final PushReceiptResultStatus status;

  /// Delivery the fact was attributed to; null when the host rejected it or
  /// could not resolve a business reference.
  final String? deliveryId;
  final PushReceiptKind? kind;
  final PushDeliveryState? state;

  /// Whether the client must drop this fact from its offline queue. `recorded`
  /// and `duplicate` are both settled; `rejected` is permanent too (the host
  /// will never accept a malformed/disowned fact) and must not be retried.
  bool get settled => true;

  static PushReceiptResult parse(
    Object? json, {
    required int batchLength,
  }) {
    final map = _object(json, 'result');
    _onlyKeys(map, const {'index', 'status', 'deliveryId', 'kind', 'state'});
    final index = _int(map['index'], 'index');
    if (index >= batchLength) _bad('index');
    final status = PushReceiptResultStatus.tryParse(map['status']);
    if (status == null) _bad('status');
    final deliveryRaw = map['deliveryId'];
    final String? deliveryId;
    if (deliveryRaw == null) {
      deliveryId = null;
    } else {
      if (!NeutralPushPayload.isValidRef(deliveryRaw)) _bad('deliveryId');
      deliveryId = deliveryRaw as String;
    }
    final kindRaw = map['kind'];
    final PushReceiptKind? kind;
    if (kindRaw == null) {
      kind = null;
    } else {
      kind = PushReceiptKind.tryParse(kindRaw);
      if (kind == null) _bad('kind');
    }
    final stateRaw = map['state'];
    final PushDeliveryState? state;
    if (stateRaw == null) {
      state = null;
    } else {
      state = PushDeliveryState.tryParse(stateRaw);
      if (state == null) _bad('state');
    }
    return PushReceiptResult(
      index: index,
      status: status,
      deliveryId: deliveryId,
      kind: kind,
      state: state,
    );
  }
}

// ---------------------------------------------------------------------------
// Delivery timeline
// ---------------------------------------------------------------------------

/// Strict parser for the authorized `PushDeliveryTimeline` wire object.
///
/// Core owns the timeline contract and its `toJson`; this parser mirrors it
/// without adding the inverse to core. Unknown keys, missing required fields,
/// non-ISO timestamps and out-of-range values are rejected. Business metadata
/// only — no message text exists in this shape.
class PushDeliveryTimelineJson {
  PushDeliveryTimelineJson._();

  static const Set<String> _keys = {
    'deliveryId',
    'intentKey',
    'revision',
    'channel',
    'operation',
    'provider',
    'state',
    'conversationId',
    'messageId',
    'seq',
    'attempts',
    'acceptedAt',
    'hintReceivedAt',
    'receivedAt',
    'displayedAt',
    'readAt',
    'cancelledAt',
    'createdAt',
    'updatedAt',
    'lastError',
  };

  static PushDeliveryTimeline parse(Object? json) {
    final map = _object(json, 'timeline');
    _onlyKeys(map, _keys);
    final state = PushDeliveryState.tryParse(map['state']);
    if (state == null) _bad('state');
    final channel = map['channel'];
    if (!PushChannelWire.isValid(channel)) _bad('channel');
    final deliveryId = map['deliveryId'];
    if (!NeutralPushPayload.isValidRef(deliveryId)) _bad('deliveryId');
    return PushDeliveryTimeline(
      deliveryId: deliveryId as String,
      intentKey: _text(
        map['intentKey'],
        'intentKey',
        maxLength: pushMaxIntentKeyLength,
      ),
      revision: _int(map['revision'], 'revision'),
      channel: channel as String,
      operation: _text(map['operation'], 'operation', maxLength: 64),
      provider: _text(map['provider'], 'provider', maxLength: 64),
      state: state,
      conversationId: _text(map['conversationId'], 'conversationId'),
      messageId: _text(map['messageId'], 'messageId'),
      seq: _int(map['seq'], 'seq'),
      attempts: _int(map['attempts'], 'attempts'),
      acceptedAt: _optionalEpoch(map['acceptedAt'], 'acceptedAt'),
      hintReceivedAt: _optionalEpoch(map['hintReceivedAt'], 'hintReceivedAt'),
      receivedAt: _optionalEpoch(map['receivedAt'], 'receivedAt'),
      displayedAt: _optionalEpoch(map['displayedAt'], 'displayedAt'),
      readAt: _optionalEpoch(map['readAt'], 'readAt'),
      cancelledAt: _optionalEpoch(map['cancelledAt'], 'cancelledAt'),
      createdAt: _optionalEpoch(map['createdAt'], 'createdAt'),
      updatedAt: _optionalEpoch(map['updatedAt'], 'updatedAt'),
      lastError: _optionalText(map['lastError'], 'lastError', maxLength: 512),
    );
  }
}

// ---------------------------------------------------------------------------
// Adapter
// ---------------------------------------------------------------------------

/// HTTP adapter for the R3/N2 push routes.
///
/// All requests are bounded: receipt batches are 1–50 items, ids are validated
/// against the same rules as core, and a delivery timeline response is rejected
/// when malformed. `getDelivery` maps the host's 404 (unknown or not this
/// account) to null so a late hint of a previous account is simply ignored.
class PushApi {
  PushApi(this.connection);

  final HostConnection connection;

  static const int maxReceiptsPerBatch = pushMaxReceiptBatch;

  /// `PUT /api/v1/push/devices/current`: register or rotate this device's
  /// vendor token. The account and device identity come from the auth context.
  Future<PushDeviceBinding> registerDevice(
    PushDeviceRegistration registration, {
    bool retryAuthentication = true,
  }) async {
    // Re-validate on the client so no malformed token/id leaves the device.
    PushDeviceRegistration.parse(registration.toJson());
    try {
      final raw = await connection.request(
        'PUT',
        Routes.pushDeviceCurrent,
        body: registration.toJson(),
        retryAuthentication: retryAuthentication,
      );
      _onlyKeys(raw, const {'binding'});
      if (raw['binding'] == null) _bad('binding');
      final binding = PushDeviceBinding.parse(raw['binding']);
      if (!binding.isActive) _bad('binding');
      return binding;
    } on FormatException {
      throw const FormatException('推送绑定响应无效');
    } on SocketException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on HttpException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on TlsException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on TimeoutException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    }
  }

  /// `DELETE /api/v1/push/devices/current`: unregister this device. Returns the
  /// host's unregistered binding (or null when the host has no binding row).
  Future<PushDeviceBinding?> unregisterDevice({
    bool retryAuthentication = true,
  }) async {
    try {
      final raw = await connection.request(
        'DELETE',
        Routes.pushDeviceCurrent,
        retryAuthentication: retryAuthentication,
      );
      _onlyKeys(raw, const {'binding'});
      final binding = raw['binding'];
      if (binding == null) return null;
      return PushDeviceBinding.parse(binding, partial: true);
    } on FormatException {
      throw const FormatException('推送解绑响应无效');
    } on SocketException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on HttpException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on TlsException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on TimeoutException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    }
  }

  /// `POST /api/v1/push/receipts`: submit one bounded batch (1–50 facts).
  ///
  /// Returns one result per submitted fact, in host order. A malformed result
  /// list (missing/duplicate index, unknown status, unknown delivery id) is a
  /// [FormatException] — the caller keeps the batch for a bounded retry because
  /// the host may have applied it without a readable acknowledgement.
  Future<List<PushReceiptResult>> submitReceipts(
    List<PushReceiptFact> receipts, {
    bool retryAuthentication = true,
  }) async {
    if (receipts.isEmpty || receipts.length > pushMaxReceiptBatch) {
      throw const FormatException('推送回执批量无效');
    }
    for (final receipt in receipts) {
      // Re-parse every outgoing fact: keeps client-side validation identical to
      // the host's and prevents unvalidated references from being uploaded.
      PushReceiptFact.parse(receipt.toJson());
    }
    try {
      final raw = await connection.request(
        'POST',
        Routes.pushReceipts,
        body: {
          'receipts': [for (final receipt in receipts) receipt.toJson()],
        },
        retryAuthentication: retryAuthentication,
      );
      _onlyKeys(raw, const {'results'});
      final list = raw['results'];
      if (list is! List || list.length != receipts.length) {
        _bad('results');
      }
      final results = <PushReceiptResult>[];
      final seen = <int>{};
      for (final item in list) {
        final result = PushReceiptResult.parse(
          item,
          batchLength: receipts.length,
        );
        if (!seen.add(result.index)) _bad('results');
        results.add(result);
      }
      if (seen.length != receipts.length) _bad('results');
      results.sort((a, b) => a.index.compareTo(b.index));
      return List<PushReceiptResult>.unmodifiable(results);
    } on FormatException {
      throw const FormatException('推送回执响应无效');
    } on SocketException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on HttpException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on TlsException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on TimeoutException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    }
  }

  /// `GET /api/v1/push/deliveries/{deliveryId}`: read one authorized delivery
  /// timeline. Unknown or non-own deliveries return null (404); the caller
  /// ignores them instead of treating them as an error or evidence of another
  /// account's activity.
  Future<PushDeliveryTimeline?> getDelivery(
    String deliveryId, {
    bool retryAuthentication = true,
  }) async {
    if (!NeutralPushPayload.isValidRef(deliveryId)) {
      throw const FormatException('推送投递引用无效');
    }
    try {
      final raw = await connection.request(
        'GET',
        Routes.pushDelivery.replaceAll(
          '{deliveryId}',
          Uri.encodeComponent(deliveryId),
        ),
        retryAuthentication: retryAuthentication,
      );
      return PushDeliveryTimelineJson.parse(raw);
    } on HostRequestException catch (error) {
      if (error.failure.code == FailureCode.notFound) return null;
      rethrow;
    } on FormatException {
      throw const FormatException('推送时间线响应无效');
    } on SocketException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on HttpException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on TlsException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on TimeoutException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    }
  }
}
