/// R3/T1 request-level immutable time and authorization evidence.
///
/// Every model-bound request captures one [RequestTimeSnapshot] from the
/// injected [Clock] before any context is assembled. The snapshot is an
/// immutable value: a retry of the same `(scope, requestId)` through
/// [RequestTimeClock] returns the original snapshot (same instant, same
/// evidence), never a re-read of the clock.
///
/// Honesty rules (T1 acceptance, T3 update):
/// * Local date/time is derived from an explicit offset when one was reported.
///   R3/T3: when only an IANA zone id is known, the pinned in-package tzdb
///   resolves that zone's offset/DST rules for the fixed instant, so the local
///   time becomes known without any reported offset. The evidence stays
///   [TimeZoneEvidence.ianaOnly] to record that the offset was *derived from
///   zone rules*, not reported. An explicit offset still wins for backwards
///   compatibility. An unknown IANA id or an instant outside the pinned
///   database coverage keeps the local time unknown; when neither zone nor
///   offset is known both are marked unknown. The host never falls back to its
///   own time zone.
/// * Missing history cutoff, message/delivery times or authorization version
///   stay `null` (rendered as 未知); no zero/default value is invented.
/// * IANA zone ids are validated structurally; invalid values are treated as
///   unknown rather than guessed or rewritten.
/// * The snapshot carries no location. Location is never derived from a zone.
library;

import 'dart:collection';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';

/// The five request paths T1 compares. The channel is presentation/routing
/// context and is deliberately *not* part of the snapshot digest, so the same
/// snapshot can be rendered for every channel with identical time/auth facts.
enum RequestChannel {
  direct('direct', '直聊'),
  group('group', '群聊'),
  voice('voice', '语音'),
  proactive('proactive', '主动'),
  agent('agent', 'Agent');

  const RequestChannel(this.wire, this.label);

  final String wire;
  final String label;
}

/// Which evidence the snapshot has for its local date/time. `fixedAtUtc` is
/// always authoritative; only the local projection depends on this evidence.
enum TimeZoneEvidence {
  /// Valid IANA zone plus an explicit offset for this instant (or UTC, whose
  /// offset is definitionally zero).
  explicitIana,

  /// No usable IANA zone, but an explicit offset was reported (legacy data).
  /// Local date/time is known; the IANA zone stays unknown.
  legacyOffsetOnly,

  /// Valid IANA zone id without a reported offset for this instant. R3/T3:
  /// the pinned tzdb derives the offset and local time from the zone's rules
  /// (coverage permitting); when the zone is unknown to the database the local
  /// time stays unknown. The zone itself is always preserved.
  ianaOnly,

  /// Neither an IANA zone nor an offset is known (legacy data). Local time is
  /// unknown; nothing is inferred from the host.
  unknown,
}

/// Explicit inputs captured into one snapshot. All optional evidence is
/// nullable so legacy/missing data stays visibly unknown.
final class RequestTimeInputs {
  const RequestTimeInputs({
    required this.scope,
    required this.requestId,
    this.ianaZone,
    this.utcOffsetMinutes,
    this.historyCutoffSeq,
    this.lastMessageAtUtc,
    this.lastDeliveredAtUtc,
    this.authorizationVersion,
    this.authorizationSource,
  });

  /// Conversation/request scope that owns the snapshot (e.g. direct
  /// conversation id).
  final String scope;
  final String requestId;

  /// Explicit IANA zone id supplied by the client/owner settings, if any.
  final String? ianaZone;

  /// Explicit UTC offset (minutes east of UTC) for this instant, if any.
  final int? utcOffsetMinutes;

  /// Exclusive upper bound: history includes messages with `seq < cutoff`.
  final int? historyCutoffSeq;

  /// Most recent message timestamp known at the cutoff, if any.
  final DateTime? lastMessageAtUtc;

  /// Most recent confirmed delivery timestamp known at capture, if any.
  final DateTime? lastDeliveredAtUtc;

  /// Live authorization version/grant revision for this request, if any.
  final int? authorizationVersion;

  /// Stable source name of [authorizationVersion] (e.g.
  /// `owner_ai_direct_grant`, `agent_policy`), if any.
  final String? authorizationSource;
}

/// Immutable request-time and authorization evidence. Construct through
/// [RequestTimeSnapshot.create] or [RequestTimeClock] so `snapshotId` always
/// matches the canonical content.
final class RequestTimeSnapshot {
  RequestTimeSnapshot._({
    required this.snapshotId,
    required this.scope,
    required this.requestId,
    required this.fixedAtMs,
    required this.ianaZone,
    required this.utcOffsetMinutes,
    required this.localDate,
    required this.localTime,
    required this.weekday,
    required this.timeZoneEvidence,
    required this.historyCutoffSeq,
    required this.lastMessageAtMs,
    required this.lastDeliveredAtMs,
    required this.authorizationVersion,
    required this.authorizationSource,
  });

