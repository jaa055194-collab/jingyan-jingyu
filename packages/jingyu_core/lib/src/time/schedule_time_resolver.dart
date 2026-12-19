/// R3/T3 schedule time resolution shared by the request-time snapshot (T1),
/// the proactive planners (T2 slots) and the settings read projection.
///
/// A resolver is either a *resolved IANA zone* (authoritative once the owner
/// confirmed one) or a *legacy fixed offset* (pre-T3 rows keep their exact
/// historical behaviour). When neither is known the resolver is *unknown* and
/// every local projection is `null`: the host never reads its own zone and
/// never invents `+08:00`.
///
/// Plan-point semantics (GPT/R3 acceptance):
/// * `nominal` — the requested local wall time resolved through the zone's
///   DST rules (gap → first legal instant after the gap, fold → first
///   occurrence). The logical slot identity stays the *requested* local day +
///   plan minute, so a repeated civil hour is still one slot.
/// * `due` — the legal instant after the quiet-window deferral.
/// * `validUntil` — `min(due + catchUp, next distinct plan point's due)`;
///   delivery is allowed while `due <= now < validUntil`. 08:14:59 is inside
///   the window, 08:15:00 is expired. Retries, lease takeovers and restarts
///   never extend this window; only a real quiet deferral moves `due`.
library;

import 'iana_time_zone.dart';

/// R3/T3 catch-up window: 15 minutes after the quiet-deferred due instant.
const Duration scheduleCatchUpWindow = Duration(minutes: 15);

/// Local wall-clock quiet window (default 23:00–08:00, may cross midnight).
///
/// Identical semantics to the host's historical `SilentWindow`; kept in core
/// so every consumer resolves quiet deferrals the same way.
final class QuietWindow {
  const QuietWindow({required this.startMinute, required this.endMinute})
    : assert(startMinute >= 0 && startMinute < 1440),
      assert(endMinute >= 0 && endMinute < 1440);

  /// Default 23:00–08:00 local.
  const QuietWindow.defaultWindow()
    : startMinute = 23 * 60,
      endMinute = 8 * 60;

  final int startMinute;
  final int endMinute;

  /// Equal start/end means "no quiet window".
  bool get enabled => startMinute != endMinute;

  bool containsWall(DateTime wall) {
    if (!enabled) return false;
    final minute = wall.hour * 60 + wall.minute;
    if (startMinute < endMinute) {
      return minute >= startMinute && minute < endMinute;
    }
    return minute >= startMinute || minute < endMinute;
  }

  /// The wall time the point is deferred to; unchanged outside the window.
  DateTime deferToEnd(DateTime wall) {
    if (!containsWall(wall)) return wall;
    final minute = wall.hour * 60 + wall.minute;
    var dayOffset = 0;
    if (startMinute >= endMinute) {
      dayOffset = minute >= startMinute ? 1 : 0;
    }
    final base = DateTime.utc(
      wall.year,
      wall.month,
      wall.day,
    ).add(Duration(days: dayOffset));
    return DateTime.utc(
      base.year,
      base.month,
      base.day,
      endMinute ~/ 60,
      endMinute % 60,
    );
  }
}

/// One resolved plan point.
final class SchedulePlanPoint {
  const SchedulePlanPoint({
    required this.localDay,
    required this.planSlot,
    required this.nominalWall,
    required this.nominalAtUtc,
    required this.dueWall,
    required this.dueAtUtc,
    required this.validUntilUtc,
    required this.deferredByQuiet,
    required this.resolution,
    required this.offsetMinutes,
  });

  /// Requested local civil day (`yyyy-MM-dd`) — part of the logical slot id.
  final String localDay;

  /// Requested local minute of day (0–1439) — part of the logical slot id.
  final int planSlot;

  /// Requested local wall time (before DST resolution).
  final DateTime nominalWall;

  /// DST-resolved nominal instant.
  final DateTime nominalAtUtc;

  /// Local wall time of [dueAtUtc] after the quiet deferral.
  final DateTime dueWall;

  /// Legal due instant after the quiet deferral.
  final DateTime dueAtUtc;

  /// `min(due + catchUp, next distinct plan point's due)`.
  final DateTime validUntilUtc;

  /// True when the quiet window moved the due instant.
  final bool deferredByQuiet;

  /// How the requested nominal wall time resolved (unique / gap / fold).
  final LocalTimeResolution resolution;

  /// Offset (minutes east of UTC) in effect at [dueAtUtc].
  final int offsetMinutes;

  SchedulePlanPoint withValidUntil(DateTime validUntil) {
    final capped = validUntilUtc.isBefore(validUntil) ? validUntilUtc : validUntil;
    // Invariant the settings read relies on: `due <= validUntil` always. A
    // next distinct plan point can never legally precede this due instant;
    // should a degenerate rule set produce that, the point simply stays valid
    // for its own 15-minute window rather than being born expired.
    return SchedulePlanPoint(
      localDay: localDay,
      planSlot: planSlot,
      nominalWall: nominalWall,
      nominalAtUtc: nominalAtUtc,
      dueWall: dueWall,
      dueAtUtc: dueAtUtc,
      validUntilUtc: capped.isBefore(dueAtUtc) ? dueAtUtc : capped,
      deferredByQuiet: deferredByQuiet,
      resolution: resolution,
      offsetMinutes: offsetMinutes,
    );
  }
}

