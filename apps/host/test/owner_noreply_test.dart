import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_host/src/ai/noreply/owner_noreply.dart';
import 'package:jingyu_host/src/ai/noreply/owner_noreply_module.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

const _owner = 'nr-owner';
const _other = 'nr-other';
const _ai = 'nr-ai';
const _profile = 'nr-profile';
const _base = '/api/v1/ai-profiles/$_profile/noreply';

void main() {
  late _Fixture f;
  setUp(() async => f = await _Fixture.create());
  tearDown(() async => f.db.close());

  test('the projection is owner-only and refuses unknown keys', () async {
    expect((await f.call('GET', _base, actor: null)).status, 401);
    expect((await f.call('GET', _base, actor: _other)).status, 404);
    expect(
      (await f.call('GET', '/api/v1/ai-profiles/missing/noreply')).status,
      404,
    );
    expect(
      (await f.call('POST', '$_base/delivery', body: const {'sourceKind': 'x'}))
          .status,
      400,
    );
    expect(
      (await f.call('POST', '$_base/resume', body: const {'itemId': 'g-1'}))
          .status,
      400,
    );
    expect((await f.call('GET', _base)).headers['Cache-Control'], 'no-store');
  });

  test('scheduled deliveries are never counted as unanswered', () async {
    final response = await f.call(
      'POST',
      '$_base/delivery',
      body: const {'sourceKind': 'scheduled', 'itemId': 's-1'},
    );
    expect(response.status, 200);
    expect((response.json as Map)['counted'], isFalse);
    expect((response.json as Map)['reason'], 'scheduled_not_counted');
    expect(await f.count('owner_noreply_items'), 0);
  });

  test('unanswered deliveries keep counters but never auto-pause or block', () async {
    final first = await f.deliver('owner_rule_greeting', 'g-1');
    expect((first.json as Map)['counted'], isTrue);
    expect((first.json as Map)['paused'], isFalse);

    await f.deliver('owner_model_proactive', 'p-1');
    final second = await f.deliver('owner_rule_greeting', 'g-1');
    // R3/T2 removed the two-unanswered auto pause: counters stay informational.
    expect((second.json as Map)['paused'], isFalse);
    expect((second.json as Map)['pauseReason'], isNull);
    expect((second.json as Map)['unansweredStreak'], 2);

    final state = await f.call('GET', _base);
    final items = ((state.json as Map)['items'] as List)
        .cast<Map<String, Object?>>();
    final byId = {
      for (final item in items) '${item['sourceKind']}:${item['itemId']}': item,
    };
    expect(byId['owner_rule_greeting:g-1']!['paused'], isFalse);
    expect(byId['owner_rule_greeting:g-1']!['unansweredStreak'], 2);
    expect(byId['owner_model_proactive:p-1']!['paused'], isFalse);
    expect((state.json as Map)['pausedItems'], 0);

    final third = await f.deliver('owner_rule_greeting', 'g-1');
    expect((third.json as Map)['counted'], isTrue);
    expect((third.json as Map)['unansweredStreak'], 3);
  });

  test('migration 1316 unpauses only items auto-paused by two unanswered', () async {
    final dir = await Directory.systemTemp.createTemp('noreply-unblock-');
    addTearDown(() => dir.delete(recursive: true));
    final path = '${dir.path}/host.sqlite';
    final before = await SqliteDatabase.open(
      path,
      migrations: defaultMigrationPlan()
          .where((m) => m.version != 1316)
          .toList(),
    );
    Future<void> row(String item, int paused, String? reason) => before.execute(
      '''INSERT INTO owner_noreply_items
(owner_id,ai_profile_id,source_kind,item_id,delivered_count,unanswered_streak,paused,pause_reason,updated_at)
VALUES(?,?,?,?,2,2,?,?,'2026-12-16T00:00:00.000Z')''',
      [_owner, _profile, 'owner_rule_greeting', item, paused, reason],
    );
    await row('auto', 1, 'two_unanswered');
    await row('other', 1, 'owner_manual');
    await row('active', 0, null);
    await before.close();

    final after = await SqliteDatabase.open(
      path,
      migrations: defaultMigrationPlan(),
    );
    addTearDown(after.close);
    final rows = {
      for (final r in await after.query(
        'SELECT item_id,paused,pause_reason,unanswered_streak FROM owner_noreply_items',
      ))
        r['item_id']! as String: r,
    };
    expect(rows['auto']!['paused'], 0);
    expect(rows['auto']!['pause_reason'], isNull);
    expect(rows['auto']!['unanswered_streak'], 0);
    // Any other pause reason is not provably from the removed rule.
    expect(rows['other']!['paused'], 1);
    expect(rows['other']!['pause_reason'], 'owner_manual');
    expect(rows['active']!['paused'], 0);
  });

  test('a reply clears the streak and resumes, and resume is explicit',
      () async {
    await f.deliver('owner_rule_greeting', 'g-1');
    await f.deliver('owner_rule_greeting', 'g-1');
    final replied = await f.call('POST', '$_base/response', body: const {});
    expect(replied.status, 200);
    expect((replied.json as Map)['cleared'], 1);

    final state = await f.call('GET', _base);
    final item = ((state.json as Map)['items'] as List)
        .cast<Map<String, Object?>>()
        .single;
    expect(item['paused'], isFalse);
    expect(item['unansweredStreak'], 0);
    expect(item['pauseReason'], isNull);

    await f.deliver('owner_rule_greeting', 'g-2');
    await f.deliver('owner_rule_greeting', 'g-2');
    final resumed = await f.call(
      'POST',
      '$_base/resume',
      body: const {'sourceKind': 'owner_rule_greeting', 'itemId': 'g-2'},
    );
    expect(resumed.status, 200);
    expect((resumed.json as Map)['paused'], isFalse);
  });

  test('visibility health reads the real counters', () async {
    await f.deliver('owner_rule_greeting', 'g-1');
    final row = (await f.db.query(
      'SELECT COUNT(*) AS n FROM owner_noreply_items WHERE unanswered_streak > 0',
    )).single['n'];
    expect(row, 1);
    expect(jsonEncode(await f.stateJson()), contains('owner_rule_greeting'));
  });
}

