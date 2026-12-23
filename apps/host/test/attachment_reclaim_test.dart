/// R3/A4-2 对象生命周期与物理回收行为测试：90 天到期、7 天提醒、导出/下载/生成
/// 持有、引用回收权与新引用互斥、删除中断恢复、回执与配额扣减。
library;

import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/lifecycle/attachment_reclaim.dart';
import 'package:jingyu_host/src/lifecycle/lifecycle_migrations.dart';
import 'package:jingyu_host/src/lifecycle/quota_ledger.dart';
import 'package:jingyu_host/src/lifecycle/quota_migrations.dart';
import 'package:jingyu_host/src/lifecycle/reclaim_migrations.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/references/content_references.dart';
import 'package:jingyu_host/src/references/my_attachments_migrations.dart';
import 'package:jingyu_host/src/references/reference_migrations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

const String owner = 'acct-owner';
const int mib = 1024 * 1024;

void main() {
  late Directory dir;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late String mediaDir;
  late QuotaLedger ledger;
  late ContentReferenceService references;
  late AttachmentReclaimService reclaim;

  Future<void> open({
    bool Function(String relPath)? failFirstDelete,
    Duration claimLease = const Duration(minutes: 5),
  }) async {
    db = await SqliteDatabase.open(
      '${dir.path}/host.sqlite',
      migrations: [
        ...allMigrations,
        ...messagesMigrations,
        ...lifecycleMigrations,
        ...referenceMigrations,
        ...quotaMigrations,
        ...reclaimMigrations,
        ...myAttachmentsMigrations,
      ],
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i));
    clock = FakeClock(DateTime.utc(2026, 12, 21, 4));
    mediaDir = '${dir.path}/media';
    ledger = QuotaLedger(database: db, clock: clock, quotaBytes: 1000);
    references = ContentReferenceService(
      database: db,
      cipher: cipher,
      clock: clock,
    )..lifecycleGate = null;
    var failed = false;
    reclaim = AttachmentReclaimService(
      database: db,
      mediaDir: mediaDir,
      clock: clock,
      quota: ledger,
      claimLease: claimLease,
      fileDeleter: (relPath) async {
        if (failFirstDelete != null && failFirstDelete(relPath) && !failed) {
          failed = true;
          throw const FileSystemException('simulated interruption');
        }
        final file = File('$mediaDir/$relPath');
        if (await file.exists()) await file.delete();
        return true;
      },
    );
    references.lifecycleGate = reclaim;
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('jingyu-reclaim-');
    await open();
  });

  tearDown(() async {
    await db.close();
    cipher.dispose();
    await dir.delete(recursive: true);
  });

  Future<void> seedAttachment(
    String id, {
    required String kind,
    required int size,
    required DateTime createdAt,
    String account = owner,
  }) async {
    await db.execute(
      'INSERT INTO attachments(id, owner_account_id, conversation_id, kind, '
      'mime, size, sha256, rel_path, extraction_status, created_at) '
      'VALUES (?, ?, NULL, ?, ?, ?, ?, ?, ?, ?)',
      [
        id,
        account,
        kind,
        'application/octet-stream',
        size,
        List.filled(64, 'a').join(),
        '$account/$id',
        'unsupported',
        createdAt.toUtc().toIso8601String(),
      ],
    );
    final file = File('$mediaDir/$account/$id');
    await file.parent.create(recursive: true);
    await file.writeAsBytes(List<int>.filled(size, 7));
  }

  Future<void> seedRef(
    String refId, {
    required String sourceKind,
    required String sourceId,
    required String attachmentId,
    String state = 'active',
  }) async {
    final now = clock.now().toUtc().toIso8601String();
    await db.execute(
      'INSERT INTO content_refs(ref_id, source_kind, source_id, slot, '
      'attachment_id, scope_id, source_seq, revision, state, created_at, '
      'updated_at) VALUES (?, ?, ?, ?, ?, ?, NULL, 1, ?, ?, ?)',
      [
        refId,
        sourceKind,
        sourceId,
        sourceKind == 'message' ? 'attachment' : 'content',
        attachmentId,
        'scope-1',
        state,
        now,
        now,
      ],
    );
  }

  Future<String?> gateReason(String attachmentId, {String purpose = 'preview'}) =>
      db.transaction(
        (tx) => reclaim.denyReasonInTransaction(
          tx,
          attachmentId: attachmentId,
          purpose: purpose,
        ),
      );

  Future<bool> attachmentExists(String id) async =>
      (await db.query('SELECT 1 FROM attachments WHERE id = ?', [id])).isNotEmpty;

  group('R3/A4-2 到期与提醒', () {
    test('到期立即停止普通读取，回收删除 blob/行/引用并写回执与占位', () async {
      await seedAttachment(
        'video-old',
        kind: 'video',
        size: 600,
        createdAt: clock.now().subtract(const Duration(days: 91)),
      );
      await seedRef(
        'ref_m1',
        sourceKind: 'message',
        sourceId: 'm1',
        attachmentId: 'video-old',
      );
      expect((await ledger.usage(owner)).usedBytes, 600);
      // Expiry is derived from the object age: reads stop before any sweep.
      expect(await gateReason('video-old'), 'expired');
      expect(
        (await references.decide(principal: owner, refId: 'ref_m1')).visible,
        isFalse,
        reason: 'A1 读取闸门在到期后拒绝',
      );

      final report = await reclaim.run();
      expect(report.expired, 1);
      expect(report.pending, 1);
      expect(report.reclaimed, 1);
      expect(await attachmentExists('video-old'), isFalse);
      expect(File('$mediaDir/$owner/video-old').existsSync(), isFalse);
      final refs = await db.query(
        'SELECT state FROM content_refs WHERE attachment_id = ?',
        ['video-old'],
      );
      expect(refs.single['state'], 'deleted');
      final placeholders = await db.query(
        'SELECT message_id, reason FROM media_placeholders WHERE asset_id = ?',
        ['video-old'],
      );
      expect(placeholders.single['message_id'], 'm1');
      expect(placeholders.single['reason'], AttachmentReclaimService.placeholderReason);
      final receipts = await reclaim.receiptsFor(owner);
      expect(receipts, hasLength(1));
      expect(receipts.single['reason'], 'expired');
      expect(receipts.single['bytes'], 600);
      expect((await ledger.usage(owner)).usedBytes, 0, reason: '物理删除后扣减配额');
    });

    test('到期前 7 天提醒只发一次，预览列出即将到期条目', () async {
      await seedAttachment(
        'voice-soon',
        kind: 'voice',
        size: 300,
        createdAt: clock.now().subtract(const Duration(days: 85)),
      );
      await seedAttachment(
        'video-young',
        kind: 'video',
        size: 100,
        createdAt: clock.now().subtract(const Duration(days: 10)),
      );
      final before = await reclaim.previewFor(owner);
      expect(before.remindSoon, {'voice': 1});
      expect(before.totalHeld, {'video': 1, 'voice': 1});
      expect(before.items.single.state, 'remind');
      expect(before.items.single.daysLeft, 5);

      final first = await reclaim.run();
      expect(first.reminded, 1);
      expect(first.reclaimed, 0);
      final second = await reclaim.run();
      expect(second.reminded, 0, reason: '提醒只发一次');
      final after = await reclaim.previewFor(owner);
      expect(after.remindSoon, isEmpty);
      expect(after.items.single.reminded, isTrue);
      expect(await attachmentExists('voice-soon'), isTrue);
    });
  });

  group('R3/A4-2 持有与导出保护', () {
    test('到期前取得的导出持有可在有界期限内完成；到期后不再取得新持有', () async {
      await seedAttachment(
        'video-edge',
        kind: 'video',
        size: 400,
        createdAt: clock.now().subtract(
          const Duration(days: 89, hours: 23, minutes: 50),
        ),
      );
      final holderId = await reclaim.beginExportHolds(owner);
      clock.advance(const Duration(minutes: 20));
      expect(await gateReason('video-edge'), 'expired');
      expect(
        await gateReason('video-edge', purpose: 'export'),
        isNull,
        reason: '已取得的导出持有仍可交付',
      );
      // Reclaim respects the active export hold.
      final during = await reclaim.run();
      expect(during.held, 1);
      expect(during.reclaimed, 0);
      await reclaim.endExportHolds(holderId);
      expect(await gateReason('video-edge', purpose: 'export'), 'expired');

      // A new export after expiry gets no hold and cannot read the object.
      final late = await reclaim.beginExportHolds(owner);
      expect(await gateReason('video-edge', purpose: 'export'), 'expired');
      await reclaim.endExportHolds(late);
      final after = await reclaim.run();
      expect(after.reclaimed, 1);
    });

    test('下载与生成持有阻止回收，过期后回收', () async {
      await seedAttachment(
        'file-orphan',
        kind: 'file',
        size: 200,
        createdAt: clock.now().subtract(const Duration(days: 30)),
      );
      await seedRef(
        'ref_gone',
        sourceKind: 'group_file',
        sourceId: 'gf1',
        attachmentId: 'file-orphan',
        state: 'revoked',
      );
      await reclaim.acquireHold(
        attachmentId: 'file-orphan',
        holderKind: 'download',
        holderId: 'download:owner:ref:1',
        ttl: const Duration(minutes: 2),
      );
      await reclaim.acquireHold(
        attachmentId: 'file-orphan',
        holderKind: 'generation',
        holderId: 'generation:job-1',
        ttl: const Duration(minutes: 10),
      );
      final held = await reclaim.run();
      expect(held.pending, 1);
      expect(held.held, 1);
      expect(held.reclaimed, 0);
      expect(await attachmentExists('file-orphan'), isTrue);

      clock.advance(const Duration(minutes: 11));
      final after = await reclaim.run();
      expect(after.reclaimed, 1);
      expect(await attachmentExists('file-orphan'), isFalse);
      expect((await reclaim.receiptsFor(owner)).single['reason'], 'orphan');
    });
  });

  group('R3/A4-2 回收权与新引用互斥', () {
    test('最后引用撤回后出现新引用：恢复可用，不回收', () async {
      await seedAttachment(
        'shared-file',
        kind: 'file',
        size: 100,
        createdAt: clock.now().subtract(const Duration(days: 5)),
      );
      await seedRef(
        'ref_old',
        sourceKind: 'group_file',
        sourceId: 'gf-old',
        attachmentId: 'shared-file',
        state: 'revoked',
      );
      // Mark pending while a hold keeps the worker from claiming.
      await reclaim.acquireHold(
        attachmentId: 'shared-file',
        holderKind: 'generation',
        holderId: 'generation:hold',
        ttl: const Duration(minutes: 30),
      );
      final marked = await reclaim.run();
      expect(marked.pending, 1);
      final state = await db.query(
        'SELECT state FROM attachment_lifecycle WHERE attachment_id = ?',
        ['shared-file'],
      );
      expect(state.single['state'], 'pending_reclaim');

      // A new active reference may still bind while pending (claim not taken).
      await db.transaction(
        (tx) => references.putRefInTransaction(
          tx,
          sourceKind: ContentRefKind.groupFile,
          sourceId: 'gf-new',
          attachmentId: 'shared-file',
          scopeId: 'scope-1',
        ),
      );
      await reclaim.releaseHold(
        attachmentId: 'shared-file',
        holderKind: 'generation',
        holderId: 'generation:hold',
      );
      final after = await reclaim.run();
      expect(after.reverted, 1);
      expect(after.reclaimed, 0);
      expect(await attachmentExists('shared-file'), isTrue);
      final reverted = await db.query(
        'SELECT state FROM attachment_lifecycle WHERE attachment_id = ?',
        ['shared-file'],
      );
      expect(reverted.single['state'], 'active');
    });

    test('领取回收权后新引用绑定被拒，删除完成', () async {
      await seedAttachment(
        'doomed-file',
        kind: 'file',
        size: 100,
        createdAt: clock.now().subtract(const Duration(days: 5)),
      );
      await seedRef(
        'ref_old2',
        sourceKind: 'group_file',
        sourceId: 'gf-old2',
        attachmentId: 'doomed-file',
        state: 'revoked',
      );
      final report = await reclaim.run();
      expect(report.reclaimed, 1);
      expect(await attachmentExists('doomed-file'), isFalse);

      await expectLater(
        db.transaction(
          (tx) => references.putRefInTransaction(
            tx,
            sourceKind: ContentRefKind.groupFile,
            sourceId: 'gf-late',
            attachmentId: 'doomed-file',
            scopeId: 'scope-1',
          ),
        ),
        throwsA(isA<AttachmentNotBindable>()),
      );
    });

    test('到期对象不可再绑定新引用', () async {
      await seedAttachment(
        'video-expired',
        kind: 'video',
        size: 100,
        createdAt: clock.now().subtract(const Duration(days: 95)),
      );
      await expectLater(
        db.transaction(
          (tx) => references.putRefInTransaction(
            tx,
            sourceKind: ContentRefKind.groupFile,
            sourceId: 'gf-expired',
            attachmentId: 'video-expired',
            scopeId: 'scope-1',
          ),
        ),
        throwsA(isA<AttachmentNotBindable>()),
      );
    });
  });

  group('R3/A4-2 删除中断恢复', () {
    test('删除中断后租约过期可接管，回执与配额只记一次', () async {
      await db.close();
      await open(failFirstDelete: (relPath) => relPath.endsWith('crash-file'));
      await seedAttachment(
        'crash-file',
        kind: 'file',
        size: 250,
        createdAt: clock.now().subtract(const Duration(days: 5)),
      );
      await seedRef(
        'ref_crash',
        sourceKind: 'group_file',
        sourceId: 'gf-crash',
        attachmentId: 'crash-file',
        state: 'revoked',
      );
      expect((await ledger.usage(owner)).usedBytes, 250);

      final interrupted = await reclaim.run();
      expect(interrupted.claimed, 1);
      expect(interrupted.failed, 1);
      expect(interrupted.reclaimed, 0);
      expect(await attachmentExists('crash-file'), isTrue);
      expect(await reclaim.receiptsFor(owner), isEmpty);
      final deleting = await db.query(
        'SELECT state FROM attachment_lifecycle WHERE attachment_id = ?',
        ['crash-file'],
      );
      expect(deleting.single['state'], 'deleting');

      // Lease still valid: a second worker must not take over yet.
      final tooEarly = await reclaim.run();
      expect(tooEarly.claimed, 0);

      clock.advance(const Duration(minutes: 6));
      final resumed = await reclaim.run();
      expect(resumed.claimed, 1);
      expect(resumed.reclaimed, 1);
      expect(await attachmentExists('crash-file'), isFalse);
      expect(File('$mediaDir/$owner/crash-file').existsSync(), isFalse);
      expect(await reclaim.receiptsFor(owner), hasLength(1));
      expect((await ledger.usage(owner)).usedBytes, 0);

      final again = await reclaim.run();
      expect(again.reclaimed, 0);
      expect(await reclaim.receiptsFor(owner), hasLength(1), reason: '重复执行只记一次');
      expect((await ledger.usage(owner)).usedBytes, 0);
    });
  });

  group('R3/A4-2 退群与引用保留', () {
    test('仍存在 active 引用的对象不回收（退群只改授权，不改引用）', () async {
      await seedAttachment(
        'group-file',
        kind: 'file',
        size: 100,
        createdAt: clock.now().subtract(const Duration(days: 40)),
      );
      await seedRef(
        'ref_group',
        sourceKind: 'group_file',
        sourceId: 'gf-keep',
        attachmentId: 'group-file',
      );
      final report = await reclaim.run();
      expect(report.pending, 0);
      expect(report.reclaimed, 0);
      expect(await attachmentExists('group-file'), isTrue);
    });

    test('从未被引用的上传不会被回收（避免误删尚未发送的对象）', () async {
      await seedAttachment(
        'unreferenced',
        kind: 'image',
        size: 100,
        createdAt: clock.now().subtract(const Duration(days: 40)),
      );
      final report = await reclaim.run();
      expect(report.reclaimed, 0);
      expect(await attachmentExists('unreferenced'), isTrue);
    });
  });
}