  /// Captures [inputs] at an already-fixed UTC instant (e.g. a claim/run start
  /// time). The instant is truncated to whole milliseconds so the stored value
  /// round-trips through JSON and `fixedAtMs` exactly.
  factory RequestTimeSnapshot.create({
    required DateTime fixedAtUtc,
    required RequestTimeInputs inputs,
  }) {
    final scope = inputs.scope;
    final requestId = inputs.requestId;
    if (!_validToken(scope, maxLength: 256) ||
        !_validToken(requestId, maxLength: 256)) {
      throw ArgumentError('Invalid request time snapshot scope or request id');
    }
    final fixedAtMs = fixedAtUtc.toUtc().millisecondsSinceEpoch;
    final zone = _normalizeZone(inputs.ianaZone);
    final rawOffset = inputs.utcOffsetMinutes;
    final offset = rawOffset != null && rawOffset >= -720 && rawOffset <= 840
        ? rawOffset
        : null;
    final utcDerived = zone == 'UTC' ? 0 : null;
    final explicitOffset = offset ?? utcDerived;
    // R3/T3: an IANA-only snapshot resolves its offset from the pinned zone
    // rules at the fixed instant. Unknown ids and out-of-coverage instants
    // stay unresolved (null), never replaced by the host zone or a guess.
    final derivedOffset = explicitOffset == null && zone != null
        ? IanaTimeZone.tryParse(zone)?.offsetMinutesAt(
            DateTime.fromMillisecondsSinceEpoch(fixedAtMs, isUtc: true),
          )
        : null;
    final effectiveOffset = explicitOffset ?? derivedOffset;
    final TimeZoneEvidence evidence;
    if (explicitOffset != null) {
      evidence = zone != null
          ? TimeZoneEvidence.explicitIana
          : TimeZoneEvidence.legacyOffsetOnly;
    } else if (zone != null) {
      evidence = TimeZoneEvidence.ianaOnly;
    } else {
      evidence = TimeZoneEvidence.unknown;
    }
    final local = effectiveOffset == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(
            fixedAtMs + effectiveOffset * 60000,
            isUtc: true,
          );
    final localDate = local == null
        ? null
        : '${local.year.toString().padLeft(4, '0')}-'
              '${local.month.toString().padLeft(2, '0')}-'
              '${local.day.toString().padLeft(2, '0')}';
    final localTime = local == null
        ? null
        : '${local.hour.toString().padLeft(2, '0')}:'
              '${local.minute.toString().padLeft(2, '0')}';
    final weekday = local == null
        ? null
        : DateTime.utc(local.year, local.month, local.day).weekday;
    final cutoff = inputs.historyCutoffSeq;
    final normalizedCutoff = cutoff != null && cutoff >= 0 ? cutoff : null;
    final lastMessageAtUtc = inputs.lastMessageAtUtc?.toUtc();
    final lastDeliveredAtUtc = inputs.lastDeliveredAtUtc?.toUtc();
    final authVersion = inputs.authorizationVersion;
    final normalizedAuth = authVersion != null && authVersion >= 0
        ? authVersion
        : null;
    final rawSource = inputs.authorizationSource?.trim();
    final source = rawSource != null &&
            rawSource.isNotEmpty &&
            _wellFormed(rawSource) &&
            !_control.hasMatch(rawSource)
        ? rawSource
        : null;

    final normalizedSource = normalizedAuth == null ? null : source;
    final canonical = <String, Object?>{
      'v': 1,
      'scope': scope,
      'requestId': requestId,
      'fixedAtMs': fixedAtMs,
      'ianaZone': zone,
      'utcOffsetMinutes': effectiveOffset,
      'historyCutoffSeq': normalizedCutoff,
      'lastMessageAtMs': lastMessageAtUtc?.millisecondsSinceEpoch,
      'lastDeliveredAtMs': lastDeliveredAtUtc?.millisecondsSinceEpoch,
      'authorizationVersion': normalizedAuth,
      'authorizationSource': normalizedSource,
    };
    final digest = sha256
        .convert(utf8.encode(jsonEncode(canonical)))
        .toString();
    return RequestTimeSnapshot._(
      snapshotId: 'rt_${digest.substring(0, 32)}',
      scope: scope,
      requestId: requestId,
      fixedAtMs: fixedAtMs,
      ianaZone: zone,
      utcOffsetMinutes: effectiveOffset,
      localDate: localDate,
      localTime: localTime,
      weekday: weekday,
      timeZoneEvidence: evidence,
      historyCutoffSeq: normalizedCutoff,
      lastMessageAtMs: lastMessageAtUtc?.millisecondsSinceEpoch,
      lastDeliveredAtMs: lastDeliveredAtUtc?.millisecondsSinceEpoch,
      authorizationVersion: normalizedAuth,
      authorizationSource: normalizedSource,
    );
  }

