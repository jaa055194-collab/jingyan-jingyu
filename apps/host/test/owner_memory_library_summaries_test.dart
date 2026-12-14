import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_host/src/ai/memory/owner_memory_authorization.dart';
import 'package:jingyu_host/src/ai/memory/owner_memory_library.dart';
import 'package:jingyu_host/src/ai/memory/owner_memory_library_module.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_consent.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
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

  test('summaries need the memory grant and the per-AI summary switch', () async {
    await f.enableMemoryGrant();
    final denied = await f.call('GET', '$_base/summaries');
    expect(denied.status, 403);
    expect(jsonEncode(denied.json), isNot(contains('items')));
    expect(jsonEncode(denied.json), isNot(contains('nextAfter')));

    final health = await f.call('GET', '$_base/health');
    final gates = ((health.json as Map)['gates'] as List)
        .cast<Map<String, Object?>>();
    final summaries = gates.firstWhere((gate) => gate['id'] == 'summaries');
    expect(summaries['state'], 'denied');

    await f.enableSummaries();
    final allowed = await f.call('GET', '$_base/summaries');
    expect(allowed.status, 200);
    final allowedGates =
        (((await f.call('GET', '$_base/health')).json as Map)['gates'] as List)
            .cast<Map<String, Object?>>();
    expect(
      allowedGates.firstWhere((gate) => gate['id'] == 'summaries')['state'],
      'granted',
    );
  });

  test('the summary list is preview-only, T2-guarded and generation-paged',
      () async {
    await f.enableMemoryGrant();
    await f.enableSummaries();
    await f.addSummary('s-1', 'owner: 记住我喜欢桂花\nai: 好，我记住了');
    await f.addSummary('s-2', 'owner: 我的猫叫年糕\nai: 知道了');
    await f.addSummary('s-t2', 'owner: 私密旧账\nai: 明白', t2: true);
    await f.addSummary('s-expired', 'owner: 过期\nai: 好的', status: 'expired');

    final list = await f.call('GET', '$_base/summaries');
    expect(list.status, 200);
    final items = ((list.json as Map)['items'] as List)
        .cast<Map<String, Object?>>();
    expect(items.length, 2);
    for (final item in items) {
      expect(item.containsKey('text'), isFalse);
      expect((item['preview']! as String).runes.length, lessThanOrEqualTo(80));
      expect(item['status'], 'published');
    }

    final page = await f.call('GET', '$_base/summaries?limit=1');
    final pageItems = ((page.json as Map)['items'] as List)
        .cast<Map<String, Object?>>();
    expect(pageItems.length, 1);
    final next = (page.json as Map)['nextAfter'] as String?;
    expect(next, isNotNull);
    final second = await f.call(
      'GET',
      '$_base/summaries?limit=1&after=${Uri.encodeComponent(next!)}',
    );
    expect(second.status, 200);
    expect(
      ((second.json as Map)['items'] as List).length,
      1,
    );
    expect((await f.call('GET', '$_base/summaries?limit=51')).status, 400);

    await f.bumpGeneration();
    final stale = await f.call(
      'GET',
      '$_base/summaries?limit=1&after=${Uri.encodeComponent(next)}',
    );
    expect(stale.status, 400);
  });

  test('summary detail re-authorizes; body and source handles only', () async {
    await f.enableMemoryGrant();
    await f.enableSummaries();
    await f.addSummary('s-1', 'owner: 记住我喜欢桂花\nai: 好，我记住了');
    await f.addSummary('s-t2', 'owner: 私密旧账\nai: 明白', t2: true);
    await f.addSummary('s-expired', 'owner: 过期\nai: 好的', status: 'expired');

    final detail = await f.call('GET', '$_base/summaries/s-1');
    expect(detail.status, 200);
    final json = detail.json as Map;
    expect(json['text'], contains('记住我喜欢桂花'));
    expect(json['sourceCount'], 2);
    final sources = (json['sources'] as List).cast<Map<String, Object?>>();
    expect(sources.length, 2);
    expect(sources.first['messageId'], isA<String>());
    expect(sources.first['sentAt'], isA<String>());
    expect(jsonEncode(json), isNot(contains('encrypted_body')));

    expect((await f.call('GET', '$_base/summaries/s-t2')).status, 404);
    expect((await f.call('GET', '$_base/summaries/s-expired')).status, 404);
    expect((await f.call('GET', '$_base/summaries/missing')).status, 404);
    expect(
      (await f.call('GET', '$_base/summaries/s-1', actor: _other)).status,
      404,
    );
    expect((await f.call('GET', '$_base/summaries/s-1', actor: null)).status, 401);
  });

  test('the summary read path writes nothing and mounts GET only', () async {
    await f.enableMemoryGrant();
    await f.enableSummaries();
    await f.addSummary('s-1', 'owner: 记住我喜欢桂花\nai: 好，我记住了');
    final before = await f.counts();
    await f.call('GET', '$_base/summaries');
    await f.call('GET', '$_base/summaries/s-1');
    await f.call('GET', '$_base/health');
    expect(await f.counts(), before);

    for (final method in ['POST', 'PUT', 'PATCH', 'DELETE']) {
      expect(
        (await f.call(method, '$_base/summaries', body: const {'a': 1})).status,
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
  late OwnerMemoryLibrary library;
  late OwnerMemoryLibraryModule module;
  late Pipeline pipeline;
  late SqliteMessageStore store;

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

  Future<void> enableMemoryGrant() async {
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

  Future<void> enableSummaries() async {
    await db.execute(
      'INSERT INTO owner_summary_settings(owner_account_id,ai_profile_id,revision,enabled,template_version,updated_at)'
      " VALUES(?,?,1,1,'local-extractive:v1','2026-01-01T00:00:00.000Z')"
      ' ON CONFLICT(owner_account_id,ai_profile_id) DO UPDATE SET enabled=1',
      [_owner, _profile],
    );
  }

  Future<void> addSummary(
    String id,
    String text, {
    String status = 'published',
    bool t2 = false,
  }) async {
    final sourceSetHash = sha256.convert(utf8.encode('$id:sources')).toString();
    final aad = jsonEncode([
      'conversation-summary',
      'v1',
      _owner,
      _profile,
      id,
      'rolling',
      1,
      sourceSetHash,
    ]);
    await db.execute(
      '''INSERT INTO conversation_summaries
(id,owner_account_id,ai_profile_id,conversation_id,scope_key,kind,version,status,
 generation,template_version,source_set_hash,source_count,omitted_turns,event_start,
 event_end,encrypted_body,created_at)
VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)''',
      [
        id,
        _owner,
        _profile,
        _conv,
        'private:$_profile:$_owner',
        'rolling',
        1,
        status,
        0,
        'local-extractive:v1',
        sourceSetHash,
        2,
        0,
        '2026-01-01T00:00:00.000Z',
        '2026-01-01T00:01:00.000Z',
        cipher.encrypt(text, aad: aad),
        '2026-01-01T00:02:00.000Z',
      ],
    );
    var position = 0;
    for (var index = 0; index < 2; index++) {
      final appended = await store.append(
        conversationId: _conv,
        senderId: _owner,
        clientMsgId: '$id-source-$index',
        kind: MessageKind.text,
        body: {'text': 'source $index of $id'},
      );
      final sourceId = appended.value.message.messageId;
      await db.execute(
        'INSERT INTO conversation_summary_sources VALUES(?,?,?,?)',
        [id, sourceId, '2026-01-01T00:00:00.000Z', position++],
      );
      if (t2 && position == 1) {
        await db.execute(
          '''INSERT INTO encrypted_memory
(id,owning_operator_id,ai_profile_id,source_account_id,about_account_id,
scope_key,tier,status,evidence,encrypted_body,created_at)
VALUES(?,?,?,?,?,?,?,?,?,?,?)''',
          [
            '$id-memory',
            _owner,
            _profile,
            _owner,
            _owner,
            'private:$_profile:$_owner',
            't2',
            'active',
            'userStated',
            'v1:test',
            '2026-01-01T00:00:00.000Z',
          ],
        );
        await db.execute('INSERT INTO memory_source_messages VALUES(?,?)', [
          '$id-memory',
          sourceId,
        ]);
      }
    }
  }

  Future<void> bumpGeneration() async {
    await db.execute(
      'INSERT INTO conversation_summary_invalidation'
      '(owner_account_id,ai_profile_id,generation,reason,updated_at)'
      " VALUES(?,?,1,'test','2026-01-02T00:00:00.000Z')"
      ' ON CONFLICT(owner_account_id,ai_profile_id) DO UPDATE SET generation=generation+1',
      [_owner, _profile],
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
      'summaries': await count('conversation_summaries'),
      'sources': await count('conversation_summary_sources'),
      'settings': await count('owner_summary_settings'),
      'invalidation': await count('conversation_summary_invalidation'),
      'audit': await count('audit_log'),
    };
  }
}
