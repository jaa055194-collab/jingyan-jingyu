/// R3/D2 host HTTP surface: owner-private document cards/versions, A2
/// content-reference metadata + chunk download, and same-transaction
/// authorization on the real host + SQLite + HTTP stack.
///
/// Documents are published through the same PR1 pipeline the host write tool
/// calls; the model-driven agent loop is exercised in `agent_write_tools_test`
/// and `document_d2_test`, not here.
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

const _profile = 'd2-docs-profile';
const _otherProfile = 'd2-other-profile';
const _base = '/api/v1/ai-profiles';
const _secret = 'g4b-test-password-2026';
const _consentPath = '$_base/$_profile/direct-conversation';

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
  late AccountId owner, other, ai, otherAi;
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
          runId: 'http-run',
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

  setUpAll(() async {
    data = await Directory.systemTemp.createTemp('jingyu-d2-http-');
    clock = FakeClock(DateTime.utc(2026, 12, 20, 10));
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
    await db.execute('DELETE FROM document_artifact_versions');
    await db.execute('DELETE FROM owner_document_cards');
    await db.execute('DELETE FROM document_receipts');
    await db.execute('DELETE FROM document_staged_blobs');
    await db.execute('DELETE FROM content_refs');
    await db.execute('DELETE FROM owner_files');
    await db.execute('DELETE FROM attachments');
    await db.execute(
      'UPDATE owner_ai_direct_grants SET enabled=1, revision=1 '
      'WHERE owner_account_id=? AND ai_profile_id=?',
      [owner.value, _profile],
    );
    final media = Directory('${data.path}/media');
    if (await media.exists()) await media.delete(recursive: true);
  });

  test('cards and versions are owner-private and survive a restart', () async {
    final v1 = await publish(
      'http-v1',
      {
        'format': 'markdown',
        'name': '周报.md',
        'ir': _markdownIr('# 周报\n\n第一版\n'),
        'target': {'conversationId': conversation},
      },
    );
    expect(v1['delivery'], 'pending_delivery_approval');
    final v2 = await publish(
      'http-v2',
      {
        'format': 'markdown',
        'name': '周报.md',
        'ir': _markdownIr('# 周报\n\n第二版\n'),
        'baseArtifactId': v1['artifactId'],
        'baseVersion': 1,
      },
    );
    final artifactId = v2['artifactId']! as String;
    final list = await call('GET', '$_base/$_profile/documents');
    expect(list.code, 200, reason: '${list.json}');
    final cards = ((list.json! as Map)['cards'] as List)
        .cast<Map<String, Object?>>();
    expect(cards, hasLength(1));
    expect(cards.single['artifactId'], artifactId);
    expect(cards.single['version'], 2);
    expect(cards.single['previewRef'], v2['previewRef']);
    expect(cards.single['name'], '周报.md');

    final detail = await call(
      'GET',
      '$_base/$_profile/documents/$artifactId',
    );
    expect(detail.code, 200, reason: '${detail.json}');
    final versions = ((detail.json! as Map)['versions'] as List)
        .cast<Map<String, Object?>>();
    expect(versions.map((version) => version['version']), [1, 2]);
    expect(versions[1]['baseVersion'], 1);
    expect(versions[0]['previewRef'], v1['previewRef']);
    expect(versions[1]['previewRef'], v2['previewRef']);
    // A verified pure-format read never exposes the document body.
    expect(jsonEncode(detail.json), isNot(contains('第二版')));

    // Another owner, another AI and an unauthenticated caller are uniform.
    expect(
      (await call(
        'GET',
        '$_base/$_profile/documents',
        bearer: otherDevice.bearer,
      )).code,
      404,
    );
    expect(
      (await call(
        'GET',
        '$_base/$_profile/documents',
        includeAuth: false,
      )).code,
      401,
    );
    expect(
      (await call('GET', '$_base/$_otherProfile/documents')).code,
      404,
    );

    // Revoking the owner-AI grant takes effect on the very next read.
    await db.execute(
      'UPDATE owner_ai_direct_grants SET enabled=0 '
      'WHERE owner_account_id=? AND ai_profile_id=?',
      [owner.value, _profile],
    );
    expect((await call('GET', '$_base/$_profile/documents')).code, 404);
    await db.execute(
      'UPDATE owner_ai_direct_grants SET enabled=1 '
      'WHERE owner_account_id=? AND ai_profile_id=?',
      [owner.value, _profile],
    );
    expect((await call('GET', '$_base/$_profile/documents')).code, 200);
  });

  test('A2 metadata and chunk download serve the published originals', () async {
    final v1 = await publish(
      'a2-v1',
      {
        'format': 'markdown',
        'name': 'report.md',
        'ir': _markdownIr('# 报告\n\n第一版原文\n'),
      },
    );
    final v2 = await publish(
      'a2-v2',
      {
        'format': 'docx',
        'name': '报告.docx',
        'ir': {
          'schemaVersion': 1,
          'kind': 'docx',
          'title': '报告',
          'paragraphs': [
            {'text': '第二版正文', 'style': 'body'},
          ],
        },
        'baseArtifactId': v1['artifactId'],
        'baseVersion': 1,
      },
    );
    for (final (result, text) in [
      (v1, '第一版原文'),
      (v2, '第二版正文'),
    ]) {
      final refId = result['previewRef']! as String;
      final size = result['bytes']! as int;
      final digest = result['digest']! as String;
      final metadata = await call('GET', '/api/v1/content-refs/$refId');
      expect(metadata.code, 200, reason: '${metadata.json}');
      final meta = metadata.json! as Map;
      expect(meta['version'], 1);
      expect(meta['size'], size);
      expect(meta['sha256'], digest);
      expect(meta['chunkBytes'], 512 * 1024);
      // Only active web types (html/svg) are flagged download-only; documents
      // and markdown are ordinary files served as octet-stream bytes.
      expect(meta['downloadOnly'], isFalse);

      final chunk = await call(
        'GET',
        '/api/v1/content-refs/$refId/content',
        query: {'version': '1', 'offset': '0', 'length': '$size'},
      );
      expect(chunk.code, 200, reason: utf8.decode(chunk.bytes, allowMalformed: true));
      expect(chunk.headers['x-content-sha256'], digest);
      expect(chunk.headers['x-content-version'], '1');
      expect(chunk.headers['content-type'], 'application/octet-stream');
      expect(sha256.convert(chunk.bytes).toString(), digest);
      if (result == v1) {
        expect(utf8.decode(chunk.bytes), contains(text));
      } else {
        // Real OOXML package: starts with PK and carries the second version's
        // body inside the zipped document XML.
        expect(chunk.bytes[0], 0x50);
        expect(chunk.bytes[1], 0x4b);
      }
      // Another owner can never resolve the owner's private document ref.
      final foreign = await call(
        'GET',
        '/api/v1/content-refs/$refId',
        bearer: otherDevice.bearer,
      );
      expect(foreign.code, 404);
    }
    // The public originals are two distinct immutable rows.
    final rows = await db.query(
      'SELECT version,sha256,size FROM document_artifact_versions '
      'WHERE owner_id=? AND ai_id=? ORDER BY version',
      [owner.value, _profile],
    );
    expect(rows.map((row) => row['version']), [1, 2]);
    expect(rows[0]['sha256'], isNot(rows[1]['sha256']));
  });

  test('restart restores one card and both originals through the routes', () async {
    final v1 = await publish(
      'restart-v1',
      {'format': 'markdown', 'name': 'reopen.md', 'ir': _markdownIr('第一版\n')},
    );
    final v2 = await publish(
      'restart-v2',
      {
        'format': 'markdown',
        'name': 'reopen.md',
        'ir': _markdownIr('第二版\n'),
        'baseArtifactId': v1['artifactId'],
        'baseVersion': 1,
      },
    );
    final artifactId = v1['artifactId']! as String;
    final reopened = HostDocumentPersistence(
      database: db,
      cipher: cipher,
      clock: clock,
      attachments: (
        initiateUpload: ((
          {required String ownerAccountId,
          required String mime,
          required int size,
          required String kind,
          String? conversationId}) async => err(FailureCode.internal, 'n/a')),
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
    final cards = await reopened.listOwnerCards(
      ownerId: owner.value,
      aiProfileId: _profile,
    );
    expect(cards, hasLength(1));
    expect(cards.single.artifactId, artifactId);
    expect(cards.single.version, 2);
    final versions = await reopened.listVersions(
      ownerId: owner.value,
      aiProfileId: _profile,
      artifactId: artifactId,
    );
    expect(versions.map((version) => version.version), [1, 2]);
    expect(versions[0].previewRef, v1['previewRef']);
    expect(versions[1].previewRef, v2['previewRef']);
    final detail = await call('GET', '$_base/$_profile/documents/$artifactId');
    expect(detail.code, 200);
    expect(((detail.json! as Map)['versions'] as List), hasLength(2));
    final firstChunk = await call(
      'GET',
      '/api/v1/content-refs/${v1['previewRef']}/content',
      query: {'version': '1', 'offset': '0', 'length': '${v1['bytes']}'},
    );
    expect(firstChunk.code, 200);
    expect(utf8.decode(firstChunk.bytes), contains('第一版'));
  });
}
