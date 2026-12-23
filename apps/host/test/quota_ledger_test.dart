/// R3/A4-1 SQLite 配额账本行为测试：预占/结算/释放、并发跨阈值、80% 告警、
/// 满额拦截、磁盘 <10%、存量对账、多引用去重、重启与超时恢复。
library;

import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/lifecycle/lifecycle_migrations.dart';
import 'package:jingyu_host/src/lifecycle/quota.dart';
import 'package:jingyu_host/src/lifecycle/quota_ledger.dart';
import 'package:jingyu_host/src/lifecycle/quota_migrations.dart';
import 'package:jingyu_host/src/lifecycle/volume_disk_probe.dart';
import 'package:jingyu_host/src/messages/attachments.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/references/reference_migrations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

const int mib = 1024 * 1024;
const int gib = 1024 * mib;
const String owner = 'acct-owner';
const String other = 'acct-other';

/// 与生产默认装配一致的迁移集合（含 1317 配额账本与 A1 引用表）。
List<Migration> _migrations() => [
  ...allMigrations,
  ...messagesMigrations,
  ...lifecycleMigrations,
  ...referenceMigrations,
  ...quotaMigrations,
];

void main() {
  late Directory dir;
  late String dbPath;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late String mediaDir;
  late SqliteDatabase db;
  late QuotaLedger ledger;
  late AttachmentService service;
  var dbOpen = false;

  Future<void> open({
    int quotaBytes = 1000,
    ({int freeBytes, int totalBytes})? disk,
    Duration reservationTtl = const Duration(hours: 2),
  }) async {
    if (dbOpen) {
      await db.close();
      dbOpen = false;
    }
    db = await SqliteDatabase.open(dbPath, migrations: _migrations());
    dbOpen = true;
    ledger = QuotaLedger(
      database: db,
      clock: clock,
      quotaBytes: quotaBytes,
      reservationTtl: reservationTtl,
      diskProbe: () async =>
          disk ?? (freeBytes: 1 << 40, totalBytes: 1 << 40),
    );
    service = AttachmentService(
      database: db,
      cipher: cipher,
      mediaDir: mediaDir,
      clock: clock,
    );
    service.quota = ledger;
  }

  Future<void> close() async {
    if (!dbOpen) return;
    await db.close();
    dbOpen = false;
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('jingyu-quota-ledger-');
    dbPath = '${dir.path}/host.sqlite';
    cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i));
    clock = FakeClock(DateTime.utc(2026, 12, 20, 12));
    mediaDir = '${dir.path}/media';
    dbOpen = false;
    await open();
  });

  tearDown(() async {
    try {
      await close();
    } catch (_) {}
    cipher.dispose();
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  Future<void> seedAttachment(
    String id, {
    required int size,
    String kind = 'file',
    String account = owner,
    DateTime? createdAt,
  }) async {
    final at = (createdAt ?? clock.now()).toUtc().toIso8601String();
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
        at,
      ],
    );
  }

  Future<Result<Map<String, Object?>>> initiate(
    List<int> bytes, {
    String kind = 'file',
    String mime = 'application/octet-stream',
    String account = owner,
  }) => service.initiateUpload(
    ownerAccountId: account,
    mime: mime,
    size: bytes.length,
    kind: kind,
  );

  Future<String> uploadBytes(
    List<int> bytes, {
    String kind = 'file',
    String mime = 'application/octet-stream',
    String account = owner,
  }) async {
    final init = await initiate(bytes, kind: kind, mime: mime, account: account);
    expect(init.isOk, isTrue, reason: init.failureOrNull?.message);
    final uploadId = init.value['uploadId'] as String;
    final chunk = await service.uploadChunk(
      ownerAccountId: account,
      uploadId: uploadId,
      index: 0,
      bytes: bytes,
    );
    expect(chunk.isOk, isTrue, reason: chunk.failureOrNull?.message);
    final done = await service.completeUpload(
      ownerAccountId: account,
      uploadId: uploadId,
    );
    expect(done.isOk, isTrue, reason: done.failureOrNull?.message);
    return done.value['id'] as String;
  }

  Future<void> abort(String uploadId, {String account = owner}) async {
    final result = await service.abortUpload(
      ownerAccountId: account,
      uploadId: uploadId,
    );
    expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
  }

  group('R3/A4-1 默认配额与预占结算', () {
    test('默认配额是 1 GiB（可配置）', () {
      final defaults = QuotaLedger(database: db, clock: clock);
      expect(defaults.quotaBytes, gib);
      expect(gib, 1073741824);
      expect(QuotaPolicy.defaultQuotaBytes, gib);
      expect(ledger.quotaBytes, 1000);
    });

    test('上传预占→完成结算→重复完成返回同一回执且不重复计量', () async {
      await open(quotaBytes: gib);
      final bytes = [1, 2, 3, 4];
      final init = await initiate(bytes);
      expect(init.isOk, isTrue);
      final uploadId = init.value['uploadId'] as String;
      expect(init.value['countedBytes'], 4);
      expect(init.value['quotaWarning'], isFalse);
      expect(init.value['diskWarning'], isFalse);

      var usage = await ledger.usage(owner);
      expect(usage.usedBytes, 0);
      expect(usage.reservedBytes, 4);

      final chunk = await service.uploadChunk(
        ownerAccountId: owner,
        uploadId: uploadId,
        index: 0,
        bytes: bytes,
      );
      expect(chunk.isOk, isTrue);
      final first = await service.completeUpload(
        ownerAccountId: owner,
        uploadId: uploadId,
      );
      expect(first.isOk, isTrue);
      usage = await ledger.usage(owner);
      expect(usage.usedBytes, 4);
      expect(usage.reservedBytes, 0);

      // Replay a lost completion ACK: same receipt, no second object/usage.
      final replay = await service.completeUpload(
        ownerAccountId: owner,
        uploadId: uploadId,
      );
      expect(replay.isOk, isTrue);
      expect(replay.value['id'], first.value['id']);
      expect(replay.value['sha256'], first.value['sha256']);
      expect(replay.value['size'], 4);
      usage = await ledger.usage(owner);
      expect(usage.usedBytes, 4);

      // Two attachments in total: the seeded legacy row is not here yet, so
      // the account has exactly one attachment row.
      final rows = await db.query(
        'SELECT COUNT(*) AS c FROM attachments WHERE owner_account_id = ?',
        [owner],
      );
      expect(rows.single['c'], 1);
    });

    test('中止释放预占，已中止上传不能完成', () async {
      final init = await initiate([1, 2, 3]);
      expect(init.isOk, isTrue);
      final uploadId = init.value['uploadId'] as String;
      expect((await ledger.usage(owner)).reservedBytes, 3);
      await abort(uploadId);
      expect((await ledger.usage(owner)).reservedBytes, 0);
      final complete = await service.completeUpload(
        ownerAccountId: owner,
        uploadId: uploadId,
      );
      expect(complete.isOk, isFalse);
      expect(complete.failureOrNull?.code, FailureCode.conflict);
    });

    test('文字、图片与 VRM/Live2D 不计聊天配额，满额时仍可发送', () async {
      await open(quotaBytes: 1000);
      await seedAttachment('legacy', size: 1000); // account at 100%.

      for (final kind in ['text', 'image', 'live2d']) {
        final init = await initiate([7, 8, 9], kind: kind);
        expect(init.isOk, isTrue, reason: kind);
        expect(init.value['countedBytes'], 0, reason: kind);
        expect(init.value['quotaWarning'], isTrue, reason: kind);
        await abort(init.value['uploadId'] as String);
      }
      // Completed non-metered uploads still do not change chat usage.
      await uploadBytes([1, 2], kind: 'image', mime: 'image/png');
      await uploadBytes([1, 2], kind: 'text', mime: 'text/plain');
      await uploadBytes([1, 2], kind: 'live2d', mime: 'model/gltf-binary');
      expect((await ledger.usage(owner)).usedBytes, 1000);
    });

    test('满额仅拦截 >50 MiB 的新视频/普通文件；≤50 MiB 文件与语音仍可发', () async {
      await open(quotaBytes: 1000);
      await seedAttachment('legacy', size: 1000);

      Future<Result<Map<String, Object?>>> probe(String kind, int size) =>
          service.initiateUpload(
            ownerAccountId: owner,
            mime: 'application/octet-stream',
            size: size,
            kind: kind,
          );

      final bigFile = await probe('file', 50 * mib + 1);
      expect(bigFile.isOk, isFalse);
      expect(bigFile.failureOrNull?.code, FailureCode.budgetExhausted);
      expect(bigFile.failureOrNull?.details['reason'], 'quota');

      final bigVideo = await probe('video', 50 * mib + 1);
      expect(bigVideo.isOk, isFalse);
      expect(bigVideo.failureOrNull?.details['reason'], 'quota');

      final maxFile = await probe('file', 50 * mib);
      expect(maxFile.isOk, isTrue);
      await abort(maxFile.value['uploadId'] as String);

      final voice = await probe('voice', 60 * mib);
      expect(voice.isOk, isTrue, reason: '语音满额仍可发送');
      await abort(voice.value['uploadId'] as String);
    });
  });

  group('R3/A4-1 并发跨阈值', () {
    test('96 MiB 已用 + 两个 52 MiB 并发上传：只有一个预占成功', () async {
      const quota = 100 * mib;
      await open(quotaBytes: quota);
      await seedAttachment('used-96', size: 96 * mib);

      final results = await Future.wait([
        service.initiateUpload(
          ownerAccountId: owner,
          mime: 'application/octet-stream',
          size: 52 * mib,
          kind: 'file',
        ),
        service.initiateUpload(
          ownerAccountId: owner,
          mime: 'application/octet-stream',
          size: 52 * mib,
          kind: 'file',
        ),
      ]);
      final ok = results.where((r) => r.isOk).toList();
      final rejected = results.where((r) => r.isErr).toList();
      expect(ok, hasLength(1));
      expect(rejected, hasLength(1));
      expect(rejected.single.failureOrNull?.code, FailureCode.budgetExhausted);
      expect(rejected.single.failureOrNull?.details['reason'], 'quota');

      final usage = await ledger.usage(owner);
      expect(usage.usedBytes, 96 * mib);
      expect(usage.reservedBytes, 52 * mib);
      expect(usage.effectiveUsedBytes, 148 * mib);
      expect(usage.quotaWarning, isTrue);
      expect(usage.aboveFull, isTrue);

      await abort(ok.single.value['uploadId'] as String);
      expect((await ledger.usage(owner)).reservedBytes, 0);
    });

    test('并发小额预占全部如实入账，跨 80%/100% 各只告警一次', () async {
      await open(quotaBytes: 1000);
      final bytes = List<int>.filled(300, 1);
      final inits = await Future.wait([
        initiate(bytes),
        initiate(bytes),
        initiate(bytes),
      ]);
      expect(inits.every((r) => r.isOk), isTrue);
      var usage = await ledger.usage(owner);
      expect(usage.reservedBytes, 900);
      expect(usage.usedBytes, 0);
      expect(usage.quotaWarning, isTrue);
      expect(usage.alerts, isEmpty, reason: '告警在结算后持久化');

      // Complete two concurrently: 600 bytes, still below 80%.
      final ids = [for (final r in inits) r.value['uploadId'] as String];
      for (final r in inits) {
        final chunk = await service.uploadChunk(
          ownerAccountId: owner,
          uploadId: r.value['uploadId'] as String,
          index: 0,
          bytes: bytes,
        );
        expect(chunk.isOk, isTrue);
      }
      final done = await Future.wait([
        service.completeUpload(ownerAccountId: owner, uploadId: ids[0]),
        service.completeUpload(ownerAccountId: owner, uploadId: ids[1]),
      ]);
      expect(done.every((r) => r.isOk), isTrue);
      usage = await ledger.usage(owner);
      expect(usage.usedBytes, 600);
      expect(usage.reservedBytes, 300);
      expect(usage.effectiveUsedBytes, 900);
      expect(usage.quotaWarning, isTrue);
      // Effective usage already crossed 80% on the first settlement; only one
      // warning event is persisted and later settlements do not repeat it.
      expect(usage.alerts.map((a) => a.threshold), ['warning_80']);

      final last = await service.completeUpload(
        ownerAccountId: owner,
        uploadId: ids[2],
      );
      expect(last.isOk, isTrue);
      usage = await ledger.usage(owner);
      expect(usage.usedBytes, 900);
      expect(usage.reservedBytes, 0);
      expect(usage.alerts.map((a) => a.threshold), ['warning_80']);
    });
  });

  group('R3/A4-1 阈值告警与回退', () {
    test('80% 结算后首次跨线一次，回落后可再次触发，100% 另记一次', () async {
      await open(quotaBytes: 1000);
      final a = await uploadBytes(List<int>.filled(800, 1), mime: 'text/plain');
      expect((await ledger.alerts(owner)).map((x) => x.threshold), ['warning_80']);

      await uploadBytes(List<int>.filled(100, 1), mime: 'text/plain');
      expect((await ledger.alerts(owner)), hasLength(1), reason: '未回落不重复告警');

      final deleted = await service.deleteAttachment(
        ownerAccountId: owner,
        attachmentId: a,
      );
      expect(deleted.isOk, isTrue);
      var usage = await ledger.usage(owner);
      expect(usage.usedBytes, 100);
      expect(usage.quotaWarning, isFalse);
      expect((await ledger.alerts(owner)), hasLength(1));

      await uploadBytes(List<int>.filled(700, 1), mime: 'text/plain');
      await uploadBytes(List<int>.filled(200, 1), mime: 'text/plain');
      usage = await ledger.usage(owner);
      expect(usage.usedBytes, 1000);
      final alerts = await ledger.alerts(owner);
      expect(alerts.map((x) => x.threshold), [
        'full_100',
        'warning_80',
        'warning_80',
      ]);
      expect(alerts.first.usedBytes, 1000);
      expect(alerts.first.quotaBytes, 1000);
    });
  });

  group('R3/A4-1 超时、对账与重启', () {
    test('预占超时后完成被拒绝，reconcile 释放并中止 pending 上传', () async {
      await open(quotaBytes: 1000);
      await uploadBytes(List<int>.filled(300, 1), mime: 'text/plain');
      expect((await ledger.usage(owner)).usedBytes, 300);

      final init = await initiate([1, 2, 3]);
      final uploadId = init.value['uploadId'] as String;
      final chunk = await service.uploadChunk(
        ownerAccountId: owner,
        uploadId: uploadId,
        index: 0,
        bytes: [1, 2, 3],
      );
      expect(chunk.isOk, isTrue);
      clock.advance(const Duration(hours: 2, seconds: 1));

      expect((await ledger.usage(owner)).reservedBytes, 0, reason: '逾期预占不计入');

      final late = await service.completeUpload(
        ownerAccountId: owner,
        uploadId: uploadId,
      );
      expect(late.isOk, isFalse);
      expect(late.failureOrNull?.code, FailureCode.conflict);
      expect((await ledger.usage(owner)).usedBytes, 300, reason: '未结算');

      final report = await ledger.reconcile();
      expect(report.releasedReservations, 1);
      final uploadRows = await db.query(
        'SELECT status FROM attachment_uploads WHERE id = ?',
        [uploadId],
      );
      expect(uploadRows.single['status'], 'aborted');
      expect((await ledger.usage(owner)).reservedBytes, 0);
    });

    test('重启后用量/预占保留，启动对账释放跨重启超时预占', () async {
      await open(quotaBytes: 1000);
      await uploadBytes(List<int>.filled(300, 1), mime: 'text/plain');
      final init = await initiate([1, 2, 3, 4]);
      expect(init.isOk, isTrue);
      final uploadId = init.value['uploadId'] as String;
      expect((await ledger.usage(owner)).reservedBytes, 4);

      await close();
      clock.advance(const Duration(hours: 3));
      await open(quotaBytes: 1000);
      // Reopened ledger still sees the settled object; expired reservation is
      // excluded from usage even before reconcile.
      var usage = await ledger.usage(owner);
      expect(usage.usedBytes, 300);
      expect(usage.reservedBytes, 0);
      final report = await ledger.reconcile();
      expect(report.releasedReservations, 1);
      final rows = await db.query(
        'SELECT status FROM attachment_uploads WHERE id = ?',
        [uploadId],
      );
      expect(rows.single['status'], 'aborted');

      final next = await initiate([5, 6, 7]);
      expect(next.isOk, isTrue);
      await abort(next.value['uploadId'] as String);
    });

    test('存量超额账号保留原数据；按对象重算并同步缓存用量', () async {
      await open(quotaBytes: 1000);
      await seedAttachment('old-video', size: 1500, kind: 'video');
      await seedAttachment('old-image', size: 5000, kind: 'image');

      var usage = await ledger.usage(owner);
      expect(usage.usedBytes, 1500);
      expect(usage.quotaWarning, isTrue);
      expect(usage.aboveFull, isTrue);

      final small = await initiate([1, 2]);
      expect(small.isOk, isTrue, reason: '满额仍需允许 ≤50 MiB 小文件');
      await abort(small.value['uploadId'] as String);

      final big = await service.initiateUpload(
        ownerAccountId: owner,
        mime: 'application/octet-stream',
        size: 50 * mib + 1,
        kind: 'file',
      );
      expect(big.isOk, isFalse);
      expect(big.failureOrNull?.details['reason'], 'quota');

      final report = await ledger.reconcile();
      expect(report.syncedOwners, greaterThanOrEqualTo(1));
      final cached = await db.query(
        'SELECT used_bytes FROM quota WHERE account_id = ?',
        [owner],
      );
      expect(cached.single['used_bytes'], 1500);
      final rows = await db.query(
        'SELECT id FROM attachments WHERE owner_account_id = ? ORDER BY id',
        [owner],
      );
      expect(rows.map((r) => r['id']).toSet(), {'old-image', 'old-video'});
    });

    test('多引用共享同一附件只计量一次', () async {
      await open(quotaBytes: 1000);
      await seedAttachment('shared', size: 500);
      final now = clock.now().toUtc().toIso8601String();
      for (final (kind, id, scope) in [
        ('message', 'm1', 'conv-1'),
        ('message', 'm2', 'conv-1'),
        ('group_file', 'gf1', 'conv-1'),
      ]) {
        await db.execute(
          'INSERT INTO content_refs(ref_id, source_kind, source_id, slot, '
          'attachment_id, scope_id, source_seq, revision, state, created_at, '
          'updated_at) VALUES (?, ?, ?, ?, ?, ?, NULL, 1, ?, ?, ?)',
          [
            'ref_$id',
            kind,
            id,
            kind == 'message' ? 'attachment' : 'content',
            'shared',
            scope,
            'active',
            now,
            now,
          ],
        );
      }
      final usage = await ledger.usage(owner);
      expect(usage.usedBytes, 500, reason: '按 attachments.id 对象去重');
      expect((await ledger.usage(other)).usedBytes, 0);
    });
  });

  group('R3/A4-1 磁盘 <10% 与真实卷探测', () {
    test('磁盘剩余严格低于 10% 时全部新上传被拒（含文字/图片/VRM）', () async {
      await close();
      await open(quotaBytes: 1000, disk: (freeBytes: 9, totalBytes: 100));
      for (final kind in ['file', 'video', 'voice', 'text', 'image', 'live2d']) {
        final result = await service.initiateUpload(
          ownerAccountId: owner,
          mime: 'application/octet-stream',
          size: 1,
          kind: kind,
        );
        expect(result.isOk, isFalse, reason: kind);
        expect(result.failureOrNull?.code, FailureCode.budgetExhausted);
        expect(result.failureOrNull?.details['reason'], 'disk');
      }
    });

    test('磁盘剩余恰为 10% 仍允许上传', () async {
      await close();
      await open(quotaBytes: 1000, disk: (freeBytes: 10, totalBytes: 100));
      final result = await initiate([1]);
      expect(result.isOk, isTrue);
      await abort(result.value['uploadId'] as String);
    });

    test('真实存储卷探测返回可用与总量（free <= total）', () async {
      final probed = await probeVolumeDiskSpace(dir.path);
      expect(probed, isNotNull);
      expect(probed!.totalBytes, greaterThan(0));
      expect(probed.freeBytes, inInclusiveRange(0, probed.totalBytes));
      final cachedProbe = volumeDiskProbe(dir.path);
      final first = await cachedProbe();
      final second = await cachedProbe();
      expect(first.freeBytes, second.freeBytes);
      expect(first.totalBytes, second.totalBytes);
    });
  });

  group('R3/A4-1 兼容路由共用计量', () {
    test('旧 preview/commit 预占→结算走同一账本，不重复入账', () async {
      await open(quotaBytes: 1000);
      final reserve = await ledger.reserveCompat(
        ownerAccountId: owner,
        permitId: 'p1',
        kind: UploadKind.file,
        declaredBytes: 300,
      );
      expect(reserve.isOk, isTrue);
      expect((await ledger.usage(owner)).reservedBytes, 300);

      final settled = await ledger.settleCompat(
        ownerAccountId: owner,
        permitId: 'p1',
        kind: UploadKind.file,
        actualBytes: 300,
      );
      expect(settled.isOk, isTrue);
      final usage = await ledger.usage(owner);
      expect(usage.usedBytes, 300);
      expect(usage.reservedBytes, 0);

      final replay = await ledger.settleCompat(
        ownerAccountId: owner,
        permitId: 'p1',
        kind: UploadKind.file,
        actualBytes: 300,
      );
      expect(replay.isOk, isFalse);
      expect((await ledger.usage(owner)).usedBytes, 300);
    });

    test('旧预览预占超时后不可结算，对账释放', () async {
      await open(quotaBytes: 1000);
      final reserve = await ledger.reserveCompat(
        ownerAccountId: owner,
        permitId: 'p2',
        kind: UploadKind.file,
        declaredBytes: 500,
      );
      expect(reserve.isOk, isTrue);
      clock.advance(const Duration(minutes: 16));
      expect((await ledger.usage(owner)).reservedBytes, 0);
      final settled = await ledger.settleCompat(
        ownerAccountId: owner,
        permitId: 'p2',
        kind: UploadKind.file,
        actualBytes: 500,
      );
      expect(settled.isOk, isFalse);
      expect((await ledger.usage(owner)).usedBytes, 0);
      final report = await ledger.reconcile();
      expect(report.releasedReservations, 1);
    });

    test('旧预览的文字/图片不占聊天配额', () async {
      await open(quotaBytes: 1000);
      final reserve = await ledger.reserveCompat(
        ownerAccountId: owner,
        permitId: 'p3',
        kind: UploadKind.text,
        declaredBytes: 500,
      );
      expect(reserve.isOk, isTrue);
      expect((await ledger.usage(owner)).reservedBytes, 0);
      final settled = await ledger.settleCompat(
        ownerAccountId: owner,
        permitId: 'p3',
        kind: UploadKind.text,
        actualBytes: 0,
      );
      expect(settled.isOk, isTrue);
      expect((await ledger.usage(owner)).usedBytes, 0);
    });
  });
}
