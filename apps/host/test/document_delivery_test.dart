/// R3/D2 send-to-conversation approval + delivery.
///
/// Real host + real SQLite + real HTTP (`buildHost` + `serve`), with documents
/// published through the same PR1 pipeline the host write tool calls.
///
/// Acceptance thread: create v1 → continue v2 → request + approve send v2 →
/// deliver → replay/ACK-lost → reopen: two owner originals, ONE owner card
/// (v2), exactly ONE approved AI file message (v2 only, no v1 backfill), zero
/// new rows on replay. Also covers target/version/digest/auth-revision binding,
/// expiry/deny/unapproved rejection, later-shares-strictly-newer and a
/// >512 KiB streaming delivery readable through A1/A2.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_document_pipeline/jingyu_document_pipeline.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/composition/document_admission.dart';
import 'package:jingyu_host/src/documents/document_persistence.dart';
import 'package:jingyu_host/src/documents/document_temp_area.dart';
import 'package:jingyu_host/src/messages/attachments.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_tool_adapter/jingyu_tool_adapter.dart';
import 'package:test/test.dart';

const _profile = 'd2-delivery-profile';
const _base = '/api/v1/ai-profiles';
const _secret = 'g4b-test-password-2026';
const _consentPath = '$_base/$_profile/direct-conversation';
const _group = 'shared-group';
const _humanGroup = 'human-only-group';

Map<String, Object?> _markdownIr(String text) => {
  'schemaVersion': 1,
  'kind': 'markdown',
  'text': text,
};

