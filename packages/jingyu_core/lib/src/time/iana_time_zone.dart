/// R3/T3 self-contained IANA time zone rules (pinned tzdb, pure Dart).
///
/// The data is checked in as compact Dart constants ([ianaTzPackedData]) so a
/// host running in a pure Dart isolate *and* the Android Flutter embedding
/// resolve zones identically without `dart:io`, asset manifests, network
/// access or the host's own time zone. Nothing here ever falls back to the
/// device/host zone: an unknown id or an instant outside the covered window
/// resolves to `null` (unknown) instead of a guessed local time.
///
/// DST rules (the R3/T3 acceptance contract):
/// * **Gap** (a local wall time that never happens, e.g. New York
///   2026-03-08 02:30): the point moves to the first legal local time after
///   the gap — 03:00 EDT, i.e. the transition instant. The original local day
///   and plan minute stay the logical slot identity.
/// * **Fold** (a local wall time that happens twice, e.g. New York
///   2026-11-01 01:30): the *first* occurrence wins (05:30 UTC, EDT); the
///   second occurrence is reported but never selected, so one logical slot
///   produces at most one message.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'iana_tz_data.dart';

/// Whether a requested local wall time exists once, never, or twice.
enum LocalTimeKind { unique, gap, fold }

/// The result of mapping one requested local wall time onto the UTC timeline.
final class LocalTimeResolution {
  const LocalTimeResolution({
    required this.kind,
    required this.instant,
    required this.resolvedWall,
    required this.offsetMinutes,
    this.secondInstant,
    this.secondOffsetMinutes,
  });

  final LocalTimeKind kind;

  /// The selected UTC instant: the gap end for [LocalTimeKind.gap], the first
  /// occurrence for [LocalTimeKind.fold], the only instant otherwise.
  final DateTime instant;

  /// Local wall time at [instant]. Equals the requested wall time except in a
  /// gap, where it is the first legal local time after the gap.
  final DateTime resolvedWall;

  /// UTC offset (minutes east) in effect at [instant].
  final int offsetMinutes;

  /// The later instant of a repeated wall time; null unless [kind] is fold.
  final DateTime? secondInstant;

  /// Offset at [secondInstant]; null unless [kind] is fold.
  final int? secondOffsetMinutes;
}

/// One zone's offset timeline, decoded lazily from the packed constants.
final class IanaTimeZone {
  const IanaTimeZone._(this.id, this._initialOffset, this._at, this._offsets);

  /// Canonical or alias zone id as stored in the pinned database.
  final String id;

  final int _initialOffset;
  final Int32List _at;
  final Int32List _offsets;

  static const int _startMs = 0;
  static final int _endMs = DateTime.utc(ianaTzDataEndYear).millisecondsSinceEpoch;

  /// First covered instant: 1970-01-01T00:00:00Z.
  static final DateTime coveredFrom =
      DateTime.fromMillisecondsSinceEpoch(_startMs, isUtc: true);

  /// Exclusive upper bound of the covered window: 2038-01-01T00:00:00Z.
  static final DateTime coveredUntil =
      DateTime.fromMillisecondsSinceEpoch(_endMs, isUtc: true);

  static Map<String, IanaTimeZone>? _zones;

  /// Pinned IANA database version (for example `2026e`).
  static const String dataVersion = ianaTzDataVersion;

  /// Every zone id known to the pinned database, sorted.
  static List<String> get ids => List.unmodifiable(ianaTzZoneNames);

  /// True when [id] is present in the pinned database (or is `UTC`).
  static bool isKnown(String id) {
    if (id == 'UTC') return true;
    return _indexOf(id) >= 0;
  }

  /// Looks up [id]; null when the id is not in the pinned database.
  static IanaTimeZone? tryParse(String id) {
    if (id == 'UTC') return _utc;
    final index = _indexOf(id);
    if (index < 0) return null;
    final zones = _decoded();
    return zones[ianaTzZoneNames[index]];
  }

  static final IanaTimeZone _utc = IanaTimeZone._(
    'UTC',
    0,
    Int32List(0),
    Int32List(0),
  );

  static int _indexOf(String id) {
    var low = 0;
    var high = ianaTzZoneNames.length - 1;
    while (low <= high) {
      final mid = (low + high) >> 1;
      final cmp = ianaTzZoneNames[mid].compareTo(id);
      if (cmp == 0) return mid;
      if (cmp < 0) {
        low = mid + 1;
      } else {
        high = mid - 1;
      }
    }
    return -1;
  }

  static Map<String, IanaTimeZone> _decoded() {
    final cached = _zones;
    if (cached != null) return cached;
    final bytes = base64.decode(ianaTzPackedData);
    var cursor = 0;

    int readVarInt() {
      var shift = 0;
      var value = 0;
      while (true) {
        final byte = bytes[cursor++];
        value |= (byte & 0x7f) << shift;
        if (byte & 0x80 == 0) return value;
        shift += 7;
      }
    }

    int readZigZag() {
      final raw = readVarInt();
      return (raw >> 1) ^ -(raw & 1);
    }

    final zones = <String, IanaTimeZone>{};
    for (final name in ianaTzZoneNames) {
      final initial = readZigZag();
      final count = readVarInt();
      final at = Int32List(count);
      final offsets = Int32List(count);
      var previous = 0;
      for (var i = 0; i < count; i++) {
        previous += readVarInt();
        at[i] = previous;
        offsets[i] = readZigZag();
      }
      zones[name] = IanaTimeZone._(name, initial, at, offsets);
    }
    _zones = zones;
    return zones;
  }

  bool _covers(DateTime instant) {
    final ms = instant.toUtc().millisecondsSinceEpoch;
    return ms >= _startMs && ms < _endMs;
  }

