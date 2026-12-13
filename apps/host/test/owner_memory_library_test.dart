import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/ai/memory/memory_migrations.dart';
import 'package:jingyu_host/src/ai/memory/owner_auto_memory_migration.dart';
import 'package:jingyu_host/src/ai/memory/owner_memory_authorization.dart';
import 'package:jingyu_host/src/ai/memory/owner_memory_library.dart';
import 'package:jingyu_host/src/ai/memory/owner_memory_library_module.dart';
import 'package:jingyu_host/src/ai/memory/semantic_memory_migration.dart';
import 'package:jingyu_host/src/brain/owner_ai_direct_source_migration.dart';
import 'package:jingyu_host/src/brain/owner_reply_attempts_migration.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/models/binding_migrations.dart';
import 'package:jingyu_host/src/models/models_migrations.dart';
import 'package:jingyu_host/src/social/friendship_migrations.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_consent.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_migration.dart';
import 'package:jingyu_host/src/social/private_conversation_migration.dart';
import 'package:jingyu_host/src/social/social_migrations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

const _owner = 'lib-owner';
const _other = 'lib-other';
const _ai = 'lib-ai';
const _profile = 'lib-profile';
const _conv = 'lib-conv';
const _base = '/api/v1/ai-profiles/$_profile/memory-library';

