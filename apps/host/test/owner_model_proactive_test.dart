import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/ai/life/owner_model_proactive.dart';
import 'package:jingyu_host/src/ai/life/owner_model_proactive_migration.dart';
import 'package:jingyu_host/src/ai/life/owner_model_proactive_module.dart';
import 'package:jingyu_host/src/ai/life/owner_rule_greeting.dart';
import 'package:jingyu_host/src/ai/life/proactive_slots.dart';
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

const _owner = 'proactive-owner';
const _other = 'proactive-other';
const _ai = 'proactive-ai';
const _profile = 'proactive-profile';
const _settings = '/api/v1/ai-profiles/$_profile/owner-model-proactive';
const _ruleSettings = '/api/v1/ai-profiles/$_profile/owner-rule-greeting';
const _global = '/api/v1/accounts/me/owner-model-proactive';
const _baseConsent = '/api/v1/ai-profiles/$_profile/direct-conversation';
const _level = '/api/v1/ai-profiles/$_profile/social-level';
const _budget = '/api/v1/ai-profiles/$_profile/budget';
const _prompt = '给主人发一句简短主动问候，不要编造事实，不要提记忆或历史';

/// R3/T3 additive keys on the settings read/write response. Legacy assertions
/// strip them so the old contract stays pinned exactly.
const _t3ScheduleKeys = {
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
};

Map<String, Object?> _legacySchedule(Map<String, Object?> map) => {
  for (final entry in map.entries)
    if (!_t3ScheduleKeys.contains(entry.key)) entry.key: entry.value,
};

/// R3/T2 stable ids for the 2026-01-01 09:00 local plan point (offset 0).
final _slotId = proactiveSlotId(
  ownerId: _owner,
  aiProfileId: _profile,
  channel: ProactiveChannel.modelProactive,
  planId: 'owner_ai',
  localDay: '2026-01-01',
  planSlot: 540,
);
final _clientKey = proactiveClientMsgId(
  ProactiveChannel.modelProactive,
  _slotId,
);
final _requestKey = 'mp_${_slotId.substring(3)}_1';

