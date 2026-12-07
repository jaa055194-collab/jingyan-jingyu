/// CR-09 生成式礼物服务契约：真实 SQLite + AES-GCM。
///
/// 这些测试分别防止：登记时绕过审批、审批时谎称投递、转赠提前暴露、
/// 非接收方代领、生成标注或未验证状态丢失、跨 owner 串数据，以及标题明文落库。
library;

import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/creative/gifts/gifts_migrations.dart';
import 'package:jingyu_host/src/creative/gifts/gifts_service.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/models/image_generation_migration.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_audit_log.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

const _migrations = [
  ...allMigrations,
  ...accountsMigrations,
  ...messagesMigrations,
  imageGenerationMigration,
  giftsMigration,
];

void main() {
  late Directory directory;
  late String databasePath;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late GiftsService service;
  var nextId = 0;

  Future<void> human(String id) => db.execute(
    '''INSERT INTO account
    (id,display_name,kind,is_admin,disabled,password_hash,failed_passwords,locked_until)
    VALUES(?,?,'human',0,0,'test',0,0)''',
    [id, id],
  );

  Future<void> ai(String id, String ownerId) async {
    await db.execute(
      '''INSERT INTO account
      (id,display_name,kind,is_admin,disabled,password_hash,failed_passwords,locked_until)
      VALUES(?,?,'ai',0,0,NULL,0,0)''',
      [id, id],
    );
    await db.execute('INSERT INTO ai_operator(ai_id,operator_id) VALUES(?,?)', [
      id,
      ownerId,
    ]);
  }

  Future<void> attachment(
    String id,
    String owner, {
    String kind = 'image',
    String mime = 'image/png',
  }) => db.execute(
    '''INSERT INTO attachments
    (id,owner_account_id,conversation_id,kind,mime,size,sha256,rel_path,
     width,height,duration_ms,extracted_text,extraction_status,created_at)
    VALUES(?,?,NULL,?,?,1,'test-sha',?,NULL,NULL,NULL,NULL,'complete',?)''',
    [id, owner, kind, mime, '$owner/$id', clock.now().toIso8601String()],
  );

  Future<void> generation({
    String owner = 'owner',
    String ai = 'ai-one',
    String attachment = 'generated-media-1',
    String status = 'completed',
  }) => db.execute(
    '''INSERT INTO image_generations
    (id,owner_id,ai_profile_id,ai_account_id,request_id,request_payload,status,
     usage_day,provider_id,model,attachment_id,policy_category,created_at,
     completed_at)
    VALUES(?,?,?,?,?,?,?,?,?,?,?,NULL,?,?)''',
    [
      'generation-$attachment-$ai-$status',
      owner,
      'profile-$ai',
      ai,
      'request-$attachment-$ai-$status',
      'sealed',
      status,
      '2026-12-02',
      'provider',
      'image-model',
      status == 'completed' ? attachment : null,
      clock.now().toUtc().toIso8601String(),
      status == 'completed' ? clock.now().toUtc().toIso8601String() : null,
    ],
  );

  GiftsService makeService() => GiftsService(
    database: db,
    cipher: cipher,
    clock: clock,
    newId: () => 'gift-${++nextId}',
    writeAudit: SqliteAuditLog.recordInTransaction,
  );

  Future<Map<String, Object?>> register({
    String owner = 'owner',
    String aiId = 'ai-one',
    String kind = 'sticker',
    String payloadRef = 'generated-media-1',
    String title = '偷偷画的小鲸',
    bool realPersonPortrait = false,
    bool publicFigure = false,
    bool minor = false,
    bool impersonation = false,
  }) async {
    final result = await service.register(
      ownerAccountId: owner,
      aiAccountId: aiId,
      kind: kind,
      payloadRef: payloadRef,
      title: title,
      realPersonPortrait: realPersonPortrait,
      publicFigure: publicFigure,
      minor: minor,
      impersonation: impersonation,
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    return result.value;
  }

  Future<Map<String, Object?>> approvedGift({
    String owner = 'owner',
    String aiId = 'ai-one',
    String payloadRef = 'generated-media-1',
    String title = '偷偷画的小鲸',
  }) async {
    final gift = await register(
      owner: owner,
      aiId: aiId,
      payloadRef: payloadRef,
      title: title,
    );
    final result = await service.approve(
      ownerAccountId: owner,
      giftId: gift['id']! as String,
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    return result.value;
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('gifts-service-');
    databasePath = '${directory.path}/gifts.sqlite';
    db = await SqliteDatabase.open(databasePath, migrations: _migrations);
    cipher = AesGcmColumnCipher(List<int>.generate(32, (index) => index + 1));
    clock = FakeClock(DateTime.utc(2026, 12, 2, 1));
    nextId = 0;
    service = makeService();
    for (final id in ['owner', 'recipient', 'other']) {
      await human(id);
    }
    await ai('ai-one', 'owner');
    await ai('ai-other', 'other');
    await attachment('generated-media-1', 'owner');
    await attachment('other-generated-media-1', 'other');
  });

  tearDown(() async {
    cipher.dispose();
    await db.close();
    await directory.delete(recursive: true);
  });

  test(
    'registration needs approval before transfer and never claims delivery',
    () async {
      final pending = await register();
      expect(pending['id'], 'gift-1');
      expect(pending['kind'], 'sticker');
      expect(pending['payloadRef'], 'generated-media-1');
      expect(pending['title'], '偷偷画的小鲸');
      expect(pending['status'], 'pendingApproval');
      expect(pending['approvalRequired'], isTrue);
      expect(pending['generated'], isTrue);
      expect(pending['generatedLabel'] as String, contains('生成'));
      expect(pending['generationVerified'], isFalse);
      expect(pending['deliveryVerified'], isFalse);
      expect(pending['approvedAt'], isNull);
      expect(pending.containsKey('deliveredAt'), isFalse);

      // 未批准不能通过转赠绕过审批门槛。
      final earlyTransfer = await service.transfer(
        ownerAccountId: 'owner',
        giftId: 'gift-1',
        toAccountId: 'recipient',
      );
      expect(earlyTransfer.failureOrNull?.code, FailureCode.conflict);

      final raw = (await db.query('SELECT * FROM gifts WHERE id=?', [
        'gift-1',
      ])).single;
      expect(raw['status'], 'pendingApproval');
      expect(raw.containsKey('delivered_at'), isFalse);
      expect(raw['title'] as String, startsWith('v1:'));
      expect(raw['title'] as String, isNot(contains('偷偷画的小鲸')));

      clock.advance(const Duration(minutes: 1));
      final approved = await service.approve(
        ownerAccountId: 'owner',
        giftId: 'gift-1',
      );
      expect(approved.isOk, isTrue, reason: '${approved.failureOrNull}');
      expect(approved.value['status'], 'approved');
      expect(approved.value['approvedAt'], '2026-12-02T01:01:00.000Z');
      expect(approved.value.containsKey('deliveredAt'), isFalse);
      expect(approved.value['generated'], isTrue);
      expect(approved.value['generationVerified'], isFalse);
      expect(approved.value['deliveryVerified'], isFalse);

      final fetched = await service.get(accountId: 'owner', giftId: 'gift-1');
      expect(fetched.value['title'], '偷偷画的小鲸');
      expect(fetched.value['status'], 'approved');
      expect(fetched.value['deliveryVerified'], isFalse);
      expect(
        (await service.list(accountId: 'owner')).value.map((row) => row['id']),
        ['gift-1'],
      );
      final audit = await db.query(
        "SELECT * FROM audit_log WHERE target_kind='gift' ORDER BY id",
      );
      expect(audit.map((row) => row['action']), [
        'gift.register',
        'gift.approve',
      ]);
      expect(jsonEncode(audit), isNot(contains('偷偷画的小鲸')));
    },
  );

  test(
    'completed generation proves provenance but never delivery before or after approval',
    () async {
      await generation();
      final pending = await register();
      expect(pending['generationVerified'], isTrue);
      expect(pending['deliveryVerified'], isFalse);
      expect(pending['generatedLabel'], GiftsService.generatedLabel);
      expect(pending['status'], 'pendingApproval');
      expect(pending['approvalRequired'], isTrue);
      expect(pending.containsKey('deliveredAt'), isFalse);

      final earlyTransfer = await service.transfer(
        ownerAccountId: 'owner',
        giftId: 'gift-1',
        toAccountId: 'recipient',
      );
      expect(earlyTransfer.failureOrNull?.code, FailureCode.conflict);

      clock.advance(const Duration(minutes: 1));
      final approved = await service.approve(
        ownerAccountId: 'owner',
        giftId: 'gift-1',
      );
      expect(approved.isOk, isTrue, reason: '${approved.failureOrNull}');
      expect(approved.value['status'], 'approved');
      expect(approved.value['generationVerified'], isTrue);
      expect(approved.value['deliveryVerified'], isFalse);
      expect(approved.value.containsKey('deliveredAt'), isFalse);
      final fetched = await service.get(accountId: 'owner', giftId: 'gift-1');
      expect(fetched.value['generationVerified'], isTrue);
      expect(fetched.value['deliveryVerified'], isFalse);
      expect(
        (await service.list(
          accountId: 'owner',
        )).value.single['generationVerified'],
        isTrue,
      );

      await service.transfer(
        ownerAccountId: 'owner',
        giftId: 'gift-1',
        toAccountId: 'recipient',
      );
      expect(
        (await service.get(
          accountId: 'recipient',
          giftId: 'gift-1',
        )).failureOrNull?.code,
        FailureCode.notFound,
      );
      final accepted = await service.accept(
        accountId: 'recipient',
        giftId: 'gift-1',
      );
      expect(accepted.value['status'], 'transferAccepted');
      expect(accepted.value['generationVerified'], isTrue);
      expect(accepted.value['deliveryVerified'], isFalse);
      expect(accepted.value.containsKey('deliveredAt'), isFalse);
    },
  );

  test(
    'foreign missing or unfinished generation never proves provenance',
    () async {
      final missing = await register();
      expect(missing['generationVerified'], isFalse);
      expect(missing['deliveryVerified'], isFalse);

      await generation(ai: 'ai-second');
      final differentAi = await register();
      expect(differentAi['generationVerified'], isFalse);
      expect(differentAi['deliveryVerified'], isFalse);

      await generation(owner: 'other', ai: 'ai-other');
      final foreign = await register();
      expect(foreign['generationVerified'], isFalse);
      expect(foreign['deliveryVerified'], isFalse);

      await generation(status: 'generating');
      final generating = await register();
      expect(generating['generationVerified'], isFalse);
      expect(generating['deliveryVerified'], isFalse);

      await generation(status: 'failed');
      final failed = await register();
      expect(failed['generationVerified'], isFalse);
      expect(failed['deliveryVerified'], isFalse);
      expect(failed['status'], 'pendingApproval');
      expect(failed['approvalRequired'], isTrue);
    },
  );

  test(
    'all four gift kinds are supported and every view is marked generated',
    () async {
      for (final kind in ['sticker', 'wallpaper', 'card', 'portrait']) {
        final gift = await register(kind: kind, title: '礼物-$kind');
        expect(gift['kind'], kind);
        expect(gift['generated'], isTrue);
        expect(gift['generatedLabel'] as String, contains('生成'));
        expect(gift['generationVerified'], isFalse);
        expect(gift['deliveryVerified'], isFalse);
        expect(gift['status'], 'pendingApproval');
      }
      final aiViews = await service.list(accountId: 'ai-one');
      expect(aiViews.value, hasLength(4));
      expect(aiViews.value.every((row) => row['generated'] == true), isTrue);
      expect(
        aiViews.value.every(
          (row) =>
              row['generationVerified'] == false &&
              row['deliveryVerified'] == false,
        ),
        isTrue,
      );
    },
  );

  test(
    'payloadRef must be an image attachment owned by the gift owner',
    () async {
      await attachment(
        'owner-text-1',
        'owner',
        kind: 'text',
        mime: 'text/plain',
      );
      await attachment(
        'owner-voice-1',
        'owner',
        kind: 'voice',
        mime: 'audio/ogg',
      );
      await attachment(
        'owner-fake-image-1',
        'owner',
        kind: 'image',
        mime: 'text/plain',
      );

      for (final payloadRef in [
        'missing-media-1',
        'other-generated-media-1',
        'owner-text-1',
        'owner-voice-1',
        'owner-fake-image-1',
      ]) {
        final result = await service.register(
          ownerAccountId: 'owner',
          aiAccountId: 'ai-one',
          kind: 'card',
          payloadRef: payloadRef,
          title: '不能登记',
        );
        expect(
          result.failureOrNull?.code,
          FailureCode.invalidArgument,
          reason: payloadRef,
        );
      }
      expect(await db.query('SELECT id FROM gifts'), isEmpty);

      final ownImage = await register(kind: 'portrait');
      expect(ownImage['payloadRef'], 'generated-media-1');
      expect(ownImage['generationVerified'], isFalse);
      expect(ownImage['deliveryVerified'], isFalse);
    },
  );

  test(
    'invalid fields and declared FR-59 policy violations are rejected',
    () async {
      final invalid = <Result<Map<String, Object?>>>[
        await service.register(
          ownerAccountId: 'owner',
          aiAccountId: 'ai-one',
          kind: 'video',
          payloadRef: 'media-1',
          title: 'ok',
        ),
        await service.register(
          ownerAccountId: 'owner',
          aiAccountId: 'ai-one',
          kind: 'card',
          payloadRef: 'bad/ref',
          title: 'ok',
        ),
        await service.register(
          ownerAccountId: 'owner',
          aiAccountId: 'ai-one',
          kind: 'card',
          payloadRef: 'media-1',
          title: ' ',
        ),
        await service.register(
          ownerAccountId: 'owner',
          aiAccountId: 'ai-one',
          kind: 'card',
          payloadRef: 'media-1',
          title: 'x' * 101,
        ),
      ];
      for (final flag in [
        'realPersonPortrait',
        'publicFigure',
        'minor',
        'impersonation',
      ]) {
        invalid.add(
          await service.register(
            ownerAccountId: 'owner',
            aiAccountId: 'ai-one',
            kind: 'portrait',
            payloadRef: 'media-1',
            title: 'ok',
            realPersonPortrait: flag == 'realPersonPortrait',
            publicFigure: flag == 'publicFigure',
            minor: flag == 'minor',
            impersonation: flag == 'impersonation',
          ),
        );
      }
      expect(
        invalid.map((result) => result.failureOrNull?.code),
        everyElement(FailureCode.invalidArgument),
      );
      expect(await db.query('SELECT id FROM gifts'), isEmpty);
      expect(
        (await service.get(
          accountId: 'owner',
          giftId: 'bad/id',
        )).failureOrNull?.code,
        FailureCode.invalidArgument,
      );
      expect(
        (await service.list(accountId: 'bad/id')).failureOrNull?.code,
        FailureCode.invalidArgument,
      );
    },
  );

  test(
    'foreign or disabled AI is not found and owners stay isolated',
    () async {
      for (final target in ['ai-other', 'other', 'missing']) {
        final result = await service.register(
          ownerAccountId: 'owner',
          aiAccountId: target,
          kind: 'card',
          payloadRef: 'media-1',
          title: 'ok',
        );
        expect(result.failureOrNull?.code, FailureCode.notFound);
      }
      await db.execute('UPDATE account SET disabled=1 WHERE id=?', ['ai-one']);
      final disabled = await service.register(
        ownerAccountId: 'owner',
        aiAccountId: 'ai-one',
        kind: 'card',
        payloadRef: 'media-1',
        title: 'ok',
      );
      expect(disabled.failureOrNull?.code, FailureCode.notFound);
      await db.execute('UPDATE account SET disabled=0 WHERE id=?', ['ai-one']);

      final ownGift = await approvedGift();
      final ownId = ownGift['id']! as String;
      final foreignGift = await approvedGift(
        owner: 'other',
        aiId: 'ai-other',
        payloadRef: 'other-generated-media-1',
      );
      final foreignId = foreignGift['id']! as String;
      expect(foreignId, isNot(ownId));
      expect(
        (await service.list(accountId: 'other')).value.map((row) => row['id']),
        [foreignId],
      );
      for (final result in [
        await service.get(accountId: 'other', giftId: ownId),
        await service.approve(ownerAccountId: 'other', giftId: ownId),
        await service.reject(ownerAccountId: 'other', giftId: ownId),
        await service.transfer(
          ownerAccountId: 'other',
          giftId: ownId,
          toAccountId: 'recipient',
        ),
      ]) {
        expect(result.failureOrNull?.code, FailureCode.notFound);
      }
    },
  );

  test('rejected gifts are never approved or transferrable', () async {
    await register();
    final rejected = await service.reject(
      ownerAccountId: 'owner',
      giftId: 'gift-1',
    );
    expect(rejected.isOk, isTrue);
    expect(rejected.value['status'], 'rejected');
    expect(rejected.value['approvedAt'], isNull);
    expect(rejected.value.containsKey('deliveredAt'), isFalse);
    expect(rejected.value['deliveryVerified'], isFalse);
    expect(rejected.value['rejectedAt'], isNotNull);
    for (final result in [
      await service.approve(ownerAccountId: 'owner', giftId: 'gift-1'),
      await service.transfer(
        ownerAccountId: 'owner',
        giftId: 'gift-1',
        toAccountId: 'recipient',
      ),
    ]) {
      expect(result.failureOrNull?.code, FailureCode.conflict);
    }
    final raw = (await db.query('SELECT * FROM gifts')).single;
    expect(raw['approved_at'], isNull);
    expect(raw.containsKey('delivered_at'), isFalse);
  });

  test('transfer is invisible until its addressed recipient accepts', () async {
    await approvedGift();
    final pending = await service.transfer(
      ownerAccountId: 'owner',
      giftId: 'gift-1',
      toAccountId: 'recipient',
    );
    expect(pending.isOk, isTrue, reason: '${pending.failureOrNull}');
    expect(pending.value['status'], 'transferPending');
    expect(pending.value['transferToAccountId'], 'recipient');
    expect(pending.value['transferAcceptedAt'], isNull);
    expect(pending.value['deliveryVerified'], isFalse);

    expect(
      (await service.get(
        accountId: 'recipient',
        giftId: 'gift-1',
      )).failureOrNull?.code,
      FailureCode.notFound,
    );
    expect((await service.list(accountId: 'recipient')).value, isEmpty);
    for (final actor in ['owner', 'other', 'ai-one']) {
      expect(
        (await service.accept(
          accountId: actor,
          giftId: 'gift-1',
        )).failureOrNull?.code,
        FailureCode.notFound,
      );
    }

    clock.advance(const Duration(minutes: 2));
    final accepted = await service.accept(
      accountId: 'recipient',
      giftId: 'gift-1',
    );
    expect(accepted.isOk, isTrue, reason: '${accepted.failureOrNull}');
    expect(accepted.value['status'], 'transferAccepted');
    expect(accepted.value['transferAcceptedAt'], '2026-12-02T01:02:00.000Z');
    expect(accepted.value['deliveryVerified'], isFalse);
    expect(
      (await service.get(
        accountId: 'recipient',
        giftId: 'gift-1',
      )).value['title'],
      '偷偷画的小鲸',
    );
    expect(
      (await service.list(accountId: 'recipient')).value.single['id'],
      'gift-1',
    );
    expect(
      (await service.get(accountId: 'other', giftId: 'gift-1')).isErr,
      isTrue,
    );

    // 接受操作可安全重放，不新增审计，也不倒退状态。
    final replay = await service.accept(
      accountId: 'recipient',
      giftId: 'gift-1',
    );
    expect(replay.value['status'], 'transferAccepted');
    expect(
      await db.query("SELECT id FROM audit_log WHERE action='gift.accept'"),
      hasLength(1),
    );
  });

  test(
    'real SQLite restart preserves gift state and encrypted title',
    () async {
      await approvedGift();
      final before = (await db.query(
        'SELECT title FROM gifts',
      )).single['title'];
      expect(before as String, isNot(contains('偷偷画的小鲸')));
      await db.close();
      db = await SqliteDatabase.open(databasePath, migrations: _migrations);
      service = makeService();
      final restored = await service.get(accountId: 'owner', giftId: 'gift-1');
      expect(restored.isOk, isTrue, reason: '${restored.failureOrNull}');
      expect(restored.value['status'], 'approved');
      expect(restored.value['title'], '偷偷画的小鲸');
      expect(restored.value['generationVerified'], isFalse);
      expect(restored.value['deliveryVerified'], isFalse);
      expect(restored.value.containsKey('deliveredAt'), isFalse);
      expect(
        await db.query(
          'SELECT version FROM schema_migrations WHERE version=808',
        ),
        hasLength(1),
      );
      expect(
        (await db.query('SELECT title FROM gifts')).single['title'],
        before,
      );
    },
  );
}