final class _Fixture {
  _Fixture(this.db, this.tokens);
  final SqliteDatabase db;
  final Map<String, String> tokens;
  late OwnerNoReplyModule module;
  late Pipeline pipeline;

  static Future<_Fixture> create() async {
    final db = await SqliteDatabase.open(
      ':memory:',
      migrations: defaultMigrationPlan(),
    );
    final tokens = <String, String>{};

    for (final human in [_owner, _other]) {
      await db.execute(
        "INSERT INTO account VALUES(?,?,'human',0,0,'test-only',0,0)",
        [human, human],
      );
    }
    await db.execute("INSERT INTO account VALUES(?,?,'ai',0,0,NULL,0,0)", [
      _ai,
      'NoReply AI',
    ]);
    await db.execute('INSERT INTO ai_operator VALUES(?,?)', [_ai, _owner]);
    await db.execute('INSERT INTO ai_profile VALUES(?,?)', [_profile, _ai]);

    final random = Random.secure();
    String hash(String raw) => sha256.convert(utf8.encode(raw)).toString();
    for (final actor in [_owner, _other]) {
      final token = base64UrlEncode(
        List.generate(16, (_) => random.nextInt(256)),
      ).replaceAll('=', '');
      tokens[actor] = token;
      const now = 1767225600000;
      await db.execute('INSERT INTO device VALUES(?,?,?,?,?,?)', [
        '$actor-device',
        actor,
        'Test device',
        hash(token),
        now + 2592000000,
        now,
      ]);
      await db.execute('INSERT INTO refresh_token VALUES(?,?,?)', [
        '$actor-device',
        hash('refresh-$token'),
        now + 2592000000,
      ]);
    }

    final fixture = _Fixture(db, tokens);
    fixture.module = OwnerNoReplyModule(
      OwnerNoReply(database: db, clock: FakeClock(DateTime.utc(2026, 1, 1))),
      fixture.auth,
    );
    final router = Router();
    fixture.module.mount(router);
    fixture.pipeline = Pipeline(router: router, authenticate: fixture.auth);
    return fixture;
  }

  Future<Principal?> auth(HostRequest request) async {
    final header = request.headers['authorization'];
    if (header == null || !header.startsWith('Bearer ')) return null;
    final bearer = header.substring(7).trim();
    for (final entry in tokens.entries) {
      if (entry.value == bearer) {
        return Principal(accountId: entry.key, deviceId: '${entry.key}-device');
      }
    }
    return null;
  }

  Future<HostResponse> deliver(String sourceKind, String itemId) => call(
    'POST',
    '$_base/delivery',
    body: {'sourceKind': sourceKind, 'itemId': itemId},
  );

  Future<Map<String, Object?>> stateJson() async =>
      ((await call('GET', _base)).json as Map).cast<String, Object?>();

  Future<HostResponse> call(
    String method,
    String path, {
    Object? body,
    String? actor = _owner,
  }) {
    final uri = Uri.parse(path);
    return pipeline.handle(
      HostRequest(
        method: method,
        path: uri.path,
        query: uri.queryParameters,
        body: body,
        headers: {
          if (actor != null) 'authorization': 'Bearer ${tokens[actor]}',
        },
      ),
    );
  }

  Future<int> count(String table) async =>
      (await db.query('SELECT COUNT(*) AS n FROM $table')).single['n']! as int;
}