void main() {
  late _Fixture f;
  setUp(() async => f = await _Fixture.create());

  test(
    'owner settings default off, do not open a pair, and are owner-only',
    () async {
      expect(_legacySchedule(await f.ok('GET', _settings)), {
        'revision': 0,
        'enabled': false,
        'localMinute': 540,
        'offsetMinutes': null,
        'quietStartMinute': 1380,
        'quietEndMinute': 480,
        'intervalMinutes': 1440,
        'globalBlocked': false,
        'globalRevision': 0,
        'socialLevel': null,
        'chatRevision': null,
        'budgetReady': false,
        'budgetBlockReason': 'b3NotConfigured',
        'lastSentAt': null,
      });
      expect(await f.ok('GET', _global), {'revision': 0, 'blocked': false});
      expect(
        await f.db.query('SELECT conversation_id FROM owner_ai_direct_grants'),
        isEmpty,
      );
      expect(await f.db.query('SELECT * FROM owner_model_proactive'), isEmpty);
      expect(
        await f.db.query('SELECT * FROM owner_model_proactive_stops'),
        isEmpty,
      );
      expect((await f.call('GET', _settings, actor: null)).status, 401);
      expect((await f.call('GET', _settings, actor: _other)).status, 404);
      expect((await f.call('GET', _global, actor: _ai)).status, 404);
      // A well-formed enable without the separate owner/AI private-chat consent
      // is refused and writes no permit row.
      expect((await f.call('PUT', _settings, body: _schedule())).status, 409);
      expect(await f.permitChatRevision(), isNull);
      expect(await f.permitConversation(), isNull);
    },
  );

  test(
    'only bounded exact schedule data may enable the separate grant',
    () async {
      await f.prerequisites();
      final chat = await f.ok('GET', _baseConsent);
      for (final body in [
        {..._schedule(), 'text': 'not an allowed field'},
        {..._schedule(), 'offsetMinutes': null},
        {..._schedule(), 'offsetMinutes': 841},
        {..._schedule(), 'localMinute': 1440},
        {..._schedule(), 'quietEndMinute': 1380},
        {..._schedule(), 'intervalMinutes': 59},
        {..._schedule(), 'intervalMinutes': 10081},
        {..._schedule(), 'expectedGlobalRevision': null},
        {..._schedule(enabled: false), 'expectedChatRevision': 1},
      ]) {
        expect((await f.call('PUT', _settings, body: body)).status, 400);
      }
      expect(
        (await f.call(
          'PUT',
          _settings,
          body: _schedule(chatRevision: 8),
        )).status,
        409,
      );
      expect(
        (await f.call(
          'PUT',
          _settings,
          body: _schedule(globalRevision: 8),
        )).status,
        409,
      );
      // The per-AI permit revision is part of the reviewed tuple too.
      expect(
        (await f.call('PUT', _settings, body: _schedule(revision: 7))).status,
        409,
      );
      final active = await f.ok('PUT', _settings, body: _schedule());
      expect(_legacySchedule(active), {
        'revision': 1,
        'enabled': true,
        'localMinute': 540,
        'offsetMinutes': 0,
        'quietStartMinute': 1380,
        'quietEndMinute': 480,
        'intervalMinutes': 1440,
        'globalBlocked': false,
        'globalRevision': 0,
        'socialLevel': 'L3',
        'chatRevision': 1,
        'budgetReady': true,
        'budgetBlockReason': null,
        'lastSentAt': null,
      });
      expect(await f.ok('GET', _baseConsent), chat);
      expect(await f.db.query('SELECT * FROM messages'), isEmpty);
      expect(await f.db.query('SELECT * FROM usage_ledger'), isEmpty);
    },
  );

  test(
    'a global stop cycle invalidates a review even without a per-AI row',
    () async {
      await f.prerequisites();
      expect(
        await f.ok(
          'PUT',
          _global,
          body: {'expectedRevision': 0, 'blocked': true},
        ),
        {'revision': 1, 'blocked': true},
      );
      expect(
        (await f.call(
          'PUT',
          _settings,
          body: _schedule(globalRevision: 1),
        )).status,
        409,
      );
      expect(
        await f.ok(
          'PUT',
          _global,
          body: {'expectedRevision': 1, 'blocked': false},
        ),
        {'revision': 2, 'blocked': false},
      );
      expect((await f.call('PUT', _settings, body: _schedule())).status, 409);
      expect(await f.db.query('SELECT * FROM owner_model_proactive'), isEmpty);
      expect(
        (await f.ok(
          'PUT',
          _settings,
          body: _schedule(globalRevision: 2),
        ))['enabled'],
        true,
      );
      await f.ok(
        'PUT',
        _global,
        body: {'expectedRevision': 2, 'blocked': true},
      );
      await f.ok(
        'PUT',
        _global,
        body: {'expectedRevision': 3, 'blocked': false},
      );
      final disabled = await f.ok('GET', _settings);
      expect(
        (disabled['enabled'], disabled['globalRevision'], disabled['revision']),
        (false, 4, 2),
      );
      // Lifting the stop revives nothing: the permit stays revoked.
      expect(await f.permitChatRevision(), isNull);
      expect(await f.permitConversation(), isNull);
    },
  );

  test(
    'L0, L1, L2 and missing B3 do not allow enabling but off is always available',
    () async {
      await f.prerequisites();
      for (final level in ['L0', 'L1', 'L2']) {
        await f.ok('PUT', _level, body: {'level': level});
        expect((await f.call('PUT', _settings, body: _schedule())).status, 409);
      }
      await f.ok('PUT', _level, body: {'level': 'L3'});
      await f.budget(b3: 0);
      expect((await f.call('PUT', _settings, body: _schedule())).status, 409);
      await f.ok('DELETE', _baseConsent, body: {'expectedRevision': 1});
      final off = await f.ok('PUT', _settings, body: _schedule(enabled: false));
      expect(
        (off['enabled'], off['chatRevision'], off['budgetReady']),
        (false, null, false),
      );
      // With the grant gone, restoring the budget and L4 is still not enough.
      await f.budget();
      await f.ok('PUT', _level, body: {'level': 'L4'});
      expect(
        (await f.call(
          'PUT',
          _settings,
          body: _schedule(revision: off['revision']! as int),
        )).status,
        409,
      );
    },
  );

  test(
    'a host without a model worker keeps routes and stays silent at due time',
    () async {
      final conversation = await f.prerequisites();
      await f.ok('PUT', _settings, body: _schedule());
      // Replace the fixture's deterministic worker with the production
      // no-worker factory: settings and stop still work, delivery stays silent.
      final silent = OwnerModelProactive.withoutModel(
        database: f.db,
        messages: f.messages,
        clock: f.clock,
      );
      silent.beginObservation();
      expect(await f.pollAt(_utc(1, 8, 59, 50)), 0);
      f.clock.set(_utc(1, 9, 0));
      expect(await silent.poll(), 0);
      expect(await f.sync(conversation), isEmpty);
      expect(await f.db.query('SELECT * FROM messages'), isEmpty);
      expect(
        await f.db.query('SELECT * FROM owner_model_proactive_delivery'),
        isEmpty,
      );
      expect(await f.db.query('SELECT * FROM usage_ledger'), isEmpty);
      expect((await f.ok('GET', _settings))['enabled'], true);
    },
  );

  test('L4 is sufficient when every other permit gate holds', () async {
    await f.prerequisites();
    await f.ok('PUT', _level, body: {'level': 'L4'});
    expect((await f.ok('PUT', _settings, body: _schedule()))['enabled'], true);
  });

  test(
    'routes reject query strings, wrong bodies and missing credentials',
    () async {
      await f.prerequisites();
      for (final path in [_settings, _global]) {
        expect(
          (await f.call('GET', path, query: const {'afterSeq': '0'})).status,
          400,
        );
        expect((await f.call('PUT', path, body: 'not-an-object')).status, 400);
        expect(
          (await f.call('PUT', path, body: <String, Object?>{})).status,
          400,
        );
        expect(
          (await f.call('PUT', path, body: {'expectedRevision': -1})).status,
          400,
        );
        expect(
          (await f.call('PUT', path, body: {'expectedRevision': '0'})).status,
          400,
        );
      }
      // The per-AI PUT is an exact 9-field envelope; the global one an exact 2.
      expect(
        (await f.call(
          'PUT',
          _settings,
          body: {..._schedule()}..remove('intervalMinutes'),
        )).status,
        400,
      );
      expect(
        (await f.call(
          'PUT',
          _global,
          body: {'expectedRevision': 0, 'blocked': true, 'extra': 1},
        )).status,
        400,
      );
      expect(
        (await f.call(
          'PUT',
          _settings,
          body: {..._schedule(), 'enabled': 'true'},
        )).status,
        400,
      );
      // GET bodies are refused so a read can never mutate.
      expect((await f.call('GET', _settings, body: _schedule())).status, 400);
      expect(await f.db.query('SELECT * FROM owner_model_proactive'), isEmpty);
      // An unknown AI profile is hidden rather than reported as unconfigured.
      expect(
        (await f.call(
          'GET',
          '/api/v1/ai-profiles/not-a-profile/owner-model-proactive',
        )).status,
        404,
      );
    },
  );

  test(
    'one B3 model greeting is visible by sync, encrypted, and audited once',
    () async {
      final conversation = await f.prerequisites();
      await f.ok('PUT', _settings, body: _schedule());
      expect(await f.pollAt(_utc(1, 8, 59, 50)), 0);
      f.clock.set(_utc(1, 9, 0));
      final simultaneous = await Future.wait([
        f.proactive.poll(),
        f.proactive.poll(),
      ]);
      expect(simultaneous.first, 1);
      expect(await f.pollAt(_utc(1, 9, 0, 3)), 0);
      expect(f.modelCalls, hasLength(1));
      expect(f.modelCalls.single.layer, BudgetLayer.b3Proactive);
      expect(f.modelCalls.single.requestId, _requestKey);
      expect(f.modelCalls.single.turns.single.role, 'system');
      expect(f.modelCalls.single.turns.single.content, _prompt);
      final rows = await f.sync(conversation);
      expect(rows.single['senderId'], _ai);
      expect(rows.single['seq'], 1);
      expect(rows.single['kind'], 'text');
      expect(rows.single['body'], {
        'text': f.modelText,
        'source': 'owner_model_proactive',
      });
      // The sync payload intentionally omits the client id; read the persisted
      // idempotency key to prove the cross-restart dedup identity.
      expect(
        (await f.db.query(
          'SELECT sender_id,client_msg_id FROM messages WHERE message_id=?',
          [rows.single['messageId']],
        )).single,
        {'sender_id': _ai, 'client_msg_id': _clientKey},
      );
      expect(
        (await f.ok('GET', _settings))['lastSentAt'],
        '2026-01-01T09:00:00.000Z',
      );
      // Encrypted at rest: the generated text never appears in the column.
      final stored =
          (await f.db.query('SELECT body FROM messages WHERE message_id=?', [
                rows.single['messageId'],
              ])).single['body']
              as String;
      expect(stored, startsWith('v1:'));
      expect(stored, isNot(contains(f.modelText)));
      // No-body audit: only message id/day/revision, never the text.
      final audit = (await f.db.query(
        "SELECT meta FROM audit_log WHERE action='owner_model_proactive.sent'",
      )).single;
      expect(jsonDecode(audit['meta']! as String), {
        'messageId': rows.single['messageId'],
        'day': '2026-01-01',
        'revision': 1,
      });
      expect(await f.db.query('SELECT * FROM usage_ledger'), isEmpty);
      // R3 M1: the proactive message publishes its visible event through the
      // queued event lane, with no accepted-message observer effect.
      await waitForDispatchIdle(f.host);
      final proactiveJobs = await f.db.query(
        'SELECT operation,revision,destination,origin,state,failure_code '
        'FROM message_dispatch_jobs WHERE message_id = ?',
        [rows.single['messageId']],
      );
      expect(proactiveJobs, hasLength(2));
      expect(proactiveJobs.map((j) => j['destination']).toSet(), {
        'event',
        // R3/N2: proactive-channel messages also reach the independent push
        // destination without re-entering reply observers.
        'push',
      });
      expect(proactiveJobs.every((j) => j['origin'] == 'model_proactive'), isTrue);
      expect(proactiveJobs.every((j) => j['operation'] == 'append'), isTrue);
      expect(proactiveJobs.every((j) => j['revision'] == 0), isTrue);
      expect(proactiveJobs.every((j) => j['state'] == 'done'), isTrue);
      expect(proactiveJobs.every((j) => j['failure_code'] == null), isTrue);
      expect(
        await f.db.query(
          'SELECT * FROM message_search_tokens WHERE message_id = ?',
          [rows.single['messageId']],
        ),
        isEmpty,
      );
    },
  );

  for (final mode in ['enable', 'boot', 'late']) {
    test('$mode: only the newest valid window is backfilled, never twice', () async {
      final conversation = await f.prerequisites();
      if (mode == 'enable') {
        // First enable starts from the next valid plan point, never the past.
        await f.pollAt(_utc(1, 9, 0, 3));
      }
      await f.ok('PUT', _settings, body: _schedule());
      if (mode == 'boot') {
        f.clock.set(_utc(1, 9, 0, 3));
        await f.restart();
      }
      if (mode == 'enable') {
        expect(await f.pollAt(_utc(1, 9, 0, 10)), 0);
        expect(await f.sync(conversation), isEmpty);
      } else {
        expect(await f.pollAt(_utc(1, 9, 0, 10)), 1);
        expect(await f.sync(conversation), hasLength(1));
      }
      expect(await f.pollAt(_utc(1, 9, 1)), 0);
      expect(await f.pollAt(_utc(1, 9, 0, 5)), 0, reason: 'clock rollback');
      expect(await f.pollAt(_utc(1, 12, 0)), 0);
      expect(await f.pollAt(_utc(2, 8, 59, 50)), 0);
      expect(await f.pollAt(_utc(2, 9, 0, 10)), 1);
      expect(await f.sync(conversation), hasLength(mode == 'enable' ? 1 : 2));
    });
  }

  test('clock rollback and same-day reschedule cannot duplicate', () async {
    final conversation = await f.prerequisites();
    await f.ok('PUT', _settings, body: _schedule());
    await f.pollAt(_utc(1, 8, 59, 50));
    expect(await f.pollAt(_utc(1, 9, 0)), 1);
    expect(await f.pollAt(_utc(1, 8, 59, 50)), 0);
    expect(await f.pollAt(_utc(1, 9, 0)), 0);
    await f.ok(
      'PUT',
      _settings,
      body: _schedule(revision: 1, localMinute: 541),
    );
    expect(await f.pollAt(_utc(1, 9, 0, 50)), 0);
    expect(await f.pollAt(_utc(1, 9, 1)), 0);
    expect(await f.sync(conversation), hasLength(1));
  });

  for (final reboot in [false, true]) {
    test(
      'cross-midnight quiet deferral survives restart and sends once; reboot=$reboot',
      () async {
        await f.pollAt(_utc(1, 23, 58, 50));
        final conversation = await f.prerequisites();
        await f.ok(
          'PUT',
          _settings,
          body: _schedule(localMinute: 1439, quietStart: 1380, quietEnd: 1),
        );
        expect(await f.pollAt(_utc(1, 23, 59)), 0);
        expect(await f.sync(conversation), isEmpty);
        if (reboot) await f.restart();
        var next = _utc(1, 23, 59, 10);
        while (next.isBefore(_utc(2, 0, 1))) {
          expect(await f.pollAt(next), 0);
          next = next.add(const Duration(seconds: 10));
        }
        // The durable slot survives a restart and sends at the first legal
        // instant after the quiet window, exactly once.
        expect(await f.pollAt(_utc(2, 0, 1)), 1);
        expect(await f.sync(conversation), hasLength(1));
        expect(await f.pollAt(_utc(2, 0, 10)), 0);
        expect(f.modelCalls, hasLength(1));
      },
    );
  }

  test('interval watermark caps frequency across local days', () async {
    final conversation = await f.prerequisites();
    await f.ok('PUT', _settings, body: _schedule(interval: 2880));
    await f.pollAt(_utc(1, 8, 59, 50));
    expect(await f.pollAt(_utc(1, 9, 0)), 1);
    expect(await f.pollAt(_utc(2, 8, 59, 50)), 0);
    expect(await f.pollAt(_utc(2, 9, 0)), 0);
    expect(await f.pollAt(_utc(3, 8, 59, 50)), 0);
    expect(await f.pollAt(_utc(3, 9, 0)), 1);
    expect(await f.sync(conversation), hasLength(2));
  });

  test('budget outage returns only sanitized B3 reason codes', () async {
    await f.prerequisites();
    final ready = await f.ok('GET', _settings);
    expect((ready['budgetReady'], ready['budgetBlockReason']), (true, null));

    await f.budget(b3: 0);
    expect((await f.ok('GET', _settings))['budgetBlockReason'], 'b3Exhausted');

    await f.db.execute('DELETE FROM usage_budget');
    expect(
      (await f.ok('GET', _settings))['budgetBlockReason'],
      'b3NotConfigured',
    );

    await f.budget();
    await f.db.execute(
      'UPDATE usage_budget SET layer_limits=? WHERE owner_id=? AND ai_id=?',
      ['{}', _owner, _profile],
    );
    expect(
      (await f.ok('GET', _settings))['budgetBlockReason'],
      'budgetInvalid',
    );

    await f.budget();
    await f.db.execute(
      '''INSERT INTO usage_ledger
(owner_id,ai_id,request_id,budget_day,offset_minutes,layer,capability,source_usage_unknown)
VALUES(?,?,?,?,?,?,?,1)''',
      [
        _owner,
        _profile,
        'diagnostic-unknown',
        '2025-12-31',
        0,
        'b3Proactive',
        'chat',
      ],
    );
    final unknown = await f.ok('GET', _settings);
    expect(
      (unknown['budgetReady'], unknown['budgetBlockReason']),
      (false, 'b3UsageUnknown'),
    );
    expect(jsonEncode(unknown), isNot(contains('500')));
  });

  test(
    'budget exhausted stays silent with no model call and no send',
    () async {
      final conversation = await f.prerequisites();
      await f.ok('PUT', _settings, body: _schedule());
      await f.pollAt(_utc(1, 8, 59, 50));
      await f.budget(b3: 0);
      expect(await f.pollAt(_utc(1, 9, 0)), 0);
      expect(f.modelCalls, isEmpty);
      expect(await f.sync(conversation), isEmpty);
      final state = await f.ok('GET', _settings);
      expect(state['enabled'], true);
      expect(state['budgetReady'], false);
    },
  );

  test(
    'missing budget stays silent with no model call or token settlement',
    () async {
      final conversation = await f.prerequisites();
      await f.ok('PUT', _settings, body: _schedule());
      await f.pollAt(_utc(1, 8, 59, 50));
      await f.db.execute('DELETE FROM usage_budget');
      expect(await f.pollAt(_utc(1, 9, 0)), 0);
      expect(f.modelCalls, isEmpty);
      expect(await f.sync(conversation), isEmpty);
      expect(await f.db.query('SELECT * FROM usage_ledger'), isEmpty);
      final state = await f.ok('GET', _settings);
      expect(state['enabled'], true);
      expect(state['budgetReady'], false);
    },
  );

  test(
    'unknown provider usage blocks B3 silently without settlement',
    () async {
      final conversation = await f.prerequisites();
      await f.ok('PUT', _settings, body: _schedule());
      await f.pollAt(_utc(1, 8, 59, 50));
      await f.db.execute(
        '''INSERT INTO usage_ledger
(owner_id,ai_id,request_id,budget_day,offset_minutes,layer,capability,source_usage_unknown)
VALUES(?,?,?,?,?,?,?,1)''',
        [
          _owner,
          _profile,
          'unsettled-proactive',
          '2025-12-31',
          0,
          'b3Proactive',
          'chat',
        ],
      );
      expect(await f.pollAt(_utc(1, 9, 0)), 0);
      expect(f.modelCalls, isEmpty);
      expect(await f.sync(conversation), isEmpty);
      final ledger = await f.db.query(
        'SELECT total_tokens,source_usage_unknown FROM usage_ledger',
      );
      expect(ledger, hasLength(1));
      expect(ledger.single['total_tokens'], isNull);
      expect(ledger.single['source_usage_unknown'], 1);
      expect((await f.ok('GET', _settings))['budgetReady'], false);
    },
  );

  test(
    'the generated text is never presented as the fixed rule greeting',
    () async {
      final conversation = await f.prerequisites();
      await f.ok('PUT', _settings, body: _schedule());
      await f.pollAt(_utc(1, 8, 59, 50));
      // Even if a worker echoes the rule-greeting marker, the persisted body
      // keeps the proactive source tag and the model's own text, so a client
      // cannot mistake it for the deterministic rule greeting.
      f.modelText = '【规则问候】你好，愿你今天顺利。';
      expect(await f.pollAt(_utc(1, 9, 0)), 1);
      final body = (await f.sync(conversation)).single['body']! as Map;
      expect(body['source'], 'owner_model_proactive');
      expect(body['source'], isNot('owner_rule_greeting'));
      expect(body['text'], f.modelText);
      // This feature writes no rule-greeting row or watermark at all.
      expect(await f.db.query('SELECT * FROM owner_rule_greetings'), isEmpty);
      expect(
        await f.db.query('SELECT * FROM owner_rule_greeting_delivery'),
        isEmpty,
      );
    },
  );

  test('model failure stays silent and records a model_unavailable receipt', () async {
    final conversation = await f.prerequisites();
    await f.ok('PUT', _settings, body: _schedule());
    await f.pollAt(_utc(1, 8, 59, 50));
    f.modelFail = true;
    expect(await f.pollAt(_utc(1, 9, 0)), 0);
    expect(f.modelCalls, hasLength(1));
    expect(f.modelCalls.single.layer, BudgetLayer.b3Proactive);
    expect(f.modelCalls.single.requestId, _requestKey);
    expect(await f.sync(conversation), isEmpty);
    // Silent means silent: no fixed rule greeting fallback, no watermark.
    expect(await f.db.query('SELECT * FROM messages'), isEmpty);
    expect(
      await f.db.query('SELECT * FROM owner_model_proactive_delivery'),
      isEmpty,
    );
    final receipt = (await f.db.query(
      "SELECT state,reason FROM proactive_receipts WHERE channel='model_proactive'",
    )).single;
    expect(receipt['state'], 'model_unavailable');
    expect(receipt['reason'], 'model_unavailable');
    // A definite model-unavailable failure is terminal, not retried forever.
    expect(await f.pollAt(_utc(1, 9, 0, 3)), 0);
    expect(f.modelCalls, hasLength(1));
    expect(await f.sync(conversation), isEmpty);
  });

  test(
    'unusable model output stays silent and ends as a failed terminal',
    () async {
      final conversation = await f.prerequisites();
      await f.ok('PUT', _settings, body: _schedule());
      await f.pollAt(_utc(1, 8, 59, 50));
      f.modelText = '长' * 300; // 900 UTF-8 bytes, above the 512-byte bound.
      expect(await f.pollAt(_utc(1, 9, 0)), 0);
      expect(f.modelCalls, hasLength(1));
      expect(await f.sync(conversation), isEmpty);
      expect(await f.db.query('SELECT * FROM messages'), isEmpty);
      expect(
        await f.db.query('SELECT * FROM owner_model_proactive_delivery'),
        isEmpty,
      );
      final receipt = (await f.db.query(
        "SELECT state,reason FROM proactive_receipts WHERE channel='model_proactive'",
      )).single;
      expect(receipt['state'], 'failed');
      expect(await f.pollAt(_utc(1, 9, 0, 5)), 0);
      expect(f.modelCalls, hasLength(1));
    },
  );

  for (final reason in ['length', 'content_filter', 'tool_calls', 'unknown']) {
    test('$reason terminal stays silent and ends as a failed terminal', () async {
      final conversation = await f.prerequisites();
      await f.ok('PUT', _settings, body: _schedule());
      await f.pollAt(_utc(1, 8, 59, 50));
      f.modelFinishReason = reason;
      expect(await f.pollAt(_utc(1, 9, 0)), 0);
      expect(f.modelCalls, hasLength(1));
      expect(await f.sync(conversation), isEmpty);
      expect(await f.db.query('SELECT * FROM messages'), isEmpty);
      expect(
        await f.db.query('SELECT * FROM owner_model_proactive_delivery'),
        isEmpty,
      );
      final receipt = (await f.db.query(
        "SELECT state,reason FROM proactive_receipts WHERE channel='model_proactive'",
      )).single;
      expect(receipt['state'], 'failed');
      expect(await f.pollAt(_utc(1, 9, 0, 5)), 0);
      expect(f.modelCalls, hasLength(1));
    });
  }

  test(
    'failed commit is retried after lease expiry and binds one message',
    () async {
      final conversation = await f.prerequisites();
      await f.ok('PUT', _settings, body: _schedule());
      await f.pollAt(_utc(1, 8, 59, 50));
      await f.db.execute(
        '''CREATE TRIGGER proactive_audit_fail_before_restart BEFORE INSERT ON audit_log
WHEN NEW.action='owner_model_proactive.sent' BEGIN SELECT RAISE(ABORT,'test'); END''',
      );
      expect(await f.pollAt(_utc(1, 9, 0)), 0);
      expect(await f.sync(conversation), isEmpty);
      expect(f.modelCalls, hasLength(1));
      await f.db.execute('DROP TRIGGER proactive_audit_fail_before_restart');
      // Roll back the clock and restart: the rollback changes nothing and the
      // failed commit left the slot claimed under its lease.
      f.clock.set(_utc(1, 8, 59, 45));
      await f.restart();
      expect(await f.pollAt(_utc(1, 8, 59, 55)), 0);
      expect(await f.pollAt(_utc(1, 9, 0, 30)), 0);
      expect(await f.sync(conversation), isEmpty);
      // After the lease expires the same logical slot is reclaimed and the
      // sealed generated body is reused instead of calling the model again.
      expect(await f.pollAt(_utc(1, 9, 5, 5)), 1);
      expect(await f.sync(conversation), hasLength(1));
      expect(f.modelCalls, hasLength(1));
      expect(await f.pollAt(_utc(1, 9, 5, 15)), 0);
      expect(await f.sync(conversation), hasLength(1));
      final slot = (await f.db.query(
        "SELECT state,lease_generation FROM proactive_slots WHERE channel='model_proactive'",
      )).single;
      expect(slot['state'], 'committed');
      expect(slot['lease_generation'], 2);
      final attempts = await f.db.query(
        'SELECT attempt_no,outcome,usage_state,call_issued FROM proactive_attempts ORDER BY attempt_no',
      );
      expect(attempts, hasLength(1));
      expect(attempts.single['outcome'], 'committed');
    },
  );

  test(
    'uncommittable audit rolls back text, sequence and watermark; retry stays one message',
    () async {
      final conversation = await f.prerequisites();
      await f.ok('PUT', _settings, body: _schedule());
      await f.pollAt(_utc(1, 8, 59, 50));
      await f.db.execute(
        '''CREATE TRIGGER proactive_audit_fail BEFORE INSERT ON audit_log
WHEN NEW.action='owner_model_proactive.sent' BEGIN SELECT RAISE(ABORT,'test'); END''',
      );
      expect(await f.pollAt(_utc(1, 9, 0)), 0);
      expect(await f.sync(conversation), isEmpty);
      expect(
        await f.db.query('SELECT * FROM owner_model_proactive_delivery'),
        isEmpty,
      );
      expect(await f.db.query('SELECT * FROM proactive_receipts'), isEmpty);
      expect(
        (await f.db.query('SELECT state FROM proactive_slots')).single['state'],
        'claimed',
      );
      await f.db.execute('DROP TRIGGER proactive_audit_fail');
      expect(await f.pollAt(_utc(1, 9, 0, 8)), 0);
      expect(await f.sync(conversation), isEmpty);
      // The lease is still alive at 09:04, so nothing is retried yet.
      expect(await f.pollAt(_utc(1, 9, 4, 0)), 0);
      expect(await f.sync(conversation), isEmpty);
      // R3/T3: the Jan 1 slot's catch-up window is 09:00–09:15 only. The
      // claim's lease expiry elapsed long before Jan 2, so the slot is now a
      // terminal `expired` receipt and can never be replayed late.
      expect(await f.pollAt(_utc(2, 8, 59, 50)), 0);
      expect(await f.sync(conversation), isEmpty);
      final expired = (await f.db.query(
        'SELECT state,reason FROM proactive_receipts',
      )).single;
      expect(expired['state'], 'expired');
      expect(expired['reason'], 'validity_elapsed');
      // Jan 2 09:00 is a new logical slot and sends exactly one message.
      expect(await f.pollAt(_utc(2, 9, 0, 5)), 1);
      expect((await f.sync(conversation)).single['seq'], 1);
      expect(await f.pollAt(_utc(2, 9, 0, 10)), 0);
      expect(await f.sync(conversation), hasLength(1));
    },
  );

  test(
    'a competing append with the stable slot key is adopted, not duplicated',
    () async {
      final conversation = await f.prerequisites();
      await f.ok('PUT', _settings, body: _schedule());
      await f.pollAt(_utc(1, 8, 59, 50));
      // A competing append already owns the stable slot identity. Completion
      // must bind that visible message instead of writing a second body.
      final seeded = await f.messages.append(
        conversationId: conversation,
        senderId: _ai,
        clientMsgId: _clientKey,
        kind: MessageKind.text,
        body: const {'text': 'sentinel', 'source': 'fixture'},
      );
      expect(seeded.isOk, true);
      expect(seeded.value.duplicate, false);
      expect(await f.pollAt(_utc(1, 9, 0)), 1);
      final rows = await f.sync(conversation);
      expect(rows, hasLength(1));
      expect(rows.single['body'], {'text': 'sentinel', 'source': 'fixture'});
      final receipt = (await f.db.query(
        "SELECT state,message_id FROM proactive_receipts WHERE channel='model_proactive'",
      )).single;
      expect(receipt['state'], 'sent');
      expect(receipt['message_id'], seeded.value.message.messageId);
      expect(await f.pollAt(_utc(1, 9, 0, 8)), 0);
      expect(await f.sync(conversation), hasLength(1));
    },
  );

  test(
    'slow model across quiet: deferred, sealed body reused, one visible message',
    () async {
      final conversation = await f.prerequisites();
      await f.ok(
        'PUT',
        _settings,
        body: _schedule(localMinute: 1378),
      );
      await f.pollAt(_utc(1, 22, 57, 50));
      final gate = Completer<void>();
      f.modelGate = gate.future;
      f.clock.set(_utc(1, 22, 58));
      final pending = f.proactive.poll();
      while (f.modelCalls.isEmpty) {
        await Future<void>.delayed(Duration.zero);
      }
      // The model is still running when the quiet window (23:00) starts.
      f.clock.set(_utc(1, 23, 1));
      gate.complete();
      expect(await pending, 0);
      expect(await f.sync(conversation), isEmpty);
      expect(f.modelCalls, hasLength(1));
      // The generated body is sealed and retained; the slot is postponed.
      final slot = (await f.db.query(
        "SELECT slot_id,state,due_at FROM proactive_slots WHERE channel='model_proactive'",
      )).single;
      expect(slot['state'], 'scheduled');
      expect(
        DateTime.fromMillisecondsSinceEpoch(
          slot['due_at']! as int,
          isUtc: true,
        ),
        _utc(2, 8, 0),
      );
      final attempt = (await f.db.query(
        'SELECT outcome,sealed_body FROM proactive_attempts',
      )).single;
      expect(attempt['outcome'], 'deferred');
      expect(attempt['sealed_body'] as String, startsWith('v1:'));
      expect(attempt['sealed_body'] as String, isNot(contains(f.modelText)));
      expect(await f.db.query('SELECT * FROM proactive_receipts'), isEmpty);
      final quota = (await f.db.query(
        "SELECT reserved_count FROM proactive_quotas WHERE scope='ai'",
      )).single;
      expect(quota['reserved_count'], 0);

      // Quiet ends at 08:00: the same slot sends the retained body and does
      // not call the model a second time.
      expect(await f.pollAt(_utc(2, 8, 0, 5)), 1);
      expect(f.modelCalls, hasLength(1));
      final rows = await f.sync(conversation);
      expect(rows, hasLength(1));
      expect(rows.single['body'], {
        'text': f.modelText,
        'source': 'owner_model_proactive',
      });
      expect(await f.pollAt(_utc(2, 8, 0, 15)), 0);
      expect(await f.sync(conversation), hasLength(1));
      final attempts = await f.db.query('SELECT * FROM proactive_attempts');
      expect(attempts, hasLength(1), reason: 'body reuse issues no new attempt');
      final receipt = (await f.db.query(
        "SELECT state,message_id,client_msg_id FROM proactive_receipts",
      )).single;
      expect(receipt['state'], 'sent');
      expect(receipt['message_id'], rows.single['messageId']);
      expect(
        receipt['client_msg_id'],
        proactiveClientMsgId(
          ProactiveChannel.modelProactive,
          proactiveSlotId(
            ownerId: _owner,
            aiProfileId: _profile,
            channel: ProactiveChannel.modelProactive,
            planId: 'owner_ai',
            localDay: '2026-01-01',
            planSlot: 1378,
          ),
        ),
      );
      await waitForDispatchIdle(f.host);
      final jobs = await f.db.query(
        'SELECT destination,origin,state FROM message_dispatch_jobs',
      );
      expect(jobs, hasLength(2));
      expect(jobs.map((j) => j['destination']).toSet(), {'event', 'push'});
      expect(jobs.every((j) => j['origin'] == 'model_proactive'), isTrue);
      expect(jobs.every((j) => j['state'] == 'done'), isTrue);
    },
  );

  test('level dropped to L0 while the model runs: no message, attempt and quota settled', () async {
    final conversation = await f.prerequisites();
    await f.ok('PUT', _settings, body: _schedule());
    await f.pollAt(_utc(1, 8, 59, 50));
    final gate = Completer<void>();
    f.modelGate = gate.future;
    f.clock.set(_utc(1, 9, 0));
    final pending = f.proactive.poll();
    while (f.modelCalls.isEmpty) {
      await Future<void>.delayed(Duration.zero);
    }
    // The owner lowers the AI to L0 while the provider call is in flight; the
    // trigger revokes the plan and bumps its revision.
    await f.ok('PUT', _level, body: {'level': 'L0'});
    gate.complete();
    expect(await pending, 0);
    expect(await f.sync(conversation), isEmpty);
    expect(await f.db.query('SELECT * FROM messages'), isEmpty);
    expect(await f.db.query('SELECT * FROM owner_model_proactive_delivery'), isEmpty);
    final slot = (await f.db.query(
      "SELECT state FROM proactive_slots WHERE channel='model_proactive'",
    )).single;
    expect(slot['state'], 'terminal');
    final receipt = (await f.db.query(
      'SELECT state,reason,message_id FROM proactive_receipts',
    )).single;
    expect(receipt['state'], 'revoked');
    expect(receipt['message_id'], isNull);
    final attempt = (await f.db.query(
      'SELECT call_issued,outcome,usage_state,request_id FROM proactive_attempts',
    )).single;
    expect(attempt['call_issued'], 1);
    expect(attempt['outcome'], 'revoked');
    expect(attempt['usage_state'], 'settled');
    expect(attempt['request_id'], _requestKey);
    final quota = await f.db.query(
      'SELECT scope,reserved_count,sent_count FROM proactive_quotas',
    );
    for (final row in quota) {
      expect(row['reserved_count'], 0);
      expect(row['sent_count'], 0);
    }
    expect(await f.pollAt(_utc(1, 9, 0, 10)), 0);
    expect(f.modelCalls, hasLength(1));
  });

  test('rule greeting and model proactive share admission: one visible message per plan slot', () async {
    final conversation = await f.prerequisites();
    final rule = f.host.registry.services.get<OwnerRuleGreeting>();
    await f.ok(
      'PUT',
      _ruleSettings,
      body: {
        'expectedRevision': 0,
        'enabled': true,
        'localMinute': 540,
        'offsetMinutes': 0,
        'quietStartMinute': 1380,
        'quietEndMinute': 480,
        'expectedChatRevision': 1,
        'expectedGlobalRevision': 0,
      },
    );
    await f.ok('PUT', _settings, body: _schedule());
    await f.pollAt(_utc(1, 8, 59, 50));
    // Day 1: the rule greeting polls first and wins the shared plan slot.
    f.clock.set(_utc(1, 9, 0));
    expect(await rule.poll(), 1);
    expect(await f.proactive.poll(), 0);
    expect(f.modelCalls, isEmpty);
    var slots = await f.db.query(
      "SELECT channel,state FROM proactive_slots ORDER BY channel",
    );
    expect(
      {for (final s in slots) s['channel']: s['state']},
      {'model_proactive': 'terminal', 'rule_greeting': 'committed'},
    );
    var receipts = await f.db.query(
      'SELECT channel,state,reason,message_id FROM proactive_receipts',
    );
    final byChannel = {for (final r in receipts) r['channel']: r};
    expect(byChannel['rule_greeting']!['state'], 'sent');
    expect(byChannel['rule_greeting']!['message_id'], isNotNull);
    expect(byChannel['model_proactive']!['state'], 'superseded');
    expect(byChannel['model_proactive']!['message_id'], isNull);
    expect(await f.sync(conversation), hasLength(1));

    // Day 2: the model proactive polls first and wins; the rule is superseded.
    expect(await f.pollAt(_utc(2, 8, 59, 50)), 0);
    f.clock.set(_utc(2, 9, 0));
    expect(await f.proactive.poll(), 1);
    expect(await rule.poll(), 0);
    expect(f.modelCalls, hasLength(1));
    final rows = await f.sync(conversation);
    expect(rows, hasLength(2));
    expect((rows.last['body']! as Map)['source'], 'owner_model_proactive');
    expect((rows.first['body']! as Map)['source'], 'owner_rule_greeting');
    slots = await f.db.query(
      "SELECT channel,local_day,state FROM proactive_slots WHERE local_day='2026-01-02' ORDER BY channel",
    );
    expect(
      {for (final s in slots) s['channel']: s['state']},
      {'model_proactive': 'committed', 'rule_greeting': 'terminal'},
    );
    receipts = await f.db.query(
      "SELECT channel,state FROM proactive_receipts WHERE local_day='2026-01-02'",
    );
    expect(
      {for (final r in receipts) r['channel']: r['state']},
      {'model_proactive': 'sent', 'rule_greeting': 'superseded'},
    );
    expect(
      await f.db.query(
        "SELECT COUNT(*) AS n FROM proactive_receipts WHERE state='sent'",
      ),
      [
        {'n': 2},
      ],
    );
  });

  test('provider and binding changes revoke an enabled grant', () async {
    await f.prerequisites();
    await f.db.execute(
      "INSERT INTO providers(owner_id,id,name,base_url,encrypted_key,key_mask,enabled,capabilities) VALUES(?,?,?,?,?,?,?,?)",
      [
        _owner,
        'fixture-provider',
        'Fixture',
        'https://models.example/v1',
        'v1:AAAA',
        '****',
        1,
        '["chat"]',
      ],
    );
    await f.db.execute(
      "INSERT INTO model_bindings(owner_id,ai_profile_id,capability,provider_id,model) VALUES(?,?,?,?,?)",
      [_owner, _profile, 'chat', 'fixture-provider', 'model-a'],
    );
    await f.ok('PUT', _settings, body: _schedule());
    expect((await f.ok('GET', _settings))['enabled'], true);
    expect(await f.permitChatRevision(), 1);
    expect(await f.permitConversation(), isNotNull);
    await f.db.execute(
      "UPDATE model_bindings SET model='model-b' WHERE owner_id=? AND ai_profile_id=? AND capability='chat'",
      [_owner, _profile],
    );
    var state = await f.ok('GET', _settings);
    // The live private-chat grant is untouched; only the model permit is
    // revoked and must be re-reviewed against the current row revision.
    expect((state['enabled'], state['chatRevision']), (false, 1));
    expect(await f.permitChatRevision(), isNull);
    expect(await f.permitConversation(), isNull);
    await f.ok(
      'PUT',
      _settings,
      body: _schedule(revision: state['revision']! as int),
    );
    expect((await f.ok('GET', _settings))['enabled'], true);
    await f.db.execute(
      "UPDATE providers SET enabled=0 WHERE id='fixture-provider'",
    );
    state = await f.ok('GET', _settings);
    expect((state['enabled'], state['chatRevision']), (false, 1));
    expect(await f.permitChatRevision(), isNull);
    expect(await f.permitConversation(), isNull);
  });

  test(
    'direct pair change revokes and is not revived by a pair restore',
    () async {
      final conversation = await f.prerequisites();
      await f.ok('PUT', _settings, body: _schedule());
      expect((await f.ok('GET', _settings))['enabled'], true);
      final pair = (await f.db.query(
        'SELECT account_low,account_high FROM direct_conversations WHERE id=?',
        [conversation],
      )).single;
      // Rewrite the canonical pair then restore it: the migration trigger must
      // fire on each update and the permit must stay revoked afterwards.
      await f.db.execute(
        'UPDATE direct_conversations SET account_low=? WHERE id=?',
        [_other, conversation],
      );
      await f.db.execute(
        'UPDATE direct_conversations SET account_low=? WHERE id=?',
        [pair['account_low'], conversation],
      );
      final state = await f.ok('GET', _settings);
      expect(state['enabled'], false);
      expect(await f.permitChatRevision(), isNull);
      expect(await f.permitConversation(), isNull);
      expect(
        (await f.call(
          'PUT',
          _settings,
          body: _schedule(
            revision: state['revision']! as int,
            chatRevision: state['chatRevision']! as int,
          ),
        )).status,
        200,
      );
    },
  );

  test('social level change revokes and a restore does not revive', () async {
    await f.prerequisites();
    await f.ok('PUT', _settings, body: _schedule());
    expect((await f.ok('GET', _settings))['enabled'], true);
    await f.ok('PUT', _level, body: {'level': 'L0'});
    await f.ok('PUT', _level, body: {'level': 'L3'});
    final state = await f.ok('GET', _settings);
    expect((state['enabled'], state['chatRevision']), (false, 1));
    expect(await f.permitChatRevision(), isNull);
    expect(await f.permitConversation(), isNull);
    // The restored L3 only re-opens the gate; a fresh review is still required.
    expect((await f.call('PUT', _settings, body: _schedule())).status, 409);
    expect(
      (await f.ok(
        'PUT',
        _settings,
        body: _schedule(revision: state['revision']! as int),
      ))['enabled'],
      true,
    );
  });

  test(
    'consent change revokes and never revives without a fresh review',
    () async {
      await f.prerequisites();
      await f.ok('PUT', _settings, body: _schedule());
      expect((await f.ok('GET', _settings))['enabled'], true);
      await f.ok('DELETE', _baseConsent, body: {'expectedRevision': 1});
      await f.ok('POST', _baseConsent, body: {'expectedRevision': 2});
      final state = await f.ok('GET', _settings);
      expect((state['enabled'], state['chatRevision']), (false, 3));
      expect(await f.permitChatRevision(), isNull);
      expect(await f.permitConversation(), isNull);
      // A review that predates the new grant identity must not enable anything.
      expect((await f.call('PUT', _settings, body: _schedule())).status, 409);
      expect(
        (await f.ok(
          'PUT',
          _settings,
          body: _schedule(
            revision: state['revision']! as int,
            chatRevision: state['chatRevision']! as int,
          ),
        ))['enabled'],
        true,
      );
    },
  );
}

