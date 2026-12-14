import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_host/src/ai/visibility/owner_visibility.dart';
import 'package:jingyu_host/src/ai/visibility/owner_visibility_module.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

const _owner = 'rec-owner';
const _other = 'rec-other';
const _ai = 'rec-ai';
const _profile = 'rec-profile';
const _conv = 'rec-conv';
const _base = '/api/v1/ai-profiles/$_profile/visibility';

void main() {
  late _Fixture f;
  setUp(() async => f = await _Fixture.create());
  tearDown(() async => f.db.close());

  test('recall reads as not connected when the table is missing', () async {
    await f.db.execute('DROP TABLE owner_recall_authorization');
    final row = await f.recallRow();
    expect(row['state'], 'not_connected');
    expect(row['reason'], 'table_missing');
    expect(row['disableHint'], contains('召回'));
  });

  test('recall is default off without a row and disabled with an off row',
      () async {
    final missing = await f.recallRow();
    expect(missing['state'], 'denied');
    expect(missing['reason'], 'default_off');

    await f.setRecall(enabled: false);
    final disabled = await f.recallRow();
    expect(disabled['state'], 'denied');
    expect(disabled['reason'], 'disabled');
  });

  test('recall is granted only with a live grant and matching stamps',
      () async {
    await f.setRecall(enabled: true);
    final granted = await f.recallRow();
    expect(granted['state'], 'granted');
    expect(granted['reason'], 'enabled');

    await f.addSource(grantRevision: 99);
    final stale = await f.recallRow();
    expect(stale['state'], 'denied');
    expect(stale['reason'], 'grant_revision_mismatch');

    await f.db.execute(
      'UPDATE owner_ai_direct_grants SET enabled=0'
      ' WHERE owner_account_id=? AND ai_profile_id=?',
      [_owner, _profile],
    );
    final revoked = await f.recallRow();
    expect(revoked['state'], 'denied');
    expect(revoked['reason'], 'grant_revoked');
  });

  test('the projection stays read-only, owner-only and leaves semantic off',
      () async {
    await f.setRecall(enabled: true);
    final before = await f.counts();
    expect((await f.call('GET', _base, actor: null)).status, 401);
    expect((await f.call('GET', _base, actor: _other)).status, 404);
    expect((await f.call('GET', '$_base?x=1')).status, 400);
    expect((await f.call('POST', _base, body: const {'a': 1})).status, isNot(200));

    final switches = await f.call('GET', _base);
    final byId = {
      for (final row in ((switches.json as Map)['switches'] as List)
          .cast<Map<String, Object?>>())
        row['id']! as String: row,
    };
    expect(byId['recall']!['state'], 'granted');
    expect(byId['semantic_ranking']!['state'], 'denied');
    expect(byId['image_vision']!['state'], 'denied');
    expect(await f.counts(), before);
    expect(jsonEncode(switches.json), isNot(contains('allow_remote')));
  });
}

final class _Fixture {
  _Fixture(this.db, this.cipher, this.tokens);
  final SqliteDatabase db;
  final AesGcmColumnCipher cipher;
  final Map<String, String> tokens;
  late OwnerVisibilityModule module;
  late Pipeline pipeline;

  static Future<_Fixture> create() async {
    final db = await SqliteDatabase.open(
      ':memory:',
      migrations: defaultMigrationPlan(),
    );
    final cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i));
    final tokens = <String, String>{};

    for (final human in [_owner, _other]) {
      await db.execute(
        "INSERT INTO account VALUES(?,?,'human',0,0,'test-only',0,0)",
        [human, human],
      );
    }
    await db.execute("INSERT INTO account VALUES(?,?,'ai',0,0,NULL,0,0)", [
      _ai,
      'Recall AI',
    ]);
    await db.execute('INSERT INTO ai_operator VALUES(?,?)', [_ai, _owner]);
    await db.execute('INSERT INTO ai_profile VALUES(?,?)', [_profile, _ai]);
    await db.execute(
      'INSERT INTO providers(owner_id,id,name,base_url,encrypted_key,key_mask,enabled,capabilities)'
      " VALUES(?,?,?,?,?,?,1,'[\"chat\"]')",
      [_owner, 'prov', 'Synthetic', 'https://192.0.2.1/v1', 'v1:test', '****'],
    );
    await db.execute(
      'INSERT INTO model_bindings(owner_id,ai_profile_id,capability,provider_id,model)'
      " VALUES(?,?,'chat',?,?)",
      [_owner, _profile, 'prov', 'fixture-model'],
    );
    await db.execute('INSERT INTO direct_conversations VALUES(?,?,?,?)', [
      _conv,
      _ai,
      _owner,
      0,
    ]);
    await db.execute(
      'INSERT INTO owner_ai_direct_grants VALUES(?,?,?,?,1,7,0)',
      [_owner, _profile, _ai, _conv],
    );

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

    final fixture = _Fixture(db, cipher, tokens);
    fixture.module = OwnerVisibilityModule(
      OwnerVisibility(database: db, cipher: cipher),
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

  Future<void> setRecall({required bool enabled}) async {
    await db.execute(
      'INSERT INTO owner_recall_authorization(owner_id,ai_profile_id,enabled,revision,updated_at)'
      " VALUES(?,?,?,1,'2026-01-01T00:00:00.000Z')"
      ' ON CONFLICT(owner_id,ai_profile_id) DO UPDATE SET enabled=excluded.enabled',
      [_owner, _profile, enabled ? 1 : 0],
    );
  }

  Future<void> addSource({required int grantRevision}) async {
    await db.execute(
      'INSERT INTO owner_ai_direct_sources'
      '(source_message_id,owner_account_id,ai_profile_id,ai_account_id,conversation_id,grant_revision)'
      ' VALUES(?,?,?,?,?,?)',
      ['msg-1', _owner, _profile, _ai, _conv, grantRevision],
    );
  }

  Future<Map<String, Object?>> recallRow() async {
    final response = await call('GET', _base);
    expect(response.status, 200);
    final rows = ((response.json as Map)['switches'] as List)
        .cast<Map<String, Object?>>();
    return rows.firstWhere((row) => row['id'] == 'recall');
  }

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

  Future<Map<String, int>> counts() async {
    Future<int> count(String table) async =>
        (await db.query('SELECT COUNT(*) AS n FROM $table')).single['n']! as int;
    return {
      'recall': await count('owner_recall_authorization'),
      'sources': await count('owner_ai_direct_sources'),
      'grants': await count('owner_ai_direct_grants'),
      'audit': await count('audit_log'),
    };
  }
}
