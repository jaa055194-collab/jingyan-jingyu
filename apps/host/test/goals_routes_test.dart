/// CR-06 共同目标认证 HTTP 路由测试：使用真实默认宿主装配（buildHost）+
/// 真实认证（DbAuthenticator）与真实 SQLite/AES 存储，覆盖 401/404/400/409、
/// CRUD 往返、同日幂等、跨 owner 隔离与响应不泄漏正文。
library;

import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/accounts/accounts_sql_store.dart';
import 'package:jingyu_host/src/accounts/password_hasher.dart';
import 'package:jingyu_host/src/storage/database.dart';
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
  const password = 'goals-routes-test-password';
  late Directory directory;
  late Host host;
  late Database db;
  late AccountsDomain accounts;
  late FakeClock clock;
  late String ownerToken;
  late String otherToken;
  late String ownerId;
  late String otherId;
  late String ownerAiId;
  late String otherAiId;
  const ownerGoalTitle = '每日晨跑';
  const ownerGoalNote = '沿江五公里';

  Future<HostResponse> call(
    String method,
    String path, {
    String? token,
    Object? body,
    Map<String, String>? query,
  }) => host.pipeline.handle(
    HostRequest(
      method: method,
      path: path,
      headers: {if (token != null) 'authorization': 'Bearer $token'},
      body: body,
      query: query ?? const {},
    ),
  );

  Future<Map<String, Object?>> createGoal({
    String? token,
    String? subject,
    String title = ownerGoalTitle,
    String? note = ownerGoalNote,
    int offset = 480,
  }) async {
    final response = await call(
      'POST',
      Routes.goals,
      token: token ?? ownerToken,
      body: {
        'subjectAccountId': subject ?? ownerId,
        'title': title,
        'note': note,
        'utcOffsetMinutes': offset,
      },
    );
    expect(response.status, 200, reason: response.encodeBody());
    return response.json! as Map<String, Object?>;
  }

  String goalPath(String id) =>
      Routes.goal.replaceFirst('{goalId}', Uri.encodeComponent(id));
  String checksPath(String id) =>
      Routes.goalChecks.replaceFirst('{goalId}', Uri.encodeComponent(id));

  String goalId(Map<String, Object?> created) =>
      (created['goal']! as Map)['id']! as String;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('goals-routes-');
    clock = FakeClock(DateTime.utc(2026, 11, 29, 2));
    host = await buildHost(
      config: HostConfig(dataDir: directory.path),
      clock: clock,
    );
    db = host.registry.services.get<Database>();
    accounts = AccountsDomain(
      store: SqlAccountsStore(db),
      clock: clock,
      hasher: _FastHasher(),
    );
    ownerId = (await accounts.bootstrapAdmin(
      displayName: 'Owner',
      password: password,
    )).value.value;
    ownerToken = (await accounts.login(
      AccountId.parse(ownerId),
      password,
      deviceName: 'owner-device',
    )).value.accessToken;
    final ownerSession = (await accounts.scope(ownerToken)).value;
    otherId = (await ownerSession.accounts.createHuman(
      displayName: 'Other',
      password: password,
    )).value.value;
    ownerAiId = (await ownerSession.accounts.createAi(
      operator: AccountId.parse(ownerId),
      displayName: '小鲸',
    )).value.value;
    otherToken = (await accounts.login(
      AccountId.parse(otherId),
      password,
      deviceName: 'other-device',
    )).value.accessToken;
    final otherSession = (await accounts.scope(otherToken)).value;
    otherAiId = (await otherSession.accounts.createAi(
      operator: AccountId.parse(otherId),
      displayName: '别的AI',
    )).value.value;
  });

  tearDown(() async {
    await host.shutdown();
    await directory.delete(recursive: true);
  });

  test(
    'default host registers goals module, service and both migrations',
    () async {
      expect(host.registry.moduleNames, contains('goals'));
      expect(host.registry.services.maybeGet<GoalService>(), isNotNull);
      final tables = await db.query(
        "SELECT name FROM sqlite_master WHERE type = 'table' AND name IN ('goals','goal_checks') ORDER BY name",
      );
      expect(tables.map((row) => row['name']), ['goal_checks', 'goals']);
      final applied = await db.query(
        'SELECT version FROM schema_migrations WHERE version = 811',
      );
      expect(applied, hasLength(1));
    },
  );

  test('anonymous callers get 401 on every goals route', () async {
    final goal = await createGoal();
    final id = goalId(goal);
    for (final (method, path) in <(String, String)>[
      ('GET', Routes.goals),
      ('POST', Routes.goals),
      ('PATCH', goalPath(id)),
      ('POST', checksPath(id)),
      ('DELETE', checksPath(id)),
    ]) {
      final response = await call(method, path);
      expect(response.status, 401, reason: '$method $path');
    }
  });

  test(
    'authenticated CRUD roundtrip returns server streaks and no plaintext at rest',
    () async {
      final created = await createGoal();
      expect(created.keys, ['goal']);
      final item = created['goal']! as Map;
      expect(item['title'], ownerGoalTitle);
      expect(item['note'], ownerGoalNote);
      expect(item['subjectAccountId'], ownerId);
      expect(item['subjectDisplayName'], 'Owner');
      expect(item['cadence'], 'daily');
      expect(item['utcOffsetMinutes'], 480);
      expect(item['checkDay'], '2026-11-29');
      expect(item['currentStreak'], 0);
      expect(item['recentDays'], hasLength(7));
      final id = item['id']! as String;
      expect(await db.query('SELECT title FROM goals WHERE id = ?', [id]), [
        {'title': isA<String>()},
      ]);
      final stored = (await db.query(
        'SELECT title, note FROM goals WHERE id = ?',
        [id],
      )).single;
      final serialized = jsonEncode(stored);
      expect(serialized, isNot(contains(ownerGoalTitle)));
      expect(serialized, isNot(contains(ownerGoalNote)));

      final listed = await call('GET', Routes.goals, token: ownerToken);
      expect(listed.status, 200);
      final rows = listed.json! as List;
      expect(rows, hasLength(1));
      expect((rows.single as Map)['id'], id);

      final patched = await call(
        'PATCH',
        goalPath(id),
        token: ownerToken,
        body: {'title': '晚间阅读', 'note': null},
      );
      expect(patched.status, 200, reason: patched.encodeBody());
      expect((patched.json! as Map)['goal'], containsPair('title', '晚间阅读'));
      expect((patched.json! as Map)['goal'], containsPair('note', isNull));
    },
  );

  test('strict validation returns 400 and never writes', () async {
    final valid = {
      'subjectAccountId': ownerId,
      'title': '目标',
      'note': null,
      'utcOffsetMinutes': 480,
    };
    final badBodies = <Object?>[
      null,
      [],
      {},
      {...valid, 'unknown': 1},
      {...valid, 'title': ''},
      {...valid, 'title': 'x' * 101},
      {...valid, 'note': 'n' * 501},
      {...valid, 'note': 7},
      {...valid, 'utcOffsetMinutes': -721},
      {...valid, 'utcOffsetMinutes': 841},
      {...valid, 'utcOffsetMinutes': '480'},
      {...valid, 'subjectAccountId': 'bad/id'},
      {...valid, 'cadence': 'weekly'},
    ];
    for (final body in badBodies) {
      final response = await call(
        'POST',
        Routes.goals,
        token: ownerToken,
        body: body,
      );
      expect(response.status, 400, reason: '$body');
    }
    // A human/AI outside the caller's operator scope is answered as not found,
    // never leaking whether the account exists.
    for (final subject in [otherId, otherAiId, 'nobody']) {
      expect(
        (await call(
          'POST',
          Routes.goals,
          token: ownerToken,
          body: {...valid, 'subjectAccountId': subject},
        )).status,
        404,
      );
    }
    expect(await db.query('SELECT id FROM goals'), isEmpty);

    // Query parameters and oversized/malformed writes are rejected too.
    expect(
      (await call(
        'GET',
        Routes.goals,
        token: ownerToken,
        query: {'owner': otherId},
      )).status,
      400,
    );
    expect(
      (await call('GET', Routes.goals, token: ownerToken, body: {})).status,
      400,
    );
    final created = await createGoal();
    final id = goalId(created);
    for (final body in <Object?>[
      null,
      [],
      {},
      {'title': ''},
      {'title': 'x' * 101},
      {'note': 7},
      {'archived': 'yes'},
      {'ownerAccountId': otherId},
    ]) {
      final response = await call(
        'PATCH',
        goalPath(id),
        token: ownerToken,
        body: body,
      );
      expect(response.status, 400, reason: 'PATCH $body');
    }
    // Check-in/undo are bodyless: no client date or note is accepted.
    for (final body in <Object?>[
      {},
      {'checkDay': '2020-01-01'},
      {'note': 'x'},
    ]) {
      expect(
        (await call(
          'POST',
          checksPath(id),
          token: ownerToken,
          body: body,
        )).status,
        400,
      );
    }
    expect(await db.query('SELECT * FROM goal_checks'), isEmpty);
  });

  test('cross-owner goals are invisible and non-writable (404)', () async {
    final created = await createGoal();
    final id = goalId(created);
    expect((await call('GET', Routes.goals, token: otherToken)).json, isEmpty);
    for (final (method, path, body) in <(String, String, Object?)>[
      ('PATCH', goalPath(id), {'archived': true}),
      ('POST', checksPath(id), null),
      ('DELETE', checksPath(id), null),
    ]) {
      final response = await call(method, path, token: otherToken, body: body);
      expect(response.status, 404, reason: '$method $path');
    }
    expect(await db.query('SELECT * FROM goal_checks'), isEmpty);
    expect(
      (await db.query('SELECT archived_at FROM goals')).single['archived_at'],
      isNull,
    );
  });

  test('check-in is idempotent per server day and undo is explicit', () async {
    final id = goalId(await createGoal());
    final first = await call('POST', checksPath(id), token: ownerToken);
    expect(first.status, 200, reason: first.encodeBody());
    final firstJson = first.json! as Map;
    expect(firstJson['duplicate'], isFalse);
    expect((firstJson['goal']! as Map)['checkedToday'], isTrue);
    expect((firstJson['goal']! as Map)['currentStreak'], 1);
    expect(await db.query('SELECT * FROM goal_checks'), hasLength(1));

    final second = await call('POST', checksPath(id), token: ownerToken);
    expect(second.status, 200);
    expect((second.json! as Map)['duplicate'], isTrue);
    expect(await db.query('SELECT * FROM goal_checks'), hasLength(1));

    final undo = await call('DELETE', checksPath(id), token: ownerToken);
    expect(undo.status, 200);
    expect((undo.json! as Map)['removed'], isTrue);
    expect(((undo.json! as Map)['goal']! as Map)['checkedToday'], isFalse);
    final again = await call('DELETE', checksPath(id), token: ownerToken);
    expect((again.json! as Map)['removed'], isFalse);
    expect(await db.query('SELECT * FROM goal_checks'), isEmpty);
  });

  test(
    'archived goals reject new check-ins with 409 until unarchived',
    () async {
      final id = goalId(await createGoal());
      final archived = await call(
        'PATCH',
        goalPath(id),
        token: ownerToken,
        body: {'archived': true},
      );
      expect(archived.status, 200);
      expect(
        ((archived.json! as Map)['goal']! as Map)['archivedAt'],
        isNotNull,
      );
      final blocked = await call('POST', checksPath(id), token: ownerToken);
      expect(blocked.status, 409);
      expect(blocked.json, {'error': 'conflict'});

      final restored = await call(
        'PATCH',
        goalPath(id),
        token: ownerToken,
        body: {'archived': false},
      );
      expect(restored.status, 200);
      expect(((restored.json! as Map)['goal']! as Map)['archivedAt'], isNull);
      expect(
        (await call('POST', checksPath(id), token: ownerToken)).status,
        200,
      );
    },
  );

  test('AI subject goals belong to the owner scope only', () async {
    final aiGoal = await createGoal(subject: ownerAiId, title: '每日喝水');
    final item = aiGoal['goal']! as Map;
    expect(item['subjectAccountId'], ownerAiId);
    expect(item['subjectDisplayName'], '小鲸');
    expect((await call('GET', Routes.goals, token: otherToken)).json, isEmpty);
    expect(
      (await call(
        'PATCH',
        goalPath(item['id']! as String),
        token: otherToken,
        body: {'archived': true},
      )).status,
      404,
    );
  });

  test('audit records ids and actions only, never the title or note', () async {
    final id = goalId(await createGoal());
    await call('POST', checksPath(id), token: ownerToken);
    await call(
      'PATCH',
      goalPath(id),
      token: ownerToken,
      body: {'archived': true},
    );
    final audit = await db.query(
      'SELECT actor_id, action, target_kind, target_id, meta FROM audit_log ORDER BY id',
    );
    expect(audit.map((row) => row['action']), [
      'goal.create',
      'goal.check',
      'goal.archive',
    ]);
    expect(audit.every((row) => row['target_kind'] == 'goal'), isTrue);
    expect(audit.every((row) => row['target_id'] == id), isTrue);
    final serialized = jsonEncode(audit);
    expect(serialized, isNot(contains(ownerGoalTitle)));
    expect(serialized, isNot(contains(ownerGoalNote)));
  });
}
