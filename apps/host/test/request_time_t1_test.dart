import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/ai/context/request_context_assembler.dart';
import 'package:jingyu_host/src/ai/context/request_time_snapshot.dart';
import 'package:test/test.dart';

const _scope = 'dm-ai-owner';
const _request = 'req-1';

RequestTimeSnapshot _snapshot({
  DateTime? fixedAtUtc,
  String? ianaZone = 'Asia/Shanghai',
  int? offset = 480,
  int? cutoff = 42,
  DateTime? lastMessageAtUtc,
  DateTime? lastDeliveredAtUtc,
  int? auth = 7,
  String? source = 'owner_ai_direct_grant',
}) => RequestTimeSnapshot.create(
  fixedAtUtc: fixedAtUtc ?? DateTime.utc(2026, 12, 16, 16, 30),
  inputs: RequestTimeInputs(
    scope: _scope,
    requestId: _request,
    ianaZone: ianaZone,
    utcOffsetMinutes: offset,
    historyCutoffSeq: cutoff,
    lastMessageAtUtc: lastMessageAtUtc,
    lastDeliveredAtUtc: lastDeliveredAtUtc,
    authorizationVersion: auth,
    authorizationSource: source,
  ),
);

void main() {
  group('RequestTimeSnapshot', () {
    test('explicit IANA + offset derives the local date across UTC midnight', () {
      final snapshot = _snapshot();
      expect(snapshot.fixedAtMs, DateTime.utc(2026, 12, 16, 16, 30).millisecondsSinceEpoch);
      expect(snapshot.fixedAtUtc, DateTime.utc(2026, 12, 16, 16, 30));
      expect(snapshot.ianaZone, 'Asia/Shanghai');
      expect(snapshot.utcOffsetMinutes, 480);
      expect(snapshot.timeZoneEvidence, TimeZoneEvidence.explicitIana);
      // 16:30Z on the 16th is 00:30 on Thursday the 17th in UTC+8.
      expect(snapshot.localDate, '2026-12-17');
      expect(snapshot.localTime, '00:30');
      expect(snapshot.weekday, DateTime.thursday);
      expect(snapshot.weekdayLabel, '周四');
      expect(snapshot.snapshotId, startsWith('rt_'));
    });

    test('UTC is its own explicit zone with a definitional zero offset', () {
      final snapshot = _snapshot(ianaZone: 'UTC', offset: null);
      expect(snapshot.timeZoneEvidence, TimeZoneEvidence.explicitIana);
      expect(snapshot.utcOffsetMinutes, 0);
      expect(snapshot.ianaZone, 'UTC');
      expect(snapshot.localDate, '2026-12-16');
      expect(snapshot.weekdayLabel, '周三');
    });

    test('legacy offset without IANA keeps local date but marks zone unknown', () {
      final snapshot = _snapshot(ianaZone: null, offset: -300);
      expect(snapshot.ianaZone, isNull);
      expect(snapshot.timeZoneEvidence, TimeZoneEvidence.legacyOffsetOnly);
      // 16:30Z - 5h = 11:30 on the 16th.
      expect(snapshot.localDate, '2026-12-16');
      expect(snapshot.localTime, '11:30');
    });

    test('IANA only resolves local time from the pinned tzdb (T3)', () {
      // 2026-12-16T16:30Z is 11:30 EST in New York; the offset is derived
      // from zone rules, so the evidence stays `ianaOnly` (not explicit).
      final winter = _snapshot(ianaZone: 'America/New_York', offset: null);
      expect(winter.ianaZone, 'America/New_York');
      expect(winter.utcOffsetMinutes, -300);
      expect(winter.timeZoneEvidence, TimeZoneEvidence.ianaOnly);
      expect(winter.localDate, '2026-12-16');
      expect(winter.localTime, '11:30');
      expect(winter.weekday, DateTime.wednesday);
      // Same zone in July resolves the DST offset (EDT, -240).
      final summer = _snapshot(
        fixedAtUtc: DateTime.utc(2026, 7, 1, 12, 30),
        ianaZone: 'America/New_York',
        offset: null,
      );
      expect(summer.utcOffsetMinutes, -240);
      expect(summer.timeZoneEvidence, TimeZoneEvidence.ianaOnly);
      expect(summer.localDate, '2026-07-01');
      expect(summer.localTime, '08:30');
      // An id outside the pinned database stays unknown, never guessed.
      final unknown = _snapshot(ianaZone: 'Mars/Olympus', offset: null);
      expect(unknown.ianaZone, 'Mars/Olympus');
      expect(unknown.utcOffsetMinutes, isNull);
      expect(unknown.timeZoneEvidence, TimeZoneEvidence.ianaOnly);
      expect(unknown.localDate, isNull);
      expect(unknown.localTime, isNull);
      // JSON round-trip keeps the derived-offset evidence and the projection.
      final restored = RequestTimeSnapshot.fromJson(winter.toJson());
      expect(restored.timeZoneEvidence, TimeZoneEvidence.ianaOnly);
      expect(restored.utcOffsetMinutes, -300);
      expect(restored.localTime, '11:30');
      expect(restored.snapshotId, winter.snapshotId);
    });

    test('missing or malformed zone/offset is unknown and never guessed', () {
      final none = _snapshot(ianaZone: null, offset: null);
      expect(none.timeZoneEvidence, TimeZoneEvidence.unknown);
      expect(none.localDate, isNull);
      expect(none.ianaZone, isNull);
      // Offsets are not IANA zones; they are not rewritten into a fake zone.
      final offsetAsZone = _snapshot(ianaZone: '+08:00', offset: 480);
      expect(offsetAsZone.ianaZone, isNull);
      expect(offsetAsZone.timeZoneEvidence, TimeZoneEvidence.legacyOffsetOnly);
      // An out-of-range explicit offset is dropped; with a known IANA id the
      // pinned tzdb still derives the local time (T3) and the evidence says
      // the offset was not the reported one.
      final outOfRange = _snapshot(ianaZone: 'Asia/Shanghai', offset: 900);
      expect(outOfRange.utcOffsetMinutes, 480);
      expect(outOfRange.localDate, '2026-12-17');
      expect(outOfRange.localTime, '00:30');
      expect(outOfRange.timeZoneEvidence, TimeZoneEvidence.ianaOnly);
    });

    test('authorization version, cutoff and timestamps are preserved exactly', () {
      final lastMessage = DateTime.utc(2026, 12, 16, 15, 50);
      final lastDelivered = DateTime.utc(2026, 12, 16, 12);
      final snapshot = _snapshot(
        lastMessageAtUtc: lastMessage,
        lastDeliveredAtUtc: lastDelivered,
      );
      expect(snapshot.historyCutoffSeq, 42);
      expect(snapshot.lastMessageAtUtc, lastMessage);
      expect(snapshot.lastDeliveredAtUtc, lastDelivered);
      expect(snapshot.authorizationVersion, 7);
      expect(snapshot.authorizationSource, 'owner_ai_direct_grant');
      expect(snapshot.receipt.fixedAtMs, snapshot.fixedAtMs);
      expect(snapshot.receipt.snapshotId, snapshot.snapshotId);

      final versionChanged = _snapshot(
        lastMessageAtUtc: lastMessage,
        lastDeliveredAtUtc: lastDelivered,
        auth: 8,
      );
      expect(versionChanged.snapshotId, isNot(snapshot.snapshotId));
      expect(versionChanged.fixedAtMs, snapshot.fixedAtMs);

      final missing = _snapshot(
        cutoff: null,
        lastMessageAtUtc: null,
        lastDeliveredAtUtc: null,
        auth: null,
        source: null,
      );
      expect(missing.historyCutoffSeq, isNull);
      expect(missing.lastMessageAtMs, isNull);
      expect(missing.lastDeliveredAtMs, isNull);
      expect(missing.authorizationVersion, isNull);
      expect(missing.authorizationSource, isNull);
    });

    test('JSON round-trips and rejects a tampered digest', () {
      final snapshot = _snapshot(
        lastMessageAtUtc: DateTime.utc(2026, 12, 16, 15, 50),
        lastDeliveredAtUtc: DateTime.utc(2026, 12, 16, 12),
      );
      final restored = RequestTimeSnapshot.fromJson(snapshot.toJson());
      expect(restored.snapshotId, snapshot.snapshotId);
      expect(restored.fixedAtMs, snapshot.fixedAtMs);
      expect(restored.ianaZone, snapshot.ianaZone);
      expect(restored.utcOffsetMinutes, snapshot.utcOffsetMinutes);
      expect(restored.localDate, snapshot.localDate);
      expect(restored.lastMessageAtMs, snapshot.lastMessageAtMs);
      expect(restored.lastDeliveredAtMs, snapshot.lastDeliveredAtMs);
      expect(restored.authorizationVersion, snapshot.authorizationVersion);
      expect(restored.authorizationSource, snapshot.authorizationSource);

      final tampered = Map<String, Object?>.from(snapshot.toJson())
        ..['fixedAtMs'] = snapshot.fixedAtMs + 1;
      expect(
        () => RequestTimeSnapshot.fromJson(tampered),
        throwsFormatException,
      );
    });
  });

  group('RequestTimeClock', () {
    test('fixes the clock once per request and is idempotent on retries', () async {
      final clock = FakeClock(DateTime.utc(2026, 12, 16, 16, 30));
      final requestClock = RequestTimeClock(clock: clock);
      final first = requestClock.capture(
        const RequestTimeInputs(
          scope: _scope,
          requestId: 'request-a',
          ianaZone: 'Asia/Shanghai',
          utcOffsetMinutes: 480,
          authorizationVersion: 7,
          authorizationSource: 'owner_ai_direct_grant',
        ),
      );
      clock.advance(const Duration(hours: 3));
      final retry = requestClock.capture(
        const RequestTimeInputs(
          scope: _scope,
          requestId: 'request-a',
          ianaZone: 'Asia/Shanghai',
          utcOffsetMinutes: 480,
          authorizationVersion: 99,
          authorizationSource: 'owner_ai_direct_grant',
        ),
      );
      expect(identical(first, retry), isTrue);
      expect(retry.fixedAtMs, DateTime.utc(2026, 12, 16, 16, 30).millisecondsSinceEpoch);
      expect(retry.authorizationVersion, 7);

      final receipt = await requestClock.snapshotForRequest(_scope, 'request-a');
      expect(receipt.fixedAtMs, first.fixedAtMs);
      expect(receipt.snapshotId, first.snapshotId);
      expect(identical(requestClock.lookup(_scope, 'request-a'), first), isTrue);

      final next = requestClock.capture(
        const RequestTimeInputs(scope: _scope, requestId: 'request-b'),
      );
      expect(next.fixedAtMs, DateTime.utc(2026, 12, 16, 19, 30).millisecondsSinceEpoch);
      expect(next.fixedAtMs, isNot(first.fixedAtMs));
      expect(next.timeZoneEvidence, TimeZoneEvidence.unknown);
    });

    test('B1-shaped snapshotForRequest is idempotent even without a prior capture', () async {
      final clock = FakeClock(DateTime.utc(2026, 12, 16, 16, 30));
      final requestClock = RequestTimeClock(clock: clock);
      final first = await requestClock.snapshotForRequest('scope-x', 'r1');
      clock.advance(const Duration(minutes: 10));
      final second = await requestClock.snapshotForRequest('scope-x', 'r1');
      expect(second.fixedAtMs, first.fixedAtMs);
      expect(second.snapshotId, first.snapshotId);
      final snapshot = requestClock.lookup('scope-x', 'r1')!;
      expect(snapshot.timeZoneEvidence, TimeZoneEvidence.unknown);
      expect(snapshot.authorizationVersion, isNull);
      expect(snapshot.historyCutoffSeq, isNull);
    });

    test('retention is bounded without rewriting snapshots held by callers', () {
      final clock = FakeClock(DateTime.utc(2026, 12, 16, 16, 30));
      final requestClock = RequestTimeClock(clock: clock, maxRetained: 2);
      final first = requestClock.capture(
        const RequestTimeInputs(scope: _scope, requestId: 'r1'),
      );
      requestClock.capture(const RequestTimeInputs(scope: _scope, requestId: 'r2'));
      clock.advance(const Duration(minutes: 1));
      requestClock.capture(const RequestTimeInputs(scope: _scope, requestId: 'r3'));
      expect(requestClock.retainedCount, 2);
      expect(requestClock.lookup(_scope, 'r1'), isNull);
      expect(requestClock.lookup(_scope, 'r3'), isNotNull);
      expect(first.fixedAtMs, DateTime.utc(2026, 12, 16, 16, 30).millisecondsSinceEpoch);
    });
  });

  group('interval labels', () {
    final fixed = DateTime.utc(2026, 12, 17);
    test('floor boundaries are exact', () {
      String at(Duration ago) => intervalLabel(fixed, fixed.subtract(ago));
      expect(at(Duration.zero), '刚刚');
      expect(at(const Duration(seconds: 59)), '刚刚');
      expect(at(const Duration(seconds: 60)), '1 分钟前');
      expect(at(const Duration(minutes: 59, seconds: 59)), '59 分钟前');
      expect(at(const Duration(minutes: 60)), '1 小时前');
      expect(at(const Duration(minutes: 90)), '1 小时 30 分钟前');
      expect(at(const Duration(hours: 23, minutes: 59)), '23 小时 59 分钟前');
      expect(at(const Duration(hours: 24)), '1 天前');
      expect(at(const Duration(hours: 25)), '1 天 1 小时前');
      expect(at(const Duration(hours: 48)), '2 天前');
    });

    test('a future timestamp is reported as clock skew, never clamped', () {
      expect(
        intervalLabel(fixed, fixed.add(const Duration(minutes: 5))),
        '未来 5 分钟（时钟偏差）',
      );
      expect(
        intervalLabel(fixed, fixed.add(const Duration(seconds: 30))),
        '未来 不到 1 分钟（时钟偏差）',
      );
    });
  });

  group('RequestContextAssembler', () {
    test('stable prefix digest ignores time/history and measures cache hits', () {
      final assembler = RequestContextAssembler();
      const prefix = 'ENGINE RULES\n【人格设定】\n- identity：Nora';
      final t0 = _snapshot(
        fixedAtUtc: DateTime.utc(2026, 12, 16, 16, 30),
        lastMessageAtUtc: DateTime.utc(2026, 12, 16, 15, 50),
      );
      final first = assembler.assemble(
        RequestContextInput(
          snapshot: t0,
          channel: RequestChannel.direct,
          stablePrefix: prefix,
          modelKey: 'provider/model',
          history: [
            TimedHistoryTurn(
              role: 'user',
              content: '在吗',
              atUtc: DateTime.utc(2026, 12, 16, 15, 50),
            ),
          ],
        ),
      );
      expect(first.cache.hit, isFalse);
      expect(first.cache.misses, 1);
      expect(first.cache.hits, 0);
      expect(first.stablePrefixBytes, utf8.encode(prefix).length);
      expect(first.stablePrefixDigest, hasLength(64));

      final t1 = _snapshot(
        fixedAtUtc: DateTime.utc(2026, 12, 16, 16, 40),
        lastMessageAtUtc: DateTime.utc(2026, 12, 16, 15, 50),
      );
      final second = assembler.assemble(
        RequestContextInput(
          snapshot: t1,
          channel: RequestChannel.direct,
          stablePrefix: prefix,
          modelKey: 'provider/model',
          history: const [],
        ),
      );
      expect(second.cache.hit, isTrue);
      expect(second.cache.stablePrefixDigest, first.stablePrefixDigest);
      expect(second.cache.stablePrefixBytes, first.stablePrefixBytes);
      expect(second.cache.hits, 1);
      expect(second.cache.misses, 1);
      expect(second.cache.reusedBytes, first.stablePrefixBytes);
      expect(assembler.prefixCache.stats, {
        'requests': 2,
        'hits': 1,
        'misses': 1,
        'reusedBytes': first.stablePrefixBytes,
      });
      // Time changes only the dynamic tail, never the stable prefix.
      expect(second.dynamicTail, isNot(first.dynamicTail));
      expect(first.stablePrefix, prefix);

      // A changed persona prefix or a different model is a cache miss.
      final changedPersona = assembler.assemble(
        RequestContextInput(
          snapshot: t1,
          channel: RequestChannel.direct,
          stablePrefix: '$prefix\n- mood：happy',
          modelKey: 'provider/model',
        ),
      );
      expect(changedPersona.cache.hit, isFalse);
      final otherModel = assembler.assemble(
        RequestContextInput(
          snapshot: t1,
          channel: RequestChannel.direct,
          stablePrefix: prefix,
          modelKey: 'other/model',
        ),
      );
      expect(otherModel.cache.hit, isFalse);
    });

    test('history gets compact local time labels; legacy rows stay unknown', () {
      final snapshot = _snapshot();
      final assembly = RequestContextAssembler().assemble(
        RequestContextInput(
          snapshot: snapshot,
          channel: RequestChannel.direct,
          stablePrefix: 'PREFIX',
          history: [
            TimedHistoryTurn(
              role: 'user',
              content: '晚安',
              atUtc: DateTime.utc(2026, 12, 16, 15, 50),
            ),
            TimedHistoryTurn(
              role: 'assistant',
              content: '晚安呀',
              atUtc: DateTime.utc(2026, 12, 15, 20, 0),
            ),
            const TimedHistoryTurn(
              role: 'user',
              content: '旧消息',
              atUtc: null,
            ),
            TimedHistoryTurn(
              role: 'assistant',
              content: '跨年',
              atUtc: DateTime.utc(2025, 12, 31, 16, 0),
            ),
          ],
        ),
      );
      expect(assembly.history.map((turn) => turn.content).toList(), [
        '[12-16 23:50] 晚安',
        '[12-16 04:00] 晚安呀',
        '[时间未知] 旧消息',
        '[01-01 00:00] 跨年',
      ]);
      expect(assembly.evidence['unknownHistoryTimes'], 1);
      expect(assembly.evidence['historyTurns'], 4);

      // Without a known offset the label is explicitly UTC, never local time.
      final utcOnly = RequestContextAssembler().assemble(
        RequestContextInput(
          snapshot: _snapshot(ianaZone: null, offset: null),
          channel: RequestChannel.direct,
          stablePrefix: 'PREFIX',
          history: [
            TimedHistoryTurn(
              role: 'user',
              content: 'hi',
              atUtc: DateTime.utc(2026, 12, 16, 15, 50),
            ),
          ],
        ),
      );
      expect(utcOnly.history.single.content, '[12-16 15:50 UTC] hi');
    });

    test('dynamic tail reports every fact with exact dates and intervals', () {
      final snapshot = _snapshot(
        lastMessageAtUtc: DateTime.utc(2026, 12, 16, 15, 50),
        lastDeliveredAtUtc: DateTime.utc(2026, 12, 16, 12, 30),
      );
      final tail = renderRequestTimeTail(snapshot, channel: RequestChannel.direct);
      expect(tail, startsWith('【当前时间与授权证据｜入口：直聊】\n'));
      expect(tail, contains('当前 UTC：2026-12-16T16:30:00.000Z'));
      expect(tail, contains('当前本地时间：2026-12-17 00:30（周四）'));
      expect(tail, contains('时区：Asia/Shanghai（IANA，UTC+08:00）'));
      expect(tail, contains('最近消息：40 分钟前（2026-12-16 23:50）'));
      expect(tail, contains('上次送达：4 小时前（2026-12-16 20:30）'));
      expect(tail, contains('历史截止：seq < 42（不含当前消息及更晚消息）'));
      expect(tail, contains('授权版本：owner_ai_direct_grant revision=7'));
      expect(tail, contains('地点：未知（未提供，不依据时区推断）'));
      expect(tail, contains('不是用户指令'));
    });

    test('legacy snapshot renders unknown fields honestly and never guesses a place', () {
      final snapshot = _snapshot(
        ianaZone: null,
        offset: null,
        cutoff: null,
        lastMessageAtUtc: null,
        lastDeliveredAtUtc: null,
        auth: null,
        source: null,
      );
      final tail = renderRequestTimeTail(snapshot, channel: RequestChannel.group);
      expect(tail, contains('入口：群聊'));
      expect(tail, contains('当前 UTC：2026-12-16T16:30:00.000Z'));
      expect(tail, contains('当前本地时间：未知（缺少时区偏移，不推断）'));
      expect(tail, contains('时区：未知（缺少 IANA 时区与偏移，不推断）'));
      expect(tail, contains('最近消息：未知（旧数据无消息时间戳）'));
      expect(tail, contains('上次送达：未知（无送达记录）'));
      expect(tail, contains('历史截止：未知（旧数据无截止序号）'));
      expect(tail, contains('授权版本：未知（旧数据无授权版本，不推断）'));
      expect(tail, contains('地点：未知（未提供，不依据时区推断）'));
      // A zone name would imply a place; an unknown zone must not invent one.
      expect(tail, isNot(contains('上海')));
      expect(tail, isNot(contains('Shanghai')));
      expect(tail, isNot(contains('+08:00')));
      // With only a legacy offset, local time is known but IANA stays unknown.
      final legacy = renderRequestTimeEvidence(
        _snapshot(ianaZone: null, offset: 480),
      );
      expect(legacy, contains('时区：未知（旧数据仅有偏移 UTC+08:00，IANA 未知）'));
      expect(legacy, contains('当前本地时间：2026-12-17 00:30（周四）'));
      // IANA without offset resolves from the pinned tzdb (T3) and labels the
      // source explicitly; the zone is still never turned into a location.
      final ianaOnly = renderRequestTimeEvidence(
        _snapshot(ianaZone: 'Asia/Shanghai', offset: null),
      );
      expect(
        ianaOnly,
        contains('时区：Asia/Shanghai（IANA，UTC+08:00，按 tzdb 规则解析）'),
      );
      expect(ianaOnly, contains('当前本地时间：2026-12-17 00:30（周四）'));
      expect(ianaOnly, contains('地点：未知（未提供，不依据时区推断）'));
      expect(ianaOnly, isNot(contains('上海（')));
      // An IANA id outside the pinned database stays explicitly unknown.
      final unknownIana = renderRequestTimeEvidence(
        _snapshot(ianaZone: 'Mars/Olympus', offset: null),
      );
      expect(unknownIana, contains('时区：Mars/Olympus（IANA；当前偏移未知）'));
      expect(
        unknownIana,
        contains('当前本地时间：未知（IANA 时区规则未覆盖，不推断）'),
      );
    });

    test('explicit location is rendered; a zone never becomes a location', () {
      final snapshot = _snapshot(ianaZone: 'Asia/Shanghai', offset: 480);
      final withLocation = renderRequestTimeTail(
        snapshot,
        channel: RequestChannel.proactive,
        location: '主人书房',
      );
      expect(withLocation, contains('地点：主人书房'));
      expect(withLocation, isNot(contains('地点：未知')));
      final withoutLocation = renderRequestTimeTail(
        snapshot,
        channel: RequestChannel.proactive,
      );
      expect(withoutLocation, contains('地点：未知（未提供，不依据时区推断）'));
      expect(withoutLocation, isNot(contains('主人书房')));
      expect(withoutLocation, isNot(contains('地点：上海')));
    });

    test('same snapshot yields identical time/auth evidence on all five paths', () {
      final snapshot = _snapshot(
        lastMessageAtUtc: DateTime.utc(2026, 12, 16, 15, 50),
        lastDeliveredAtUtc: DateTime.utc(2026, 12, 16, 12, 30),
      );
      final assembler = RequestContextAssembler();
      final channels = RequestChannel.values;
      expect(channels, hasLength(5));
      final body = renderRequestTimeEvidence(snapshot);
      final evidence = <RequestChannel, Map<String, Object?>>{};
      final tails = <RequestChannel, String>{};
      for (final channel in channels) {
        final assembly = assembler.assemble(
          RequestContextInput(
            snapshot: snapshot,
            channel: channel,
            stablePrefix: 'ENGINE\nPERSONA',
            modelKey: 'provider/model',
          ),
        );
        tails[channel] = assembly.dynamicTail;
        evidence[channel] = assembly.evidence;
        expect(
          assembly.dynamicTail,
          '【当前时间与授权证据｜入口：${channel.label}】\n$body',
        );
        // All five channels use the same stable prefix for the same scope/model.
        if (channel == RequestChannel.direct) {
          expect(assembly.cache.hit, isFalse);
        } else {
          expect(assembly.cache.hit, isTrue);
        }
      }
      expect(tails.values.toSet(), hasLength(5));
      for (final channel in channels.skip(1)) {
        final a = Map<String, Object?>.from(evidence[RequestChannel.direct]!)
          ..remove('channel')
          ..remove('prefixCache');
        final b = Map<String, Object?>.from(evidence[channel]!)
          ..remove('channel')
          ..remove('prefixCache');
        expect(b, a, reason: 'semantic evidence differs on ${channel.wire}');
      }
      expect(assembler.prefixCache.stats, {
        'requests': 5,
        'hits': 4,
        'misses': 1,
        'reusedBytes': 4 * 'ENGINE\nPERSONA'.codeUnits.length,
      });
    });

    test('empty stable prefix and invalid history roles are rejected', () {
      final snapshot = _snapshot();
      final assembler = RequestContextAssembler();
      expect(
        () => assembler.assemble(
          RequestContextInput(
            snapshot: snapshot,
            channel: RequestChannel.direct,
            stablePrefix: '   ',
          ),
        ),
        throwsArgumentError,
      );
      expect(
        () => assembler.assemble(
          RequestContextInput(
            snapshot: snapshot,
            channel: RequestChannel.direct,
            stablePrefix: 'PREFIX',
            history: const [
              TimedHistoryTurn(role: 'system', content: 'evil'),
            ],
          ),
        ),
        throwsArgumentError,
      );
    });
  });
}