/// Where a resolver's zone comes from.
enum ScheduleTimeSource { iana, legacyOffset, unknown }

/// UTC ↔ local resolution plus quiet-window plan-point generation.
final class ScheduleTimeResolver {
  const ScheduleTimeResolver._(this._zone, this._offsetMinutes, this.timeZoneId);

  /// Resolved IANA zone (authoritative).
  factory ScheduleTimeResolver.iana(String timeZoneId) {
    final zone = IanaTimeZone.tryParse(timeZoneId);
    if (zone == null) {
      throw FormatException('Unknown IANA time zone: $timeZoneId');
    }
    return ScheduleTimeResolver._(zone, null, zone.id);
  }

  /// Legacy fixed offset in minutes east of UTC.
  factory ScheduleTimeResolver.fixedOffset(int offsetMinutes) {
    if (offsetMinutes < -840 || offsetMinutes > 840) {
      throw FormatException('Invalid UTC offset: $offsetMinutes');
    }
    return ScheduleTimeResolver._(null, offsetMinutes, null);
  }

  /// Unknown zone: every local projection stays null.
  static const ScheduleTimeResolver unknown = ScheduleTimeResolver._(
    null,
    null,
    null,
  );

  /// IANA id wins when present and known; otherwise a legacy offset; an
  /// unknown id with no offset is *unknown*, never a guessed zone.
  factory ScheduleTimeResolver.resolve({
    String? timeZoneId,
    int? offsetMinutes,
  }) {
    final id = timeZoneId;
    if (id != null && id.isNotEmpty) {
      final zone = IanaTimeZone.tryParse(id);
      if (zone != null) return ScheduleTimeResolver._(zone, null, zone.id);
      // An invalid/unknown IANA id is never silently replaced by the offset:
      // that would fabricate DST-free local times for a zone that has rules.
      return unknown;
    }
    if (offsetMinutes != null &&
        offsetMinutes >= -840 &&
        offsetMinutes <= 840) {
      return ScheduleTimeResolver.fixedOffset(offsetMinutes);
    }
    return unknown;
  }

  final IanaTimeZone? _zone;
  final int? _offsetMinutes;

  /// Authoritative IANA id, or null for legacy/unknown resolvers.
  final String? timeZoneId;

  ScheduleTimeSource get source => _zone != null
      ? ScheduleTimeSource.iana
      : _offsetMinutes != null
      ? ScheduleTimeSource.legacyOffset
      : ScheduleTimeSource.unknown;

  bool get isKnown => source != ScheduleTimeSource.unknown;

  /// Pinned tzdb version when IANA rules are in use, else null.
  String? get zoneDataVersion => _zone == null ? null : IanaTimeZone.dataVersion;

  /// Offset (minutes east of UTC) at [instant]; null when unknown.
  int? offsetMinutesAt(DateTime instant) =>
      _zone?.offsetMinutesAt(instant) ?? _offsetMinutes;

  /// UTC instant → local wall clock; null when unknown/out of coverage.
  DateTime? localWall(DateTime instant) {
    final zone = _zone;
    if (zone != null) return zone.localWall(instant);
    final offset = _offsetMinutes;
    if (offset == null) return null;
    return DateTime.fromMillisecondsSinceEpoch(
      instant.toUtc().millisecondsSinceEpoch + offset * 60000,
      isUtc: true,
    );
  }

  /// Local wall time → resolution; null when unknown/out of coverage.
  LocalTimeResolution? resolveLocal(DateTime wall) {
    final zone = _zone;
    if (zone != null) return zone.resolveLocal(wall);
    final offset = _offsetMinutes;
    if (offset == null) return null;
    final normalized = DateTime.utc(
      wall.year,
      wall.month,
      wall.day,
      wall.hour,
      wall.minute,
      wall.second,
      wall.millisecond,
      wall.microsecond,
    );
    return LocalTimeResolution(
      kind: LocalTimeKind.unique,
      instant: normalized.subtract(Duration(minutes: offset)),
      resolvedWall: normalized,
      offsetMinutes: offset,
    );
  }

  /// Local wall time → selected UTC instant; null when unknown.
  DateTime? instantFor(DateTime wall) => resolveLocal(wall)?.instant;

  /// Local day key (`yyyy-MM-dd`) of [instant]; null when unknown.
  String? localDayKey(DateTime instant) {
    final wall = localWall(instant);
    return wall == null ? null : _dayKey(wall);
  }

