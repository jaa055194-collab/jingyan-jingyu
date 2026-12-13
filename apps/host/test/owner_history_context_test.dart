import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/ai/memory/owner_history_context.dart';
import 'package:jingyu_host/src/ai/memory/owner_history_context_migration.dart';
import 'package:jingyu_host/src/ai/memory/owner_history_context_module.dart';
import 'package:jingyu_host/src/brain/owner_reply_attempts_migration.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/models/binding_migrations.dart';
import 'package:jingyu_host/src/models/models_migrations.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

const _owner = 'history-context-owner';
const _other = 'history-context-other';
const _ai = 'history-context-ai';
const _profile = 'history-context-profile';
const _path = '/api/v1/ai-profiles/$_profile/owner-history-context';

void main() {
  late _Fixture f;
  setUp(() async => f = await _Fixture.create());
  tearDown(() async => f.db.close());

  test('default is enabled, revision 0 and reading writes no row', () async {
    final read = await f.service.settings(owner: _owner, aiId: _profile);
    expect(read.isOk, isTrue, reason: read.failureOrNull?.message);
    expect(read.value, {
      'revision': 0,
      'enabled': true,
      'defaults': true,
      'updatedAt': null,
    });
    expect(await f.db.query('SELECT * FROM owner_history_context'), isEmpty);
  });

  test('the AI account id resolves to the same row', () async {
    final byProfile = await f.service.settings(owner: _owner, aiId: _profile);
    final byAccount = await f.service.settings(owner: _owner, aiId: _ai);
    expect(byAccount.isOk, isTrue, reason: byAccount.failureOrNull?.message);
    expect(byAccount.value['revision'], byProfile.value['revision']);
    await f.setEnabled(false);
    final after = await f.service.settings(owner: _owner, aiId: _ai);
    expect(after.value['enabled'], false);
  });

  test('settings are strict, CAS-bound and audited without body', () async {
    final router = Router();
    OwnerHistoryContextModule(f.service, f.auth).mount(router);
    final pipeline = Pipeline(router: router, authenticate: f.auth);
    Future<HostResponse> call(
      String method,
      String path, {
      Object? body,
      String? actor = _owner,
    }) => pipeline.handle(
      HostRequest(
        method: method,
        path: path,
        body: body,
        headers: {
          if (actor != null) 'authorization': 'Bearer ${f.tokens[actor]}',
        },
      ),
    );

    expect((await call('GET', _path, actor: null)).status, 401);
    expect((await call('GET', _path, actor: _other)).status, 404);
    expect((await call('GET', _path, body: {'a': 1})).status, 400);
    expect(
      (await call('PUT', _path, body: {'expectedRevision': 0})).status,
      400,
    );
    expect(
      (await call(
        'PUT',
        _path,
        body: {'expectedRevision': 0, 'enabled': 'yes'},
      )).status,
      400,
    );
    expect(
      (await call(
        'PUT',
        _path,
        body: {'expectedRevision': 9, 'enabled': false},
      )).status,
      409,
    );

    final disabled = await call(
      'PUT',
      _path,
      body: {'expectedRevision': 0, 'enabled': false},
    );
    expect(disabled.status, 200);
    expect((disabled.json as Map)['enabled'], false);
    expect((disabled.json as Map)['revision'], 1);
    expect(
      (await call(
        'PUT',
        _path,
        body: {'expectedRevision': 0, 'enabled': true},
      )).status,
      409,
    );
    final enabled = await call(
      'PUT',
      _path,
      body: {'expectedRevision': 1, 'enabled': true},
    );
    expect(enabled.status, 200);
    expect((enabled.json as Map)['enabled'], true);
    expect((enabled.json as Map)['revision'], 2);

    final audit = await f.db.query(
      "SELECT * FROM audit_log WHERE action='owner_history_context.settings'",
    );
    expect(audit.length, 2);
    for (final row in audit) {
      final meta = jsonDecode(row['meta'] as String) as Map;
      expect(meta.keys.toSet(), {'enabled', 'revision'});
      expect(meta.containsKey('text'), isFalse);
    }
  });

  test('turn use needs the switch and a live recipient', () async {
    expect(await f.turnUse(), isNotNull);
    await f.setEnabled(false);
    expect(await f.turnUse(), isNull);
    await f.setEnabled(true);
    await f.db.execute('UPDATE providers SET enabled=0');
    expect(await f.turnUse(), isNull);
  });

  test('freshness fails after a switch change, a revision change or a new '
      'recipient', () async {
    final use = (await f.turnUse())!;
    expect(await f.isFresh(use), isTrue);

    await f.setEnabled(false);
    expect(await f.isFresh(use), isFalse);
    await f.setEnabled(true);
    expect(await f.isFresh(use), isFalse, reason: 'revision moved');

    final current = (await f.turnUse())!;
    expect(await f.isFresh(current), isTrue);
    await f.db.execute(
      'UPDATE model_bindings SET model=? WHERE ai_profile_id=?',
      ['other-model', _profile],
    );
    expect(await f.isFresh(current), isFalse);
  });
}

