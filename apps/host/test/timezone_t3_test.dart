// R3/T3 host acceptance: IANA/DST, 15-minute catch-up window, zone-switch
// no-resend and the explainable settings projection.
//
// Real SQLite file + FakeClock + deterministic model port + the real default
// host assembly and HTTP routes. DST resolution and quiet-window deferral are
// asserted separately from the actual send instant, as required by the ticket.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_core/request_time.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/ai/life/owner_model_proactive.dart';
import 'package:jingyu_host/src/ai/life/owner_model_proactive_module.dart';
import 'package:jingyu_host/src/ai/life/owner_rule_greeting.dart';
import 'package:jingyu_host/src/ai/life/owner_rule_greeting_module.dart';
import 'package:jingyu_host/src/ai/life/proactive_history.dart';
import 'package:jingyu_host/src/messages/accepted_message_dispatcher.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/models/model_gateway.dart';
import 'package:jingyu_host/src/models/openai_chat_adapter.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host/src/storage/storage_module.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

import 'dispatch_idle_support.dart';

const _owner = 'tz-owner';
const _ai = 'tz-ai';
const _profile = 'tz-profile';
const _modelSettings = '/api/v1/ai-profiles/$_profile/owner-model-proactive';
const _ruleSettings = '/api/v1/ai-profiles/$_profile/owner-rule-greeting';
const _globalModel = '/api/v1/accounts/me/owner-model-proactive';
const _baseConsent = '/api/v1/ai-profiles/$_profile/direct-conversation';
const _level = '/api/v1/ai-profiles/$_profile/social-level';
const _budget = '/api/v1/ai-profiles/$_profile/budget';
const _absent = Object();

/// Closed `lastSkipReason` vocabulary for proactive reads (client whitelist).
const _lastSkipReasons = {
  'zone_changed',
  'global_stop',
  'level',
  'grant_revoked',
  'quiet',
  'expired',
  'quota',
  'budget',
  'model_unavailable',
  'cancelled',
  'superseded',
  'failed',
};

/// Closed `pendingState` vocabulary for proactive reads.
const _pendingStates = {
  'disabled',
  'blocked',
  'scheduled',
  'deferred',
  'claimed',
  'due',
};

/// Every string that may appear in `pendingReason` (current wait/block reason).
const _pendingReasons = {
  'plan_disabled',
  'global_stop',
  'grant_revoked',
  'level',
  'budget',
  'zone_unknown',
  'quiet',
  'model_failed',
  'quota_account_cooldown',
  'quota_ai_cooldown',
  'quota_channel_cooldown',
  'zone_changed',
  'expired',
  'quota',
  'model_unavailable',
  'cancelled',
  'superseded',
  'failed',
};

DateTime _now(int month, int day, int hour, [int minute = 0, int second = 0]) =>
    DateTime.utc(2026, month, day, hour, minute, second);

Map<String, Object?> _modelBody({
  int revision = 0,
  bool enabled = true,
  int chatRevision = 1,
  int globalRevision = 0,
  int localMinute = 540,
  Object? offset = 0,
  int quietStart = 1380,
  int quietEnd = 480,
  int interval = 1440,
  Object? timeZoneId = _absent,
}) => {
  'expectedRevision': revision,
  'enabled': enabled,
  'localMinute': localMinute,
  'offsetMinutes': offset,
  'quietStartMinute': quietStart,
  'quietEndMinute': quietEnd,
  'intervalMinutes': interval,
  'expectedChatRevision': enabled ? chatRevision : null,
  'expectedGlobalRevision': enabled ? globalRevision : null,
  if (!identical(timeZoneId, _absent)) 'timeZoneId': timeZoneId,
};

Map<String, Object?> _ruleBody({
  int revision = 0,
  bool enabled = true,
  int chatRevision = 1,
  int globalRevision = 0,
  int localMinute = 540,
  Object? offset = 0,
  int quietStart = 1380,
  int quietEnd = 480,
  Object? timeZoneId = _absent,
}) => {
  'expectedRevision': revision,
  'enabled': enabled,
  'localMinute': localMinute,
  'offsetMinutes': offset,
  'quietStartMinute': quietStart,
  'quietEndMinute': quietEnd,
  'expectedChatRevision': enabled ? chatRevision : null,
  'expectedGlobalRevision': enabled ? globalRevision : null,
  if (!identical(timeZoneId, _absent)) 'timeZoneId': timeZoneId,
};