void main() {
  late _Fixture f;
  setUp(() async => f = await _Fixture.create());
  tearDown(() async => f.db.close());

  test('anonymous, foreign owner and unknown AI are refused', () async {
    expect((await f.call('GET', '$_base/context', actor: null)).status, 401);
    expect((await f.call('GET', '$_base/context', actor: _other)).status, 404);
    expect(
      (await f.call('GET', '/api/v1/ai-profiles/missing/memory-library/context'))
          .status,
      404,
    );
  });

  test('a missing or stale memory grant is 403 without any entry or count',
      () async {
    final denied = await f.call('GET', '$_base/memories');
    expect(denied.status, 403);
    expect(jsonEncode(denied.json), isNot(contains('items')));
    expect(jsonEncode(denied.json), isNot(contains('recentMessages')));

    await f.enableGrant();
    await f.db.execute(
      "UPDATE providers SET base_url='https://192.0.2.9/v1' WHERE owner_id=? AND id='prov'",
      [_owner],
    );
    final stale = await f.call('GET', '$_base/memories');
    expect(stale.status, 403);
    final context = await f.call('GET', '$_base/context');
    expect(context.status, 403);
  });

  test('authorized reads expose bytes, gates and previews without text',
      () async {
    await f.enableGrant();
    final context = await f.call('GET', '$_base/context');
    expect(context.status, 200);
    final contextJson = context.json as Map;
    expect(contextJson['tokenAccounting'], 'unavailable');
    expect(contextJson['recentMessages'], greaterThan(0));
    expect(contextJson['recentBytes'], greaterThan(0));
    expect(contextJson['memoryBytes'], greaterThan(0));
    expect(context.headers['Cache-Control'], contains('no-store'));

    final health = await f.call('GET', '$_base/health');
    expect(health.status, 200);
    final gates = (health.json as Map)['gates'] as List;
    final byId = {
      for (final gate in gates.cast<Map<String, Object?>>())
        gate['id'] as String: gate,
    };
    expect(byId['memory_capture']!['state'], 'granted');
    expect(byId['summaries']!['state'], 'not_connected');
    expect(byId['recall']!['state'], 'not_connected');

    final list = await f.call('GET', '$_base/memories');
    expect(list.status, 200);
    final items = (list.json as Map)['items'] as List;
    expect(items.length, 2, reason: 'active + pending T1, T2 excluded');
    for (final item in items.cast<Map<String, Object?>>()) {
      expect(item.containsKey('text'), isFalse);
      expect((item['preview']! as String).runes.length, lessThanOrEqualTo(80));
      expect(item['tier'], isNot('t2'));
    }
    expect((list.json as Map)['nextAfter'], isNull);
  });

  test('pagination is bounded and cursors are bound to the grant generation',
      () async {
    await f.enableGrant();
    final page = await f.call('GET', '$_base/memories?limit=1');
    expect(page.status, 200);
    final items = ((page.json as Map)['items'] as List)
        .cast<Map<String, Object?>>();
    expect(items.length, 1);
    final next = (page.json as Map)['nextAfter'] as String?;
    expect(next, isNotNull);

    final second = await f.call(
      'GET',
      '$_base/memories?limit=1&after=${Uri.encodeComponent(next!)}',
    );
    expect(second.status, 200);
    expect(((second.json as Map)['items'] as List).length, 1);
    expect(
      ((second.json as Map)['items'] as List)
          .cast<Map<String, Object?>>()
          .single['id'],
      isNot(items.single['id']),
    );

    expect((await f.call('GET', '$_base/memories?limit=51')).status, 400);
    expect((await f.call('GET', '$_base/memories?limit=0')).status, 400);
    expect((await f.call('GET', '$_base/memories?unknown=1')).status, 400);

    // The grant generation changes with the settings revision, so the old
    // cursor must stop working.
    await f.db.execute(
      'UPDATE owner_auto_memory_settings SET revision=revision+1 WHERE owner_id=?',
      [_owner],
    );
    final stale = await f.call(
      'GET',
      '$_base/memories?limit=1&after=${Uri.encodeComponent(next)}',
    );
    expect(stale.status, 400);
  });

  test('detail re-authorizes, returns text and source handles only', () async {
    await f.enableGrant();
    final detail = await f.call('GET', '$_base/memories/m-active');
    expect(detail.status, 200);
    final json = detail.json as Map;
    expect(json['text'], '记住我喜欢桂花');
    expect(json['sourceCount'], 1);
    final sources = (json['sources'] as List).cast<Map<String, Object?>>();
    expect(sources.single['messageId'], isA<String>());
    expect(sources.single['sentAt'], isA<String>());
    expect(jsonEncode(json), isNot(contains('body')));

    expect((await f.call('GET', '$_base/memories/m-t2')).status, 404);
    expect((await f.call('GET', '$_base/memories/missing')).status, 404);
  });

  test('summaries are reported as not connected, never as zero', () async {
    await f.enableGrant();
    final list = await f.call('GET', '$_base/summaries');
    expect(list.status, 200);
    final json = list.json as Map;
    expect(json['available'], isFalse);
    expect(json['reason'], isA<String>());
    expect(json['items'], isEmpty);

    final item = await f.call('GET', '$_base/summaries/s-1');
    expect(item.status, 200);
    expect((item.json as Map)['available'], isFalse);
  });

  test('the read path writes nothing and mounts GET only', () async {
    await f.enableGrant();
    final before = await f.counts();
    await f.call('GET', '$_base/context');
    await f.call('GET', '$_base/health');
    await f.call('GET', '$_base/memories');
    await f.call('GET', '$_base/memories/m-active');
    await f.call('GET', '$_base/summaries');
    expect(await f.counts(), before);

    for (final method in ['POST', 'PUT', 'PATCH', 'DELETE']) {
      final response = await f.call(
        method,
        '$_base/memories',
        body: const {'a': 1},
      );
      expect(response.status, isNot(200), reason: method);
    }
  });
}

final class _Fixture {
  _Fixture(this.db, this.cipher, this.tokens);
  final SqliteDatabase db;
  final AesGcmColumnCipher cipher;
  final Map<String, String> tokens;
  late SqliteMessageStore store;
  late OwnerMemoryLibrary library;
  late OwnerMemoryLibraryModule module;
  late Pipeline pipeline;

