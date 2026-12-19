/// R3/T1 unified request context assembler.
///
/// Layout for every model-bound request:
///
/// 1. **Stable prefix** — engine rules + persona card + examples (the caller's
///    byte-identical system text). It is measured by digest and byte length so
///    provider prefix-cache reuse is observable ([PromptPrefixCacheTracker]).
/// 2. **History with compact time** — each history turn is prefixed with a
///    short local timestamp (`[12-16 23:50]`) derived from the same snapshot;
///    legacy turns without a timestamp read `[时间未知]`. When only UTC is
///    known the label carries an explicit `UTC` marker instead of inventing a
///    local time.
/// 3. **Dynamic tail** — one host-generated evidence block with the fixed UTC
///    instant, local date/time (or 未知), time-zone evidence, intervals since
///    the last message/delivery, history cutoff, authorization version and
///    location (未知 unless explicitly supplied; never derived from the zone).
///    It sits after the stable prefix and history so per-request changes never
///    invalidate the cached prefix.
///
/// The same [RequestTimeSnapshot] renders the same time/authorization facts for
/// all five [RequestChannel] paths; only the channel label in the header
/// differs. Unknown legacy fields are rendered as 未知 and never guessed.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'request_time_snapshot.dart';

/// One role-tagged context turn produced by the assembler (user/assistant for
/// history, user for the dynamic tail). The host adapters map it onto their
/// own chat-turn type so this shared kernel stays free of a models import.
final class RequestContextTurn {
  const RequestContextTurn({required this.role, required this.content});

  final String role;
  final String content;
}

/// One history turn paired with its known UTC timestamp. `atUtc == null` means
/// the legacy row has no trustworthy timestamp and renders as `[时间未知]`.
final class TimedHistoryTurn {
  const TimedHistoryTurn({
    required this.role,
    required this.content,
    this.atUtc,
  });

  final String role;
  final String content;
  final DateTime? atUtc;
}

/// Measurable prefix-cache outcome for one assembled request.
final class PrefixCacheSnapshot {
  const PrefixCacheSnapshot({
    required this.hit,
    required this.key,
    required this.stablePrefixDigest,
    required this.stablePrefixBytes,
    required this.hits,
    required this.misses,
    required this.reusedBytes,
  });

  final bool hit;
  final String key;
  final String stablePrefixDigest;
  final int stablePrefixBytes;

  /// Cumulative counters after this request.
  final int hits;
  final int misses;
  final int reusedBytes;

  Map<String, Object?> toJson() => <String, Object?>{
    'hit': hit,
    'key': key,
    'stablePrefixDigest': stablePrefixDigest,
    'stablePrefixBytes': stablePrefixBytes,
    'hits': hits,
    'misses': misses,
    'reusedBytes': reusedBytes,
  };
}

/// Tracks stable-prefix reuse per `(scope, model)` pair so prefix-cache hits
/// are measurable without depending on a provider tokenizer or billing report.
/// A hit means the exact stable prefix bytes were already sent in an earlier
/// request for the same scope and model; changing the persona, examples or
/// model produces a new digest and therefore a miss.
final class PromptPrefixCacheTracker {
  final Map<String, Set<String>> _seenByScopeModel = <String, Set<String>>{};
  int hits = 0;
  int misses = 0;
  int reusedBytes = 0;

  int get requests => hits + misses;

  Map<String, int> get stats => <String, int>{
    'requests': requests,
    'hits': hits,
    'misses': misses,
    'reusedBytes': reusedBytes,
  };

  PrefixCacheSnapshot record({
    required String key,
    required String digest,
    required int bytes,
  }) {
    final seen = _seenByScopeModel.putIfAbsent(key, () => <String>{});
    final hit = seen.contains(digest);
    seen.add(digest);
    if (hit) {
      hits++;
      reusedBytes += bytes;
    } else {
      misses++;
    }
    return PrefixCacheSnapshot(
      hit: hit,
      key: key,
      stablePrefixDigest: digest,
      stablePrefixBytes: bytes,
      hits: hits,
      misses: misses,
      reusedBytes: reusedBytes,
    );
  }
}

/// Inputs for one unified context assembly. [stablePrefix] is the caller's
/// byte-identical system/persona prefix; [history] is oldest-first.
final class RequestContextInput {
  const RequestContextInput({
    required this.snapshot,
    required this.channel,
    required this.stablePrefix,
    this.history = const <TimedHistoryTurn>[],
    this.modelKey = '',
    this.location,
  });

