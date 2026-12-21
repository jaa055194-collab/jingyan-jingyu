/// R3/N2 push channel, device binding, neutral payload and delivery timeline
/// contracts.
///
/// Pure Dart: shared by the host push module, the Flutter push client and the
/// tests. It performs no I/O and has no Flutter, platform or host imports.
///
/// Privacy boundary: a vendor push payload is strictly neutral. It carries only
/// a protocol version, a kind and an opaque delivery reference. Message text,
/// conversation or AI names, account/device IDs, file names, unread counts and
/// message IDs never enter the vendor payload; the payload only wakes the app,
/// which then pulls details through the authorised sync path.
///
/// Delivery timeline (GPT大人 N2 alignment, 2026-12-21): the four business
/// timepoints are independent facts and may arrive out of order:
///  * `accepted` — a downstream push gateway explicitly accepted the delivery;
///  * `received` — the recipient device persisted the effective business record
///    (event stream or sync diff), NOT merely that a wake hint arrived;
///  * `displayed` — Android actually posted the system notification;
///  * `read` — a real read ACK covers the message.
/// `hint` is recorded separately (`hintReceivedAt`) for "the phone received a
/// neutral wake hint"; O11 uses `receivedAt` for business delivery. Gateway
/// acceptance never counts as delivery.
library;

import 'dart:convert';

// ---------------------------------------------------------------------------
// Bounds and constants
// ---------------------------------------------------------------------------

/// Maximum receipts accepted in one `POST /push/receipts` batch.
const int pushMaxReceiptBatch = 50;

/// Maximum length of a free-form host/device identifier (account, device,
/// conversation, message).
const int pushMaxIdLength = 512;

/// Maximum length of an opaque push token.
const int pushMaxTokenLength = 4096;

/// Maximum length of the message notification dedupe key (`msg:...`).
const int pushMaxIntentKeyLength = 1024;

/// Maximum attempt counter for one delivery before it becomes `failed`.
const int pushMaxAttempts = 6;

/// Base delay for exponential retry of transient gateway failures.
const Duration pushBaseRetryDelay = Duration(seconds: 30);

/// Cap for the exponential retry backoff.
const Duration pushMaxRetryDelay = Duration(minutes: 30);

/// Cap applied to a vendor supplied `Retry-After` hint.
const Duration pushMaxRetryAfter = Duration(hours: 6);

/// Device clocks may run ahead of the host by at most this much; receipts with
/// a later `occurredAt` are clamped to the host receipt time.
const Duration pushMaxClockSkew = Duration(minutes: 5);

/// Earliest representable fact time (2020-01-01T00:00:00Z).
const int pushTimelineEpochMs = 1577836800000;

/// Latest representable fact time (2100-01-01T00:00:00Z).
const int pushTimelineCeilingMs = 4102444800000;

Never _bad(String key) => throw FormatException('invalid_field: $key');

String _requireText(
  Object? value,
  String key, {
  int maxLength = pushMaxIdLength,
  bool allowWhitespace = true,
}) {
  if (value is! String || value.isEmpty || value.length > maxLength) {
    _bad(key);
  }
  for (final unit in value.codeUnits) {
    if (unit < 0x20 || unit == 0x7F) _bad(key);
    if (!allowWhitespace && (unit == 0x20 || unit == 0x09)) _bad(key);
  }
  return value;
}

