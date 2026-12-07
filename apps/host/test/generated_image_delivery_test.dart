/// AC-12 second slice: owner grants and generated-image delivery.
library;

import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/brain/owner_ai_direct_incoming.dart';
import 'package:jingyu_host/src/composition/generated_image_delivery.dart';
import 'package:jingyu_host/src/messages/attachments.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/messages/messages_module.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/models/binding_migrations.dart';
import 'package:jingyu_host/src/models/image_generation_friend_grants.dart';
import 'package:jingyu_host/src/models/models_migrations.dart';
import 'package:jingyu_host/src/social/friendship_migrations.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_consent.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_migration.dart';
import 'package:jingyu_host/src/social/private_conversation_migration.dart';
import 'package:jingyu_host/src/social/private_conversations.dart';
import 'package:jingyu_host/src/social/social_migrations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

const _owner = 'owner-1';
const _aiAccount = 'ai-account-1';
const _friend = 'friend-1';
const _conversation = 'direct-1';
const _generation = 'generation-1';
const _sourceAttachment = 'generated-test-2';
final _png = <int>[
  0x89,
  0x50,
  0x4e,
  0x47,
  0x0d,
  0x0a,
  0x1a,
  0x0a,
  ...List<int>.filled(28, 0x2a),
];
var _nextId = 0;

