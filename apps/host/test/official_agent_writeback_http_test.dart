/// R3/G4b host-side bound-private-chat write-back.
///
/// Real host + real SQLite + real HTTP (`buildHost` + `serve`):
/// `POST /api/v1/ai-profiles/{aiId}/owner-direct-turns`,
/// `GET ?turnKey=` and `GET /{operationKey}`. Covers commit, idempotent replay,
/// ACK-lost readback, artifact v1→v2, rollback, concurrent
/// duplicates and the G3b history re-read.
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/messages/attachments.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:test/test.dart';

const _profile = 'g4b-writeback-profile';
const _otherProfile = 'g4b-other-profile';
const _base = '/api/v1/ai-profiles';
const _secret = 'g4b-test-password-2026';
const _turnsPath = '$_base/$_profile/owner-direct-turns';
const _historyPath = '$_base/$_profile/owner-direct-history';
const _chatPath = '$_base/$_profile/android-private-chat';
const _consentPath = '$_base/$_profile/direct-conversation';

// Two-page RTF fixtures: v2 replaces the second page with a table.
const _rtfV1 =
    r'{\rtf1\ansi\deff0{\pard Project weekly report page 1.\par}{\pard Page 2: tasks and owners.\par}}';
const _rtfV2 =
    r'{\rtf1\ansi\deff0{\pard Project weekly report page 1.\par}{\trowd\cellx3000 Task A\cell Task B\cell\row}}';