String? _optionalText(
  Object? value,
  String key, {
  int maxLength = pushMaxIdLength,
  bool allowWhitespace = true,
}) {
  if (value == null) return null;
  return _requireText(
    value,
    key,
    maxLength: maxLength,
    allowWhitespace: allowWhitespace,
  );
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

// ---------------------------------------------------------------------------
// Providers and product channels
// ---------------------------------------------------------------------------

/// Vendor push providers the public adapter surface knows about.
///
/// Only [fcm] has a reference HTTP mapping in this repository; the domestic
/// vendors are declared so bindings and payloads share one stable wire
/// vocabulary, while their SDK/business integrations remain 待接入.
enum PushProviderKind {
  fcm('fcm'),
  huawei('huawei'),
  xiaomi('xiaomi'),
  oppo('oppo'),
  vivo('vivo'),
  honor('honor');

  const PushProviderKind(this.wire);

  final String wire;

  static PushProviderKind? tryParse(Object? value) {
    for (final provider in values) {
      if (provider.wire == value) return provider;
    }
    return null;
  }

  static PushProviderKind parse(Object? value) {
    final parsed = tryParse(value);
    if (parsed == null) _bad('provider');
    return parsed;
  }
}

/// Product notification channel wires. These mirror R3/N1's
/// `NotificationChannel.wire` values and the Android channel table; a delivery
/// row carries the channel so the client can route the N1 gate without any
/// content in the vendor payload.
abstract final class PushChannelWire {
  static const normal = 'normal';
  static const proactive = 'proactive';
  static const task = 'task';

  static const values = <String>{normal, proactive, task};

  /// Maps the stored message provenance onto the product channel using the
  /// same rule as N1's `channelForMessageSource`:
  /// rule greeting / model proactive → proactive; scheduled / Agent write-back
  /// → task; everything else → normal.
  static String forMessageSource(Object? source, {Object? origin}) {
    if (source == 'owner_model_proactive' ||
        source == 'owner_rule_greeting' ||
        origin == 'model_proactive' ||
        origin == 'rule_greeting') {
      return proactive;
    }
    if (source == 'scheduled' ||
        source == 'agent' ||
        origin == 'scheduled' ||
        origin == 'agent') {
      return task;
    }
    return normal;
  }

  static bool isValid(Object? value) => value is String && values.contains(value);
}

/// Message dedupe/intent key shared with R3/N1 (`messageDedupeKey`).
/// `seq` is stable across edits and recalls.
String pushMessageIntentKey(String accountId, String conversationId, int seq) =>
    'msg:$accountId:$conversationId:$seq';

// ---------------------------------------------------------------------------
// Neutral vendor payload
// ---------------------------------------------------------------------------

/// The only payload shape a vendor push may carry.
///
/// Wire form: `{"v":"1","kind":"sync","ref":"<opaque-delivery-reference>"}`.
/// Any extra key (for example title/body/accountId/conversationId) is rejected
/// on both encode-side construction and decode-side parsing so content cannot
/// leak into a vendor envelope by accident.
class NeutralPushPayload {
  const NeutralPushPayload._({
    required this.v,
    required this.kind,
    required this.ref,
  });

  /// Builds the single supported neutral payload: a sync hint for [ref].
  factory NeutralPushPayload.sync(String ref) {
    if (!isValidRef(ref)) _bad('ref');
    return NeutralPushPayload._(v: protocolVersion, kind: kindSync, ref: ref);
  }

  static const String protocolVersion = '1';
  static const String kindSync = 'sync';

  static final RegExp _refPattern = RegExp(r'^[A-Za-z0-9_-]{8,80}$');

  final String v;
  final String kind;

  /// Opaque delivery reference generated by the host. It is not a business ID
  /// and reveals nothing without an authorised host lookup.
  final String ref;

  static bool isValidRef(Object? value) =>
      value is String && _refPattern.hasMatch(value);

  Map<String, Object?> toJson() => {'v': v, 'kind': kind, 'ref': ref};

  /// FCM data-message form: every value is already a string and only the three
  /// neutral keys exist.
  Map<String, String> toData() => {'v': v, 'kind': kind, 'ref': ref};

  String encode() => jsonEncode(toJson());

  /// Strict parse of the decoded JSON object.
  static NeutralPushPayload parse(Object? decoded) {
    final map = _object(decoded, 'payload');
    _onlyKeys(map, const {'v', 'kind', 'ref'});
    if (map['v'] != protocolVersion) _bad('v');
    if (map['kind'] != kindSync) _bad('kind');
    final ref = map['ref'];
    if (!isValidRef(ref)) _bad('ref');
    return NeutralPushPayload._(
      v: protocolVersion,
      kind: kindSync,
      ref: ref as String,
    );
  }

  /// Strict parse of a raw JSON string.
  static NeutralPushPayload parseJson(String raw) {
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      throw const FormatException('invalid_field: payload');
    }
    return parse(decoded);
  }

  /// Strict parse of a string→string data map (FCM `message.data`).
  static NeutralPushPayload fromData(Map<Object?, Object?> data) {
    for (final value in data.values) {
      if (value is! String) _bad('payload');
    }
    return parse(data);
  }

  @override
  String toString() => 'NeutralPushPayload(${encode()})';
}

// ---------------------------------------------------------------------------
// Device binding registration
// ---------------------------------------------------------------------------

/// Body of `PUT /api/v1/push/devices/current`.
class PushDeviceRegistration {
  const PushDeviceRegistration({
    required this.provider,
    required this.token,
    this.platform = 'android',
    this.appVersion = '',
  });

  final PushProviderKind provider;

