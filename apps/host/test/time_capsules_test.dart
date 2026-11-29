/// CR-02 时间胶囊服务测试：真实 SQLite + AES-GCM + FakeClock。
///
/// 覆盖：未到期不可读且库内无明文、到期可读、AAD 绑定、取消语义、到期投递
/// 一次且幂等、无私聊/未同意/停用/拉黑不投递不泄漏不另建会话、跨 owner 隔离、
/// 坏输入拒绝、审计不含量正文。
library;

import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/creative/capsules/time_capsule_service.dart';
import 'package:jingyu_host/src/creative/capsules/time_capsules_migration.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/social/conversation_preferences_migration.dart';
import 'package:jingyu_host/src/social/friendship_migrations.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_consent.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_migration.dart';
import 'package:jingyu_host/src/social/private_conversation_migration.dart';
import 'package:jingyu_host/src/social/social_migrations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_audit_log.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

const _migrations = [
  ...allMigrations,
  ...accountsMigrations,
  ...messagesMigrations,
  ...socialMigrations,
  friendshipMigration,
  privateConversationMigration,
  conversationPreferencesMigration,
  aiIdentityMigration,
  ownerAiDirectMigration,
  ownerAiProfileInvalidationMigration,
  timeCapsulesMigration,
];

class _CountingCipher implements ColumnCipher {
  _CountingCipher(this.delegate);
  final ColumnCipher delegate;
  int encryptCalls = 0;
  int decryptCalls = 0;

  @override
  String encrypt(String plaintext, {required String aad}) {
    encryptCalls++;
    return delegate.encrypt(plaintext, aad: aad);
  }

  @override
  Result<String> decrypt(String sealed, {required String aad}) {
    decryptCalls++;
    return delegate.decrypt(sealed, aad: aad);
  }
}

