/// R3/N2 push channel port and Android bridge.
///
/// [PushChannelAdapter] is the only seam a vendor push SDK may implement. The
/// default is [UnavailablePushChannelAdapter]: it never pretends a channel is
/// available, never emits a hint and yields no token, so the runtime registers
/// no device binding. [AndroidPushChannelAdapter] talks to the native
/// `jingyu/push` bridge; today the bridge reports `available: false` because no
/// FCM / domestic vendor SDK is linked into the Android app — the adapter and
/// the native intake below are the wiring seam, not a claim of real delivery.
///
/// Privacy boundary: an incoming vendor payload goes through
/// [PushPayloadRouter], which accepts exactly the core `NeutralPushPayload`
/// (`{"v":"1","kind":"sync","ref":"<opaque>"}`). Any payload carrying content
/// fields (title/body/accountId/conversationId/...) or any other shape is
/// dropped without a record and without touching the ledger.
library;

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:jingyu_core/jingyu_core.dart';

import 'notification_intent.dart';

/// Method channel shared by the vendor-hint intake and the native durable
/// snapshot/binding bridge.
const String pushChannelName = 'jingyu/push';

/// Availability of the vendor push channel for this device/session.
///
/// [available] is true only when a vendor SDK produced a provider + token. The
/// token is held in memory only; it is never logged, persisted in Dart state or
/// written to the receipt ledger.
class PushChannelState {
  const PushChannelState._({
    required this.available,
    required this.provider,
    required this.token,
    required this.reason,
  });

  /// Explicit unavailability. [reason] is diagnostic only and never shown.
  const PushChannelState.unavailable([this.reason = 'channel_unavailable'])
    : available = false,
      provider = null,
      token = null;

  /// Available state; the provider and token are validated against the same
  /// bounds as [PushDeviceRegistration] so an unusable pair never leaves here.
  factory PushChannelState.available({
    required PushProviderKind provider,
    required String token,
  }) {
    PushDeviceRegistration.parse({
      'provider': provider.wire,
      'token': token,
      'platform': 'android',
    });
    return PushChannelState._(
      available: true,
      provider: provider,
      token: token,
      reason: 'available',
    );
  }

  final bool available;
  final PushProviderKind? provider;
  final String? token;
  final String reason;

  /// Builds the registration body for the host; null while unavailable.
  PushDeviceRegistration? registration({
    String platform = 'android',
    String appVersion = '',
  }) {
    final provider = this.provider;
    final token = this.token;
    if (!available || provider == null || token == null) return null;
    return PushDeviceRegistration(
      provider: provider,
      token: token,
      platform: platform,
      appVersion: appVersion,
    );
  }

  /// Strict parse of the native `channelState` / `refreshToken` reply.
  static PushChannelState fromPlatform(Object? raw) {
    if (raw is! Map) {
      return const PushChannelState.unavailable('channel_bridge_unavailable');
    }
    const allowed = {'available', 'provider', 'token', 'reason'};
    for (final key in raw.keys) {
      if (key is! String || !allowed.contains(key)) {
        return const PushChannelState.unavailable('channel_bridge_invalid');
      }
    }
    final available = raw['available'];
    if (available is! bool) {
      return const PushChannelState.unavailable('channel_bridge_invalid');
    }
    final reasonRaw = raw['reason'];
    final reason = reasonRaw is String && reasonRaw.isNotEmpty &&
            reasonRaw.length <= 64
        ? reasonRaw
        : (available ? 'available' : 'channel_unavailable');
    if (!available) {
      return PushChannelState.unavailable(reason);
    }
    final provider = PushProviderKind.tryParse(raw['provider']);
    final token = raw['token'];
    if (provider == null || token is! String) {
      return const PushChannelState.unavailable('vendor_sdk_not_integrated');
    }
    try {
      return PushChannelState.available(provider: provider, token: token);
    } on FormatException {
      return const PushChannelState.unavailable('vendor_token_invalid');
    }
  }

  @override
  String toString() =>
      'PushChannelState(available: $available, provider: ${provider?.wire}, reason: $reason)';
}

/// One strictly parsed neutral wake hint. It proves only that a hint arrived;
/// business delivery is recorded separately after the message is persisted.
class PushIncomingHint {
  const PushIncomingHint({required this.ref, required this.receivedAt});

  /// Opaque delivery reference (`pd_...`) — not a business id.
  final String ref;

  /// Device clock reading when the payload arrived.
  final DateTime receivedAt;

  @override
  String toString() => 'PushIncomingHint($ref)';
}