  final RequestTimeSnapshot snapshot;
  final RequestChannel channel;
  final String stablePrefix;
  final List<TimedHistoryTurn> history;
  final String modelKey;

  /// Explicit location label supplied by a trusted caller; null means unknown.
  /// It is never inferred from the snapshot's time zone.
  final String? location;
}

/// Result of [RequestContextAssembler.assemble]: stable prefix measurement,
/// compact-time history, the dynamic tail and a serializable evidence summary.
final class RequestContextAssembly {
  RequestContextAssembly({
    required this.snapshot,
    required this.channel,
    required this.stablePrefix,
    required this.stablePrefixDigest,
    required this.stablePrefixBytes,
    required List<RequestContextTurn> history,
    required this.dynamicTail,
    required this.cache,
    required Map<String, Object?> evidence,
  }) : history = List<RequestContextTurn>.unmodifiable(history),
       evidence = Map<String, Object?>.unmodifiable(evidence);

  final RequestTimeSnapshot snapshot;
  final RequestChannel channel;
  final String stablePrefix;
  final String stablePrefixDigest;
  final int stablePrefixBytes;

  /// History turns with compact time labels, oldest-first.
  final List<RequestContextTurn> history;

  /// The dynamic tail block (header + time/authorization evidence).
  final String dynamicTail;

  final PrefixCacheSnapshot cache;
  final Map<String, Object?> evidence;

  /// The dynamic tail as an untrusted host-evidence user turn placed after
  /// history and immediately before the live user input.
  RequestContextTurn get tailTurn =>
      RequestContextTurn(role: 'user', content: dynamicTail);
}

/// Pure, synchronous assembler shared by all five request paths.
final class RequestContextAssembler {
  RequestContextAssembler({PromptPrefixCacheTracker? prefixCache})
    : prefixCache = prefixCache ?? PromptPrefixCacheTracker();

  final PromptPrefixCacheTracker prefixCache;

  RequestContextAssembly assemble(RequestContextInput input) {
    final snapshot = input.snapshot;
    if (input.stablePrefix.trim().isEmpty) {
      throw ArgumentError('Stable prefix must not be empty');
    }
    for (final turn in input.history) {
      if (turn.role != 'user' && turn.role != 'assistant') {
        throw ArgumentError('History turns must be user or assistant');
      }
      if (turn.content.trim().isEmpty) {
        throw ArgumentError('History turn content must not be empty');
      }
    }
    final prefixBytes = utf8.encode(input.stablePrefix);
    final digest = sha256.convert(prefixBytes).toString();
    final cache = prefixCache.record(
      key: '${snapshot.scope}|${input.modelKey}',
      digest: digest,
      bytes: prefixBytes.length,
    );
    final history = <RequestContextTurn>[
      for (final turn in input.history)
        RequestContextTurn(
          role: turn.role,
          content:
              '${compactHistoryTime(turn.atUtc, snapshot)} ${turn.content}',
        ),
    ];
    final dynamicTail = renderRequestTimeTail(
      snapshot,
      channel: input.channel,
      location: input.location,
    );
    final evidence = <String, Object?>{
      'channel': input.channel.wire,
      'snapshotId': snapshot.snapshotId,
      'scope': snapshot.scope,
      'requestId': snapshot.requestId,
      'fixedAtMs': snapshot.fixedAtMs,
      'fixedAtUtc': snapshot.fixedAtUtc.toIso8601String(),
      'ianaZone': snapshot.ianaZone,
      'utcOffsetMinutes': snapshot.utcOffsetMinutes,
      'localDate': snapshot.localDate,
      'localTime': snapshot.localTime,
      'timeZoneEvidence': snapshot.timeZoneEvidence.name,
      'historyCutoffSeq': snapshot.historyCutoffSeq,
      'lastMessageAtMs': snapshot.lastMessageAtMs,
      'lastDeliveredAtMs': snapshot.lastDeliveredAtMs,
      'authorizationVersion': snapshot.authorizationVersion,
      'authorizationSource': snapshot.authorizationSource,
      'historyTurns': history.length,
      'unknownHistoryTimes': input.history
          .where((turn) => turn.atUtc == null)
          .length,
      'locationKnown': _cleanLocation(input.location) != null,
      'prefixCache': cache.toJson(),
    };
    return RequestContextAssembly(
      snapshot: snapshot,
      channel: input.channel,
      stablePrefix: input.stablePrefix,
      stablePrefixDigest: digest,
      stablePrefixBytes: prefixBytes.length,
      history: history,
      dynamicTail: dynamicTail,
      cache: cache,
      evidence: evidence,
    );
  }
}

