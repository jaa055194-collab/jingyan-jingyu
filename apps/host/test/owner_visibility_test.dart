import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_host/src/ai/visibility/owner_visibility.dart';
import 'package:jingyu_host/src/ai/visibility/owner_visibility_module.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

const _owner = 'vis-owner';
const _other = 'vis-other';
const _ai = 'vis-ai';
const _profile = 'vis-profile';
const _conv = 'vis-conv';
const _base = '/api/v1/ai-profiles/$_profile/visibility';

void main() {
  late _Fixture f;
  setUp(() async => f = await _Fixture.create());
  tearDown(() async => f.db.close());

  test('the projection is owner-only and refuses bodies and queries', () async {
    expect((await f.call('GET', _base, actor: null)).status, 401);
    expect((await f.call('GET', _base, actor: _other)).status, 404);
    expect(
      (await f.call('GET', '/api/v1/ai-profiles/missing/visibility')).status,
      404,
    );
    expect(
      (await f.call('GET', '$_base?unknown=1')).status,
      400,
    );
    expect(
      (await f.call('GET', _base, body: const {'a': 1})).status,
      400,
    );
    expect((await f.call('GET', _base)).headers['Cache-Control'], 'no-store');
  });

  test('switches report effective state, reason and where to switch off',
      () async {
    final response = await f.call('GET', _base);
    expect(response.status, 200);
    final byId = {
      for (final row in ((response.json as Map)['switches'] as List)
          .cast<Map<String, Object?>>())
        row['id']! as String: row,
    };
    expect(byId['direct_chat']!['state'], 'granted');
    expect(byId['history_context']!['state'], 'granted');
    expect(byId['history_context']!['reason'], 'default_on');
    expect(byId['about_me_context']!['state'], 'granted');
    expect(byId['auto_memory']!['state'], 'denied');
    expect(byId['auto_memory']!['reason'], 'default_off');
    expect(byId['semantic_ranking']!['state'], 'denied');
    expect(byId['recall']!['state'], 'denied');
    expect(byId['recall']!['reason'], 'default_off');
    expect(byId['summaries']!['state'], 'denied');
    expect(byId['image_vision']!['state'], 'denied');
    for (final row in byId.values) {
      expect(row['disableHint'], isA<String>());
      expect((row['disableHint']! as String), isNotEmpty);
    }

    await f.enableSwitches();
    final after = {
      for (final row in (((await f.call('GET', _base)).json as Map)['switches']
              as List)
          .cast<Map<String, Object?>>())
        row['id']! as String: row,
    };
    expect(after['auto_memory']!['state'], 'granted');
    expect(after['semantic_ranking']!['state'], 'granted');
    expect(after['summaries']!['state'], 'granted');
    expect(after['image_vision']!['state'], 'granted');
    expect(after['image_vision']!['reason'], 'enabled_local_only');
    expect(after['recall']!['state'], 'denied');
  });

  test('health aggregates the gates and reports bytes without token claims',
      () async {
    await f.appendMessage('c-1', '记住我喜欢桂花');
    final response = await f.call('GET', '$_base/health');
    expect(response.status, 200);
    final json = response.json as Map;
    expect(json['tokenAccounting'], 'unavailable');
    expect(json['recentMessages'], 1);
    expect(json['recentBytes'], greaterThan(0));
    expect((json['gates'] as List).length, 8);
    final unanswered = json['unanswered'] as Map;
    expect(unanswered['available'], isTrue);
    expect(unanswered['pendingItems'], 0);
    expect(unanswered['pausedItems'], 0);
    expect((unanswered['items'] as List), isEmpty);
    expect(jsonEncode(json), isNot(contains('percent')));
    expect(jsonEncode(json), isNot(contains('turns')));
  });

  test('the read path writes nothing and mounts GET only', () async {
    await f.appendMessage('c-1', '记住我喜欢桂花');
    final before = await f.counts();
    await f.call('GET', _base);
    await f.call('GET', '$_base/health');
    expect(await f.counts(), before);
    for (final method in ['POST', 'PUT', 'PATCH', 'DELETE']) {
      expect(
        (await f.call(method, _base, body: const {'a': 1})).status,
        isNot(200),
        reason: method,
      );
    }
  });
}

final class _Fixture {
  _Fixture(this.db, this.cipher, this.tokens);
  final SqliteDatabase db;
  final AesGcmColumnCipher cipher;
  final Map<String, String> tokens;
  late SqliteMessageStore store;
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
      'Visibility AI',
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
      'INSERT INTO owner_ai_direct_grants VALUES(?,?,?,?,1,1,0)',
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
    fixture.store = SqliteMessageStore(
      database: db,
      cipher: cipher,
      clock: FakeClock(DateTime.utc(2026, 1, 1)),
    );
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

  Future<void> appendMessage(String clientMsgId, String text) async {
    await store.append(
      conversationId: _conv,
      senderId: _owner,
      clientMsgId: clientMsgId,
      kind: MessageKind.text,
      body: {'text': text},
    );
  }

  Future<void> enableSwitches() async {
    await db.execute(
      'INSERT INTO owner_auto_memory_settings(owner_id,ai_profile_id,revision,enabled,target_token)'
      " VALUES(?,?,1,1,'token')",
      [_owner, _profile],
    );
    await db.execute(
      'INSERT INTO owner_semantic_memory_settings(owner_id,ai_profile_id,revision,semantic_enabled,updated_at)'
      " VALUES(?,?,1,1,'2026-01-01T00:00:00.000Z')",
      [_owner, _profile],
    );
    await db.execute(
      'INSERT INTO owner_summary_settings(owner_account_id,ai_profile_id,revision,enabled,template_version,updated_at)'
      " VALUES(?,?,1,1,'local-extractive:v1','2026-01-01T00:00:00.000Z')",
      [_owner, _profile],
    );
    await db.execute(
      'INSERT INTO owner_ai_image_grants'
      '(owner_id,ai_profile_id,conversation_id,revision,enabled,allow_remote,remote_recipient,vision_epoch,chat_epoch,created_at,updated_at)'
      ' VALUES(?,?,?,1,1,0,NULL,1,1,0,0)',
      [_owner, _profile, _conv],
    );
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
      'messages': await count('messages'),
      'grants': await count('owner_ai_direct_grants'),
      'settings': await count('owner_auto_memory_settings'),
      'audit': await count('audit_log'),
    };
  }
}
