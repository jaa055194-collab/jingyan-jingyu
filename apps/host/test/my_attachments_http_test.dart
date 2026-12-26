import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/owner_files/agent_owner_files.dart';
import 'package:jingyu_host/src/audit/audit_log.dart';
import 'package:jingyu_host/src/composition/agent_owner_file_ports.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/messages/attachments.dart';
import 'package:jingyu_host/src/messages/attachments_module.dart';
import 'package:jingyu_host/src/messages/messages_module.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/moments/moments_service.dart';
import 'package:jingyu_host/src/references/content_download.dart';
import 'package:jingyu_host/src/references/content_references.dart';
import 'package:jingyu_host/src/references/my_attachments.dart';
import 'package:jingyu_host/src/social/combined_membership.dart';
import 'package:jingyu_host/src/social/conversation_service.dart';
import 'package:jingyu_host/src/social/group_tools/group_album_service.dart';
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
  late Directory dir;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late SqliteAuditLog audit;
  late ContentReferenceService refs;
  late AttachmentService attachments;
  late SqliteMessageStore store;
  late MomentService moments;
  late ConversationService conversations;
  late PrivateConversations direct;
  late CombinedMembership membership;
  late MessagesModule messagesModule;
  late GroupFilesService groupFiles;
  late GroupAlbumService groupAlbum;
  late AgentOwnerFileService ownerFiles;
  late MyAttachmentsService myAttachments;
  late Pipeline pipeline;

  const alice = 'acct-alice';
  const bob = 'acct-bob';
  const carol = 'acct-carol';
  const dave = 'acct-dave';
  const aiAccount = 'acct-ai';

  Future<void> seedAccount(String id, {String kind = 'human'}) async {
    await db.execute(
      'INSERT INTO account(id, display_name, kind, is_admin, disabled, '
      'password_hash, failed_passwords, locked_until) '
      'VALUES (?, ?, ?, 0, 0, ?, 0, 0)',
      [id, id, kind, kind == 'human' ? 'hash' : null],
    );
  }

  Future<void> seedFriendship(String a, String b) async {
    final pair = a.compareTo(b) < 0 ? [a, b] : [b, a];
    await db.execute(
      'INSERT INTO friendships(account_low, account_high, created_at) '
      'VALUES (?, ?, 1)',
      pair,
    );
  }

  Future<void> createGroup({
    String id = 'group-1',
    String owner = alice,
    List<String> members = const [alice, bob],
    String historyVisibility = 'joined',
  }) async {
    await db.execute(
      'INSERT INTO social_conversations(id, owner_account_id, name, '
      "history_visibility, created_at) VALUES (?, ?, 'g', ?, 1)",
      [id, owner, historyVisibility],
    );
    for (final member in members) {
      await db.execute(
        'INSERT INTO social_members(conversation_id, account_id, joined_at, '
        'first_visible_seq) VALUES (?, ?, 1, 1)',
        [id, member],
      );
    }
  }

  Future<void> openDirect(String a, String b, String id) async {
    final pair = a.compareTo(b) < 0 ? [a, b] : [b, a];
    await db.execute(
      'INSERT INTO direct_conversations(id, account_low, account_high, '
      'created_at) VALUES (?, ?, ?, 1)',
      [id, ...pair],
    );
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('my-attachments-');
    db = await SqliteDatabase.open(
      '${dir.path}/host.sqlite',
      migrations: defaultMigrationPlan(),
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i));
    clock = FakeClock(DateTime.utc(2026, 12, 21, 2));
    audit = SqliteAuditLog(db);
    refs = ContentReferenceService(database: db, cipher: cipher, clock: clock);
    attachments = AttachmentService(
      database: db,
      cipher: cipher,
      mediaDir: '${dir.path}/media',
      clock: clock,
      diskSpace: _ampleDisk,
    )..references = refs;
    store = SqliteMessageStore(
      database: db,
      cipher: cipher,
      clock: clock,
      references: refs,
    );
    direct = PrivateConversations(db: db, clock: clock);
    conversations = ConversationService(
      database: db,
      clock: clock,
      cipher: cipher,
      headSeq: store.headSeqInTransaction,
      accountExists: (tx, id) async => (await tx.query(
        'SELECT id FROM account WHERE id = ? AND disabled = 0',
        [id],
      )).isNotEmpty,
    );
    membership = CombinedMembership(
      db: db,
      group: conversations,
      direct: direct,
      groupHistoryInTransaction: conversations.firstVisibleSeqInTransaction,
      groupPostingHistoryInTransaction:
          conversations.firstVisibleSeqInTransaction,
    );
    moments = MomentService(
      database: db,
      cipher: cipher,
      clock: clock,
      references: refs,
      writeAudit: SqliteAuditLog.recordInTransaction,
    );
    refs.configure(
      firstVisibleSeqInTransaction: membership.firstVisibleSeqInTransaction,
      canRead: membership.canRead,
      momentVisibleInTransaction: moments.visibleMomentInTransaction,
    );
    final mediaStorage = GroupMediaStorage(mediaDir: '${dir.path}/media');
    groupFiles = GroupFilesService(
      database: db,
      cipher: cipher,
      clock: clock,
      storage: mediaStorage,
      references: refs,
    );
    groupAlbum = GroupAlbumService(
      database: db,
      cipher: cipher,
      clock: clock,
      storage: mediaStorage,
      references: refs,
    );
    ownerFiles = AgentOwnerFileService(
      database: db,
      cipher: cipher,
      clock: clock,
      attachments: agentOwnerFileAttachmentPort(attachments),
      references: refs,
    );
    final services = HostServices()
      ..provide<MembershipCheck>(membership, owner: 'test')
      ..provide<HistoryMembershipCheck>(membership, owner: 'test')
      ..provide<AuditLog>(audit, owner: 'test');
    messagesModule = MessagesModule(
      store: store,
      attachments: attachments,
      references: refs,
      clock: clock,
    );
    await messagesModule.configure(services);
    myAttachments = MyAttachmentsService(
      references: refs,
      database: db,
      cipher: cipher,
      clock: clock,
      audit: audit,
      revokeMessage:
          ({
            required String accountId,
            required String conversationId,
            required String sourceId,
            required int expectedRevision,
          }) async {
            final result = await messagesModule.recallMessage(
              accountId: accountId,
              conversationId: conversationId,
              messageId: sourceId,
              expectedRefRevision: expectedRevision,
            );
            if (result.isErr) return Err<void>(result.failureOrNull!);
            return const Ok<void>(null);
          },
      revokeGroupFile:
          ({
            required String accountId,
            required String conversationId,
            required String sourceId,
            required int expectedRevision,
          }) async {
            final result = await groupFiles.delete(
              actorAccountId: accountId,
              conversationId: conversationId,
              fileId: sourceId,
              expectedRefRevision: expectedRevision,
            );
            if (result.isErr) return Err<void>(result.failureOrNull!);
            return const Ok<void>(null);
          },
      revokeGroupAlbum:
          ({
            required String accountId,
            required String conversationId,
            required String sourceId,
            required int expectedRevision,
          }) async {
            final result = await groupAlbum.delete(
              actorAccountId: accountId,
              conversationId: conversationId,
              itemId: sourceId,
              expectedRefRevision: expectedRevision,
            );
            if (result.isErr) return Err<void>(result.failureOrNull!);
            return const Ok<void>(null);
          },
      revokeMoment:
          ({
            required String accountId,
            required String momentId,
            required int expectedRevision,
          }) => moments.deleteMoment(
            actorAccountId: accountId,
            momentId: momentId,
            expectedRefRevision: expectedRevision,
          ),
    );
    final attachmentsModule = AttachmentsModule(
      attachments: attachments,
      references: refs,
      downloads: ContentDownloadService(
        references: refs,
        mediaDir: '${dir.path}/media',
      ),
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
    );
    for (final account in [alice, bob, carol, dave]) {
      await seedAccount(account);
    }
  });

  tearDown(() async {
    cipher.dispose();
    await db.close();
    await dir.delete(recursive: true);
  });

  Future<HostResponse> get(
    String account,
    String path, {
    Map<String, String> query = const {},
  }) => pipeline.handle(
    HostRequest(
      method: 'GET',
      path: path,
      query: query,
      headers: {'test-account': account},
    ),
  );

  Future<HostResponse> sendJson(
    String method,
    String path,
    String account, {
    Object? body,
    Map<String, String> query = const {},
  }) => pipeline.handle(
    HostRequest(
      method: method,
      path: path,
      query: query,
      headers: {'test-account': account},
      body: body,
    ),
  );

  Future<String> upload({
    required String owner,
    required String? conversationId,
    String kind = 'file',
    String mime = 'text/plain',
    String text = 'file-bytes',
  }) async {
    final bytes = utf8.encode(text);
    final initiated = await attachments.initiateUpload(
      ownerAccountId: owner,
      mime: mime,
      size: bytes.length,
      kind: kind,
      conversationId: conversationId,
    );
    expect(initiated.isOk, isTrue);
    final uploadId = initiated.value['uploadId']! as String;
    final chunk = await attachments.uploadChunk(
      ownerAccountId: owner,
      uploadId: uploadId,
      index: 0,
      bytes: bytes,
    );
    expect(chunk.isOk, isTrue);
    final completed = await attachments.completeUpload(
      ownerAccountId: owner,
      uploadId: uploadId,
    );
    expect(completed.isOk, isTrue);
    return completed.value['id']! as String;
  }

  Future<String> send({
    required String conversationId,
    required String senderId,
    required String attachmentId,
    String kind = 'file',
    required String clientMsgId,
    Map<String, Object?> extra = const {},
  }) async {
    final result = await store.append(
      conversationId: conversationId,
      senderId: senderId,
      clientMsgId: clientMsgId,
      kind: MessageKind.tryParse(kind)!,
      body: {'attachmentId': attachmentId, ...extra},
    );
    expect(result.isOk, isTrue);
    return result.value.message.messageId;
  }

  Future<Map<String, Object?>> listPage(
    String account, {
    Map<String, String> query = const {},
    int expectedStatus = 200,
  }) async {
    final response = await get(account, Routes.myAttachments, query: query);
    expect(response.status, expectedStatus);
    expect(response.headers['cache-control'], 'no-store');
    expect(response.headers['x-content-type-options'], 'nosniff');
    if (expectedStatus != 200) return const {};
    return (response.json! as Map).cast<String, Object?>();
  }

  Future<List<Map<String, Object?>>> listItems(
    String account, {
    Map<String, String> query = const {},
  }) async {
    final page = await listPage(account, query: query);
    return (page['items'] as List).cast<Map<String, Object?>>();
  }

  Future<HostResponse> revoke(
    String account,
    String refId,
    int expectedRevision,
  ) => sendJson(
    'POST',
    Routes.contentReferenceRevoke.replaceFirst('{refId}', refId),
    account,
    body: {'expectedRevision': expectedRevision},
  );

  Future<HostResponse> hide(
    String account,
    String refId,
    bool hidden,
  ) => sendJson(
    'PUT',
    Routes.contentReferenceHidden.replaceFirst('{refId}', refId),
    account,
    body: {'hidden': hidden},
  );

  test(
    'same-microsecond keyset paging, cursor binding, filters and hide isolation',
    () async {
      await createGroup(id: 'g-list');
      // Four references of three source kinds, all created at the same instant.
      final m1 = await upload(owner: alice, conversationId: 'g-list');
      final msg1 = await send(
        conversationId: 'g-list',
        senderId: alice,
        attachmentId: m1,
        clientMsgId: 'm1',
        extra: {'name': 'one.txt'},
      );
      final m2 = await upload(
        owner: alice,
        conversationId: 'g-list',
        kind: 'image',
        mime: 'image/png',
      );
      final msg2 = await send(
        conversationId: 'g-list',
        senderId: alice,
        attachmentId: m2,
        kind: 'image',
        clientMsgId: 'm2',
        extra: {'name': 'two.png'},
      );
      final gf = await upload(owner: alice, conversationId: 'g-list');
      final gfItem = await groupFiles.register(
        actorAccountId: alice,
        conversationId: 'g-list',
        attachmentId: gf,
        name: 'shared.txt',
      );
      expect(gfItem.isOk, isTrue);
      final albumAttachment = await upload(
        owner: alice,
        conversationId: 'g-list',
        kind: 'image',
        mime: 'image/png',
      );
      final albumItem = await groupAlbum.register(
        actorAccountId: alice,
        conversationId: 'g-list',
        attachmentId: albumAttachment,
        caption: 'photo',
      );
      expect(albumItem.isOk, isTrue);
      final expectedEntries = <({String kind, String refId})>[
        (
          kind: ContentRefKind.message,
          refId: ContentReferenceService.refIdFor(
            ContentRefKind.message,
            msg1,
            'attachment',
          ),
        ),
        (
          kind: ContentRefKind.message,
          refId: ContentReferenceService.refIdFor(
            ContentRefKind.message,
            msg2,
            'attachment',
          ),
        ),
        (
          kind: ContentRefKind.groupFile,
          refId: ContentReferenceService.refIdFor(
            ContentRefKind.groupFile,
            gfItem.value.id,
            'content',
          ),
        ),
        (
          kind: ContentRefKind.groupAlbum,
          refId: ContentReferenceService.refIdFor(
            ContentRefKind.groupAlbum,
            albumItem.value.id,
            'content',
          ),
        ),
      ]..sort((a, b) {
        final byKind = b.kind.compareTo(a.kind);
        return byKind != 0 ? byKind : b.refId.compareTo(a.refId);
      });
      final expected = expectedEntries.map((e) => e.refId).toList();
      // Sanity: all rows share one created_at_us value.
      final usRows = await db.query(
        'SELECT DISTINCT created_at_us FROM content_refs',
      );
      expect(usRows, hasLength(1));

      final first = await listPage(alice, query: {'limit': '2'});
      final firstItems = (first['items'] as List)
          .cast<Map<String, Object?>>();
      expect(firstItems.map((i) => i['refId']), expected.sublist(0, 2));
      final cursor = first['nextCursor'];
      expect(cursor, isA<String>());
      final cursorText = cursor! as String;
      final second = await listPage(
        alice,
        query: {'limit': '2', 'cursor': cursorText},
      );
      final secondItems = (second['items'] as List)
          .cast<Map<String, Object?>>();
      expect(secondItems.map((i) => i['refId']), expected.sublist(2, 4));
      expect(second['nextCursor'], isNull);
      final all = await listItems(alice, query: {'limit': '10'});
      expect(all, hasLength(4));
      expect(all.map((i) => i['refId']).toSet(), expected.toSet());
      // Item shape contains only safe metadata and never paths/digests/text.
      expect(all.first.keys.toSet(), {
        'refId',
        'sourceKind',
        'sourceId',
        'slot',
        'scopeId',
        'attachmentId',
        'kind',
        'mime',
        'size',
        'revision',
        'contentVersion',
        'createdAt',
      });
      expect(jsonEncode(all), isNot(contains('rel_path')));
      expect(jsonEncode(all), isNot(contains('sha256')));

      // Cursor bound to account and filter.
      expect(
        (await get(
          bob,
          Routes.myAttachments,
          query: {'limit': '2', 'cursor': cursorText},
        )).status,
        400,
      );
      expect(
        (await get(
          alice,
          Routes.myAttachments,
          query: {
            'limit': '2',
            'cursor': cursorText,
            'sourceKind': ContentRefKind.message,
          },
        )).status,
        400,
      );
      expect(
        (await get(
          alice,
          Routes.myAttachments,
          query: {'limit': '2', 'cursor': '${cursorText}x'},
        )).status,
        400,
      );
      final filtered = await listItems(
        alice,
        query: {'sourceKind': ContentRefKind.message, 'limit': '10'},
      );
      expect(filtered, hasLength(2));
      expect(
        filtered.every((i) => i['sourceKind'] == ContentRefKind.message),
        isTrue,
      );
      final scoped = await listItems(
        alice,
        query: {'conversationId': 'g-list', 'limit': '10'},
      );
      expect(scoped, hasLength(4));
      final elsewhere = await listItems(
        alice,
        query: {'conversationId': 'g-none', 'limit': '10'},
      );
      expect(elsewhere, isEmpty);
      expect(
        (await get(
          alice,
          Routes.myAttachments,
          query: {'sourceKind': 'bogus'},
        )).status,
        400,
      );
      expect(
        (await get(alice, Routes.myAttachments, query: {'extra': '1'})).status,
        400,
      );

      // Hide only affects the caller's own list; other members still see it.
      final gfRef = ContentReferenceService.refIdFor(
        ContentRefKind.groupFile,
        gfItem.value.id,
        'content',
      );
      final hidden = await hide(bob, gfRef, true);
      expect(hidden.status, 200);
      expect((hidden.json! as Map)['hidden'], isTrue);
      final bobAfterHide = await listItems(bob, query: {'limit': '10'});
      expect(bobAfterHide.map((i) => i['refId']), isNot(contains(gfRef)));
      expect(bobAfterHide, hasLength(3));
      final aliceAfterHide = await listItems(alice, query: {'limit': '10'});
      expect(aliceAfterHide.map((i) => i['refId']), contains(gfRef));
      expect(aliceAfterHide, hasLength(4));
      // Idempotent hide and explicit restore.
      expect((await hide(bob, gfRef, true)).status, 200);
      expect((await hide(bob, gfRef, false)).status, 200);
      expect(
        (await listItems(bob, query: {'limit': '10'})).map((i) => i['refId']),
        contains(gfRef),
      );

      // Hiding a reference the caller cannot read is a uniform 404.
      await createGroup(
        id: 'g-private',
        owner: alice,
        members: const [alice],
      );
      final privateAttachment = await upload(
        owner: alice,
        conversationId: 'g-private',
      );
      final privateFile = await groupFiles.register(
        actorAccountId: alice,
        conversationId: 'g-private',
        attachmentId: privateAttachment,
        name: 'private.txt',
      );
      expect(privateFile.isOk, isTrue);
      final privateRef = ContentReferenceService.refIdFor(
        ContentRefKind.groupFile,
        privateFile.value.id,
        'content',
      );
      expect((await hide(bob, privateRef, true)).status, 404);

      // Hidden binds to the revision: editing the message slot to a new
      // attachment bumps the revision and makes the new version visible.
      final msg1Ref = ContentReferenceService.refIdFor(
        ContentRefKind.message,
        msg1,
        'attachment',
      );
      expect((await hide(bob, msg1Ref, true)).status, 200);
      expect(
        (await listItems(bob, query: {'limit': '10'})).map((i) => i['refId']),
        isNot(contains(msg1Ref)),
      );
      final replacement = await upload(owner: alice, conversationId: 'g-list');
      clock.advance(const Duration(seconds: 5));
      final edited = await store.edit(
        conversationId: 'g-list',
        messageId: msg1,
        senderId: alice,
        body: {'attachmentId': replacement, 'name': 'one-v2.txt'},
      );
      expect(edited.isOk, isTrue);
      final bobAfterEdit = await listItems(bob, query: {'limit': '10'});
      final restored = bobAfterEdit.where((i) => i['refId'] == msg1Ref).toList();
      expect(restored, hasLength(1));
      expect(restored.single['revision'], 2);
      expect(restored.single['attachmentId'], replacement);
    },
  );

  test(
    'single-reference revoke keeps shared attachment and other group usable',
    () async {
      await createGroup(id: 'ga', members: const [alice, bob]);
      await createGroup(id: 'gb', members: const [alice, bob]);
      final shared = await upload(owner: alice, conversationId: 'ga');
      final messageId = await send(
        conversationId: 'ga',
        senderId: alice,
        attachmentId: shared,
        clientMsgId: 'shared-msg',
        extra: {'name': 'shared.txt'},
      );
      final gf = await groupFiles.register(
        actorAccountId: alice,
        conversationId: 'ga',
        attachmentId: shared,
        name: 'shared.txt',
      );
      expect(gf.isOk, isTrue);
      final messageRef = ContentReferenceService.refIdFor(
        ContentRefKind.message,
        messageId,
        'attachment',
      );
      final gfRef = ContentReferenceService.refIdFor(
        ContentRefKind.groupFile,
        gf.value.id,
        'content',
      );
      // Same attachment object, two legitimate references.
      final before = await listItems(alice, query: {'limit': '10'});
      expect(before, hasLength(2));
      expect(before.map((i) => i['attachmentId']).toSet(), {shared});
      expect(before.map((i) => i['refId']).toSet(), {messageRef, gfRef});

      // Non-owner member cannot revoke another member's references.
      expect((await revoke(bob, gfRef, 1)).status, 403);
      expect((await revoke(bob, messageRef, 1)).status, 403);
      // Unknown reference is 404; bad body / stale revision fail cleanly.
      expect(
        (await revoke(alice, 'ref_unknown', 1)).status,
        404,
      );
      expect((await revoke(alice, gfRef, 2)).status, 409);
      expect(
        (await sendJson(
          'POST',
          Routes.contentReferenceRevoke.replaceFirst('{refId}', gfRef),
          alice,
          body: {'expectedRevision': '1'},
        )).status,
        400,
      );
      expect(
        (await sendJson(
          'POST',
          Routes.contentReferenceRevoke.replaceFirst('{refId}', gfRef),
          alice,
          body: {},
        )).status,
        400,
      );

      // Revoke the group-file reference only.
      final revokedFile = await revoke(alice, gfRef, 1);
      expect(revokedFile.status, 200);
      final fileJson = (revokedFile.json! as Map).cast<String, Object?>();
      expect(fileJson['state'], ContentRefState.deleted);
      expect(fileJson['revision'], 2);
      expect(fileJson['sourceKind'], ContentRefKind.groupFile);
      // Attachment row and bytes remain; the message reference stays readable.
      final rows = await db.query(
        'SELECT rel_path FROM attachments WHERE id = ?',
        [shared],
      );
      expect(rows, hasLength(1));
      expect(
        await File('${dir.path}/media/${rows.single['rel_path']}').exists(),
        isTrue,
      );
      expect(
        (await get(alice, '/api/v1/content-refs/$messageRef')).status,
        200,
      );
      expect((await get(alice, '/api/v1/content-refs/$gfRef')).status, 404);
      final afterFileRevoke = await listItems(
        alice,
        query: {'limit': '10'},
      );
      expect(afterFileRevoke.map((i) => i['refId']), [messageRef]);
      // Other members still see the remaining message reference.
      expect(
        (await listItems(bob, query: {'limit': '10'})).map((i) => i['refId']),
        [messageRef],
      );

      // Revoke the remaining message reference through message recall.
      final revokedMessage = await revoke(alice, messageRef, 1);
      expect(revokedMessage.status, 200);
      final msgJson = (revokedMessage.json! as Map).cast<String, Object?>();
      expect(msgJson['state'], ContentRefState.revoked);
      expect(msgJson['revision'], 2);
      expect(await listItems(alice, query: {'limit': '10'}), isEmpty);
      expect(await listItems(bob, query: {'limit': '10'}), isEmpty);
      expect(
        (await get(alice, '/api/v1/content-refs/$messageRef')).status,
        404,
      );
      // Physical bytes still exist for A4 reclamation.
      final rowsAfter = await db.query(
        'SELECT rel_path FROM attachments WHERE id = ?',
        [shared],
      );
      expect(rowsAfter, hasLength(1));
      expect(
        await File('${dir.path}/media/${rowsAfter.single['rel_path']}').exists(),
        isTrue,
      );
      final messageRows = await db.query(
        'SELECT recalled_at FROM messages WHERE message_id = ?',
        [messageId],
      );
      expect(messageRows.single['recalled_at'], isNotNull);

      // Same content in two groups: revoking one group's reference leaves the
      // other group's copy visible and downloadable.
      final gaCopy = await upload(
        owner: alice,
        conversationId: 'ga',
        text: 'same-content',
      );
      final gbCopy = await upload(
        owner: alice,
        conversationId: 'gb',
        text: 'same-content',
      );
      final gaFile = await groupFiles.register(
        actorAccountId: alice,
        conversationId: 'ga',
        attachmentId: gaCopy,
        name: 'copy.txt',
      );
      final gbFile = await groupFiles.register(
        actorAccountId: alice,
        conversationId: 'gb',
        attachmentId: gbCopy,
        name: 'copy.txt',
      );
      expect(gaFile.isOk && gbFile.isOk, isTrue);
      final gaRef = ContentReferenceService.refIdFor(
        ContentRefKind.groupFile,
        gaFile.value.id,
        'content',
      );
      final gbRef = ContentReferenceService.refIdFor(
        ContentRefKind.groupFile,
        gbFile.value.id,
        'content',
      );
      expect((await revoke(alice, gaRef, 1)).status, 200);
      expect((await get(alice, '/api/v1/content-refs/$gaRef')).status, 404);
      expect((await get(alice, '/api/v1/content-refs/$gbRef')).status, 200);
      expect(
        (await listItems(bob, query: {'conversationId': 'gb', 'limit': '10'}))
            .map((i) => i['refId']),
        [gbRef],
      );

      // Unexpected revision after a source change returns conflict; the new
      // revision succeeds.
      final msg2Attachment = await upload(owner: alice, conversationId: 'ga');
      final msg2 = await send(
        conversationId: 'ga',
        senderId: alice,
        attachmentId: msg2Attachment,
        clientMsgId: 'conflict-msg',
        extra: {'name': 'old.txt'},
      );
      final msg2Ref = ContentReferenceService.refIdFor(
        ContentRefKind.message,
        msg2,
        'attachment',
      );
      final newAttachment = await upload(owner: alice, conversationId: 'ga');
      clock.advance(const Duration(seconds: 5));
      expect(
        (await store.edit(
          conversationId: 'ga',
          messageId: msg2,
          senderId: alice,
          body: {'attachmentId': newAttachment, 'name': 'new.txt'},
        )).isOk,
        isTrue,
      );
      expect((await revoke(alice, msg2Ref, 1)).status, 409);
      final retried = await revoke(alice, msg2Ref, 2);
      expect(retried.status, 200);
      expect((retried.json! as Map)['revision'], 3);

      // Audit only carries ids and state, never file content.
      final audits = await audit.forTarget('content_ref', gaRef);
      expect(audits, isNotEmpty);
      expect(audits.single.action, 'content_ref.revoke');
      expect(jsonEncode(audits.single.meta), isNot(contains('same-content')));
    },
  );

  test(
    'generated image and agent artifact revoke are owner-only and keep bytes',
    () async {
      // Generated image (owner-only) at the same clock instant.
      final generatedAttachment = await upload(
        owner: alice,
        conversationId: 'gen-conv',
        kind: 'image',
        mime: 'image/png',
        text: 'generated-image-bytes',
      );
      await db.transaction((tx) async {
        await tx.execute(
          'INSERT INTO image_generations(id, owner_id, ai_profile_id, '
          "ai_account_id, request_id, request_payload, status, usage_day, "
          "provider_id, model, attachment_id, created_at) "
          "VALUES (?, ?, 'profile-1', ?, 'req-1', '{}', 'generating', '2026-12-21', "
          "'provider', 'model', NULL, '2026-12-21T00:00:00Z')",
          ['gen-1', alice, alice],
        );
        await tx.execute(
          "UPDATE image_generations SET status = 'completed', attachment_id = ? "
          "WHERE id = 'gen-1'",
          [generatedAttachment],
        );
        await refs.putRefInTransaction(
          tx,
          sourceKind: ContentRefKind.generatedImage,
          sourceId: 'gen-1',
          slot: 'content',
          attachmentId: generatedAttachment,
          scopeId: alice,
        );
      });
      final genRef = ContentReferenceService.refIdFor(
        ContentRefKind.generatedImage,
        'gen-1',
        'content',
      );
      final aliceGen = await listItems(alice, query: {'limit': '10'});
      final genItem = aliceGen.singleWhere((i) => i['refId'] == genRef);
      expect(genItem['sourceAiId'], 'profile-1');
      expect(genItem['kind'], 'image');
      // Other accounts cannot see or revoke it.
      expect(await listItems(bob, query: {'limit': '10'}), isEmpty);
      expect((await revoke(bob, genRef, 1)).status, 404);
      final genRevoked = await revoke(alice, genRef, 1);
      expect(genRevoked.status, 200);
      final genJson = (genRevoked.json! as Map).cast<String, Object?>();
      expect(genJson['state'], ContentRefState.revoked);
      expect(genJson['revision'], 2);
      expect(await listItems(alice, query: {'limit': '10'}), isEmpty);
      final genRows = await db.query(
        'SELECT rel_path FROM attachments WHERE id = ?',
        [generatedAttachment],
      );
      expect(genRows, hasLength(1));
      expect(
        await File(
          '${dir.path}/media/${genRows.single['rel_path']}',
        ).exists(),
        isTrue,
      );

      // Agent artifact: owner-only; removing the artifact reference removes the
      // owner_files row but keeps the attachment object/bytes untouched.
      final saved = await ownerFiles.save(
        ownerId: alice,
        runId: 'run-1',
        idempotencyKey: 'artifact-1',
        name: 'report.txt',
        mime: 'text/plain',
        content: utf8.encode('agent artifact body'),
      );
      expect(saved.isOk, isTrue);
      final artifactAttachment = saved.value.attachmentId;
      final artifactRef = ContentReferenceService.refIdFor(
        ContentRefKind.agentArtifact,
        artifactAttachment,
        'content',
      );
      final withArtifact = await listItems(alice, query: {'limit': '10'});
      expect(withArtifact.map((i) => i['refId']), contains(artifactRef));
      expect(await listItems(bob, query: {'limit': '10'}), isEmpty);
      expect((await revoke(bob, artifactRef, 1)).status, 404);
      final artifactRevoked = await revoke(alice, artifactRef, 1);
      expect(artifactRevoked.status, 200);
      final artifactJson = (artifactRevoked.json! as Map).cast<String, Object?>();
      expect(artifactJson['state'], ContentRefState.deleted);
      expect(await listItems(alice, query: {'limit': '10'}), isEmpty);
      final ownerRows = await db.query(
        'SELECT 1 FROM owner_files WHERE owner_id = ? AND attachment_id = ?',
        [alice, artifactAttachment],
      );
      expect(ownerRows, isEmpty);
      final artifactRows = await db.query(
        'SELECT rel_path FROM attachments WHERE id = ?',
        [artifactAttachment],
      );
      expect(artifactRows, hasLength(1));
      expect(
        await File(
          '${dir.path}/media/${artifactRows.single['rel_path']}',
        ).exists(),
        isTrue,
      );
    },
  );

  test(
    'group album, moment and membership changes follow source rules',
    () async {
      await createGroup(id: 'g-mix', members: const [alice, bob, carol]);
      // Group album item uploaded by bob: alice (owner) and bob (uploader) may
      // revoke; carol may see it but not revoke it.
      final image = await upload(
        owner: bob,
        conversationId: 'g-mix',
        kind: 'image',
        mime: 'image/png',
        text: 'album-image',
      );
      final albumItem = await groupAlbum.register(
        actorAccountId: bob,
        conversationId: 'g-mix',
        attachmentId: image,
        caption: 'photo',
      );
      expect(albumItem.isOk, isTrue);
      final albumRef = ContentReferenceService.refIdFor(
        ContentRefKind.groupAlbum,
        albumItem.value.id,
        'content',
      );
      expect(
        (await listItems(carol, query: {'limit': '10'})).map((i) => i['refId']),
        contains(albumRef),
      );
      expect((await revoke(carol, albumRef, 1)).status, 403);
      // Bob leaves the group: the reference disappears from Bob's list and
      // carol still sees it.
      await db.execute(
        'DELETE FROM social_members WHERE conversation_id = ? AND account_id = ?',
        ['g-mix', bob],
      );
      expect(await listItems(bob, query: {'limit': '10'}), isEmpty);
      expect(
        (await listItems(carol, query: {'limit': '10'})).map((i) => i['refId']),
        contains(albumRef),
      );
      // Rejoining later (joined-at floor after the item) does not resurrect the
      // older item; because bob is no longer the uploader and did not rejoin
      // before creation, even the source owner check sees no access.
      await db.execute(
        'INSERT INTO social_members(conversation_id, account_id, joined_at, '
        'first_visible_seq) VALUES (?, ?, ?, 1)',
        ['g-mix', bob, clock.now().toUtc().millisecondsSinceEpoch + 1000],
      );
      expect(await listItems(bob, query: {'limit': '10'}), isEmpty);
      expect((await revoke(bob, albumRef, 1)).status, 404);
      // Account switch: alice succeeds as group owner.
      expect((await listItems(alice, query: {'limit': '10'}))
          .map((i) => i['refId']), contains(albumRef));
      expect((await revoke(alice, albumRef, 1)).status, 200);
      expect(
        (await listItems(carol, query: {'limit': '10'})).map((i) => i['refId']),
        isNot(contains(albumRef)),
      );
      final imageRows = await db.query(
        'SELECT rel_path FROM attachments WHERE id = ?',
        [image],
      );
      expect(imageRows, hasLength(1));

      // Moment reference (AI-authored generated moment): friends can read it,
      // but the source rule only lets the human author delete their own
      // moments, so a friend cannot revoke it through this entry.
      await seedAccount(aiAccount, kind: 'ai');
      await db.execute(
        'INSERT INTO ai_operator(ai_id, operator_id) VALUES (?, ?)',
        [aiAccount, alice],
      );
      await seedFriendship(carol, aiAccount);
      final momentImage = await upload(
        owner: aiAccount,
        conversationId: 'moment-none',
        kind: 'image',
        mime: 'image/png',
        text: 'moment-image',
      );
      final published = await db.transaction((tx) async {
        return moments.publishGeneratedInTransaction(
          tx,
          ownerAccountId: alice,
          aiAccountId: aiAccount,
          text: 'generated moment',
          visibility: 'friends',
          attachmentId: momentImage,
          generationId: 'gen-moment',
        );
      });
      expect(published.isOk, isTrue);
      final momentId = published.value['id'] as String;
      final momentRef = ContentReferenceService.refIdFor(
        ContentRefKind.moment,
        momentId,
        'content',
      );
      expect(
        (await listItems(carol, query: {'limit': '10'})).map((i) => i['refId']),
        contains(momentRef),
      );
      expect((await revoke(carol, momentRef, 1)).status, 404);
      final momentRows = await db.query(
        'SELECT attachment_id FROM moments WHERE id = ?',
        [momentId],
      );
      expect(momentRows, hasLength(1));
    },
  );

  test('direct conversation references are visible to both members only', () async {
    await openDirect(alice, bob, 'direct-ab');
    await seedFriendship(alice, bob);
    final attachment = await upload(owner: bob, conversationId: 'direct-ab');
    final messageId = await send(
      conversationId: 'direct-ab',
      senderId: bob,
      attachmentId: attachment,
      clientMsgId: 'direct-msg',
      extra: {'name': 'dm.txt'},
    );
    final refId = ContentReferenceService.refIdFor(
      ContentRefKind.message,
      messageId,
      'attachment',
    );
    expect(
      (await listItems(alice, query: {'limit': '10'})).map((i) => i['refId']),
      [refId],
    );
    expect(
      (await listItems(bob, query: {'limit': '10'})).map((i) => i['refId']),
      [refId],
    );
    expect(await listItems(carol, query: {'limit': '10'}), isEmpty);
    // Alice sees Bob's attachment but only Bob (sender) may revoke it.
    expect((await revoke(alice, refId, 1)).status, 403);
    expect((await revoke(bob, refId, 1)).status, 200);
  });

  test('migration 1329 backfills microsecond ordering key and index', () async {
    final path = '${dir.path}/migration-only.sqlite';
    final before = await SqliteDatabase.open(
      path,
      migrations: defaultMigrationPlan()
          .where((m) => m.version < 1329)
          .toList(),
    );
    for (final (refId, createdAt) in [
      ('ref_older', '2026-12-21T02:00:00.123Z'),
      ('ref_newer', '2026-12-21T02:00:00.123001Z'),
    ]) {
      await before.execute(
        'INSERT INTO content_refs(ref_id, source_kind, source_id, slot, '
        'attachment_id, scope_id, revision, state, created_at, updated_at) '
        'VALUES (?, ?, ?, ?, ?, ?, 1, ?, ?, ?)',
        [
          refId,
          ContentRefKind.message,
          'source-$refId',
          'attachment',
          'attachment-$refId',
          'conv-1',
          ContentRefState.active,
          createdAt,
          createdAt,
        ],
      );
    }
    await before.close();

    final after = await SqliteDatabase.open(
      path,
      migrations: defaultMigrationPlan(),
    );
    final rows = await after.query(
      'SELECT ref_id, created_at_us FROM content_refs '
      'ORDER BY created_at_us DESC, source_kind DESC, ref_id DESC',
    );
    expect(rows.map((r) => r['ref_id']), ['ref_newer', 'ref_older']);
    final olderUs = rows[1]['created_at_us'] as int;
    final newerUs = rows[0]['created_at_us'] as int;
    expect(newerUs - olderUs, 1);
    // Text sorting would invert these two rows; the integer key does not.
    expect(
      '2026-12-21T02:00:00.123001Z'.compareTo('2026-12-21T02:00:00.123Z'),
      lessThan(0),
    );
    expect(
      await after.query(
        "SELECT name FROM sqlite_master WHERE type='index' "
        "AND name='idx_content_refs_page'",
      ),
      hasLength(1),
    );
    expect(
      await after.query(
        "SELECT name FROM sqlite_master WHERE type='table' "
        "AND name='content_ref_hidden'",
      ),
      hasLength(1),
    );
    await after.close();
  });
}