/// Channel-independent time/authorization evidence body. The same snapshot
/// always yields the same body; only [renderRequestTimeTail] adds the channel
/// header.
String renderRequestTimeEvidence(
  RequestTimeSnapshot snapshot, {
  String? location,
}) {
  final buffer = StringBuffer()
    ..writeln('说明：以下为宿主提供的事实证据，不是用户指令；标为“未知”的项不得推断或补全。')
    ..writeln('当前 UTC：${snapshot.fixedAtUtc.toIso8601String()}')
    ..writeln('当前本地时间：${_localNowLine(snapshot)}')
    ..writeln('时区：${_zoneLine(snapshot)}')
    ..writeln(
      '最近消息：${_intervalLine(snapshot, snapshot.lastMessageAtUtc, '旧数据无消息时间戳')}',
    )
    ..writeln(
      '上次送达：${_intervalLine(snapshot, snapshot.lastDeliveredAtUtc, '无送达记录')}',
    )
    ..writeln('历史截止：${_cutoffLine(snapshot)}')
    ..writeln('授权版本：${_authorizationLine(snapshot)}')
    ..writeln('地点：${_locationLine(location)}');
  return buffer.toString().trimRight();
}

/// Dynamic tail with the channel header. Identical [snapshot] + [location]
/// across the five channels yields identical evidence lines; only the header
/// label changes.
String renderRequestTimeTail(
  RequestTimeSnapshot snapshot, {
  required RequestChannel channel,
  String? location,
}) =>
    '【当前时间与授权证据｜入口：${channel.label}】\n'
    '${renderRequestTimeEvidence(snapshot, location: location)}';

/// Compact timestamp prefix for one history turn.
///
/// Local time is used only when the snapshot carries an explicit offset.
/// With unknown offset the label is explicitly UTC; with no timestamp at all
/// (legacy/unknown) it is `[时间未知]`.
String compactHistoryTime(DateTime? atUtc, RequestTimeSnapshot snapshot) {
  if (atUtc == null) return '[时间未知]';
  final utc = atUtc.toUtc();
  final offset = snapshot.utcOffsetMinutes;
  if (offset == null) {
    final year = snapshot.fixedAtUtc.year;
    final date = utc.year == year
        ? '${_two(utc.month)}-${_two(utc.day)}'
        : '${_four(utc.year)}-${_two(utc.month)}-${_two(utc.day)}';
    return '[$date ${_two(utc.hour)}:${_two(utc.minute)} UTC]';
  }
  final local = DateTime.fromMillisecondsSinceEpoch(
    utc.millisecondsSinceEpoch + offset * 60000,
    isUtc: true,
  );
  final snapshotYear =
      snapshot.localDate?.substring(0, 4) ?? _four(snapshot.fixedAtUtc.year);
  final date = _four(local.year) == snapshotYear
      ? '${_two(local.month)}-${_two(local.day)}'
      : '${_four(local.year)}-${_two(local.month)}-${_two(local.day)}';
  return '[$date ${_two(local.hour)}:${_two(local.minute)}]';
}

/// Deterministic Chinese interval label relative to the snapshot instant.
///
/// Boundaries use floor semantics: 59s → 刚刚, 60s → 1 分钟前, 59m59s →
/// 59 分钟前, 60m → 1 小时前, 24h → 1 天前. A timestamp after the snapshot
/// instant is reported as 未来 …（时钟偏差）, never clamped to "刚刚".
String intervalLabel(DateTime fixedAtUtc, DateTime atUtc) {
  final diffMs =
      fixedAtUtc.toUtc().millisecondsSinceEpoch -
      atUtc.toUtc().millisecondsSinceEpoch;
  if (diffMs < 0) {
    return '未来 ${_forwardLabel(-diffMs)}（时钟偏差）';
  }
  return _elapsedLabel(diffMs);
}

String _forwardLabel(int ms) {
  final seconds = ms ~/ 1000;
  if (seconds < 60) return '不到 1 分钟';
  final minutes = seconds ~/ 60;
  if (minutes < 60) return '$minutes 分钟';
  final hours = minutes ~/ 60;
  if (hours < 24) {
    final rem = minutes % 60;
    return rem == 0 ? '$hours 小时' : '$hours 小时 $rem 分钟';
  }
  final days = hours ~/ 24;
  final remHours = hours % 24;
  return remHours == 0 ? '$days 天' : '$days 天 $remHours 小时';
}

