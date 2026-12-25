@Timeout(Duration(minutes: 2))
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/flutter_agent_harness.dart'
    hide AgentCapability, Err, Ok, Result, SqliteDatabase;
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/agent/agent_broker.dart';
import 'package:jingyu_host/src/agent/agent_owner_files.dart';
import 'package:jingyu_host/src/agent/agent_policy_store.dart';
import 'package:jingyu_host/src/ai/memory/memory_store.dart';
import 'package:jingyu_host/src/ai/memory/owner_memory_authorization.dart';
import 'package:jingyu_host/src/audit/audit_log.dart';
import 'package:jingyu_host/src/composition/agent_owner_file_ports.dart';
import 'package:jingyu_host/src/composition/agent_read_tools.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/lifecycle/export.dart';
import 'package:jingyu_host/src/lifecycle/owner_data_export_source.dart';
import 'package:jingyu_host/src/messages/attachments.dart';
import 'package:jingyu_host/src/messages/attachments_module.dart';
import 'package:jingyu_host/src/messages/blind_index.dart';
import 'package:jingyu_host/src/messages/favorites.dart';
import 'package:jingyu_host/src/messages/messages_module.dart';
import 'package:jingyu_host/src/messages/scheduled.dart';
import 'package:jingyu_host/src/messages/search.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/moments/moments_service.dart';
import 'package:jingyu_host/src/references/content_download.dart';
import 'package:jingyu_host/src/references/content_references.dart';
import 'package:jingyu_host/src/references/my_attachments.dart';
import 'package:jingyu_host/src/social/combined_membership.dart';
import 'package:jingyu_host/src/social/conversation_service.dart';
import 'package:jingyu_host/src/social/group_tools/group_files_service.dart';
import 'package:jingyu_host/src/social/group_tools/group_media_storage.dart';
import 'package:jingyu_host/src/social/private_conversations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/sqlite_audit_log.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

Future<({int freeBytes, int totalBytes})> _ampleDisk() async =>
    (freeBytes: 1 << 40, totalBytes: 1 << 40);

