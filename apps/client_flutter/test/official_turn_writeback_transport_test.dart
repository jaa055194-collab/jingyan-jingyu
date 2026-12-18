// R3/G4b host transport tests: real loopback HTTP + real HostConnection +
// HostOfficialTurnTransport against a fake host route implementing the G4b
// write-back contract shape (POST body = toWireJson, GET ?turnKey=, GET
// /{operationKey} -> {"receipt": ...}). No production host or DSH runtime.

import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/features/official_agent/official_turn_writeback_coordinator.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/official_session.dart';

const String _owner = 'owner-1';
const String _profile = 'profile-a';
const String _ai = 'ai-account-a';
const String _conversation = 'conv-a';

OfficialWritebackArtifact _artifact() => OfficialWritebackArtifact(
  artifactId: 'weekly-report',
  version: 1,
  name: '项目周报.rtf',
  mime: 'application/rtf',
  contentBase64: base64Encode(utf8.encode('rtf-bytes')),
  sha256: 'a' * 64,
  size: 9,
);

OfficialWritebackRequest _request({String turnKey = 'turn-1'}) =>
    OfficialWritebackRequest(
      ownerAccountId: _owner,
      aiProfileId: _profile,
      aiAccountId: _ai,
      conversationId: _conversation,
      sessionId: 'dsh-1',
      sessionGeneration: 1,
      authGeneration: 1,
      turn: OfficialWritebackTurn(
        turnKey: turnKey,
        question: '帮我写本周周报',
        answer: '周报已生成',
        artifacts: <OfficialWritebackArtifact>[_artifact()],
      ),
    );

