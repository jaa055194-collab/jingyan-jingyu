/// R3/G8 — D2 document admission is neutral (no AgentPolicyStore) and still
/// enforces owner_files quota at both pipeline admission phases.
library;

import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_document_pipeline/jingyu_document_pipeline.dart';
import 'package:jingyu_host/src/composition/document_admission.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/documents/document_persistence.dart';
import 'package:jingyu_host/src/documents/document_temp_area.dart';
import 'package:jingyu_host/src/messages/attachments.dart';
import 'package:jingyu_host/src/owner_files/agent_owner_files.dart';
import 'package:jingyu_host/src/references/content_references.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_tool_adapter/jingyu_tool_adapter.dart';
import 'package:test/test.dart';

void main() {
  late Directory directory;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late HostDocumentPersistence persistence;

  Map<String, Object?> arguments(String name) => {
    'format': 'markdown',
    'name': name,
    'ir': {
      'schemaVersion': 1,
      'kind': 'markdown',
      'text': '# Neutral admission\n',
    },
  };

  ToolHandlerRequest requestFor(
    String callId,
    Map<String, Object?> args,
  ) => ToolHandlerRequest(
    invocation: ToolInvocation(
      ownerId: 'owner',
      aiProfileId: 'profile',
      runId: 'run-neutral',
      generation: 1,
      callId: callId,
      toolName: createDocumentTool,
      arguments: args,
    ),
    definition: jingyuToolDefinition(createDocumentTool)!,
    claimToken: callId,
    argumentsDigest: jingyuToolArgumentsDigest(args),
  );

  Future<int> count(String table) async =>
      (await db.query('SELECT COUNT(*) AS n FROM $table')).single['n']! as int;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('document-admission-');
    db = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: defaultMigrationPlan(),
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (index) => index));
    clock = FakeClock(DateTime.utc(2026, 12, 20, 10));
    await db.execute(
      "INSERT INTO account VALUES('owner','Owner','human',0,0,'hash',0,0)",
    );
    final attachments = AttachmentService(
      database: db,
      cipher: cipher,
      mediaDir: '${directory.path}/media',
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
  });

  tearDown(() async {
    await db.close();
    cipher.dispose();
    if (await directory.exists()) await directory.delete(recursive: true);
  });

  test('neutral authorization denies with revoked and allows normal publish', () async {
    var allowed = false;
    final pipeline = DocumentPipeline(
      persistence: persistence,
      tempArea: HostDocumentTempArea(rootDir: '${directory.path}/temp'),
      admission: HostDocumentAdmission(
        database: db,
        authorize: (_) async => allowed,
      ),
      clock: clock,
    );
    final denied = await pipeline.execute(
      requestFor('call-denied', arguments('denied.md')),
    );
    expect(denied.succeeded, isFalse);
    expect(denied.errorCode, DocumentPipelineErrorCode.revoked);
    expect(await count('owner_files'), 0);
    expect(await count('owner_document_cards'), 0);

    allowed = true;
    final published = await pipeline.execute(
      requestFor('call-allowed', arguments('allowed.md')),
    );
    expect(published.succeeded, isTrue, reason: '${published.errorCode}');
    expect(await count('owner_files'), 1);
    expect(await count('owner_document_cards'), 1);
    final rows = await db.query(
      'SELECT name,mime FROM owner_files WHERE owner_id=?',
      ['owner'],
    );
    expect(rows.single['mime'], 'text/markdown');
    expect(
      await persistence.listOwnerCards(ownerId: 'owner', aiProfileId: 'profile'),
      hasLength(1),
    );
  });

  test('owner_files quota still blocks admission independently of authorization', () async {
    final pipeline = DocumentPipeline(
      persistence: persistence,
      tempArea: HostDocumentTempArea(rootDir: '${directory.path}/temp'),
      admission: HostDocumentAdmission(
        database: db,
        authorize: (_) async => true,
        quota: const AgentOwnerFilePolicy(maxOwnerFiles: 0),
      ),
      clock: clock,
    );
    final result = await pipeline.execute(
      requestFor('call-quota', arguments('quota.md')),
    );
    expect(result.succeeded, isFalse);
    expect(result.errorCode, DocumentPipelineErrorCode.quotaExceeded);
    expect(await count('owner_files'), 0);
    expect(await count('owner_document_cards'), 0);
  });

  test('same call key replay stays idempotent under neutral admission', () async {
    final pipeline = DocumentPipeline(
      persistence: persistence,
      tempArea: HostDocumentTempArea(rootDir: '${directory.path}/temp'),
      admission: HostDocumentAdmission(
        database: db,
        authorize: (_) async => true,
      ),
      clock: clock,
    );
    final args = arguments('replay.md');
    final first = await pipeline.execute(requestFor('call-replay', args));
    expect(first.succeeded, isTrue, reason: '${first.errorCode}');
    final replay = await pipeline.execute(requestFor('call-replay', args));
    expect(replay.succeeded, isTrue, reason: '${replay.errorCode}');
    expect(replay.receiptId, first.receiptId);
    expect(await count('owner_files'), 1);
    expect(await count('document_receipts'), 1);
  });
}