final class _Fixture {
  _Fixture(this.db, this.clock, this.tokens);

  final SqliteDatabase db;
  final FakeClock clock;
  final Map<String, String> tokens;
  late OwnerHistoryContext service;

  static Future<_Fixture> create() async {
    final db = await SqliteDatabase.open(
      ':memory:',
      migrations: [
        ...allMigrations,
        ...accountsMigrations,
        aiIdentityMigration,
        ...modelsMigrations,
        bindingMigration,
        ownerReplyAttemptsMigration,
        ...ownerHistoryContextMigrations,
      ],
    );
    final clock = FakeClock(DateTime.utc(2026, 12, 14));
    final tokens = <String, String>{};

    for (final human in [_owner, _other]) {
      await db.execute(
        "INSERT INTO account VALUES(?,?,'human',0,0,'test-only',0,0)",
        [human, human],
      );
    }
    await db.execute("INSERT INTO account VALUES(?,?,'ai',0,0,NULL,0,0)", [
      _ai,
      'Fixture AI',
    ]);
    await db.execute('INSERT INTO ai_operator VALUES(?,?)', [_ai, _owner]);
    await db.execute('INSERT INTO ai_profile VALUES(?,?)', [_profile, _ai]);
    await db.execute(
      'INSERT INTO providers(owner_id,id,name,base_url,encrypted_key,key_mask,enabled,capabilities,kind)'
      " VALUES(?,?,?,?,?,?,1,'[\"chat\"]','cloud')",
      [_owner, 'prov', 'Synthetic', 'https://192.0.2.1/v1', 'v1:test', '****'],
    );
    await db.execute(
      'INSERT INTO model_bindings(owner_id,ai_profile_id,capability,provider_id,model)'
      " VALUES(?,?,'chat',?,?)",
      [_owner, _profile, 'prov', 'fixture-model'],
    );

    final random = Random.secure();
    String hash(String raw) => sha256.convert(utf8.encode(raw)).toString();
    for (final actor in [_owner, _other]) {
      final token = base64UrlEncode(
        List.generate(16, (_) => random.nextInt(256)),
      ).replaceAll('=', '');
      tokens[actor] = token;
      final now = clock.now();
      final expires = now.add(const Duration(days: 30)).millisecondsSinceEpoch;
      await db.execute('INSERT INTO device VALUES(?,?,?,?,?,?)', [
        '$actor-device',
        actor,
        'Test device',
        hash(token),
        expires,
        now.millisecondsSinceEpoch,
      ]);
      await db.execute('INSERT INTO refresh_token VALUES(?,?,?)', [
        '$actor-device',
        hash('refresh-$token'),
        expires,
      ]);
    }

    final fixture = _Fixture(db, clock, tokens);
    fixture.service = OwnerHistoryContext(database: db, clock: clock);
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

  Future<void> setEnabled(bool enabled) async {
    final current = await service.settings(owner: _owner, aiId: _profile);
    final written = await service.settings(
      owner: _owner,
      aiId: _profile,
      write: (
        expectedRevision: current.value['revision']! as int,
        enabled: enabled,
      ),
    );
    expect(written.isOk, isTrue, reason: written.failureOrNull?.message);
  }

  Future<OwnerHistoryContextUse?> turnUse() async {
    final result = await db.transaction(
      (tx) => service.forTurnInTx(
        tx,
        owner: _owner,
        aiId: _profile,
        aiAccountId: _ai,
      ),
    );
    expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
    return result.value;
  }

  Future<bool> isFresh(OwnerHistoryContextUse use) => db.transaction(
    (tx) => service.isFreshInTx(
      tx,
      owner: _owner,
      aiId: _profile,
      use: use,
    ),
  );
}