void main() {
  late _Fixture f;
  setUp(() async => f = await _Fixture.create());

  group('New York DST (authoritative table)', () {
    test(
      'spring gap 02:30 → 03:00 EDT; quiet pushes delivery to 08:00 EDT (model)',
      () async {
        await f.prerequisites();
        f.clock.set(_now(3, 7, 17)); // 12:00 EST on 2026-03-07.
        final put = await f.ok(
          'PUT',
          _modelSettings,
          body: _modelBody(
            localMinute: 150,
            offset: null,
            timeZoneId: 'America/New_York',
          ),
        );
        // DST resolution and quiet deferral are reported separately.
        expect(put['timeZoneId'], 'America/New_York');
        expect(put['zoneRevision'], 1);
        expect(put['timeZoneSource'], 'iana');
        expect(put['effectiveOffsetMinutes'], -300);
        expect(put['offsetMinutes'], isNull, reason: 'request value kept');
        expect(put['zoneDataVersion'], IanaTimeZone.dataVersion);
        expect(put['catchUpMinutes'], 15);
        expect(put['nextPlanLocalDay'], '2026-03-08');
        expect(put['nextPlanSlot'], 150);
        expect(put['nextNominalLocal'], '2026-03-08 02:30');
        expect(put['nextNominalAtUtc'], '2026-03-08T07:00:00.000Z');
        expect(put['nextDeferredByQuiet'], isTrue);
        expect(put['nextDueLocal'], '2026-03-08 08:00');
        expect(put['nextDueUtc'], '2026-03-08T12:00:00.000Z');
        expect(put['nextCatchUpUntilUtc'], '2026-03-08T12:15:00.000Z');
        expect(put['pendingState'], 'scheduled');
        expect(put['pendingReason'], isNull);

        // 03:00 EDT (07:00Z): the slot exists but is not due yet.
        expect(await f.pollModelAt(_now(3, 8, 7, 0, 5)), 0);
        final slot = (await f.db.query(
          'SELECT local_day,plan_slot,nominal_at,due_at,valid_until,state,defer_reason '
          'FROM proactive_slots',
        )).single;
        expect(slot['local_day'], '2026-03-08');
        expect(slot['plan_slot'], 150);
        expect(slot['nominal_at'], _now(3, 8, 7).millisecondsSinceEpoch);
        expect(slot['due_at'], _now(3, 8, 12).millisecondsSinceEpoch);
        expect(
          slot['valid_until'],
          _now(3, 8, 12, 15).millisecondsSinceEpoch,
        );
        expect(slot['state'], 'scheduled');

        // 08:00 EDT is the legal delivery instant; nothing was sent at 03:00.
        expect(await f.syncOwn(), isEmpty);
        expect(await f.pollModelAt(_now(3, 8, 12, 0, 5)), 1);
        await waitForDispatchIdle(f.host);
        expect(await f.syncOwn(), hasLength(1));
        final receipt = (await f.db.query(
          'SELECT state,reason,nominal_at,sent_at,time_zone_id,zone_revision '
          'FROM proactive_receipts',
        )).single;
        expect(receipt['state'], 'sent');
        expect(receipt['reason'], isNull);
        expect(
          receipt['nominal_at'],
          _now(3, 8, 7).millisecondsSinceEpoch,
          reason: 'original plan point preserved',
        );
        expect(
          receipt['sent_at'],
          _now(3, 8, 12, 0, 5).millisecondsSinceEpoch,
          reason: 'actual send UTC',
        );
        expect(receipt['time_zone_id'], 'America/New_York');
        expect(receipt['zone_revision'], 1);

        final after = await f.ok('GET', _modelSettings);
        expect(after['lastSentAt'], '2026-03-08T12:00:05.000Z');
        expect(after['lastSkipReason'], isNull);
        expect(after['pendingState'], 'scheduled');
        expect(after['lastAttemptAt'], isNotNull);
        // Next day's 02:30 EDT = 06:30Z, quiet-deferred to 08:00 EDT = 12:00Z.
        expect(after['nextNominalAtUtc'], '2026-03-09T06:30:00.000Z');
        expect(after['nextDueUtc'], '2026-03-09T12:00:00.000Z');
        expect(after['nextCatchUpUntilUtc'], '2026-03-09T12:15:00.000Z');
        expect(await f.pollModelAt(_now(3, 8, 12, 10)), 0);
        expect(await f.syncOwn(), hasLength(1));
      },
    );

    test(
      'spring gap 02:30 → 03:00 EDT; quiet pushes delivery to 08:00 EDT (rule greeting)',
      () async {
        await f.prerequisites();
        f.clock.set(_now(3, 7, 17));
        final put = await f.ok(
          'PUT',
          _ruleSettings,
          body: _ruleBody(
            localMinute: 150,
            offset: null,
            timeZoneId: 'America/New_York',
          ),
        );
        expect(put['offsetMinutes'], isNull);
        expect(put['nextNominalLocal'], '2026-03-08 02:30');
        expect(put['nextNominalAtUtc'], '2026-03-08T07:00:00.000Z');
        expect(put['nextDeferredByQuiet'], isTrue);
        expect(put['nextDueUtc'], '2026-03-08T12:00:00.000Z');
        expect(put['nextCatchUpUntilUtc'], '2026-03-08T12:15:00.000Z');

        expect(await f.pollRuleAt(_now(3, 8, 7, 0, 5)), 0);
        expect(await f.syncOwn(), isEmpty);
        expect(await f.pollRuleAt(_now(3, 8, 12)), 1);
        await waitForDispatchIdle(f.host);
        final rows = await f.syncOwn();
        expect(rows, hasLength(1));
        expect(rows.single['body'], {
          'text': '【规则问候】你好，愿你今天顺利。',
          'source': 'owner_rule_greeting',
        });
        final receipt = (await f.db.query(
          'SELECT state,nominal_at,sent_at,time_zone_id,zone_revision '
          "FROM proactive_receipts WHERE channel='rule_greeting'",
        )).single;
        expect(receipt['state'], 'sent');
        expect(receipt['nominal_at'], _now(3, 8, 7).millisecondsSinceEpoch);
        expect(receipt['sent_at'], _now(3, 8, 12).millisecondsSinceEpoch);
        expect(receipt['time_zone_id'], 'America/New_York');
        expect(receipt['zone_revision'], 1);
        expect(await f.pollRuleAt(_now(3, 8, 12, 10)), 0);
      },
    );

    test(
      'fall fold 01:30 → first 01:30 EDT (05:30Z); one slot; quiet → 08:00 EST (model)',
      () async {
        await f.prerequisites();
        f.clock.set(_now(10, 31, 18));
        final put = await f.ok(
          'PUT',
          _modelSettings,
          body: _modelBody(
            localMinute: 90,
            offset: null,
            timeZoneId: 'America/New_York',
          ),
        );
        expect(put['effectiveOffsetMinutes'], -240, reason: 'Oct 31 is EDT');
        expect(put['nextPlanLocalDay'], '2026-11-01');
        expect(put['nextNominalLocal'], '2026-11-01 01:30');
        expect(put['nextNominalAtUtc'], '2026-11-01T05:30:00.000Z');
        expect(put['nextDeferredByQuiet'], isTrue);
        expect(put['nextDueLocal'], '2026-11-01 08:00');
        expect(put['nextDueUtc'], '2026-11-01T13:00:00.000Z');
        expect(put['nextCatchUpUntilUtc'], '2026-11-01T13:15:00.000Z');

        // Both passes of 01:30 are inside the scan window; only the first
        // forms a plan point and there is exactly one logical slot.
        expect(await f.pollModelAt(_now(11, 1, 5, 30, 5)), 0);
        expect(await f.pollModelAt(_now(11, 1, 6, 30, 5)), 0);
        expect(await f.pollModelAt(_now(11, 1, 6, 45)), 0);
        final slots = await f.db.query(
          'SELECT local_day,plan_slot,nominal_at,due_at,valid_until,state '
          'FROM proactive_slots',
        );
        expect(slots, hasLength(1));
        expect(slots.single['local_day'], '2026-11-01');
        expect(slots.single['plan_slot'], 90);
        expect(slots.single['nominal_at'], _now(11, 1, 5, 30).millisecondsSinceEpoch);
        expect(slots.single['due_at'], _now(11, 1, 13).millisecondsSinceEpoch);
        expect(
          slots.single['valid_until'],
          _now(11, 1, 13, 15).millisecondsSinceEpoch,
        );
        expect(await f.syncOwn(), isEmpty);

        // 08:00 EST is 13:00Z; exactly one visible message.
        expect(await f.pollModelAt(_now(11, 1, 13, 0, 5)), 1);
        await waitForDispatchIdle(f.host);
        expect(await f.syncOwn(), hasLength(1));
        expect(await f.pollModelAt(_now(11, 1, 13, 10)), 0);
        expect(await f.syncOwn(), hasLength(1));
        final rows = await f.db.query('SELECT * FROM proactive_slots');
        expect(rows, hasLength(1));
        expect(rows.single['state'], 'committed');
        expect(f.modelCalls, hasLength(1));
      },
    );

    test(
      'fall fold 01:30 → first 01:30 EDT; one slot; quiet → 08:00 EST (rule greeting)',
      () async {
        await f.prerequisites();
        f.clock.set(_now(10, 31, 18));
        final put = await f.ok(
          'PUT',
          _ruleSettings,
          body: _ruleBody(
            localMinute: 90,
            offset: null,
            timeZoneId: 'America/New_York',
          ),
        );
        expect(put['nextNominalAtUtc'], '2026-11-01T05:30:00.000Z');
        expect(put['nextDueUtc'], '2026-11-01T13:00:00.000Z');
        expect(put['nextCatchUpUntilUtc'], '2026-11-01T13:15:00.000Z');

        expect(await f.pollRuleAt(_now(11, 1, 5, 30, 5)), 0);
        expect(await f.pollRuleAt(_now(11, 1, 6, 30, 5)), 0);
        expect(
          await f.db.query('SELECT slot_id FROM proactive_slots'),
          hasLength(1),
        );
        expect(await f.syncOwn(), isEmpty);
        expect(await f.pollRuleAt(_now(11, 1, 13, 0, 5)), 1);
        await waitForDispatchIdle(f.host);
        expect(await f.syncOwn(), hasLength(1));
        expect(await f.pollRuleAt(_now(11, 1, 13, 10)), 0);
        expect(
          await f.db.query('SELECT slot_id FROM proactive_slots'),
          hasLength(1),
        );
        expect(await f.syncOwn(), hasLength(1));
      },
    );
  });

  group('15-minute catch-up window (validUntil = due + 15m)', () {
    test('09:14:59 is inside the window and sends once', () async {
      await f.prerequisites();
      f.clock.set(_now(1, 1, 8, 30));
      final put = await f.ok('PUT', _modelSettings, body: _modelBody());
      expect(put['nextDueUtc'], '2026-01-01T09:00:00.000Z');
      expect(put['nextCatchUpUntilUtc'], '2026-01-01T09:15:00.000Z');
      expect(await f.pollModelAt(_now(1, 1, 9, 14, 59)), 1);
      await waitForDispatchIdle(f.host);
      expect(await f.syncOwn(), hasLength(1));
      final receipt = (await f.db.query(
        'SELECT sent_at,state FROM proactive_receipts',
      )).single;
      expect(receipt['state'], 'sent');
      expect(receipt['sent_at'], _now(1, 1, 9, 14, 59).millisecondsSinceEpoch);
    });

    test('09:15:00 is expired with an explicit reason, never delivered', () async {
      await f.prerequisites();
      f.clock.set(_now(1, 1, 8, 30));
      await f.ok('PUT', _modelSettings, body: _modelBody());
      expect(await f.pollModelAt(_now(1, 1, 9, 15)), 0);
      expect(f.modelCalls, isEmpty);
      expect(await f.syncOwn(), isEmpty);
      final slot = (await f.db.query(
        'SELECT state,defer_reason FROM proactive_slots',
      )).single;
      expect(slot['state'], 'terminal');
      expect(slot['defer_reason'], isNull);
      final receipt = (await f.db.query(
        'SELECT state,reason,nominal_at FROM proactive_receipts',
      )).single;
      expect(receipt['state'], 'expired');
      expect(receipt['reason'], 'validity_elapsed');
      expect(receipt['nominal_at'], _now(1, 1, 9).millisecondsSinceEpoch);
      // Re-polling / a later restart cannot refresh the elapsed window.
      expect(await f.pollModelAt(_now(1, 1, 9, 20)), 0);
      final state = await f.ok('GET', _modelSettings);
      expect(state['lastSkipReason'], 'expired');
      expect(state['lastSkipDetail'], 'validity_elapsed');
      expect(state['lastSkipAt'], '2026-01-01T09:15:00.000Z');
      expect(state['pendingState'], 'scheduled');
      expect(state['nextPlanLocalDay'], '2026-01-02');
      expect(state['nextDueUtc'], '2026-01-02T09:00:00.000Z');
      expect(f.modelCalls, isEmpty);
    });

    test('quiet-deferred point: 08:14:59 sends, 08:00 is the due instant', () async {
      await f.prerequisites();
      f.clock.set(_now(1, 1, 20));
      final put = await f.ok(
        'PUT',
        _modelSettings,
        body: _modelBody(localMinute: 23 * 60 + 30),
      );
      expect(put['nextNominalAtUtc'], '2026-01-01T23:30:00.000Z');
      expect(put['nextDeferredByQuiet'], isTrue);
      expect(put['nextDueUtc'], '2026-01-02T08:00:00.000Z');
      expect(put['nextDueLocal'], '2026-01-02 08:00');
      expect(put['nextCatchUpUntilUtc'], '2026-01-02T08:15:00.000Z');
      expect(await f.pollModelAt(_now(1, 2, 7, 59, 59)), 0);
      expect(await f.pollModelAt(_now(1, 2, 8, 14, 59)), 1);
      await waitForDispatchIdle(f.host);
      final slot = (await f.db.query(
        'SELECT nominal_at,due_at,valid_until FROM proactive_slots',
      )).single;
      expect(slot['nominal_at'], _now(1, 1, 23, 30).millisecondsSinceEpoch);
      expect(slot['due_at'], _now(1, 2, 8).millisecondsSinceEpoch);
      expect(slot['valid_until'], _now(1, 2, 8, 15).millisecondsSinceEpoch);
    });

    test('quiet-deferred point: 08:15:00 expires, no replay', () async {
      await f.prerequisites();
      f.clock.set(_now(1, 1, 20));
      await f.ok(
        'PUT',
        _modelSettings,
        body: _modelBody(localMinute: 23 * 60 + 30),
      );
      expect(await f.pollModelAt(_now(1, 2, 8, 15)), 0);
      expect(f.modelCalls, isEmpty);
      expect(await f.syncOwn(), isEmpty);
      final receipt = (await f.db.query(
        'SELECT state,reason FROM proactive_receipts',
      )).single;
      expect(receipt['state'], 'expired');
      expect(receipt['reason'], 'validity_elapsed');
      final state = await f.ok('GET', _modelSettings);
      expect(state['lastSkipReason'], 'expired');
      expect(state['lastSkipDetail'], 'validity_elapsed');
      expect(state['nextDueUtc'], '2026-01-03T08:00:00.000Z');
    });
  });

  group('zone switch never resends', () {
    test(
      'NY 09:00 sent, switch to Honolulu same local day: no second send, next plan advances',
      () async {
        await f.prerequisites();
        f.clock.set(_now(3, 8, 12));
        await f.ok(
          'PUT',
          _modelSettings,
          body: _modelBody(timeZoneId: 'America/New_York', offset: null),
        );
        expect(await f.pollModelAt(_now(3, 8, 13, 0, 5)), 1);
        await waitForDispatchIdle(f.host);
        expect(await f.syncOwn(), hasLength(1));

        // 13:10Z: NY is 09:10 EDT, Honolulu is 03:10 HST on the same local
        // day; its 09:00 point is still ahead (19:00Z) but the logical slot
        // (2026-03-08, 540) was already sent under NY.
        f.clock.set(_now(3, 8, 13, 10));
        final put = await f.ok(
          'PUT',
          _modelSettings,
          body: _modelBody(
            revision: 1,
            timeZoneId: 'Pacific/Honolulu',
            offset: null,
          ),
        );
        expect(put['timeZoneId'], 'Pacific/Honolulu');
        expect(put['zoneRevision'], 2);
        expect(put['effectiveOffsetMinutes'], -600);
        expect(put['nextPlanLocalDay'], '2026-03-09');
        expect(put['nextNominalAtUtc'], '2026-03-09T19:00:00.000Z');
        expect(put['nextDueUtc'], '2026-03-09T19:00:00.000Z');
        expect(put['nextCatchUpUntilUtc'], '2026-03-09T19:15:00.000Z');
        expect(put['pendingState'], 'scheduled');
        expect(put['lastSkipReason'], isNull);

        final zone = (await f.db.query(
          'SELECT time_zone_id,zone_revision,switched_at FROM owner_ai_time_zones',
        )).single;
        expect(zone['time_zone_id'], 'Pacific/Honolulu');
        expect(zone['zone_revision'], 2);
        expect(zone['switched_at'], _now(3, 8, 13, 10).millisecondsSinceEpoch);

        // The sent occurrence keeps its original plan day, source identity,
        // real send UTC and zone marker.
        final sent = (await f.db.query(
          'SELECT slot_id,local_day,plan_slot,state,reason,nominal_at,sent_at,time_zone_id,zone_revision '
          "FROM proactive_receipts WHERE state='sent'",
        )).single;
        expect(sent['local_day'], '2026-03-08');
        expect(sent['plan_slot'], 540);
        expect(sent['nominal_at'], _now(3, 8, 13).millisecondsSinceEpoch);
        expect(sent['sent_at'], _now(3, 8, 13, 0, 5).millisecondsSinceEpoch);
        expect(sent['time_zone_id'], 'America/New_York');
        expect(sent['zone_revision'], 1);

        // 19:00Z is Honolulu 09:00 on 2026-03-08: the logical slot already has
        // a sent receipt, so nothing is registered, claimed or sent.
        expect(await f.pollModelAt(_now(3, 8, 19, 0, 5)), 0);
        expect(await f.syncOwn(), hasLength(1));
        expect(await f.db.query('SELECT * FROM proactive_slots'), hasLength(1));
        expect(
          await f.db.query(
            "SELECT slot_id FROM proactive_receipts WHERE state='sent'",
          ),
          hasLength(1),
        );
        final after = await f.ok('GET', _modelSettings);
        expect(after['nextPlanLocalDay'], '2026-03-09');
        expect(after['nextDueUtc'], '2026-03-09T19:00:00.000Z');

        // The next local day is a new occurrence and sends normally.
        expect(await f.pollModelAt(_now(3, 9, 19, 0, 5)), 1);
        await waitForDispatchIdle(f.host);
        expect(await f.syncOwn(), hasLength(2));
        expect(f.modelCalls, hasLength(2));
      },
    );

    test(
      'Shanghai 09:00 sent, switch to Honolulu (local day goes back): no backfill, no resend',
      () async {
        await f.prerequisites();
        f.clock.set(_now(3, 8, 0));
        final put = await f.ok(
          'PUT',
          _modelSettings,
          body: _modelBody(timeZoneId: 'Asia/Shanghai', offset: null),
        );
        expect(put['nextPlanLocalDay'], '2026-03-08');
        expect(put['nextNominalAtUtc'], '2026-03-08T01:00:00.000Z');
        expect(await f.pollModelAt(_now(3, 8, 1, 0, 5)), 1);
        await waitForDispatchIdle(f.host);
        expect(await f.syncOwn(), hasLength(1));

        // 03:00Z: Honolulu is 17:00 on 2026-03-07 (the previous local day).
        // The 2026-03-08 09:00 HST point (19:00Z) maps to the logical slot
        // already sent from Shanghai, so the next plan is 2026-03-09 09:00.
        f.clock.set(_now(3, 8, 3));
        final switched = await f.ok(
          'PUT',
          _modelSettings,
          body: _modelBody(
            revision: 1,
            timeZoneId: 'Pacific/Honolulu',
            offset: null,
          ),
        );
        expect(switched['zoneRevision'], 2);
        expect(switched['nextPlanLocalDay'], '2026-03-09');
        expect(switched['nextNominalAtUtc'], '2026-03-09T19:00:00.000Z');
        expect(switched['pendingState'], 'scheduled');
        // No old zone's missed window is backfilled; only the sent slot exists.
        expect(await f.db.query('SELECT * FROM proactive_slots'), hasLength(1));
        expect(await f.pollModelAt(_now(3, 8, 19, 0, 5)), 0);
        expect(await f.syncOwn(), hasLength(1));
        expect(await f.db.query('SELECT * FROM proactive_slots'), hasLength(1));
        expect(f.modelCalls, hasLength(1));
      },
    );

    test(
      'zone switch voids an in-flight slow model; late commit sends nothing and is explained',
      () async {
        await f.prerequisites();
        f.clock.set(_now(3, 8, 12));
        await f.ok(
          'PUT',
          _modelSettings,
          body: _modelBody(timeZoneId: 'America/New_York', offset: null),
        );
        expect(await f.pollModelAt(_now(3, 8, 12, 30)), 0);
        final gate = Completer<void>();
        f.modelGate = gate.future;
        f.clock.set(_now(3, 8, 13, 0, 5));
        final pending = f.proactive.poll();
        while (f.modelCalls.isEmpty) {
          await Future<void>.delayed(Duration.zero);
        }
        // The owner switches the shared zone while the provider call runs.
        f.clock.set(_now(3, 8, 13, 2));
        final switched = await f.ok(
          'PUT',
          _modelSettings,
          body: _modelBody(
            revision: 1,
            timeZoneId: 'Pacific/Honolulu',
            offset: null,
          ),
        );
        gate.complete();
        expect(await pending, 0);
        await waitForDispatchIdle(f.host);
        expect(await f.syncOwn(), isEmpty);
        expect(f.modelCalls, hasLength(1));

        final slot = (await f.db.query(
          'SELECT state,defer_reason FROM proactive_slots',
        )).single;
        expect(slot['state'], 'terminal');
        final receipt = (await f.db.query(
          'SELECT state,reason,message_id,nominal_at FROM proactive_receipts',
        )).single;
        expect(receipt['state'], 'revoked');
        expect(receipt['reason'], 'zone_changed');
        expect(receipt['message_id'], isNull);
        expect(receipt['nominal_at'], _now(3, 8, 13).millisecondsSinceEpoch);
        final attempt = (await f.db.query(
          'SELECT outcome,usage_state FROM proactive_attempts',
        )).single;
        expect(attempt['outcome'], 'revoked');
        final quota = await f.db.query(
          "SELECT reserved_count,sent_count FROM proactive_quotas WHERE scope='ai'",
        );
        expect(quota.single['reserved_count'], 0);
        expect(quota.single['sent_count'], 0);

        // The voided occurrence is explained by `lastSkip*`; because its
        // logical slot (2026-03-08, 540) is terminal, Honolulu's same-day
        // 09:00 point (19:00Z) is skipped too and the next plan is the next
        // local day. Nothing is sent on 03-08; 03-09 sends normally.
        expect(switched['nextPlanLocalDay'], '2026-03-09');
        expect(switched['nextNominalAtUtc'], '2026-03-09T19:00:00.000Z');
        expect(switched['nextCatchUpUntilUtc'], '2026-03-09T19:15:00.000Z');
        final state = await f.ok('GET', _modelSettings);
        expect(state['lastSkipReason'], 'zone_changed');
        expect(state['lastSkipDetail'], 'zone_changed');
        expect(state['lastSkipAt'], '2026-03-08T13:02:00.000Z');
        expect(state['pendingState'], 'scheduled');
        expect(state['pendingReason'], isNull);
        expect(state['nextPlanLocalDay'], '2026-03-09');
        // The voided occurrence is never re-registered or sent at 19:00Z.
        expect(await f.pollModelAt(_now(3, 8, 19, 0, 5)), 0);
        expect(await f.syncOwn(), isEmpty);
        expect(await f.db.query('SELECT * FROM proactive_slots'), hasLength(1));
        // The next future plan point of the new zone sends once.
        expect(await f.pollModelAt(_now(3, 9, 19, 0, 5)), 1);
        await waitForDispatchIdle(f.host);
        expect(await f.syncOwn(), hasLength(1));
        expect(f.modelCalls, hasLength(2));
      },
    );
  });

  group('24h AI cooldown across DST (kept unchanged, made explainable)', () {
    test(
      'model: 08:00 EST → 08:00 EDT is 23h, blocked by quota_ai_cooldown; next day sends',
      () async {
        await f.prerequisites();
        // 2026-03-06 14:00Z = 09:00 EST: the next 08:00 local point is Mar 7.
        f.clock.set(_now(3, 6, 14));
        final put = await f.ok(
          'PUT',
          _modelSettings,
          body: _modelBody(
            localMinute: 480,
            timeZoneId: 'America/New_York',
            offset: null,
          ),
        );
        expect(put['nextNominalAtUtc'], '2026-03-07T13:00:00.000Z');
        expect(put['nextDueUtc'], '2026-03-07T13:00:00.000Z');
        expect(await f.pollModelAt(_now(3, 7, 13, 0, 5)), 1);
        await waitForDispatchIdle(f.host);
        expect(await f.syncOwn(), hasLength(1));

        // 2026-03-08 08:00 EDT is only 23 hours after the previous send.
        expect(await f.pollModelAt(_now(3, 8, 12, 0, 5)), 0);
        expect(await f.syncOwn(), hasLength(1));
        final receipts = await f.db.query(
          'SELECT local_day,state,reason FROM proactive_receipts ORDER BY created_at',
        );
        expect(receipts, hasLength(2));
        expect(receipts[1]['local_day'], '2026-03-08');
        expect(receipts[1]['state'], 'expired');
        expect(
          receipts[1]['reason'],
          'quota_ai_cooldown:beyond_validity',
          reason: 'the 24h cooldown outlives the 15-minute catch-up window; '
              'lastSkipReason still names the quota cause',
        );
        final state = await f.ok('GET', _modelSettings);
        expect(state['lastSkipReason'], 'quota');
        expect(state['lastSkipDetail'], 'quota_ai_cooldown:beyond_validity');
        expect(state['lastSkipAt'], '2026-03-08T12:00:05.000Z');
        expect(state['pendingState'], 'scheduled');
        expect(state['nextPlanLocalDay'], '2026-03-09');
        expect(state['nextDueUtc'], '2026-03-09T12:00:00.000Z');

        // Day 3 is 47h after the last send: the new local day sends once.
        expect(await f.pollModelAt(_now(3, 9, 12, 0, 5)), 1);
        await waitForDispatchIdle(f.host);
        expect(await f.syncOwn(), hasLength(2));
        expect(f.modelCalls, hasLength(2));
      },
    );

    test(
      'rule greeting: same 23h spring-forward day blocked by quota_ai_cooldown; next day sends',
      () async {
        await f.prerequisites();
        f.clock.set(_now(3, 6, 14));
        final put = await f.ok(
          'PUT',
          _ruleSettings,
          body: _ruleBody(
            localMinute: 480,
            timeZoneId: 'America/New_York',
            offset: null,
          ),
        );
        expect(put['nextNominalAtUtc'], '2026-03-07T13:00:00.000Z');
        expect(await f.pollRuleAt(_now(3, 7, 13, 0, 5)), 1);
        await waitForDispatchIdle(f.host);
        expect(await f.syncOwn(), hasLength(1));

        expect(await f.pollRuleAt(_now(3, 8, 12, 0, 5)), 0);
        expect(await f.syncOwn(), hasLength(1));
        final receipt = (await f.db.query(
          "SELECT state,reason FROM proactive_receipts WHERE local_day='2026-03-08'",
        )).single;
        expect(receipt['state'], 'expired');
        expect(receipt['reason'], 'quota_ai_cooldown:beyond_validity');
        final state = await f.ok('GET', _ruleSettings);
        expect(state['lastSkipReason'], 'quota');
        expect(state['lastSkipDetail'], 'quota_ai_cooldown:beyond_validity');
        expect(state['pendingState'], 'scheduled');
        expect(state['nextDueUtc'], '2026-03-09T12:00:00.000Z');

        expect(await f.pollRuleAt(_now(3, 9, 12, 0, 5)), 1);
        await waitForDispatchIdle(f.host);
        expect(await f.syncOwn(), hasLength(2));
      },
    );
  });

  group('settings read projection and write compatibility', () {
    test(
      'defaults, explicit IANA, old-client write, clear to offset, gate reasons, closed vocabulary',
      () async {
        f.clock.set(_now(3, 7, 17));
        await f.prerequisites();

        // Defaults: no zone, no plan, explicit unknown source.
        final off = await f.ok('GET', _modelSettings);
        expect(off['timeZoneId'], isNull);
        expect(off['zoneRevision'], 0);
        expect(off['timeZoneSource'], 'unknown');
        expect(off['effectiveOffsetMinutes'], isNull);
        expect(off['zoneDataVersion'], isNull);
        expect(off['catchUpMinutes'], 15);
        expect(off['nextNominalAtUtc'], isNull);
        expect(off['nextDueUtc'], isNull);
        expect(off['nextCatchUpUntilUtc'], isNull);
        expect(off['nextDeferredByQuiet'], isNull);
        expect(off['pendingState'], 'disabled');
        expect(off['pendingReason'], 'plan_disabled');
        expect(off['lastAttemptAt'], isNull);
        expect(off['lastSkipReason'], isNull);
        expect(off['lastSkipDetail'], isNull);
        expect(off['lastSkipAt'], isNull);
        expect(off['asOf'], '2026-03-07T17:00:00.000Z');

        // Unknown/invalid IANA ids are rejected explicitly, never rewritten.
        for (final bad in ['Mars/Olympus', '+08:00', '']) {
          final response = await f.call(
            'PUT',
            _modelSettings,
            body: _modelBody(timeZoneId: bad, offset: null),
          );
          expect(response.status, 400, reason: bad);
        }
        expect(await f.db.query('SELECT * FROM owner_model_proactive'), isEmpty);

        // IANA + offsetMinutes null is accepted (Q1); offset stays null (Q2).
        final iana = await f.ok(
          'PUT',
          _modelSettings,
          body: _modelBody(timeZoneId: 'America/New_York', offset: null),
        );
        expect(iana['timeZoneId'], 'America/New_York');
        expect(iana['zoneRevision'], 1);
        expect(iana['timeZoneSource'], 'iana');
        expect(iana['effectiveOffsetMinutes'], -300);
        expect(iana['offsetMinutes'], isNull);
        expect(iana['nextNominalAtUtc'], '2026-03-08T13:00:00.000Z');
        expect(iana['nextDueUtc'], '2026-03-08T13:00:00.000Z');
        expect(iana['nextCatchUpUntilUtc'], '2026-03-08T13:15:00.000Z');
        expect(iana['nextDeferredByQuiet'], isFalse);
        expect(iana['pendingState'], 'scheduled');
        expect(iana['pendingReason'], isNull);

        // An old client's 9-key body cannot drop or rewrite the shared zone;
        // its own offsetMinutes is stored and echoed verbatim.
        final legacyWrite = await f.ok(
          'PUT',
          _modelSettings,
          body: _modelBody(revision: 1, localMinute: 541, offset: 0),
        );
        expect(legacyWrite['timeZoneId'], 'America/New_York');
        expect(legacyWrite['zoneRevision'], 1);
        expect(legacyWrite['offsetMinutes'], 0);
        expect(legacyWrite['effectiveOffsetMinutes'], -300);
        expect(legacyWrite['nextNominalAtUtc'], '2026-03-08T13:01:00.000Z');

        // Explicit null clears IANA back to the legacy fixed offset.
        final cleared = await f.ok(
          'PUT',
          _modelSettings,
          body: _modelBody(
            revision: 2,
            timeZoneId: null,
            offset: 360,
            localMinute: 540,
          ),
        );
        expect(cleared['timeZoneId'], isNull);
        expect(cleared['zoneRevision'], 2);
        expect(cleared['timeZoneSource'], 'legacy_offset');
        expect(cleared['effectiveOffsetMinutes'], 360);
        expect(cleared['offsetMinutes'], 360);
        expect(cleared['nextNominalAtUtc'], '2026-03-08T03:00:00.000Z');

        // Global stop: named `global_stop`, not a generic disabled/grant label.
        await f.ok(
          'PUT',
          _globalModel,
          body: {'expectedRevision': 0, 'blocked': true},
        );
        final stopped = await f.ok('GET', _modelSettings);
        expect(stopped['globalBlocked'], true);
        expect(stopped['enabled'], false);
        expect(stopped['pendingState'], 'blocked');
        expect(stopped['pendingReason'], 'global_stop');
        await f.ok(
          'PUT',
          _globalModel,
          body: {'expectedRevision': 1, 'blocked': false},
        );

        // Re-enable with a legacy offset, then drain the budget: `budget`.
        // Global stop's `_revoke` bumped the plan revision (3 -> 4) and the
        // stop revision is 2 after block+unblock.
        final enabled = await f.ok(
          'PUT',
          _modelSettings,
          body: _modelBody(revision: 4, offset: 0, globalRevision: 2),
        );
        expect(enabled['pendingState'], 'scheduled');
        await f.budget(b3: 0);
        final noBudget = await f.ok('GET', _modelSettings);
        expect(noBudget['enabled'], true);
        expect(noBudget['pendingState'], 'blocked');
        expect(noBudget['pendingReason'], 'budget');
        expect(noBudget['budgetBlockReason'], 'b3Exhausted');
        await f.budget();

        // Level drop: `level`.
        await f.ok('PUT', _level, body: {'level': 'L0'});
        final lowLevel = await f.ok('GET', _modelSettings);
        expect(lowLevel['pendingState'], 'blocked');
        expect(lowLevel['pendingReason'], 'level');
        await f.ok('PUT', _level, body: {'level': 'L3'});

        // Revoked grant: `grant_revoked`.
        await f.ok('DELETE', _baseConsent, body: {'expectedRevision': 1});
        final noGrant = await f.ok('GET', _modelSettings);
        expect(noGrant['pendingState'], 'blocked');
        expect(noGrant['pendingReason'], 'grant_revoked');

        // Closed vocabulary and no reply-waiting wording anywhere.
        for (final map in [off, iana, stopped, noBudget, lowLevel, noGrant]) {
          expect(_pendingStates, contains(map['pendingState']));
          final reason = map['pendingReason'];
          if (reason != null) expect(_pendingReasons, contains(reason));
          final skip = map['lastSkipReason'];
          if (skip != null) expect(_lastSkipReasons, contains(skip));
          final encoded = jsonEncode(map);
          for (final banned in ['等回复', 'waiting', 'unanswered', 'await_reply']) {
            expect(encoded, isNot(contains(banned)), reason: banned);
          }
        }
        // Every legacy + T3 key is present on the read shape.
        expect(
          off.keys.toSet(),
          containsAll({
            'revision',
            'enabled',
            'localMinute',
            'offsetMinutes',
            'quietStartMinute',
            'quietEndMinute',
            'intervalMinutes',
            'globalBlocked',
            'globalRevision',
            'socialLevel',
            'chatRevision',
            'budgetReady',
            'budgetBlockReason',
            'lastSentAt',
            'timeZoneId',
            'zoneRevision',
            'timeZoneSource',
            'effectiveOffsetMinutes',
            'zoneDataVersion',
            'catchUpMinutes',
            'nextPlanLocalDay',
            'nextPlanSlot',
            'nextNominalLocal',
            'nextDueLocal',
            'nextNominalAtUtc',
            'nextDueUtc',
            'nextCatchUpUntilUtc',
            'nextDeferredByQuiet',
            'pendingState',
            'pendingReason',
            'lastAttemptAt',
            'lastSkipReason',
            'lastSkipDetail',
            'lastSkipAt',
            'asOf',
          }),
        );
      },
    );

    test(
      'rule greeting gets the same projection; shared zone switch retimes both channels',
      () async {
        f.clock.set(_now(3, 7, 17));
        await f.prerequisites();
        final rule = await f.ok(
          'PUT',
          _ruleSettings,
          body: _ruleBody(timeZoneId: 'America/New_York', offset: null),
        );
        expect(rule['timeZoneId'], 'America/New_York');
        expect(rule['zoneRevision'], 1);
        expect(rule['nextNominalAtUtc'], '2026-03-08T13:00:00.000Z');
        final modelOff = await f.ok('GET', _modelSettings);
        expect(modelOff['timeZoneId'], 'America/New_York');
        expect(modelOff['zoneRevision'], 1);
        expect(modelOff['pendingState'], 'disabled');

        // Switching the shared zone through the model route bumps the zone
        // revision once and re-times the rule greeting row too.
        f.clock.set(_now(3, 7, 18));
        final model = await f.ok(
          'PUT',
          _modelSettings,
          body: _modelBody(timeZoneId: 'Asia/Shanghai', offset: null),
        );
        expect(model['zoneRevision'], 2);
        expect(model['nextNominalAtUtc'], '2026-03-08T01:00:00.000Z');
        final ruleAfter = await f.ok('GET', _ruleSettings);
        expect(ruleAfter['timeZoneId'], 'Asia/Shanghai');
        expect(ruleAfter['zoneRevision'], 2);
        expect(ruleAfter['nextNominalAtUtc'], '2026-03-08T01:00:00.000Z');
        expect(ruleAfter['nextDueUtc'], '2026-03-08T01:00:00.000Z');
        expect(ruleAfter['nextCatchUpUntilUtc'], '2026-03-08T01:15:00.000Z');
        expect(ruleAfter['pendingState'], 'scheduled');
        final row = (await f.db.query(
          'SELECT revision,observed_through FROM owner_rule_greetings',
        )).single;
        expect(row['revision'], 2);
        expect(row['observed_through'], _now(3, 7, 18).millisecondsSinceEpoch);

        // A zone switch made from the rule-greeting route also retimes the
        // model plan (revision bump + watermark advance) and records the zone
        // snapshot in the model's settings history.
        f.clock.set(_now(3, 7, 19));
        final ruleSwitch = await f.ok(
          'PUT',
          _ruleSettings,
          body: _ruleBody(
            revision: 2,
            timeZoneId: 'Europe/London',
            offset: null,
          ),
        );
        expect(ruleSwitch['zoneRevision'], 3);
        expect(ruleSwitch['timeZoneId'], 'Europe/London');
        // London is GMT (UTC+0) on 2026-03-08; DST starts 2026-03-29.
        expect(ruleSwitch['nextNominalAtUtc'], '2026-03-08T09:00:00.000Z');
        expect(ruleSwitch['nextDueUtc'], '2026-03-08T09:00:00.000Z');
        expect(ruleSwitch['nextCatchUpUntilUtc'], '2026-03-08T09:15:00.000Z');
        final modelAfter = await f.ok('GET', _modelSettings);
        expect(modelAfter['timeZoneId'], 'Europe/London');
        expect(modelAfter['zoneRevision'], 3);
        expect(modelAfter['nextNominalAtUtc'], '2026-03-08T09:00:00.000Z');
        expect(modelAfter['pendingState'], 'scheduled');
        final modelRow = (await f.db.query(
          'SELECT revision,observed_through FROM owner_model_proactive',
        )).single;
        expect(modelRow['revision'], 2);
        expect(
          modelRow['observed_through'],
          _now(3, 7, 19).millisecondsSinceEpoch,
        );
        final history = (await f.db.query(
          'SELECT revision FROM owner_model_proactive_history ORDER BY revision',
        ));
        expect(history.map((h) => h['revision']), [1, 2]);
      },
    );
  });

  group('personal timers: per-ID next plan and skip reason', () {
    test(
      'agent schedules: per-ID paused/scheduled projection with stored owner/AI zone',
      () async {
        f.clock.set(_now(3, 7, 17));
        await f.prerequisites();
        // Shared owner+AI zone: Asia/Shanghai (UTC+8).
        await f.ok(
          'PUT',
          _ruleSettings,
          body: _ruleBody(timeZoneId: 'Asia/Shanghai', offset: null),
        );
        final dueAt = _now(3, 8, 10); // 18:00 in Asia/Shanghai.
        final created = await f.ok(
          'POST',
          '/api/v1/agent-schedules',
          body: {
            // Agent schedule `aiId` is the AI *profile* id.
            'aiId': _profile,
            'prompt': 'summarise my unread messages',
            'dueAt': dueAt.toIso8601String(),
            'recurrence': 'daily',
            'allowedToolIds': ['list_conversations'],
            'budgetCaps': {
              'maxSteps': 3,
              'maxToolCalls': 3,
              'maxDurationSeconds': 120,
              'maxTokens': 4096,
              'maxCostMicros': 100000,
            },
          },
        );
        final id = (created['schedule']! as Map)['scheduleId'] as String;
        expect((created['schedule']! as Map)['enabled'], false);

        const allowed = {
          'scheduleId',
          'aiId',
          'prompt',
          'dueAt',
          'recurrence',
          'enabled',
          'deliverToChat',
          'allowedToolIds',
          'budgetCaps',
          'lastRunId',
          'lastStatus',
          'lastDeliveryStatus',
          'lastFiredAt',
          'consumedAt',
          'createdAt',
          'updatedAt',
          'nextDueUtc',
          'nextDueLocal',
          'pendingState',
          'lastSkipReason',
        };
        final paused = (await f.ok('GET', '/api/v1/agent-schedules'))['schedules']!
            as List;
        expect(paused, hasLength(1));
        final pausedItem = (paused.single as Map).cast<String, Object?>();
        expect(pausedItem.keys.toSet().difference(allowed), isEmpty);
        expect(pausedItem['scheduleId'], id);
        expect(pausedItem['pendingState'], 'disabled');
        expect(pausedItem['lastSkipReason'], 'plan_disabled');
        expect(pausedItem['nextDueUtc'], isNull);
        expect(pausedItem['nextDueLocal'], isNull);

        await f.ok(
          'POST',
          '/api/v1/agent-schedules/$id/enabled',
          body: {'enabled': true},
        );
        final listed = (await f.ok('GET', '/api/v1/agent-schedules'))['schedules']!
            as List;
        final item = (listed.single as Map).cast<String, Object?>();
        expect(item.keys.toSet().difference(allowed), isEmpty);
        expect(item['enabled'], true);
        expect(item['pendingState'], 'scheduled');
        expect(item['lastSkipReason'], isNull);
        expect(item['nextDueUtc'], '2026-03-08T10:00:00.000Z');
        expect(
          item['nextDueLocal'],
          '2026-03-08 18:00',
          reason: 'stored owner/AI zone (Asia/Shanghai) projected locally',
        );

        // Query zone is only a fallback suggestion; unknown id is rejected.
        final fallback = await f.ok(
          'GET',
          '/api/v1/agent-schedules',
          query: {'timeZoneId': 'America/New_York'},
        );
        final fallbackItem =
            ((fallback['schedules']! as List).single as Map)
                .cast<String, Object?>();
        expect(
          fallbackItem['nextDueLocal'],
          '2026-03-08 18:00',
          reason: 'stored owner/AI zone (Asia/Shanghai) wins over the query '
              'suggestion; the query is only a fallback without a stored zone '
              '(covered by agent_schedule_routes_test)',
        );
        expect(
          (await f.call(
            'GET',
            '/api/v1/agent-schedules',
            query: {'timeZoneId': 'Mars/Olympus'},
          )).status,
          400,
        );
      },
    );

  });
}