void main() {
  late Directory directory;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late AttachmentService attachments;
  late PrivateConversations direct;
  late AiId ai;
  late SqliteMessageStore store;
  late MessagesModule messagesModule;
  late OwnerAiDirectIncoming incoming;
  late ImageGenerationFriendGrantService grants;
  late GeneratedImageDeliveryService delivery;

  Future<Result<void>> eligible(
    Tx tx, {
    required String ownerAccountId,
    required String aiAccountId,
    required String friendAccountId,
  }) async {
    if (friendAccountId == 'blocked-friend') {
      return err(FailureCode.forbidden, 'Friend unavailable');
    }
    return const Ok(null);
  }

  setUp(() async {
    _nextId = 0;
    directory = await Directory.systemTemp.createTemp('generated-delivery-');
    db = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: [
        ...allMigrations,
        ...accountsMigrations,
        ...messagesMigrations,
        ...socialMigrations,
        friendshipMigration,
        privateConversationMigration,
        ownerAiDirectMigration,
        ...modelsMigrations,
        aiIdentityMigration,
        bindingMigration,
      ],
    );
    cipher = AesGcmColumnCipher(List.generate(32, (index) => index + 1));
    clock = FakeClock(DateTime.utc(2026, 12, 7, 2));
    attachments = AttachmentService(
      database: db,
      cipher: cipher,
      mediaDir: '${directory.path}/media',
      clock: clock,
      newId: () {
        _nextId += 1;
        return 'generated-test-$_nextId';
      },
    );
    direct = PrivateConversations(db: db, clock: clock);
    await db.execute(
      "INSERT INTO account VALUES (?, 'Owner', 'human', 0, 0, 'h', 0, 0)",
      [_owner],
    );
    await db.execute(
      "INSERT INTO account VALUES (?, 'AI', 'ai', 0, 0, NULL, 0, 0)",
      [_aiAccount],
    );
    await db.execute(
      "INSERT INTO account VALUES (?, 'Friend', 'human', 0, 0, 'h', 0, 0)",
      [_friend],
    );
    await db.execute('INSERT INTO ai_operator VALUES (?, ?)', [
      _aiAccount,
      _owner,
    ]);
    ai = (await AiIdentityResolver.forOwner(
      ownerId: _owner,
      db: db,
    ).register(AccountId.parse(_aiAccount))).value.profileId;
    await db.execute(
      'INSERT INTO friendships(account_low,account_high,created_at) '
      'VALUES(?,?,?)',
      [_aiAccount, _friend, clock.now().millisecondsSinceEpoch],
    );
    await db.execute(
      'INSERT INTO direct_conversations(id,account_low,account_high,created_at) '
      'VALUES(?,?,?,?)',
      [_conversation, _aiAccount, _friend, clock.now().millisecondsSinceEpoch],
    );

    final upload = (await attachments.initiateUpload(
      ownerAccountId: _owner,
      mime: 'image/png',
      size: _png.length,
      kind: 'image',
    )).value;
    final uploadId = upload['uploadId']! as String;
    await attachments.uploadChunk(
      ownerAccountId: _owner,
      uploadId: uploadId,
      index: 0,
      bytes: _png,
    );
    final completed = await attachments.completeUpload(
      ownerAccountId: _owner,
      uploadId: uploadId,
      expectedSha256: sha256.convert(_png).toString(),
    );
    expect(completed.value['id'], _sourceAttachment);
    await db.execute(
      '''INSERT INTO image_generations
(id,owner_id,ai_profile_id,ai_account_id,request_id,request_payload,status,
 usage_day,provider_id,model,attachment_id,policy_category,created_at,completed_at)
VALUES(?,?,?,?,?,?,'completed','2026-12-07','provider-1','image-1',?,NULL,?,?)''',
      [
        _generation,
        _owner,
        ai.value,
        _aiAccount,
        'request-1',
        'sealed-request',
        _sourceAttachment,
        clock.now().toUtc().toIso8601String(),
        clock.now().toUtc().toIso8601String(),
      ],
    );

    grants = ImageGenerationFriendGrantService.forOwner(
      ownerId: _owner,
      db: db,
      clock: clock,
    );
    final guard = GeneratedImageDeliveryService.guard(
      database: db,
      direct: direct,
      attachments: attachments,
      clock: clock,
    );
    store = SqliteMessageStore(
      database: db,
      cipher: cipher,
      clock: clock,
      generatedImageGuard: guard,
    );
    incoming = OwnerAiDirectIncoming(database: db, messages: store);
    messagesModule = MessagesModule(
      store: store,
      appendIncoming: incoming.append,
      attachments: attachments,
      clock: clock,
    );
    final services = HostServices();
    services.provide<MembershipCheck>(direct, owner: 'social');
    await messagesModule.configure(services);
    delivery = GeneratedImageDeliveryService(
      database: db,
      attachments: attachments,
      direct: direct,
      messages: messagesModule,
      clock: clock,
    );
  });

  tearDown(() async {
    cipher.dispose();
    await db.close();
    await directory.delete(recursive: true);
  });

  test(
    'models migration 507 installs the grant key and audit columns',
    () async {
      expect(
        modelsMigrations.where((migration) => migration.version == 507),
        hasLength(1),
      );
      final table = await db.query(
        "SELECT name FROM sqlite_master WHERE type='table' "
        "AND name='image_generation_friend_grants'",
      );
      expect(table, hasLength(1));
      final columns = await db.query(
        'PRAGMA table_info(image_generation_friend_grants)',
      );
      expect(
        columns.map((row) => row['name']),
        containsAll(<String>[
          'owner_id',
          'ai_profile_id',
          'friend_account_id',
          'granted_by',
          'granted_at',
          'revoked_by',
          'revoked_at',
        ]),
      );
    },
  );

  test('grant records key, grantor and revocation history', () async {
    final granted = await grants.grant(
      ai,
      AccountId.parse(_friend),
      eligibility: eligible,
    );
    expect(granted.isOk, isTrue, reason: '${granted.failureOrNull}');
    expect(granted.value.toJson(), {
      'ownerId': _owner,
      'aiProfileId': ai.value,
      'friendAccountId': _friend,
      'grantedBy': _owner,
      'grantedAt': '2026-12-07T02:00:00.000Z',
      'revokedBy': null,
      'revokedAt': null,
      'active': true,
    });

    clock.advance(const Duration(minutes: 1));
    final revoked = await grants.revoke(ai, AccountId.parse(_friend));
    expect(revoked.isOk, isTrue, reason: '${revoked.failureOrNull}');
    expect(revoked.value.toJson()['active'], isFalse);
    expect(revoked.value.toJson()['revokedBy'], _owner);
    expect(revoked.value.toJson()['revokedAt'], '2026-12-07T02:01:00.000Z');
    expect(revoked.value.toJson()['grantedAt'], '2026-12-07T02:00:00.000Z');

    clock.advance(const Duration(minutes: 1));
    final regranted = await grants.grant(
      ai,
      AccountId.parse(_friend),
      eligibility: eligible,
    );
    expect(regranted.value.toJson()['active'], isTrue);
    expect(regranted.value.toJson()['grantedAt'], '2026-12-07T02:02:00.000Z');
    expect(regranted.value.toJson()['revokedBy'], isNull);
    expect(regranted.value.toJson()['revokedAt'], isNull);

    final listed = await grants.list(ai);
    expect(listed.value, hasLength(1));
    expect(listed.value.single.friendAccountId, _friend);
  });

  test('grant eligibility and owner/AI scope fail closed', () async {
    final blocked = await grants.grant(
      ai,
      AccountId.parse('blocked-friend'),
      eligibility: eligible,
    );
    expect(blocked.failureOrNull?.code, FailureCode.forbidden);
    expect((await grants.list(ai)).value, isEmpty);

    final foreign = await ImageGenerationFriendGrantService.forOwner(
      ownerId: 'foreign-owner',
      db: db,
      clock: clock,
    ).grant(ai, AccountId.parse(_friend), eligibility: eligible);
    expect(foreign.failureOrNull?.code, FailureCode.notFound);

    final missingRevoke = await grants.revoke(ai, AccountId.parse(_friend));
    expect(missingRevoke.failureOrNull?.code, FailureCode.notFound);
  });

  test(
    'active grant resolves the canonical AI friend conversation idempotently',
    () async {
      final denied = await grants.openFriendConversation(
        ai,
        AccountId.parse(_friend),
        eligibility: eligible,
        resolver: GeneratedImageDeliveryService
            .resolveFriendConversationInTransaction,
      );
      expect(denied.failureOrNull?.code, FailureCode.forbidden);

      await grants.grant(ai, AccountId.parse(_friend), eligibility: eligible);
      await db.execute('DELETE FROM direct_conversations WHERE id=?', [
        _conversation,
      ]);
      final opened = await grants.openFriendConversation(
        ai,
        AccountId.parse(_friend),
        eligibility: eligible,
        resolver: GeneratedImageDeliveryService
            .resolveFriendConversationInTransaction,
      );
      expect(opened.isOk, isTrue, reason: '${opened.failureOrNull}');
      expect(opened.value['kind'], 'direct');
      expect(opened.value['accountLow'], _aiAccount);
      expect(opened.value['accountHigh'], _friend);
      final conversationId = opened.value['conversationId']! as String;
      expect(conversationId, isNotEmpty);
      expect(
        await store.headSeq(conversationId),
        0,
        reason: 'resolving a conversation must not append any message',
      );

      final replay = await grants.openFriendConversation(
        ai,
        AccountId.parse(_friend),
        eligibility: eligible,
        resolver: GeneratedImageDeliveryService
            .resolveFriendConversationInTransaction,
      );
      expect(replay.value['conversationId'], conversationId);
      await grants.revoke(ai, AccountId.parse(_friend));
      final revoked = await grants.openFriendConversation(
        ai,
        AccountId.parse(_friend),
        eligibility: eligible,
        resolver: GeneratedImageDeliveryService
            .resolveFriendConversationInTransaction,
      );
      expect(revoked.failureOrNull?.code, FailureCode.forbidden);
    },
  );

  test(
    'delivery copies bytes, authors as AI, preserves owner original and replays',
    () async {
      await grants.grant(ai, AccountId.parse(_friend), eligibility: eligible);

      final sent = await delivery.deliver(
        ownerId: _owner,
        aiProfileId: ai.value,
        generationId: _generation,
        friendAccountId: _friend,
        conversationId: _conversation,
        clientMsgId: 'delivery-1',
      );
      expect(sent.isOk, isTrue, reason: '${sent.failureOrNull}');
      expect(sent.value['duplicate'], isFalse);
      final message = sent.value['message']! as Map<String, Object?>;
      expect(message['senderId'], _aiAccount);
      expect(message['conversationId'], _conversation);
      expect(message['kind'], 'image');
      final body = message['body']! as Map<String, Object?>;
      expect(body, {
        'attachmentId': isNot(_sourceAttachment),
        'generationId': _generation,
        'generated': true,
        'generatedLabel': '生成',
      });
      final copiedId = body['attachmentId']! as String;

      final original = await attachments.getAttachment(
        accountId: _owner,
        attachmentId: _sourceAttachment,
      );
      expect(original.isOk, isTrue);
      expect(original.value['ownerAccountId'], _owner);
      expect(original.value['conversationId'], isNull);
      final ownerFiles = await attachments.listOwn(ownerAccountId: _owner);
      expect(ownerFiles.value.map((row) => row['id']), [_sourceAttachment]);
      final aiFiles = await attachments.listOwn(ownerAccountId: _aiAccount);
      expect(aiFiles.value.map((row) => row['id']), [copiedId]);
      expect(aiFiles.value.single['conversationId'], _conversation);

      final viewed = await attachments.readImageContent(
        attachmentId: copiedId,
        conversationId: _conversation,
        senderId: _aiAccount,
      );
      expect(viewed.isOk, isTrue, reason: '${viewed.failureOrNull}');
      expect(viewed.value.bytes, _png);

      final unshared = await attachments.readImageContent(
        attachmentId: _sourceAttachment,
        conversationId: _conversation,
        senderId: _aiAccount,
      );
      expect(unshared.failureOrNull?.code, FailureCode.notFound);

      final replay = await delivery.deliver(
        ownerId: _owner,
        aiProfileId: ai.value,
        generationId: _generation,
        friendAccountId: _friend,
        conversationId: _conversation,
        clientMsgId: 'delivery-1',
      );
      expect(replay.isOk, isTrue, reason: '${replay.failureOrNull}');
      expect(replay.value['duplicate'], isTrue);
      expect(
        (replay.value['message']! as Map<String, Object?>)['messageId'],
        message['messageId'],
      );
      expect((await store.headSeq(_conversation)), 1);
      expect(
        (await attachments.listOwn(ownerAccountId: _aiAccount)).value,
        hasLength(1),
        reason: 'duplicate delivery must remove its redundant copy',
      );
    },
  );

  test('owner chat needs existing consent but no per-friend grant', () async {
    final consent = OwnerAiDirectConsent(database: db, clock: clock);
    final opened = await consent.open(
      ownerId: _owner,
      aiProfileId: ai.value,
      expectedRevision: 0,
    );
    expect(opened.isOk, isTrue, reason: '${opened.failureOrNull}');
    final ownerConversation = opened.value['conversationId']! as String;

    final sent = await delivery.deliver(
      ownerId: _owner,
      aiProfileId: ai.value,
      generationId: _generation,
      friendAccountId: _owner,
      conversationId: ownerConversation,
      clientMsgId: 'owner-delivery',
    );
    expect(sent.isOk, isTrue, reason: '${sent.failureOrNull}');
    expect((await grants.list(ai)).value, isEmpty);
    final message = sent.value['message']! as Map<String, Object?>;
    expect(message['senderId'], _aiAccount);
    expect(message['kind'], 'image');
    expect(message['body'], {
      'attachmentId': isNot(_sourceAttachment),
      'generationId': _generation,
      'generated': true,
      'generatedLabel': '生成',
    });
    final copiedId =
        (message['body']! as Map<String, Object?>)['attachmentId']! as String;
    final viewed = await attachments.readImageContent(
      attachmentId: copiedId,
      conversationId: ownerConversation,
      senderId: _aiAccount,
    );
    expect(viewed.isOk, isTrue);
    expect(viewed.value.bytes, _png);

    final revoked = await consent.revoke(
      ownerId: _owner,
      aiProfileId: ai.value,
      expectedRevision: 1,
    );
    expect(revoked.isOk, isTrue);
    final denied = await delivery.deliver(
      ownerId: _owner,
      aiProfileId: ai.value,
      generationId: _generation,
      friendAccountId: _owner,
      conversationId: ownerConversation,
      clientMsgId: 'owner-after-consent-revoke',
    );
    expect(denied.failureOrNull?.code, FailureCode.forbidden);
    expect(await store.headSeq(ownerConversation), 1);
  });

  test('deliverToOwner requires consent and needs no friend grant', () async {
    final denied = await delivery.deliverToOwner(
      ownerId: _owner,
      aiProfileId: ai.value,
      generationId: _generation,
      clientMsgId: 'owner-without-consent',
    );
    expect(denied.failureOrNull?.code, FailureCode.forbidden);
    expect(await db.query('SELECT * FROM messages'), isEmpty);
    expect(
      (await attachments.listOwn(ownerAccountId: _aiAccount)).value,
      isEmpty,
    );

    final consent = OwnerAiDirectConsent(database: db, clock: clock);
    final opened = await consent.open(
      ownerId: _owner,
      aiProfileId: ai.value,
      expectedRevision: 0,
    );
    final conversationId = opened.value['conversationId']! as String;
    final sent = await delivery.deliverToOwner(
      ownerId: _owner,
      aiProfileId: ai.value,
      generationId: _generation,
      clientMsgId: 'owner-producer-delivery',
    );
    expect(sent.isOk, isTrue, reason: '${sent.failureOrNull}');
    expect(sent.value['conversationId'], conversationId);
    expect(sent.value['duplicate'], isFalse);
    expect((await grants.list(ai)).value, isEmpty);
    final message = sent.value['message']! as Map<String, Object?>;
    expect(message['senderId'], _aiAccount);
    expect(message['conversationId'], conversationId);
    expect(message['kind'], 'image');

    final replay = await delivery.deliverToOwner(
      ownerId: _owner,
      aiProfileId: ai.value,
      generationId: _generation,
      clientMsgId: 'owner-producer-delivery',
    );
    expect(replay.isOk, isTrue, reason: '${replay.failureOrNull}');
    expect(replay.value['duplicate'], isTrue);
    expect(
      (replay.value['message']! as Map<String, Object?>)['messageId'],
      message['messageId'],
    );
    expect(await store.headSeq(conversationId), 1);
    expect(
      (await attachments.listOwn(ownerAccountId: _aiAccount)).value,
      hasLength(1),
      reason: '重复投递必须清理多余的 AI 附件副本',
    );

    await consent.revoke(
      ownerId: _owner,
      aiProfileId: ai.value,
      expectedRevision: 1,
    );
    final revoked = await delivery.deliverToOwner(
      ownerId: _owner,
      aiProfileId: ai.value,
      generationId: _generation,
      clientMsgId: 'owner-after-revoke',
    );
    expect(revoked.failureOrNull?.code, FailureCode.forbidden);
    expect(await store.headSeq(conversationId), 1);
  });

  test('wrong target and missing grant never append', () async {
    final noGrant = await delivery.deliver(
      ownerId: _owner,
      aiProfileId: ai.value,
      generationId: _generation,
      friendAccountId: _friend,
      conversationId: _conversation,
      clientMsgId: 'no-grant',
    );
    expect(noGrant.failureOrNull?.code, FailureCode.forbidden);

    await grants.grant(ai, AccountId.parse(_friend), eligibility: eligible);
    final wrongFriend = await delivery.deliver(
      ownerId: _owner,
      aiProfileId: ai.value,
      generationId: _generation,
      friendAccountId: 'other-friend',
      conversationId: _conversation,
      clientMsgId: 'wrong-friend',
    );
    expect(wrongFriend.failureOrNull?.code, FailureCode.forbidden);

    final wrongConversation = await delivery.deliver(
      ownerId: _owner,
      aiProfileId: ai.value,
      generationId: _generation,
      friendAccountId: _friend,
      conversationId: 'other-conversation',
      clientMsgId: 'wrong-conversation',
    );
    expect(wrongConversation.failureOrNull?.code, FailureCode.forbidden);
    expect(await store.headSeq(_conversation), 0);
    expect(
      (await attachments.listOwn(ownerAccountId: _aiAccount)).value,
      isEmpty,
    );
  });

  test('a group conversation cannot reuse a direct friend grant', () async {
    await grants.grant(ai, AccountId.parse(_friend), eligibility: eligible);
    await db.execute(
      '''INSERT INTO social_conversations
(id,owner_account_id,name,history_visibility,created_at)
VALUES('group-1',?,'Group','all',?)''',
      [_friend, clock.now().millisecondsSinceEpoch],
    );
    for (final member in [_aiAccount, _friend]) {
      await db.execute(
        '''INSERT INTO social_members
(conversation_id,account_id,joined_at,first_visible_seq) VALUES('group-1',?,?,1)''',
        [member, clock.now().millisecondsSinceEpoch],
      );
    }
    final result = await delivery.deliver(
      ownerId: _owner,
      aiProfileId: ai.value,
      generationId: _generation,
      friendAccountId: _friend,
      conversationId: 'group-1',
      clientMsgId: 'group-delivery',
    );
    expect(result.failureOrNull?.code, FailureCode.forbidden);
    expect(await store.headSeq('group-1'), 0);
    expect(
      (await attachments.listOwn(ownerAccountId: _aiAccount)).value,
      isEmpty,
    );
  });

  test(
    'revocation is enforced in the final canonical append transaction',
    () async {
      await grants.grant(ai, AccountId.parse(_friend), eligibility: eligible);
      final sent = await delivery.deliver(
        ownerId: _owner,
        aiProfileId: ai.value,
        generationId: _generation,
        friendAccountId: _friend,
        conversationId: _conversation,
        clientMsgId: 'before-revoke',
      );
      final copiedId =
          ((sent.value['message']! as Map<String, Object?>)['body']!
                  as Map<String, Object?>)['attachmentId']!
              as String;
      await grants.revoke(ai, AccountId.parse(_friend));

      final forged = await store.append(
        conversationId: _conversation,
        senderId: _aiAccount,
        clientMsgId: 'after-revoke',
        kind: MessageKind.image,
        body: {
          'attachmentId': copiedId,
          'generationId': _generation,
          'generated': true,
          'generatedLabel': '生成',
        },
      );
      expect(forged.failureOrNull?.code, FailureCode.forbidden);
      expect(await store.headSeq(_conversation), 1);

      final afterRevoke = await delivery.deliver(
        ownerId: _owner,
        aiProfileId: ai.value,
        generationId: _generation,
        friendAccountId: _friend,
        conversationId: _conversation,
        clientMsgId: 'after-revoke-route',
      );
      expect(afterRevoke.failureOrNull?.code, FailureCode.forbidden);
      expect(await store.headSeq(_conversation), 1);
    },
  );

  test('a generated message cannot come from a human sender', () async {
    await grants.grant(ai, AccountId.parse(_friend), eligibility: eligible);
    final result = await store.append(
      conversationId: _conversation,
      senderId: _owner,
      clientMsgId: 'human-forge',
      kind: MessageKind.image,
      body: {
        'attachmentId': _sourceAttachment,
        'generationId': _generation,
        'generated': true,
        'generatedLabel': '生成',
      },
    );
    expect(result.failureOrNull?.code, FailureCode.forbidden);
    expect(await store.headSeq(_conversation), 0);
  });

  test('ordinary HTTP send cannot forge generated provenance', () async {
    final consent = OwnerAiDirectConsent(database: db, clock: clock);
    final opened = await consent.open(
      ownerId: _owner,
      aiProfileId: ai.value,
      expectedRevision: 0,
    );
    final ownerConversation = opened.value['conversationId']! as String;
    final router = Router();
    messagesModule.mount(router);
    final pipeline = Pipeline(
      router: router,
      authenticate: (_) async =>
          const Principal(accountId: _owner, deviceId: 'device-1'),
    );
    final response = await pipeline.handle(
      HostRequest(
        method: 'POST',
        path: Routes.messages.replaceFirst(
          '{conversationId}',
          ownerConversation,
        ),
        body: {
          'clientMsgId': 'http-forge',
          'kind': 'image',
          'body': {
            'attachmentId': _sourceAttachment,
            'generationId': _generation,
            'generated': true,
            'generatedLabel': '生成',
          },
        },
        headers: const {'authorization': 'Bearer owner'},
      ),
    );
    expect(response.status, 403);
    expect(response.json, {'error': 'forbidden'});
    expect(await store.headSeq(ownerConversation), 0);
  });
}