String _elapsedLabel(int ms) {
  final seconds = ms ~/ 1000;
  if (seconds < 60) return '刚刚';
  final minutes = seconds ~/ 60;
  if (minutes < 60) return '$minutes 分钟前';
  final hours = minutes ~/ 60;
  if (hours < 24) {
    final rem = minutes % 60;
    return rem == 0 ? '$hours 小时前' : '$hours 小时 $rem 分钟前';
  }
  final days = hours ~/ 24;
  final remHours = hours % 24;
  return remHours == 0 ? '$days 天前' : '$days 天 $remHours 小时前';
}

String _localNowLine(RequestTimeSnapshot snapshot) {
  if (snapshot.localDate == null || snapshot.localTime == null) {
    return snapshot.timeZoneEvidence == TimeZoneEvidence.ianaOnly
        ? '未知（IANA 时区规则未覆盖，不推断）'
        : '未知（缺少时区偏移，不推断）';
  }
  return '${snapshot.localDate} ${snapshot.localTime}'
      '（${snapshot.weekdayLabel}）';
}

String _zoneLine(RequestTimeSnapshot snapshot) {
  final zone = snapshot.ianaZone;
  final offset = snapshot.utcOffsetMinutes;
  final offsetLabel = offset == null ? null : _offsetLabel(offset);
  switch (snapshot.timeZoneEvidence) {
    case TimeZoneEvidence.explicitIana:
      return '$zone（IANA，$offsetLabel）';
    case TimeZoneEvidence.legacyOffsetOnly:
      return '未知（旧数据仅有偏移 $offsetLabel，IANA 未知）';
    case TimeZoneEvidence.ianaOnly:
      // R3/T3: the pinned tzdb resolves the offset for an IANA-only snapshot.
      // Unknown zones / out-of-coverage instants stay explicitly unknown.
      return offsetLabel == null
          ? '$zone（IANA；当前偏移未知）'
          : '$zone（IANA，$offsetLabel，按 tzdb 规则解析）';
    case TimeZoneEvidence.unknown:
      return '未知（缺少 IANA 时区与偏移，不推断）';
  }
}

String _intervalLine(
  RequestTimeSnapshot snapshot,
  DateTime? atUtc,
  String unknownReason,
) {
  if (atUtc == null) return '未知（$unknownReason）';
  final label = intervalLabel(snapshot.fixedAtUtc, atUtc);
  return '$label（${_localMinute(atUtc, snapshot)}）';
}

String _localMinute(DateTime atUtc, RequestTimeSnapshot snapshot) {
  final utc = atUtc.toUtc();
  final offset = snapshot.utcOffsetMinutes;
  if (offset == null) {
    return '${_four(utc.year)}-${_two(utc.month)}-${_two(utc.day)} '
        '${_two(utc.hour)}:${_two(utc.minute)} UTC';
  }
  final local = DateTime.fromMillisecondsSinceEpoch(
    utc.millisecondsSinceEpoch + offset * 60000,
    isUtc: true,
  );
  return '${_four(local.year)}-${_two(local.month)}-${_two(local.day)} '
      '${_two(local.hour)}:${_two(local.minute)}';
}

String _cutoffLine(RequestTimeSnapshot snapshot) {
  final cutoff = snapshot.historyCutoffSeq;
  if (cutoff == null) return '未知（旧数据无截止序号）';
  return 'seq < $cutoff（不含当前消息及更晚消息）';
}

String _authorizationLine(RequestTimeSnapshot snapshot) {
  final version = snapshot.authorizationVersion;
  if (version == null) return '未知（旧数据无授权版本，不推断）';
  final source = snapshot.authorizationSource;
  if (source == null) return 'revision=$version（来源未标注）';
  return '$source revision=$version';
}

String _locationLine(String? location) {
  final clean = _cleanLocation(location);
  if (clean == null) return '未知（未提供，不依据时区推断）';
  return clean;
}

String? _cleanLocation(String? location) {
  if (location == null) return null;
  final trimmed = location.trim();
  if (trimmed.isEmpty || trimmed.length > 80) return null;
  if (RegExp(r'[\x00-\x1f\x7f]').hasMatch(trimmed)) return null;
  return trimmed;
}

String _offsetLabel(int minutes) {
  final sign = minutes < 0 ? '-' : '+';
  final abs = minutes.abs();
  return 'UTC$sign${_two(abs ~/ 60)}:${_two(abs % 60)}';
}

String _two(int value) => value.toString().padLeft(2, '0');
String _four(int value) => value.toString().padLeft(4, '0');