final class _Fixture {
  _Fixture(this.directory);
  final Directory directory;

  /// Boot-time clock before every 2026 scenario: the host records its process
  /// high-water at `beginObservation()`, and tests legitimately move the fake
  /// clock to earlier 2026 dates (Jan for the 15-minute window cases).
  final clock = FakeClock(DateTime.utc(2025, 12, 1));
  final tokens = <String, String>{};
  final modelCalls =
      <
        ({
          String owner,
          String ai,
          List<ChatTurn> turns,
          String requestId,
          BudgetLayer layer,
        })
      >[];
  Future<void>? modelGate;
  late Host host;
  late SqliteMessageStore messages;
  String? _conversation;

  Database get db => host.registry.services.get<Database>();
  OwnerModelProactive get proactive =>
      host.registry.services.get<OwnerModelProactive>();
  OwnerRuleGreeting get greeting =>
      host.registry.services.get<OwnerRuleGreeting>();

  Future<Result<ChatCompletion>> _chat({
    required String ownerId,
    required AiId ai,
    required List<ChatTurn> turns,
    required String requestId,
    required BudgetLayer layer,
    required TrustedChatContext context,
    int? maxTokens,
    String? expectedProviderId,
    String? expectedModel,
  }) async {
    modelCalls.add((
      owner: ownerId,
      ai: ai.value,
      turns: turns,
      requestId: requestId,
      layer: layer,
    ));
    final gate = modelGate;
    if (gate != null) await gate;
    return const Ok(
      ChatCompletion(
        text: '早安，主人，愿你今天顺利。',
        inputTokens: 3,
        outputTokens: 2,
        totalTokens: 5,
      ),
    );
  }