void main() {
  late Directory data;
  late Host host;
  late FakeClock clock;
  late Database db;
  late ColumnCipher cipher;
  late AccountId owner, other, friend, ai;
  late ({String bearer, String deviceId, String refresh}) ownerDevice;
  late ({String bearer, String deviceId, String refresh}) otherDevice;
  late HttpClient http;
  late HttpServer server;
  late HostDocumentPersistence persistence;
  late DocumentPipeline pipeline;
  late String conversation;

  Future<({int code, Object? json, Map<String, String> headers, List<int> bytes})>
  call(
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
    final buffer = BytesBuilder(copy: false);
    await for (final chunk in response) {
      buffer.add(chunk);
    }
    final bytes = buffer.toBytes();
    final text = utf8.decode(bytes, allowMalformed: true);
    Map<String, String> headers = {};
    response.headers.forEach((name, values) {
      headers[name.toLowerCase()] = values.join(',');
    });
    final mime = response.headers.contentType?.mimeType ?? '';
    final isJson = mime == 'application/json' || mime.endsWith('+json');
    return (
      code: response.statusCode,
      json: isJson && text.isNotEmpty ? jsonDecode(text) : null,
      headers: headers,
      bytes: bytes,
    );
  }

  ToolHandlerRequest requestFor(String callId, Map<String, Object?> arguments) =>
      ToolHandlerRequest(
        invocation: ToolInvocation(
          ownerId: owner.value,
          aiProfileId: _profile,
          runId: 'delivery-run',
          generation: 1,
          callId: callId,
          toolName: createDocumentTool,
          arguments: arguments,
        ),
        definition: jingyuToolDefinition(createDocumentTool)!,
        claimToken: callId,
        argumentsDigest: jingyuToolArgumentsDigest(arguments),
      );

  Future<Map<String, Object?>> publish(
    String callId,
    Map<String, Object?> arguments,
  ) async {
    final result = await pipeline.execute(requestFor(callId, arguments));
    expect(result.succeeded, isTrue, reason: '${result.errorCode}');
    return result.output!;
  }

  Future<int> count(String table) async =>
      (await db.query('SELECT COUNT(*) AS n FROM $table')).single['n']! as int;

  Future<int> messageCount(String conversationId) async =>
      (await db.query(
            'SELECT COUNT(*) AS n FROM messages WHERE conversation_id = ?',
            [conversationId],
          )).single['n']!
          as int;

  String docPath(String artifactId) =>
      '$_base/$_profile/documents/$artifactId';

  Future<({int code, Map<String, Object?>? json})> requestShare(
    String artifactId,
    int version,
    String target, {
    String? bearer,
    bool includeAuth = true,
  }) async {
    final response = await call(
      'POST',
      '${docPath(artifactId)}/share-approvals',
      body: {'version': version, 'targetConversationId': target},
      bearer: bearer,
      includeAuth: includeAuth,
    );
    return (
      code: response.code,
      json: response.json == null
          ? null
          : (response.json! as Map).cast<String, Object?>(),
    );
  }

  Future<({int code, Map<String, Object?>? json})> decideShare(
    String artifactId,
    String approvalId,
    String decision, {
    String? bearer,
    bool includeAuth = true,
  }) async {
    final response = await call(
      'POST',
      '${docPath(artifactId)}/share-approvals/$approvalId',
      body: {'decision': decision},
      bearer: bearer,
      includeAuth: includeAuth,
    );
    return (
      code: response.code,
      json: response.json == null
          ? null
          : (response.json! as Map).cast<String, Object?>(),
    );
  }

  Future<({int code, Map<String, Object?>? json})> deliver(
    String artifactId,
    String approvalId, {
    String? bearer,
    bool includeAuth = true,
  }) async {
    final response = await call(
      'POST',
      '${docPath(artifactId)}/deliveries',
      body: {'approvalId': approvalId},
      bearer: bearer,
      includeAuth: includeAuth,
    );
    return (
      code: response.code,
      json: response.json == null
          ? null
          : (response.json! as Map).cast<String, Object?>(),
    );
  }

  Future<Map<String, Object?>> approveOnce(
    String artifactId,
    int version,
    String target,
  ) async {
    final requested = await requestShare(artifactId, version, target);
    expect(requested.code, 200, reason: '${requested.json}');
    expect(requested.json!['status'], 'pending');
    final approvalId = requested.json!['approvalId']! as String;
    final decided = await decideShare(artifactId, approvalId, 'once');
    expect(decided.code, 200, reason: '${decided.json}');
    expect(decided.json!['status'], 'approved');
    return requested.json!;
  }

  setUpAll(() async {
    data = await Directory.systemTemp.createTemp('jingyu-d2-delivery-');
    clock = FakeClock(DateTime.utc(2026, 12, 20, 11));
    host = await buildHost(clock: clock, config: HostConfig(dataDir: data.path));
    db = host.registry.services.get<Database>();
    cipher = host.registry.services.get<ColumnCipher>();
    final attachments = AttachmentService(
      database: db,
      cipher: cipher,
      mediaDir: '${data.path}/media',
      clock: clock,
    );
    final references = ContentReferenceService(
      database: db,
      cipher: cipher,
      clock: clock,
    );
    persistence = HostDocumentPersistence(
      database: db,
      cipher: cipher,
      clock: clock,
      attachments: (
        initiateUpload: attachments.initiateUpload,
        uploadChunk: attachments.uploadChunk,
        completeUpload: attachments.completeUpload,
        abortUpload: attachments.abortUpload,
        deleteAttachment: attachments.deleteAttachment,
      ),
      references: references,
    );
    final policies = host.registry.services.get<AgentPolicyStore>();
    pipeline = DocumentPipeline(
      persistence: persistence,
      tempArea: HostDocumentTempArea(rootDir: '${data.path}/document-temp'),
      admission: HostDocumentAdmission(database: db, policies: policies),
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
    friend = (await adminSession.accounts.createHuman(
      displayName: 'fixture friend',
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
    // A group where the AI is a member (valid share target) and one where the
    // AI is not (uniform 404).
    for (final (group, members) in [
      (_group, [owner.value, ai.value]),
      (_humanGroup, [owner.value, friend.value]),
    ]) {
      await db.execute(
        'INSERT INTO social_conversations'
        '(id, owner_account_id, name, history_visibility, created_at) '
        "VALUES (?, ?, ?, 'all', 0)",
        [group, owner.value, group],
      );
      for (final member in members) {
        await db.execute(
          'INSERT INTO social_members'
          '(conversation_id, account_id, joined_at, first_visible_seq) '
          'VALUES (?, ?, 0, 1)',
          [group, member],
        );
      }
    }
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
    final armed = await policies.write(
      ownerId: owner.value,
      ai: AiId.parse(_profile),
      expectedRevision: 0,
      policy: AgentPolicy.defaults().copyWith(
        enabled: true,
        scenarios: const {AgentScenario.privateChat: true},
        capabilities: const {AgentCapability.appWriteDocuments: true},
      ),
    );
    expect(armed.isOk, isTrue, reason: '${armed.failureOrNull}');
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

  tearDown(() async {
    await db.execute('DELETE FROM agent_artifact_versions');
    await db.execute('DELETE FROM agent_writeback_receipts');
    await db.execute('DELETE FROM document_delivery_approvals');
    await db.execute('DELETE FROM document_artifact_versions');
    await db.execute('DELETE FROM owner_document_cards');
    await db.execute('DELETE FROM document_receipts');
    await db.execute('DELETE FROM document_staged_blobs');
    await db.execute('DELETE FROM content_refs');
    await db.execute('DELETE FROM owner_files');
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
    clock.set(DateTime.utc(2026, 12, 20, 11));
  });

  test(
    'acceptance: v1 → v2 → approve + send v2 → replay/reopen: 2 originals, 1 card, 1 file message',
    () async {
      final v1 = await publish('accept-v1', {
        'format': 'markdown',
        'name': '周报.md',
        'ir': _markdownIr('# 周报\n\n第一版\n'),
      });
      final v2 = await publish('accept-v2', {
        'format': 'markdown',
        'name': '周报.md',
        'ir': _markdownIr('# 周报\n\n第二版\n'),
        'baseArtifactId': v1['artifactId'],
        'baseVersion': 1,
      });
      final artifactId = v2['artifactId']! as String;
      // Independent creation writes NOTHING to any conversation (default zero
      // write-back) and creates exactly one owner card (v2).
      expect(await count('messages'), 0);
      expect(await count('agent_artifact_versions'), 0);
      expect(await count('agent_writeback_receipts'), 0);
      final cards = await persistence.listOwnerCards(
        ownerId: owner.value,
        aiProfileId: _profile,
      );
      expect(cards, hasLength(1));
      expect(cards.single.version, 2);
      expect(await count('document_artifact_versions'), 2);

      // 1) request approval for v2 → pending, bound to target/version/digest,
      // 2-minute TTL; nothing is sent yet.
      final requested = await requestShare(artifactId, 2, conversation);
      expect(requested.code, 200, reason: '${requested.json}');
      final approval = requested.json!;
      expect(approval['status'], 'pending');
      expect(approval['artifactId'], artifactId);
      expect(approval['version'], 2);
      expect(approval['sha256'], v2['digest']);
      expect(approval['size'], v2['bytes']);
      expect(approval['targetConversationId'], conversation);
      expect(
        (approval['expiresAtMs']! as int) - (approval['createdAtMs']! as int),
        120000,
      );
      final preview = (approval['preview']! as Map).cast<String, Object?>();
      expect(preview['target'], 'private_share');
      expect(preview['targetId'], conversation);
      expect(
        (preview['artifactSummaries']! as List).single as String,
        allOf(contains('周报.md'), contains('$artifactId v2'), contains('B')),
      );
      final approvalId = approval['approvalId']! as String;
      expect(await count('messages'), 0);
      expect(await count('agent_artifact_versions'), 0);
      expect(await count('agent_writeback_receipts'), 0);

      // 2) an unapproved delivery is refused and sends nothing.
      final early = await deliver(artifactId, approvalId);
      expect(early.code, 409);
      expect(early.json!['error'], 'conflict');
      expect(early.json!['code'], 'approval_required');
      expect(await count('messages'), 0);

      // 3) owner approves `once`; still nothing is sent until deliver.
      final decided = await decideShare(artifactId, approvalId, 'once');
      expect(decided.code, 200, reason: '${decided.json}');
      expect(decided.json!['status'], 'approved');
      expect(await count('messages'), 0);

      // 4) deliver: ONE AI kind=file message carrying v2 only.
      final sent = await deliver(artifactId, approvalId);
      expect(sent.code, 200, reason: '${sent.json}');
      expect(sent.json!['duplicate'], false);
      final receipt = (sent.json!['receipt']! as Map).cast<String, Object?>();
      expect(receipt['artifactId'], artifactId);
      expect(receipt['artifactVersion'], 2);
      expect(receipt['conversationId'], conversation);
      expect(receipt['sha256'], v2['digest']);
      expect(receipt['size'], v2['bytes']);
      expect(receipt['artifactState'], 'available');
      final messageId = receipt['messageId']! as String;
      final attachmentId = receipt['attachmentId']! as String;

      expect(await messageCount(conversation), 1);
      final message = (await db.query(
        'SELECT * FROM messages WHERE message_id = ?',
        [messageId],
      )).single;
      expect(message['sender_id'], ai.value);
      expect(message['kind'], 'file');
      final body =
          jsonDecode(
                cipher.decrypt(
                  message['body']! as String,
                  aad: 'messages:body:$messageId',
                ).value,
              )
              as Map<String, dynamic>;
      expect(body['artifactId'], artifactId);
      expect(body['version'], 2);
      expect(body['baseVersion'], 1);
      expect(body['sha256'], v2['digest']);
      expect(body['attachmentId'], attachmentId);

      final delivered = (await db.query(
        'SELECT * FROM attachments WHERE id = ?',
        [attachmentId],
      )).single;
      expect(delivered['owner_account_id'], ai.value);
      expect(delivered['conversation_id'], conversation);
      expect(delivered['kind'], 'file');
      expect(delivered['size'], v2['bytes']);
      expect(delivered['sha256'], v2['digest']);
      final copy = await File(
        '${data.path}/media/${delivered['rel_path']}',
      ).readAsBytes();
      expect(sha256.convert(copy).toString(), v2['digest']);

      // 5) G4b conventions: conversation has v2 ONLY (v1 was never backfilled),
      // and exactly one artifact receipt.
      final versionRows = await db.query(
        'SELECT * FROM agent_artifact_versions WHERE owner_id = ? AND ai_id = ? '
        'AND conversation_id = ? AND artifact_id = ? ORDER BY version',
        [owner.value, _profile, conversation, artifactId],
      );
      expect(versionRows.map((row) => row['version']), [2]);
      expect(versionRows.single['base_version'], 1);
      expect(versionRows.single['message_id'], messageId);
      expect(versionRows.single['attachment_id'], attachmentId);
      final receiptRows = await db.query(
        'SELECT * FROM agent_writeback_receipts WHERE owner_id = ? AND ai_id = ? '
        'AND conversation_id = ?',
        [owner.value, _profile, conversation],
      );
      expect(receiptRows, hasLength(1));
      expect(receiptRows.single['part'], 'artifact');
      expect(receiptRows.single['artifact_version'], 2);
      expect(receiptRows.single['message_id'], messageId);

      // 6) Two originals remain in the owner library, one card, both A2-readable;
      // the delivered message attachment is A1-readable for the owner.
      expect(await count('document_artifact_versions'), 2);
      expect(
        (await db.query(
          'SELECT * FROM owner_document_cards WHERE owner_id = ?',
          [owner.value],
        )),
        hasLength(1),
      );
      for (final (ref, marker) in [
        (v1['previewRef']! as String, '第一版'),
        (v2['previewRef']! as String, '第二版'),
      ]) {
        final meta = await call('GET', '/api/v1/content-refs/$ref');
        expect(meta.code, 200, reason: '${meta.json}');
        final chunk = await call(
          'GET',
          '/api/v1/content-refs/$ref/content',
          query: {
            'version': '1',
            'offset': '0',
            'length': '${(meta.json! as Map)['size']}',
          },
        );
        expect(chunk.code, 200);
        expect(utf8.decode(chunk.bytes), contains(marker));
      }
      final messageRef = ContentReferenceService.refIdFor(
        ContentRefKind.message,
        messageId,
        ContentReferenceService.messageAttachmentSlot,
      );
      final messageMeta = await call('GET', '/api/v1/content-refs/$messageRef');
      expect(messageMeta.code, 200, reason: '${messageMeta.json}');
      expect((messageMeta.json! as Map)['sha256'], v2['digest']);
      expect((messageMeta.json! as Map)['size'], v2['bytes']);

      // 7) Replay after a lost ACK: same receipt, duplicate=true, zero new rows.
      final replay = await deliver(artifactId, approvalId);
      expect(replay.code, 200, reason: '${replay.json}');
      expect(replay.json!['duplicate'], true);
      expect((replay.json!['receipt']! as Map)['messageId'], messageId);
      expect(await messageCount(conversation), 1);
      expect(await count('agent_artifact_versions'), 1);
      expect(await count('agent_writeback_receipts'), 1);
      expect(await count('attachments'), 3); // 2 originals + 1 AI copy
      // Re-requesting the same share returns the SAME approval (now used) with
      // the delivery receipt; no second approval/approvalId is minted.
      final again = await requestShare(artifactId, 2, conversation);
      expect(again.code, 200, reason: '${again.json}');
      expect(again.json!['approvalId'], approvalId);
      expect(again.json!['status'], 'used');
      expect(
        ((again.json!['delivery']! as Map)['messageId']),
        messageId,
      );
      expect(await count('document_delivery_approvals'), 1);
      expect(await count('messages'), 1);
      // Replaying the approved share adds zero model usage (no new charges)
      // and no new create_document receipts.
      expect(await count('agent_model_usage'), 0);
      expect(await count('document_receipts'), 2);
      // v1 never produced a message anywhere.
      expect(
        (await db.query("SELECT * FROM messages WHERE kind = 'file'")),
        hasLength(1),
      );
      // Re-open (fresh persistence + fresh A1 reference read) still sees ONE
      // owner card (v2) and both originals.
      final reopened = HostDocumentPersistence(
        database: db,
        cipher: cipher,
        clock: clock,
        attachments: (
          initiateUpload: (({
            required String ownerAccountId,
            required String mime,
            required int size,
            required String kind,
            String? conversationId,
          }) async => err(FailureCode.internal, 'n/a')),
          uploadChunk: (({
            required String ownerAccountId,
            required String uploadId,
            required int index,
            required List<int> bytes,
          }) async => err(FailureCode.internal, 'n/a')),
          completeUpload: (({
            required String ownerAccountId,
            required String uploadId,
            String? expectedSha256,
          }) async => err(FailureCode.internal, 'n/a')),
          abortUpload: (({
            required String ownerAccountId,
            required String uploadId,
          }) async => err(FailureCode.internal, 'n/a')),
          deleteAttachment: (({
            required String ownerAccountId,
            required String attachmentId,
          }) async => err(FailureCode.internal, 'n/a')),
        ),
        references: ContentReferenceService(
          database: db,
          cipher: cipher,
          clock: clock,
        ),
      );
      final reopenedCards = await reopened.listOwnerCards(
        ownerId: owner.value,
        aiProfileId: _profile,
      );
      expect(reopenedCards, hasLength(1));
      expect(reopenedCards.single.version, 2);
      expect(
        (await reopened.listVersions(
          ownerId: owner.value,
          aiProfileId: _profile,
          artifactId: artifactId,
        )).map((version) => version.version),
        [1, 2],
      );
    },
  );

  test('approval binds target/version/digest/auth revision and rejects every stale use', () async {
    final v1 = await publish('bind-v1', {
      'format': 'markdown',
      'name': 'bind.md',
      'ir': _markdownIr('绑定第一版\n'),
    });
    await publish('bind-v2', {
      'format': 'markdown',
      'name': 'bind.md',
      'ir': _markdownIr('绑定第二版\n'),
      'baseArtifactId': v1['artifactId'],
      'baseVersion': 1,
    });
    final artifactId = v1['artifactId']! as String;
    // A v1 approval never authorizes v2 (the approval row fixes the version and
    // the digest; the delivery path only carries artifactId+approvalId).
    final approvalV1 = await approveOnce(artifactId, 1, conversation);
    final approvalIdV1 = approvalV1['approvalId']! as String;
    final deliveryV1 = await deliver(artifactId, approvalIdV1);
    expect(deliveryV1.code, 200, reason: '${deliveryV1.json}');
    expect(
      (deliveryV1.json!['receipt']! as Map)['artifactVersion'],
      1,
    );
    expect(
      (deliveryV1.json!['receipt']! as Map)['sha256'],
      v1['digest'],
    );

    // A denied decision can never send.
    final denied = await requestShare(artifactId, 2, conversation);
    final deniedId = denied.json!['approvalId']! as String;
    final deniedDecision = await decideShare(artifactId, deniedId, 'deny');
    expect(deniedDecision.json!['status'], 'denied');
    final deniedDelivery = await deliver(artifactId, deniedId);
    expect(deniedDelivery.code, 409);
    expect(deniedDelivery.json!['code'], 'approval_denied');

    // Expiry: 2-minute TTL, then no decision and no delivery. The binding is a
    // different target than the denied one above (a decision is final for its
    // own target+version+digest+auth-revision binding).
    final expired = await requestShare(artifactId, 2, _group);
    final expiredId = expired.json!['approvalId']! as String;
    clock.advance(const Duration(minutes: 3));
    final lateDecision = await decideShare(artifactId, expiredId, 'once');
    expect(lateDecision.code, 409);
    expect(lateDecision.json!['code'], 'approval_expired');
    final lateDelivery = await deliver(artifactId, expiredId);
    expect(lateDelivery.code, 409);
    expect(lateDelivery.json!['code'], 'approval_expired');
    expect(await messageCount(conversation), 1); // still only v1
    expect(await messageCount(_group), 0);

    // Re-requesting the same binding renews the expired pending approval.
    final renewed = await requestShare(artifactId, 2, _group);
    expect(renewed.code, 200, reason: '${renewed.json}');
    expect(renewed.json!['approvalId'], expiredId);
    expect(renewed.json!['status'], 'pending');
    final approved = await decideShare(artifactId, expiredId, 'once');
    expect(approved.json!['status'], 'approved');
    // Auth revision change (grant rebind/revoke) invalidates the approval:
    // the preview key binds the live grant revision.
    await db.execute(
      'UPDATE owner_ai_direct_grants SET revision = revision + 1 '
      'WHERE owner_account_id = ? AND ai_profile_id = ?',
      [owner.value, _profile],
    );
    final staleDelivery = await deliver(artifactId, expiredId);
    expect(staleDelivery.code, 409);
    expect(staleDelivery.json!['code'], 'stale');
    expect(await messageCount(conversation), 1);
    expect(await messageCount(_group), 0);
    expect(await count('agent_artifact_versions'), 1);
    // A new approval under the new revision works and delivers v2.
    final afterRebind = await approveOnce(artifactId, 2, _group);
    final sent = await deliver(
      artifactId,
      afterRebind['approvalId']! as String,
    );
    expect(sent.code, 200, reason: '${sent.json}');
    expect(
      (sent.json!['receipt']! as Map)['artifactVersion'],
      2,
    );
    expect(await messageCount(conversation), 1);
    expect(await messageCount(_group), 1);

    // Non-targets, another owner, another AI and unauthenticated callers fail
    // without leaking existence or sending anything.
    expect((await requestShare(artifactId, 2, _humanGroup)).code, 404);
    expect((await requestShare(artifactId, 2, 'no-such-conversation')).code, 404);
    final foreignShare = await requestShare(
      artifactId,
      2,
      conversation,
      bearer: otherDevice.bearer,
    );
    expect(foreignShare.code, 404);
    final foreignDeliver = await deliver(
      artifactId,
      afterRebind['approvalId']! as String,
      bearer: otherDevice.bearer,
    );
    expect(foreignDeliver.code, 404);
    final unauth = await requestShare(
      artifactId,
      2,
      conversation,
      includeAuth: false,
    );
    expect(unauth.code, 401);
    expect(await messageCount(conversation), 1);
    expect(await messageCount(_group), 1);
  });

  test('later shares must be strictly newer; older versions are never backfilled', () async {
    final v1 = await publish('order-v1', {
      'format': 'markdown',
      'name': 'order.md',
      'ir': _markdownIr('第一版\n'),
    });
    final v2 = await publish('order-v2', {
      'format': 'markdown',
      'name': 'order.md',
      'ir': _markdownIr('第二版\n'),
      'baseArtifactId': v1['artifactId'],
      'baseVersion': 1,
    });
    final v3 = await publish('order-v3', {
      'format': 'markdown',
      'name': 'order.md',
      'ir': _markdownIr('第三版\n'),
      'baseArtifactId': v1['artifactId'],
      'baseVersion': 2,
    });
    final artifactId = v1['artifactId']! as String;
    // First share is v2 (v1 stays private).
    final first = await approveOnce(artifactId, 2, _group);
    final firstSent = await deliver(artifactId, first['approvalId']! as String);
    expect(firstSent.code, 200, reason: '${firstSent.json}');
    expect(
      (firstSent.json!['receipt']! as Map)['sha256'],
      v2['digest'],
    );
    // Next share is v3: strictly newer, allowed.
    final second = await approveOnce(artifactId, 3, _group);
    final secondSent = await deliver(artifactId, second['approvalId']! as String);
    expect(secondSent.code, 200, reason: '${secondSent.json}');
    expect(
      (secondSent.json!['receipt']! as Map)['sha256'],
      v3['digest'],
    );
    expect(
      (secondSent.json!['receipt']! as Map)['artifactVersion'],
      3,
    );
    expect(
      (secondSent.json!['receipt']! as Map)['conversationId'],
      _group,
    );
    // v1 was never delivered; an explicitly approved v1 is now stale relative
    // to the conversation's current v3 and is rejected (no backfill).
    final late = await approveOnce(artifactId, 1, _group);
    final lateSent = await deliver(artifactId, late['approvalId']! as String);
    expect(lateSent.code, 409);
    expect(lateSent.json!['code'], 'artifact_version_conflict');
    // Replaying the delivered v2 is still an idempotent duplicate, not a
    // second message.
    final replayV2 = await deliver(artifactId, first['approvalId']! as String);
    expect(replayV2.code, 200);
    expect(replayV2.json!['duplicate'], true);
    final rows = await db.query(
      'SELECT version FROM agent_artifact_versions WHERE owner_id = ? AND '
      'ai_id = ? AND conversation_id = ? AND artifact_id = ? ORDER BY version',
      [owner.value, _profile, _group, artifactId],
    );
    expect(rows.map((row) => row['version']), [2, 3]);
    expect(await messageCount(_group), 2);
    expect(await count('agent_writeback_receipts'), 2);
  });

  test('>512 KiB document is streamed (not truncated) and readable via A1/A2', () async {
    final longText = List.filled(1000, '内容').join();
    final paragraphs = <Map<String, Object?>>[
      for (var i = 0; i < 120; i++)
        {'type': 'paragraph', 'text': '第$i段 $longText'},
    ];
    final big = await publish('big-html', {
      'format': 'html',
      'name': 'big.html',
      'ir': {
        'schemaVersion': 1,
        'kind': 'html',
        'title': '大文档',
        'blocks': paragraphs,
      },
    });
    final size = big['bytes']! as int;
    expect(size, greaterThan(512 * 1024));
    expect(size, lessThanOrEqualTo(16 * 1024 * 1024));
    final artifactId = big['artifactId']! as String;
    final approval = await approveOnce(artifactId, 1, conversation);
    final sent = await deliver(artifactId, approval['approvalId']! as String);
    expect(sent.code, 200, reason: '${sent.json}');
    final receipt = (sent.json!['receipt']! as Map).cast<String, Object?>();
    expect(receipt['size'], size);
    expect(receipt['sha256'], big['digest']);
    expect(receipt['artifactState'], 'available');
    final messageId = receipt['messageId']! as String;
    final attachmentId = receipt['attachmentId']! as String;
    final attachment = (await db.query(
      'SELECT * FROM attachments WHERE id = ?',
      [attachmentId],
    )).single;
    expect(attachment['size'], size);
    expect(attachment['sha256'], big['digest']);
    final copy = await File(
      '${data.path}/media/${attachment['rel_path']}',
    ).readAsBytes();
    expect(copy.length, size);
    expect(sha256.convert(copy).toString(), big['digest']);

    // The delivered AI-owned attachment is A1-visible through its message ref
    // and downloads in >1 A2 chunks (512 KiB each).
    final refId = ContentReferenceService.refIdFor(
      ContentRefKind.message,
      messageId,
      ContentReferenceService.messageAttachmentSlot,
    );
    final meta = await call('GET', '/api/v1/content-refs/$refId');
    expect(meta.code, 200, reason: '${meta.json}');
    final metaJson = (meta.json! as Map).cast<String, Object?>();
    expect(metaJson['size'], size);
    expect(metaJson['sha256'], big['digest']);
    expect(metaJson['chunkBytes'], 512 * 1024);
    final builder = BytesBuilder(copy: false);
    var offset = 0;
    var chunks = 0;
    while (offset < size) {
      final length = size - offset > 512 * 1024 ? 512 * 1024 : size - offset;
      final chunk = await call(
        'GET',
        '/api/v1/content-refs/$refId/content',
        query: {
          'version': '1',
          'offset': '$offset',
          'length': '$length',
        },
      );
      expect(chunk.code, 200);
      builder.add(chunk.bytes);
      offset += length;
      chunks++;
    }
    expect(chunks, greaterThan(1));
    expect(sha256.convert(builder.toBytes()).toString(), big['digest']);
  });

  test('an approved approval that times out unused can be re-requested, re-approved and delivered', () async {
    final artifact = await publish('expiry-approved-v1', {
      'format': 'markdown',
      'name': 'expiry-approved.md',
      'ir': _markdownIr('批准后超时\n'),
    });
    final artifactId = artifact['artifactId']! as String;
    final before = await messageCount(_group);
    final first = await requestShare(artifactId, 1, _group);
    expect(first.code, 200, reason: '${first.json}');
    final approvalId = first.json!['approvalId']! as String;
    final decided = await decideShare(artifactId, approvalId, 'once');
    expect(decided.json!['status'], 'approved');

    // The owner approved, but the 2-minute window passed before delivery.
    clock.advance(const Duration(minutes: 3));
    final late = await deliver(artifactId, approvalId);
    expect(late.code, 409);
    expect(late.json!['code'], 'approval_expired');
    expect(await messageCount(_group), before);

    // Re-requesting the same binding renews the unused expired approval and
    // clears the stale decision: the owner must approve again.
    final renewed = await requestShare(artifactId, 1, _group);
    expect(renewed.code, 200, reason: '${renewed.json}');
    expect(renewed.json!['approvalId'], approvalId);
    expect(renewed.json!['status'], 'pending');
    expect(renewed.json!['decision'], isNull);
    final early = await deliver(artifactId, approvalId);
    expect(early.code, 409);
    expect(early.json!['code'], 'approval_required');
    expect(await messageCount(_group), before);

    final reapproved = await decideShare(artifactId, approvalId, 'once');
    expect(reapproved.json!['status'], 'approved');
    final sent = await deliver(artifactId, approvalId);
    expect(sent.code, 200, reason: '${sent.json}');
    expect(sent.json!['duplicate'], false);
    expect(await messageCount(_group), before + 1);
    // Replaying the delivered approval stays a duplicate and never resends.
    final replay = await deliver(artifactId, approvalId);
    expect(replay.code, 200, reason: '${replay.json}');
    expect(replay.json!['duplicate'], true);
    expect(await messageCount(_group), before + 1);
  });

  test('G4b 512 KiB delivery paths remain unchanged while D2 streams up to 16 MiB', () async {
    final attachments = AttachmentService(
      database: db,
      cipher: cipher,
      mediaDir: '${data.path}/media',
      clock: clock,
    );
    final over = Uint8List(512 * 1024 + 1);
    final tooBig = await attachments.stageDeliveredBytes(
      ownerAccountId: ai.value,
      conversationId: conversation,
      mime: 'application/octet-stream',
      bytes: over,
    );
    expect(tooBig.isErr, isTrue);
    expect(tooBig.failureOrNull!.code, FailureCode.invalidArgument);
    // The library copy path refuses a source bound to a conversation.
    final bound = await attachments.initiateUpload(
      ownerAccountId: owner.value,
      mime: 'text/markdown',
      size: 4,
      kind: 'file',
      conversationId: conversation,
    );
    expect(bound.isOk, isTrue);
    final uploadId = bound.value['uploadId']! as String;
    await attachments.uploadChunk(
      ownerAccountId: owner.value,
      uploadId: uploadId,
      index: 0,
      bytes: utf8.encode('test'),
    );
    final completed = await attachments.completeUpload(
      ownerAccountId: owner.value,
      uploadId: uploadId,
    );
    expect(completed.isOk, isTrue);
    final boundId = completed.value['id']! as String;
    final refused = await attachments.stageDeliveredLibraryCopy(
      sourceOwnerAccountId: owner.value,
      sourceAttachmentId: boundId,
      targetOwnerAccountId: ai.value,
      conversationId: conversation,
    );
    expect(refused.isErr, isTrue);
    expect(refused.failureOrNull!.code, FailureCode.notFound);
    await db.execute('DELETE FROM attachments WHERE id = ?', [boundId]);
  });
}
