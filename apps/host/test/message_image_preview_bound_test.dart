// Regression for the private-chat image preview bound: an image that the upload
// contract accepts (e.g. an 11 MiB phone photo) must also be previewable through
// the message-scoped read in a *direct* conversation. Previously the preview
// imposed its own 8 MiB cap, so such images sent fine but never displayed.
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/messages/attachments.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/messages/messages_module.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/social/combined_membership.dart';
import 'package:jingyu_host/src/social/friendship_migrations.dart';
import 'package:jingyu_host/src/social/friendship_service.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_migration.dart';
import 'package:jingyu_host/src/social/private_conversation_migration.dart';
import 'package:jingyu_host/src/social/private_conversations.dart';
import 'package:jingyu_host/src/social/social_migrations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

const _migrations = [
  ...allMigrations,
  ...messagesMigrations,
  ...accountsMigrations,
  ...socialMigrations,
  friendshipMigration,
  privateConversationMigration,
  ownerAiDirectMigration,
];

const _pngBytes = <int>[
  137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82, //
  0, 0, 0, 1, 0, 0, 0, 1, 8, 6, 0, 0, 0, 31, 21, 196, 137, //
  0, 0, 0, 10, 73, 68, 65, 84, 120, 156, 99, 0, 1, 0, 0, 5, 0, //
  1, 13, 10, 45, 180, 0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130, //
];

Future<({int freeBytes, int totalBytes})> _ampleDisk() async =>
    (freeBytes: 1 << 40, totalBytes: 1 << 40);

/// The group policy is irrelevant here; only direct conversations are exercised.
class _NoGroup implements HistoryMembershipCheck {
  @override
  Future<bool> canPost(String a, String c) async => false;
  @override
  Future<bool> canRead(String a, String c) async => false;
  @override
  Future<int?> firstVisibleSeq(String a, String c) async => null;
}

void main() {
  late Directory directory;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late AttachmentService attachments;
  late PrivateConversations direct;
  late Pipeline pipeline;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('image-preview-bound-');
    db = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: _migrations,
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i));
    clock = FakeClock(DateTime.utc(2026, 12, 10, 12));
    attachments = AttachmentService(
      database: db,
      cipher: cipher,
      mediaDir: '${directory.path}/media',
      clock: clock,
      diskSpace: _ampleDisk,
    );
    direct = PrivateConversations(db: db, clock: clock);
    final membership = CombinedMembership(
      db: db,
      group: _NoGroup(),
      direct: direct,
    );
    for (final name in ['a', 'b']) {
      await db.execute(
        '''INSERT INTO account
        (id,display_name,kind,is_admin,disabled,password_hash,failed_passwords,locked_until)
        VALUES (?,?,?,0,0,?,0,0)''',
        [name, name, 'human', 'hash'],
      );
    }
    final services = HostServices()
      ..provide<MembershipCheck>(membership, owner: 'test')
      ..provide<HistoryMembershipCheck>(membership, owner: 'test');
    final module = MessagesModule(
      store: SqliteMessageStore(database: db, cipher: cipher, clock: clock),
      attachments: attachments,
      clock: clock,
    );
    await module.configure(services);
    final router = Router();
    module.mount(router);
    pipeline = Pipeline(
      router: router,
      authenticate: (request) async {
        final account = request.headers['test-account'];
        return account == null
            ? null
            : Principal(accountId: account, deviceId: 'test-device');
      },
    );
  });

  tearDown(() async {
    cipher.dispose();
    await db.close();
    await directory.delete(recursive: true);
  });

  Future<String> openDirect() async {
    expect(
      (await FriendshipService(
        actorId: AccountId.parse('a'),
        database: db,
        clock: clock,
      ).request(AccountId.parse('b'))).isOk,
      isTrue,
    );
    expect(
      (await FriendshipService(
        actorId: AccountId.parse('b'),
        database: db,
        clock: clock,
      ).accept(AccountId.parse('a'))).isOk,
      isTrue,
    );
    final opened = await direct.open(actorId: 'a', targetId: 'b');
    expect(opened.isOk, isTrue, reason: '${opened.failureOrNull}');
    return opened.value.id;
  }

  Future<String> sendImage(String conversationId, List<int> bytes) async {
    final init = await attachments.initiateUpload(
      ownerAccountId: 'a',
      mime: 'image/jpeg',
      size: bytes.length,
      kind: 'image',
      conversationId: conversationId,
    );
    expect(init.isOk, isTrue, reason: '${init.failureOrNull}');
    final uploadId = init.value['uploadId'] as String;
    expect(
      (await attachments.uploadChunk(
        ownerAccountId: 'a',
        uploadId: uploadId,
        index: 0,
        bytes: bytes,
      )).isOk,
      isTrue,
    );
    final done = await attachments.completeUpload(
      ownerAccountId: 'a',
      uploadId: uploadId,
    );
    expect(done.isOk, isTrue, reason: '${done.failureOrNull}');
    final sent = await pipeline.handle(
      HostRequest(
        method: 'POST',
        path: Routes.messages.replaceFirst('{conversationId}', conversationId),
        headers: {'test-account': 'a'},
        body: {
          'clientMsgId': 'cm-${bytes.length}',
          'kind': 'image',
          'body': {'attachmentId': done.value['id'], 'name': '01.jpg'},
        },
      ),
    );
    expect(sent.status, 200, reason: '${sent.json}');
    return ((sent.json! as Map)['message'] as Map)['messageId'] as String;
  }

  Future<HostResponse> read(String viewer, String cid, String mid) =>
      pipeline.handle(
        HostRequest(
          method: 'GET',
          path: Routes.messageAttachment
              .replaceFirst('{conversationId}', cid)
              .replaceFirst('{messageId}', mid),
          headers: {'test-account': viewer},
        ),
      );

  test('a small direct-chat image reads for both members', () async {
    final cid = await openDirect();
    final mid = await sendImage(cid, _pngBytes);
    for (final viewer in ['a', 'b']) {
      expect((await read(viewer, cid, mid)).status, 200);
    }
  });

  test('an 11 MiB direct-chat image previews instead of being refused', () async {
    final cid = await openDirect();
    final bytes = List<int>.filled(11 * 1024 * 1024, 7);
    final mid = await sendImage(cid, bytes);
    for (final viewer in ['a', 'b']) {
      final response = await read(viewer, cid, mid);
      expect(
        response.status,
        200,
        reason: 'viewer=$viewer status=${response.status}',
      );
      expect((response.json! as Map)['size'], bytes.length);
    }
  });

  test('voice preview keeps its own bounded cap', () async {
    final cid = await openDirect();
    // A voice attachment above the voice cap is still refused even though the
    // image preview bound was lifted.
    final bytes = List<int>.filled(9 * 1024 * 1024, 7);
    final init = await attachments.initiateUpload(
      ownerAccountId: 'a',
      mime: 'audio/wav',
      size: bytes.length,
      kind: 'voice',
      conversationId: cid,
    );
    expect(init.isOk, isTrue);
    final uploadId = init.value['uploadId'] as String;
    expect(
      (await attachments.uploadChunk(
        ownerAccountId: 'a',
        uploadId: uploadId,
        index: 0,
        bytes: bytes,
      )).isOk,
      isTrue,
    );
    final done = await attachments.completeUpload(
      ownerAccountId: 'a',
      uploadId: uploadId,
    );
    expect(done.isOk, isTrue);
    final content = await attachments.readVoiceContent(
      attachmentId: done.value['id'] as String,
      conversationId: cid,
      senderId: 'a',
    );
    expect(content.isErr, isTrue);
  });
}