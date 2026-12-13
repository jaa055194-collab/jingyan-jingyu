import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/android_private_chat/android_private_chat.dart';
import 'package:jingyu_host/src/ai/memory/memory_embedding_store.dart';
import 'package:jingyu_host/src/ai/memory/memory_recall_ports.dart';
import 'package:jingyu_host/src/ai/memory/memory_recall_service.dart';
import 'package:jingyu_host/src/ai/memory/memory_recall_types.dart';
import 'package:jingyu_host/src/brain/owner_direct_history.dart';
import 'package:jingyu_host/src/lifecycle/departure.dart';
import 'package:jingyu_host/src/lifecycle/sqlite_departure_store.dart';
import 'package:jingyu_host/src/messages/blind_index.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:test/test.dart';

const _profile = 'shared-history-profile';
const _base = '/api/v1/ai-profiles';
const _path = '$_base/$_profile/android-private-chat';
const _append = {
  'exchangeId': 'exchange_1',
  'user': 'Synthetic shared user text',
  'assistant': 'Synthetic shared assistant reply',
};

/// P1b: direct-connect sync shares one history with ordinary private chat.
/// These tests pin the user-visible decisions: grant fail-closed with an
/// actionable error, canonical-first visibility, one-transaction dual write,
/// legacy adoption and joint departure cleanup.
void main() {
  late Directory data;
  late Host host;
  late FakeClock clock;
  late Database db;
  late ColumnCipher cipher;
  late AccountId owner, ai;
  late ({String bearer, DeviceId id, String refresh}) ownerDevice;
  late HttpClient http;
  late HttpServer server;

  Future<({int code, Object? json})> call(
    String method, {
    String path = _path,
    Object? body,
  }) async {
    final request = await http.openUrl(
      method,
      Uri.parse('http://127.0.0.1:${server.port}$path'),
    );
    request.headers.set('authorization', 'Bearer ${ownerDevice.bearer}');
    if (body != null) {
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode(body));
    }
    final response = await request.close();
    return (
      code: response.statusCode,
      json: jsonDecode(await utf8.decoder.bind(response).join()),
    );
  }

  AndroidPrivateChat service() => AndroidPrivateChat(db, cipher, clock);

  PrivateChatClaim claim() => (
    owner: owner.value,
    device: ownerDevice.id.value,
    bearer: ownerDevice.bearer,
    profile: AiId.parse(_profile),
  );

  Future<void> resetFixture() async {
    await db.execute('DELETE FROM android_private_chat_exchanges');
    await db.execute('DELETE FROM android_private_chat_canonical_links');
    await db.execute('DELETE FROM owner_reply_attempts');
    await db.execute('DELETE FROM owner_ai_direct_sources');
    await db.execute('DELETE FROM message_edits');
    await db.execute('DELETE FROM message_search_tokens');
    await db.execute('DELETE FROM messages');
    await db.execute('DELETE FROM message_heads');
    // Default for every test: no consent grant (fail-closed).
    await db.execute('DELETE FROM owner_ai_direct_grants');
  }

  Future<void> openGrant({int revision = 1, int enabled = 1}) async {
    final low = owner.value.compareTo(ai.value) < 0 ? owner.value : ai.value;
    final high = low == owner.value ? ai.value : owner.value;
    await db.execute(
      'INSERT INTO direct_conversations VALUES(?,?,?,0) '
      'ON CONFLICT(id) DO NOTHING',
      ['direct-shared', low, high],
    );
    await db.execute(
      'INSERT INTO owner_ai_direct_grants VALUES(?,?,?,?,?,?,0) '
      'ON CONFLICT(owner_account_id,ai_profile_id) DO UPDATE SET '
      'enabled=excluded.enabled, revision=excluded.revision',
      [owner.value, _profile, ai.value, 'direct-shared', enabled, revision],
    );
  }

  setUpAll(() async {
    data = await Directory.systemTemp.createTemp('jingyu-shared-history-');
    clock = FakeClock(DateTime.utc(2026, 12, 14, 9));
    host = await buildHost(
      clock: clock,
      config: HostConfig(dataDir: data.path),
    );
    db = host.registry.services.get<Database>();
    cipher = host.registry.services.get<ColumnCipher>();
    const secret = 'synthetic-test-account-credentials';
    final admin = (await host.auth.bootstrapAdmin(
      displayName: 'fixture admin',
      password: secret,
    )).value;
    final adminSession = (await host.auth.scope(
      (await host.auth.login(
        admin,
        secret,
        deviceName: 'admin device',
      )).value.accessToken,
    )).value;
    owner = (await adminSession.accounts.createHuman(
      displayName: 'fixture owner',
      password: secret,
    )).value;
    final device = (await host.auth.login(
      owner,
      secret,
      deviceName: 'owner device',
    )).value;
    ownerDevice = (
      bearer: device.accessToken,
      id: device.deviceId,
      refresh: device.refreshToken,
    );
    final ownerSession = (await host.auth.scope(ownerDevice.bearer)).value;
    ai = (await ownerSession.accounts.createAi(
      operator: owner,
      displayName: 'fixture AI',
    )).value;
    await db.execute('INSERT INTO ai_profile(id, account_id) VALUES (?, ?)', [
      _profile,
      ai.value,
    ]);
    http = HttpClient()..findProxy = (_) => 'DIRECT';
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final serving = serve(server, host.pipeline);
    addTearDown(() async {
      await server.close(force: true);
      await serving;
    });
  });

  tearDownAll(() async {
    http.close(force: true);
    await host.shutdown();
    await data.delete(recursive: true);
  });

  setUp(resetFixture);

  Future<RecallOutcome> recallHistory(
    String text, {
    String? ownerId,
    int grantRevision = 1,
  }) async {
    final blind = BlindIndexService(database: db, cipher: cipher);
    final service = MemoryRecallService(
      database: db,
      cipher: cipher,
      tokenizer: BlindIndexService.tokensFor,
      tokenHasher: blind.tokenHmacs,
      embeddings: MemoryEmbeddingStore(
        database: db,
        cipher: cipher,
        modelKey: 'test:v1',
      ),
      embedder: (_) async => null,
      grantVerifier: (tx, request) async => RecallGrantCheck.allowed,
      authorizer: allowRecallPurpose,
    );
    return service.recall(
      RecallRequest(
        ownerAccountId: ownerId ?? owner.value,
        aiProfileId: _profile,
        aiAccountId: ai.value,
        conversationId: 'direct-shared',
        grantRevision: grantRevision,
        purpose: RecallPurpose.chat,
        currentText: text,
        requestId: 'req-${DateTime.now().microsecondsSinceEpoch}',
        now: clock.now(),
      ),
    );
  }

  test('canonical turn is visible to the P1-1 history loader', () async {
    await openGrant();
    expect((await call('POST', body: _append)).code, 200);
    final result = await db.transaction(
      (tx) => OwnerDirectHistory(cipher: cipher).loadInTx(
        tx,
        ownerAccountId: owner.value,
        aiProfileId: _profile,
        aiAccountId: ai.value,
        conversationId: 'direct-shared',
        beforeSeq: 1 << 30,
        excludeMessageIds: const {},
      ),
    );
    expect(result.pairs, hasLength(1));
    expect(result.pairs.single.user, 'Synthetic shared user text');
    expect(result.pairs.single.assistant, 'Synthetic shared assistant reply');
  });

  test('canonical turn is searchable by the P1-3 lexical history channel',
      () async {
    await openGrant();
    expect((await call('POST', body: _append)).code, 200);
    final tokens = await db.query('SELECT * FROM message_search_tokens');
    expect(tokens, isNotEmpty);
    expect(
      tokens.map((row) => row['message_id']).toSet(),
      hasLength(1),
      reason: 'only the owner canonical message is indexed',
    );
    final outcome = await recallHistory(
      'Synthetic shared user text',
    );
    expect(
      outcome.items.where(
        (item) =>
            item.kind == RecallSourceKind.message &&
            item.text.contains('Synthetic shared user text'),
      ),
      isNotEmpty,
    );
  });

  test('replay is idempotent and never duplicates search tokens', () async {
    await openGrant();
    expect((await call('POST', body: _append)).code, 200);
    final first = (await db.query('SELECT * FROM message_search_tokens')).length;
    expect((await call('POST', body: _append)).code, 200);
    expect(
      (await db.query('SELECT * FROM message_search_tokens')).length,
      first,
    );
    await call('GET');
    expect(
      (await db.query('SELECT * FROM message_search_tokens')).length,
      first,
    );
  });

  test('recalled canonical turn is no longer recalled', () async {
    await openGrant();
    expect((await call('POST', body: _append)).code, 200);
    final link = (await db.query(
      'SELECT user_message_id FROM android_private_chat_canonical_links',
    )).single['user_message_id']! as String;
    await db.execute('UPDATE messages SET recalled_at=? WHERE message_id=?', [
      clock.now().toUtc().toIso8601String(),
      link,
    ]);
    final outcome = await recallHistory(
      'Synthetic shared user text',
    );
    expect(outcome.items, isEmpty);
  });

  test('another owner never sees the canonical turn through recall', () async {
    await openGrant();
    expect((await call('POST', body: _append)).code, 200);
    final outcome = await recallHistory(
      'Synthetic shared user text',
      ownerId: 'someone-else',
    );
    expect(outcome.items, isEmpty);
  });

  test('edited canonical turn is no longer recalled', () async {
    await openGrant();
    expect((await call('POST', body: _append)).code, 200);
    final link = (await db.query(
      'SELECT user_message_id FROM android_private_chat_canonical_links',
    )).single['user_message_id']! as String;
    await db.execute(
      'INSERT INTO message_edits(edit_id,message_id,conversation_id,editor_id,'
      "body,edited_at) VALUES('e-recall',?,'direct-shared',?,'sealed',?)",
      [link, owner.value, clock.now().toUtc().toIso8601String()],
    );
    final outcome = await recallHistory(
      'Synthetic shared user text',
    );
    expect(outcome.items, isEmpty);
  });

  test('stale grant revision never recalls the canonical turn', () async {
    await openGrant();
    expect((await call('POST', body: _append)).code, 200);
    final outcome = await recallHistory(
      'Synthetic shared user text',
      grantRevision: 2,
    );
    expect(outcome.items, isEmpty);
  });

  test('no grant: dedicated actionable failure, zero writes', () async {
    final pushed = await call('POST', body: _append);
    expect(pushed.code, 403);
    expect(pushed.json, {'error': 'forbidden'});
    final read = await call('GET');
    expect(read.code, 403);
    final direct = await service().push(
      claim(),
      exchangeId: 'exchange_1',
      user: 'u',
      assistant: 'a',
    );
    expect(direct.isErr, isTrue);
    expect(direct.failureOrNull!.code, FailureCode.forbidden);
    expect(direct.failureOrNull!.message, '请先在私聊中授权该 AI');
    expect(
      await db.query('SELECT * FROM android_private_chat_exchanges'),
      isEmpty,
    );
    expect(await db.query('SELECT * FROM messages'), isEmpty);
    expect(
      await db.query('SELECT * FROM android_private_chat_canonical_links'),
      isEmpty,
    );
  });

  test('revoked grant fails closed the same way', () async {
    await openGrant(enabled: 0);
    final pushed = await call('POST', body: _append);
    expect(pushed.code, 403);
    expect(await db.query('SELECT * FROM messages'), isEmpty);
  });

  test('grant revision is snapshotted into the canonical stamp', () async {
    await openGrant(revision: 7);
    expect((await call('POST', body: _append)).code, 200);
    final sources = await db.query('SELECT * FROM owner_ai_direct_sources');
    expect(sources.single['grant_revision'], 7);
    final attempts = await db.query('SELECT * FROM owner_reply_attempts');
    expect(attempts.single['grant_revision'], 7);
    final links = await db.query(
      'SELECT * FROM android_private_chat_canonical_links',
    );
    expect(links.single['grant_revision'], 7);
  });

  test('recalled canonical turn leaves the list and re-push conflicts',
      () async {
    await openGrant();
    expect((await call('POST', body: _append)).code, 200);
    final link = (await db.query(
      'SELECT user_message_id FROM android_private_chat_canonical_links',
    )).single['user_message_id']! as String;
    await db.execute(
      'UPDATE messages SET recalled_at=? WHERE message_id=?',
      [clock.now().toUtc().toIso8601String(), link],
    );
    expect((await call('GET')).json, {'items': <Object?>[], 'hasMore': false});
    expect((await call('POST', body: _append)).code, 409);
  });

  test('edited canonical turn leaves the list and re-push conflicts', () async {
    await openGrant();
    expect((await call('POST', body: _append)).code, 200);
    final link = (await db.query(
      'SELECT reply_message_id FROM android_private_chat_canonical_links',
    )).single['reply_message_id']! as String;
    await db.execute(
      'INSERT INTO message_edits(edit_id,message_id,conversation_id,editor_id,'
      "body,edited_at) VALUES('e1',?,'direct-shared',?,'sealed',?)",
      [link, owner.value, clock.now().toUtc().toIso8601String()],
    );
    expect((await call('GET')).json, {'items': <Object?>[], 'hasMore': false});
    expect((await call('POST', body: _append)).code, 409);
  });

  test('a canonical write failure rolls the exchange row back', () async {
    await openGrant();
    // Pre-occupy the deterministic canonical user message id so the dual write
    // cannot succeed; the whole transaction must roll back.
    final userMessageId = sha256
        .convert(
          utf8.encode('user:${owner.value}:$_profile:exchange_1'),
        )
        .toString();
    await db.execute(
      'INSERT INTO messages(message_id,conversation_id,seq,sender_id,'
      "client_msg_id,kind,body,sent_at) VALUES(?,'other',1,?,'c','text','s',?)",
      [userMessageId, owner.value, clock.now().toUtc().toIso8601String()],
    );
    final pushed = await call('POST', body: _append);
    expect(pushed.code, isNot(200));
    expect(
      await db.query('SELECT * FROM android_private_chat_exchanges'),
      isEmpty,
    );
    expect(
      await db.query('SELECT * FROM android_private_chat_canonical_links'),
      isEmpty,
    );
    expect(await db.query('SELECT * FROM owner_reply_attempts'), isEmpty);
    expect(
      (await db.query('SELECT * FROM messages')).length,
      1,
      reason: 'only the pre-existing row remains',
    );
  });

  test('legacy exchange rows are adopted into canonical history on read',
      () async {
    await openGrant();
    final sealed = cipher.encrypt(
      jsonEncode({'user': 'legacy user', 'assistant': 'legacy reply'}),
      aad: 'android_private_chat_exchanges:encrypted_payload:'
          '${owner.value}:$_profile:1:legacy_1',
    );
    await db.execute(
      'INSERT INTO android_private_chat_exchanges'
      '(owner_id,ai_profile_id,seq,exchange_id,encrypted_payload,created_at) '
      'VALUES(?,?,?,?,?,?)',
      [
        owner.value,
        _profile,
        1,
        'legacy_1',
        sealed,
        clock.now().millisecondsSinceEpoch,
      ],
    );
    final page = await call('GET');
    expect(page.code, 200);
    expect(page.json, {
      'items': [
        {
          'seq': 1,
          'exchangeId': 'legacy_1',
          'user': 'legacy user',
          'assistant': 'legacy reply',
        },
      ],
      'hasMore': false,
    });
    expect(await db.query('SELECT * FROM messages'), hasLength(2));
    expect(
      await db.query('SELECT * FROM android_private_chat_canonical_links'),
      hasLength(1),
    );
    // Idempotent: a second read does not duplicate the canonical turn.
    await call('GET');
    expect(await db.query('SELECT * FROM messages'), hasLength(2));
  });

  test('departure removes exchanges, links and canonical messages together',
      () async {
    await openGrant();
    expect((await call('POST', body: _append)).code, 200);
    expect(await db.query('SELECT * FROM messages'), hasLength(2));
    final store = SqliteDepartureStore(database: db);
    await store.purge(owner.value, aiDisposition: AiDisposition.delete);
    expect(
      await db.query('SELECT * FROM android_private_chat_exchanges'),
      isEmpty,
    );
    expect(
      await db.query('SELECT * FROM android_private_chat_canonical_links'),
      isEmpty,
    );
    expect(await db.query('SELECT * FROM messages'), isEmpty);
  });
}