void main() {
  late Directory data;
  late Host host;
  late FakeClock clock;
  late Database db;
  late ColumnCipher cipher;
  late AccountId owner, other, ai, otherAi;
  late ({String bearer, String deviceId, String refresh}) ownerDevice;
  late ({String bearer, String deviceId, String refresh}) otherDevice;
  late HttpClient http;
  late HttpServer server;
  late String conversation;
  late AttachmentService sourceAttachments;

  Future<({int code, Object? json})> call(
    String method,
    String path, {
    Object? body,
    String? bearer,
    bool includeAuth = true,
    Map<String, String>? query,
  }) async {
    var uri = Uri.parse('http://127.0.0.1:${server.port}$path');
    if (query != null) uri = uri.replace(queryParameters: query);
    final request = await http.openUrl(method, uri);
    if (includeAuth) {
      request.headers.set(
        'authorization',
        'Bearer ${bearer ?? ownerDevice.bearer}',
      );
    }
    if (body != null) {
      final encoded = utf8.encode(jsonEncode(body));
      request.headers.contentType = ContentType.json;
      request.contentLength = encoded.length;
      request.add(encoded);
    }
    final response = await request.close();
    final text = await utf8.decoder.bind(response).join();
    return (
      code: response.statusCode,
      json: text.isEmpty ? null : jsonDecode(text),
    );
  }

  Map<String, Object?>? asMap(Object? value) =>
      value == null ? null : (value as Map).cast<String, Object?>();

  List<Map<String, Object?>> asMapList(Object? value) => [
    for (final item in (value as List? ?? const <Object?>[]))
      (item as Map).cast<String, Object?>(),
  ];

  Future<({int code, Map<String, Object?>? json})> postTurn(
    Map<String, Object?> body, {
    String? bearer,
    bool includeAuth = true,
    String profile = _profile,
  }) async {
    final response = await call(
      'POST',
      '$_base/$profile/owner-direct-turns',
      body: body,
      bearer: bearer,
      includeAuth: includeAuth,
    );
    return (code: response.code, json: asMap(response.json));
  }

  Future<({int code, Map<String, Object?>? json})> getTurnReceipts({
    Map<String, String>? query,
    String? bearer,
    bool includeAuth = true,
    Object? body,
  }) async {
    final response = await call(
      'GET',
      _turnsPath,
      query: query,
      body: body,
      bearer: bearer,
      includeAuth: includeAuth,
    );
    return (code: response.code, json: asMap(response.json));
  }

  Future<({int code, Map<String, Object?>? json})> getOperation(
    String operationKey, {
    Map<String, String>? query,
    Object? body,
    String? bearer,
    bool includeAuth = true,
  }) async {
    final response = await call(
      'GET',
      '$_turnsPath/$operationKey',
      query: query,
      body: body,
      bearer: bearer,
      includeAuth: includeAuth,
    );
    return (code: response.code, json: asMap(response.json));
  }

  Future<({int code, Map<String, Object?>? json})> history() async {
    final response = await call('GET', _historyPath);
    return (code: response.code, json: asMap(response.json));
  }

  Map<String, Object?> artifactWire({
    String artifactId = 'weekly-report',
    int version = 1,
    int? baseVersion,
    String name = '项目周报.rtf',
    String mime = 'application/rtf',
    List<int>? bytes,
    String? attachmentId,
    String? sha256Hex,
    int? declaredSize,
    bool declareDigest = true,
  }) {
    final digest =
        sha256Hex ?? (bytes == null ? null : sha256.convert(bytes).toString());
    final size = declaredSize ?? bytes?.length;
    return {
      'artifactId': artifactId,
      'version': version,
      'baseVersion': ?baseVersion,
      'name': name,
      'mime': mime,
      'attachmentId': ?attachmentId,
      if (bytes != null) 'contentBase64': base64Encode(bytes),
      if (declareDigest && digest != null) 'sha256': digest,
      if (declareDigest && size != null) 'size': size,
    };
  }

  Map<String, Object?> writebackBody({
    required String turnKey,
    String? question = '帮我写本周周报',
    String? answer = '周报已生成',
    List<Map<String, Object?>> artifacts = const [],
    String? conversationId,
    String sessionId = 'dsh-1',
    int sessionGeneration = 3,
    int authGeneration = 2,
    String? questionSourceId,
    String? answerSourceId,
  }) => {
    'conversationId': conversationId ?? conversation,
    'sessionId': sessionId,
    'sessionGeneration': sessionGeneration,
    'authGeneration': authGeneration,
    'turn': {
      'turnKey': turnKey,
      if (question != null)
        'question': {'text': question, 'sourceId': ?questionSourceId},
      if (answer != null)
        'answer': {'text': answer, 'sourceId': ?answerSourceId},
      if (artifacts.isNotEmpty) 'artifacts': artifacts,
    },
  };

  Future<Map<String, Object?>> commitTurn({
    required String turnKey,
    required List<Map<String, Object?>> artifacts,
    String? question = '帮我写本周周报',
    String? answer = '周报已生成',
    String sessionId = 'dsh-1',
    int sessionGeneration = 3,
    String? questionSourceId,
    String? answerSourceId,
  }) async {
    final response = await postTurn(
      writebackBody(
        turnKey: turnKey,
        question: question,
        answer: answer,
        artifacts: artifacts,
        sessionId: sessionId,
        sessionGeneration: sessionGeneration,
        questionSourceId: questionSourceId,
        answerSourceId: answerSourceId,
      ),
    );
    expect(response.code, 200, reason: '${response.json}');
    return response.json!;
  }

  Map<String, Object?> receiptOf(Map<String, Object?>? body, String part) =>
      asMapList(body?['receipts']).singleWhere((r) => r['part'] == part);

  Map<String, Object?> decodeBody(Map<String, Object?> row) {
    final id = row['message_id'] as String;
    final plain = cipher.decrypt(
      row['body'] as String,
      aad: 'messages:body:$id',
    );
    expect(plain.isOk, isTrue, reason: 'stored body should decrypt');
    return (jsonDecode(plain.value) as Map).cast<String, Object?>();
  }

  Future<Map<String, Object?>> messageRow(String messageId) async {
    final rows = await db.query('SELECT * FROM messages WHERE message_id = ?', [
      messageId,
    ]);
    expect(rows, hasLength(1));
    return rows.single;
  }

  Future<Map<String, int>> counts() async {
    Future<int> count(String table) async =>
        (await db.query('SELECT COUNT(*) AS n FROM $table')).single['n']!
            as int;
    return {
      'messages': await count('messages'),
      'receipts': await count('agent_writeback_receipts'),
      'versions': await count('agent_artifact_versions'),
      'attachments': await count('attachments'),
      'attempts': await count('owner_reply_attempts'),
      'sources': await count('owner_ai_direct_sources'),
      'dispatch': await count('message_dispatch_jobs'),
    };
  }

  int mediaFileCount(String accountId) {
    final dir = Directory('${data.path}/media/$accountId');
    if (!dir.existsSync()) return 0;
    return dir.listSync(recursive: true).whereType<File>().length;
  }

  Future<String> uploadOwnerAttachment({
    required List<int> bytes,
    required String mime,
    required String kind,
    required String uploader,
    String? conversationId,
  }) async {
    final initiated = await sourceAttachments.initiateUpload(
      ownerAccountId: uploader,
      mime: mime,
      size: bytes.length,
      kind: kind,
      conversationId: conversationId ?? conversation,
    );
    expect(initiated.isOk, isTrue, reason: '${initiated.failureOrNull}');
    final uploadId = initiated.value['uploadId'] as String;
    final chunk = await sourceAttachments.uploadChunk(
      ownerAccountId: uploader,
      uploadId: uploadId,
      index: 0,
      bytes: bytes,
    );
    expect(chunk.isOk, isTrue, reason: '${chunk.failureOrNull}');
    final done = await sourceAttachments.completeUpload(
      ownerAccountId: uploader,
      uploadId: uploadId,
    );
    expect(done.isOk, isTrue, reason: '${done.failureOrNull}');
    return done.value['id'] as String;
  }

  Future<Map<String, Object?>> pushPlain(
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
    return asMap(response.json)!;
  }

  Future<void> resetFixture() async {
    await db.execute('DELETE FROM agent_artifact_versions');
    await db.execute('DELETE FROM agent_writeback_receipts');
    await db.execute('DELETE FROM content_refs');
    await db.execute('DELETE FROM owner_delete_tombstones');
    await db.execute('DELETE FROM owner_delete_watermarks');
    await db.execute('DELETE FROM android_private_chat_exchanges');
    await db.execute('DELETE FROM android_private_chat_canonical_links');
    await db.execute('DELETE FROM owner_reply_attempts');
    await db.execute('DELETE FROM owner_ai_direct_sources');
    await db.execute('DELETE FROM attachments');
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
    final media = Directory('${data.path}/media');
    if (await media.exists()) await media.delete(recursive: true);
  }

  setUpAll(() async {
    data = await Directory.systemTemp.createTemp('jingyu-g4b-writeback-');
    clock = FakeClock(DateTime.utc(2026, 12, 18, 9));
    host = await buildHost(
      clock: clock,
      config: HostConfig(dataDir: data.path),
    );
    db = host.registry.services.get<Database>();
    cipher = host.registry.services.get<ColumnCipher>();
    sourceAttachments = AttachmentService(
      database: db,
      cipher: cipher,
      mediaDir: '${data.path}/media',
      clock: clock,
    );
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
    final ownerSession = (await host.auth.scope(ownerDevice.bearer)).value;
    ai = (await ownerSession.accounts.createAi(
      operator: owner,
      displayName: 'fixture AI',
    )).value;
    await db.execute('INSERT INTO ai_profile(id, account_id) VALUES (?, ?)', [
      _profile,
      ai.value,
    ]);
    final otherSession = (await host.auth.scope(otherDevice.bearer)).value;
    otherAi = (await otherSession.accounts.createAi(
      operator: other,
      displayName: 'fixture other AI',
    )).value;
    await db.execute('INSERT INTO ai_profile(id, account_id) VALUES (?, ?)', [
      _otherProfile,
      otherAi.value,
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
    'a complete turn commits question, answer and AI-owned artifact atomically',
    () async {
      final bytes = utf8.encode(_rtfV1);
      final response = await postTurn(
        writebackBody(
          turnKey: 'turn-1',
          artifacts: [artifactWire(bytes: bytes)],
          questionSourceId: 'q-1',
          answerSourceId: 'a-1',
        ),
      );
      expect(response.code, 200, reason: '${response.json}');
      final body = response.json!;
      expect(body['turnKey'], 'turn-1');
      expect(body['conversationId'], conversation);
      expect(body['duplicate'], false);
      final receipts = asMapList(body['receipts']);
      expect(receipts, hasLength(3));
      expect(receipts.map((r) => r['part']), [
        'question',
        'answer',
        'artifact',
      ]);

      final question = receiptOf(body, 'question');
      final answer = receiptOf(body, 'answer');
      final artifact = receiptOf(body, 'artifact');
      expect(question['stableSourceId'], 'q-1');
      expect(answer['stableSourceId'], 'a-1');
      expect(artifact['artifactId'], 'weekly-report');
      expect(artifact['artifactVersion'], 1);
      expect(artifact['attachmentId'], isA<String>());
      expect((artifact['attachmentId']! as String).isNotEmpty, isTrue);
      expect(artifact['name'], '项目周报.rtf');
      expect(artifact['mime'], 'application/rtf');
      expect(artifact['size'], bytes.length);
      expect(artifact['sha256'], sha256.convert(bytes).toString());
      expect(artifact['artifactState'], 'available');
      for (final receipt in [question, answer, artifact]) {
        expect(receipt['messageId'], isA<String>());
        expect(receipt['seq'], isA<int>());
        expect(receipt['turnKey'], 'turn-1');
        expect(receipt['conversationId'], conversation);
        expect((receipt['sentAt']! as String).endsWith('Z'), isTrue);
      }
      expect(receipts.map((r) => r['seq']).toList(), [1, 2, 3]);

      final deliveredId = artifact['attachmentId']! as String;

      // Canonical rows: owner text, AI text, AI file; all origin agent.
      final questionRow = await messageRow(question['messageId']! as String);
      final answerRow = await messageRow(answer['messageId']! as String);
      final fileRow = await messageRow(artifact['messageId']! as String);
      expect(questionRow['sender_id'], owner.value);
      expect(questionRow['kind'], 'text');
      expect(answerRow['sender_id'], ai.value);
      expect(answerRow['kind'], 'text');
      expect(fileRow['sender_id'], ai.value);
      expect(fileRow['kind'], 'file');
      expect(questionRow['client_msg_id'], isNot(answerRow['client_msg_id']));
      final questionBody = decodeBody(questionRow);
      final answerBody = decodeBody(answerRow);
      final fileBody = decodeBody(fileRow);
      expect(questionBody['text'], '帮我写本周周报');
      expect(questionBody['source'], 'agent');
      expect(questionBody['writebackKey'], question['operationKey']);
      expect(questionBody['turnKey'], 'turn-1');
      expect(questionBody['sessionId'], 'dsh-1');
      expect(questionBody['sessionGeneration'], 3);
      expect(questionBody['authGeneration'], 2);
      expect(questionBody['stableSourceId'], 'q-1');
      expect(answerBody['text'], '周报已生成');
      expect(answerBody['source'], 'agent');
      expect(fileBody['attachmentId'], deliveredId);
      expect(fileBody['name'], '项目周报.rtf');
      expect(fileBody['mime'], 'application/rtf');
      expect(fileBody['size'], bytes.length);
      expect(fileBody['sha256'], sha256.convert(bytes).toString());
      expect(fileBody['artifactId'], 'weekly-report');
      expect(fileBody['version'], 1);
      expect(fileBody['source'], 'agent');
      expect(fileBody['turnKey'], 'turn-1');
      expect(fileBody.containsKey('baseVersion'), isFalse);

      // Delivered attachment is an AI-owned copy bound to this conversation.
      final attachmentRows = await db.query(
        'SELECT * FROM attachments WHERE id = ?',
        [deliveredId],
      );
      expect(attachmentRows, hasLength(1));
      final attachment = attachmentRows.single;
      expect(attachment['owner_account_id'], ai.value);
      expect(attachment['conversation_id'], conversation);
      expect(attachment['kind'], 'file');
      expect(attachment['mime'], 'application/rtf');
      expect(attachment['size'], bytes.length);
      expect(attachment['sha256'], sha256.convert(bytes).toString());
      expect(attachment['rel_path'], '${ai.value}/$deliveredId');
      final stagedFile = File('${data.path}/media/${attachment['rel_path']}');
      expect(stagedFile.existsSync(), isTrue);
      expect(stagedFile.readAsBytesSync(), bytes);

      // A1 reference exists for the AI file message and passes the unified
      // decision (attachment owner == sender, conversation matches).
      final refs = await db.query(
        'SELECT * FROM content_refs WHERE source_id = ? AND source_kind = ?',
        [fileRow['message_id'], ContentRefKind.message],
      );
      expect(refs, hasLength(1));
      expect(refs.single['attachment_id'], deliveredId);
      expect(refs.single['state'], ContentRefState.active);

      // R3/N2: index + independent push lanes; no observer/reply lane exists.
      final jobs = await db.query(
        'SELECT destination, origin FROM message_dispatch_jobs',
      );
      expect(jobs, hasLength(6));
      expect(jobs.where((job) => job['destination'] == 'index'), hasLength(3));
      expect(jobs.where((job) => job['destination'] == 'push'), hasLength(3));
      expect(jobs.every((job) => job['origin'] == 'agent'), isTrue);

      // Attempt pair is completed; owner_ai_direct_sources is never written.
      final attempts = await db.query('SELECT * FROM owner_reply_attempts');
      expect(attempts, hasLength(1));
      final attempt = attempts.single;
      expect(attempt['source_message_id'], question['messageId']);
      expect(attempt['reply_id'], answer['messageId']);
      expect(attempt['request_id'], answerRow['client_msg_id']);
      expect(attempt['status'], 'completed');
      expect(attempt['ai_profile_id'], _profile);
      expect(attempt['owner_account_id'], owner.value);
      expect(attempt['ai_account_id'], ai.value);
      expect(attempt['conversation_id'], conversation);
      expect(attempt['grant_revision'], 1);
      expect(await db.query('SELECT * FROM owner_ai_direct_sources'), isEmpty);

      // Version ledger: real artifact ID/version and the final answer link.
      final versions = await db.query('SELECT * FROM agent_artifact_versions');
      expect(versions, hasLength(1));
      final version = versions.single;
      expect(version['owner_id'], owner.value);
      expect(version['ai_id'], _profile);
      expect(version['conversation_id'], conversation);
      expect(version['artifact_id'], 'weekly-report');
      expect(version['version'], 1);
      expect(version['base_version'], isNull);
      expect(version['name'], '项目周报.rtf');
      expect(version['mime'], 'application/rtf');
      expect(version['attachment_id'], deliveredId);
      expect(version['sha256'], sha256.convert(bytes).toString());
      expect(version['size'], bytes.length);
      expect(version['message_id'], fileRow['message_id']);
      expect(version['source_turn_id'], 'turn-1');
      expect(version['source_message_id'], answer['messageId']);
      expect(version['operation_key'], artifact['operationKey']);

      // Receipt rows carry all three operations and the association evidence.
      final receiptRows = await db.query(
        'SELECT * FROM agent_writeback_receipts ORDER BY message_seq',
      );
      expect(receiptRows, hasLength(3));
      expect(receiptRows.map((row) => row['part']), [
        'question',
        'answer',
        'artifact',
      ]);
      for (final row in receiptRows) {
        expect(row['owner_id'], owner.value);
        expect(row['ai_id'], _profile);
        expect(row['conversation_id'], conversation);
        expect(row['turn_key'], 'turn-1');
        expect(row['session_id'], 'dsh-1');
        expect(row['session_generation'], 3);
        expect(row['auth_generation'], 2);
      }

      // G3b history re-reads the write-back turn with the real artifact.
      final page = await history();
      expect(page.code, 200, reason: '${page.json}');
      final turns = asMapList(page.json!['turns']);
      expect(turns, hasLength(1));
      final turn = turns.single;
      expect(turn['userMessageId'], question['messageId']);
      expect(turn['assistantMessageId'], answer['messageId']);
      expect(turn['userText'], '帮我写本周周报');
      expect(turn['assistantText'], '周报已生成');
      expect(turn['requestId'], answerRow['client_msg_id']);
      final artifacts = asMapList(turn['artifacts']);
      expect(artifacts, hasLength(1));
      final historical = artifacts.single;
      expect(historical['messageId'], fileRow['message_id']);
      expect(historical['role'], 'assistant');
      expect(historical['attachmentId'], deliveredId);
      expect(historical['artifactId'], 'weekly-report');
      expect(historical['version'], 1);
      expect(historical['fileName'], '项目周报.rtf');
      expect(historical['mime'], 'application/rtf');
      expect(historical['size'], bytes.length);
      expect(historical['state'], 'available');

      // No observer or second reply appears after the index dispatcher drains.
      final before = await counts();
      await Future<void>.delayed(const Duration(milliseconds: 350));
      expect(await counts(), before);
    },
  );

  test(
    'replay is idempotent across session generations and ACK loss reads back',
    () async {
      final bytes = utf8.encode(_rtfV1);
      Map<String, Object?> replayBody({
        String sessionId = 'dsh-1',
        int sessionGeneration = 3,
        String answer = '周报已生成',
      }) => writebackBody(
        turnKey: 'turn-1',
        answer: answer,
        artifacts: [artifactWire(bytes: bytes)],
        sessionId: sessionId,
        sessionGeneration: sessionGeneration,
        questionSourceId: 'q-1',
        answerSourceId: 'a-1',
      );

      final original = await commitTurn(
        turnKey: 'turn-1',
        artifacts: [artifactWire(bytes: bytes)],
        questionSourceId: 'q-1',
        answerSourceId: 'a-1',
      );
      final before = await counts();
      final filesBefore = mediaFileCount(ai.value);

      final replay = await postTurn(
        replayBody(sessionId: 'dsh-2', sessionGeneration: 9),
      );
      expect(replay.code, 200, reason: '${replay.json}');
      expect(replay.json!['duplicate'], true);
      final replayReceipts = asMapList(replay.json!['receipts']);
      expect(replayReceipts, hasLength(3));
      for (final receipt in replayReceipts) {
        expect(receipt['duplicate'], true);
        final originalReceipt = asMapList(
          original['receipts'],
        ).singleWhere((item) => item['part'] == receipt['part']);
        expect(receipt['messageId'], originalReceipt['messageId']);
        expect(receipt['seq'], originalReceipt['seq']);
      }
      expect(await counts(), before);
      expect(mediaFileCount(ai.value), filesBefore);

      // ACK lost: read the receipts back by turn key and by operation key.
      final turnReadback = await getTurnReceipts(query: {'turnKey': 'turn-1'});
      expect(turnReadback.code, 200, reason: '${turnReadback.json}');
      expect(turnReadback.json!.keys.toSet(), {
        'turnKey',
        'conversationId',
        'receipts',
      });
      expect(turnReadback.json!['turnKey'], 'turn-1');
      expect(turnReadback.json!['conversationId'], conversation);
      final readbackReceipts = asMapList(turnReadback.json!['receipts']);
      expect(readbackReceipts, hasLength(3));
      for (final receipt in readbackReceipts) {
        final originalReceipt = asMapList(
          original['receipts'],
        ).singleWhere((item) => item['part'] == receipt['part']);
        expect(receipt['messageId'], originalReceipt['messageId']);
        expect(receipt['operationKey'], originalReceipt['operationKey']);
      }
      final readbackArtifact = readbackReceipts.singleWhere(
        (receipt) => receipt['part'] == 'artifact',
      );
      expect(readbackArtifact['artifactId'], 'weekly-report');
      expect(readbackArtifact['artifactVersion'], 1);
      expect(readbackArtifact['artifactState'], 'available');

      final answerOperation = receiptOf(original, 'answer')['operationKey'];
      final operationReadback = await getOperation(answerOperation! as String);
      expect(operationReadback.code, 200, reason: '${operationReadback.json}');
      expect(operationReadback.json!.keys.toSet(), {'receipt'});
      final single = asMap(operationReadback.json!['receipt'])!;
      expect(single['part'], 'answer');
      expect(single['messageId'], receiptOf(original, 'answer')['messageId']);
      expect(single['operationKey'], answerOperation);

      final unknown = await getOperation('wb_${'0' * 64}');
      expect(unknown.code, 404);

      // Unknown turn keys are an empty (not failed) readback.
      final unknownTurn = await getTurnReceipts(
        query: {'turnKey': 'turn-unknown'},
      );
      expect(unknownTurn.code, 200, reason: '${unknownTurn.json}');
      expect(unknownTurn.json!['turnKey'], 'turn-unknown');
      expect(unknownTurn.json!['conversationId'], conversation);
      expect(asMapList(unknownTurn.json!['receipts']), isEmpty);

      // Replaying again after readback still writes nothing.
      final replayAgain = await postTurn(replayBody());
      expect(replayAgain.code, 200);
      expect(replayAgain.json!['duplicate'], true);
      expect(await counts(), before);

      // Same key, different content is a stable conflict.
      final conflict = await postTurn(replayBody(answer: '周报已生成（改）'));
      expect(conflict.code, 409, reason: '${conflict.json}');
      expect(conflict.json!['error'], 'conflict');
      expect(conflict.json!['code'], 'conflict');
      expect(await counts(), before);

      // A1 revocation is reflected dynamically in receipt readback.
      await db.execute(
        "UPDATE content_refs SET state='revoked', revision=revision+1 "
        'WHERE attachment_id = ?',
        [receiptOf(original, 'artifact')['attachmentId']],
      );
      final afterRevoke = await getTurnReceipts(query: {'turnKey': 'turn-1'});
      expect(afterRevoke.code, 200);
      final revokedArtifact = asMapList(
        afterRevoke.json!['receipts'],
      ).singleWhere((receipt) => receipt['part'] == 'artifact');
      expect(revokedArtifact['artifactState'], 'unavailable');
      // The committed turn still reads as a complete history turn; the artifact
      // is present but unavailable with safe metadata only.
      final page = await history();
      expect(page.code, 200, reason: '${page.json}');
      final artifact = asMapList(
        asMapList(page.json!['turns']).single['artifacts'],
      ).single;
      expect(artifact['artifactId'], 'weekly-report');
      expect(artifact['version'], 1);
      expect(artifact['state'], 'unavailable');
    },
  );

  test(
    'artifact versions advance with baseVersion checks and keep old rows',
    () async {
      final bytesV1 = utf8.encode(_rtfV1);
      final bytesV2 = utf8.encode(_rtfV2);
      expect(bytesV1, isNot(equals(bytesV2)));

      final v1 = await commitTurn(
        turnKey: 'turn-1',
        artifacts: [artifactWire(bytes: bytesV1)],
        questionSourceId: 'q-1',
        answerSourceId: 'a-1',
      );
      final v1Artifact = receiptOf(v1, 'artifact');
      final v1Attachment = v1Artifact['attachmentId']! as String;

      final v2 = await commitTurn(
        turnKey: 'turn-2',
        artifacts: [artifactWire(version: 2, baseVersion: 1, bytes: bytesV2)],
        questionSourceId: 'q-2',
        answerSourceId: 'a-2',
      );
      expect(v2['duplicate'], false);
      final v2Artifact = receiptOf(v2, 'artifact');
      expect(v2Artifact['artifactId'], 'weekly-report');
      expect(v2Artifact['artifactVersion'], 2);
      expect(v2Artifact['attachmentId'], isNot(v1Attachment));
      expect(v2Artifact['size'], bytesV2.length);
      expect(v2Artifact['sha256'], sha256.convert(bytesV2).toString());

      final versions = await db.query(
        'SELECT * FROM agent_artifact_versions ORDER BY version ASC',
      );
      expect(versions, hasLength(2));
      expect(versions[0]['version'], 1);
      expect(versions[0]['attachment_id'], v1Attachment);
      expect(versions[1]['version'], 2);
      expect(versions[1]['base_version'], 1);
      expect(versions[1]['attachment_id'], v2Artifact['attachmentId']);
      expect(versions[1]['source_turn_id'], 'turn-2');
      expect(
        versions[1]['source_message_id'],
        receiptOf(v2, 'answer')['messageId'],
      );
      expect(versions[1]['message_id'], v2Artifact['messageId']);

      // The new version is a real, readable AI-owned file.
      final v2Attachment = (await db.query(
        'SELECT * FROM attachments WHERE id = ?',
        [v2Artifact['attachmentId']],
      )).single;
      expect(v2Attachment['owner_account_id'], ai.value);
      expect(v2Attachment['conversation_id'], conversation);
      final v2File = File('${data.path}/media/${v2Attachment['rel_path']}');
      expect(v2File.existsSync(), isTrue);
      expect(v2File.readAsBytesSync(), bytesV2);

      final page = await history();
      expect(page.code, 200, reason: '${page.json}');
      final turns = asMapList(page.json!['turns']);
      expect(turns, hasLength(2));
      final artifactsTurn1 = asMapList(turns[0]['artifacts']);
      final artifactsTurn2 = asMapList(turns[1]['artifacts']);
      expect(artifactsTurn1, hasLength(1));
      expect(artifactsTurn2, hasLength(1));
      expect(artifactsTurn1.single['artifactId'], 'weekly-report');
      expect(artifactsTurn1.single['version'], 1);
      expect(artifactsTurn1.single['attachmentId'], v1Attachment);
      expect(artifactsTurn2.single['artifactId'], 'weekly-report');
      expect(artifactsTurn2.single['version'], 2);
      expect(artifactsTurn2.single['attachmentId'], v2Artifact['attachmentId']);
      expect(artifactsTurn2.single['state'], 'available');

      final before = await counts();
      final filesBefore = mediaFileCount(ai.value);

      // Stale artifact version: v2 is already the current version, so asking for
      // v2 (baseVersion 1) again must conflict and roll back the whole turn,
      // including the staged blob for the new question/answer/artifact.
      final stale = await postTurn(
        writebackBody(
          turnKey: 'turn-3',
          artifacts: [artifactWire(version: 2, baseVersion: 1, bytes: bytesV1)],
          questionSourceId: 'q-3',
          answerSourceId: 'a-3',
        ),
      );
      expect(stale.code, 409, reason: '${stale.json}');
      expect(stale.json!['error'], 'conflict');
      expect(stale.json!['code'], 'artifact_version_conflict');
      expect(await counts(), before);
      expect(mediaFileCount(ai.value), filesBefore);

      // Reusing an already-committed turn key with different artifact bytes is a
      // same-key/different-digest conflict.
      final sameKey = await postTurn(
        writebackBody(
          turnKey: 'turn-1',
          artifacts: [artifactWire(bytes: bytesV2)],
          questionSourceId: 'q-1',
          answerSourceId: 'a-1',
        ),
      );
      expect(sameKey.code, 409, reason: '${sameKey.json}');
      expect(sameKey.json!['error'], 'conflict');
      expect(sameKey.json!['code'], 'conflict');
      expect(await counts(), before);
      expect(mediaFileCount(ai.value), filesBefore);
    },
  );

  test(
    'failed artifact validation rolls back the whole turn and cleans staging',
    () async {
      final bytes = utf8.encode(_rtfV1);
      await commitTurn(
        turnKey: 'turn-1',
        artifacts: [artifactWire(bytes: bytes)],
        questionSourceId: 'q-1',
        answerSourceId: 'a-1',
      );
      final before = await counts();
      final filesBefore = mediaFileCount(ai.value);

      Future<void> expectFailure(
        Map<String, Object?> body,
        int status, {
        String? code,
      }) async {
        final response = await postTurn(body);
        expect(response.code, status, reason: '${response.json}');
        if (code != null) expect(response.json!['code'], code);
        expect(await counts(), before);
        expect(mediaFileCount(ai.value), filesBefore);
      }

      // Declared sha256 does not match the actual inline bytes.
      await expectFailure(
        writebackBody(
          turnKey: 'turn-bad-sha',
          artifacts: [artifactWire(bytes: bytes, sha256Hex: '0' * 64)],
        ),
        400,
      );
      // Declared size does not match the actual inline bytes.
      await expectFailure(
        writebackBody(
          turnKey: 'turn-bad-size',
          artifacts: [
            artifactWire(bytes: bytes, declaredSize: bytes.length + 1),
          ],
        ),
        400,
      );
      // Neither inline bytes nor a source attachment.
      await expectFailure(
        writebackBody(turnKey: 'turn-no-source', artifacts: [artifactWire()]),
        400,
      );
      // Both byte sources at once.
      await expectFailure(
        writebackBody(
          turnKey: 'turn-both-sources',
          artifacts: [artifactWire(bytes: bytes, attachmentId: 'att-source')],
        ),
        400,
      );
      // Unknown source attachment cannot be impersonated.
      await expectFailure(
        writebackBody(
          turnKey: 'turn-missing-source',
          artifacts: [artifactWire(attachmentId: 'att-missing')],
        ),
        404,
      );
      // Stale artifact version: question/answer must not be left behind.
      await expectFailure(
        writebackBody(
          turnKey: 'turn-bad-version',
          artifacts: [artifactWire(version: 3, baseVersion: 2, bytes: bytes)],
        ),
        409,
        code: 'artifact_version_conflict',
      );
      // A v1 artifact cannot be registered when a v1 already exists.
      await expectFailure(
        writebackBody(
          turnKey: 'turn-duplicate-v1',
          artifacts: [artifactWire(bytes: bytes)],
        ),
        409,
        code: 'artifact_version_conflict',
      );

      // A mid-write failure after the question/answer were appended (injected on
      // the file-message insert) rolls back every row of the turn and discards
      // the staged blob.
      addTearDown(() async {
        await db.execute('DROP TRIGGER IF EXISTS g4b_fail_file');
      });
      await db.execute('''
CREATE TRIGGER g4b_fail_file BEFORE INSERT ON messages
WHEN NEW.kind = 'file'
BEGIN SELECT RAISE(ABORT, 'injected'); END;
''');
      final midWrite = await postTurn(
        writebackBody(
          turnKey: 'turn-mid-failure',
          artifacts: [
            artifactWire(artifactId: 'trigger-artifact', bytes: bytes),
          ],
          questionSourceId: 'q-mid',
          answerSourceId: 'a-mid',
        ),
      );
      expect(midWrite.code, 500, reason: '${midWrite.json}');
      await db.execute('DROP TRIGGER IF EXISTS g4b_fail_file');
      expect(await counts(), before);
      expect(mediaFileCount(ai.value), filesBefore);
    },
  );

  test(
    'owner attachment bytes are copied into an AI-owned delivered artifact',
    () async {
      final bytes = utf8.encode(_rtfV1);
      final sourceId = await uploadOwnerAttachment(
        bytes: bytes,
        mime: 'application/rtf',
        kind: 'file',
        uploader: owner.value,
      );
      final sourceSha = sha256.convert(bytes).toString();

      final response = await postTurn(
        writebackBody(
          turnKey: 'turn-copy',
          artifacts: [
            artifactWire(
              attachmentId: sourceId,
              sha256Hex: sourceSha,
              declaredSize: bytes.length,
            ),
          ],
          questionSourceId: 'q-copy',
          answerSourceId: 'a-copy',
        ),
      );
      expect(response.code, 200, reason: '${response.json}');
      final artifact = receiptOf(response.json, 'artifact');
      final deliveredId = artifact['attachmentId']! as String;
      expect(deliveredId, isNot(sourceId));
      expect(artifact['artifactId'], 'weekly-report');
      expect(artifact['artifactVersion'], 1);
      expect(artifact['sha256'], sourceSha);
      expect(artifact['size'], bytes.length);
      expect(artifact['artifactState'], 'available');

      final sourceRow = (await db.query(
        'SELECT * FROM attachments WHERE id = ?',
        [sourceId],
      )).single;
      expect(sourceRow['owner_account_id'], owner.value);
      final deliveredRow = (await db.query(
        'SELECT * FROM attachments WHERE id = ?',
        [deliveredId],
      )).single;
      expect(deliveredRow['owner_account_id'], ai.value);
      expect(deliveredRow['conversation_id'], conversation);
      expect(deliveredRow['kind'], 'file');
      expect(deliveredRow['sha256'], sourceSha);
      final deliveredFile = File(
        '${data.path}/media/${deliveredRow['rel_path']}',
      );
      expect(deliveredFile.existsSync(), isTrue);
      expect(deliveredFile.readAsBytesSync(), bytes);

      final fileRow = await messageRow(artifact['messageId']! as String);
      expect(decodeBody(fileRow)['attachmentId'], deliveredId);
      final version = (await db.query(
        'SELECT * FROM agent_artifact_versions',
      )).single;
      expect(version['attachment_id'], deliveredId);
      expect(version['sha256'], sourceSha);

      // Declared digest must still match the source row/bytes.
      final badDigest = await postTurn(
        writebackBody(
          turnKey: 'turn-copy-bad',
          artifacts: [
            artifactWire(
              attachmentId: sourceId,
              sha256Hex: 'f' * 64,
              declaredSize: bytes.length,
            ),
          ],
        ),
      );
      expect(badDigest.code, 400, reason: '${badDigest.json}');

      // Another account's attachment cannot be copied, even in the same chat.
      final foreignId = await uploadOwnerAttachment(
        bytes: bytes,
        mime: 'application/rtf',
        kind: 'file',
        uploader: other.value,
      );
      // An owner attachment bound to another conversation cannot be used.
      final elsewhereId = await uploadOwnerAttachment(
        bytes: bytes,
        mime: 'application/rtf',
        kind: 'file',
        uploader: owner.value,
        conversationId: 'conv-elsewhere',
      );
      final before = await counts();
      final filesBefore = mediaFileCount(ai.value);

      final foreign = await postTurn(
        writebackBody(
          turnKey: 'turn-foreign-source',
          artifacts: [artifactWire(attachmentId: foreignId)],
        ),
      );
      expect(foreign.code, 404, reason: '${foreign.json}');
      expect(await counts(), before);
      expect(mediaFileCount(ai.value), filesBefore);

      final elsewhere = await postTurn(
        writebackBody(
          turnKey: 'turn-elsewhere-source',
          artifacts: [artifactWire(attachmentId: elsewhereId)],
        ),
      );
      expect(elsewhere.code, 404, reason: '${elsewhere.json}');
      expect(await counts(), before);
      expect(mediaFileCount(ai.value), filesBefore);
    },
  );

  test(
    'auth, ownership, revoke, strict body and query validation fail closed',
    () async {
      final bytes = utf8.encode(_rtfV1);
      final committed = await commitTurn(
        turnKey: 'turn-1',
        artifacts: [artifactWire(bytes: bytes)],
        questionSourceId: 'q-1',
        answerSourceId: 'a-1',
      );
      final validBody = writebackBody(
        turnKey: 'turn-2',
        artifacts: [artifactWire(bytes: bytes)],
        questionSourceId: 'q-2',
        answerSourceId: 'a-2',
      );
      final answerOperation =
          receiptOf(committed, 'answer')['operationKey']! as String;
      final before = await counts();
      final filesBefore = mediaFileCount(ai.value);

      // Missing / invalid credentials.
      final missing = await postTurn(validBody, includeAuth: false);
      expect(missing.code, 401);
      final invalid = await postTurn(validBody, bearer: 'not-a-token');
      expect(invalid.code, 401);
      final missingGet = await getTurnReceipts(
        query: {'turnKey': 'turn-1'},
        includeAuth: false,
      );
      expect(missingGet.code, 401);

      // Another human, another owner's AI, unknown/invalid AI profiles: 404/400.
      final otherPost = await postTurn(validBody, bearer: otherDevice.bearer);
      expect(otherPost.code, 404, reason: '${otherPost.json}');
      final otherGet = await getTurnReceipts(
        query: {'turnKey': 'turn-1'},
        bearer: otherDevice.bearer,
      );
      expect(otherGet.code, 404);
      final foreignAiPost = await postTurn(validBody, profile: _otherProfile);
      expect(foreignAiPost.code, 404, reason: '${foreignAiPost.json}');
      final unknownAiGet = await call(
        'GET',
        '$_base/not-owned-ai/owner-direct-turns',
        query: {'turnKey': 'turn-1'},
      );
      expect(unknownAiGet.code, 404);
      final invalidAi = await call(
        'GET',
        '$_base/bad%20ai/owner-direct-turns',
        query: {'turnKey': 'turn-1'},
      );
      expect(invalidAi.code, 400);

      // Wrong conversation for the active grant.
      final wrongConversation = await postTurn(
        writebackBody(
          turnKey: 'turn-wrong-conversation',
          conversationId: 'conv-other',
          artifacts: [artifactWire(bytes: bytes)],
        ),
      );
      expect(wrongConversation.code, 404, reason: '${wrongConversation.json}');

      // Unknown operation keys are 404.
      final unknownOperation = await getOperation('wb_${'f' * 64}');
      expect(unknownOperation.code, 404);
      final arbitraryOperation = await getOperation('not-a-known-key');
      expect(arbitraryOperation.code, 404);

      // Query validation for the collection read.
      for (final query in <Map<String, String>>[
        <String, String>{},
        {'turnKey': ''},
        {'turnKey': 'bad key!'},
        {'turnKey': 'turn-1', 'extra': '1'},
      ]) {
        final response = await getTurnReceipts(query: query);
        expect(response.code, 400, reason: 'query $query -> ${response.json}');
      }
      final collectionWithBody = await getTurnReceipts(
        query: {'turnKey': 'turn-1'},
        body: {'turnKey': 'turn-1'},
      );
      expect(collectionWithBody.code, 400);
      final operationWithQuery = await getOperation(
        answerOperation,
        query: {'x': '1'},
      );
      expect(operationWithQuery.code, 400);
      final operationWithBody = await getOperation(
        answerOperation,
        body: {'x': 1},
      );
      expect(operationWithBody.code, 400);
      final postWithQuery = await call(
        'POST',
        _turnsPath,
        query: {'x': '1'},
        body: validBody,
      );
      expect(postWithQuery.code, 400);

      // Strict body validation: wrong types, unknown top-level keys, missing
      // fields, invalid generations, bad byte sources and bad artifact versions.
      final malformed = <Object?>[
        <String, Object?>{},
        <Object?>[1, 2],
        <String, Object?>{...validBody, 'extra': true},
        <String, Object?>{...validBody, 'sessionGeneration': '3'},
        <String, Object?>{...validBody, 'sessionGeneration': 0},
        <String, Object?>{...validBody, 'sessionId': 'bad id'},
        <String, Object?>{
          'conversationId': conversation,
          'sessionId': 'dsh-1',
          'sessionGeneration': 3,
          'authGeneration': 2,
        },
        writebackBody(
          turnKey: 'turn-bad-base',
          artifacts: [artifactWire(bytes: bytes, baseVersion: 1)],
        ),
        writebackBody(
          turnKey: 'turn-bad-sha-format',
          artifacts: [artifactWire(bytes: bytes, sha256Hex: 'not-hex')],
        ),
        writebackBody(
          turnKey: 'turn-no-artifact-source',
          artifacts: [artifactWire()],
        ),
        writebackBody(
          turnKey: 'turn-both-artifact-sources',
          artifacts: [artifactWire(bytes: bytes, attachmentId: 'att-x')],
        ),
      ];
      for (final body in malformed) {
        final response = await call('POST', _turnsPath, body: body);
        expect(response.code, 400, reason: 'body $body -> ${response.json}');
      }
      expect(await counts(), before);
      expect(mediaFileCount(ai.value), filesBefore);

      // Revocation through the real consent route: every read/write is 404.
      final revoked = await call(
        'DELETE',
        _consentPath,
        body: {'expectedRevision': 1},
      );
      expect(revoked.code, 200, reason: '${revoked.json}');
      final afterRevokePost = await postTurn(validBody);
      expect(afterRevokePost.code, 404, reason: '${afterRevokePost.json}');
      final afterRevokeRead = await getTurnReceipts(
        query: {'turnKey': 'turn-1'},
      );
      expect(afterRevokeRead.code, 404);
      final afterRevokeOperation = await getOperation(answerOperation);
      expect(afterRevokeOperation.code, 404);
      expect(await counts(), before);
      expect(mediaFileCount(ai.value), filesBefore);
    },
  );

  test(
    'concurrent duplicate POSTs commit one set of rows and receipts',
    () async {
      final bytes = utf8.encode(_rtfV1);
      final body = writebackBody(
        turnKey: 'turn-race',
        artifacts: [artifactWire(bytes: bytes)],
        questionSourceId: 'q-race',
        answerSourceId: 'a-race',
      );
      final results = await Future.wait([postTurn(body), postTurn(body)]);
      for (final result in results) {
        expect(result.code, 200, reason: '${result.json}');
      }
      final duplicates = [
        for (final result in results) result.json!['duplicate'] as bool,
      ];
      expect(duplicates.where((value) => value).length, 1);
      expect(duplicates.where((value) => !value).length, 1);

      final firstReceipts = asMapList(results[0].json!['receipts']);
      final secondReceipts = asMapList(results[1].json!['receipts']);
      expect(firstReceipts, hasLength(3));
      expect(secondReceipts, hasLength(3));
      for (final part in ['question', 'answer', 'artifact']) {
        expect(
          receiptOf(results[0].json, part)['messageId'],
          receiptOf(results[1].json, part)['messageId'],
        );
      }

      final after = await counts();
      expect(after['messages'], 3);
      expect(after['receipts'], 3);
      expect(after['versions'], 1);
      expect(after['attachments'], 1);
      expect(after['attempts'], 1);
      // 3 agent messages × (index + push independent destinations).
      expect(after['dispatch'], 6);
      expect(mediaFileCount(ai.value), 1);
    },
  );

  test(
    'history re-read includes the write-back turn and preserves existing Q&A',
    () async {
      // Establish an ordinary owner↔AI private-chat pair through the G3b
      // route (the same canonical tables the real observer writes).
      await pushPlain('exchange_1', '普通私聊提问', '普通私聊回答');
      final beforeHistory = await history();
      expect(beforeHistory.code, 200, reason: '${beforeHistory.json}');
      final beforeTurns = asMapList(beforeHistory.json!['turns']);
      expect(beforeTurns, hasLength(1));
      final plain = beforeTurns.single;
      final plainUserId = plain['userMessageId']! as String;
      final plainReplyId = plain['assistantMessageId']! as String;
      final plainAttempt = (await db.query(
        'SELECT * FROM owner_reply_attempts WHERE source_message_id = ?',
        [plainUserId],
      )).single;
      final ordinarySources =
          (await db.query(
                'SELECT COUNT(*) AS n FROM owner_ai_direct_sources',
              )).single['n']!
              as int;
      expect(ordinarySources, greaterThanOrEqualTo(1));

      final bytes = utf8.encode(_rtfV2);
      final committed = await commitTurn(
        turnKey: 'turn-after-history',
        artifacts: [artifactWire(bytes: bytes)],
        questionSourceId: 'q-after',
        answerSourceId: 'a-after',
      );
      final artifactReceipt = receiptOf(committed, 'artifact');

      final afterHistory = await history();
      expect(afterHistory.code, 200, reason: '${afterHistory.json}');
      final turns = asMapList(afterHistory.json!['turns']);
      expect(turns, hasLength(2));
      final plainAfter = turns.singleWhere(
        (turn) => turn['userMessageId'] == plainUserId,
      );
      expect(plainAfter['assistantMessageId'], plainReplyId);
      expect(plainAfter['userText'], '普通私聊提问');
      expect(plainAfter['assistantText'], '普通私聊回答');
      expect(plainAfter['requestId'], plain['requestId']);
      expect(asMapList(plainAfter['artifacts']), isEmpty);

      final writebackTurn = turns.singleWhere(
        (turn) =>
            turn['userMessageId'] ==
            receiptOf(committed, 'question')['messageId'],
      );
      expect(
        writebackTurn['assistantMessageId'],
        receiptOf(committed, 'answer')['messageId'],
      );
      final artifacts = asMapList(writebackTurn['artifacts']);
      expect(artifacts, hasLength(1));
      expect(artifacts.single['artifactId'], 'weekly-report');
      expect(artifacts.single['version'], 1);
      expect(artifacts.single['messageId'], artifactReceipt['messageId']);
      expect(artifacts.single['attachmentId'], artifactReceipt['attachmentId']);
      expect(artifacts.single['state'], 'available');

      // The ordinary pair is untouched: same completed attempt and no new
      // owner_ai_direct_sources row from write-back.
      final plainAttemptAfter = (await db.query(
        'SELECT * FROM owner_reply_attempts WHERE source_message_id = ?',
        [plainUserId],
      )).single;
      expect(plainAttemptAfter['reply_id'], plainAttempt['reply_id']);
      expect(plainAttemptAfter['request_id'], plainAttempt['request_id']);
      expect(plainAttemptAfter['status'], 'completed');
      expect(
        (await db.query(
          'SELECT COUNT(*) AS n FROM owner_ai_direct_sources',
        )).single['n'],
        ordinarySources,
      );
    },
  );
}