void main() {
  late Directory directory;
  late SqliteDatabase db;
  late AesGcmColumnCipher rawCipher;
  late _CountingCipher cipher;
  late FakeClock clock;
  late SqliteMessageStore messages;
  late OwnerAiDirectConsent consent;
  late TimeCapsuleService service;
  const text = '三年后见：项目代号鲸落。';

  Future<void> account(String id, String kind) => db.execute(
    '''INSERT INTO account
(id,display_name,kind,is_admin,disabled,password_hash,failed_passwords,locked_until)
VALUES(?,?,?,0,0,?,0,0)''',
    [id, id, kind, kind == 'human' ? 'test' : null],
  );

  Future<void> ai(String accountId, String profileId, String ownerId) async {
    await account(accountId, 'ai');
    await db.execute('INSERT INTO ai_operator(ai_id,operator_id) VALUES(?,?)', [
      accountId,
      ownerId,
    ]);
    await db.execute('INSERT INTO ai_profile(id,account_id) VALUES(?,?)', [
      profileId,
      accountId,
    ]);
  }

  Future<String> grant(String ownerId, String profileId) async {
    final rows = await db.query(
      'SELECT revision FROM owner_ai_direct_grants WHERE owner_account_id=? AND ai_profile_id=?',
      [ownerId, profileId],
    );
    final revision = rows.isEmpty ? 0 : rows.single['revision'] as int;
    final result = await consent.open(
      ownerId: ownerId,
      aiProfileId: profileId,
      expectedRevision: revision,
    );
    expect(result.isOk, isTrue, reason: result.toString());
    return result.value['conversationId'] as String;
  }

  Future<Map<String, Object?>> rawCapsule(String id) async {
    final rows = await db.query('SELECT * FROM time_capsules WHERE id=?', [id]);
    return rows.single;
  }

  Future<List<Map<String, Object?>>> allMessages() =>
      db.query('SELECT * FROM messages ORDER BY rowid');

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('time-capsules-');
    db = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: _migrations,
    );
    rawCipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i));
    cipher = _CountingCipher(rawCipher);
    clock = FakeClock(DateTime.utc(2026, 11, 29, 12));
    messages = SqliteMessageStore(
      database: db,
      cipher: rawCipher,
      clock: clock,
    );
    consent = OwnerAiDirectConsent(database: db, clock: clock);
    service = TimeCapsuleService(
      database: db,
      cipher: cipher,
      store: messages,
      clock: clock,
      writeAudit: SqliteAuditLog.recordInTransaction,
    );
    await account('owner', 'human');
    await account('other', 'human');
    await ai('ai-one', 'profile-one', 'owner');
    await ai('ai-other', 'profile-other', 'other');
  });

  tearDown(() async {
    rawCipher.dispose();
    await db.close();
    await directory.delete(recursive: true);
  });

  test(
    'sealed capsule is encrypted, metadata-only and never decrypted',
    () async {
      final openAt = clock.now().add(const Duration(days: 2));
      final created = await service.create(
        ownerAccountId: 'owner',
        aiAccountId: 'ai-one',
        content: text,
        openAt: openAt,
      );
      expect(created.isOk, isTrue);
      final view = created.value;
      expect(view.keys.toSet(), timeCapsuleViewFields);
      expect(view['status'], 'sealed');
      expect(view['aiAccountId'], 'ai-one');
      expect(DateTime.parse(view['openAt']! as String), openAt);
      final id = view['id'] as String;

      final stored = await rawCapsule(id);
      expect(stored['content'], startsWith('v1:'));
      expect(stored['content'], isNot(text));
      expect(stored['content']! as String, isNot(contains('鲸落')));
      expect(cipher.decryptCalls, 0);

      final listed = await service.list(ownerAccountId: 'owner');
      expect(listed.isOk, isTrue);
      expect(listed.value, hasLength(1));
      expect(listed.value.single.keys.toSet(), timeCapsuleViewFields);
      expect(listed.value.single.values.join(' '), isNot(contains('鲸落')));

      final early = await service.readContent(
        ownerAccountId: 'owner',
        capsuleId: id,
      );
      expect(early.failureOrNull?.code, FailureCode.conflict);
      expect(cipher.decryptCalls, 0, reason: 'sealed rows must never decrypt');

      // 跨 owner：列表不可见、详情一律 404 语义。
      expect((await service.list(ownerAccountId: 'other')).value, isEmpty);
      expect(
        (await service.readContent(
          ownerAccountId: 'other',
          capsuleId: id,
        )).failureOrNull?.code,
        FailureCode.notFound,
      );
      expect(
        (await service.cancel(
          ownerAccountId: 'other',
          capsuleId: id,
        )).failureOrNull?.code,
        FailureCode.notFound,
      );

      final audits = await db.query(
        "SELECT action,target_id,meta FROM audit_log WHERE target_kind='time_capsule'",
      );
      expect(
        audits.map((row) => row['action']),
        contains('time_capsule.create'),
      );
      expect(
        audits.map((row) => row['meta']!).join(' '),
        isNot(contains('鲸落')),
      );
    },
  );

  test(
    'owner can read after open_at; AAD binds id so copied ciphertext fails',
    () async {
      final openAt = clock.now().add(const Duration(hours: 1));
      final id =
          (await service.create(
                ownerAccountId: 'owner',
                aiAccountId: 'ai-one',
                content: text,
                openAt: openAt,
              )).value['id']!
              as String;

      clock.advance(const Duration(hours: 1));
      final content = await service.readContent(
        ownerAccountId: 'owner',
        capsuleId: id,
      );
      expect(content.isOk, isTrue);
      expect(content.value['content'], text);
      expect(content.value['status'], 'sealed');
      expect(cipher.decryptCalls, 1);

      expect(
        (await service.readContent(
          ownerAccountId: 'other',
          capsuleId: id,
        )).failureOrNull?.code,
        FailureCode.notFound,
      );

      // 另一条同样由 owner 创建、已到期的胶囊：把 A 的密文复制到 B，
      // AAD 绑定 id 使解密失败（失败关闭，不返回部分数据）。
      final idB =
          (await service.create(
                ownerAccountId: 'owner',
                aiAccountId: 'ai-one',
                content: '另一个胶囊',
                openAt: openAt.add(const Duration(seconds: 1)),
              )).value['id']!
              as String;
      clock.advance(const Duration(seconds: 2));
      await db.execute(
        'UPDATE time_capsules SET content=(SELECT content FROM time_capsules WHERE id=?) WHERE id=?',
        [id, idB],
      );
      final tampered = await service.readContent(
        ownerAccountId: 'owner',
        capsuleId: idB,
      );
      expect(tampered.failureOrNull?.code, FailureCode.internal);
    },
  );

  test(
    'cancel only works while sealed and before open; cancelled stays sealed',
    () async {
      final openAt = clock.now().add(const Duration(days: 1));
      final id =
          (await service.create(
                ownerAccountId: 'owner',
                aiAccountId: 'ai-one',
                content: text,
                openAt: openAt,
              )).value['id']!
              as String;
      final conversationId = await grant('owner', 'profile-one');

      final cancelled = await service.cancel(
        ownerAccountId: 'owner',
        capsuleId: id,
      );
      expect(cancelled.isOk, isTrue);
      final row = await rawCapsule(id);
      expect(row['status'], 'cancelled');
      expect(row['delivered_message_id'], isNull);
      final listed = await service.list(ownerAccountId: 'owner');
      expect(listed.value.single['status'], 'cancelled');
      expect(
        (await service.cancel(
          ownerAccountId: 'owner',
          capsuleId: id,
        )).failureOrNull?.code,
        FailureCode.conflict,
      );

      clock.advance(const Duration(days: 1, minutes: 1));
      expect(
        (await service.readContent(
          ownerAccountId: 'owner',
          capsuleId: id,
        )).failureOrNull?.code,
        FailureCode.conflict,
      );
      expect(await service.deliverDue(), 0);
      expect(await allMessages(), isEmpty);
      expect(conversationId, isNotEmpty);

      // 已到期但未取消的胶囊不能再取消（避免吞掉待投递内容）。
      final dueId =
          (await service.create(
                ownerAccountId: 'owner',
                aiAccountId: 'ai-one',
                content: '到期后不可取消',
                openAt: clock.now().add(const Duration(seconds: 1)),
              )).value['id']!
              as String;
      clock.advance(const Duration(seconds: 1));
      expect(
        (await service.cancel(
          ownerAccountId: 'owner',
          capsuleId: dueId,
        )).failureOrNull?.code,
        FailureCode.conflict,
      );
    },
  );

  test(
    'due capsule delivers one AI text message to the consented private chat, idempotently',
    () async {
      final conversationId = await grant('owner', 'profile-one');
      final openAt = clock.now().add(const Duration(hours: 2));
      final id =
          (await service.create(
                ownerAccountId: 'owner',
                aiAccountId: 'ai-one',
                content: text,
                openAt: openAt,
              )).value['id']!
              as String;

      expect(await service.deliverDue(), 0, reason: 'not due yet');
      expect(await allMessages(), isEmpty);

      clock.advance(const Duration(hours: 2));
      expect(await service.deliverDue(), 1);
      var delivered = await rawCapsule(id);
      expect(delivered['status'], 'delivered');
      expect(delivered['delivered_at'], isNotNull);
      final messageId = delivered['delivered_message_id'] as String;

      final page = await messages.since(
        conversationId: conversationId,
        afterSeq: 0,
      );
      expect(page.value.messages, hasLength(1));
      final message = page.value.messages.single;
      expect(message.messageId, messageId);
      expect(message.senderId, 'ai-one');
      expect(message.clientMsgId, 'capsule:$id');
      expect(message.kind.wire, 'text');
      expect(message.body, {
        'text': text,
        'source': 'time_capsule',
        'capsuleId': id,
      });

      // 消息正文同样密文入库，库内无明文。
      final stored = await allMessages();
      expect(stored.single['body']! as String, isNot(contains('鲸落')));

      // 幂等：再次 tick 不再产生第二条消息。
      expect(await service.deliverDue(), 0);
      expect(await allMessages(), hasLength(1));
      delivered = await rawCapsule(id);
      expect(delivered['delivered_message_id'], messageId);

      // 即使状态被外部回滚成 sealed，重复投递也只命中幂等，不产生新消息。
      await db.execute(
        "UPDATE time_capsules SET status='sealed', delivered_message_id=NULL, delivered_at=NULL WHERE id=?",
        [id],
      );
      expect(await service.deliverDue(), 0);
      expect(await allMessages(), hasLength(1));
      delivered = await rawCapsule(id);
      expect(delivered['status'], 'delivered');
      expect(delivered['delivered_message_id'], messageId);

      final audits = await db.query(
        "SELECT action,meta FROM audit_log WHERE target_kind='time_capsule'",
      );
      expect(
        audits.map((row) => row['action']),
        contains('time_capsule.deliver'),
      );
      expect(
        audits.map((row) => row['meta']!).join(' '),
        isNot(contains('鲸落')),
      );
    },
  );

  test(
    'no consent, revoked consent, disabled AI or block keep it sealed and silent',
    () async {
      final openAt = clock.now().add(const Duration(minutes: 30));
      final id =
          (await service.create(
                ownerAccountId: 'owner',
                aiAccountId: 'ai-one',
                content: text,
                openAt: openAt,
              )).value['id']!
              as String;
      clock.advance(const Duration(minutes: 30));

      // 未授权（默认关闭）：不投递、不建会话、不解密。
      expect(await service.deliverDue(), 0);
      expect((await rawCapsule(id))['status'], 'sealed');
      expect(await db.query('SELECT * FROM direct_conversations'), isEmpty);
      expect(await allMessages(), isEmpty);
      expect(cipher.decryptCalls, 0);

      // 授权后下一 tick 正常投递。
      final conversationId = await grant('owner', 'profile-one');
      expect(await service.deliverDue(), 1);
      expect((await rawCapsule(id))['status'], 'delivered');
      expect(
        await db.query('SELECT * FROM direct_conversations'),
        hasLength(1),
      );

      // 撤销授权后，新到期胶囊保持 sealed。
      await consent.revoke(
        ownerId: 'owner',
        aiProfileId: 'profile-one',
        expectedRevision: 1,
      );
      final revokedId =
          (await service.create(
                ownerAccountId: 'owner',
                aiAccountId: 'ai-one',
                content: '撤销后不应投递',
                openAt: clock.now().add(const Duration(minutes: 5)),
              )).value['id']!
              as String;
      clock.advance(const Duration(minutes: 5));
      expect(await service.deliverDue(), 0);
      expect((await rawCapsule(revokedId))['status'], 'sealed');
      expect(await allMessages(), hasLength(1));

      // 重新授权后，停用 AI（trigger 同步撤销同意）也不投递。
      await grant('owner', 'profile-one');
      final disabledId =
          (await service.create(
                ownerAccountId: 'owner',
                aiAccountId: 'ai-one',
                content: '停用后不应投递',
                openAt: clock.now().add(const Duration(seconds: 1)),
              )).value['id']!
              as String;
      await db.execute('UPDATE account SET disabled=1 WHERE id=?', ['ai-one']);
      clock.advance(const Duration(seconds: 1));
      expect(await service.deliverDue(), 0);
      expect((await rawCapsule(disabledId))['status'], 'sealed');
      expect(await allMessages(), hasLength(1));

      // 恢复 AI 并重新授权后，owner 拉黑 AI 同样不投递。
      await db.execute('UPDATE account SET disabled=0 WHERE id=?', ['ai-one']);
      await grant('owner', 'profile-one');
      await db.execute(
        'INSERT INTO account_blocks(blocker,target,created_at) VALUES(?,?,0)',
        ['owner', 'ai-one'],
      );
      final blockedId =
          (await service.create(
                ownerAccountId: 'owner',
                aiAccountId: 'ai-one',
                content: '拉黑后不应投递',
                openAt: clock.now().add(const Duration(seconds: 1)),
              )).value['id']!
              as String;
      clock.advance(const Duration(seconds: 1));
      expect(await service.deliverDue(), 0);
      expect((await rawCapsule(blockedId))['status'], 'sealed');
      expect(await allMessages(), hasLength(1));
      expect(conversationId, isNotEmpty);
    },
  );

  test('cross-owner targets and reads are isolated', () async {
    // owner 不能把胶囊写给不属于自己的 AI。
    final foreign = await service.create(
      ownerAccountId: 'owner',
      aiAccountId: 'ai-other',
      content: '越权目标',
      openAt: clock.now().add(const Duration(hours: 1)),
    );
    expect(foreign.failureOrNull?.code, FailureCode.notFound);

    final id =
        (await service.create(
              ownerAccountId: 'owner',
              aiAccountId: 'ai-one',
              content: text,
              openAt: clock.now().add(const Duration(hours: 1)),
            )).value['id']!
            as String;
    final otherAiId =
        (await service.create(
              ownerAccountId: 'other',
              aiAccountId: 'ai-other',
              content: 'other 的胶囊',
              openAt: clock.now().add(const Duration(hours: 1)),
            )).value['id']!
            as String;

    final mine = await service.list(ownerAccountId: 'owner');
    expect(mine.value.map((row) => row['id']), [id]);
    final theirs = await service.list(ownerAccountId: 'other');
    expect(theirs.value.map((row) => row['id']), [otherAiId]);
    expect(
      (await service.readContent(
        ownerAccountId: 'other',
        capsuleId: id,
      )).failureOrNull?.code,
      FailureCode.notFound,
    );
    expect(
      (await service.cancel(
        ownerAccountId: 'owner',
        capsuleId: otherAiId,
      )).failureOrNull?.code,
      FailureCode.notFound,
    );

    // 即使跨到别的 owner，也不能解密（AAD 之外还有 owner 过滤）。
    clock.advance(const Duration(hours: 1));
    final content = await service.readContent(
      ownerAccountId: 'owner',
      capsuleId: id,
    );
    expect(content.value['content'], text);
  });

  test('bad input is rejected before any row is written', () async {
    final now = clock.now();
    final results = <Result<Map<String, Object?>>>[
      await service.create(
        ownerAccountId: 'owner',
        aiAccountId: 'ai-one',
        content: '过去的时间',
        openAt: now.subtract(const Duration(seconds: 1)),
      ),
      await service.create(
        ownerAccountId: 'owner',
        aiAccountId: 'ai-one',
        content: '十年以外',
        openAt: now.add(const Duration(days: 3651)),
      ),
      await service.create(
        ownerAccountId: 'owner',
        aiAccountId: 'ai-one',
        content: '',
        openAt: now.add(const Duration(days: 1)),
      ),
      await service.create(
        ownerAccountId: 'owner',
        aiAccountId: 'ai-one',
        content: '   ',
        openAt: now.add(const Duration(days: 1)),
      ),
      await service.create(
        ownerAccountId: 'owner',
        aiAccountId: 'ai-one',
        content: '文' * 4001,
        openAt: now.add(const Duration(days: 1)),
      ),
      await service.create(
        ownerAccountId: 'owner',
        aiAccountId: 'ai/one',
        content: '坏 AI id',
        openAt: now.add(const Duration(days: 1)),
      ),
      await service.create(
        ownerAccountId: 'owner',
        aiAccountId: 'other',
        content: '人类不是 AI',
        openAt: now.add(const Duration(days: 1)),
      ),
      await service.create(
        ownerAccountId: 'owner',
        aiAccountId: 'missing-ai',
        content: '不存在的 AI',
        openAt: now.add(const Duration(days: 1)),
      ),
      await service.create(
        ownerAccountId: 'ai-one',
        aiAccountId: 'ai-one',
        content: 'AI 不能拥有胶囊',
        openAt: now.add(const Duration(days: 1)),
      ),
    ];
    expect(
      results.take(6).map((result) => result.failureOrNull?.code),
      everyElement(FailureCode.invalidArgument),
    );
    // 未归属/不存在的目标 AI（含人类与 AI owner）按 notFound 失败关闭。
    expect(
      results.skip(6).map((result) => result.failureOrNull?.code),
      everyElement(FailureCode.notFound),
    );
    for (final result in results) {
      expect(result.isErr, isTrue);
    }
    expect(await db.query('SELECT * FROM time_capsules'), isEmpty);

    // list/read/cancel 的坏 id 也不触达存储。
    expect(
      (await service.list(ownerAccountId: 'bad/id')).failureOrNull?.code,
      FailureCode.invalidArgument,
    );
    expect(
      (await service.readContent(
        ownerAccountId: 'owner',
        capsuleId: 'bad/id',
      )).failureOrNull?.code,
      FailureCode.invalidArgument,
    );
    expect(
      (await service.cancel(
        ownerAccountId: 'owner',
        capsuleId: 'bad/id',
      )).failureOrNull?.code,
      FailureCode.invalidArgument,
    );

    // 边界：恰好 4000 字符与恰好 10 年内应被接受。
    final atLimit = await service.create(
      ownerAccountId: 'owner',
      aiAccountId: 'ai-one',
      content: '文' * TimeCapsuleService.maxContentLength,
      openAt: now.add(TimeCapsuleService.maxOpenAhead),
    );
    expect(atLimit.isOk, isTrue);
    expect(await db.query('SELECT * FROM time_capsules'), hasLength(1));
  });
}
