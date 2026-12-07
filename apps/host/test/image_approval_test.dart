/// AC-12 生图审批收件箱测试（真实 SQLite + FakeClock + 受控 applier）。
///
/// 覆盖：加密标题/详情/载荷、同一生成结果单条 pending、收件箱元数据投影、
/// 仅 approve 才调用 applier、applier 失败保持 pending、过期/重复裁决、
/// owner 隔离，以及 `ImageApprovalService.create` 满足 M05 的端口签名。
library;

import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/ai/companion/about_me.dart';
import 'package:jingyu_host/src/ai/companion/commitments.dart';
import 'package:jingyu_host/src/ai/companion/companion_migrations.dart';
import 'package:jingyu_host/src/ai/companion/diary.dart';
import 'package:jingyu_host/src/ai/companion/image_approval.dart';
import 'package:jingyu_host/src/ai/companion/proposal_inbox.dart';
import 'package:jingyu_host/src/composition/image_approval_applier.dart';
import 'package:jingyu_host/src/messages/attachments.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/moments/moments_migration.dart';
import 'package:jingyu_host/src/moments/moments_service.dart';
import 'package:jingyu_host/src/social/friendship_migrations.dart';
import 'package:jingyu_host/src/social/social_migrations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_audit_log.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

final class _Applier {
  _Applier(this.responder);

  final Result<void> Function(ImageApprovalTarget target) responder;
  final List<ImageApprovalTarget> calls = <ImageApprovalTarget>[];

  Future<Result<void>> call(
    Tx tx, {
    required String ownerAccountId,
    required String aiAccountId,
    required String generationId,
    required String scene,
    required String targetKind,
    String? targetId,
    required Map<String, Object?> payload,
  }) async {
    final target = (
      ownerAccountId: ownerAccountId,
      aiAccountId: aiAccountId,
      generationId: generationId,
      scene: scene,
      targetKind: targetKind,
      targetId: targetId,
      payload: Map<String, Object?>.unmodifiable(payload),
    );
    calls.add(target);
    return responder(target);
  }
}

typedef ImageApprovalTarget = ({
  String ownerAccountId,
  String aiAccountId,
  String generationId,
  String scene,
  String targetKind,
  String? targetId,
  Map<String, Object?> payload,
});