/// Strict neutral-payload router. A payload is either exactly the core
/// [NeutralPushPayload] or it is dropped: invalid JSON, extra keys (content
/// such as title/body/accountId/conversationId), non-string data values, a
/// wrong version/kind or a malformed ref all produce null. Nothing is recorded
/// for a dropped payload.
class PushPayloadRouter {
  const PushPayloadRouter();

  /// Raw JSON text is bounded before decoding; a vendor envelope is tiny.
  static const int maxRawLength = 4096;

  PushIncomingHint? route(Object? raw, {DateTime? receivedAt}) {
    final NeutralPushPayload payload;
    try {
      if (raw is String) {
        if (raw.isEmpty || raw.length > maxRawLength) return null;
        payload = NeutralPushPayload.parseJson(raw);
      } else if (raw is Map) {
        final data = <Object?, Object?>{};
        for (final entry in raw.entries) {
          data[entry.key] = entry.value;
        }
        payload = NeutralPushPayload.fromData(data);
      } else {
        return null;
      }
    } on FormatException {
      return null;
    } on TypeError {
      return null;
    }
    return PushIncomingHint(
      ref: payload.ref,
      receivedAt: (receivedAt ?? DateTime.now()).toUtc(),
    );
  }
}

/// The push channel port: availability, vendor token refresh, session
/// attach/detach and strictly parsed neutral hints. Binding registration and
/// unregistration are host HTTP calls owned by the runtime through [PushApi];
/// the adapter owns only the vendor side of that lifecycle.
abstract class PushChannelAdapter {
  /// Probes the channel and begins listening for hints (for the Android adapter
  /// this installs the `jingyu/push` inbound handler).
  Future<PushChannelState> initialize();

  /// Asks the vendor SDK for the current/rotated token. The runtime calls this
  /// when a session becomes ready to decide whether to register a binding.
  Future<PushChannelState> refreshToken();

  /// Hints received after [attach] and before [detach] are emitted. Payloads
  /// arriving while detached are dropped.
  Stream<PushIncomingHint> get hints;

  Future<void> attach();

  /// Stops delivering hints for the ending session (logout / account switch).
  Future<void> detach();

  Future<void> dispose();
}

/// Default adapter: explicitly unavailable, never fabricates a token or hint.
class UnavailablePushChannelAdapter implements PushChannelAdapter {
  UnavailablePushChannelAdapter([this.reason = 'vendor_channel_not_configured']);

  final String reason;
  final StreamController<PushIncomingHint> _hints =
      StreamController<PushIncomingHint>.broadcast();
  bool _disposed = false;

  @override
  Future<PushChannelState> initialize() async => PushChannelState.unavailable(reason);

  @override
  Future<PushChannelState> refreshToken() async =>
      PushChannelState.unavailable(reason);

  @override
  Stream<PushIncomingHint> get hints => _hints.stream;

  @override
  Future<void> attach() async {}

  @override
  Future<void> detach() async {}

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await _hints.close();
  }
}

