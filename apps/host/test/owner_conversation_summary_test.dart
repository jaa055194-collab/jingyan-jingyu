import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_host/src/ai/summary/owner_conversation_summary.dart';
import 'package:jingyu_host/src/ai/summary/owner_conversation_summary_module.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_consent.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

const _owner = 'sum-owner';
const _other = 'sum-other';
const _ai = 'sum-ai';
const _profile = 'sum-profile';
const _conv = 'sum-conv';
const _base = '/api/v1/ai-profiles/$_profile/owner-summaries';

void main() {
  late _Fixture f;
  setUp(() async => f = await _Fixture.create());
  tearDown(() async => f.db.close());

  test('summaries are off by default and consolidation is refused', () async {
    final settings = await f.call('GET', '$_base/settings');
    expect(settings.status, 200);
    expect((settings.json as Map)['enabled'], isFalse);
    expect((settings.json as Map)['revision'], 0);

    final refused = await f.call('POST', '$_base/consolidate', body: const {});
    expect(refused.status, 403);
    expect(jsonEncode(refused.json), isNot(contains('sourceCount')));
    expect(await f.count('conversation_summaries'), 0);
  });

  test('the per-AI switch is CAS bound and rejects unknown keys', () async {
    expect(
      (await f.call('PUT', '$_base/settings', body: const {'enabled': true}))
          .status,
      400,
    );
    expect(
      (await f.call(
        'PUT',
        '$_base/settings',
        body: const {'enabled': true, 'expectedRevision': 1},
      )).status,
      409,
    );
    final ok = await f.call(
      'PUT',
      '$_base/settings',
      body: const {'enabled': true, 'expectedRevision': 0},
    );
    expect(ok.status, 200);
    expect((ok.json as Map)['revision'], 1);
    expect((await f.call('GET', '$_base/settings')).status, 200);
  });

  test('local consolidation is deterministic, scoped and idempotent', () async {
    await f.enable();
    final first = await f.call('POST', '$_base/consolidate', body: const {});
    expect(first.status, 200);
    final json = first.json as Map;
    expect(json['created'], isTrue);
    expect(json['sourceCount'], 4);
    expect(json['omittedTurns'], 0);

    final detail = await f.call('GET', '$_base/${json['summaryId']}');
    expect(detail.status, 200);
    final body = (detail.json as Map)['text'] as String;
    expect(body, contains('owner: 记住我喜欢桂花'));
    expect(body, contains('ai: 好，我记住了'));
    expect(body, isNot(contains('撤回我')));
    expect(body, isNot(contains('私密旧账')));
    expect(body, isNot(contains('未回复')));
    expect((detail.json as Map)['status'], 'published');
    expect(((detail.json as Map)['sources'] as List).length, 4);

    final second = await f.call('POST', '$_base/consolidate', body: const {});
    expect(second.status, 200);
    expect((second.json as Map)['created'], isFalse);
    expect((second.json as Map)['summaryId'], json['summaryId']);
    expect(await f.count('conversation_summaries'), 1);
  });

  test('recall, edit and grant changes invalidate before clearing', () async {
    await f.enable();
    final created = await f.call('POST', '$_base/consolidate', body: const {});
    final id = (created.json as Map)['summaryId'] as String;
    final generation = await f.generation();

    await f.db.execute(
      'UPDATE messages SET recalled_at=? WHERE message_id=?',
      ['2026-01-02T00:00:00.000Z', f.ownerMessageId],
    );
    expect(await f.generation(), greaterThan(generation));
    final row = (await f.db.query(
      'SELECT status, encrypted_body FROM conversation_summaries WHERE id=?',
      [id],
    )).single;
    expect(row['status'], 'expired');
    expect(row['encrypted_body'], isNull);
    expect(await f.count('conversation_summary_sources'), 0);

    final list = await f.call('GET', _base);
    expect(list.status, 200);
    final items = ((list.json as Map)['items'] as List)
        .cast<Map<String, Object?>>();
    expect(items.single['status'], 'expired');
    expect(items.single.containsKey('text'), isFalse);
    final detail = await f.call('GET', '$_base/$id');
    expect(detail.status, 200);
    expect((detail.json as Map).containsKey('text'), isFalse);

    await f.enable();
    await f.call('POST', '$_base/consolidate', body: const {});
    expect(await f.count('conversation_summaries'), 2);
    await f.db.execute(
      'UPDATE owner_ai_direct_grants SET enabled=0, revision=revision+1 '
      'WHERE owner_account_id=? AND ai_profile_id=?',
      [_owner, _profile],
    );
    final after = (await f.db.query(
      "SELECT COUNT(*) AS n FROM conversation_summaries WHERE status='published'",
    )).single['n'];
    expect(after, 0);
    expect(
      (await f.call('POST', '$_base/consolidate', body: const {})).status,
      403,
    );
  });

  test('an edited source message is excluded and expires its summary', () async {
    await f.enable();
    final created = await f.call('POST', '$_base/consolidate', body: const {});
    final id = (created.json as Map)['summaryId'] as String;
    await f.db.execute(
      'INSERT INTO message_edits VALUES(?,?,?,?,?,?)',
      [
        'edit-1',
        f.secondOwnerMessageId,
        _conv,
        _owner,
        'v1:test',
        '2026-01-03T00:00:00.000Z',
      ],
    );
    final row = (await f.db.query(
      'SELECT status FROM conversation_summaries WHERE id=?',
      [id],
    )).single;
    expect(row['status'], 'expired');
  });

  test('routes are owner-only, strict and the read path writes nothing',
      () async {
    await f.enable();
    await f.call('POST', '$_base/consolidate', body: const {});
    final before = await f.counts();

    expect((await f.call('GET', _base, actor: null)).status, 401);
    expect((await f.call('GET', _base, actor: _other)).status, 404);
    expect(
      (await f.call('GET', '/api/v1/ai-profiles/missing/owner-summaries')).status,
      404,
    );
    expect(
      (await f.call('POST', '$_base/consolidate', body: const {'a': 1})).status,
      400,
    );
    expect((await f.call('GET', '$_base?limit=99')).status, 400);
    expect((await f.call('GET', '$_base?unknown=1')).status, 400);
    expect((await f.call('DELETE', _base)).status, isNot(200));
    expect((await f.call('POST', '$_base/settings', body: const {})).status,
        isNot(200));

    await f.call('GET', _base);
    await f.call('GET', '$_base/settings');
    expect(await f.counts(), before);
  });

  test('remote summarization stays behind an independent authorization', () async {
    await f.enable();
    final remote = _RecordingRemoteComposer();
    final service = f.serviceWith(remote: remote);
    await expectLater(
      service.consolidate(owner: _owner, aiId: _profile),
      throwsStateError,
    );
    expect(remote.calls, 0);
  });
}