void main() {
  late Directory directory;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late _Applier applier;
  late ImageApprovalService service;

  ImageApprovalService makeService() => ImageApprovalService(
    database: db,
    cipher: cipher,
    clock: clock,
    writeAudit: SqliteAuditLog.recordInTransaction,
    applier: applier.call,
  );

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('image-approval-');
    db = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: [
        ...allMigrations,
        ...accountsMigrations,
        ...messagesMigrations,
        ...socialMigrations,
        friendshipMigration,
        momentsMigration,
        momentsIdempotencyMigration,
        momentsImageMigration,
        aiIdentityMigration,
        companionMigration,
        companionDiaryIllustrationMigration,
        companionImageApprovalsMigration,
      ],
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (index) => index + 1));
    clock = FakeClock(DateTime.utc(2026, 11, 29, 2));
    applier = _Applier((_) => const Ok<void>(null));
    service = makeService();
    await db.execute(
      'INSERT INTO account '
      '(id,display_name,kind,is_admin,disabled,password_hash,failed_passwords,locked_until) '
      "VALUES('owner','Owner','human',0,0,'hash',0,0)",
    );
    await db.execute(
      'INSERT INTO account '
      '(id,display_name,kind,is_admin,disabled,password_hash,failed_passwords,locked_until) '
      "VALUES('other','Other','human',0,0,'hash',0,0)",
    );
    await db.execute(
      'INSERT INTO account '
      '(id,display_name,kind,is_admin,disabled,password_hash,failed_passwords,locked_until) '
      "VALUES('ai-account','小鲸','ai',0,0,NULL,0,0)",
    );
    await db.execute('INSERT INTO ai_operator(ai_id,operator_id) VALUES(?,?)', [
      'ai-account',
      'owner',
    ]);
    await db.execute("INSERT INTO ai_profile VALUES('profile','ai-account')");
  });

  tearDown(() async {
    cipher.dispose();
    await db.close();
    await directory.delete(recursive: true);
  });

  Future<String> create({
    String ownerAccountId = 'owner',
    String aiAccountId = 'ai-account',
    String generationId = 'gen-1',
    String targetKind = 'diary',
    String? targetId = 'diary-1',
    String title = '她想给今天的日记配一张图',
    String? detail,
    Map<String, Object?> payload = const {'attachmentId': 'att-owner'},
  }) async {
    final id = await service.create(
      ownerAccountId: ownerAccountId,
      aiAccountId: aiAccountId,
      generationId: generationId,
      scene: 'diary_illustration',
      targetKind: targetKind,
      targetId: targetId,
      title: title,
      detail: detail,
      payload: payload,
    );
    expect(id.isOk, isTrue, reason: '${id.failureOrNull}');
    return id.value;
  }

  test(
    'create is an exact ImageApprovalPort and stores encrypted inbox data',
    () async {
      final ImageApprovalPort port = service.create;
      final id = (await port(
        ownerAccountId: 'owner',
        aiAccountId: 'ai-account',
        generationId: 'gen-port',
        scene: 'moment_illustration',
        targetKind: 'moment',
        targetId: null,
        title: '她想发一条带配图的朋友圈',
        detail: '今天画了一张插画',
        payload: const {
          'text': '今天画了一张插画',
          'visibility': 'friends',
          'topics': <String>[],
          'attachmentId': 'att-owner',
        },
      )).value;
      final stored = (await db.query(
        'SELECT title, detail, payload, status, target_kind, target_id '
        'FROM companion_image_approvals WHERE id = ?',
        [id],
      )).single;
      expect(stored['status'], 'pending');
      expect(stored['target_kind'], 'moment');
      expect(stored['target_id'], isNull);
      expect(stored['title'], startsWith('v1:'));
      expect(stored['detail'], startsWith('v1:'));
      expect(stored['payload'], startsWith('v1:'));
      final raw = (await db.query(
        'SELECT * FROM companion_image_approvals WHERE id = ?',
        [id],
      )).single;
      final encoded = raw.values.join('|');
      expect(encoded, isNot(contains('她想')));
    },
  );

  test(
    'pending projection decrypts owner-visible metadata and blocks duplicate pending generation',
    () async {
      final id = await create(detail: '配一张傍晚的图');
      final pending = (await db.transaction(
        (tx) => service.pendingForInboxInTransaction(
          tx,
          ownerAccountId: 'owner',
          aiAccountId: 'ai-account',
        ),
      )).value;
      expect(pending, hasLength(1));
      final item = pending.single;
      expect(item['id'], id);
      expect(item['title'], '她想给今天的日记配一张图');
      expect(item['detail'], '配一张傍晚的图');
      final metadata = item['metadata']! as Map<String, Object?>;
      expect(metadata, {
        'generationId': 'gen-1',
        'scene': 'diary_illustration',
        'targetKind': 'diary',
        'targetId': 'diary-1',
        'attachmentId': 'att-owner',
      });
      expect(
        (await service.create(
          ownerAccountId: 'owner',
          aiAccountId: 'ai-account',
          generationId: 'gen-1',
          scene: 'diary_illustration',
          targetKind: 'diary',
          targetId: 'diary-1',
          title: '她想给今天的日记配一张图',
          payload: const {'attachmentId': 'att-owner'},
        )).failureOrNull?.code,
        FailureCode.conflict,
        reason: '同一 generation 只能有一条 pending',
      );
    },
  );

  test(
    'approve calls applier once; applier failure keeps the approval pending',
    () async {
      final id = await create();
      applier = _Applier(
        (_) => err(FailureCode.internal, 'Moment apply failed'),
      );
      service = makeService();
      final failing = await db.transaction(
        (tx) => service.decideInTransaction(
          tx,
          ownerAccountId: 'owner',
          aiAccountId: 'ai-account',
          approvalId: id,
          decision: 'approve',
          now: clock.now().toUtc(),
        ),
      );
      expect(failing.isErr, isTrue);
      expect(applier.calls, hasLength(1));
      final stillPending = await db.query(
        "SELECT status FROM companion_image_approvals WHERE id = ?",
        [id],
      );
      expect(stillPending.single['status'], 'pending');

      applier = _Applier((target) {
        expect(target.ownerAccountId, 'owner');
        expect(target.aiAccountId, 'ai-account');
        expect(target.generationId, 'gen-1');
        expect(target.scene, 'diary_illustration');
        expect(target.targetKind, 'diary');
        expect(target.targetId, 'diary-1');
        expect(target.payload['attachmentId'], 'att-owner');
        return const Ok<void>(null);
      });
      service = makeService();
      final approved = await db.transaction(
        (tx) => service.decideInTransaction(
          tx,
          ownerAccountId: 'owner',
          aiAccountId: 'ai-account',
          approvalId: id,
          decision: 'approve',
          now: clock.now().toUtc(),
        ),
      );
      expect(approved.isOk, isTrue, reason: '${approved.failureOrNull}');
      expect(approved.value, {'id': id, 'status': 'approved', 'applied': true});
      expect(applier.calls, hasLength(1));
      final row = (await db.query(
        'SELECT status, decided_at FROM companion_image_approvals WHERE id = ?',
        [id],
      )).single;
      expect(row['status'], 'approved');
      final again = await db.transaction(
        (tx) => service.decideInTransaction(
          tx,
          ownerAccountId: 'owner',
          aiAccountId: 'ai-account',
          approvalId: id,
          decision: 'reject',
          now: clock.now().toUtc(),
        ),
      );
      expect(again.failureOrNull?.code, FailureCode.conflict);
      expect(applier.calls, hasLength(1));
    },
  );

  test(
    'reject never invokes applier and cross-owner decisions are not found',
    () async {
      final id = await create();
      final rejected = await db.transaction(
        (tx) => service.decideInTransaction(
          tx,
          ownerAccountId: 'owner',
          aiAccountId: 'ai-account',
          approvalId: id,
          decision: 'reject',
          now: clock.now().toUtc(),
        ),
      );
      expect(rejected.isOk, isTrue);
      expect(rejected.value, {
        'id': id,
        'status': 'rejected',
        'applied': false,
      });
      expect(applier.calls, isEmpty);
      expect(
        (await db.transaction(
          (tx) => service.decideInTransaction(
            tx,
            ownerAccountId: 'other',
            aiAccountId: 'ai-account',
            approvalId: id,
            decision: 'approve',
            now: clock.now().toUtc(),
          ),
        )).failureOrNull?.code,
        FailureCode.notFound,
      );
      expect(
        (await db.transaction(
          (tx) => service.decideInTransaction(
            tx,
            ownerAccountId: 'owner',
            aiAccountId: 'ai-account',
            approvalId: id,
            decision: 'approve',
            now: clock.now().toUtc(),
          ),
        )).failureOrNull?.code,
        FailureCode.conflict,
      );
    },
  );

  test('unified inbox lists, counts and decides image approvals', () async {
    final inbox = ProposalInboxService(
      database: db,
      aboutMe: AboutMeService(database: db, cipher: cipher, clock: clock),
      diary: DiaryService(database: db, cipher: cipher, clock: clock),
      commitments: CommitmentService(
        database: db,
        cipher: cipher,
        clock: clock,
      ),
      imageApprovals: service,
      clock: clock,
      writeAudit: SqliteAuditLog.recordInTransaction,
    );
    final id = await create(
      targetKind: 'moment',
      targetId: null,
      title: '她想发一条带配图的朋友圈',
      detail: '配一张看展的插画',
      payload: const {
        'text': '今天看了展览，想画下这一刻',
        'visibility': 'friends',
        'topics': <String>[],
        'attachmentId': 'att-owner',
      },
    );
    final listed = await inbox.list(
      ownerAccountId: 'owner',
      aiAccountId: 'ai-account',
    );
    final item =
        (listed.value['items']! as List).single as Map<String, Object?>;
    expect(item['type'], 'image_approval');
    expect(item['itemId'], 'image_approval:$id');
    expect(item['title'], '她想发一条带配图的朋友圈');
    expect(item['detail'], '配一张看展的插画');
    final metadata = item['metadata']! as Map<String, Object?>;
    expect(metadata['targetKind'], 'moment');
    expect(metadata['attachmentId'], 'att-owner');
    expect((listed.value['counts']! as Map)['image_approval'], 1);

    final decided = await inbox.decide(
      ownerAccountId: 'owner',
      aiAccountId: 'ai-account',
      itemId: 'image_approval:$id',
      decision: 'reject',
    );
    expect(decided.value, {'id': id, 'status': 'rejected', 'applied': false});
    expect(applier.calls, isEmpty);
    final after = await inbox.list(
      ownerAccountId: 'owner',
      aiAccountId: 'ai-account',
    );
    expect((after.value['counts']! as Map)['image_approval'], 0);
    expect(
      (await inbox.decide(
        ownerAccountId: 'other',
        aiAccountId: 'ai-account',
        itemId: 'image_approval:$id',
        decision: 'approve',
      )).failureOrNull?.code,
      FailureCode.notFound,
    );
  });

  test(
    'composition applies real diary/moment approvals and cleans failed copies',
    () async {
      final attachments = AttachmentService(
        database: db,
        cipher: cipher,
        mediaDir: '${directory.path}/media',
        clock: clock,
      );
      Future<String> upload() async {
        const bytes = <int>[0x89, 0x50, 0x4e, 0x47, 1, 2, 3, 4];
        final initiated = await attachments.initiateUpload(
          ownerAccountId: 'owner',
          mime: 'image/png',
          size: bytes.length,
          kind: 'image',
        );
        final uploadId = initiated.value['uploadId']! as String;
        await attachments.uploadChunk(
          ownerAccountId: 'owner',
          uploadId: uploadId,
          index: 0,
          bytes: bytes,
        );
        final completed = await attachments.completeUpload(
          ownerAccountId: 'owner',
          uploadId: uploadId,
        );
        return completed.value['id']! as String;
      }

      final sourceAttachmentId = await upload();
      final diary = DiaryService(
        database: db,
        cipher: cipher,
        clock: clock,
        writeAudit: SqliteAuditLog.recordInTransaction,
      );
      final moments = MomentService(
        database: db,
        cipher: cipher,
        clock: clock,
        writeAudit: SqliteAuditLog.recordInTransaction,
      );
      final composition = ImageApprovalComposition(
        diary: diary,
        moments: moments,
        attachments: attachments,
      );
      final approvals = ImageApprovalService(
        database: db,
        cipher: cipher,
        clock: clock,
        writeAudit: SqliteAuditLog.recordInTransaction,
        applier: composition.apply,
        prepareMomentAttachment: composition.prepareMomentAttachment,
      );
      await db.execute(
        'INSERT INTO companion_diary_entries('
        'id,ai_account_id,owner_account_id,diary_day,status,content,'
        'skipped_reason,visibility,visible_at,created_at'
        ') VALUES(?,?,?,?,?,?,NULL,?,NULL,?)',
        [
          'diary-compose',
          'ai-account',
          'owner',
          '2026-11-29',
          'written',
          cipher.encrypt(
            '只属于自己的日记正文',
            aad:
                'companion_diary_entries:content:owner:ai-account:diary-compose',
          ),
          'private',
          clock.now().toUtc().toIso8601String(),
        ],
      );
      final diaryApprovalId = (await approvals.create(
        ownerAccountId: 'owner',
        aiAccountId: 'ai-account',
        generationId: 'gen-diary-compose',
        scene: 'diary_illustration',
        targetKind: 'diary',
        targetId: 'diary-compose',
        title: '她想给今天的日记配一张图',
        payload: {'attachmentId': sourceAttachmentId},
      )).value;
      expect(
        (await approvals.decide(
          ownerAccountId: 'owner',
          aiAccountId: 'ai-account',
          approvalId: diaryApprovalId,
          decision: 'approve',
        )).isOk,
        isTrue,
      ); // 复配图后不应改变日记分享可见性。
      final illustrated = await diary.read(
        ownerAccountId: 'owner',
        aiAccountId: 'ai-account',
        entryId: 'diary-compose',
      );
      final entry = illustrated.value['entry']! as Map<String, Object?>;
      expect(entry['attachmentId'], sourceAttachmentId);
      expect(entry['generated'], isTrue);
      expect(entry['generatedLabel'], '生成');

      final momentApprovalId = (await approvals.create(
        ownerAccountId: 'owner',
        aiAccountId: 'ai-account',
        generationId: 'gen-moment-compose',
        scene: 'moment_illustration',
        targetKind: 'moment',
        targetId: null,
        title: '她想发一条带配图的朋友圈',
        payload: {
          'text': '今天画了一张插画',
          'visibility': 'friends',
          'topics': <String>['日常'],
          'attachmentId': sourceAttachmentId,
        },
      )).value;
      final published = await approvals.decide(
        ownerAccountId: 'owner',
        aiAccountId: 'ai-account',
        approvalId: momentApprovalId,
        decision: 'approve',
      );
      expect(published.isOk, isTrue, reason: '${published.failureOrNull}');
      final moment = (await db.query('SELECT * FROM moments')).single;
      expect(moment['author_account_id'], 'ai-account');
      expect(moment['generated'], 1);
      final aiAttachmentId = moment['attachment_id']! as String;
      expect(aiAttachmentId, isNot(sourceAttachmentId));
      final copied = (await db.query(
        'SELECT owner_account_id FROM attachments WHERE id = ?',
        [aiAttachmentId],
      )).single;
      expect(copied['owner_account_id'], 'ai-account');
      final image = await composition.momentImageBytes(
        viewerAccountId: 'ai-account',
        momentId: moment['id']! as String,
      );
      expect(image.isOk, isTrue, reason: '${image.failureOrNull}');
      expect(image.value.bytes, [0x89, 0x50, 0x4e, 0x47, 1, 2, 3, 4]);

      final failedApprovalId = (await approvals.create(
        ownerAccountId: 'owner',
        aiAccountId: 'ai-account',
        generationId: 'gen-moment-invalid',
        scene: 'moment_illustration',
        targetKind: 'moment',
        targetId: null,
        title: '她想发一条带配图的朋友圈',
        payload: {
          'text': '',
          'visibility': 'friends',
          'topics': <String>[],
          'attachmentId': sourceAttachmentId,
        },
      )).value;
      final failed = await approvals.decide(
        ownerAccountId: 'owner',
        aiAccountId: 'ai-account',
        approvalId: failedApprovalId,
        decision: 'approve',
      );
      expect(failed.failureOrNull?.code, FailureCode.invalidArgument);
      expect(
        (await db.query(
          'SELECT status FROM companion_image_approvals WHERE id = ?',
          [failedApprovalId],
        )).single['status'],
        'pending',
      );
      expect(await db.query('SELECT * FROM attachments'), hasLength(2));
      expect(await db.query('SELECT * FROM moments'), hasLength(1));
    },
  );

  test(
    'expired approvals are hidden, expire with audit and cannot be decided',
    () async {
      final id = await create();
      final directId = await create(generationId: 'gen-expire-direct');
      clock.advance(const Duration(days: 8));
      final expired = await db.transaction(
        (tx) => service.decideInTransaction(
          tx,
          ownerAccountId: 'owner',
          aiAccountId: 'ai-account',
          approvalId: id,
          decision: 'approve',
          now: clock.now().toUtc(),
        ),
      );
      expect(expired.failureOrNull?.code, FailureCode.conflict);
      expect(applier.calls, isEmpty);
      await db.transaction(
        (tx) => service.expireInTransaction(
          tx,
          ownerAccountId: 'owner',
          aiAccountId: 'ai-account',
          now: clock.now().toUtc(),
        ),
      );
      final pending = await db.transaction(
        (tx) => service.pendingForInboxInTransaction(
          tx,
          ownerAccountId: 'owner',
          aiAccountId: 'ai-account',
        ),
      );
      expect(pending.value, isEmpty);
      final row = (await db.query(
        'SELECT status FROM companion_image_approvals WHERE id = ?',
        [id],
      )).single;
      expect(row['status'], 'expired');
      final directRow = (await db.query(
        'SELECT status FROM companion_image_approvals WHERE id = ?',
        [directId],
      )).single;
      expect(directRow['status'], 'expired');
      final audits = await db.query(
        "SELECT action FROM audit_log WHERE action = 'inbox.imageApprovalExpire'",
      );
      expect(audits, hasLength(2));
    },
  );
}