void main() {
  late Directory directory;
  late SqliteDatabase database;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late ContentReferenceService references;
  late ContentDownloadService downloads;
  late AttachmentService attachments;
  late SqliteMessageStore messages;
  late CombinedMembership membership;
  late MessagesModule messagesModule;
  late GroupFilesService groupFiles;
  late Pipeline pipeline;
  late AgentReadTools agentReadTools;
  late ExportService exportService;

  const alice = 'acct-alice';
  const bob = 'acct-bob';
  const carol = 'acct-carol';
  const groupA = 'group-a04-a';
  const groupB = 'group-a04-b';
  const marker = 'a04-five-surface-marker';
  final content = utf8.encode('A-04 shared bytes: $marker');

  Future<void> seedAccount(String id, {String kind = 'human'}) =>
      database.execute(
        'INSERT INTO account(id,display_name,kind,is_admin,disabled,'
        'password_hash,failed_passwords,locked_until) VALUES(?,?,?,0,0,?,0,0)',
        [id, id, kind, kind == 'human' ? 'hash' : null],
      );

  Future<void> seedGroup(String id) async {
    await database.execute(
      "INSERT INTO social_conversations(id,owner_account_id,name,"
      "history_visibility,created_at) VALUES(?,?,'A04','joined',1)",
      [id, alice],
    );
    for (final account in [alice, bob]) {
      await database.execute(
        'INSERT INTO social_members(conversation_id,account_id,joined_at,'
        'first_visible_seq) VALUES(?,?,1,1)',
        [id, account],
      );
    }
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('v1-a04-five-surface-');
    database = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: defaultMigrationPlan(),
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (index) => index));
    clock = FakeClock(DateTime.utc(2026, 12, 26, 1));
    references = ContentReferenceService(
      database: database,
      cipher: cipher,
      clock: clock,
    );
    downloads = ContentDownloadService(
      references: references,
      mediaDir: '${directory.path}/media',
    );
    attachments = AttachmentService(
      database: database,
      cipher: cipher,
      mediaDir: '${directory.path}/media',
      clock: clock,
      diskSpace: _ampleDisk,
    )..references = references;
    messages = SqliteMessageStore(
      database: database,
      cipher: cipher,
      clock: clock,
      references: references,
    );
    final direct = PrivateConversations(db: database, clock: clock);
    final conversations = ConversationService(
      database: database,
      clock: clock,
      cipher: cipher,
      headSeq: messages.headSeqInTransaction,
      accountExists: (tx, id) async => (await tx.query(
        'SELECT id FROM account WHERE id=? AND disabled=0',
        [id],
      )).isNotEmpty,
    );
    membership = CombinedMembership(
      db: database,
      group: conversations,
      direct: direct,
      groupHistoryInTransaction: conversations.firstVisibleSeqInTransaction,
      groupPostingHistoryInTransaction:
          conversations.firstVisibleSeqInTransaction,
    );
    final moments = MomentService(
      database: database,
      cipher: cipher,
      clock: clock,
      references: references,
      writeAudit: SqliteAuditLog.recordInTransaction,
    );
    references.configure(
      firstVisibleSeqInTransaction: membership.firstVisibleSeqInTransaction,
      canRead: membership.canRead,
      momentVisibleInTransaction: moments.visibleMomentInTransaction,
    );
    final audit = SqliteAuditLog(database);
    final services = HostServices()
      ..provide<MembershipCheck>(membership, owner: 'v1-a04')
      ..provide<HistoryMembershipCheck>(membership, owner: 'v1-a04')
      ..provide<AuditLog>(audit, owner: 'v1-a04');
    final blind = BlindIndexService(database: database, cipher: cipher);
    final search = MessageSearchService(
      database: database,
      store: messages,
      blind: blind,
      cipher: cipher,
    );
    messagesModule = MessagesModule(
      store: messages,
      attachments: attachments,
      references: references,
      search: search,
      blind: blind,
      clock: clock,
    );
    await messagesModule.configure(services);
    groupFiles = GroupFilesService(
      database: database,
      cipher: cipher,
      clock: clock,
      storage: GroupMediaStorage(mediaDir: '${directory.path}/media'),
      references: references,
    );
    final myAttachments = MyAttachmentsService(
      references: references,
      database: database,
      cipher: cipher,
      clock: clock,
      audit: audit,
      revokeMessage:
          ({
            required accountId,
            required conversationId,
            required sourceId,
            required expectedRevision,
          }) async {
            final result = await messagesModule.recallMessage(
              accountId: accountId,
              conversationId: conversationId,
              messageId: sourceId,
              expectedRefRevision: expectedRevision,
            );
            return result.isErr
                ? Err<void>(result.failureOrNull!)
                : const Ok<void>(null);
          },
      revokeGroupFile:
          ({
            required accountId,
            required conversationId,
            required sourceId,
            required expectedRevision,
          }) async {
            final result = await groupFiles.delete(
              actorAccountId: accountId,
              conversationId: conversationId,
              fileId: sourceId,
              expectedRefRevision: expectedRevision,
            );
            return result.isErr
                ? Err<void>(result.failureOrNull!)
                : const Ok<void>(null);
          },
    );
    final attachmentsModule = AttachmentsModule(
      attachments: attachments,
      references: references,
      downloads: downloads,
      myAttachments: myAttachments,
    );
    await attachmentsModule.configure(services);
    final router = Router();
    messagesModule.mount(router);
    attachmentsModule.mount(router);
    pipeline = Pipeline(
      router: router,
      authenticate: (request) async {
        final account = request.headers['test-account'];
        return account == null
            ? null
            : Principal(accountId: account, deviceId: 'test-device');
      },
      onError: (error, stack, request) =>
          Error.throwWithStackTrace(error, stack),
    );

    for (final account in [alice, bob, carol]) {
      await seedAccount(account);
    }
    await seedAccount('ai-a04', kind: 'ai');
    await database.execute(
      "INSERT INTO ai_operator(ai_id,operator_id) VALUES('ai-a04',?)",
      [alice],
    );
    await database.execute(
      "INSERT INTO ai_profile(id,account_id) VALUES('profile-a04','ai-a04')",
    );
    await seedGroup(groupA);
    await seedGroup(groupB);

    final ownerFiles = AgentOwnerFileService(
      database: database,
      cipher: cipher,
      clock: clock,
      attachments: agentOwnerFileAttachmentPort(attachments),
      references: references,
    );
    final ports = (
      database: database,
      cipher: cipher,
      messages: messages,
      search: search,
      favorites: FavoritesService(
        database: database,
        cipher: cipher,
        clock: clock,
      ),
      scheduled: ScheduledMessageService(
        database: database,
        cipher: cipher,
        store: messages,
        historyAccess: membership.firstVisibleSeqInTransaction,
        clock: clock,
      ),
      moments: moments,
      membership: membership,
      memory: MemoryStore(
        database: database,
        cipher: cipher,
        clock: clock,
        authorizer: const OwnerPrivateMemoryAuthorization(),
      ),
      // Not called by this test; all unrelated read-tool ports above are real.
      recall:
          ({
            required String ownerAccountId,
            required String aiProfileId,
            required String aiAccountId,
            required String conversationId,
            required String query,
            required int limit,
          }) async => throw StateError('memory recall is outside A-04'),
      ownerFiles: ownerFiles,
    );
    final policy = AgentPolicy.defaults().copyWith(
      enabled: true,
      scenarios: const {AgentScenario.privateChat: true},
      capabilities: {
        AgentCapability.shell: false,
        AgentCapability.fileRead: false,
        AgentCapability.fileWrite: false,
        for (final bit in additiveAgentCapabilities) bit: true,
        AgentCapability.memoryRead: true,
        AgentCapability.appWriteOwnerFiles: true,
      },
    );
    agentReadTools = AgentReadTools(
      launch: AgentRunLaunch(
        id: 'run-a04',
        ownerId: alice,
        ai: AiId.parse('profile-a04'),
        aiAccountId: 'ai-a04',
        conversationId: groupA,
        sourceMessageId: 'source-a04',
        text: 'A-04 acceptance',
        policy: policy,
        startedAt: clock.now(),
        hooks: AgentRunHooks(
          emit: (type, payload) async {},
          requestApproval: (prompt) async => AgentApprovalDecision.once,
          readPolicy: () async => policy,
          isSessionAllowed: (toolName) => false,
          isCancellationRequested: () => false,
        ),
      ),
      ports: ports,
      clock: clock,
      audit: audit,
    );
    exportService = ExportService(
      source: OwnerDataExportSource(
        chat: const _EmptyExportSource(),
        database: database,
        cipher: cipher,
        mediaDir: '${directory.path}/media',
        references: references,
      ),
      clock: clock,
    );
  });

  tearDown(() async {
    await database.close();
    cipher.dispose();
    if (await directory.exists()) await directory.delete(recursive: true);
  });

  Future<HostResponse> request(
    String method,
    String account,
    String path, {
    Map<String, String> query = const {},
    Object? body,
  }) => pipeline.handle(
    HostRequest(
      method: method,
      path: path,
      query: query,
      headers: {'test-account': account},
      body: body,
    ),
  );

  Future<String> upload(String conversationId) async {
    final initiated = await attachments.initiateUpload(
      ownerAccountId: alice,
      mime: 'text/plain',
      size: content.length,
      kind: 'file',
      conversationId: conversationId,
    );
    expect(initiated.isOk, isTrue, reason: '${initiated.failureOrNull}');
    final uploadId = initiated.value['uploadId']! as String;
    expect(
      (await attachments.uploadChunk(
        ownerAccountId: alice,
        uploadId: uploadId,
        index: 0,
        bytes: content,
      )).isOk,
      isTrue,
    );
    final completed = await attachments.completeUpload(
      ownerAccountId: alice,
      uploadId: uploadId,
    );
    expect(completed.isOk, isTrue, reason: '${completed.failureOrNull}');
    return completed.value['id']! as String;
  }

  Future<String> send({
    required String conversationId,
    required String attachmentId,
    required String clientMessageId,
  }) async {
    final body = <String, Object?>{
      'attachmentId': attachmentId,
      'name': '$marker-$clientMessageId.txt',
    };
    final appended = await messages.append(
      conversationId: conversationId,
      senderId: alice,
      clientMsgId: clientMessageId,
      kind: MessageKind.file,
      body: body,
    );
    expect(appended.isOk, isTrue, reason: '${appended.failureOrNull}');
    final message = appended.value.message;
    await BlindIndexService(database: database, cipher: cipher).indexMessage(
      messageId: message.messageId,
      conversationId: conversationId,
      body: body,
    );
    return message.messageId;
  }

  Future<Set<String>> idsFrom(
    HostResponse response,
    String collection,
    String field,
  ) async {
    expect(response.status, 200, reason: '${response.json}');
    final json = response.json!;
    final rows = json is List ? json : (json as Map)[collection]! as List;
    return {
      for (final row in rows.cast<Map<String, Object?>>())
        row[field]! as String,
    };
  }

  Future<Set<String>> myReferenceIds(String account) async => idsFrom(
    await request('GET', account, Routes.myAttachments, query: {'limit': '20'}),
    'items',
    'refId',
  );

  Future<Set<String>> listedAttachmentIds(String account) async => idsFrom(
    await request('GET', account, Routes.attachments, query: {'limit': '20'}),
    '',
    'id',
  );

  Future<Set<String>> searchIds(
    String account, {
    required String type,
    required String field,
  }) async => idsFrom(
    await request(
      'GET',
      account,
      Routes.search,
      query: {
        'q': marker,
        'type': type,
        if (type == 'file') 'paged': '1',
        'limit': '20',
      },
    ),
    'hits',
    field,
  );

  Future<Map<String, Object?>> agentCall(
    String name,
    Map<String, dynamic> arguments,
  ) async {
    final result = await agentReadTools
        .tools()
        .singleWhere((tool) => tool.name == name)
        .execute(arguments, null, null);
    final text = (result.content.single as TextContent).text;
    return (jsonDecode(text) as Map).cast<String, Object?>();
  }

  Future<List<int>> aiRead(String account, String refId) async {
    final adapter = ContentRefVisibleContent(
      references,
      downloads: downloads,
      principal: account,
    );
    final receipt = await adapter.resolveVisibleRef(
      account,
      refId,
      'agentRead',
    );
    return adapter
        .openContent(refId, receipt.version, (offset: 0, length: receipt.bytes))
        .expand((chunk) => chunk)
        .toList();
  }

  Future<Set<String>> exportedAttachmentIds() async {
    final result = await exportService.export(alice);
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    final decoded = jsonDecode(
      result.value.files[ExportService.attachmentsFile]!,
    );
    final rows = (decoded as Map)['attachments']! as List;
    for (final row in rows.cast<Map<String, Object?>>()) {
      expect(row['bytesIncluded'], isTrue);
      expect(base64Decode(row['blobBase64']! as String), content);
    }
    return {
      for (final row in rows.cast<Map<String, Object?>>())
        row['attachmentId']! as String,
    };
  }

  test(
    'A-04 list search download AI read and export revoke the same references',
    () async {
      // Production binds an attachment object to its upload conversation. The
      // closest legal two-group model is therefore: one object in group A with
      // BOTH a message and group-file reference, plus a byte-identical object
      // in group B. No direct SQL is used to forge an impossible cross-group
      // send. All assertions below still concern the same content and revoke
      // each real reference through its production authority.
      final attachmentA = await upload(groupA);
      final messageA = await send(
        conversationId: groupA,
        attachmentId: attachmentA,
        clientMessageId: 'message-a',
      );
      final registered = await groupFiles.register(
        actorAccountId: alice,
        conversationId: groupA,
        attachmentId: attachmentA,
        name: '$marker-group-file.txt',
      );
      expect(registered.isOk, isTrue, reason: '${registered.failureOrNull}');
      final attachmentB = await upload(groupB);
      final messageB = await send(
        conversationId: groupB,
        attachmentId: attachmentB,
        clientMessageId: 'message-b',
      );
      final messageRefA = ContentReferenceService.refIdFor(
        ContentRefKind.message,
        messageA,
        'attachment',
      );
      final fileRefA = ContentReferenceService.refIdFor(
        ContentRefKind.groupFile,
        registered.value.id,
        'content',
      );
      final messageRefB = ContentReferenceService.refIdFor(
        ContentRefKind.message,
        messageB,
        'attachment',
      );
      final allRefs = {messageRefA, fileRefA, messageRefB};

      // AgentReadTools.read_file is deliberately owner_files-only; production
      // has no generic conversation-attachment read_file tool. We exercise its
      // real search_messages path and assert read_file cannot leak either
      // conversation object. The actual AI reference read is the production
      // principal-bound ContentRefVisibleContent adapter below.
      for (final attachmentId in [attachmentA, attachmentB]) {
        await expectLater(
          agentCall('read_file', {'attachmentId': attachmentId}),
          throwsStateError,
        );
      }
      expect((await request('GET', carol, Routes.myAttachments)).status, 200);
      expect(await myReferenceIds(carol), isEmpty);
      expect(
        await searchIds(carol, type: 'message', field: 'messageId'),
        isEmpty,
      );
      expect(
        await searchIds(carol, type: 'file', field: 'attachmentId'),
        isEmpty,
      );
      for (final refId in allRefs) {
        await expectLater(aiRead(carol, refId), throwsA(isA<R3Error>()));
      }

      Future<void> expectSurfaces({
        required Set<String> visibleRefs,
        required Set<String> listed,
        required Set<String> messageHits,
        required Set<String> fileHits,
        required Set<String> exported,
      }) async {
        expect(await myReferenceIds(alice), visibleRefs);
        expect(await myReferenceIds(bob), visibleRefs);
        expect(await listedAttachmentIds(alice), listed);
        expect(
          await searchIds(alice, type: 'message', field: 'messageId'),
          messageHits,
        );
        expect(
          await searchIds(alice, type: 'file', field: 'attachmentId'),
          fileHits,
        );
        final agentHits = await agentCall('search_messages', {'query': marker});
        expect(
          (agentHits['hits']! as List)
              .cast<Map<String, Object?>>()
              .map((hit) => hit['messageId'])
              .toSet(),
          messageHits,
        );
        for (final refId in allRefs) {
          final response = await request(
            'GET',
            alice,
            Routes.contentReferenceContent.replaceFirst('{refId}', refId),
            query: {
              'version': '1',
              'offset': '0',
              'length': '${content.length}',
            },
          );
          if (visibleRefs.contains(refId)) {
            expect(response.status, 200, reason: refId);
            expect(response.bytes, content, reason: refId);
            expect(await aiRead(alice, refId), content, reason: refId);
          } else {
            expect(response.status, 404, reason: refId);
            await expectLater(
              aiRead(alice, refId),
              throwsA(isA<R3Error>()),
              reason: refId,
            );
          }
        }
        expect(await exportedAttachmentIds(), exported);
      }

      await expectSurfaces(
        visibleRefs: allRefs,
        listed: {attachmentA, attachmentB},
        messageHits: {messageA, messageB},
        fileHits: {attachmentA, attachmentB},
        exported: {attachmentA, attachmentB},
      );

      Future<void> revoke(String refId) async {
        final response = await request(
          'POST',
          alice,
          Routes.contentReferenceRevoke.replaceFirst('{refId}', refId),
          body: {'expectedRevision': 1},
        );
        expect(response.status, 200, reason: '${response.json}');
      }

      // Revoking one reference never revokes its sibling reference or bytes.
      await revoke(messageRefA);
      await expectSurfaces(
        visibleRefs: {fileRefA, messageRefB},
        listed: {attachmentA, attachmentB},
        messageHits: {messageB},
        fileHits: {attachmentA, attachmentB},
        exported: {attachmentA, attachmentB},
      );

      // The last group-A reference removes that object everywhere, while the
      // byte-identical group-B object remains consistently available.
      await revoke(fileRefA);
      await expectSurfaces(
        visibleRefs: {messageRefB},
        listed: {attachmentB},
        messageHits: {messageB},
        fileHits: {attachmentB},
        exported: {attachmentB},
      );

      await revoke(messageRefB);
      await expectSurfaces(
        visibleRefs: const {},
        listed: const {},
        messageHits: const {},
        fileHits: const {},
        exported: const {},
      );

      // Revocation is authorization-only, not physical reclamation.
      expect(await database.query('SELECT id FROM attachments'), hasLength(2));
      for (final attachmentId in [attachmentA, attachmentB]) {
        expect(
          await File('${directory.path}/media/$alice/$attachmentId').exists(),
          isTrue,
        );
      }
    },
  );
}

final class _EmptyExportSource implements ExportSource {
  const _EmptyExportSource();

  @override
  Future<List<Map<String, Object?>>> attachments(String ownerAccountId) async =>
      const [];

  @override
  Future<List<ExportConversation>> conversations(String ownerAccountId) async =>
      const [];

  @override
  Future<List<Map<String, Object?>>> memories(String ownerAccountId) async =>
      const [];

  @override
  Future<Map<String, Object?>?> persona(String ownerAccountId) async => null;
}