  /// Offset (seconds east of UTC) at [instant]; null outside the window.
  int? offsetSecondsAt(DateTime instant) {
    if (!_covers(instant)) return null;
    final seconds = instant.toUtc().millisecondsSinceEpoch ~/ 1000;
    var low = 0;
    var high = _at.length - 1;
    var index = -1;
    while (low <= high) {
      final mid = (low + high) >> 1;
      if (_at[mid] <= seconds) {
        index = mid;
        low = mid + 1;
      } else {
        high = mid - 1;
      }
    }
    return index < 0 ? _initialOffset : _offsets[index];
  }

  /// Offset (minutes east of UTC) at [instant]; null outside the window.
  int? offsetMinutesAt(DateTime instant) {
    final seconds = offsetSecondsAt(instant);
    if (seconds == null) return null;
    return seconds ~/ 60;
  }

  /// UTC instant → local wall clock (a UTC-flagged [DateTime] carrying only
  /// local components). Null outside the covered window.
  DateTime? localWall(DateTime instant) {
    final offset = offsetSecondsAt(instant);
    if (offset == null) return null;
    return DateTime.fromMillisecondsSinceEpoch(
      instant.toUtc().millisecondsSinceEpoch + offset * 1000,
      isUtc: true,
    );
  }

  /// Maps a requested local wall time onto the UTC timeline using the gap and
  /// fold rules documented on this library. Null outside the covered window.
  LocalTimeResolution? resolveLocal(DateTime wall) {
    final wallMs = DateTime.utc(
      wall.year,
      wall.month,
      wall.day,
      wall.hour,
      wall.minute,
      wall.second,
      wall.millisecond,
      wall.microsecond,
    ).millisecondsSinceEpoch;
    if (wallMs < _startMs || wallMs >= _endMs) return null;
    // Transitions whose local gap/fold window can contain this wall time are
    // within +/- 26 hours of the wall time read as UTC (max offset 14h plus
    // the largest DST shift). A +/- 2 day window is a safe superset.
    const windowMs = 2 * 24 * 3600 * 1000;
    var low = 0;
    var high = _at.length;
    while (low < high) {
      final mid = (low + high) >> 1;
      if (_at[mid] * 1000 < wallMs - windowMs) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    for (var i = low; i < _at.length && _at[i] * 1000 <= wallMs + windowMs; i++) {
      final transitionMs = _at[i] * 1000;
      final before = i == 0 ? _initialOffset : _offsets[i - 1];
      final after = _offsets[i];
      if (after > before) {
        final gapStart = transitionMs + before * 1000;
        final gapEnd = transitionMs + after * 1000;
        if (wallMs >= gapStart && wallMs < gapEnd) {
          return LocalTimeResolution(
            kind: LocalTimeKind.gap,
            instant: DateTime.fromMillisecondsSinceEpoch(
              transitionMs,
              isUtc: true,
            ),
            resolvedWall: DateTime.fromMillisecondsSinceEpoch(
              gapEnd,
              isUtc: true,
            ),
            offsetMinutes: after ~/ 60,
          );
        }
      } else if (after < before) {
        final foldStart = transitionMs + after * 1000;
        final foldEnd = transitionMs + before * 1000;
        if (wallMs >= foldStart && wallMs < foldEnd) {
          return LocalTimeResolution(
            kind: LocalTimeKind.fold,
            instant: DateTime.fromMillisecondsSinceEpoch(
              wallMs - before * 1000,
              isUtc: true,
            ),
            resolvedWall: DateTime.fromMillisecondsSinceEpoch(
              wallMs,
              isUtc: true,
            ),
            offsetMinutes: before ~/ 60,
            secondInstant: DateTime.fromMillisecondsSinceEpoch(
              wallMs - after * 1000,
              isUtc: true,
            ),
            secondOffsetMinutes: after ~/ 60,
          );
        }
      }
    }
    // Unique wall time: settle the offset by fixed-point iteration. Two rounds
    // are enough for every real zone because offsets change by at most 24h.
    var offset = offsetSecondsAt(
          DateTime.fromMillisecondsSinceEpoch(wallMs, isUtc: true),
        ) ??
        _initialOffset;
    for (var round = 0; round < 3; round++) {
      final instantMs = wallMs - offset * 1000;
      final at = DateTime.fromMillisecondsSinceEpoch(instantMs, isUtc: true);
      if (!_covers(at)) return null;
      final actual = offsetSecondsAt(at);
      if (actual == null) return null;
      if (actual == offset) {
        return LocalTimeResolution(
          kind: LocalTimeKind.unique,
          instant: at,
          resolvedWall: DateTime.fromMillisecondsSinceEpoch(
            wallMs,
            isUtc: true,
          ),
          offsetMinutes: offset ~/ 60,
        );
      }
      offset = actual;
    }
    // A wall time that only exists near a transition but outside any gap/fold
    // window is not constructible; refuse rather than inventing an instant.
    return null;
  }

  /// Local wall time → selected UTC instant (gap→gap end, fold→first).
  DateTime? instantFor(DateTime wall) => resolveLocal(wall)?.instant;

  /// UTC instant → `yyyy-MM-dd` local day key; null outside the window.
  String? localDayKey(DateTime instant) {
    final wall = localWall(instant);
    if (wall == null) return null;
    final month = wall.month.toString().padLeft(2, '0');
    final day = wall.day.toString().padLeft(2, '0');
    return '${wall.year.toString().padLeft(4, '0')}-$month-$day';
  }

  @override
  String toString() => 'IanaTimeZone($id, tzdb $dataVersion)';
}
