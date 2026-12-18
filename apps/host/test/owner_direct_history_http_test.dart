/// G3b host-side authorized full-history read:
/// `GET /api/v1/ai-profiles/{aiId}/owner-direct-history`.
///
/// Real host + real SQLite + real HTTP (`buildHost` + `serve`) for the
/// happy path, pagination and revocation; a small canonical fixture (same
/// tables/encryption as the real reply/private-chat writers) for exclusion and
/// attachment-reference cases the public send routes cannot produce directly.
/// Nothing here creates a DSH session or writes through the route.
library;

import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

const _profile = 'g3b-history-profile';
const _base = '/api/v1/ai-profiles';
const _chatPath = '$_base/$_profile/android-private-chat';
const _consentPath = '$_base/$_profile/direct-conversation';
const _historyPath = '$_base/$_profile/owner-direct-history';
const _secret = 'synthetic-test-account-credentials';

void main() {
  late Directory data;
  late Host host;
  late FakeClock clock;
  late Database db;
  late ColumnCipher cipher;
  late AccountId owner, other, ai;
  late ({String bearer, String deviceId, String refresh}) ownerDevice;
  late ({String bearer, String deviceId, String refresh}) otherDevice;
  late HttpClient http;
  late HttpServer server;
  late String conversation;
  var fixtureCounter = 0;

  Future<({int code, Object? json})> call(
    String method,
    String path, {
    Object? body,
    String? bearer,
    Map<String, String>? query,
  }) async {
    var uri = Uri.parse('http://127.0.0.1:${server.port}$path');
    if (query != null) uri = uri.replace(queryParameters: query);
    final request = await http.openUrl(method, uri);
    request.headers.set('authorization', 'Bearer ${bearer ?? ownerDevice.bearer}');
    if (body != null) {
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode(body));
    }
    final response = await request.close();
    final text = await utf8.decoder.bind(response).join();
    return (
      code: response.statusCode,
      json: text.isEmpty ? null : jsonDecode(text),
    );
  }

  Future<Map<String, Object?>> push(
    String exchangeId,
    String user,
    String assistant,
  ) async {
    final response = await call(
      'POST',
      _chatPath,
      body: {'exchangeId': exchangeId, 'user': user, 'assistant': assistant},
    );
    expect(response.code, 200, reason: '${response.json}');
    return (response.json! as Map).cast<String, Object?>();
  }

  Future<({int code, Map<String, Object?>? json})> history({
    Map<String, String>? query,
    String? bearer,
  }) async {
    final response = await call(
      'GET',
      _historyPath,
      query: query,
      bearer: bearer,
    );
    return (
      code: response.code,
      json: response.json == null
          ? null
          : (response.json! as Map).cast<String, Object?>(),
    );
  }

  List<Map<String, Object?>> turnsOf(Map<String, Object?>? body) => [
    for (final turn in (body!['turns']! as List))
      (turn as Map).cast<String, Object?>(),
  ];

  String seal(Map<String, Object?> body, String messageId) =>
      cipher.encrypt(jsonEncode(body), aad: 'messages:body:$messageId');

  /// Inserts a canonical owner/AI pair (or an incomplete/unpaired variant)
  /// exactly like the real reply/private-chat writers do, so exclusion rules
  /// can be exercised without a model runtime.
  Future<({String userId, String replyId, int userSeq, int replySeq})>
  insertPair({
    String userText = 'fixture user',
    String assistantText = 'fixture assistant',
    Map<String, Object?> userExtra = const {},
    Map<String, Object?> assistantExtra = const {},
    bool pending = false,
    bool failed = false,
    bool withAttempt = true,
    String? replyClientId,
    String? userSenderId,
    String? replySenderId,
    bool tombstoneUser = false,
  }) async {
    fixtureCounter++;
    final tag = fixtureCounter.toString().padLeft(4, '0');
    final userId = 'du-$tag';
    final replyId = 'dr-$tag';
    final exchangeId = 'dex-$tag';
    final requestId = 'dreq-$tag';
    final now = clock.now().toUtc();
    final iso = now.toIso8601String();
    late int userSeq;
    late int replySeq;
    await db.transaction((tx) async {
      final heads = await tx.query(
        'SELECT seq FROM message_heads WHERE conversation_id=?',
        [conversation],
      );
      if (heads.isEmpty) {
        await tx.execute(
          'INSERT INTO message_heads(conversation_id,seq) VALUES(?,0)',
          [conversation],
        );
      }
      final head = heads.isEmpty ? 0 : heads.single['seq']! as int;
      userSeq = head + 1;
      replySeq = head + 2;
      await tx.execute(
        'INSERT INTO messages(message_id,conversation_id,seq,sender_id,'
        'client_msg_id,kind,body,sent_at) VALUES(?,?,?,?,?,?,?,?)',
        [
          userId,
          conversation,
          userSeq,
          userSenderId ?? owner.value,
          exchangeId,
          'text',
          seal({'text': userText, ...userExtra}, userId),
          iso,
        ],
      );
      final complete = withAttempt && !pending && !failed;
      if (complete) {
        await tx.execute(
          'INSERT INTO messages(message_id,conversation_id,seq,sender_id,'
          'client_msg_id,kind,body,sent_at) VALUES(?,?,?,?,?,?,?,?)',
          [
            replyId,
            conversation,
            replySeq,
            replySenderId ?? ai.value,
            replyClientId ?? requestId,
            'text',
            seal({'text': assistantText, ...assistantExtra}, replyId),
            iso,
          ],
        );
      }
      await tx.execute(
        'UPDATE message_heads SET seq=? WHERE conversation_id=?',
        [complete ? replySeq : userSeq, conversation],
      );
      if (withAttempt) {
        if (pending) {
          await tx.execute(
            'INSERT INTO owner_reply_attempts(source_message_id,ai_profile_id,'
            'owner_account_id,ai_account_id,conversation_id,grant_revision,'
            'request_id,status,reply_id) VALUES(?,?,?,?,?,?,?,?,?)',
            [
              userId,
              _profile,
              owner.value,
              ai.value,
              conversation,
              1,
              requestId,
              'pending',
              null,
            ],
          );
        } else if (failed) {
          await tx.execute(
            'INSERT INTO owner_reply_attempts(source_message_id,ai_profile_id,'
            'owner_account_id,ai_account_id,conversation_id,grant_revision,'
            'request_id,status,reply_id,safe_failure_code) '
            'VALUES(?,?,?,?,?,?,?,?,?,?)',
            [
              userId,
              _profile,
              owner.value,
              ai.value,
              conversation,
              1,
              requestId,
              'failed',
              null,
              'internal',
            ],
          );
        } else {
          await tx.execute(
            'INSERT INTO owner_reply_attempts(source_message_id,ai_profile_id,'
            'owner_account_id,ai_account_id,conversation_id,grant_revision,'
            'request_id,status,reply_id) VALUES(?,?,?,?,?,?,?,?,?)',
            [
              userId,
              _profile,
              owner.value,
              ai.value,
              conversation,
              1,
              requestId,
              'completed',
              replyId,
            ],
          );
        }
      }
      if (tombstoneUser) {
        await tx.execute(
          'INSERT OR IGNORE INTO owner_delete_tombstones'
          '(owner_id,kind,item_id,scope_key,deleted_at) VALUES(?,?,?,?,?)',
          [
            owner.value,
            'message',
            userId,
            'message:$conversation',
            now.millisecondsSinceEpoch,
          ],
        );
      }
    });
    return (userId: userId, replyId: replyId, userSeq: userSeq, replySeq: replySeq);
  }

  /// Registers a visible attachment for one message: attachment row plus the
  /// A1 `content_refs` row an ordinary append would have written.
  Future<void> addAttachmentRef(
    String messageId,
    int seq, {
    String attachmentId = 'att-1',
    String kind = 'image',
    String mime = 'image/png',
    int size = 123,
  }) async {
    final refId = ContentReferenceService.refIdFor(
      ContentRefKind.message,
      messageId,
      ContentReferenceService.messageAttachmentSlot,
    );
    final now = clock.now().toUtc().toIso8601String();
    await db.transaction((tx) async {
      await tx.execute(
        'INSERT INTO attachments(id,owner_account_id,conversation_id,kind,'
        'mime,size,sha256,rel_path,extraction_status,created_at) '
        'VALUES(?,?,?,?,?,?,?,?,?,?)',
        [
          attachmentId,
          owner.value,
          conversation,
          kind,
          mime,
          size,
          'a' * 64,
          'media/$attachmentId',
          'none',
          now,
        ],
      );
      await tx.execute(
        'INSERT INTO content_refs(ref_id,source_kind,source_id,slot,'
        'attachment_id,scope_id,source_seq,revision,state,created_at,updated_at) '
        'VALUES(?,?,?,?,?,?,?,?,?,?,?)',
        [
          refId,
          ContentRefKind.message,
          messageId,
          ContentReferenceService.messageAttachmentSlot,
          attachmentId,
          conversation,
          seq,
          1,
          ContentRefState.active,
          now,
          now,
        ],
      );
    });
  }

  Future<void> resetFixture() async {
    await db.execute('DELETE FROM content_refs');
    await db.execute('DELETE FROM attachments');
    await db.execute('DELETE FROM android_private_chat_exchanges');
    await db.execute('DELETE FROM android_private_chat_canonical_links');
    await db.execute('DELETE FROM owner_delete_tombstones');
    await db.execute('DELETE FROM owner_delete_watermarks');
    await db.execute('DELETE FROM owner_reply_attempts');
    await db.execute('DELETE FROM owner_ai_direct_sources');
    await db.execute('DELETE FROM message_edits');
    await db.execute('DELETE FROM message_dispatch_jobs');
    await db.execute('DELETE FROM message_search_tokens');
    await db.execute('DELETE FROM messages');
    await db.execute('DELETE FROM message_heads');
    await db.execute('DELETE FROM conversation_revisions');
    await db.execute(
      'UPDATE owner_ai_direct_grants SET enabled=1, revision=1 '
      'WHERE owner_account_id=? AND ai_profile_id=?',
      [owner.value, _profile],
    );
  }

  setUpAll(() async {
    data = await Directory.systemTemp.createTemp('jingyu-g3b-history-');
    clock = FakeClock(DateTime.utc(2026, 12, 14, 9));
    host = await buildHost(
      clock: clock,
      config: HostConfig(dataDir: data.path),
    );
    db = host.registry.services.get<Database>();
    cipher = host.registry.services.get<ColumnCipher>();
    final admin = (await host.auth.bootstrapAdmin(
      displayName: 'fixture admin',
      password: _secret,
    )).value;
    final adminSession = (await host.auth.scope(
      (await host.auth.login(
        admin,
        _secret,
        deviceName: 'admin device',
      )).value.accessToken,
    )).value;
    owner = (await adminSession.accounts.createHuman(
      displayName: 'fixture owner',
      password: _secret,
    )).value;
    other = (await adminSession.accounts.createHuman(
      displayName: 'fixture other',
      password: _secret,
    )).value;
    Future<({String bearer, String deviceId, String refresh})> login(
      AccountId account,
      String deviceName,
    ) async {
      final session = (await host.auth.login(
        account,
        _secret,
        deviceName: deviceName,
      )).value;
      return (
        bearer: session.accessToken,
        deviceId: session.deviceId.value,
        refresh: session.refreshToken,
      );
    }

    ownerDevice = await login(owner, 'owner device');
    otherDevice = await login(other, 'other device');
    // A human can only create an AI operated by themselves, from their own
    // authenticated session; the admin session cannot create it for them.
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
    final opened = await call(
      'POST',
      _consentPath,
      body: {'expectedRevision': 0},
    );
    expect(opened.code, 200, reason: '${opened.json}');
    conversation = (opened.json! as Map)['conversationId'] as String;
    expect(conversation, isNotEmpty);
  });

  tearDownAll(() async {
    try {
      http.close(force: true);
    } catch (_) {}
    try {
      await host.shutdown();
    } catch (_) {}
    try {
      await data.delete(recursive: true);
    } catch (_) {}
  });

  setUp(resetFixture);

  test(
    'complete turns, AI display name and metadata come from the real host',
    () async {
      await push('exchange_1', '第一轮提问', '第一轮回答');
      await push('exchange_2', '同文', '同文回答');
      await push('exchange_3', '同文', '同文回答');
      await push('exchange_4', '最后一轮', '最后回答');

      final page = await history();
      expect(page.code, 200, reason: '${page.json}');
      final body = page.json!;
      expect(body['ownerAccountId'], owner.value);
      expect(body['aiProfileId'], _profile);
      expect(body['aiAccountId'], ai.value);
      expect(body['aiDisplayName'], 'fixture AI');
      expect(body['conversationId'], conversation);
      expect(body['grantRevision'], 1);
      expect(body['snapshotSeq'], 8);
      expect(body['conversationRevision'], 0);
      expect(body['firstVisibleSeq'], 1);
      expect(body['hasMore'], false);
      expect(body.containsKey('nextBeforeSeq'), isFalse);

      final turns = turnsOf(body);
      expect(turns, hasLength(4));
      expect(turns.first['userText'], '第一轮提问');
      expect(turns.first['assistantText'], '第一轮回答');
      expect(turns.last['userText'], '最后一轮');
      expect(turns.last['assistantText'], '最后回答');
      expect(turns.first['userSeq'], 1);
      expect(turns.first['assistantSeq'], 2);
      expect(turns.first['userSenderId'], owner.value);
      expect(turns.first['assistantSenderId'], ai.value);
      expect(turns.first['userRevision'], 0);
      expect(turns.first['assistantRevision'], 0);
      expect(turns.first['turnSeq'], 2);
      expect(turns.first['requestId'], isA<String>());
      expect(
        DateTime.parse(turns.first['userSentAt']! as String).isUtc,
        isTrue,
      );
      expect(turns.first['artifacts'], isEmpty);
      // Same text, different source ids: each kept once.
      expect(turns[1]['userText'], '同文');
      expect(turns[2]['userText'], '同文');
      expect(turns[1]['userMessageId'], isNot(turns[2]['userMessageId']));
      expect(
        turns[1]['assistantMessageId'],
        isNot(turns[2]['assistantMessageId']),
      );
    },
  );

  test(
    '120 complete turns page newest-first with frozen snapshot cutoff',
    () async {
      for (var i = 1; i <= 120; i++) {
        await push('exchange_$i', '提问 $i', '回答 $i');
      }
      final first = await history(query: {'limit': '50'});
      expect(first.code, 200, reason: '${first.json}');
      expect(first.json!['snapshotSeq'], 240);
      expect(first.json!['hasMore'], true);
      expect(first.json!['nextBeforeSeq'], 142); // turn 71: max(141,142)
      var turns = turnsOf(first.json);
      expect(turns, hasLength(50));
      expect(turns.first['userText'], '提问 71');
      expect(turns.last['userText'], '提问 120');
      expect(turns.last['assistantText'], '回答 120');

      final second = await history(
        query: {'beforeSeq': '142', 'cutoffSeq': '240', 'limit': '50'},
      );
      expect(second.code, 200, reason: '${second.json}');
      expect(second.json!['snapshotSeq'], 240);
      expect(second.json!['hasMore'], true);
      expect(second.json!['nextBeforeSeq'], 42); // turn 21: max(41,42)
      final secondTurns = turnsOf(second.json);
      expect(secondTurns, hasLength(50));
      expect(secondTurns.first['userText'], '提问 21');
      expect(secondTurns.last['userText'], '提问 70');

      final third = await history(
        query: {'beforeSeq': '42', 'cutoffSeq': '240', 'limit': '50'},
      );
      expect(third.code, 200, reason: '${third.json}');
      expect(third.json!['snapshotSeq'], 240);
      expect(third.json!['hasMore'], false);
      expect(third.json!.containsKey('nextBeforeSeq'), isFalse);
      final thirdTurns = turnsOf(third.json);
      expect(thirdTurns, hasLength(20));
      expect(thirdTurns.first['userText'], '提问 1');
      expect(thirdTurns.last['userText'], '提问 20');

      final all = [...thirdTurns, ...secondTurns, ...turns];
      expect(all, hasLength(120));
      expect({for (final turn in all) turn['userMessageId']}, hasLength(120));
      expect({for (final turn in all) turn['turnSeq']}, hasLength(120));

      // A new turn after page 1 must not shift the frozen snapshot pages.
      await push('exchange_121', '提问 121', '回答 121');
      final frozen = await history(
        query: {'cutoffSeq': '240', 'limit': '50'},
      );
      expect(frozen.json!['snapshotSeq'], 240);
      turns = turnsOf(frozen.json);
      expect(turns, hasLength(50));
      expect(turns.first['userText'], '提问 71');
      expect(turns.last['userText'], '提问 120');
      final live = await history(query: {'limit': '50'});
      expect(live.json!['snapshotSeq'], 242);
      expect(turnsOf(live.json).last['userText'], '提问 121');
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test('edited and recalled turns are omitted from the full history', () async {
    await push('exchange_1', '会被编辑', '编辑前回答');
    await push('exchange_2', '会被撤回', '撤回前回答');
    await push('exchange_3', '保留', '保留回答');

    Future<String> ownerMessageId(String exchangeId) async {
      final rows = await db.query(
        'SELECT message_id FROM messages WHERE conversation_id=? '
        'AND client_msg_id=? AND sender_id=?',
        [conversation, exchangeId, owner.value],
      );
      expect(rows, hasLength(1));
      return rows.single['message_id']! as String;
    }

    final editedId = await ownerMessageId('exchange_1');
    final edited = await call(
      'POST',
      Routes.messageEdit
          .replaceFirst('{conversationId}', conversation)
          .replaceFirst('{messageId}', editedId),
      body: {
        'body': {'text': '编辑后正文'},
      },
    );
    expect(edited.code, 200, reason: '${edited.json}');
    final recalledId = await ownerMessageId('exchange_2');
    final recalled = await call(
      'POST',
      Routes.messageRecall
          .replaceFirst('{conversationId}', conversation)
          .replaceFirst('{messageId}', recalledId),
    );
    expect(recalled.code, 200, reason: '${recalled.json}');

    final page = await history();
    expect(page.code, 200, reason: '${page.json}');
    final turns = turnsOf(page.json);
    expect(turns, hasLength(1));
    expect(turns.single['userText'], '保留');
    expect(turns.single['assistantText'], '保留回答');
    // A revision exists in the source conversation even though the edited and
    // recalled turns are excluded; the client uses this cursor to regenerate.
    expect(page.json!['conversationRevision'], 2);
  });

  test(
    'unpaired, incomplete, mismatched, empty and tombstoned turns are omitted',
    () async {
      final valid = await insertPair(userText: '有效提问', assistantText: '有效回答');
      await insertPair(userText: '未配对', withAttempt: false);
      await insertPair(userText: '等待回复', pending: true);
      await insertPair(userText: '回复失败', failed: true);
      await insertPair(
        userText: '请求号不符',
        assistantText: '不该出现',
        replyClientId: 'other-request',
      );
      await insertPair(userText: '发送者不符', userSenderId: ai.value);
      await insertPair(userText: '', assistantText: '空提问');
      await insertPair(userText: '空回答', assistantText: '');
      await insertPair(userText: '已删除', assistantText: '已删除回答', tombstoneUser: true);
      await insertPair(userText: '另一条有效', assistantText: '另一条回答');

      final page = await history();
      expect(page.code, 200, reason: '${page.json}');
      final turns = turnsOf(page.json);
      expect(turns.map((turn) => turn['userText']).toList(), [
        '有效提问',
        '另一条有效',
      ]);
      expect(turns.first['userMessageId'], valid.userId);
      expect(turns.first['assistantMessageId'], valid.replyId);
    },
  );

  test('artifact references use the A1 unified decision and keep unavailable entries', () async {
    final turn = await insertPair(
      userText: '看这张图',
      assistantText: '看到了',
      userExtra: {'attachmentId': 'att-1', 'name': 'picture.png'},
    );
    await addAttachmentRef(turn.userId, turn.userSeq, attachmentId: 'att-1');
    // A second turn references an attachment id with no readable row/ref.
    final missing = await insertPair(
      userText: '附件已失效',
      assistantText: '收到',
      userExtra: {'attachmentId': 'att-missing'},
    );

    Map<String, Object?> turnOf(Map<String, Object?>? body, String userId) =>
        turnsOf(body).singleWhere(
          (item) => item['userMessageId'] == userId,
        );

    List<Map<String, Object?>> artifactsOf(
      Map<String, Object?>? body,
      String userId,
    ) => [
      for (final item in (turnOf(body, userId)['artifacts']! as List))
        (item as Map).cast<String, Object?>(),
    ];

    final available = await history();
    expect(available.code, 200, reason: '${available.json}');
    final artifacts = artifactsOf(available.json, turn.userId);
    expect(artifacts, hasLength(1));
    final artifact = artifacts.single;
    expect(artifact['messageId'], turn.userId);
    expect(artifact['role'], 'user');
    expect(artifact['attachmentId'], 'att-1');
    expect(artifact['artifactId'], 'att-1');
    expect(
      artifact['refId'],
      ContentReferenceService.refIdFor(
        ContentRefKind.message,
        turn.userId,
        ContentReferenceService.messageAttachmentSlot,
      ),
    );
    expect(artifact['version'], 1);
    expect(artifact['kind'], 'image');
    expect(artifact['mime'], 'image/png');
    expect(artifact['size'], 123);
    expect(artifact['fileName'], 'picture.png');
    expect(artifact['state'], 'available');
    expect(artifact['reason'], 'visible');

    // An unavailable artifact still carries non-empty kind/mime (strict client
    // parsers require them) and a machine reason, never content or a path.
    final missingArtifact = artifactsOf(available.json, missing.userId).single;
    expect(missingArtifact['attachmentId'], 'att-missing');
    expect(missingArtifact['artifactId'], 'att-missing');
    expect(missingArtifact['state'], 'unavailable');
    expect(
      missingArtifact['reason'],
      anyOf('no_ref', 'content_missing'),
    );
    expect(missingArtifact['kind'], isA<String>());
    expect((missingArtifact['kind']! as String).isNotEmpty, isTrue);
    expect(missingArtifact['mime'], isA<String>());
    expect((missingArtifact['mime']! as String).isNotEmpty, isTrue);
    expect(missingArtifact.containsKey('fileName'), isFalse);
    expect(missingArtifact.containsKey('size'), isFalse);

    // Revoking the reference makes the same artifact unavailable with safe
    // metadata and a machine reason; content is never served through this route.
    await db.execute(
      "UPDATE content_refs SET state='revoked', revision=revision+1 "
      'WHERE source_id=?',
      [turn.userId],
    );
    final unavailable = await history();
    expect(unavailable.code, 200, reason: '${unavailable.json}');
    final denied = artifactsOf(unavailable.json, turn.userId).single;
    expect(denied['attachmentId'], 'att-1');
    expect(denied['kind'], 'image');
    expect(denied['mime'], 'image/png');
    expect(denied['fileName'], 'picture.png');
    expect(denied['state'], 'unavailable');
    expect(denied['reason'], 'state:revoked');
    // The text turn itself stays in the history.
    expect(turnOf(unavailable.json, turn.userId)['userText'], '看这张图');
  });

  test('auth, ownership, query validation and active-grant gate fail closed', () async {
    await push('exchange_1', '授权内提问', '授权内回答');

    final anonymous = await call('GET', _historyPath, bearer: '');
    expect(anonymous.code, 401);
    final foreign = await history(bearer: otherDevice.bearer);
    expect(foreign.code, 404);
    final missingAi = await call(
      'GET',
      '$_base/not-owned-ai/owner-direct-history',
    );
    expect(missingAi.code, 404);
    final invalidAi = await call('GET', '$_base/bad%20ai/owner-direct-history');
    expect(invalidAi.code, 400);

    for (final query in <Map<String, String>>[
      {'limit': '0'},
      {'limit': '101'},
      {'limit': 'abc'},
      {'beforeSeq': '-1'},
      {'beforeSeq': '1.5'},
      {'cutoffSeq': 'x'},
      {'unknown': '1'},
    ]) {
      final bad = await history(query: query);
      expect(bad.code, 400, reason: 'query $query -> ${bad.json}');
    }
    final emptyBefore = await history(query: {'beforeSeq': '0'});
    expect(emptyBefore.code, 200);
    expect(turnsOf(emptyBefore.json), isEmpty);
    expect(emptyBefore.json!['hasMore'], false);
    expect(emptyBefore.json!['snapshotSeq'], 2);

    // Revoke through the real consent route: no new history page may be read
    // (so no session can be seeded), while the original owner keeps ordinary
    // chat read access through the existing sync route.
    final revoked = await call(
      'DELETE',
      _consentPath,
      body: {'expectedRevision': 1},
    );
    expect(revoked.code, 200, reason: '${revoked.json}');
    expect((revoked.json! as Map)['enabled'], false);
    final afterRevoke = await history();
    expect(afterRevoke.code, 404);
    final sync = await call(
      'GET',
      Routes.sync.replaceFirst('{conversationId}', conversation),
      query: {'afterSeq': '0'},
    );
    expect(sync.code, 200, reason: '${sync.json}');

    // Re-authorizing establishes a fresh valid grant; the same history reads
    // again under the new grant revision.
    final reopened = await call(
      'POST',
      _consentPath,
      body: {'expectedRevision': 2},
    );
    expect(reopened.code, 200, reason: '${reopened.json}');
    expect((reopened.json! as Map)['revision'], 3);
    final again = await history();
    expect(again.code, 200, reason: '${again.json}');
    expect(again.json!['grantRevision'], 3);
    expect(turnsOf(again.json).single['userText'], '授权内提问');
  });

  test('empty history is an empty page with boundary zero', () async {
    final page = await history();
    expect(page.code, 200, reason: '${page.json}');
    expect(page.json!['snapshotSeq'], 0);
    expect(page.json!['conversationRevision'], 0);
    expect(page.json!['hasMore'], false);
    expect(turnsOf(page.json), isEmpty);
  });
}