  /// Vendor device token. Stored encrypted on the host, never returned by any
  /// API or written to logs/audit.
  final String token;
  final String platform;
  final String appVersion;

  Map<String, Object?> toJson() => {
    'provider': provider.wire,
    'token': token,
    'platform': platform,
    if (appVersion.isNotEmpty) 'appVersion': appVersion,
  };

  static PushDeviceRegistration parse(Object? json) {
    final map = _object(json, 'registration');
    _onlyKeys(map, const {'provider', 'token', 'platform', 'appVersion'});
    final provider = PushProviderKind.parse(map['provider']);
    final token = _requireText(
      map['token'],
      'token',
      maxLength: pushMaxTokenLength,
      allowWhitespace: false,
    );
    final platform = map['platform'] == null
        ? 'android'
        : _requireText(map['platform'], 'platform', maxLength: 32);
    final appVersion = map['appVersion'] == null
        ? ''
        : _requireText(map['appVersion'], 'appVersion', maxLength: 64);
    return PushDeviceRegistration(
      provider: provider,
      token: token,
      platform: platform,
      appVersion: appVersion,
    );
  }
}

// ---------------------------------------------------------------------------
// Delivery timeline
// ---------------------------------------------------------------------------

/// Fact kinds a device may report for a delivery.
///
/// [hint] = device received the neutral wake hint; [received] = effective
/// business record persisted; [displayed] = system notification posted;
/// [read] = real read ACK covers the message.
enum PushReceiptKind {
  hint('hint'),
  received('received'),
  displayed('displayed'),
  read('read');

  const PushReceiptKind(this.wire);

  final String wire;

  static PushReceiptKind? tryParse(Object? value) {
    for (final kind in values) {
      if (kind.wire == value) return kind;
    }
    return null;
  }

  static PushReceiptKind parse(Object? value) {
    final parsed = tryParse(value);
    if (parsed == null) _bad('kind');
    return parsed;
  }
}

/// Delivery state stored on the host.
///
/// Gateway execution states: [pending] → [retry] → [accepted] / [unknown] /
/// [unavailable] / [failed] / [cancelled] / [superseded]. Facts advance the
/// visible state: [accepted] → [received] → [displayed] → [read]. A fact may
/// arrive before the gateway attempt (event stream or sync diff wins the race),
/// in which case the delivery starts at that stage and no push is sent.
enum PushDeliveryState {
  pending('pending'),
  retry('retry'),
  unknown('unknown'),
  unavailable('unavailable'),
  failed('failed'),
  accepted('accepted'),
  received('received'),
  displayed('displayed'),
  read('read'),
  cancelled('cancelled'),
  superseded('superseded');

  const PushDeliveryState(this.wire);

  final String wire;

  /// Terminal states never get another gateway attempt.
  bool get isTerminal =>
      this == failed ||
      this == cancelled ||
      this == superseded ||
      this == unavailable ||
      this == unknown;

  /// Whether the device holds the effective business record.
  bool get isDelivered =>
      this == received || this == displayed || this == read;

  static PushDeliveryState? tryParse(Object? value) {
    for (final state in values) {
      if (state.wire == value) return state;
    }
    return null;
  }

  static PushDeliveryState parse(Object? value) {
    final parsed = tryParse(value);
    if (parsed == null) _bad('state');
    return parsed;
  }
}

/// Highest stage backed by a recorded timestamp (or [PushDeliveryState.pending]
/// when nothing happened yet). Facts are allowed to be sparse and out of order.
PushDeliveryState pushStateFromFacts({
  int? acceptedAt,
  int? hintReceivedAt,
  int? receivedAt,
  int? displayedAt,
  int? readAt,
  String? terminalState,
}) {
  // A wake hint alone (`hintReceivedAt`) is recorded separately and never
  // advances the business stage; O11 uses `receivedAt` for delivery.
  switch (terminalState) {
    case 'cancelled':
      return PushDeliveryState.cancelled;
    case 'superseded':
      return PushDeliveryState.superseded;
    case 'failed':
      return PushDeliveryState.failed;
    case 'unavailable':
      return PushDeliveryState.unavailable;
    case 'unknown':
      return PushDeliveryState.unknown;
    case 'retry':
      return PushDeliveryState.retry;
  }
  if (readAt != null) return PushDeliveryState.read;
  if (displayedAt != null) return PushDeliveryState.displayed;
  if (receivedAt != null) return PushDeliveryState.received;
  if (acceptedAt != null) return PushDeliveryState.accepted;
  return PushDeliveryState.pending;
}