  /// Restores a snapshot from [toJson] and verifies `snapshotId` against the
  /// canonical content. Throws [FormatException] on tampered/invalid JSON.
  factory RequestTimeSnapshot.fromJson(Map<String, Object?> json) {
    final fixedAtMs = json['fixedAtMs'];
    if (json['v'] != 1 || fixedAtMs is! int) {
      throw const FormatException('Invalid request time snapshot');
    }
    final offset = json['utcOffsetMinutes'];
    final cutoff = json['historyCutoffSeq'];
    final lastMessage = json['lastMessageAtMs'];
    final lastDelivered = json['lastDeliveredAtMs'];
    final authVersion = json['authorizationVersion'];
    // An IANA-only snapshot stores the *derived* offset, not a reported one.
    // Feeding it back as an explicit input would rewrite the evidence to
    // `explicitIana`, so the resolver derives it again from the zone rules.
    final derivedFromZone = json['timeZoneEvidence'] == 'ianaOnly';
    final restored = RequestTimeSnapshot.create(
      fixedAtUtc: DateTime.fromMillisecondsSinceEpoch(fixedAtMs, isUtc: true),
      inputs: RequestTimeInputs(
        scope: json['scope'] as String? ?? '',
        requestId: json['requestId'] as String? ?? '',
        ianaZone: json['ianaZone'] as String?,
        utcOffsetMinutes: offset is int && !derivedFromZone ? offset : null,
        historyCutoffSeq: cutoff is int ? cutoff : null,
        lastMessageAtUtc: lastMessage is int
            ? DateTime.fromMillisecondsSinceEpoch(lastMessage, isUtc: true)
            : null,
        lastDeliveredAtUtc: lastDelivered is int
            ? DateTime.fromMillisecondsSinceEpoch(lastDelivered, isUtc: true)
            : null,
        authorizationVersion: authVersion is int ? authVersion : null,
        authorizationSource: json['authorizationSource'] as String?,
      ),
    );
    if (restored.snapshotId != json['snapshotId']) {
      throw const FormatException('Request time snapshot digest mismatch');
    }
    return restored;
  }

  /// Stable content digest (`rt_` + 32 hex chars) over the canonical fields.
  final String snapshotId;
  final String scope;
  final String requestId;

  /// Fixed UTC instant in milliseconds since epoch; never re-read from a clock.
  final int fixedAtMs;

  /// Valid IANA zone id, or null when unknown.
  final String? ianaZone;

  /// Effective explicit offset at [fixedAtMs], or null when unknown.
  final int? utcOffsetMinutes;

  /// `yyyy-MM-dd` in the user's local zone, or null when local time is unknown.
  final String? localDate;

  /// `HH:mm` in the user's local zone, or null when local time is unknown.
  final String? localTime;

  /// 1 (Monday) .. 7 (Sunday) of [localDate], or null when local time is
  /// unknown.
  final int? weekday;

  final TimeZoneEvidence timeZoneEvidence;

  /// Exclusive history cutoff sequence (`seq < cutoff`); null when unknown.
  final int? historyCutoffSeq;

  /// Most recent message time (UTC ms), or null when unknown.
  final int? lastMessageAtMs;

  /// Most recent confirmed delivery time (UTC ms), or null when unknown.
  final int? lastDeliveredAtMs;

  /// Authorization version/grant revision captured for this request, or null
  /// when legacy/unknown. Never defaulted to zero.
  final int? authorizationVersion;

  /// Source of [authorizationVersion], or null when unknown/not applicable.
  final String? authorizationSource;

  DateTime get fixedAtUtc =>
      DateTime.fromMillisecondsSinceEpoch(fixedAtMs, isUtc: true);
  DateTime? get lastMessageAtUtc => lastMessageAtMs == null
      ? null
      : DateTime.fromMillisecondsSinceEpoch(lastMessageAtMs!, isUtc: true);
  DateTime? get lastDeliveredAtUtc => lastDeliveredAtMs == null
      ? null
      : DateTime.fromMillisecondsSinceEpoch(lastDeliveredAtMs!, isUtc: true);