/// Android adapter over the native `jingyu/push` bridge.
///
/// The bridge is the seam a real FCM / vendor SDK service would call:
/// `channelState`/`refreshToken` report availability (today: unavailable,
/// `vendor_sdk_not_integrated`), inbound `hint` method calls carry the raw
/// neutral payload, which is routed through [PushPayloadRouter] and dropped if
/// it is anything else. Any missing platform implementation degrades to
/// [PushChannelState.unavailable].
class AndroidPushChannelAdapter implements PushChannelAdapter {
  AndroidPushChannelAdapter({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel(pushChannelName);

  final MethodChannel _channel;
  final PushPayloadRouter _router = const PushPayloadRouter();
  final StreamController<PushIncomingHint> _hints =
      StreamController<PushIncomingHint>.broadcast();
  bool _listening = false;
  bool _attached = false;
  bool _disposed = false;
  PushChannelState _state =
      const PushChannelState.unavailable('vendor_sdk_not_integrated');

  PushChannelState get lastState => _state;

  Future<Object?> _onMethodCall(MethodCall call) async {
    if (call.method != 'hint') return null;
    if (_attached && !_disposed) {
      // The native side may wrap the raw vendor data or pass it directly.
      final arguments = call.arguments;
      final raw = arguments is Map && arguments.length == 1 &&
              arguments.containsKey('payload')
          ? arguments['payload']
          : arguments;
      final hint = _router.route(raw);
      if (hint != null) _hints.add(hint);
    }
    return null;
  }

  Future<void> _listen() async {
    if (_listening || _disposed) return;
    _listening = true;
    _channel.setMethodCallHandler(_onMethodCall);
  }

  @override
  Future<PushChannelState> initialize() async {
    await _listen();
    return _probe('channelState');
  }

  Future<PushChannelState> _probe(String method) async {
    if (_disposed) return const PushChannelState.unavailable('disposed');
    try {
      final raw = await _channel.invokeMethod<Object?>(method);
      if (raw == null) {
        return const PushChannelState.unavailable('vendor_sdk_not_integrated');
      }
      _state = PushChannelState.fromPlatform(raw);
      return _state;
    } on MissingPluginException {
      _state = const PushChannelState.unavailable('channel_bridge_unavailable');
      return _state;
    } on PlatformException {
      _state = const PushChannelState.unavailable('channel_bridge_unavailable');
      return _state;
    }
  }

  @override
  Future<PushChannelState> refreshToken() async {
    // Prefer the vendor refresh; an older bridge without it falls back to the
    // plain availability probe so a token that is still current is not lost.
    final refreshed = await _probe('refreshToken');
    if (refreshed.available) return refreshed;
    return _probe('channelState');
  }

  @override
  Stream<PushIncomingHint> get hints => _hints.stream;

  @override
  Future<void> attach() async {
    _attached = true;
  }

  @override
  Future<void> detach() async {
    _attached = false;
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _attached = false;
    if (_listening) {
      _channel.setMethodCallHandler(null);
      _listening = false;
    }
    await _hints.close();
  }
}

/// Creates the adapter appropriate for the running platform. Only an Android
/// process with the native bridge can ever report an available vendor channel;
/// every other host gets the explicit unavailable adapter.
PushChannelAdapter createPushChannelAdapter({required bool androidNative}) =>
    androidNative
        ? AndroidPushChannelAdapter()
        : UnavailablePushChannelAdapter();

// ---------------------------------------------------------------------------
// Native durable state bridge (snapshot, binding, pending receipts/hints)
// ---------------------------------------------------------------------------

/// Pending facts the native side accumulated while Dart was stopped: neutral
/// hints stored by the native payload handler, `displayed` receipts posted by
/// the WorkManager compensation worker, and the worker's `needsSync` flag.
class PushNativePending {
  const PushNativePending({
    required this.receipts,
    required this.hints,
    required this.needsSync,
  });

  final List<PushReceiptFact> receipts;
  final List<PushIncomingHint> hints;
  final bool needsSync;

  static const PushNativePending empty = PushNativePending(
    receipts: [],
    hints: [],
    needsSync: false,
  );

  static PushNativePending parse(Object? raw) {
    if (raw is! Map) throw const FormatException('native push pending invalid');
    const allowed = {'receipts', 'hints', 'needsSync'};
    for (final key in raw.keys) {
      if (key is! String || !allowed.contains(key)) {
        throw const FormatException('native push pending invalid');
      }
    }
    final receiptsRaw = raw['receipts'];
    final hintsRaw = raw['hints'];
    final needsSync = raw['needsSync'];
    if (receiptsRaw is! List || hintsRaw is! List || needsSync is! bool) {
      throw const FormatException('native push pending invalid');
    }
    if (receiptsRaw.length > 256 || hintsRaw.length > 64) {
      throw const FormatException('native push pending invalid');
    }
    final receipts = <PushReceiptFact>[];
    for (final item in receiptsRaw) {
      receipts.add(PushReceiptFact.parse(item));
    }
    final hints = <PushIncomingHint>[];
    for (final item in hintsRaw) {
      if (item is! Map) throw const FormatException('native push hint invalid');
      const hintKeys = {'ref', 'hintReceivedAt'};
      for (final key in item.keys) {
        if (key is! String || !hintKeys.contains(key)) {
          throw const FormatException('native push hint invalid');
        }
      }
      final ref = item['ref'];
      final at = item['hintReceivedAt'];
      if (!NeutralPushPayload.isValidRef(ref) || at is! String) {
        throw const FormatException('native push hint invalid');
      }
      final parsed = DateTime.tryParse(at);
      if (parsed == null) throw const FormatException('native push hint invalid');
      hints.add(PushIncomingHint(ref: ref as String, receivedAt: parsed.toUtc()));
    }
    return PushNativePending(
      receipts: List<PushReceiptFact>.unmodifiable(receipts),
      hints: List<PushIncomingHint>.unmodifiable(hints),
      needsSync: needsSync,
    );
  }
}

/// Dart → Android `jingyu/push` bridge for durable push state.
///
/// Every method is best-effort: a missing platform implementation (tests, other
/// platforms, an older build) degrades to null/false and never throws into the
/// runtime. Snapshots contain only neutral metadata; payload validation happens
/// again natively.
class PushNativeBridge {
  PushNativeBridge({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel(pushChannelName);

  final MethodChannel _channel;

  /// Publishes the active binding (or null) and the current neutral snapshot
  /// atomically from the worker's point of view; returns true when the native
  /// side accepted it.
  Future<bool> publish({
    required Map<String, Object?>? binding,
    required Map<String, Object?> snapshot,
  }) async {
    try {
      final raw = await _channel.invokeMethod<Object?>('publish', {
        'binding': binding,
        'snapshot': snapshot,
      });
      return raw == null || raw == true;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// Clears binding, snapshot, pending hints/receipts, worker row state and the
  /// scheduled compensation work. Called on logout and account switch.
  Future<void> clear() async {
    try {
      await _channel.invokeMethod<void>('clear');
    } on MissingPluginException {
      // No native push bridge on this platform.
    } on PlatformException {
      // Clearing best-effort state is never an error the user must see.
    }
  }

  /// Consumes the native pending hints/receipts for [accountId] and the
  /// `needsSync` flag. Non-matching (old-account) entries are dropped natively.
  /// Returns null when the bridge is absent or the reply is malformed.
  Future<PushNativePending?> consumePending({required String accountId}) async {
    if (accountId.isEmpty) return null;
    try {
      final raw = await _channel.invokeMethod<Object?>('consumePending', {
        'accountId': accountId,
      });
      if (raw == null) return null;
      return PushNativePending.parse(raw);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    } on FormatException {
      return null;
    }
  }

  /// Feeds the raw neutral payload path the same way a native vendor service
  /// would; kept for the JVM/Device integration seam and diagnostics. Returns
  /// the stored pending hint identity or null when it was rejected/ignored.
  Future<PushIncomingHint?> reportNeutralPayload(
    Map<Object?, Object?> payload,
  ) async {
    try {
      final raw = await _channel.invokeMethod<Object?>(
        'onNeutralPayload',
        payload,
      );
      if (raw is! Map) return null;
      final ref = raw['ref'];
      final at = raw['hintReceivedAt'];
      if (!NeutralPushPayload.isValidRef(ref) || at is! String) return null;
      final parsed = DateTime.tryParse(at);
      if (parsed == null) return null;
      return PushIncomingHint(ref: ref as String, receivedAt: parsed.toUtc());
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }
}

// ---------------------------------------------------------------------------
// Neutral snapshot builder
// ---------------------------------------------------------------------------

/// Serialises the N1 notification rows the center currently holds into the
/// neutral worker snapshot. Only ids/metadata enter the snapshot: the model
/// deliberately has no title, body or preview field.
///
/// A row is emitted only when it is a conversation-target message row with a
/// valid message identity (`msg:<accountId>:<conversationId>:<seq>`), one of the
/// three product message channels and a positive seq. `expiresAtMs` bounds how
/// long the WorkManager worker may compensate a row after Dart stopped.
class PushSnapshotCodec {
  PushSnapshotCodec._();

  /// 24 hours: a notification row the live app decided to surface is worth
  /// compensating only within the same day; stale rows are expired and their
  /// native copy cancelled by the next worker pass.
  static const int ttlMs = 24 * 60 * 60 * 1000;

  static const int maxRows = 64;

  static Map<String, Object?> build({
    required String accountId,
    required int generation,
    required int nowMs,
    required Iterable<NotificationRow> rows,
  }) {
    final expiresAt = nowMs + ttlMs;
    final out = <Map<String, Object?>>[];
    for (final row in rows) {
      if (out.length >= maxRows) break;
      final intent = row.intent;
      final conversationId = intent.target.conversationId;
      final seq = intent.target.seq;
      if (intent.target.kind != NotificationTargetKind.conversation) continue;
      if (conversationId == null || conversationId.isEmpty || seq < 1) continue;
      if (intent.accountId != accountId) continue;
      if (!PushChannelWire.isValid(intent.channel.wire)) continue;
      final intentKey = intent.dedupeKey;
      if (intentKey != pushMessageIntentKey(accountId, conversationId, seq)) {
        continue;
      }
      if (intent.revision < 0) continue;
      final messageId = intent.target.messageId;
      // A business receipt reference needs a non-empty message id; a row
      // without one cannot be compensated with evidence, so it is not emitted.
      if (messageId.isEmpty) continue;
      out.add({
        'intentKey': intentKey,
        'revision': intent.revision,
        'channel': intent.channel.wire,
        'conversationId': conversationId,
        'messageId': messageId,
        'seq': seq,
        'unread': intent.unread.clamp(1, 9999),
        'accountId': accountId,
        'expiresAtMs': expiresAt,
      });
    }
    return {
      'accountId': accountId,
      'generation': generation < 0 ? 0 : generation,
      'publishedAtMs': nowMs,
      'rows': out,
    };
  }
}
