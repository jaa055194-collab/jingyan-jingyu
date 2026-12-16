import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/messages/attachments.dart';
import 'package:jingyu_host/src/messages/attachments_module.dart';
import 'package:jingyu_host/src/messages/messages_module.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/lifecycle/export.dart';
import 'package:jingyu_host/src/lifecycle/owner_data_export_source.dart';
import 'package:jingyu_host/src/references/content_references.dart';
import 'package:jingyu_host/src/social/combined_membership.dart';
import 'package:jingyu_host/src/social/conversation_service.dart';
import 'package:jingyu_host/src/social/private_conversations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/sqlite_audit_log.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host/src/moments/moments_service.dart';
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
  late ContentReferenceService refs;
  late AttachmentService attachments;
  late SqliteMessageStore store;
  late Pipeline pipeline;

  const alice = 'acct-alice';
  const bob = 'acct-bob';
  const carol = 'acct-carol';

  Future<void> seedAccount(String id, {String kind = 'human'}) async {
    await db.execute(
      'INSERT INTO account(id, display_name, kind, is_admin, disabled, '
      'password_hash, failed_passwords, locked_until) '
      'VALUES (?, ?, ?, 0, 0, ?, 0, 0)',
      [id, id, kind, kind == 'human' ? 'hash' : null],
    );
  }

  Future<void> group({
    required String id,
    required String owner,
    required List<String> members,
    String historyVisibility = 'joined',
  }) async {
    await db.execute(
      "INSERT INTO social_conversations(id, owner_account_id, name, "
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

  Future<void> direct(String a, String b, String id) async {
    final pair = a.compareTo(b) < 0 ? [a, b] : [b, a];
    await db.execute(
      'INSERT INTO direct_conversations(id, account_low, account_high, created_at) '
      'VALUES (?, ?, ?, 1)',
      [id, ...pair],
    );
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('content-http-');
    db = await SqliteDatabase.open(
      '${dir.path}/host.sqlite',
      migrations: defaultMigrationPlan(),
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i));
    clock = FakeClock(DateTime.utc(2026, 12, 3, 10));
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
    final directService = PrivateConversations(db: db, clock: clock);
    final conversations = ConversationService(
      database: db,
      clock: clock,
      cipher: cipher,
      headSeq: store.headSeqInTransaction,
      accountExists: (tx, id) async => (await tx.query(
        'SELECT id FROM account WHERE id = ? AND disabled = 0',
        [id],
      )).isNotEmpty,
    );
    final membership = CombinedMembership(
      db: db,
      group: conversations,
      direct: directService,
      groupHistoryInTransaction: conversations.firstVisibleSeqInTransaction,
      groupPostingHistoryInTransaction:
          conversations.firstVisibleSeqInTransaction,
    );
    final moments = MomentService(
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
    final services = HostServices()
      ..provide<MembershipCheck>(membership, owner: 'test')
      ..provide<HistoryMembershipCheck>(membership, owner: 'test');
    final messagesModule = MessagesModule(
      store: store,
      attachments: attachments,
      references: refs,
      clock: clock,
    );
    await messagesModule.configure(services);
    final attachmentsModule = AttachmentsModule(
      attachments: attachments,
      references: refs,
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
    for (final account in [alice, bob, carol]) {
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
    String query = '',
  }) => pipeline.handle(
    HostRequest(
      method: 'GET',
      path: path,
      query: Uri.splitQueryString(query),
      headers: {'test-account': account},
    ),
  );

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
    expect(initiated.isOk, isTrue);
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
    );
    expect(completed.isOk, isTrue);
    return completed.value['id']! as String;
  }

  Future<String> send({
    required String conversationId,
    required String senderId,
    required String attachmentId,
    String kind = 'image',
    String clientMsgId = 'msg-1',
  }) async {
    final result = await store.append(
      conversationId: conversationId,
      senderId: senderId,
      clientMsgId: clientMsgId,
      kind: MessageKind.tryParse(kind)!,
      body: {'attachmentId': attachmentId},
    );
    expect(result.isOk, isTrue);
    return result.value.message.messageId;
  }

  test('B-C chat, pending, recall, delete, history floor and flash matrix', () async {
    await direct(bob, carol, 'direct-bc');
    final attachmentId = await upload(owner: bob, conversationId: 'direct-bc');
    // Pending upload: no source reference yet -> uniform 404.
    expect(
      (await get(bob, '/api/v1/attachments/$attachmentId')).status,
      404,
    );
    final messageId = await send(
      conversationId: 'direct-bc',
      senderId: bob,
      attachmentId: attachmentId,
    );
    // Members can read; a non-member cannot.
    expect(
      (await get(
        bob,
        '/api/v1/conversations/direct-bc/messages/$messageId/attachment',
      )).status,
      200,
    );
    expect(
      (await get(
        carol,
        '/api/v1/conversations/direct-bc/messages/$messageId/attachment',
      )).status,
      200,
    );
    expect(
      (await get(
        alice,
        '/api/v1/conversations/direct-bc/messages/$messageId/attachment',
      )).status,
      404,
    );
    expect((await get(alice, '/api/v1/attachments/$attachmentId')).status, 404);
    expect((await get(bob, '/api/v1/attachments/$attachmentId')).status, 200);
    expect((await get(carol, '/api/v1/attachments/$attachmentId')).status, 200);

    // A second, text attachment makes extracted-text file search observable.
    final doc = await upload(
      owner: bob,
      conversationId: 'direct-bc',
      kind: 'text',
      mime: 'text/plain',
      text: 'searchable-needle',
    );
    final docMessage = await send(
      conversationId: 'direct-bc',
      senderId: bob,
      attachmentId: doc,
      kind: 'file',
      clientMsgId: 'msg-doc',
    );
    // List and file search use the same decision for the owner.
    final list = await get(bob, '/api/v1/attachments', query: 'limit=20');
    expect(list.status, 200);
    expect(list.json! as List, hasLength(2));
    final search = await get(
      bob,
      '/api/v1/search',
      query: 'type=file&q=searchable-needle',
    );
    expect(search.status, 200);
    expect((search.json! as Map)['hits'] as List, hasLength(1));
    expect(
      ((await get(
        alice,
        '/api/v1/search',
        query: 'type=file&q=searchable-needle',
      )).json! as Map)['hits'] as List,
      isEmpty,
    );

    // Recalled message: its own reference disappears from every surface, while
    // the unrelated document stays visible.
    final recalled = await store.recall(
      conversationId: 'direct-bc',
      messageId: messageId,
      senderId: bob,
    );
    expect(recalled.isOk, isTrue);
    expect(
      (await get(
        bob,
        '/api/v1/conversations/direct-bc/messages/$messageId/attachment',
      )).status,
      404,
    );
    expect((await get(bob, '/api/v1/attachments/$attachmentId')).status, 404);
    expect((await get(bob, '/api/v1/attachments/$doc')).status, 200);
    expect(
      (await get(bob, '/api/v1/attachments', query: 'limit=20')).json! as List,
      hasLength(1),
    );
    final recalledDoc = await store.recall(
      conversationId: 'direct-bc',
      messageId: docMessage,
      senderId: bob,
    );
    expect(recalledDoc.isOk, isTrue);
    expect((await get(bob, '/api/v1/attachments/$doc')).status, 404);
    expect(
      ((await get(
        bob,
        '/api/v1/search',
        query: 'type=file&q=searchable-needle',
      )).json! as Map)['hits'] as List,
      isEmpty,
    );
    expect(
      (await get(bob, '/api/v1/attachments', query: 'limit=20')).json! as List,
      isEmpty,
    );

    // Restore by editing is impossible; a new message on a new object works,
    // then deleting it revokes all references again.
    final second = await upload(owner: bob, conversationId: 'direct-bc');
    final secondMessage = await send(
      conversationId: 'direct-bc',
      senderId: bob,
      attachmentId: second,
      clientMsgId: 'msg-2',
    );
    expect(
      (await get(
        carol,
        '/api/v1/conversations/direct-bc/messages/$secondMessage/attachment',
      )).status,
      200,
    );
    expect(
      (await attachments.readVisibleImageContent(
        viewerAccountId: carol,
        attachmentId: second,
        conversationId: 'direct-bc',
      )).isOk,
      isTrue,
      reason: 'AI reference path uses the same decision',
    );
    expect(
      (await attachments.readVisibleImageContent(
        viewerAccountId: alice,
        attachmentId: second,
        conversationId: 'direct-bc',
      )).isErr,
      isTrue,
    );
    expect(
      (await attachments.deleteAttachment(
        ownerAccountId: bob,
        attachmentId: second,
      )).isOk,
      isTrue,
    );
    expect(
      (await get(
        bob,
        '/api/v1/conversations/direct-bc/messages/$secondMessage/attachment',
      )).status,
      404,
    );
    expect((await get(bob, '/api/v1/attachments/$second')).status, 404);
    expect(
      (await get(bob, '/api/v1/attachments', query: 'limit=20')).json! as List,
      isEmpty,
    );
  });

  test('pre-join members and flash messages are excluded', () async {
    await group(id: 'group-1', owner: alice, members: [alice]);
    final attachmentId = await upload(owner: alice, conversationId: 'group-1');
    final messageId = await send(
      conversationId: 'group-1',
      senderId: alice,
      attachmentId: attachmentId,
    );
    await db.execute(
      'INSERT INTO social_members(conversation_id, account_id, joined_at, '
      'first_visible_seq) VALUES (?, ?, ?, ?)',
      ['group-1', bob, clock.now().toUtc().millisecondsSinceEpoch, 50],
    );
    expect(
      (await get(
        bob,
        '/api/v1/conversations/group-1/messages/$messageId/attachment',
      )).status,
      404,
    );
    expect(
      (await get(
        alice,
        '/api/v1/conversations/group-1/messages/$messageId/attachment',
      )).status,
      200,
    );
    await db.execute(
      'UPDATE social_members SET first_visible_seq = 1 '
      'WHERE conversation_id = ? AND account_id = ?',
      ['group-1', bob],
    );
    expect(
      (await get(
        bob,
        '/api/v1/conversations/group-1/messages/$messageId/attachment',
      )).status,
      200,
    );

    final flashAttachment = await upload(
      owner: alice,
      conversationId: 'group-1',
    );
    await send(
      conversationId: 'group-1',
      senderId: alice,
      attachmentId: flashAttachment,
      kind: 'flash',
      clientMsgId: 'flash-1',
    );
    expect(
      (await get(
        alice,
        '/api/v1/attachments/$flashAttachment',
      )).status,
      404,
    );
    // Flash never enters the list; the regular message attachment remains.
    final visibleList =
        (await get(alice, '/api/v1/attachments', query: 'limit=20')).json! as List;
    expect(visibleList.map((item) => (item as Map)['id']), [attachmentId]);
  });

  test('export domain uses the same visibility set and rechecks blobs', () async {
    await direct(alice, carol, 'direct-ac');
    final visible = await upload(
      owner: alice,
      conversationId: 'direct-ac',
      text: 'visible text',
    );
    await send(
      conversationId: 'direct-ac',
      senderId: alice,
      attachmentId: visible,
      kind: 'image',
    );
    final pending = await upload(owner: alice, conversationId: 'direct-ac');
    final deleted = await upload(owner: alice, conversationId: 'direct-ac');
    await attachments.deleteAttachment(
      ownerAccountId: alice,
      attachmentId: deleted,
    );
    final source = OwnerDataExportSource(
      chat: _NullExportSource(),
      database: db,
      cipher: cipher,
      mediaDir: '${dir.path}/media',
      references: refs,
    );
    final entries = await source.attachments(alice);
    expect(entries.map((e) => e['attachmentId']), [visible]);
    final presence = await source.domainPresence(alice);
    expect((presence['attachments'] as Map)['count'], 1);
    expect(
      (presence['attachments'] as Map)['bytes'],
      'visible text'.length,
    );
    expect(await source.attachmentBytes(alice, entries.single), isNotNull);
    expect(await source.attachmentBytes(alice, {'attachmentId': pending, 'size': 1}), isNull);
    expect(await source.attachmentBytes(alice, {'attachmentId': deleted, 'size': 1}), isNull);
  });
}

class _NullExportSource implements ExportSource {
  const _NullExportSource();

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