/// One receipt fact reported by a device (body item of
/// `POST /api/v1/push/receipts`).
///
/// A receipt references either an opaque [deliveryId] (from a neutral wake
/// hint) or an authorised business reference — the N1 intent key plus revision,
/// conversation, message and seq — so a device that received a message through
/// the event stream or sync diff before the host push job ran can still record
/// its evidence; the host merges that receipt into the delivery once the
/// business reference validates.
class PushReceiptFact {
  const PushReceiptFact({
    required this.kind,
    required this.occurredAt,
    this.deliveryId,
    this.intentKey,
    this.revision,
    this.conversationId,
    this.messageId,
    this.seq,
  });

  final PushReceiptKind kind;

  /// Device clock reading when the fact happened. The host also records its
  /// own receipt time; the two are stored separately.
  final DateTime occurredAt;

  final String? deliveryId;
  final String? intentKey;
  final int? revision;
  final String? conversationId;
  final String? messageId;
  final int? seq;

  bool get hasDeliveryRef => deliveryId != null;

  bool get hasBusinessRef =>
      intentKey != null &&
      revision != null &&
      conversationId != null &&
      messageId != null &&
      seq != null;

  Map<String, Object?> toJson() => {
    'kind': kind.wire,
    'occurredAt': occurredAt.toUtc().toIso8601String(),
    if (deliveryId != null) 'deliveryId': deliveryId,
    if (intentKey != null) 'intentKey': intentKey,
    if (revision != null) 'revision': revision,
    if (conversationId != null) 'conversationId': conversationId,
    if (messageId != null) 'messageId': messageId,
    if (seq != null) 'seq': seq,
  };

  static PushReceiptFact parse(Object? json) {
    final map = _object(json, 'receipt');
    _onlyKeys(map, const {
      'kind',
      'occurredAt',
      'deliveryId',
      'intentKey',
      'revision',
      'conversationId',
      'messageId',
      'seq',
    });
    final kind = PushReceiptKind.parse(map['kind']);
    final occurredAt = _parseFactTime(map['occurredAt']);
    final deliveryId = _optionalText(
      map['deliveryId'],
      'deliveryId',
      maxLength: 80,
    );
    if (deliveryId != null && !NeutralPushPayload.isValidRef(deliveryId)) {
      _bad('deliveryId');
    }
    final intentKey = _optionalText(
      map['intentKey'],
      'intentKey',
      maxLength: pushMaxIntentKeyLength,
    );
    final conversationId = _optionalText(
      map['conversationId'],
      'conversationId',
      maxLength: pushMaxIdLength,
    );
    final messageId = _optionalText(
      map['messageId'],
      'messageId',
      maxLength: pushMaxIdLength,
    );
    final revision = map['revision'];
    if (revision != null && (revision is! int || revision < 0)) {
      _bad('revision');
    }
    final seq = map['seq'];
    if (seq != null && (seq is! int || seq < 0)) _bad('seq');
    final hasBusiness =
        intentKey != null &&
        revision != null &&
        conversationId != null &&
        messageId != null &&
        seq != null;
    if (deliveryId == null && !hasBusiness) _bad('reference');
    return PushReceiptFact(
      kind: kind,
      occurredAt: occurredAt,
      deliveryId: deliveryId,
      intentKey: hasBusiness ? intentKey : null,
      revision: hasBusiness ? revision as int : null,
      conversationId: hasBusiness ? conversationId : null,
      messageId: hasBusiness ? messageId : null,
      seq: hasBusiness ? seq as int : null,
    );
  }
}

DateTime _parseFactTime(Object? value) {
  if (value is! String || value.isEmpty || value.length > 40) {
    _bad('occurredAt');
  }
  final parsed = DateTime.tryParse(value);
  if (parsed == null) _bad('occurredAt');
  final utc = parsed.toUtc();
  final ms = utc.millisecondsSinceEpoch;
  if (ms < pushTimelineEpochMs || ms >= pushTimelineCeilingMs) {
    _bad('occurredAt');
  }
  return utc;
}

/// Clamps a device timestamp that runs ahead of the host clock beyond the
/// allowed skew; past timestamps are preserved as reported.
DateTime sanitizePushOccurredAt(DateTime occurredAt, DateTime hostNow) {
  final utc = occurredAt.toUtc();
  final ceiling = hostNow.toUtc().add(pushMaxClockSkew);
  return utc.isAfter(ceiling) ? hostNow.toUtc() : utc;
}