  Future<void> boot() async {
    final config = HostConfig(dataDir: directory.path);
    final base = defaultModules(config, clock);
    final storage = base.whereType<StorageModule>().single;
    final seeded = await SqliteDatabase.open(
      storage.databasePath,
      migrations: storage.migrations,
    );
    await seeded.close();
    final messages = SqliteMessageStore(
      database: storage.database,
      cipher: storage.cipher,
      clock: clock,
    );
    this.messages = messages;
    final history = ProactiveHistoryStore(
      database: storage.database,
      cipher: storage.cipher,
      clock: clock,
    );
    final proactive = OwnerModelProactive(
      database: storage.database,
      messages: messages,
      clock: clock,
      chat: _chat,
      cipher: storage.cipher,
      history: history,
      requestTimeClock: RequestTimeClock(clock: clock),
    );
    final greeting = OwnerRuleGreeting(
      database: storage.database,
      messages: messages,
      clock: clock,
      proactiveHistory: history,
    );
    host = await buildHost(
      config: config,
      clock: clock,
      modules: [
        ...base.where(
          (module) =>
              module.name != 'owner_model_proactive' &&
              module.name != 'owner_rule_greeting',
        ),
        OwnerModelProactiveModule(proactive, enableTimer: false),
        OwnerRuleGreetingModule(greeting, enableTimer: false),
      ],
      onError: (error, stack) => print('HOST-ERR: $error\n$stack'),
    );
    messages.followUps = host.registry.services.get<AcceptedMessageDispatcher>();
  }

