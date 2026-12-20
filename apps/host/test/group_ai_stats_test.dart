import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/accounts/accounts_sql_store.dart';
import 'package:jingyu_host/src/accounts/db_authenticator.dart';
import 'package:jingyu_host/src/accounts/password_hasher.dart';
import 'package:jingyu_host/src/audit/audit_log.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/models/budget_timezone_migration.dart';
import 'package:jingyu_host/src/models/usage_accounting_migrations.dart';
import 'package:jingyu_host/src/models/usage_meter.dart';
import 'package:jingyu_host/src/models/usage_migrations.dart';
import 'package:jingyu_host/src/social/group_ai_migrations.dart';
import 'package:jingyu_host/src/social/group_ai_policy.dart';
import 'package:jingyu_host/src/social/group_ai_routes.dart';
import 'package:jingyu_host/src/social/social_migrations.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

class _FastHasher extends PasswordHasher {
  @override
  Future<String> hashAsync(String password) async => 'test:$password';

  @override
  Future<bool> verifyAsync(String password, String encodedHash) async =>
      encodedHash == 'test:$password';
}

void main() {
  late Directory directory;
  late SqliteDatabase db;
  late AccountsDomain accounts;
  late FakeClock clock;
  late InMemoryAuditLog audit;
  late Pipeline pipeline;
  late Map<String, AccountId> ids;
  late Map<String, String> tokens;
  const password = 'test-password-long';
  const profileAi = 'profile-ai';
  const profileOther = 'profile-other';
  const today = '2026-11-13';

  Pipeline mounted(Authenticator authenticate) {
    final router = Router();
    mountGroupAiRoutes(
      router,
      db: db,
      clock: clock,
      accounts: accounts,
      audit: audit,
    );
    return Pipeline(router: router, authenticate: authenticate);
  }

  Future<HostResponse> send(
    String method,
    String route, {
    String actor = 'owner',
    String group = 'g',
    String target = 'ai',
    Object? body,
    Map<String, String>? query,
    String? bearer,
    Pipeline? through,
  }) => (through ?? pipeline).handle(
    HostRequest(
      method: method,
      path: route
          .replaceFirst('{conversationId}', group)
          .replaceFirst('{accountId}', ids[target]?.value ?? target),
      headers: {'authorization': 'Bearer ${bearer ?? tokens[actor]}'},
      body: body,
      query: query ?? const {},
    ),
  );

  Future<HostResponse> configure([Map<String, Object?>? body]) =>
      send('PUT', Routes.groupAiSettings, body: body ?? {'dailyCap': 10});

  Future<HostResponse> stats(
    String actor, {
    String group = 'g',
    Map<String, String>? query,
    Object? body,
    String? bearer,
    Pipeline? through,
  }) => send(
    'GET',
    Routes.groupAiStats,
    actor: actor,
    group: group,
    query: query,
    body: body,
    bearer: bearer,
    through: through,
  );

  GroupAiPolicy postingPolicy(String ai) => GroupAiPolicy(
    actorId: ids[ai]!,
    database: db,
    clock: clock,
    budgetDay: (clock) => BudgetDay.fromClock(clock, offsetMinutes: 480),
  );

  Future<void> admit(String ai, String round, {bool mentioned = true}) async {
    final result = await postingPolicy(ai).tryConsumePost(
      ConversationId.parse('g'),
      roundId: round,
      mentioned: mentioned,
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
  }

  Future<void> insertAttempt({
    required String owner,
    required String profile,
    required String requestId,
    required String state,
    String budgetDay = today,
    String origin = 'group',
  }) async {
    await db.execute(
      '''
INSERT INTO usage_attempts(
  owner_id,ai_id,request_id,request_digest,digest_version,capability,
  budget_layer,origin,executor,backend,started_at_utc,budget_day,
  offset_minutes,dispatch_state,state,revision)
VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
''',
      [
        owner,
        profile,
        requestId,
        'digest-$requestId',
        'v1',
        'chatFast',
        'b1FastBrain',
        origin,
        'host',
        'cloud',
        clock.now().toUtc().toIso8601String(),
        budgetDay,
        480,
        'finished',
        state,
        1,
      ],
    );
  }

  Map<String, Object?> aiRow(
    String name, {
    required int usedToday,
    required bool muted,
    required int effectiveIntervalSeconds,
    required String? nextAllowedAt,
  }) => {
    'accountId': ids[name]!.value,
    'usedToday': usedToday,
    'muted': muted,
    'effectiveIntervalSeconds': effectiveIntervalSeconds,
    'nextAllowedAt': nextAllowedAt,
  };

  List<Map<String, Object?>> orderedAiRows(List<Map<String, Object?>> rows) =>
      rows..sort(
        (a, b) =>
            (a['accountId']! as String).compareTo(b['accountId']! as String),
      );

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('group-ai-stats-');
    db = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: [
        ...allMigrations,
        ...accountsMigrations,
        ...socialMigrations,
        aiIdentityMigration,
        groupAiMigration,
        ...usageMigrations,
        budgetTimezoneMigration,
        usageAccountingMigration,
      ],
    );
    clock = FakeClock(DateTime.utc(2026, 11, 13, 12));
    accounts = AccountsDomain(
      store: SqlAccountsStore(db),
      clock: clock,
      hasher: _FastHasher(),
    );
    ids = {};
    tokens = {};
    ids['admin'] = (await accounts.bootstrapAdmin(
      displayName: 'Admin',
      password: password,
    )).value;
    tokens['admin'] = (await accounts.login(
      ids['admin']!,
      password,
      deviceName: 'admin device',
    )).value.accessToken;
    final admin = (await accounts.scope(tokens['admin']!)).value;
    for (final name in ['owner', 'operator', 'outsider']) {
      ids[name] = (await admin.accounts.createHuman(
        displayName: name,
        password: password,
      )).value;
      tokens[name] = (await accounts.login(
        ids[name]!,
        password,
        deviceName: '$name device',
      )).value.accessToken;
    }
    final operator = (await accounts.scope(tokens['operator']!)).value;
    ids['ai'] = (await operator.accounts.createAi(
      operator: ids['operator']!,
      displayName: 'AI',
    )).value;
    ids['otherAi'] = (await admin.accounts.createAi(
      operator: ids['admin']!,
      displayName: 'Other AI',
    )).value;
    await db.execute("INSERT INTO ai_profile VALUES(?,?)", [
      profileAi,
      ids['ai']!.value,
    ]);
    await db.execute("INSERT INTO ai_profile VALUES(?,?)", [
      profileOther,
      ids['otherAi']!.value,
    ]);
    for (final (owner, profile) in [
      ('operator', profileAi),
      ('admin', profileOther),
    ]) {
      await db.execute(
        'INSERT INTO usage_budget(owner_id,ai_id,daily_tokens,layer_limits,capability_limits,offset_minutes) VALUES(?,?,?,?,?,?)',
        [
          ids[owner]!.value,
          profile,
          '100',
          jsonEncode({for (final l in BudgetLayer.values) l.name: '0'}),
          jsonEncode({
            for (final c in [
              'chat',
              'chatFast',
              'vision',
              'imageGen',
              'tts',
              'asr',
              'embedding',
            ])
              c: c == 'chatFast' ? '100' : '0',
          }),
          480,
        ],
      );
    }
    await db.execute(
      "INSERT INTO social_conversations VALUES ('g', ?, 'Group', 'all', 0)",
      [ids['owner']!.value],
    );
    for (final name in ['owner', 'admin', 'operator', 'ai', 'otherAi']) {
      await db.execute("INSERT INTO social_members VALUES ('g', ?, 0, 1)", [
        ids[name]!.value,
      ]);
    }
    // A second group without group AI settings, for the unconfigured case.
    await db.execute(
      "INSERT INTO social_conversations VALUES ('g2', ?, 'Group 2', 'all', 0)",
      [ids['owner']!.value],
    );
    for (final name in ['owner', 'operator']) {
      await db.execute("INSERT INTO social_members VALUES ('g2', ?, 0, 1)", [
        ids[name]!.value,
      ]);
    }
    audit = InMemoryAuditLog();
    pipeline = mounted(DbAuthenticator(accounts).call);
  });

  tearDown(() async {
    await db.close();
    await directory.delete(recursive: true);
  });

  test(
    'member sees group success counts, per-AI effective interval and gap-adjusted next time; cost hidden',
    () async {
      expect(
        (await configure({
          'dailyCap': 5,
          'autonomousInterjection': true,
        })).status,
        200,
      );
      await admit('ai', 'r1');
      await admit('otherAi', 'r1');
      clock.advance(const Duration(seconds: 40));
      await admit('ai', 'r2', mentioned: false);

      final response = await stats('owner');
      expect(response.status, 200);
      expect(response.json, {
        'dailyCap': 5,
        'usedToday': 3,
        'remainingToday': 2,
        'budgetDay': today,
        'perAi': orderedAiRows([
          aiRow(
            'ai',
            usedToday: 2,
            muted: false,
            effectiveIntervalSeconds: 30,
            nextAllowedAt: '2026-11-13T12:10:40.000Z',
          ),
          aiRow(
            'otherAi',
            usedToday: 1,
            muted: false,
            effectiveIntervalSeconds: 30,
            nextAllowedAt: '2026-11-13T12:10:40.000Z',
          ),
        ]),
        'cost': {'visible': false},
      });
    },
  );

  test(
    'ledger operator sees rules-only cost zeros and only their own AI usage',
    () async {
      expect((await configure({'dailyCap': 10})).status, 200);
      expect(
        (await send(
          'PUT',
          Routes.groupAiInterval,
          actor: 'operator',
          body: {'seconds': 0},
        )).status,
        200,
      );
      await admit('ai', 'r1');
      // Another operator's model attempt must never leak into this operator's cost.
      await insertAttempt(
        owner: ids['admin']!.value,
        profile: profileOther,
        requestId: 'other-1',
        state: 'settled',
      );

      final response = await stats('operator');
      expect(response.status, 200);
      final body = response.json! as Map<String, Object?>;
      expect(body['usedToday'], 1);
      expect(body['remainingToday'], 9);
      expect(body['cost'], {
        'visible': true,
        'modelCalls': 0,
        'settled': 0,
        'pendingReview': 0,
        'noCharge': 0,
        'costKnown': true,
      });
      expect(
        body['perAi'],
        orderedAiRows([
          aiRow(
            'ai',
            usedToday: 1,
            muted: false,
            effectiveIntervalSeconds: 30,
            nextAllowedAt: '2026-11-13T12:00:30.000Z',
          ),
          aiRow(
            'otherAi',
            usedToday: 0,
            muted: false,
            effectiveIntervalSeconds: 30,
            nextAllowedAt: null,
          ),
        ]),
      );
    },
  );

  test(
    'pendingReview and reserved attempts are never zeroed; success count stays independent',
    () async {
      expect((await configure({'dailyCap': 10})).status, 200);
      for (final state in [
        'settled',
        'pendingReview',
        'noCharge',
        'reserved',
      ]) {
        await insertAttempt(
          owner: ids['operator']!.value,
          profile: profileAi,
          requestId: 'group-$state',
          state: state,
        );
      }
      // Distinct AI success counters: no admissions exist, so success is 0.
      var response = await stats('operator');
      expect(response.status, 200);
      var body = response.json! as Map<String, Object?>;
      expect(body['usedToday'], 0);
      expect(body['cost'], {
        'visible': true,
        'modelCalls': 4,
        'settled': 1,
        'pendingReview': 1,
        'noCharge': 1,
        'costKnown': false,
      });

      // The other operator sees only their own ledger (no attempts -> known 0),
      // and the group owner (not a ledger subject) still sees nothing.
      expect(((await stats('admin')).json! as Map)['cost'], {
        'visible': true,
        'modelCalls': 0,
        'settled': 0,
        'pendingReview': 0,
        'noCharge': 0,
        'costKnown': true,
      });
      expect(((await stats('owner')).json! as Map)['cost'], {'visible': false});

      // Resolving the unknown rows makes the cost known without touching success.
      await db.execute(
        "DELETE FROM usage_attempts WHERE state IN ('pendingReview','reserved')",
      );
      response = await stats('operator');
      body = response.json! as Map<String, Object?>;
      expect(body['usedToday'], 0);
      expect(body['cost'], {
        'visible': true,
        'modelCalls': 2,
        'settled': 1,
        'pendingReview': 0,
        'noCharge': 1,
        'costKnown': true,
      });
    },
  );

  test(
    'other-budget-day attempts and admissions are not counted as today',
    () async {
      expect((await configure({'dailyCap': 10})).status, 200);
      final yesterdayMs = clock.now().toUtc().millisecondsSinceEpoch - 86400000;
      await db.execute(
        'INSERT INTO group_ai_admissions(group_id,ai_id,round_id,mentioned,posted_at,budget_day,offset_minutes) VALUES(?,?,?,?,?,?,?)',
        [
          'g',
          ids['ai']!.value,
          'round-yesterday',
          1,
          yesterdayMs,
          '2026-11-12',
          480,
        ],
      );
      await insertAttempt(
        owner: ids['operator']!.value,
        profile: profileAi,
        requestId: 'yesterday',
        state: 'settled',
        budgetDay: '2026-11-12',
      );
      var body = (await stats('operator')).json! as Map<String, Object?>;
      expect(body['usedToday'], 0);
      expect(body['cost'], {
        'visible': true,
        'modelCalls': 0,
        'settled': 0,
        'pendingReview': 0,
        'noCharge': 0,
        'costKnown': true,
      });

      await admit('ai', 'r1');
      await insertAttempt(
        owner: ids['operator']!.value,
        profile: profileAi,
        requestId: 'today',
        state: 'settled',
      );
      body = (await stats('operator')).json! as Map<String, Object?>;
      expect(body['usedToday'], 1);
      expect((body['cost']! as Map)['modelCalls'], 1);
      expect((body['cost']! as Map)['settled'], 1);
    },
  );

  test(
    'empty group reports configured budget day and null next times',
    () async {
      expect((await configure({'dailyCap': 10})).status, 200);
      final response = await stats('owner');
      expect(response.status, 200);
      expect(response.json, {
        'dailyCap': 10,
        'usedToday': 0,
        'remainingToday': 10,
        'budgetDay': today,
        'perAi': orderedAiRows([
          aiRow(
            'ai',
            usedToday: 0,
            muted: false,
            effectiveIntervalSeconds: 30,
            nextAllowedAt: null,
          ),
          aiRow(
            'otherAi',
            usedToday: 0,
            muted: false,
            effectiveIntervalSeconds: 30,
            nextAllowedAt: null,
          ),
        ]),
        'cost': {'visible': false},
      });
    },
  );

  test(
    'muted AI is reported as muted; legacy loose settings read back effectively',
    () async {
      expect((await configure({'dailyCap': 10})).status, 200);
      // Legacy row: 0s baseline, max_per_round=4, gap=0s, autonomous enabled.
      await db.execute(
        "UPDATE group_ai_settings SET min_interval_ms=0, max_per_round=4, interjection_gap_ms=0, autonomous_interjection=1 WHERE group_id='g'",
      );
      expect(
        (await send('PUT', Routes.groupAiMute, body: {'muted': true})).status,
        200,
      );
      await admit('otherAi', 'r1');
      clock.advance(const Duration(seconds: 30));
      // ai is muted, so otherAi takes the second (autonomous) post at the 30s floor.
      await admit('otherAi', 'r2', mentioned: false);
      final body = (await stats('owner')).json! as Map<String, Object?>;
      expect(body['usedToday'], 2);
      expect(body['cost'], {'visible': false});
      final rows = {
        for (final row in body['perAi']! as List)
          (row as Map)['accountId']: row,
      };
      final ai = rows[ids['ai']!.value]!;
      expect(ai['muted'], isTrue);
      expect(ai['effectiveIntervalSeconds'], 30);
      expect(ai['nextAllowedAt'], '2026-11-13T12:10:30.000Z');
      final other = rows[ids['otherAi']!.value]!;
      expect(other['muted'], isFalse);
      // 12:00:30 + 30s interval vs 12:00:30 + 600s normalized autonomous gap.
      expect(other['nextAllowedAt'], '2026-11-13T12:10:30.000Z');
      // The legacy GET readback stays the 6-key shape with effective values.
      expect((await send('GET', Routes.groupAiSettings)).json, {
        'dailyCap': 10,
        'minIntervalSeconds': 30,
        'maxPerRound': 1,
        'autonomousInterjection': true,
        'interjectionGapSeconds': 600,
        'hosting': false,
      });
    },
  );

  test('permissions and strict request validation', () async {
    expect((await stats('outsider')).status, 404);
    expect((await stats('owner', group: 'missing')).status, 404);
    expect((await stats('owner', group: 'g2')).status, 404);
    expect((await stats('owner', group: 'bad id')).status, 400);
    expect((await stats('owner', query: {'x': '1'})).status, 400);
    expect((await stats('owner', body: <String, Object?>{})).status, 400);
    expect((await stats('owner', bearer: 'invalid')).status, 401);
    expect((await configure()).status, 200);
    expect((await stats('outsider')).status, 404);
    expect((await stats('operator')).status, 200);
    await db.execute('UPDATE account SET disabled=1 WHERE id=?', [
      ids['owner']!.value,
    ]);
    expect((await stats('owner')).status, 401);
    expect((await stats('operator')).status, 200);
  });
}
