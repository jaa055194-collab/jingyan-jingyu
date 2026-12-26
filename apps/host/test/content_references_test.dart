import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/owner_files/agent_owner_files.dart';
import 'package:jingyu_host/src/composition/agent_owner_file_ports.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/messages/attachments.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/moments/moments_service.dart';
import 'package:jingyu_host/src/references/content_references.dart';
import 'package:jingyu_host/src/social/combined_membership.dart';
import 'package:jingyu_host/src/social/conversation_service.dart';
import 'package:jingyu_host/src/social/group_tools/group_files_service.dart';
import 'package:jingyu_host/src/social/group_tools/group_album_service.dart';
import 'package:jingyu_host/src/social/group_tools/group_media_storage.dart';
import 'package:jingyu_host/src/social/private_conversations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/sqlite_audit_log.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

Future<({int freeBytes, int totalBytes})> _ampleDisk() async =>
    (freeBytes: 1 << 40, totalBytes: 1 << 40);

void main() {
  late Directory dir;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late ContentReferenceService refs;
  late AttachmentService attachments;
  late SqliteMessageStore store;
  late CombinedMembership membership;
  late MomentService moments;
  late ConversationService conversations;
  late PrivateConversations direct;
  late AgentOwnerFileService ownerFiles;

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

  Future<String> createGroup({
    String owner = alice,
    String id = 'group-1',
    String historyVisibility = 'joined',
    List<String> members = const [],
    DateTime? joinedAt,
  }) async {
    await db.execute(
      'INSERT INTO social_conversations(id, owner_account_id, name, '
      "history_visibility, created_at) VALUES (?, ?, 'group', ?, 1)",
      [id, owner, historyVisibility],
    );
    for (final member in members) {
      await db.execute(
        'INSERT INTO social_members(conversation_id, account_id, joined_at, '
        'first_visible_seq) VALUES (?, ?, ?, 1)',
        [id, member, (joinedAt ?? DateTime.utc(2026, 1)).millisecondsSinceEpoch],
      );
    }
    return id;
  }

  Future<String> openDirect(String a, String b, String id) async {
    final pair = a.compareTo(b) < 0 ? [a, b] : [b, a];
    await db.execute(
      'INSERT INTO direct_conversations(id, account_low, account_high, created_at) '
      'VALUES (?, ?, ?, 1)',
      [id, ...pair],
    );
    return id;
  }

  /// Full-schema fixture: real SQLite, real membership/moment policy, real
  /// attachment storage. Production write paths maintain `content_refs`.
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('content-refs-');
    db = await SqliteDatabase.open(
      '${dir.path}/host.sqlite',
      migrations: defaultMigrationPlan(),
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i));
    clock = FakeClock(DateTime.utc(2026, 12, 1, 8));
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
    ownerFiles = AgentOwnerFileService(
      database: db,
      cipher: cipher,
      clock: clock,
      attachments: agentOwnerFileAttachmentPort(attachments),
      references: refs,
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

  Future<String> upload({
    required String owner,
    required String conversationId,
    String kind = 'image',
    String mime = 'image/png',
    String text = 'image-bytes',
  }) async {
    final bytes = utf8.encode(text);
    final initiated = await attachments.initiateUpload(
      ownerAccountId: owner,
      mime: mime,
      size: bytes.length,
      kind: kind,
      conversationId: conversationId,
    );
    if (initiated.isErr) {
      throw StateError('upload setup failed: ${initiated.failureOrNull}');
    }
    final uploadId = initiated.value['uploadId']! as String;
    await attachments.uploadChunk(
      ownerAccountId: owner,
      uploadId: uploadId,
      index: 0,
      bytes: bytes,
    );
    final completed = await attachments.completeUpload(
      ownerAccountId: owner,
      uploadId: uploadId,
      expectedSha256: null,
    );
    if (completed.isErr) {
      throw StateError('upload completion failed: ${completed.failureOrNull}');
    }
    return completed.value['id']! as String;
  }

  Future<String> sendImage({
    required String conversationId,
    required String senderId,
    required String attachmentId,
    String clientMsgId = 'msg-1',
    String kind = 'image',
  }) async {
    final appended = await store.append(
      conversationId: conversationId,
      senderId: senderId,
      clientMsgId: clientMsgId,
      kind: MessageKind.tryParse(kind)!,
      body: {'attachmentId': attachmentId},
    );
    if (appended.isErr) {
      throw StateError('append failed: ${appended.failureOrNull}');
    }
    return appended.value.message.messageId;
  }

  test('message append writes a nine-field active reference atomically', () async {
    await createGroup(
      id: 'group-a',
      owner: alice,
      members: [alice, bob, carol],
    );
    final attachmentId = await upload(owner: bob, conversationId: 'group-a');
    final messageId = await sendImage(
      conversationId: 'group-a',
      senderId: bob,
      attachmentId: attachmentId,
    );
    final refId = ContentReferenceService.refIdFor(
      ContentRefKind.message,
      messageId,
      'attachment',
    );
    final ref = await refs.decide(principal: bob, refId: refId);
    expect(ref.visible, isTrue);
    final resolved = ref.resolved!;
    expect(resolved.ref!.sourceKind, ContentRefKind.message);
    expect(resolved.ref!.sourceId, messageId);
    expect(resolved.ref!.slot, 'attachment');
    expect(resolved.ref!.attachmentId, attachmentId);
    expect(resolved.ref!.scopeId, 'group-a');
    expect(resolved.ref!.sourceSeq, 1);
    expect(resolved.ref!.revision, 1);
    expect(resolved.ref!.state, ContentRefState.active);
    expect(resolved.mime, 'image/png');
    expect(resolved.size, 'image-bytes'.length);

    // Deterministic refId, valid under validateId.
    expect(refId, ContentReferenceService.refIdFor('message', messageId, 'attachment'));
    expect(validateId(refId), refId);
    expect(
      (await refs.decide(principal: bob, refId: refId)).visible,
      isTrue,
    );
    expect(
      (await refs.decide(principal: dave, refId: refId)).reason,
      'not_member',
    );
    final receipt = await ContentRefVisibleContent(refs)
        .resolveVisibleRef(bob, refId, 'preview');
    expect(receipt.version, 1);
    expect(receipt.mime, 'image/png');
  });

  test('B-C private chat attachments are invisible to outsiders', () async {
    await openDirect(bob, carol, 'direct-bc');
    final attachmentId = await upload(owner: bob, conversationId: 'direct-bc');
    final messageId = await sendImage(
      conversationId: 'direct-bc',
      senderId: bob,
      attachmentId: attachmentId,
    );
    expect(
      (await refs.decideSource(
        principal: bob,
        sourceKind: ContentRefKind.message,
        sourceId: messageId,
        slot: 'attachment',
      )).visible,
      isTrue,
    );
    for (final outsider in [alice, dave]) {
      expect(
        (await refs.decideSource(
          principal: outsider,
          sourceKind: ContentRefKind.message,
          sourceId: messageId,
          slot: 'attachment',
        )).visible,
        isFalse,
      );
      expect(
        (await refs.resolveAttachment(
          principal: outsider,
          attachmentId: attachmentId,
        )).isErr,
        isTrue,
      );
    }
  });

  test('history floor, recall, edit and flash are excluded', () async {
    await createGroup(
      id: 'group-history',
      owner: alice,
      members: [alice],
      historyVisibility: 'joined',
    );
    // Member joins only from seq 50, so an early message is before his history.
    await db.execute(
      'INSERT INTO social_members(conversation_id, account_id, joined_at, '
      'first_visible_seq) VALUES (?, ?, ?, ?)',
      ['group-history', bob, clock.now().toUtc().millisecondsSinceEpoch, 50],
    );
    final attachmentId = await upload(
      owner: alice,
      conversationId: 'group-history',
    );
    final messageId = await sendImage(
      conversationId: 'group-history',
      senderId: alice,
      attachmentId: attachmentId,
    );
    expect(
      (await refs.decideSource(
        principal: alice,
        sourceKind: ContentRefKind.message,
        sourceId: messageId,
        slot: 'attachment',
      )).visible,
      isTrue,
    );
    expect(
      (await refs.decideSource(
        principal: bob,
        sourceKind: ContentRefKind.message,
        sourceId: messageId,
        slot: 'attachment',
      )).reason,
      'before_history',
    );

    final recalled = await store.recall(
      conversationId: 'group-history',
      messageId: messageId,
      senderId: alice,
    );
    expect(recalled.isOk, isTrue);
    expect(
      (await refs.decideSource(
        principal: alice,
        sourceKind: ContentRefKind.message,
        sourceId: messageId,
        slot: 'attachment',
      )).reason,
      'state:revoked',
    );
    expect(
      (await refs.resolveAttachment(
        principal: alice,
        attachmentId: attachmentId,
      )).isErr,
      isTrue,
    );

    // Flash messages never index a reference.
    final flashAttachment = await upload(
      owner: alice,
      conversationId: 'group-history',
    );
    await store.append(
      conversationId: 'group-history',
      senderId: alice,
      clientMsgId: 'flash-1',
      kind: MessageKind.flash,
      body: {'attachmentId': flashAttachment},
    );
    final flashRow = await db.query(
      'SELECT * FROM content_refs WHERE attachment_id = ?',
      [flashAttachment],
    );
    expect(flashRow, isEmpty);
  });

  test('editing a message replaces the slot content and bumps revision', () async {
    await createGroup(id: 'group-edit', owner: alice, members: [alice, bob]);
    final first = await upload(owner: bob, conversationId: 'group-edit');
    final messageId = await sendImage(
      conversationId: 'group-edit',
      senderId: bob,
      attachmentId: first,
    );
    final second = await upload(owner: bob, conversationId: 'group-edit');
    final edited = await store.edit(
      conversationId: 'group-edit',
      messageId: messageId,
      senderId: bob,
      body: {'attachmentId': second},
    );
    expect(edited.isOk, isTrue);
    final refId = ContentReferenceService.refIdFor(
      ContentRefKind.message,
      messageId,
      'attachment',
    );
    final decision = await refs.decide(principal: alice, refId: refId);
    expect(decision.visible, isTrue);
    expect(decision.resolved!.attachmentId, second);
    expect(decision.resolved!.ref!.revision, 2);
    expect(
      (await refs.resolveAttachment(principal: alice, attachmentId: first)).isErr,
      isTrue,
    );

    final cleared = await store.edit(
      conversationId: 'group-edit',
      messageId: messageId,
      senderId: bob,
      body: const {'text': 'no attachment now'},
    );
    expect(cleared.isOk, isTrue);
    expect(
      (await refs.decide(principal: alice, refId: refId)).reason,
      'state:superseded',
    );
  });

  test('group file and album references honor membership and joined-at floor', () async {
    await createGroup(
      id: 'group-media',
      owner: alice,
      members: [alice, bob],
      historyVisibility: 'joined',
    );
    final fileService = GroupFilesService(
      database: db,
      cipher: cipher,
      clock: clock,
      storage: GroupMediaStorage(mediaDir: '${dir.path}/media'),
      references: refs,
    );
    final fileId = await upload(
      owner: alice,
      conversationId: 'group-media',
      kind: 'file',
      mime: 'text/plain',
    );
    final registered = await fileService.register(
      actorAccountId: alice,
      conversationId: 'group-media',
      attachmentId: fileId,
      name: 'notes.txt',
    );
    expect(registered.isOk, isTrue);
    final sourceId = registered.value.id;
    expect(
      (await refs.decideSource(
        principal: bob,
        sourceKind: ContentRefKind.groupFile,
        sourceId: sourceId,
      )).visible,
      isTrue,
    );
    expect(
      (await refs.decideSource(
        principal: dave,
        sourceKind: ContentRefKind.groupFile,
        sourceId: sourceId,
      )).visible,
      isFalse,
    );
    expect(
      (await refs.decideSource(
        principal: bob,
        sourceKind: ContentRefKind.groupFile,
        sourceId: sourceId,
      )).resolved!.ref!.createdAt.isNotEmpty,
      isTrue,
    );

    // A member who joined after the file was registered cannot see it.
    await db.execute(
      'INSERT INTO social_members(conversation_id, account_id, joined_at, '
      'first_visible_seq) VALUES (?, ?, ?, ?)',
      ['group-media', dave, clock.now().toUtc().millisecondsSinceEpoch + 1000, 1],
    );
    expect(
      (await refs.decideSource(
        principal: dave,
        sourceKind: ContentRefKind.groupFile,
        sourceId: sourceId,
      )).reason,
      'before_history',
    );

    // Uploader leaving the group loses access; other members keep it.
    await db.execute(
      'DELETE FROM social_members WHERE conversation_id = ? AND account_id = ?',
      ['group-media', alice],
    );
    expect(
      (await refs.decideSource(
        principal: alice,
        sourceKind: ContentRefKind.groupFile,
        sourceId: sourceId,
      )).visible,
      isFalse,
      reason: 'ex-member uploader loses group references',
    );
    expect(
      (await refs.decideSource(
        principal: bob,
        sourceKind: ContentRefKind.groupFile,
        sourceId: sourceId,
      )).visible,
      isTrue,
      reason: 'remaining members keep access',
    );

    final rejectedDelete = await fileService.delete(
      actorAccountId: bob,
      conversationId: 'group-media',
      fileId: sourceId,
    );
    expect(rejectedDelete.isErr, isTrue, reason: 'bob is not uploader or owner');
    final ownerDelete = await fileService.delete(
      actorAccountId: alice,
      conversationId: 'group-media',
      fileId: sourceId,
    );
    expect(ownerDelete.isErr, isTrue, reason: 'owner is an ex-member now');
    // Restore the group owner, then delete; a subsequent read is revoked.
    await db.execute(
      'UPDATE social_conversations SET owner_account_id = ? WHERE id = ?',
      [bob, 'group-media'],
    );
    await db.execute(
      'INSERT INTO social_members(conversation_id, account_id, joined_at, '
      'first_visible_seq) VALUES (?, ?, ?, ?) '
      'ON CONFLICT(conversation_id, account_id) DO UPDATE SET joined_at = 1, first_visible_seq = 1',
      ['group-media', bob, 1, 1],
    );
    expect(
      (await fileService.delete(
        actorAccountId: bob,
        conversationId: 'group-media',
        fileId: sourceId,
      )).isOk,
      isTrue,
    );
    expect(
      (await refs.decideSource(
        principal: bob,
        sourceKind: ContentRefKind.groupFile,
        sourceId: sourceId,
      )).reason,
      'state:deleted',
    );
  });

  test('group uploader departure, album registration and deletion states', () async {
    await createGroup(
      id: 'group-album',
      owner: alice,
      members: [alice, bob, carol],
    );
    final album = GroupAlbumService(
      database: db,
      cipher: cipher,
      clock: clock,
      storage: GroupMediaStorage(mediaDir: '${dir.path}/media'),
      references: refs,
    );
    final imageId = await upload(owner: bob, conversationId: 'group-album');
    final registered = await album.register(
      actorAccountId: bob,
      conversationId: 'group-album',
      attachmentId: imageId,
      caption: 'photo',
    );
    expect(registered.isOk, isTrue);
    final itemId = registered.value.id;
    expect(
      (await refs.decideSource(
        principal: carol,
        sourceKind: ContentRefKind.groupAlbum,
        sourceId: itemId,
      )).visible,
      isTrue,
    );
    await db.execute(
      'DELETE FROM social_members WHERE conversation_id = ? AND account_id = ?',
      ['group-album', bob],
    );
    expect(
      (await refs.decideSource(
        principal: bob,
        sourceKind: ContentRefKind.groupAlbum,
        sourceId: itemId,
      )).visible,
      isFalse,
    );
    expect(
      (await refs.decideSource(
        principal: carol,
        sourceKind: ContentRefKind.groupAlbum,
        sourceId: itemId,
      )).visible,
      isTrue,
    );
    expect(album.delete(
      actorAccountId: alice,
      conversationId: 'group-album',
      itemId: itemId,
    ).then((r) => r.isOk), completion(isTrue));
    expect(
      (await refs.decideSource(
        principal: carol,
        sourceKind: ContentRefKind.groupAlbum,
        sourceId: itemId,
      )).reason,
      'state:deleted',
    );
  });

  test('generated image original is owner-only and completed-only', () async {
    final attachmentId = await upload(owner: alice, conversationId: 'group-none');
    await db.transaction((tx) async {
      await tx.execute(
        'INSERT INTO image_generations(id, owner_id, ai_profile_id, '
        "ai_account_id, request_id, request_payload, status, usage_day, "
        "provider_id, model, attachment_id, created_at) "
        "VALUES (?, ?, 'profile-1', ?, 'req-1', '{}', 'generating', '2026-12-01', "
        "'provider', 'model', NULL, '2026-12-01T00:00:00Z')",
        ['gen-1', alice, alice],
      );
      await tx.execute(
        "UPDATE image_generations SET status = 'completed', attachment_id = ? "
        "WHERE id = ?",
        [attachmentId, 'gen-1'],
      );
      await refs.putRefInTransaction(
        tx,
        sourceKind: ContentRefKind.generatedImage,
        sourceId: 'gen-1',
        slot: 'content',
        attachmentId: attachmentId,
        scopeId: alice,
      );
    });
    expect(
      (await refs.decideSource(
        principal: alice,
        sourceKind: ContentRefKind.generatedImage,
        sourceId: 'gen-1',
      )).visible,
      isTrue,
    );
    expect(
      (await refs.decideSource(
        principal: bob,
        sourceKind: ContentRefKind.generatedImage,
        sourceId: 'gen-1',
      )).reason,
      'not_owner',
    );
    await db.execute(
      "UPDATE image_generations SET status = 'generating' WHERE id = 'gen-1'",
    );
    expect(
      (await refs.decideSource(
        principal: alice,
        sourceKind: ContentRefKind.generatedImage,
        sourceId: 'gen-1',
      )).visible,
      isFalse,
    );
  });

  test('moment references follow live audience rules and deletion', () async {
    await seedAccount(aiAccount, kind: 'ai');
    await db.execute(
      'INSERT INTO ai_operator(ai_id, operator_id) VALUES (?, ?)',
      [aiAccount, alice],
    );
    await seedFriendship(bob, aiAccount);
    final imageId = await upload(owner: aiAccount, conversationId: 'group-none');
    final published = await db.transaction((tx) async {
      return moments.publishGeneratedInTransaction(
        tx,
        ownerAccountId: alice,
        aiAccountId: aiAccount,
        text: 'generated moment',
        visibility: 'friends',
        attachmentId: imageId,
        generationId: 'gen-moment',
      );
    });
    expect(published.isOk, isTrue);
    final momentId = published.value['id'] as String;
    expect(
      (await refs.decideSource(
        principal: bob,
        sourceKind: ContentRefKind.moment,
        sourceId: momentId,
      )).visible,
      isTrue,
    );
    expect(
      (await refs.decideSource(
        principal: dave,
        sourceKind: ContentRefKind.moment,
        sourceId: momentId,
      )).visible,
      isFalse,
    );
    expect(
      (await refs.decideSource(
        principal: alice,
        sourceKind: ContentRefKind.moment,
        sourceId: momentId,
      )).visible,
      isFalse,
      reason: 'not a friend of the AI author',
    );
    expect(
      (await refs.decideSource(
        principal: aiAccount,
        sourceKind: ContentRefKind.moment,
        sourceId: momentId,
      )).visible,
      isTrue,
      reason: 'author retains visibility',
    );
    final feed = await moments.feed(viewerAccountId: bob);
    expect(feed.isOk, isTrue);
    expect((feed.value['moments'] as List).single['attachmentId'], imageId);
    // Deleting the source moment removes visibility immediately and the feed
    // no longer exposes the image fields.
    await db.execute('DELETE FROM moments WHERE id = ?', [momentId]);
    expect(
      (await refs.decideSource(
        principal: bob,
        sourceKind: ContentRefKind.moment,
        sourceId: momentId,
      )).reason,
      'not_visible',
    );
    final afterDelete = await moments.feed(viewerAccountId: bob);
    expect(afterDelete.value['moments'] as List, isEmpty);
  });

  test('agent artifact reference is owner-authorized and lists filter', () async {
    final saved = await ownerFiles.save(
      ownerId: alice,
      runId: 'run-1',
      idempotencyKey: 'file-1',
      name: 'report.txt',
      mime: 'text/plain',
      content: utf8.encode('agent artifact body'),
    );
    expect(saved.isOk, isTrue);
    final attachmentId = saved.value.attachmentId;
    expect(
      (await refs.decideSource(
        principal: alice,
        sourceKind: ContentRefKind.agentArtifact,
        sourceId: attachmentId,
      )).visible,
      isTrue,
    );
    expect(
      (await refs.decideSource(
        principal: bob,
        sourceKind: ContentRefKind.agentArtifact,
        sourceId: attachmentId,
      )).visible,
      isFalse,
    );
    expect(
      (await attachments.readOwnTextContent(
        ownerAccountId: alice,
        attachmentId: attachmentId,
      )).isOk,
      isTrue,
    );
    expect(
      (await attachments.readOwnTextContent(
        ownerAccountId: bob,
        attachmentId: attachmentId,
      )).isErr,
      isTrue,
    );
    final files = await ownerFiles.list(ownerId: alice);
    expect(files.value.length, 1);
    expect(await ownerFiles.delete(ownerId: alice, attachmentId: attachmentId), isA<Ok<void>>());
    expect(
      (await refs.decideSource(
        principal: alice,
        sourceKind: ContentRefKind.agentArtifact,
        sourceId: attachmentId,
      )).reason,
      'state:deleted',
    );
    expect((await ownerFiles.list(ownerId: alice)).value, isEmpty);
  });

  test('old detail needs a visible reference; unsent upload is 404', () async {
    final attachmentId = await upload(owner: alice, conversationId: 'direct-none');
    expect(
      (await refs.resolveAttachment(
        principal: alice,
        attachmentId: attachmentId,
      )).isErr,
      isTrue,
      reason: 'pending upload has no evidence',
    );
    expect(
      (await refs.visibleAttachmentIds(alice, ownerAccountId: alice))!.isEmpty,
      isTrue,
    );
    expect(
      (await attachments.readOwnImageContent(
        ownerAccountId: alice,
        attachmentId: attachmentId,
      )).isErr,
      isTrue,
    );
  });

  test('read switch: pre-cutover legacy mode keeps authorized reads and revocations', () async {
    await createGroup(id: 'group-switch', owner: alice, members: [alice, bob]);
    final attachmentId = await upload(owner: alice, conversationId: 'group-switch');
    // Legacy row written before the A1 index existed (no content_refs row).
    final legacyMessageId = await store.append(
      conversationId: 'group-switch',
      senderId: alice,
      clientMsgId: 'legacy-no-refs',
      kind: MessageKind.image,
      body: {'attachmentId': attachmentId},
    ).then((r) => r.value.message.messageId);
    await db.execute('DELETE FROM content_refs');

    var decision = await refs.decideSource(
      principal: alice,
      sourceKind: ContentRefKind.message,
      sourceId: legacyMessageId,
      slot: 'attachment',
    );
    expect(decision.reason, 'no_ref');

    // Registering the upgrade while it is still pending does not expose
    // unproven legacy rows: readers stay on the indexed decision.
    await db.execute(
      "INSERT INTO storage_upgrades(name, source_table, key_column, read_version, "
      "write_version, previous_read_version, status, revision, writer_enabled, updated_at) "
      "VALUES ('content_refs.message', 'messages', 'message_id', 1, 2, 1, 'pending', 0, 0, 'now')",
    );
    expect(await refs.unifiedReadsEnabled(), isTrue);
    decision = await refs.decideSource(
      principal: alice,
      sourceKind: ContentRefKind.message,
      sourceId: legacyMessageId,
      slot: 'attachment',
    );
    expect(decision.reason, 'no_ref');

    // An explicit rollback restores the previous per-source authorized reads
    // for source-scoped routes; the retired raw-detail route still requires a
    // visible reference and never falls back.
    await db.execute(
      "UPDATE storage_upgrades SET status = 'rolled_back' WHERE name = 'content_refs.message'",
    );
    expect(await refs.unifiedReadsEnabled(), isFalse);
    decision = await refs.decideSource(
      principal: alice,
      sourceKind: ContentRefKind.message,
      sourceId: legacyMessageId,
      slot: 'attachment',
    );
    expect(decision.visible, isTrue, reason: 'legacy fallback after rollback');
    expect(decision.resolved!.legacy, isTrue);
    expect(
      (await refs.decideSource(
        principal: dave,
        sourceKind: ContentRefKind.message,
        sourceId: legacyMessageId,
        slot: 'attachment',
      )).visible,
      isFalse,
    );
    expect(
      (await refs.resolveAttachment(
        principal: alice,
        attachmentId: attachmentId,
      )).isErr,
      isTrue,
      reason: 'raw detail never falls back',
    );

    // Revocation survives the rollback window.
    await db.transaction((tx) async {
      await refs.putRefInTransaction(
        tx,
        sourceKind: ContentRefKind.message,
        sourceId: legacyMessageId,
        slot: 'attachment',
        attachmentId: attachmentId,
        scopeId: 'group-switch',
        state: ContentRefState.revoked,
        sourceSeq: 1,
      );
    });
    expect(
      (await refs.decideSource(
        principal: alice,
        sourceKind: ContentRefKind.message,
        sourceId: legacyMessageId,
        slot: 'attachment',
      )).reason,
      'state:revoked',
    );

    // Re-cutover clears the legacy fallback again.
    await db.execute(
      "UPDATE storage_upgrades SET read_version = 2, writer_enabled = 1, status = 'verified' "
      "WHERE name = 'content_refs.message'",
    );
    expect(await refs.unifiedReadsEnabled(), isTrue);
    expect(
      (await refs.decideSource(
        principal: alice,
        sourceKind: ContentRefKind.message,
        sourceId: legacyMessageId,
        slot: 'attachment',
      )).reason,
      'state:revoked',
    );
  });
}