  static Future<_Fixture> create() async {
    final dir = await Directory.systemTemp.createTemp('timezone-t3-');
    addTearDown(() => dir.delete(recursive: true));
    final f = _Fixture(dir);
    await f.boot();
    addTearDown(() async => expect(await f.host.shutdown(), isEmpty));
    await f.db.execute(
      "INSERT INTO account VALUES(?,?,'human',0,0,'test-only',0,0)",
      [_owner, _owner],
    );
    await f.db.execute("INSERT INTO account VALUES(?,?,'ai',0,0,NULL,0,0)", [
      _ai,
      'Fixture',
    ]);
    await f.db.execute('INSERT INTO ai_operator VALUES(?,?)', [_ai, _owner]);
    await f.db.execute('INSERT INTO ai_profile VALUES(?,?)', [_profile, _ai]);
    final random = Random.secure();
    String hash(String raw) => sha256.convert(utf8.encode(raw)).toString();
    final token = base64UrlEncode(
      List.generate(16, (_) => random.nextInt(256)),
    ).replaceAll('=', '');
    f.tokens[_owner] = token;
    final now = f.clock.now();
    // Tests advance the fake clock across DST seasons; keep the token valid.
    final expires = now.add(const Duration(days: 3650)).millisecondsSinceEpoch;
    await f.db.execute('INSERT INTO device VALUES(?,?,?,?,?,?)', [
      '$_owner-device',
      _owner,
      'Test device',
      hash(token),
      expires,
      now.millisecondsSinceEpoch,
    ]);
    await f.db.execute('INSERT INTO refresh_token VALUES(?,?,?)', [
      '$_owner-device',
      hash('refresh-$token'),
      expires,
    ]);
    return f;
  }