void main() {
  late HttpServer server;
  late HostConnection connection;
  late HostOfficialTurnTransport transport;

  String? forcedFailure;
  final postedBodies = <Map<String, Object?>>[];
  final requestLines = <String>[];
  final committed = <String, OfficialWritebackReceipt>{};
  final turnReceipts = <String, OfficialWritebackTurnReceipt>{};
  var nextSeq = 100;

  OfficialWritebackReceipt receiptFor(
    OfficialWritebackOperation op,
    OfficialWritebackRequest request,
  ) {
    final seq = nextSeq++;
    final artifact = op.artifact;
    return OfficialWritebackReceipt(
      operationKey: op.operationKey,
      part: op.part,
      messageId: 'msg-${op.part.wire}-$seq',
      conversationId: request.conversationId,
      seq: seq,
      stableSourceId: op.stableSourceId,
      turnKey: request.turn.turnKey,
      digest: op.digest,
      sentAt: DateTime.fromMillisecondsSinceEpoch(
        1790000000000 + seq,
        isUtc: true,
      ).toIso8601String(),
      artifactId: artifact?.artifactId,
      artifactVersion: artifact?.version,
      attachmentId: artifact == null
          ? null
          : 'ai-att-${artifact.artifactId}-v${artifact.version}',
      name: artifact?.name,
      mime: artifact?.mime,
      size: artifact?.size,
      sha256: artifact?.sha256,
      artifactState: artifact == null ? null : 'available',
      duplicate: false,
    );
  }

  Future<void> respond(
    HttpResponse response,
    int status,
    Map<String, Object?> json,
  ) async {
    response.statusCode = status;
    response.headers.contentType = ContentType.json;
    response.write(jsonEncode(json));
    await response.close();
  }

  setUp(() async {
    forcedFailure = null;
    postedBodies.clear();
    requestLines.clear();
    committed.clear();
    turnReceipts.clear();
    nextSeq = 100;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final path = request.uri.path;
      final query = request.uri.query;
      requestLines.add('${request.method} $path?$query');
      final rawBody = await utf8.decoder.bind(request).join();
      final turnsPath = '/api/v1/ai-profiles/$_profile/owner-direct-turns';
      if (request.method == 'POST' && path == turnsPath) {
        final body = (jsonDecode(rawBody) as Map).cast<String, Object?>();
        postedBodies.add(body);
        if (forcedFailure == 'conflict') {
          await respond(request.response, 409, <String, Object?>{
            'error': 'conflict',
            'code': 'artifact_version_conflict',
          });
          return;
        }
        if (forcedFailure == 'unavailable') {
          await respond(request.response, 503, <String, Object?>{
            'error': 'unavailable',
          });
          return;
        }
        final wire = OfficialWritebackRequest.fromWireJson(
          body,
          ownerAccountId: _owner,
          aiProfileId: _profile,
          aiAccountId: _ai,
        );
        final operations = officialWritebackOperationsForTurn(
          ownerAccountId: _owner,
          aiProfileId: _profile,
          conversationId: wire.conversationId,
          turn: wire.turn,
        );
        final receipts = <OfficialWritebackReceipt>[];
        var duplicate = true;
        for (final op in operations) {
          final existing = committed[op.operationKey];
          if (existing != null) {
            receipts.add(existing);
            continue;
          }
          duplicate = false;
          final receipt = receiptFor(op, wire);
          committed[op.operationKey] = receipt;
          receipts.add(receipt);
        }
        final turnReceipt = OfficialWritebackTurnReceipt(
          turnKey: wire.turn.turnKey,
          conversationId: wire.conversationId,
          receipts: receipts,
          duplicate: duplicate,
        );
        turnReceipts[wire.turn.turnKey] = turnReceipt;
        await respond(request.response, 200, turnReceipt.toJson());
        return;
      }
      if (request.method == 'GET' && path == turnsPath) {
        final turnKey = request.uri.queryParameters['turnKey'] ?? '';
        final receipt = turnReceipts[turnKey];
        await respond(request.response, 200, <String, Object?>{
          'turnKey': turnKey,
          'conversationId': _conversation,
          'receipts': <Object?>[
            for (final item in receipt?.receipts ?? const []) item.toJson(),
          ],
        });
        return;
      }
      if (request.method == 'GET' && path.startsWith('$turnsPath/')) {
        final operationKey = Uri.decodeComponent(
          path.substring('$turnsPath/'.length),
        );
        final receipt = committed[operationKey];
        if (receipt == null) {
          await respond(request.response, 404, <String, Object?>{
            'error': 'not_found',
          });
          return;
        }
        await respond(request.response, 200, <String, Object?>{
          'receipt': receipt.toJson(),
        });
        return;
      }
      await respond(request.response, 404, <String, Object?>{'error': 'not_found'});
    });
    connection = HostConnection(
      Uri.parse('http://127.0.0.1:${server.port}'),
      'test-token',
    );
    transport = HostOfficialTurnTransport(connection: connection);
  });

  tearDown(() async {
    await connection.close();
    await server.close(force: true);
  });

  test('POST carries the wire body exactly and returns the turn receipt (no duplicate field from GET)', () async {
    final request = _request();
    final receipt = await transport.submitTurn(request);
    expect(receipt.turnKey, 'turn-1');
    expect(receipt.conversationId, _conversation);
    expect(receipt.receipts, hasLength(3));
    expect(receipt.duplicate, isFalse);
    expect(receipt.receiptFor(OfficialWritebackPart.question)!.messageId, isNotEmpty);
    final artifact = receipt.receiptFor(OfficialWritebackPart.artifact)!;
    expect(artifact.artifactId, 'weekly-report');
    expect(artifact.artifactVersion, 1);
    expect(artifact.attachmentId, 'ai-att-weekly-report-v1');
    expect(artifact.artifactState, 'available');

    // The body is exactly OfficialWritebackRequest.toWireJson (no target).
    final body = postedBodies.single;
    expect(
      body.keys.toSet(),
      <String>{
        'conversationId',
        'sessionId',
        'sessionGeneration',
        'authGeneration',
        'turn',
      },
    );
    expect(body, request.toWireJson());
    final turn = (body['turn'] as Map).cast<String, Object?>();
    expect(turn['turnKey'], 'turn-1');
    expect(turn.containsKey('target'), isFalse);
    // The route is the protocol route.
    expect(
      requestLines.single,
      'POST /api/v1/ai-profiles/$_profile/owner-direct-turns?',
    );

    // GET ?turnKey= -> a turn receipt without `duplicate` still decodes.
    final read = await transport.readTurnReceipts(_profile, 'turn-1');
    expect(read.turnKey, 'turn-1');
    expect(read.receipts, hasLength(3));
    expect(read.duplicate, isFalse);
    expect(read.receiptFor(OfficialWritebackPart.artifact)!.attachmentId, 'ai-att-weekly-report-v1');
    expect(
      requestLines.last,
      'GET /api/v1/ai-profiles/$_profile/owner-direct-turns?turnKey=turn-1',
    );

    // GET /{operationKey} -> wrapped single receipt; unknown key -> 404 -> null.
    final op = officialWritebackOperationsForTurn(
      ownerAccountId: _owner,
      aiProfileId: _profile,
      conversationId: _conversation,
      turn: request.turn,
    ).first;
    final single = await transport.readOperationReceipt(_profile, op.operationKey);
    expect(single, isNotNull);
    expect(single!.operationKey, op.operationKey);
    expect(single.messageId, receipt.receiptFor(OfficialWritebackPart.question)!.messageId);
    expect(await transport.readOperationReceipt(_profile, 'wb_unknown'), isNull);
    // Unknown turn -> empty receipt (never fabricated).
    final unknown = await transport.readTurnReceipts(_profile, 'turn-unknown');
    expect(unknown.receipts, isEmpty);
  });

  test('replaying the same POST is the host duplicate; conflicts and 503 classify as permanent/transient', () async {
    final request = _request();
    final first = await transport.submitTurn(request);
    final second = await transport.submitTurn(request);
    expect(second.duplicate, isTrue);
    expect(
      second.receipts.map((r) => r.messageId),
      first.receipts.map((r) => r.messageId),
    );
    expect(committed, hasLength(3));

    // 409 conflict -> permanent (stop automatic retries).
    forcedFailure = 'conflict';
    await expectLater(
      transport.submitTurn(_request(turnKey: 'turn-2')),
      throwsA(
        isA<OfficialTurnTransportException>()
            .having((e) => e.kind, 'kind', OfficialWritebackFailureKind.permanent)
            .having((e) => e.code, 'code', 'conflict'),
      ),
    );
    // 503 -> transient (retryable).
    forcedFailure = 'unavailable';
    await expectLater(
      transport.submitTurn(_request(turnKey: 'turn-3')),
      throwsA(
        isA<OfficialTurnTransportException>()
            .having((e) => e.kind, 'kind', OfficialWritebackFailureKind.transient)
            .having((e) => e.code, 'code', 'unavailable'),
      ),
    );
  });

  test('a missing connection fails honestly as runtime_unavailable', () async {
    final offline = HostOfficialTurnTransport(connectionProvider: () => null);
    await expectLater(
      offline.submitTurn(_request()),
      throwsA(
        isA<OfficialTurnTransportException>()
            .having((e) => e.code, 'code', 'runtime_unavailable')
            .having((e) => e.kind, 'kind', OfficialWritebackFailureKind.transient),
      ),
    );
    await expectLater(
      offline.readTurnReceipts(_profile, 'turn-1'),
      throwsA(isA<OfficialTurnTransportException>()),
    );
    await expectLater(
      offline.readOperationReceipt(_profile, 'wb_x'),
      throwsA(isA<OfficialTurnTransportException>()),
    );
    // The default unavailable transport is equivalently honest.
    await expectLater(
      const UnavailableOfficialTurnTransport().submitTurn(_request()),
      throwsA(
        isA<OfficialTurnTransportException>()
            .having((e) => e.code, 'code', 'runtime_unavailable'),
      ),
    );
  });
}
