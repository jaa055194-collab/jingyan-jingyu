import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/messages/attachments.dart';
import 'package:jingyu_host/src/messages/attachments_module.dart';
import 'package:jingyu_host/src/messages/messages_module.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/references/content_download.dart';
import 'package:jingyu_host/src/references/content_references.dart';
import 'package:jingyu_host/src/social/combined_membership.dart';
import 'package:jingyu_host/src/social/conversation_service.dart';
import 'package:jingyu_host/src/social/private_conversations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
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
  late ContentReferenceService refs;
  late ContentDownloadService downloads;
  late AttachmentService attachments;
  late SqliteMessageStore store;
  late Pipeline pipeline;

  const alice = 'acct-alice';
  const bob = 'acct-bob';
  const carol = 'acct-carol';

  Future<void> seedAccount(String id) => db.execute(
    'INSERT INTO account(id, display_name, kind, is_admin, disabled, '
    'password_hash, failed_passwords, locked_until) '
    "VALUES (?, ?, 'human', 0, 0, 'hash', 0, 0)",
    [id, id],
  );

  Future<void> direct(String a, String b, String id) async {
    final pair = a.compareTo(b) < 0 ? [a, b] : [b, a];
    await db.execute(
      'INSERT INTO direct_conversations(id, account_low, account_high, created_at) '
      'VALUES (?, ?, ?, 1)',
      [id, ...pair],
    );
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('content-download-http-');
    db = await SqliteDatabase.open(
      '${dir.path}/host.sqlite',
      migrations: defaultMigrationPlan(),
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i));
    clock = FakeClock(DateTime.utc(2026, 12, 18, 10));
    refs = ContentReferenceService(database: db, cipher: cipher, clock: clock);
    downloads = ContentDownloadService(
      references: refs,
      mediaDir: '${dir.path}/media',
    );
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
    refs.configure(
      firstVisibleSeqInTransaction: membership.firstVisibleSeqInTransaction,
      canRead: membership.canRead,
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
      downloads: downloads,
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
    await direct(bob, carol, 'direct-bc');
  });

  tearDown(() async {
    cipher.dispose();
    await db.close();
    await dir.delete(recursive: true);
  });

  Future<HostResponse> get(String account, String path, {String query = ''}) =>
      pipeline.handle(
        HostRequest(
          method: 'GET',
          path: path,
          query: Uri.splitQueryString(query),
          headers: {'test-account': account},
        ),
      );

  Future<String> upload({
    String owner = bob,
    String conversationId = 'direct-bc',
    String kind = 'file',
    String mime = 'application/octet-stream',
    List<int> bytes = const [],
  }) async {
    final initiated = await attachments.initiateUpload(
      ownerAccountId: owner,
      mime: mime,
      size: bytes.length,
      kind: kind,
      conversationId: conversationId,
    );
    expect(initiated.isOk, isTrue);
    final uploadId = initiated.value['uploadId']! as String;
    if (bytes.isNotEmpty) {
      final chunked = await attachments.uploadChunk(
        ownerAccountId: owner,
        uploadId: uploadId,
        index: 0,
        bytes: bytes,
      );
      expect(chunked.isOk, isTrue);
    }
    final completed = await attachments.completeUpload(
      ownerAccountId: owner,
      uploadId: uploadId,
    );
    expect(completed.isOk, isTrue);
    return completed.value['id']! as String;
  }

  Future<String> send({
    required String messageIdSeed,
    required String attachmentId,
  }) async {
    final result = await store.append(
      conversationId: 'direct-bc',
      senderId: bob,
      clientMsgId: messageIdSeed,
      kind: MessageKind.file,
      body: {'attachmentId': attachmentId},
    );
    expect(result.isOk, isTrue);
    return result.value.message.messageId;
  }

  Future<String> refIdFor(String attachmentId) async {
    final rows = await db.query(
      "SELECT ref_id FROM content_refs WHERE attachment_id = ? AND state = 'active'",
      [attachmentId],
    );
    expect(rows, hasLength(1));
    return rows.single['ref_id']! as String;
  }

  test(
    'metadata and bounded chunk reads enforce visibility and never expose paths',
    () async {
      final content = Uint8List.fromList(
        List<int>.generate(600 * 1024, (i) => (i * 31 + 7) & 0xff),
      );
      final attachmentId = await upload(bytes: content);
      final pending = await get(bob, '/api/v1/attachments/$attachmentId');
      expect(pending.status, 404);
      // A pending upload without a live reference has no downloadable refId.
      final pendingRows = await db.query(
        'SELECT ref_id FROM content_refs WHERE attachment_id = ?',
        [attachmentId],
      );
      expect(pendingRows, isEmpty);

      final messageId = await send(
        messageIdSeed: 'msg-file',
        attachmentId: attachmentId,
      );
      final refId = await refIdFor(attachmentId);
      final metadata = await get(bob, '/api/v1/content-refs/$refId');
      expect(metadata.status, 200);
      expect(metadata.headers['cache-control'], 'no-store');
      final meta = metadata.json! as Map<String, Object?>;
      expect(meta, {
        'refId': refId,
        'version': 1,
        'mime': 'application/octet-stream',
        'size': content.length,
        'sha256': sha256.convert(content).toString(),
        'chunkBytes': ContentDownloadService.chunkBytes,
        'downloadOnly': false,
      });
      expect(meta.containsKey('relPath'), isFalse);
      expect(meta.containsKey('path'), isFalse);

      expect((await get(alice, '/api/v1/content-refs/$refId')).status, 404);
      expect((await get(carol, '/api/v1/content-refs/$refId')).status, 200);

      final first = await get(
        bob,
        '/api/v1/content-refs/$refId/content',
        query: 'version=1&offset=0&length=524288',
      );
      expect(first.status, 200);
      expect(first.bytes, content.sublist(0, 524288));
      expect(first.headers['cache-control'], 'no-store');
      expect(first.headers['content-disposition'], 'attachment');
      expect(first.headers['x-content-type-options'], 'nosniff');
      expect(first.headers['x-content-version'], '1');
      expect(
        first.headers['x-content-sha256'],
        sha256.convert(content).toString(),
      );
      expect(
        first.headers['x-content-chunk-sha256'],
        sha256.convert(content.sublist(0, 524288)).toString(),
      );
      expect(first.headers['x-content-offset'], '0');
      expect(first.headers['x-content-length'], '524288');

      final second = await get(
        carol,
        '/api/v1/content-refs/$refId/content',
        query: 'version=1&offset=524288&length=90112',
      );
      expect(second.status, 200);
      expect(second.bytes, content.sublist(524288));

      expect(
        (await get(
          alice,
          '/api/v1/content-refs/$refId/content',
          query: 'version=1&offset=0&length=10',
        )).status,
        404,
      );
      expect(
        (await get(
          bob,
          '/api/v1/content-refs/$refId/content',
          query: 'version=1&offset=-1&length=10',
        )).status,
        400,
      );
      expect(
        (await get(
          bob,
          '/api/v1/content-refs/$refId/content',
          query: 'version=1&offset=0&length=0',
        )).status,
        400,
      );
      expect(
        (await get(
          bob,
          '/api/v1/content-refs/$refId/content',
          query: 'version=1&offset=0&length=524289',
        )).status,
        400,
      );
      expect(
        (await get(
          bob,
          '/api/v1/content-refs/$refId/content',
          query: 'version=1&offset=524288&length=90113',
        )).status,
        400,
      );
      expect(
        (await get(
          bob,
          '/api/v1/content-refs/$refId/content',
          query: 'offset=0&length=10',
        )).status,
        400,
      );
      expect(
        (await get(
          bob,
          '/api/v1/content-refs/$refId/content',
          query: 'version=2&offset=0&length=10',
        )).status,
        409,
      );
      expect((await get(bob, '/api/v1/content-refs/ref_missing')).status, 404);

      // Recall revokes immediately; a transfer that already read one chunk cannot
      // authorize the next one.
      final recalled = await store.recall(
        conversationId: 'direct-bc',
        messageId: messageId,
        senderId: bob,
      );
      expect(recalled.isOk, isTrue);
      expect((await get(bob, '/api/v1/content-refs/$refId')).status, 404);
      expect(
        (await get(
          bob,
          '/api/v1/content-refs/$refId/content',
          query: 'version=1&offset=524288&length=90112',
        )).status,
        404,
      );
    },
  );

  test(
    'editing a reference bumps immutable version and rejects stale chunk reads',
    () async {
      final firstBytes = utf8.encode('first-file-version');
      final firstId = await upload(bytes: firstBytes);
      final messageId = await send(
        messageIdSeed: 'msg-edit',
        attachmentId: firstId,
      );
      final refId = await refIdFor(firstId);
      final firstMeta =
          (await get(bob, '/api/v1/content-refs/$refId')).json!
              as Map<String, Object?>;
      expect(firstMeta['version'], 1);
      expect(firstMeta['sha256'], sha256.convert(firstBytes).toString());

      final secondBytes = utf8.encode('second-file-version-is-longer');
      final secondId = await upload(bytes: secondBytes);
      final edited = await store.edit(
        conversationId: 'direct-bc',
        messageId: messageId,
        senderId: bob,
        body: {'attachmentId': secondId},
      );
      expect(edited.isOk, isTrue);

      final secondMeta =
          (await get(bob, '/api/v1/content-refs/$refId')).json!
              as Map<String, Object?>;
      expect(secondMeta['version'], 2);
      expect(secondMeta['sha256'], sha256.convert(secondBytes).toString());
      final stale = await get(
        bob,
        '/api/v1/content-refs/$refId/content',
        query: 'version=1&offset=0&length=10',
      );
      expect(stale.status, 409);
      final current = await get(
        bob,
        '/api/v1/content-refs/$refId/content',
        query: 'version=2&offset=0&length=${secondBytes.length}',
      );
      expect(current.status, 200);
      expect(current.bytes, secondBytes);
    },
  );

  test(
    'zero-byte files work and HTML/SVG are download-only with no-store',
    () async {
      final emptyId = await upload(bytes: const [], mime: 'text/html');
      await send(messageIdSeed: 'msg-empty', attachmentId: emptyId);
      final emptyRef = await refIdFor(emptyId);
      final emptyMeta = await get(bob, '/api/v1/content-refs/$emptyRef');
      expect(emptyMeta.status, 200);
      expect(emptyMeta.headers['cache-control'], 'no-store');
      expect((emptyMeta.json! as Map)['size'], 0);
      expect((emptyMeta.json! as Map)['downloadOnly'], isTrue);
      expect(
        (emptyMeta.json! as Map)['sha256'],
        sha256.convert(const <int>[]).toString(),
      );
      final emptyChunk = await get(
        bob,
        '/api/v1/content-refs/$emptyRef/content',
        query: 'version=1&offset=0&length=0',
      );
      expect(emptyChunk.status, 200);
      expect(emptyChunk.bytes, isEmpty);
      expect(
        emptyChunk.headers['x-content-chunk-sha256'],
        sha256.convert(const <int>[]).toString(),
      );
      expect(emptyChunk.headers['content-disposition'], 'attachment');
      expect(emptyChunk.headers['cache-control'], 'no-store');

      final svg = utf8.encode('<svg xmlns="http://www.w3.org/2000/svg"/>');
      final svgId = await upload(bytes: svg, mime: 'image/svg+xml');
      await send(messageIdSeed: 'msg-svg', attachmentId: svgId);
      final svgRef = await refIdFor(svgId);
      final svgMeta = await get(bob, '/api/v1/content-refs/$svgRef');
      expect((svgMeta.json! as Map)['downloadOnly'], isTrue);
      final svgChunk = await get(
        bob,
        '/api/v1/content-refs/$svgRef/content',
        query: 'version=1&offset=0&length=${svg.length}',
      );
      expect(svgChunk.status, 200);
      expect(svgChunk.bytes, svg);
      expect(svgChunk.headers['content-type'], 'application/octet-stream');
      expect(svgChunk.headers['content-disposition'], 'attachment');
      expect(svgChunk.headers['x-content-type-options'], 'nosniff');
      expect(svgChunk.headers['cache-control'], 'no-store');

      final text = utf8.encode('plain text');
      final textId = await upload(bytes: text, mime: 'text/plain');
      await send(messageIdSeed: 'msg-text', attachmentId: textId);
      final textRef = await refIdFor(textId);
      final textMeta = await get(bob, '/api/v1/content-refs/$textRef');
      expect((textMeta.json! as Map)['downloadOnly'], isFalse);
      final textChunk = await get(
        bob,
        '/api/v1/content-refs/$textRef/content',
        query: 'version=1&offset=0&length=${text.length}',
      );
      expect(textChunk.status, 200);
      expect(textChunk.headers['content-type'], 'application/octet-stream');
      expect(textChunk.headers['content-disposition'], 'attachment');
      expect(textChunk.headers['cache-control'], 'no-store');
    },
  );

  test(
    'shared VisibleContent adapter streams only after principal-bound authorization',
    () async {
      final content = utf8.encode('adapter-content');
      final attachmentId = await upload(bytes: content);
      await send(messageIdSeed: 'msg-adapter', attachmentId: attachmentId);
      final refId = await refIdFor(attachmentId);
      final adapter = ContentRefVisibleContent(
        refs,
        downloads: downloads,
        principal: bob,
      );
      final receipt = await adapter.resolveVisibleRef(bob, refId, 'test');
      expect(receipt.version, 1);
      expect(receipt.bytes, content.length);
      final bytes = await adapter
          .openContent(refId, 1, (offset: 0, length: content.length))
          .expand((part) => part)
          .toList();
      expect(bytes, content);
      await expectLater(
        adapter.openContent(refId, 2, (offset: 0, length: 1)).toList(),
        throwsA(isA<R3Error>()),
      );
      await expectLater(
        () => ContentRefVisibleContent(
          refs,
        ).openContent(refId, 1, (offset: 0, length: 1)).toList(),
        throwsA(isA<R3Error>()),
      );
    },
  );
}