  /// Resolves the plan point of one requested local civil day.
  ///
  /// [localDay] is a UTC-flagged [DateTime] carrying only the requested local
  /// date. Returns null when the zone is unknown or the point lies outside
  /// the pinned tzdb coverage.
  SchedulePlanPoint? planPoint({
    required DateTime localDay,
    required int localMinute,
    QuietWindow? quiet,
    Duration catchUp = scheduleCatchUpWindow,
  }) {
    if (localMinute < 0 || localMinute >= 1440) return null;
    final nominalWall = DateTime.utc(
      localDay.year,
      localDay.month,
      localDay.day,
    ).add(Duration(minutes: localMinute));
    final resolution = resolveLocal(nominalWall);
    if (resolution == null) return null;
    final nominalAt = resolution.instant;
    final legalWall = resolution.resolvedWall;
    final deferredWall = quiet?.deferToEnd(legalWall) ?? legalWall;
    var dueAt = nominalAt;
    var dueWall = legalWall;
    var deferred = false;
    if (!deferredWall.isAtSameMomentAs(legalWall)) {
      final dueResolution = resolveLocal(deferredWall);
      if (dueResolution == null) return null;
      dueAt = dueResolution.instant;
      dueWall = dueResolution.resolvedWall;
      deferred = true;
      // A quiet deferral never moves a point before its nominal instant.
      if (dueAt.isBefore(nominalAt)) {
        dueAt = nominalAt;
        dueWall = legalWall;
      }
    }
    return SchedulePlanPoint(
      localDay: _dayKey(nominalWall),
      planSlot: localMinute,
      nominalWall: nominalWall,
      nominalAtUtc: nominalAt,
      dueWall: dueWall,
      dueAtUtc: dueAt,
      validUntilUtc: dueAt.add(catchUp),
      deferredByQuiet: deferred,
      resolution: resolution,
      offsetMinutes: resolution.offsetMinutes,
    );
  }

  /// Plan points whose *nominal* instant lies in `(fromUtc, throughUtc]`.
  ///
  /// Each point's validity is capped by the next civil day's due instant, so
  /// when several points defer to the same due instant only the newest stays
  /// deliverable. At most [maxDays] civil days are scanned.
  List<SchedulePlanPoint> planPoints({
    required DateTime fromUtc,
    required DateTime throughUtc,
    required int localMinute,
    QuietWindow? quiet,
    Duration catchUp = scheduleCatchUpWindow,
    int maxDays = 400,
  }) {
    final from = fromUtc.toUtc();
    final through = throughUtc.toUtc();
    if (!isKnown || through.isBefore(from)) return const [];
    final fromWall = localWall(from);
    final throughWall = localWall(through);
    if (fromWall == null || throughWall == null) return const [];
    final candidates = <SchedulePlanPoint>[];
    var day = DateTime.utc(fromWall.year, fromWall.month, fromWall.day);
    final last = DateTime.utc(throughWall.year, throughWall.month, throughWall.day);
    var guard = 0;
    // One extra civil day is resolved so the last included point still gets
    // its validity capped by the next distinct plan point.
    while (!day.isAfter(last.add(const Duration(days: 1))) &&
        guard++ < maxDays + 1) {
      final point = planPoint(
        localDay: day,
        localMinute: localMinute,
        quiet: quiet,
        catchUp: catchUp,
      );
      if (point != null) candidates.add(point);
      day = day.add(const Duration(days: 1));
    }
    final points = <SchedulePlanPoint>[];
    for (var i = 0; i < candidates.length; i++) {
      final point = candidates[i];
      final capped = i + 1 < candidates.length
          ? point.withValidUntil(candidates[i + 1].dueAtUtc)
          : point;
      if (point.nominalAtUtc.isAfter(from) &&
          !point.nominalAtUtc.isAfter(through)) {
        points.add(capped);
      }
    }
    return points;
  }

  /// The next plan point whose nominal instant is strictly after [afterUtc].
  SchedulePlanPoint? nextPlanPoint({
    required DateTime afterUtc,
    required int localMinute,
    QuietWindow? quiet,
    Duration catchUp = scheduleCatchUpWindow,
  }) {
    if (!isKnown) return null;
    final wall = localWall(afterUtc.toUtc());
    if (wall == null) return null;
    var day = DateTime.utc(wall.year, wall.month, wall.day);
    for (var i = 0; i < 4; i++) {
      final point = planPoint(
        localDay: day,
        localMinute: localMinute,
        quiet: quiet,
        catchUp: catchUp,
      );
      if (point != null && point.nominalAtUtc.isAfter(afterUtc.toUtc())) {
        final next = planPoint(
          localDay: day.add(const Duration(days: 1)),
          localMinute: localMinute,
          quiet: quiet,
          catchUp: catchUp,
        );
        return next == null ? point : point.withValidUntil(next.dueAtUtc);
      }
      day = day.add(const Duration(days: 1));
    }
    return null;
  }
}

String _dayKey(DateTime wall) {
  final month = wall.month.toString().padLeft(2, '0');
  final day = wall.day.toString().padLeft(2, '0');
  return '${wall.year.toString().padLeft(4, '0')}-$month-$day';
}