/// Body of `POST /api/v1/push/receipts`: `{"receipts":[...]}` with 1–50 items.
class PushReceiptBatch {
  const PushReceiptBatch(this.receipts);

  final List<PushReceiptFact> receipts;

  static PushReceiptBatch parse(Object? json) {
    final map = _object(json, 'batch');
    _onlyKeys(map, const {'receipts'});
    final raw = map['receipts'];
    if (raw is! List || raw.isEmpty || raw.length > pushMaxReceiptBatch) {
      _bad('receipts');
    }
    return PushReceiptBatch([
      for (final item in raw) PushReceiptFact.parse(item),
    ]);
  }
}

/// One authorised delivery timeline returned by
/// `GET /api/v1/push/deliveries/{deliveryId}`.
///
/// Timestamps are epoch milliseconds (UTC); JSON uses ISO-8601 strings or null.
/// `acceptedAt`, `hintReceivedAt`, `receivedAt`, `displayedAt`, `readAt` are
/// independent and any of them may be null. Business fields are metadata only —
/// never message text.
class PushDeliveryTimeline {
  const PushDeliveryTimeline({
    required this.deliveryId,
    required this.intentKey,
    required this.revision,
    required this.channel,
    required this.operation,
    required this.provider,
    required this.state,
    required this.conversationId,
    required this.messageId,
    required this.seq,
    required this.attempts,
    this.deviceId = '',
    this.bindingGeneration = 0,
    this.acceptedAt,
    this.hintReceivedAt,
    this.receivedAt,
    this.displayedAt,
    this.readAt,
    this.cancelledAt,
    this.createdAt,
    this.updatedAt,
    this.lastError,
  });

  final String deliveryId;
  final String intentKey;
  final int revision;
  final String channel;
  final String operation;
  final String provider;
  final PushDeliveryState state;
  final String conversationId;
  final String messageId;
  final int seq;
  final int attempts;

  /// Recipient device of this delivery row (own-account only) and the binding
  /// generation it was sent under. `0` marks a sync-path delivery recorded
  /// while the device had no push binding.
  final String deviceId;
  final int bindingGeneration;
  final int? acceptedAt;
  final int? hintReceivedAt;
  final int? receivedAt;
  final int? displayedAt;
  final int? readAt;
  final int? cancelledAt;
  final int? createdAt;
  final int? updatedAt;
  final String? lastError;

  static String? _iso(int? ms) => ms == null
      ? null
      : DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true).toIso8601String();

  Map<String, Object?> toJson() => {
    'deliveryId': deliveryId,
    'intentKey': intentKey,
    'revision': revision,
    'channel': channel,
    'operation': operation,
    'provider': provider,
    'state': state.wire,
    'conversationId': conversationId,
    'messageId': messageId,
    'seq': seq,
    'attempts': attempts,
    'deviceId': deviceId,
    'bindingGeneration': bindingGeneration,
    'acceptedAt': _iso(acceptedAt),
    'hintReceivedAt': _iso(hintReceivedAt),
    'receivedAt': _iso(receivedAt),
    'displayedAt': _iso(displayedAt),
    'readAt': _iso(readAt),
    'cancelledAt': _iso(cancelledAt),
    'createdAt': _iso(createdAt),
    'updatedAt': _iso(updatedAt),
    if (lastError != null) 'lastError': lastError,
  };
}

// ---------------------------------------------------------------------------
// Gateway failure classification and retry decisions
// ---------------------------------------------------------------------------

/// Normalised failure classes a [PushGateway] may report.
enum PushGatewayFailure {
  /// Network error, vendor 5xx, temporary unavailability.
  transient('transient'),

  /// Vendor rate limit / quota exceeded; honour `retryAfter` when supplied.
  rateLimited('rate_limited'),

  /// The token is no longer registered: invalidate this binding generation.
  invalidToken('invalid_token'),

  /// The request itself is malformed and will never succeed.
  invalidRequest('invalid_request'),

  /// Gateway credentials were rejected.
  auth('auth'),

  /// No push channel is configured for this provider; fall back to the event
  /// stream and reconnect diff sync.
  unavailable('unavailable'),

  /// The gateway timed out after the request may have been accepted. The result
  /// is unknown; a blind retry could duplicate a healthy push.
  unknown('unknown');

  const PushGatewayFailure(this.wire);

  final String wire;

  /// Only transient/rate-limited failures are retried, with bounded backoff.
  bool get retryable =>
      this == transient || this == rateLimited;