final class _RecordingRemoteComposer implements SummaryComposer {
  int calls = 0;

  @override
  String get templateVersion => 'remote:v1';

  @override
  SummaryDraft compose(List<SummaryTurn> turns) {
    calls++;
    return SummaryDraft(
      text: turns.map((turn) => turn.ownerText).join('\n'),
      sourceMessageIds: [
        for (final turn in turns) ...turn.sourceMessageIds,
      ],
      omittedTurns: 0,
    );
  }
}

final class _Fixture {
  _Fixture(this.db, this.cipher, this.tokens);
  final SqliteDatabase db;
  final AesGcmColumnCipher cipher;
  final Map<String, String> tokens;
  late SqliteMessageStore store;
  late OwnerConversationSummary service;
  late OwnerConversationSummaryModule module;
  late Pipeline pipeline;
  late String ownerMessageId;
  late String secondOwnerMessageId;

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
      'Summary AI',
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
    fixture.service = fixture.serviceWith();
    fixture.module = OwnerConversationSummaryModule(fixture.service, fixture.auth);
    final router = Router();
    fixture.module.mount(router);
    fixture.pipeline = Pipeline(router: router, authenticate: fixture.auth);

    fixture.ownerMessageId = await fixture.turn('c-1', '记住我喜欢桂花', '好，我记住了');
    fixture.secondOwnerMessageId = await fixture.turn('c-2', '我的猫叫年糕', '知道了');
    final recalled = await fixture.turn('c-3', '撤回我', '好的');
    await db.execute('UPDATE messages SET recalled_at=? WHERE message_id=?', [
      '2026-01-01T00:00:05.000Z',
      recalled,
    ]);
    final t2 = await fixture.turn('c-4', '私密旧账', '明白');
    await db.execute(
      '''INSERT INTO encrypted_memory
(id,owning_operator_id,ai_profile_id,source_account_id,about_account_id,
scope_key,tier,status,evidence,encrypted_body,created_at)
VALUES(?,?,?,?,?,?,?,?,?,?,?)''',
      [
        'm-t2',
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
      'm-t2',
      t2,
    ]);
    await fixture.append(_owner, 'c-5', '未回复');
    return fixture;
  }

  OwnerConversationSummary serviceWith({SummaryComposer? remote}) =>
      OwnerConversationSummary(
        database: db,
        cipher: cipher,
        clock: FakeClock(DateTime.utc(2026, 1, 2)),
        remoteComposer: remote,
        resolveGrant: (tx, {required ownerAccountId, required aiProfileId}) async {
          final grant = await OwnerAiDirectConsent.resolveForAiInTx(
            tx,
            ownerAccountId: ownerAccountId,
            aiProfileId: aiProfileId,
          );
          if (grant == null) return null;
          return (
            conversationId: grant.conversationId,
            revision: grant.revision,
          );
        },
      );

  Future<String> append(String sender, String clientMsgId, String text) async {
    final appended = await store.append(
      conversationId: _conv,
      senderId: sender,
      clientMsgId: clientMsgId,
      kind: MessageKind.text,
      body: {'text': text},
    );
    return appended.value.message.messageId;
  }

  Future<String> turn(String clientMsgId, String ownerText, String aiText) async {
    final ownerId = await append(_owner, clientMsgId, ownerText);
    await append(_ai, '$clientMsgId-r', aiText);
    return ownerId;
  }

  Future<void> enable() async {
    final response = await call(
      'PUT',
      '$_base/settings',
      body: const {'enabled': true, 'expectedRevision': 0},
    );
    if (response.status != 200) {
      final current = (await call('GET', '$_base/settings')).json as Map;
      await call(
        'PUT',
        '$_base/settings',
        body: {
          'enabled': true,
          'expectedRevision': current['revision']! as int,
        },
      );
    }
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

  Future<int> generation() async {
    final row = (await db.query(
      'SELECT generation FROM conversation_summary_invalidation '
      'WHERE owner_account_id=? AND ai_profile_id=?',
      [_owner, _profile],
    )).singleOrNull;
    return row == null ? 0 : row['generation']! as int;
  }

  Future<Map<String, int>> counts() async => {
    'messages': await count('messages'),
    'summaries': await count('conversation_summaries'),
    'sources': await count('conversation_summary_sources'),
    'settings': await count('owner_summary_settings'),
    'audit': await count('audit_log'),
  };
}