  static Future<_Fixture> create() async {
    final db = await SqliteDatabase.open(
      ':memory:',
      migrations: [
        ...allMigrations,
        ...accountsMigrations,
        ...messagesMigrations,
        ownerAiDirectSourceMigration,
        ownerReplyAttemptsMigration,
        ...socialMigrations,
        friendshipMigration,
        privateConversationMigration,
        ownerAiDirectMigration,
        ...modelsMigrations,
        aiIdentityMigration,
        bindingMigration,
        ...memoryMigrations,
        ownerAutoMemoryMigration,
        semanticMemoryMigration,
      ],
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
      'Library AI',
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
    await db.execute(
      'INSERT INTO direct_conversations VALUES(?,?,?,?)',
      [_conv, _ai, _owner, 0],
    );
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
      const now = 1767225600000; // 2026-01-01T00:00:00Z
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
    fixture.library = OwnerMemoryLibrary(
      database: db,
      cipher: cipher,
      resolveGrant: (tx, {required ownerAccountId, required aiProfileId}) async {
        final grant = await OwnerAiDirectConsent.resolveForAiInTx(
          tx,
          ownerAccountId: ownerAccountId,
          aiProfileId: aiProfileId,
        );
        if (grant == null) return null;
        final target = await OwnerAutoMemoryTarget.targetInTx(tx, grant);
        return (
          conversationId: grant.conversationId,
          revision: grant.revision,
          targetToken: target?.token,
        );
      },
    );
    fixture.module = OwnerMemoryLibraryModule(fixture.library, fixture.auth);
    final router = Router();
    fixture.module.mount(router);
    fixture.pipeline = Pipeline(router: router, authenticate: fixture.auth);

    final owner = (await fixture.store.append(
      conversationId: _conv,
      senderId: _owner,
      clientMsgId: 'c-1',
      kind: MessageKind.text,
      body: const {'text': '记住我喜欢桂花'},
    ))
        .value
        .message;
    await fixture.store.append(
      conversationId: _conv,
      senderId: _ai,
      clientMsgId: 'r-1',
      kind: MessageKind.text,
      body: const {'text': '好，我记住了'},
    );
    await fixture.addMemory(
      'm-active',
      '记住我喜欢桂花',
      tier: 't0',
      status: 'active',
      sourceMessageId: owner.messageId,
    );
    await fixture.addMemory(
      'm-pending',
      '记住我的猫叫年糕',
      tier: 't1',
      status: 'pending',
    );
    await fixture.addMemory(
      'm-t2',
      '私密旧账',
      tier: 't2',
      status: 'active',
      sourceMessageId: owner.messageId,
    );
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

  Future<void> addMemory(
    String id,
    String text, {
    required String tier,
    required String status,
    String? sourceMessageId,
  }) async {
    final aad = jsonEncode([_owner, _profile, 'private:$_profile:$_owner', id]);
    await db.execute(
      '''INSERT INTO encrypted_memory
(id,owning_operator_id,ai_profile_id,source_account_id,about_account_id,
scope_key,tier,status,evidence,encrypted_body,created_at)
VALUES(?,?,?,?,?,?,?,?,?,?,?)''',
      [
        id,
        _owner,
        _profile,
        _owner,
        _owner,
        'private:$_profile:$_owner',
        tier,
        status,
        'userStated',
        cipher.encrypt(text, aad: aad),
        '2026-01-01T00:00:00.000Z',
      ],
    );
    if (sourceMessageId != null) {
      await db.execute(
        'INSERT INTO memory_source_messages VALUES(?,?)',
        [id, sourceMessageId],
      );
    }
  }

  /// Enables the auto-memory grant with the current recipient snapshot.
  Future<void> enableGrant() async {
    final token = await db.transaction((tx) async {
      final grant = await OwnerAiDirectConsent.resolveForAiInTx(
        tx,
        ownerAccountId: _owner,
        aiProfileId: _profile,
      );
      if (grant == null) return null;
      final target = await OwnerAutoMemoryTarget.targetInTx(tx, grant);
      return target?.token;
    });
    expect(token, isNotNull);
    await db.execute(
      'INSERT INTO owner_auto_memory_settings(owner_id,ai_profile_id,revision,enabled,target_token)'
      ' VALUES(?,?,1,1,?)'
      ' ON CONFLICT(owner_id,ai_profile_id) DO UPDATE SET enabled=1,target_token=excluded.target_token',
      [_owner, _profile, token],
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
      'encrypted_memory': await count('encrypted_memory'),
      'audit_log': await count('audit_log'),
      'owner_auto_memory_settings': await count('owner_auto_memory_settings'),
    };
  }
}
