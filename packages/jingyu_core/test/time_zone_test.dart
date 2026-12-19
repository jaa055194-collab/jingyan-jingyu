import 'package:jingyu_core/jingyu_core.dart';
import 'package:test/test.dart';

void main() {
  // 2026-03-08 09:00 Asia/Shanghai == 01:00 UTC.
  DateTime utc(int month, int day, int hour, [int minute = 0, int second = 0]) =>
      DateTime.utc(2026, month, day, hour, minute, second);

  group('IanaTimeZone pinned database', () {
    test('ships a pinned tzdb with canonical ids, aliases and UTC', () {
      expect(IanaTimeZone.dataVersion, isNotEmpty);
      expect(IanaTimeZone.dataVersion, isNot('unknown'));
      expect(IanaTimeZone.isKnown('America/New_York'), isTrue);
      expect(IanaTimeZone.isKnown('Asia/Shanghai'), isTrue);
      expect(IanaTimeZone.isKnown('Asia/Kathmandu'), isTrue);
      expect(IanaTimeZone.isKnown('Australia/Lord_Howe'), isTrue);
      expect(IanaTimeZone.isKnown('Australia/Adelaide'), isTrue);
      expect(IanaTimeZone.isKnown('US/Eastern'), isTrue, reason: 'alias');
      expect(IanaTimeZone.isKnown('UTC'), isTrue);
      expect(IanaTimeZone.isKnown('Not/AZone'), isFalse);
      expect(IanaTimeZone.isKnown('+08:00'), isFalse);
      expect(IanaTimeZone.isKnown(''), isFalse);
      expect(IanaTimeZone.tryParse('Not/AZone'), isNull);
      expect(IanaTimeZone.ids, contains('America/New_York'));
      expect(IanaTimeZone.ids, isNot(contains('Not/AZone')));
    });

    test('New York offsets switch exactly at the 2026 transitions', () {
      final ny = IanaTimeZone.tryParse('America/New_York')!;
      expect(ny.offsetMinutesAt(utc(3, 8, 6, 59)), -300);
      expect(ny.offsetMinutesAt(utc(3, 8, 7, 0)), -240);
      expect(ny.offsetMinutesAt(utc(11, 1, 5, 59)), -240);
      expect(ny.offsetMinutesAt(utc(11, 1, 6, 0)), -300);
      expect(
        ny.offsetMinutesAt(DateTime.utc(2026, 7, 1, 12)),
        -240,
        reason: 'summer is EDT',
      );
      expect(
        ny.offsetMinutesAt(DateTime.utc(2026, 1, 15, 12)),
        -300,
        reason: 'winter is EST',
      );
    });

    test('half-hour and quarter-hour zones resolve their own offsets', () {
      final kathmandu = IanaTimeZone.tryParse('Asia/Kathmandu')!;
      expect(kathmandu.offsetMinutesAt(utc(3, 8, 12)), 345);
      final local = kathmandu.localWall(utc(3, 8, 3, 15))!;
      expect(local, DateTime.utc(2026, 3, 8, 9, 0));

      final adelaide = IanaTimeZone.tryParse('Australia/Adelaide')!;
      expect(adelaide.offsetMinutesAt(DateTime.utc(2026, 1, 15, 12)), 630);
      expect(adelaide.offsetMinutesAt(DateTime.utc(2026, 7, 15, 12)), 570);
      // 2026-10-04 02:00 ACST (+09:30) jumps to 03:00 ACDT (+10:30): the 02:30
      // wall time never happens and resolves to the gap end, 03:00 ACDT.
      final gap = adelaide.resolveLocal(DateTime.utc(2026, 10, 4, 2, 30))!;
      expect(gap.kind, LocalTimeKind.gap);
      expect(gap.resolvedWall, DateTime.utc(2026, 10, 4, 3, 0));
      expect(gap.instant, DateTime.utc(2026, 10, 3, 16, 30));
      expect(gap.offsetMinutes, 630);
      // 03:30 ACDT is a unique legal wall time on the same day.
      expect(
        adelaide.instantFor(DateTime.utc(2026, 10, 4, 3, 30)),
        DateTime.utc(2026, 10, 3, 17, 0),
      );
    });

    test('Antarctica/Rothera keeps -00:00 until 1976-12-01 (tzdb correction)', () {
      // The timezone 0.11.2 tzf loses this transition; the generator restores
      // the IANA rule `0 - -00 1976 Dec 1 0:00 -03`.
      final rothera = IanaTimeZone.tryParse('Antarctica/Rothera')!;
      expect(rothera.offsetSecondsAt(DateTime.utc(1970, 1, 1)), 0);
      expect(rothera.offsetSecondsAt(DateTime.utc(1973, 6, 15, 12)), 0);
      expect(rothera.offsetSecondsAt(DateTime.utc(1976, 7, 1, 12)), 0);
      expect(
        rothera.offsetSecondsAt(DateTime.utc(1976, 11, 30, 23, 59, 59)),
        0,
      );
      expect(rothera.offsetSecondsAt(DateTime.utc(1976, 12, 1)), -10800);
      expect(rothera.offsetSecondsAt(DateTime.utc(1977, 1, 1)), -10800);
      expect(rothera.offsetSecondsAt(DateTime.utc(2026, 3, 8, 12)), -10800);
      expect(rothera.offsetMinutesAt(DateTime.utc(1970, 1, 1)), 0);
      expect(rothera.offsetMinutesAt(DateTime.utc(2026, 3, 8, 12)), -180);
    });

    test('instants outside the pinned tzdb window resolve to unknown', () {
      final ny = IanaTimeZone.tryParse('America/New_York')!;
      expect(ny.offsetMinutesAt(DateTime.utc(1969, 12, 31, 23, 59)), isNull);
      expect(ny.offsetMinutesAt(DateTime.utc(2038, 1, 1)), isNull);
      expect(ny.localWall(DateTime.utc(2040, 1, 1)), isNull);
      expect(ny.resolveLocal(DateTime.utc(2040, 3, 11, 2, 30)), isNull);
      expect(ny.offsetMinutesAt(DateTime.utc(2037, 12, 31, 23)), isNotNull);
    });
  });

  group('DST gap and fold (authoritative R3/T3 table)', () {
    test('New York 2026-03-08 02:30 does not exist: moves to 03:00 EDT', () {
      final ny = IanaTimeZone.tryParse('America/New_York')!;
      final resolution = ny.resolveLocal(DateTime.utc(2026, 3, 8, 2, 30))!;
      expect(resolution.kind, LocalTimeKind.gap);
      expect(resolution.resolvedWall, DateTime.utc(2026, 3, 8, 3, 0));
      expect(resolution.instant, DateTime.utc(2026, 3, 8, 7, 0));
      expect(resolution.offsetMinutes, -240);
      expect(resolution.secondInstant, isNull);
      // 02:59 also falls in the gap; 03:00 is already a unique wall time.
      expect(
        ny.resolveLocal(DateTime.utc(2026, 3, 8, 2, 59))!.instant,
        DateTime.utc(2026, 3, 8, 7, 0),
      );
      expect(
        ny.resolveLocal(DateTime.utc(2026, 3, 8, 3, 0))!.kind,
        LocalTimeKind.unique,
      );
      expect(
        ny.resolveLocal(DateTime.utc(2026, 3, 8, 3, 0))!.instant,
        DateTime.utc(2026, 3, 8, 7, 0),
      );
    });

    test('New York 2026-11-01 01:30 happens twice: first occurrence wins', () {
      final ny = IanaTimeZone.tryParse('America/New_York')!;
      final resolution = ny.resolveLocal(DateTime.utc(2026, 11, 1, 1, 30))!;
      expect(resolution.kind, LocalTimeKind.fold);
      expect(resolution.instant, DateTime.utc(2026, 11, 1, 5, 30));
      expect(resolution.offsetMinutes, -240);
      expect(resolution.secondInstant, DateTime.utc(2026, 11, 1, 6, 30));
      expect(resolution.secondOffsetMinutes, -300);
      expect(resolution.resolvedWall, DateTime.utc(2026, 11, 1, 1, 30));
      // 00:59 and 02:00 are unique around the fold.
      expect(
        ny.resolveLocal(DateTime.utc(2026, 11, 1, 0, 59))!.kind,
        LocalTimeKind.unique,
      );
      expect(
        ny.resolveLocal(DateTime.utc(2026, 11, 1, 2, 0))!.kind,
        LocalTimeKind.unique,
      );
      expect(
        ny.resolveLocal(DateTime.utc(2026, 11, 1, 2, 0))!.instant,
        DateTime.utc(2026, 11, 1, 7, 0),
      );
    });

    test('Lord Howe 30-minute DST: gap 02:15 -> 02:30, fold 01:45 first', () {
      final lordHowe = IanaTimeZone.tryParse('Australia/Lord_Howe')!;
      // 2026-10-04 02:00 +10:30 jumps to 02:30 +11:00 (30 minutes).
      final gap = lordHowe.resolveLocal(DateTime.utc(2026, 10, 4, 2, 15))!;
      expect(gap.kind, LocalTimeKind.gap);
      expect(gap.resolvedWall, DateTime.utc(2026, 10, 4, 2, 30));
      expect(gap.offsetMinutes, 660);
      expect(gap.instant, DateTime.utc(2026, 10, 3, 15, 30));
      // 2026-04-05 02:00 +11:00 falls back to 01:30 +10:30 (30 minutes).
      final fold = lordHowe.resolveLocal(DateTime.utc(2026, 4, 5, 1, 45))!;
      expect(fold.kind, LocalTimeKind.fold);
      expect(fold.instant, DateTime.utc(2026, 4, 4, 14, 45));
      expect(fold.offsetMinutes, 660);
      expect(fold.secondInstant, DateTime.utc(2026, 4, 4, 15, 15));
      expect(fold.secondOffsetMinutes, 630);
      expect(fold.resolvedWall, DateTime.utc(2026, 4, 5, 1, 45));
    });

    test('leap day 2028-02-29 resolves in both New York offsets', () {
      final ny = IanaTimeZone.tryParse('America/New_York')!;
      expect(
        ny.instantFor(DateTime.utc(2028, 2, 29, 9, 0)),
        DateTime.utc(2028, 2, 29, 14, 0),
        reason: 'EST (UTC-5) before the 2028-03-12 spring forward',
      );
      final resolver = ScheduleTimeResolver.iana('America/New_York');
      final points = resolver.planPoints(
        fromUtc: DateTime.utc(2028, 2, 28, 0),
        throughUtc: DateTime.utc(2028, 3, 2, 0),
        localMinute: 9 * 60,
        quiet: const QuietWindow.defaultWindow(),
      );
      expect(
        [for (final p in points) p.localDay],
        ['2028-02-28', '2028-02-29', '2028-03-01'],
      );
      expect(points[1].nominalAtUtc, DateTime.utc(2028, 2, 29, 14, 0));
      expect(points[2].nominalAtUtc, DateTime.utc(2028, 3, 1, 14, 0));
    });
  });

  group('ScheduleTimeResolver plan points', () {
    test('New York spring-forward 02:30: nominal 03:00 EDT, quiet pushes to 08:00', () {
      final resolver = ScheduleTimeResolver.iana('America/New_York');
      final points = resolver.planPoints(
        fromUtc: DateTime.utc(2026, 3, 8, 6, 0),
        throughUtc: DateTime.utc(2026, 3, 8, 7, 30),
        localMinute: 2 * 60 + 30,
        quiet: const QuietWindow.defaultWindow(),
      );
      expect(points, hasLength(1));
      final p = points.single;
      expect(p.localDay, '2026-03-08');
      expect(p.planSlot, 150);
      // Logical identity stays the requested local day + plan minute.
      expect(p.nominalWall, DateTime.utc(2026, 3, 8, 2, 30));
      expect(p.resolution.kind, LocalTimeKind.gap);
      expect(p.nominalAtUtc, DateTime.utc(2026, 3, 8, 7, 0));
      expect(p.dueWall, DateTime.utc(2026, 3, 8, 8, 0));
      expect(p.dueAtUtc, DateTime.utc(2026, 3, 8, 12, 0));
      expect(p.validUntilUtc, DateTime.utc(2026, 3, 8, 12, 15));
      expect(p.deferredByQuiet, isTrue);
      expect(p.offsetMinutes, -240);
    });

    test('New York fall-back 01:30: one point at the first occurrence, quiet to 08:00 EST', () {
      final resolver = ScheduleTimeResolver.iana('America/New_York');
      final points = resolver.planPoints(
        fromUtc: DateTime.utc(2026, 11, 1, 4, 0),
        throughUtc: DateTime.utc(2026, 11, 1, 8, 0),
        localMinute: 60 + 30,
        quiet: const QuietWindow.defaultWindow(),
      );
      // The nominal instant is 05:30Z; the second 01:30 (06:30Z) never forms a
      // second point even though the scan window covers it.
      expect(points, hasLength(1));
      final p = points.single;
      expect(p.localDay, '2026-11-01');
      expect(p.planSlot, 90);
      expect(p.resolution.kind, LocalTimeKind.fold);
      expect(p.nominalAtUtc, DateTime.utc(2026, 11, 1, 5, 30));
      expect(p.dueAtUtc, DateTime.utc(2026, 11, 1, 13, 0));
      expect(p.dueWall, DateTime.utc(2026, 11, 1, 8, 0));
      expect(p.validUntilUtc, DateTime.utc(2026, 11, 1, 13, 15));
      expect(p.deferredByQuiet, isTrue);
    });

    test('default quiet honours 23:00-08:00 across midnight and DST', () {
      final ny = ScheduleTimeResolver.iana('America/New_York');
      // 2026-03-08 23:30 EDT (UTC-4) -> 2026-03-09 03:30Z; deferred to 08:00 EDT.
      final late = ny.planPoint(
        localDay: DateTime.utc(2026, 3, 8),
        localMinute: 23 * 60 + 30,
        quiet: const QuietWindow.defaultWindow(),
      )!;
      expect(late.nominalAtUtc, DateTime.utc(2026, 3, 9, 3, 30));
      expect(late.dueAtUtc, DateTime.utc(2026, 3, 9, 12, 0));
      expect(late.validUntilUtc, DateTime.utc(2026, 3, 9, 12, 15));
      expect(late.deferredByQuiet, isTrue);
      // 08:00 is the window end, not inside the quiet window; 07:59 is.
      final quiet = const QuietWindow.defaultWindow();
      expect(quiet.containsWall(DateTime.utc(2026, 3, 8, 8, 0)), isFalse);
      expect(quiet.containsWall(DateTime.utc(2026, 3, 8, 7, 59)), isTrue);
      expect(quiet.containsWall(DateTime.utc(2026, 3, 8, 23, 0)), isTrue);
      expect(quiet.containsWall(DateTime.utc(2026, 3, 8, 22, 59)), isFalse);
    });

    test('fall-back day 08:00 is EST (13:00Z), one day after 08:00 EDT is 23h', () {
      final ny = ScheduleTimeResolver.iana('America/New_York');
      final spring = ny.planPoints(
        fromUtc: DateTime.utc(2026, 3, 6, 0),
        throughUtc: DateTime.utc(2026, 3, 10, 0),
        localMinute: 8 * 60,
        quiet: const QuietWindow.defaultWindow(),
      );
      expect([for (final p in spring) p.dueAtUtc], [
        DateTime.utc(2026, 3, 6, 13, 0),
        DateTime.utc(2026, 3, 7, 13, 0),
        DateTime.utc(2026, 3, 8, 12, 0),
        DateTime.utc(2026, 3, 9, 12, 0),
      ]);
      // 2026-03-07 08:00 EST -> 2026-03-08 08:00 EDT is only 23 hours.
      expect(
        spring[2].dueAtUtc.difference(spring[1].dueAtUtc),
        const Duration(hours: 23),
      );
      final fall = ny.planPoints(
        fromUtc: DateTime.utc(2026, 10, 31, 0),
        throughUtc: DateTime.utc(2026, 11, 3, 0),
        localMinute: 8 * 60,
        quiet: const QuietWindow.defaultWindow(),
      );
      expect([for (final p in fall) p.dueAtUtc], [
        DateTime.utc(2026, 10, 31, 12, 0),
        DateTime.utc(2026, 11, 1, 13, 0),
        DateTime.utc(2026, 11, 2, 13, 0),
      ]);
      expect(
        fall[1].dueAtUtc.difference(fall[0].dueAtUtc),
        const Duration(hours: 25),
      );
    });

    test('nextPlanPoint starts strictly after the cutoff and carries catch-up', () {
      final resolver = ScheduleTimeResolver.iana('America/New_York');
      final next = resolver.nextPlanPoint(
        afterUtc: DateTime.utc(2026, 3, 8, 11, 0),
        localMinute: 8 * 60,
        quiet: const QuietWindow.defaultWindow(),
      )!;
      expect(next.localDay, '2026-03-08');
      expect(next.nominalAtUtc, DateTime.utc(2026, 3, 8, 12, 0));
      expect(next.validUntilUtc, DateTime.utc(2026, 3, 8, 12, 15));
      // A cutoff exactly at the nominal instant moves to the next civil day.
      final after = resolver.nextPlanPoint(
        afterUtc: DateTime.utc(2026, 3, 8, 12, 0),
        localMinute: 8 * 60,
        quiet: const QuietWindow.defaultWindow(),
      )!;
      expect(after.localDay, '2026-03-09');
      expect(after.nominalAtUtc, DateTime.utc(2026, 3, 9, 12, 0));
    });

    test('legacy fixed offset is unchanged and never gains DST', () {
      final legacy = ScheduleTimeResolver.resolve(offsetMinutes: 480);
      expect(legacy.source, ScheduleTimeSource.legacyOffset);
      final p = legacy.planPoint(
        localDay: DateTime.utc(2026, 3, 8),
        localMinute: 8 * 60,
        quiet: const QuietWindow.defaultWindow(),
      )!;
      expect(p.nominalAtUtc, DateTime.utc(2026, 3, 8, 0, 0));
      expect(p.dueAtUtc, DateTime.utc(2026, 3, 8, 0, 0));
      expect(p.resolution.kind, LocalTimeKind.unique);
      expect(legacy.offsetMinutesAt(DateTime.utc(2026, 3, 8, 0)), 480);
      expect(legacy.offsetMinutesAt(DateTime.utc(2026, 11, 1, 0)), 480);
    });

    test('unknown zone is explicitly unknown and never guessed from offset', () {
      final bad = ScheduleTimeResolver.resolve(
        timeZoneId: 'Mars/Olympus',
        offsetMinutes: 480,
      );
      expect(bad.source, ScheduleTimeSource.unknown);
      expect(bad.isKnown, isFalse);
      expect(bad.timeZoneId, isNull);
      expect(bad.offsetMinutesAt(DateTime.utc(2026, 3, 8)), isNull);
      expect(bad.localWall(DateTime.utc(2026, 3, 8)), isNull);
      expect(
        bad.planPoint(localDay: DateTime.utc(2026, 3, 8), localMinute: 540),
        isNull,
      );
      expect(bad.planPoints(fromUtc: DateTime.utc(2026, 3, 7), throughUtc: DateTime.utc(2026, 3, 9), localMinute: 540), isEmpty);
      expect(ScheduleTimeResolver.resolve().source, ScheduleTimeSource.unknown);
      // IANA wins over a legacy offset once set.
      final iana = ScheduleTimeResolver.resolve(
        timeZoneId: 'America/New_York',
        offsetMinutes: 480,
      );
      expect(iana.source, ScheduleTimeSource.iana);
      expect(iana.timeZoneId, 'America/New_York');
      expect(iana.offsetMinutesAt(DateTime.utc(2026, 3, 8, 12)), -240);
    });

    test('quiet window deferral is resolved through DST too', () {
      // Quiet ends at 02:30 local on spring-forward day: the end wall time does
      // not exist and resolves to 03:00 EDT (the first legal instant).
      final ny = ScheduleTimeResolver.iana('America/New_York');
      final p = ny.planPoint(
        localDay: DateTime.utc(2026, 3, 7),
        localMinute: 23 * 60,
        quiet: const QuietWindow(startMinute: 23 * 60, endMinute: 150),
      )!;
      expect(p.deferredByQuiet, isTrue);
      expect(p.dueWall, DateTime.utc(2026, 3, 8, 3, 0));
      expect(p.dueAtUtc, DateTime.utc(2026, 3, 8, 7, 0));
      expect(p.validUntilUtc, DateTime.utc(2026, 3, 8, 7, 15));
    });
  });
}
