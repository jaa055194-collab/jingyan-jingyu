/// R3/D2 host document library: the real `create_document` executor over real
/// SQLite, real attachment storage and the real A2 content-reference reader.
///
/// Covers registration/preview, v1 publication (attachment + owner_files +
/// agent_artifact ref + version + owner card + receipt in one transaction),
/// A2 metadata/chunk download, v2 continuation with two originals and ONE
/// refreshed card, idempotent replay (including concurrent duplicates),
/// call/base-version conflicts, cancel/revoke/quota cleanup and restart
/// recovery. `save_file` keeps its separate 256 KiB text path throughout.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart'
    hide AgentCapability, Err, Ok, Result, SqliteDatabase;
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_document_pipeline/jingyu_document_pipeline.dart';
import 'package:jingyu_host/src/agent/agent_app_tools.dart';
import 'package:jingyu_host/src/agent/agent_broker.dart';
import 'package:jingyu_host/src/agent/agent_owner_files.dart';
import 'package:jingyu_host/src/agent/agent_policy_store.dart';
import 'package:jingyu_host/src/ai/memory/memory_store.dart';
import 'package:jingyu_host/src/ai/memory/owner_memory_authorization.dart';
import 'package:jingyu_host/src/audit/audit_log.dart';
import 'package:jingyu_host/src/composition/agent_owner_file_ports.dart';
import 'package:jingyu_host/src/composition/agent_write_tools.dart';
import 'package:jingyu_host/src/composition/document_admission.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/documents/document_persistence.dart';
import 'package:jingyu_host/src/documents/document_temp_area.dart';
import 'package:jingyu_host/src/messages/attachments.dart';
import 'package:jingyu_host/src/messages/scheduled.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/moments/moments_service.dart';
import 'package:jingyu_host/src/references/content_download.dart';
import 'package:jingyu_host/src/references/content_references.dart';
import 'package:jingyu_host/src/social/combined_membership.dart';
import 'package:jingyu_host/src/social/conversation_service.dart';
import 'package:jingyu_host/src/social/private_conversations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/sqlite_audit_log.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:jingyu_tool_adapter/jingyu_tool_adapter.dart';
import 'package:test/test.dart';

const _owner = 'owner';
const _ai = 'agent-ai';
const _aiAccount = 'ai-account';
const _run = 'run-1';

Map<String, Object?> _markdownIr(String text) => {
  'schemaVersion': 1,
  'kind': 'markdown',
  'text': text,
};

Map<String, Object?> _docxIr(String text) => {
  'schemaVersion': 1,
  'kind': 'docx',
  'title': '周报',
  'paragraphs': [
    {'text': text, 'style': 'body'},
    {'text': '要点一', 'style': 'bullet'},
  ],
};

Map<String, Object?> _args(
  String format, {
  String? name,
  Map<String, Object?>? ir,
  String? baseArtifactId,
  int? baseVersion,
  Map<String, Object?>? target,
}) => {
  'format': format,
  'name': name ?? '周报.${documentFormatInfo(format)!.extension}',
  'ir': ir ?? _markdownIr('# 标题\n\n第一版\n'),
  'baseArtifactId': ?baseArtifactId,
  'baseVersion': ?baseVersion,
  'target': ?target,
};