  /// Permanent token invalidation for this binding generation.
  bool get invalidatesBinding => this == invalidToken;

  bool get channelUnavailable => this == unavailable;

  /// Terminal non-retryable failures (never a token invalidation).
  bool get permanent => this == invalidRequest || this == auth;
}

/// Classifies a vendor/HTTP gateway outcome onto the shared failure classes.
///
/// [statusCode] is the HTTP status (or vendor equivalent), [errorCode] the
/// vendor error code/name when available, and [timedOut] marks a transport
/// timeout where the request may have reached the vendor.
PushGatewayFailure classifyPushGatewayFailure({
  int? statusCode,
  String? errorCode,
  bool timedOut = false,
}) {
  if (timedOut) return PushGatewayFailure.unknown;
  final code = (errorCode ?? '').toUpperCase();
  if (code.contains('UNREGISTERED') ||
      code.contains('NOT_REGISTERED') ||
      code.contains('INVALID_TOKEN') ||
      code.contains('TOKEN_INVALID')) {
    return PushGatewayFailure.invalidToken;
  }
  if (code.contains('QUOTA') ||
      code.contains('RATE_LIMIT') ||
      code.contains('RATE_LIMITED') ||
      code.contains('TOO_MANY') ||
      code.contains('THROTTL')) {
    return PushGatewayFailure.rateLimited;
  }
  if (code.contains('UNAVAILABLE') || code.contains('INTERNAL')) {
    return PushGatewayFailure.transient;
  }
  if (code.contains('UNAUTHENTICATED') ||
      code.contains('PERMISSION_DENIED') ||
      code.contains('AUTH') ||
      code.contains('CREDENTIAL')) {
    return PushGatewayFailure.auth;
  }
  if (code.contains('TIMEOUT') || code.contains('DEADLINE')) {
    return PushGatewayFailure.unknown;
  }
  if (code.contains('INVALID_ARGUMENT') || code.contains('INVALID_REQUEST')) {
    return PushGatewayFailure.invalidRequest;
  }
  final status = statusCode;
  if (status == null) return PushGatewayFailure.unknown;
  if (status == 404) return PushGatewayFailure.invalidToken;
  if (status == 429) return PushGatewayFailure.rateLimited;
  if (status == 401 || status == 403) return PushGatewayFailure.auth;
  if (status == 408 || status == 504) return PushGatewayFailure.unknown;
  if (status >= 500) return PushGatewayFailure.transient;
  if (status >= 400) return PushGatewayFailure.invalidRequest;
  if (status >= 200 && status < 300) return PushGatewayFailure.transient;
  return PushGatewayFailure.unknown;
}

/// Bounded exponential backoff for a failed attempt. A vendor supplied
/// `retryAfter` is honoured within `[1s, pushMaxRetryAfter]` and takes
/// precedence over the exponential delay.
Duration pushRetryDelay(int failedAttempts, {Duration? retryAfter}) {
  if (retryAfter != null) {
    const minimum = Duration(seconds: 1);
    if (retryAfter < minimum) return minimum;
    if (retryAfter > pushMaxRetryAfter) return pushMaxRetryAfter;
    return retryAfter;
  }
  final exponent = failedAttempts <= 1 ? 0 : failedAttempts - 1;
  if (exponent > 16) return pushMaxRetryDelay;
  final factor = 1 << exponent;
  final delay = pushBaseRetryDelay * factor;
  return delay > pushMaxRetryDelay ? pushMaxRetryDelay : delay;
}

/// What the host executor should do after one gateway attempt.
class PushRetryDecision {
  const PushRetryDecision({
    required this.retry,
    required this.invalidateBinding,
    required this.unavailable,
    this.delay,
  });

  final bool retry;
  final bool invalidateBinding;
  final bool unavailable;
  final Duration? delay;
}

/// Decides the next step for one failed gateway attempt. [failedAttempts] is
/// the 1-based count including this failure.
PushRetryDecision decidePushRetry({
  required PushGatewayFailure failure,
  required int failedAttempts,
  Duration? retryAfter,
}) {
  final attempts = failedAttempts < 1 ? 1 : failedAttempts;
  final retry = failure.retryable && attempts < pushMaxAttempts;
  return PushRetryDecision(
    retry: retry,
    invalidateBinding: failure.invalidatesBinding,
    unavailable: failure.channelUnavailable,
    delay: retry ? pushRetryDelay(attempts, retryAfter: retryAfter) : null,
  );
}