  Future<HostResponse> call(
    String method,
    String path, {
    Object? body,
    Map<String, String> query = const {},
  }) => host.pipeline.handle(
    HostRequest(
      method: method,
      path: path,
      query: query,
      body: body,
      headers: {'authorization': 'Bearer ${tokens[_owner]}'},
    ),
  );

  Future<Map<String, Object?>> ok(
    String method,
    String path, {
    Object? body,
    Map<String, String> query = const {},
  }) async {
    final response = await call(method, path, body: body, query: query);
    expect(response.status, 200, reason: '$method $path: ${response.json}');
    return (response.json! as Map).cast<String, Object?>();
  }

  Future<String> get conversation async {
    final cached = _conversation;
    if (cached != null) return cached;
    final chat = await ok('POST', _baseConsent, body: {'expectedRevision': 0});
    return _conversation = chat['conversationId']! as String;
  }

  Future<void> prerequisites() async {
    await conversation;
    await ok('PUT', _level, body: {'level': 'L3'});
    await budget();
  }

  Future<void> budget({int b3 = 100, int daily = 500, int chat = 400}) async {
    await ok(
      'PUT',
      _budget,
      body: {
        'dailyTokens': daily,
        'offsetMinutes': 0,
        'layerLimits': {
          for (final layer in BudgetLayer.values)
            layer.name: layer == BudgetLayer.b3Proactive ? b3 : 0,
        },
        'capabilityLimits': {
          for (final name in [
            'chat',
            'chatFast',
            'tts',
            'asr',
            'vision',
            'imageGen',
            'embedding',
          ])
            name: name == 'chat' ? chat : 0,
        },
      },
    );
  }

  Future<int> pollModelAt(DateTime now) {
    clock.set(now);
    return proactive.poll();
  }

  Future<int> pollRuleAt(DateTime now) {
    clock.set(now);
    return greeting.poll();
  }

  Future<List<Map<String, Object?>>> syncOwn() async =>
      sync(await conversation);

  Future<List<Map<String, Object?>>> sync(String conversationId) async =>
      ((await ok(
                'GET',
                Routes.sync.replaceFirst('{conversationId}', conversationId),
              ))['messages']!
              as List)
          .cast<Map<String, Object?>>();
}