void main() {
  late Directory directory;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late SqliteMessageStore messages;
  late CombinedMembership membership;
  late ScheduledMessageService scheduled;
  late MomentService moments;
  late MemoryStore memory;
  late AgentOwnerFileService ownerFiles;
  late AgentWriteToolPorts ports;
  late InMemoryAuditLog audit;
  late AttachmentService attachments;
  late ContentReferenceService references;
  late ContentDownloadService downloads;
  late HostDocumentPersistence persistence;
  late SqliteAgentPolicyStore policies;
  late HostDocumentAdmission admission;
  late DocumentPipeline pipeline;
  late List<AgentApprovalPrompt> prompts;
  late String sourceMessageId;

  Future<void> openDatabase() async {
    db = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: defaultMigrationPlan(),
    );
  }

  void buildServices() {
    messages = SqliteMessageStore(database: db, cipher: cipher, clock: clock);
    final conversations = ConversationService(
      database: db,
      clock: clock,
      headSeq: messages.headSeqInTransaction,
      accountExists: (tx, id) async => (await tx.query(
        'SELECT id FROM account WHERE id = ? AND disabled = 0',
        [id],
      )).isNotEmpty,
    );
    membership = CombinedMembership(
      db: db,
      group: conversations,
      direct: PrivateConversations(db: db, clock: clock),
      groupHistoryInTransaction: conversations.firstVisibleSeqInTransaction,
      groupPostingHistoryInTransaction:
          conversations.firstVisibleSeqInTransaction,
    );
    scheduled = ScheduledMessageService(
      database: db,
      cipher: cipher,
      store: messages,
      historyAccess: membership.firstVisibleSeqInTransaction,
      clock: clock,
    );
    moments = MomentService(
      database: db,
      cipher: cipher,
      clock: clock,
      writeAudit: SqliteAuditLog.recordInTransaction,
    );
    memory = MemoryStore(
      database: db,
      cipher: cipher,
      clock: clock,
      authorizer: const OwnerPrivateMemoryAuthorization(),
    );
    attachments = AttachmentService(
      database: db,
      cipher: cipher,
      mediaDir: '${directory.path}/media',
      clock: clock,
    );
    references = ContentReferenceService(
      database: db,
      cipher: cipher,
      clock: clock,
    );
    downloads = ContentDownloadService(
      references: references,
      mediaDir: '${directory.path}/media',
    );
    ownerFiles = AgentOwnerFileService(
      database: db,
      cipher: cipher,
      clock: clock,
      attachments: agentOwnerFileAttachmentPort(attachments),
      references: references,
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
    policies = SqliteAgentPolicyStore(
      database: db,
      cipher: cipher,
      clock: clock,
    );
    admission = HostDocumentAdmission(database: db, policies: policies);
    ports = (
      database: db,
      store: messages,
      membership: membership,
      scheduled: scheduled,
      moments: moments,
      memory: memory,
      publisher: null,
      ownerFiles: ownerFiles,
    );
  }

  DocumentPipeline pipelineWith(DocumentAdmission admission) => DocumentPipeline(
    persistence: persistence,
    tempArea: HostDocumentTempArea(
      rootDir: '${directory.path}/document-temp',
    ),
    admission: admission,
    clock: clock,
  );

  Future<AgentPolicy> armedPolicy() async {
    final result = await policies.read(ownerId: _owner, ai: AiId.parse(_ai));
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    return result.value;
  }

  AgentRunLaunch launch({AgentApprovalDecision Function()? decide}) {
    AgentPolicy? snapshot;
    return AgentRunLaunch(
      id: _run,
      ownerId: _owner,
      ai: AiId.parse(_ai),
      aiAccountId: _aiAccount,
      conversationId: 'direct',
      sourceMessageId: sourceMessageId,
      text: '写一份周报',
      policy: AgentPolicy.defaults(),
      startedAt: clock.now(),
      hooks: AgentRunHooks(
        emit: (type, payload) async {},
        requestApproval: (prompt) async {
          prompts.add(prompt);
          return decide?.call() ?? AgentApprovalDecision.once;
        },
        readPolicy: () async => snapshot ??= await armedPolicy(),
        isSessionAllowed: (toolName) => false,
        isCancellationRequested: () => false,
      ),
    );
  }

  AgentTool toolFor(AgentRunLaunch run, String name) => AgentWriteTools(
    launch: run,
    ports: ports,
    clock: clock,
    audit: audit,
    documents: pipeline,
  ).tools().singleWhere((tool) => tool.name == name);

  Future<Map<String, Object?>> call(
    Map<String, Object?> arguments, {
    AgentRunLaunch? run,
  }) async {
    final result = await toolFor(
      run ?? launch(),
      createDocumentTool,
    ).execute(arguments, null, null);
    final text = (result.content.single as TextContent).text;
    return (jsonDecode(text) as Map).cast<String, Object?>();
  }

  ToolHandlerRequest requestFor(
    String callId,
    Map<String, Object?> arguments,
  ) => ToolHandlerRequest(
    invocation: ToolInvocation(
      ownerId: _owner,
      aiProfileId: _ai,
      runId: 'direct-call',
      generation: 1,
      callId: callId,
      toolName: createDocumentTool,
      arguments: arguments,
    ),
    definition: jingyuToolDefinition(createDocumentTool)!,
    claimToken: callId,
    argumentsDigest: jingyuToolArgumentsDigest(arguments),
  );

  Future<int> count(String table) async =>
      (await db.query('SELECT COUNT(*) AS n FROM $table')).single['n']! as int;

  Future<void> expectNoTempFiles() async {
    final root = Directory('${directory.path}/document-temp');
    if (!await root.exists()) return;
    final leftovers = await root
        .list(recursive: true)
        .where((entity) => entity is File)
        .toList();
    expect(leftovers, isEmpty, reason: 'temp generation area must be cleaned');
  }

  Future<void> expectCleanSlate() async {
    expect(await count('document_staged_blobs'), 0);
    expect(await count('document_receipts'), 0);
    expect(await count('document_artifact_versions'), 0);
    expect(await count('owner_document_cards'), 0);
    expect(await count('owner_files'), 0);
    expect(await count('attachments'), 0);
    await expectNoTempFiles();
  }

  Future<Map<String, Object?>> a2Metadata(String refId, {String? principal}) async {
    final result = await downloads.metadata(
      principal: principal ?? _owner,
      refId: refId,
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    return result.value;
  }

  Future<List<int>> a2Bytes(String refId, int version, int size) async {
    final builder = BytesBuilder(copy: false);
    var offset = 0;
    while (offset < size) {
      final length = size - offset > 512 * 1024 ? 512 * 1024 : size - offset;
      final chunk = await downloads.readChunk(
        principal: _owner,
        refId: refId,
        version: version,
        offset: offset,
        length: length,
      );
      expect(chunk.isOk, isTrue, reason: '${chunk.failureOrNull}');
      builder.add(chunk.value.bytes);
      offset += length;
    }
    return builder.toBytes();
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('document-d2-');
    await openDatabase();
    cipher = AesGcmColumnCipher(List<int>.generate(32, (index) => index));
    clock = FakeClock(DateTime.utc(2026, 12, 20, 9));
    audit = InMemoryAuditLog(clock: clock);
    prompts = [];
    buildServices();
    pipeline = pipelineWith(admission);

    for (final (id, kind, operator) in [
      (_owner, 'human', null),
      ('other', 'human', null),
      ('friend', 'human', null),
      (_aiAccount, 'ai', _owner),
    ]) {
      await db.execute(
        'INSERT INTO account '
        '(id,display_name,kind,is_admin,disabled,password_hash,failed_passwords,locked_until) '
        'VALUES (?,?,?,0,0,?,0,0)',
        [id, id, kind, kind == 'ai' ? null : 'hash'],
      );
      if (operator != null) {
        await db.execute('INSERT INTO ai_operator(ai_id,operator_id) VALUES (?,?)', [
          id,
          operator,
        ]);
      }
    }
    await db.execute('INSERT INTO ai_profile VALUES (?, ?)', [_ai, _aiAccount]);
    await db.execute(
      "INSERT INTO direct_conversations VALUES ('direct', ?, ?, 0)",
      [_aiAccount, _owner],
    );
    await db.execute(
      'INSERT INTO owner_ai_direct_grants VALUES (?,?,?,?,?,1,0)',
      [_owner, _ai, _aiAccount, 'direct', 1],
    );
    final source = await messages.append(
      conversationId: 'direct',
      senderId: _owner,
      clientMsgId: 'source-1',
      kind: MessageKind.text,
      body: const {'text': '写一份周报'},
    );
    expect(source.isOk, isTrue, reason: '${source.failureOrNull}');
    sourceMessageId = source.value.message.messageId;
    final written = await policies.write(
      ownerId: _owner,
      ai: AiId.parse(_ai),
      expectedRevision: 0,
      policy: AgentPolicy.defaults().copyWith(
        enabled: true,
        scenarios: const {AgentScenario.privateChat: true},
        capabilities: const {AgentCapability.appWriteDocuments: true},
      ),
    );
    expect(written.isOk, isTrue, reason: '${written.failureOrNull}');
  });

  tearDown(() async {
    await db.close();
    cipher.dispose();
    if (await directory.exists()) await directory.delete(recursive: true);
  });

  test('registration, capability gate, bounded preview and body-free summary', () {
    final tools = AgentWriteTools(
      launch: launch(),
      ports: ports,
      clock: clock,
      audit: audit,
      documents: pipeline,
    ).tools();
    final tool = tools.singleWhere((tool) => tool.name == createDocumentTool);
    final definition = jingyuToolDefinition(createDocumentTool)!;
    expect(tool.description, definition.description);
    expect(tool.parameters, definition.inputSchema);
    expect(tool.tier, ApprovalTier.write);
    expect(agentAppToolCapability(createDocumentTool)?.name, 'appWriteDocuments');
    // Without the wired pipeline the write-tool factory stays fail-closed.
    final unwired = AgentWriteTools(
      launch: launch(),
      ports: ports,
      clock: clock,
      audit: audit,
    ).tools().map((tool) => tool.name).toSet();
    expect(unwired.contains(createDocumentTool), isFalse);

    final arguments = _args(
      'markdown',
      name: 'report.md',
      target: const {'conversationId': 'direct'},
    );
    final preview = agentAppToolPreview(
      createDocumentTool,
      arguments,
      source: 'agent:$_ai/$_run',
    );
    expect(preview.text, isNotNull);
    expect(preview.text, contains('report.md'));
    expect(preview.text, contains('markdown'));
    expect(preview.text, contains('conversation:direct'));
    expect(preview.text, contains('agent:$_ai/$_run'));
    expect(preview.text!.runes.length, lessThanOrEqualTo(280));
    final summary =
        jsonDecode(
              agentAppToolArgumentsSummary(createDocumentTool, arguments),
            )
            as Map<String, dynamic>;
    expect(summary['format'], 'markdown');
    expect(summary['targetConversationId'], 'direct');
    expect(summary['irDigest'], isA<String>());
    expect(summary['estimatedBytes'], isA<int>());
    expect(summary.toString(), isNot(contains('第一版')));
  });

  test('v1 publishes attachment, source record, ref, version, card and receipt', () async {
    final result = await call(
      _args('markdown', name: 'report.md', ir: _markdownIr('# 标题\n\n第一版\n')),
    );
    expect(result['version'], 1);
    expect(result['delivery'], 'library');
    expect(result['previewRef'], startsWith('ref_'));
    final artifactId = result['artifactId']! as String;
    final bytes = result['bytes']! as int;
    final digest = result['digest']! as String;
    expect(bytes, greaterThan(0));
    expect(digest, matches(RegExp(r'^[0-9a-f]{64}$')));
    // Approval happens in the supervisor's ApprovalManager (tier=write), which
    // wraps every tool call; a direct tool invocation therefore sees no prompt.
    expect(prompts, isEmpty);

    final versions = await persistence.listVersions(
      ownerId: _owner,
      aiProfileId: _ai,
      artifactId: artifactId,
    );
    expect(versions, hasLength(1));
    final version = versions.single;
    expect(version.previewRef, result['previewRef']);
    final attachment = (await db.query(
      'SELECT * FROM attachments WHERE id = ?',
      [version.storageKey],
    )).single;
    expect(attachment['kind'], 'file');
    expect(attachment['mime'], 'text/markdown');
    expect(attachment['size'], bytes);
    expect(attachment['sha256'], digest);
    expect(attachment['owner_account_id'], _owner);
    expect(attachment['conversation_id'], isNull);
    expect(
      (await db.query('SELECT * FROM owner_files WHERE attachment_id = ?', [
        version.storageKey,
      ])),
      hasLength(1),
    );
    final ref = (await db.query('SELECT * FROM content_refs WHERE ref_id = ?', [
      version.previewRef,
    ])).single;
    expect(ref['source_kind'], 'agent_artifact');
    expect(ref['attachment_id'], version.storageKey);
    expect(ref['scope_id'], _owner);
    final cards = await persistence.listOwnerCards(
      ownerId: _owner,
      aiProfileId: _ai,
    );
    expect(cards, hasLength(1));
    expect(cards.single.version, 1);
    expect(cards.single.name, 'report.md');
    expect(cards.single.previewRef, version.previewRef);
    expect(await count('document_receipts'), 1);
    expect(await count('document_staged_blobs'), 0);
    await expectNoTempFiles();

    final metadata = await a2Metadata(version.previewRef);
    expect(metadata['mime'], 'text/markdown');
    expect(metadata['size'], bytes);
    expect(metadata['sha256'], digest);
    final downloaded = await a2Bytes(version.previewRef, 1, bytes);
    expect(sha256.convert(downloaded).toString(), digest);
    expect(utf8.decode(downloaded), contains('第一版'));
    final foreign = await downloads.metadata(
      principal: 'other',
      refId: version.previewRef,
    );
    expect(foreign.isErr, isTrue);
    expect(foreign.failureOrNull!.code, FailureCode.notFound);
  });

  test('docx output is structurally validated and stored as a real package', () async {
    final result = await call(
      _args('docx', name: 'report.docx', ir: _docxIr('第一版正文')),
    );
    expect(result['version'], 1);
    final versions = await persistence.listVersions(
      ownerId: _owner,
      aiProfileId: _ai,
      artifactId: result['artifactId']! as String,
    );
    final attachment = (await db.query(
      'SELECT mime,size FROM attachments WHERE id = ?',
      [versions.single.storageKey],
    )).single;
    expect(
      attachment['mime'],
      'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
    );
    final downloaded = await a2Bytes(versions.single.previewRef, 1, result['bytes']! as int);
    // Real OOXML zip container, not a text file renamed to .docx.
    expect(downloaded[0], 0x50);
    expect(downloaded[1], 0x4b);
  });

  test('v2 keeps two originals and exactly one refreshed card', () async {
    final v1 = await call(
      _args('markdown', name: 'report.md', ir: _markdownIr('# 标题\n\n第一版\n')),
    );
    final v2 = await call(
      _args(
        'markdown',
        name: 'report.md',
        ir: _markdownIr('# 标题\n\n第二版：补充表格\n'),
        baseArtifactId: v1['artifactId']! as String,
        baseVersion: 1,
      ),
    );
    expect(v2['version'], 2);
    expect(v2['artifactId'], v1['artifactId']);
    expect(v2['previewRef'], isNot(v1['previewRef']));
    expect(v2['digest'], isNot(v1['digest']));
    final versions = await persistence.listVersions(
      ownerId: _owner,
      aiProfileId: _ai,
      artifactId: v1['artifactId']! as String,
    );
    expect(versions.map((version) => version.version), [1, 2]);
    expect(versions[1].baseVersion, 1);
    expect(await count('attachments'), 2);
    expect(await count('owner_files'), 2);
    final cards = await persistence.listOwnerCards(
      ownerId: _owner,
      aiProfileId: _ai,
    );
    expect(cards, hasLength(1));
    expect(cards.single.version, 2);
    expect(cards.single.previewRef, v2['previewRef']);
    final first = await a2Bytes(v1['previewRef']! as String, 1, v1['bytes']! as int);
    final second = await a2Bytes(v2['previewRef']! as String, 1, v2['bytes']! as int);
    expect(utf8.decode(first), contains('第一版'));
    expect(utf8.decode(second), contains('第二版'));
  });

  test('a named target only marks pending delivery approval (zero write-back)', () async {
    final before = await messages.headSeq('direct');
    final result = await call(
      _args('markdown', target: const {'conversationId': 'direct'}),
    );
    expect(result['delivery'], 'pending_delivery_approval');
    expect(await messages.headSeq('direct'), before);
  });

  test('identical replays (including concurrent duplicates) create no new rows', () async {
    final arguments = _args('markdown', name: 'report.md');
    final first = await call(arguments);
    final counts = <String, int>{
      for (final table in [
        'attachments',
        'owner_files',
        'document_artifact_versions',
        'owner_document_cards',
        'document_receipts',
      ])
        table: await count(table),
    };
    final replay = await call(arguments);
    expect(replay, first);
    for (final entry in counts.entries) {
      expect(await count(entry.key), entry.value, reason: entry.key);
    }
    final duplicates = await Future.wait([call(arguments), call(arguments)]);
    expect(duplicates[0], first);
    expect(duplicates[1], first);
    for (final entry in counts.entries) {
      expect(await count(entry.key), entry.value, reason: entry.key);
    }
    expect(await count('document_staged_blobs'), 0);
  });

  test('same call id with different arguments is call_conflict', () async {
    final created = await pipeline.execute(
      requestFor('fixed-call', _args('markdown', ir: _markdownIr('版本A'))),
    );
    expect(created.succeeded, isTrue);
    final conflict = await pipeline.execute(
      requestFor('fixed-call', _args('markdown', ir: _markdownIr('版本B'))),
    );
    expect(conflict.succeeded, isFalse);
    expect(conflict.errorCode, DocumentPipelineErrorCode.callConflict);
    expect(await count('document_artifact_versions'), 1);
    expect(await count('owner_document_cards'), 1);
    expect(await count('document_staged_blobs'), 0);
  });

  test('stale or unknown base versions never create a new version', () async {
    final v1 = await call(_args('markdown'));
    await call(
      _args(
        'markdown',
        baseArtifactId: v1['artifactId']! as String,
        baseVersion: 1,
      ),
    );
    // Distinct call ids (the tool derives its id from the arguments, so the
    // same stale arguments inside one run would replay instead of retrying).
    final stale = await pipeline.execute(
      requestFor(
        'stale-call',
        _args(
          'markdown',
          baseArtifactId: v1['artifactId']! as String,
          baseVersion: 1,
        ),
      ),
    );
    expect(stale.errorCode, DocumentPipelineErrorCode.artifactVersionConflict);
    final unknown = await pipeline.execute(
      requestFor(
        'unknown-call',
        _args('markdown', baseArtifactId: 'doc_missing', baseVersion: 3),
      ),
    );
    expect(unknown.errorCode, DocumentPipelineErrorCode.artifactVersionConflict);
    expect(await count('document_artifact_versions'), 2);
    expect(await count('owner_document_cards'), 1);
    expect(await count('document_staged_blobs'), 0);
  });

  test('invalid arguments are refused before any storage write', () async {
    await expectLater(
      call({..._args('markdown'), 'bogus': 1}),
      throwsA(isA<ArgumentError>()),
    );
    await expectLater(
      call(_args('rtf', name: 'x.rtf')),
      throwsA(isA<ArgumentError>()),
    );
    await expectLater(
      call(_args('markdown', ir: _docxIr('错格式'))),
      throwsA(isA<ArgumentError>()),
    );
    await expectCleanSlate();
  });

  test('revoked admission stops before generation and before commit', () async {
    final denied = pipelineWith(
      StaticDocumentAdmission(allowed: false, denyCode: 'revoked'),
    );
    final early = await denied.execute(
      requestFor('deny-early', _args('markdown')),
    );
    expect(early.errorCode, DocumentPipelineErrorCode.revoked);
    final late = pipelineWith(
      StaticDocumentAdmission(
        onAdmit: (request) =>
            request.phase == DocumentAdmissionPhase.beforeCommit
            ? const DocumentAdmissionDecision.deny('revoked')
            : const DocumentAdmissionDecision.allow(),
      ),
    );
    final afterGenerate = await late.execute(
      requestFor('deny-late', _args('markdown')),
    );
    expect(afterGenerate.errorCode, DocumentPipelineErrorCode.revoked);
    await expectCleanSlate();
  });

  test('cancellation during commit admission cleans temp and stores nothing', () async {
    late DocumentPipeline canceller;
    canceller = DocumentPipeline(
      persistence: persistence,
      tempArea: HostDocumentTempArea(
        rootDir: '${directory.path}/document-temp',
      ),
      admission: StaticDocumentAdmission(
        onAdmit: (request) {
          if (request.phase == DocumentAdmissionPhase.beforeCommit) {
            // The running call's own logical key (owner/ai/run/call).
            canceller.cancel(
              jsonEncode([_owner, _ai, 'direct-call', request.callId]),
            );
          }
          return const DocumentAdmissionDecision.allow();
        },
      ),
      clock: clock,
    );
    final result = await canceller.execute(
      requestFor('cancel-me', _args('markdown')),
    );
    expect(result.errorCode, DocumentPipelineErrorCode.cancelled);
    await expectCleanSlate();
  });

  test('quota and authorization denials are deterministic', () async {
    final limited = pipelineWith(
      HostDocumentAdmission(
        database: db,
        policies: policies,
        quota: const AgentOwnerFilePolicy(maxOwnerBytes: 1),
      ),
    );
    final overQuota = await limited.execute(
      requestFor('over-quota', _args('markdown')),
    );
    expect(overQuota.errorCode, DocumentPipelineErrorCode.quotaExceeded);
    await expectCleanSlate();
    final disarmed = await policies.write(
      ownerId: _owner,
      ai: AiId.parse(_ai),
      expectedRevision: 1,
      policy: (await armedPolicy()).copyWith(
        capabilities: const {AgentCapability.appWriteDocuments: false},
      ),
    );
    expect(disarmed.isOk, isTrue, reason: '${disarmed.failureOrNull}');
    await expectLater(call(_args('markdown')), throwsA(isA<StateError>()));
    await expectCleanSlate();
  });

  test('restart restores one card and both originals with zero staged blobs', () async {
    final v1 = await call(
      _args('markdown', name: 'report.md', ir: _markdownIr('第一版')),
    );
    final v2 = await call(
      _args(
        'markdown',
        name: 'report.md',
        ir: _markdownIr('第二版'),
        baseArtifactId: v1['artifactId']! as String,
        baseVersion: 1,
      ),
    );
    await db.close();
    await openDatabase();
    buildServices();
    final cards = await persistence.listOwnerCards(
      ownerId: _owner,
      aiProfileId: _ai,
    );
    expect(cards, hasLength(1));
    expect(cards.single.version, 2);
    expect(cards.single.previewRef, v2['previewRef']);
    final versions = await persistence.listVersions(
      ownerId: _owner,
      aiProfileId: _ai,
      artifactId: v1['artifactId']! as String,
    );
    expect(versions.map((version) => version.version), [1, 2]);
    expect(await count('document_staged_blobs'), 0);
    expect(await count('document_receipts'), 2);
    final first = await a2Bytes(v1['previewRef']! as String, 1, v1['bytes']! as int);
    final second = await a2Bytes(v2['previewRef']! as String, 1, v2['bytes']! as int);
    expect(utf8.decode(first), contains('第一版'));
    expect(utf8.decode(second), contains('第二版'));
  });
}