  /// B1 `ScheduledDelivery.snapshotForRequest` receipt shape.
  SnapshotReceipt get receipt =>
      SnapshotReceipt(fixedAtMs: fixedAtMs, snapshotId: snapshotId);

  String? get weekdayLabel => weekday == null
      ? null
      : const ['周一', '周二', '周三', '周四', '周五', '周六', '周日'][weekday! -
            1];

  Map<String, Object?> toJson() => <String, Object?>{
    'v': 1,
    'snapshotId': snapshotId,
    'scope': scope,
    'requestId': requestId,
    'fixedAtMs': fixedAtMs,
    'ianaZone': ianaZone,
    'utcOffsetMinutes': utcOffsetMinutes,
    'localDate': localDate,
    'localTime': localTime,
    'timeZoneEvidence': timeZoneEvidence.name,
    'historyCutoffSeq': historyCutoffSeq,
    'lastMessageAtMs': lastMessageAtMs,
    'lastDeliveredAtMs': lastDeliveredAtMs,
    'authorizationVersion': authorizationVersion,
    'authorizationSource': authorizationSource,
  };
}

/// Owns the request-level snapshot lifecycle. [capture] fixes the clock once
/// per `(scope, requestId)`; repeated calls for the same request return the
/// first snapshot unchanged (retries never drift). Retention is bounded so a
/// long-running host cannot grow without limit; eviction only forgets old
/// receipts, it never rewrites an existing snapshot value held by a caller.
final class RequestTimeClock {
  RequestTimeClock({required Clock clock, this.maxRetained = 512})
    : _clock = clock,
      assert(maxRetained > 0);

  final Clock _clock;
  final int maxRetained;
  final LinkedHashMap<String, RequestTimeSnapshot> _retained =
      LinkedHashMap<String, RequestTimeSnapshot>();

  int get retainedCount => _retained.length;

  /// Captures the snapshot at the injected clock's current instant.
  RequestTimeSnapshot capture(RequestTimeInputs inputs) =>
      captureAt(_clock.now().toUtc(), inputs);

  /// Captures (or returns the already-fixed) snapshot for [inputs] at an
  /// explicit instant, e.g. a claimed/observed slot or an agent run start.
  RequestTimeSnapshot captureAt(DateTime fixedAtUtc, RequestTimeInputs inputs) {
    final key = '${inputs.scope}\u0000${inputs.requestId}';
    final existing = _retained[key];
    if (existing != null) return existing;
    final snapshot = RequestTimeSnapshot.create(
      fixedAtUtc: fixedAtUtc,
      inputs: inputs,
    );
    _retained[key] = snapshot;
    if (_retained.length > maxRetained) {
      _retained.remove(_retained.keys.first);
    }
    return snapshot;
  }

  /// Looks up an already-captured snapshot; never captures.
  RequestTimeSnapshot? lookup(String scope, String requestId) =>
      _retained['$scope\u0000$requestId'];

  /// B1 `ScheduledDelivery.snapshotForRequest`-shaped, idempotent per
  /// `(scope, requestId)`. If no snapshot was captured for the request yet, a
  /// minimal UTC-only snapshot is fixed with all other evidence marked unknown.
  /// T2's `ScheduledDelivery` implementation can delegate its receipt to this
  /// method; T1 does not implement the T2 slot/lease methods.
  Future<SnapshotReceipt> snapshotForRequest(
    String scope,
    String requestId,
  ) async => capture(
    RequestTimeInputs(scope: scope, requestId: requestId),
  ).receipt;
}

final RegExp _control = RegExp(r'[\x00-\x1f\x7f]');
final RegExp _ianaPattern = RegExp(
  r'^[A-Za-z][A-Za-z0-9_+\-]*(?:/[A-Za-z0-9_+\-]+)+$',
);

String? _normalizeZone(String? value) {
  if (value == null) return null;
  if (value.trim() != value || value.isEmpty || value.length > 64) {
    return null;
  }
  if (value == 'UTC') return 'UTC';
  if (!_ianaPattern.hasMatch(value)) return null;
  return value;
}

bool _validToken(String value, {required int maxLength}) =>
    value.isNotEmpty &&
    value.length <= maxLength &&
    value.trim() == value &&
    !_control.hasMatch(value) &&
    _wellFormed(value);

bool _wellFormed(String text) {
  for (var i = 0; i < text.length; i++) {
    final unit = text.codeUnitAt(i);
    if (unit >= 0xd800 && unit <= 0xdbff) {
      if (++i >= text.length) return false;
      final low = text.codeUnitAt(i);
      if (low < 0xdc00 || low > 0xdfff) return false;
    } else if (unit >= 0xdc00 && unit <= 0xdfff) {
      return false;
    }
  }
  return true;
}