DateTime _utc(int day, int hour, int minute, [int second = 0]) =>
    DateTime.utc(2026, 1, day, hour, minute, second);

Map<String, Object?> _schedule({
  int revision = 0,
  bool enabled = true,
  int chatRevision = 1,
  int globalRevision = 0,
  int localMinute = 540,
  int offset = 0,
  int quietStart = 1380,
  int quietEnd = 480,
  int interval = 1440,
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
};

final class _Fixture {
  _Fixture(this.directory);
  final Directory directory;
  final clock = FakeClock(DateTime.utc(2026, 1, 1, 8, 59, 40));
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
  String modelText = '早安，主人，愿你今天顺利。';
  String modelFinishReason = 'stop';
  bool modelFail = false;

  /// When set, the deterministic model port waits for this gate: used to hold
  /// a generation in flight while the clock or permissions change.
  Future<void>? modelGate;
  late Host host;
  late SqliteMessageStore messages;

  Database get db => host.registry.services.get<Database>();

  OwnerModelProactive get proactive =>
      host.registry.services.get<OwnerModelProactive>();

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
    if (modelFail) {
      return err(FailureCode.modelUnavailable, 'Provider chat unavailable');
    }
    final gate = modelGate;
    if (gate != null) await gate;
    return Ok(
      ChatCompletion(
        text: modelText,
        inputTokens: 3,
        outputTokens: 2,
        totalTokens: 5,
        finishReason: modelFinishReason,
      ),
    );
  }

  Future<void> boot() async {
    final config = HostConfig(dataDir: directory.path);
    final base = defaultModules(config, clock);
    final storage = base.whereType<StorageModule>().single;
    // Registering migration 608 in the default host is the Lead's wiring step in
    // `jingyu_host.dart`. This isolated fixture therefore seeds the same database
    // file with the real migration object first, so the service under test runs
    // against the shipping schema and triggers. Guarded to stay idempotent once
    // that wiring lands.
    final migrations =
        storage.migrations.any(
          (migration) =>
              migration.version == ownerModelProactiveMigration.version,
        )
        ? storage.migrations
        : [...storage.migrations, ownerModelProactiveMigration];
    final seeded = await SqliteDatabase.open(
      storage.databasePath,
      migrations: migrations,
    );
    await seeded.close();
    final messages = SqliteMessageStore(
      database: storage.database,
      cipher: storage.cipher,
      clock: clock,
    );
    this.messages = messages;
    final proactive = OwnerModelProactive(
      database: storage.database,
      messages: messages,
      clock: clock,
      chat: _chat,
      cipher: storage.cipher,
    );
    host = await buildHost(
      config: config,
      clock: clock,
      modules: [
        // The production wiring mounts this module already. Replace it with the
        // fixture's own instance so this test drives poll() deterministically
        // with FakeClock and never starts the real 10s timer.
        ...base.where((module) => module.name != 'owner_model_proactive'),
        OwnerModelProactiveModule(proactive, enableTimer: false),
      ],
      onError: (error, stack) => print('HOST-ERR: $error\n$stack'),
    );
    // R3 M1: in production the proactive service and MessagesModule share one
    // store, so the dispatcher is attached as its follow-up registrar. Mirror
    // that wiring here: the fixture's proactive service appends through its own
    // store instance, while the host's dispatcher runs the queued event lane.
    messages.followUps = host.registry.services.get<AcceptedMessageDispatcher>();
  }

  Future<void> restart() async {
    expect(await host.shutdown(), isEmpty);
    await boot();
  }

  Future<int> pollAt(DateTime now) {
    clock.set(now);
    return proactive.poll();
  }

  /// Persisted permit fields, read straight from migration 608's row so a test
  /// cannot mistake the live private-chat grant for the reviewed permit.
  Future<int?> permitChatRevision() async =>
      (await db.query(
            'SELECT chat_revision FROM owner_model_proactive WHERE owner_id=? AND ai_profile_id=?',
            [_owner, _profile],
          )).singleOrNull?['chat_revision']
          as int?;

  Future<String?> permitConversation() async =>
      (await db.query(
            'SELECT conversation_id FROM owner_model_proactive WHERE owner_id=? AND ai_profile_id=?',
            [_owner, _profile],
          )).singleOrNull?['conversation_id']
          as String?;

  Future<List<Map<String, Object?>>> sync(String id) async =>
      ((await ok(
                'GET',
                Routes.sync.replaceFirst('{conversationId}', id),
              ))['messages']!
              as List)
          .cast<Map<String, Object?>>();

  static Future<_Fixture> create() async {
    final dir = await Directory.systemTemp.createTemp('owner-model-proactive-');
    addTearDown(() => dir.delete(recursive: true));
    final f = _Fixture(dir);
    await f.boot();
    addTearDown(() async => expect(await f.host.shutdown(), isEmpty));
    for (final human in [_owner, _other]) {
      await f.db.execute(
        "INSERT INTO account VALUES(?,?,'human',?,0,'test-only',0,0)",
        [human, human, human == _other ? 1 : 0],
      );
    }
    await f.db.execute("INSERT INTO account VALUES(?,?,'ai',0,0,NULL,0,0)", [
      _ai,
      'Fixture',
    ]);
    await f.db.execute('INSERT INTO ai_operator VALUES(?,?)', [_ai, _owner]);
    await f.db.execute('INSERT INTO ai_profile VALUES(?,?)', [_profile, _ai]);
    final random = Random.secure();
    String hash(String raw) => sha256.convert(utf8.encode(raw)).toString();
    for (final actor in [_owner, _other, _ai]) {
      final token = base64UrlEncode(
        List.generate(16, (_) => random.nextInt(256)),
      ).replaceAll('=', '');
      f.tokens[actor] = token;
      final now = f.clock.now();
      final expires = now.add(const Duration(days: 30)).millisecondsSinceEpoch;
      await f.db.execute('INSERT INTO device VALUES(?,?,?,?,?,?)', [
        '$actor-device',
        actor,
        'Test device',
        hash(token),
        expires,
        now.millisecondsSinceEpoch,
      ]);
      await f.db.execute('INSERT INTO refresh_token VALUES(?,?,?)', [
        '$actor-device',
        hash('refresh-$token'),
        expires,
      ]);
    }
    return f;
  }

  Future<HostResponse> call(
    String method,
    String path, {
    Object? body,
    String? actor = _owner,
    Map<String, String> query = const {},
  }) => host.pipeline.handle(
    HostRequest(
      method: method,
      path: path,
      query: query,
      body: body,
      headers: {if (actor != null) 'authorization': 'Bearer ${tokens[actor]}'},
    ),
  );

  Future<Map<String, Object?>> ok(
    String method,
    String path, {
    Object? body,
  }) async {
    final response = await call(method, path, body: body);
    expect(response.status, 200, reason: '$method $path');
    return (response.json! as Map).cast<String, Object?>();
  }

  Future<String> prerequisites() async {
    final chat = await ok('POST', _baseConsent, body: {'expectedRevision': 0});
    await ok('PUT', _level, body: {'level': 'L3'});
    await budget();
    return chat['conversationId']! as String;
  }

  Future<void> budget({
    int b3 = 100,
    int daily = 500,
    int chat = 400,
    int offset = 0,
  }) async {
    await ok(
      'PUT',
      _budget,
      body: {
        'dailyTokens': daily,
        'offsetMinutes': offset,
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
}
