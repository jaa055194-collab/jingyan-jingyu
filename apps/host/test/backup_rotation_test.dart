@Timeout(Duration(minutes: 15))

/// E2 轮转测试：D4（30 天保留）、D5（先验证后轮转）、D6（AC-15 离开到期清理）、
/// 远端副本清理、证据保留裁剪与失败中止。
library;

import 'dart:convert';
import 'dart:io';

import 'package:jingyu_host/src/lifecycle/backup_config.dart';
import 'package:jingyu_host/src/lifecycle/backup_models.dart';
import 'package:jingyu_host/src/lifecycle/backup_remote_sink.dart';
import 'package:jingyu_host/src/lifecycle/backup_rotation.dart';
import 'package:jingyu_host/src/lifecycle/backup_snapshot_service.dart';
import 'package:jingyu_host/src/lifecycle/backup_tar.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:test/test.dart';

import 'backup_test_support.dart';

BackupSnapshotService buildSnapshotService(
  BackupTestFixture fixture, {
  BackupVerifyPort? verify,
  BackupRemoteSink? remote,
  BackupConfig? config,
}) => BackupSnapshotService(
  database: fixture.database,
  config: config ?? fixture.config(remoteRoot: remote == null ? null : fixture.remoteRoot.path),
  clock: fixture.clock,
  encryptor: MarkerTestEncryptor(),
  verify: verify ?? TestVerifyPort(),
  remote: remote,
  evidenceSync: TestEvidenceSync(fixture.database),
  volumeProbe: fixture.secondDiskProbe,
  stagingRoot: fixture.stagingRoot.path,
);

BackupRotationService buildRotationService(
  BackupTestFixture fixture, {
  BackupRemoteSink? remote,
  BackupEvidencePrunePort? evidencePrune,
  BackupVerifyPort? verify,
  bool reverifyNewest = false,
  int retentionDays = 30,
}) => BackupRotationService(
  database: fixture.database,
  config: fixture.config(
    remoteRoot: remote == null ? null : fixture.remoteRoot.path,
    retentionDays: retentionDays,
  ),
  clock: fixture.clock,
  remote: remote,
  evidencePrune: evidencePrune,
  verify: verify,
  reverifyNewest: reverifyNewest,
  stagingRoot: fixture.stagingRoot.path,
);

List<String> archiveFiles(BackupTestFixture fixture) {
  if (!fixture.backupRoot.existsSync()) return const [];
  return [
    for (final entity in fixture.backupRoot.listSync(
      recursive: true,
      followLinks: false,
    ))
      if (entity is File && entity.path.endsWith('.tar.age')) entity.path,
  ]..sort();
}

Future<BackupSnapshot> takeSnapshot(
  BackupTestFixture fixture,
  BackupSnapshotService service,
) async {
  final report = await service.runDaily();
  expect(report.noop, isFalse, reason: 'snapshot must be created');
  expect(report.failureReason, isNull, reason: report.failureReason);
  return report.snapshot!;
}

class _RecordingPrunePort implements BackupEvidencePrunePort {
  final List<int> calls = [];
  bool fail = false;

  @override
  Future<int> pruneBefore(int seq) async {
    calls.add(seq);
    if (fail) throw StateError('evidence log unavailable');
    return 0;
  }
}

void main() {
  group('D4 rotation keeps 30 days and always the newest verified snapshot', () {
    test('35 daily snapshots → only ≤30d plus newest kept; ledger + evidence prune complete', () async {
      final fixture = await createBackupFixture(now: DateTime.utc(2026, 10, 1, 3, 30));
      addTearDown(fixture.dispose);
      await seedAttachment(
        fixture,
        id: 'att-1',
        owner: 'acc-a',
        bytes: utf8.encode('bytes-1'),
      );
      final service = buildSnapshotService(fixture);
      final created = <BackupSnapshot>[];
      for (var day = 0; day < 35; day++) {
        created.add(await takeSnapshot(fixture, service));
        if (day == 1) {
          // 第 3 天起 outbox 有内容 → 之后的快照 evidence_seq = 1。
          await fixture.database.execute(
            'INSERT INTO owner_delete_watermarks (owner_id, scope_key, kind, sequence, updated_at) '
            "VALUES ('acc-a', 'scope-1', 'message', 1, 1700000000000)",
          );
        }
        fixture.clock.advance(const Duration(days: 1));
      }
      expect(created, hasLength(35));
      expect(archiveFiles(fixture), hasLength(35));

      final prune = _RecordingPrunePort();
      final rotation = buildRotationService(fixture, evidencePrune: prune);
      final report = await rotation.run();

      expect(report.abortReason, isNull);
      expect(report.ok, isTrue);
      expect(report.newestVerifiedId, created.last.id);
      // 第 35 次推进后 now = Nov 5 03:30Z；cutoff = Oct 6 03:30Z → Oct 1..Oct 5 共 5 个删除。
      expect(report.removedIds, hasLength(5));
      expect(
        report.removedIds.toSet(),
        {
          created[0].id,
          created[1].id,
          created[2].id,
          created[3].id,
          created[4].id,
        },
      );
      final remaining = archiveFiles(fixture);
      expect(remaining, hasLength(30));
      for (final removed in report.removedIds) {
        expect(remaining.any((path) => path.contains(removed)), isFalse);
      }
      expect(remaining.any((path) => path.contains(created.last.id)), isTrue);
      expect(report.keptIds, hasLength(30));
      expect(report.keptIds, isNot(contains(created[0].id)));
      expect(report.keptIds, contains(created[5].id));

      // 台账：一次轮转，删除/保留/离开证据齐全。
      final rows = await fixture.database.query('SELECT * FROM backup_rotations');
      expect(rows, hasLength(1));
      final run = BackupRotationRun.fromRow(rows.single);
      expect(run.verifiedSnapshotId, created.last.id);
      expect([for (final item in run.removed) item.id], report.removedIds);
      expect(run.removed.first.reasons, ['retention']);
      expect(run.removed.first.localRemoved, isTrue);
      expect(run.failures, isEmpty);
      expect(run.keptIds, hasLength(30));

      // 被轮转出的快照在台账里标记 rotated_at（审计保留）。
      final rotated = await fixture.database.query(
        'SELECT id FROM backup_snapshots WHERE rotated_at IS NOT NULL ORDER BY created_at',
      );
      expect([for (final row in rotated) row['id']], report.removedIds);

      // 证据保留：只裁剪到现存最老快照的 evidence_seq（幸存最老 = 第 5 天，seq=1）。
      expect(prune.calls, [1]);
      expect(report.evidencePruned, 0);
      expect(report.evidencePruneError, isNull);

      // 重跑幂等：无新删除。
      final second = await rotation.run();
      expect(second.abortReason, isNull);
      expect(second.removedIds, isEmpty);
      expect(second.noop, isTrue);
      expect(archiveFiles(fixture), hasLength(30));
      expect(await fixture.database.query('SELECT COUNT(*) AS c FROM backup_rotations'), [
        {'c': 2},
      ]);
    });

    test('rotation prunes remote copies too and keeps only ciphertext keys', () async {
      final fixture = await createBackupFixture(now: DateTime.utc(2026, 10, 1, 3, 30));
      addTearDown(fixture.dispose);
      await seedAttachment(
        fixture,
        id: 'att-1',
        owner: 'acc-a',
        bytes: utf8.encode('bytes-1'),
      );
      final remote = DirectoryRemoteSink(rootDirectory: fixture.remoteRoot.path);
      final service = buildSnapshotService(fixture, remote: remote);
      final first = await takeSnapshot(fixture, service);
      fixture.clock.advance(const Duration(days: 40));
      final second = await takeSnapshot(fixture, service);
      expect(await remote.listKeys(), hasLength(2));

      final rotation = buildRotationService(fixture, remote: remote);
      final report = await rotation.run();
      expect(report.abortReason, isNull);
      expect(report.removedIds, [first.id]);
      expect(
        await remote.listKeys(),
        ['snapshots/${second.id}.tar.age'],
      );
      expect(archiveFiles(fixture), hasLength(1));
      expect(report.run!.removed.single.remoteRemoved, isTrue);
    });
  });

  group('D5 verify before rotation', () {
    test('newest snapshot failed → rotation aborts and deletes nothing', () async {
      final fixture = await createBackupFixture(now: DateTime.utc(2026, 10, 1, 3, 30));
      addTearDown(fixture.dispose);
      await seedAttachment(
        fixture,
        id: 'att-1',
        owner: 'acc-a',
        bytes: utf8.encode('bytes-1'),
      );
      final verify = TestVerifyPort();
      final service = buildSnapshotService(fixture, verify: verify);
      final first = await takeSnapshot(fixture, service);
      fixture.clock.advance(const Duration(days: 40));
      verify.forceOutcome = RestoreOutcome.failed;
      verify.forceReason = 'injected_verify_failure';
      final failedReport = await service.runDaily();
      expect(failedReport.snapshot!.state, BackupState.failed);

      final rotation = buildRotationService(fixture);
      final report = await rotation.run();
      expect(report.abortReason, 'newest_not_verified');
      expect(report.aborted, isTrue);
      expect(report.removedIds, isEmpty);
      expect(report.keptIds, containsAll([first.id, failedReport.snapshot!.id]));
      // 旧快照与失败快照都原样保留。
      expect(archiveFiles(fixture), hasLength(2));
      expect(await fixture.database.query('SELECT COUNT(*) AS c FROM backup_rotations'), [
        {'c': 0},
      ]);
      final rotated = await fixture.database.query(
        'SELECT COUNT(*) AS c FROM backup_snapshots WHERE rotated_at IS NOT NULL',
      );
      expect(rotated.single['c'], 0);
    });

    test('tampered newest archive → digest mismatch aborts rotation and marks the snapshot failed', () async {
      final fixture = await createBackupFixture(now: DateTime.utc(2026, 10, 1, 3, 30));
      addTearDown(fixture.dispose);
      await seedAttachment(
        fixture,
        id: 'att-1',
        owner: 'acc-a',
        bytes: utf8.encode('bytes-1'),
      );
      final service = buildSnapshotService(fixture);
      await takeSnapshot(fixture, service);
      fixture.clock.advance(const Duration(days: 40));
      final newest = await takeSnapshot(fixture, service);
      // 篡改最新归档的一个字节。
      final archive = File(newest.path);
      final bytes = await archive.readAsBytes();
      bytes[bytes.length ~/ 2] = bytes[bytes.length ~/ 2] == 0x41 ? 0x42 : 0x41;
      await archive.writeAsBytes(bytes, flush: true);

      final rotation = buildRotationService(fixture);
      final report = await rotation.run();
      expect(report.abortReason, 'newest_digest_mismatch');
      expect(report.removedIds, isEmpty);
      expect(archiveFiles(fixture), hasLength(2));
      final row = (await fixture.database.query(
        'SELECT state, failure_reason FROM backup_snapshots WHERE id = ?',
        [newest.id],
      )).single;
      expect(row['state'], 'failed');
      expect(row['failure_reason'], 'newest_digest_mismatch');
    });

    test('missing newest archive → abort with newest_archive_missing', () async {
      final fixture = await createBackupFixture(now: DateTime.utc(2026, 10, 1, 3, 30));
      addTearDown(fixture.dispose);
      await seedAttachment(
        fixture,
        id: 'att-1',
        owner: 'acc-a',
        bytes: utf8.encode('bytes-1'),
      );
      final service = buildSnapshotService(fixture);
      await takeSnapshot(fixture, service);
      fixture.clock.advance(const Duration(days: 40));
      final newest = await takeSnapshot(fixture, service);
      await File(newest.path).delete();

      final report = await buildRotationService(fixture).run();
      expect(report.abortReason, 'newest_archive_missing');
      expect(report.removedIds, isEmpty);
      expect(archiveFiles(fixture), hasLength(1));
    });

    test('reverifyNewest uses the injected verify port and aborts on failure', () async {
      final fixture = await createBackupFixture(now: DateTime.utc(2026, 10, 1, 3, 30));
      addTearDown(fixture.dispose);
      await seedAttachment(
        fixture,
        id: 'att-1',
        owner: 'acc-a',
        bytes: utf8.encode('bytes-1'),
      );
      final verify = TestVerifyPort();
      final service = buildSnapshotService(fixture, verify: verify);
      await takeSnapshot(fixture, service);
      fixture.clock.advance(const Duration(days: 40));
      final newest = await takeSnapshot(fixture, service);
      verify.forceOutcome = RestoreOutcome.failed;
      verify.forceReason = 'reverify_failed';

      final report = await buildRotationService(
        fixture,
        verify: verify,
        reverifyNewest: true,
      ).run();
      expect(report.abortReason, 'newest_reverify_failed');
      expect(report.removedIds, isEmpty);
      expect(archiveFiles(fixture), hasLength(2));
      final row = (await fixture.database.query(
        'SELECT state, failure_reason FROM backup_snapshots WHERE id = ?',
        [newest.id],
      )).single;
      expect(row['state'], 'failed');
      expect(row['failure_reason'], 'reverify_failed');
    });

    test('remote copy missing for the newest verified snapshot aborts rotation', () async {
      final fixture = await createBackupFixture(now: DateTime.utc(2026, 10, 1, 3, 30));
      addTearDown(fixture.dispose);
      await seedAttachment(
        fixture,
        id: 'att-1',
        owner: 'acc-a',
        bytes: utf8.encode('bytes-1'),
      );
      final remote = DirectoryRemoteSink(rootDirectory: fixture.remoteRoot.path);
      final service = buildSnapshotService(fixture, remote: remote);
      await takeSnapshot(fixture, service);
      fixture.clock.advance(const Duration(days: 40));
      final newest = await takeSnapshot(fixture, service);
      await remote.delete('snapshots/${newest.id}.tar.age');

      final report = await buildRotationService(fixture, remote: remote).run();
      expect(report.abortReason, 'remote_missing');
      expect(report.removedIds, isEmpty);
      expect(archiveFiles(fixture), hasLength(2));
    });

    test('rotation with no snapshots and no due departures aborts with no_verified_snapshot', () async {
      final fixture = await createBackupFixture(now: DateTime.utc(2026, 10, 1, 3, 30));
      addTearDown(fixture.dispose);
      final report = await buildRotationService(fixture).run();
      expect(report.abortReason, 'no_verified_snapshot');
      expect(report.removedIds, isEmpty);
    });
  });

  group('D6 AC-15 departure rotation', () {
    test('pre-departure snapshots are purged (local+remote) and retention_state becomes rotated', () async {
      final fixture = await createBackupFixture(now: DateTime.utc(2026, 10, 20, 3, 30));
      addTearDown(fixture.dispose);
      await seedAccount(fixture, id: 'acc-a');
      await seedAccount(fixture, id: 'acc-b');
      await seedAttachment(
        fixture,
        id: 'att-a',
        owner: 'acc-a',
        bytes: utf8.encode('a-bytes'),
      );
      await seedAttachment(
        fixture,
        id: 'att-b',
        owner: 'acc-b',
        bytes: utf8.encode('b-bytes'),
      );
      await seedDevice(fixture, accountId: 'acc-a', deviceId: 'dev-a');

      final remote = DirectoryRemoteSink(rootDirectory: fixture.remoteRoot.path);
      final service = buildSnapshotService(fixture, remote: remote);
      final before1 = await takeSnapshot(fixture, service);
      fixture.clock.advance(const Duration(days: 5));
      final before2 = await takeSnapshot(fixture, service);

      // A 离开并清理（真实删除 A 的对象/凭据）。
      final departedAt = DateTime.utc(2026, 11, 1);
      fixture.clock.set(DateTime.utc(2026, 11, 1, 0, 5));
      await fixture.database.execute(
        "DELETE FROM attachments WHERE owner_account_id = 'acc-a'",
      );
      await fixture.database.execute(
        "DELETE FROM content_refs WHERE attachment_id = 'att-a'",
      );
      await fixture.database.execute("DELETE FROM device WHERE account_id = 'acc-a'");
      await seedDeparture(
        fixture,
        accountId: 'acc-a',
        departedAt: departedAt,
        rotationDueAt: departedAt.add(const Duration(days: 30)),
      );
      final outboxBefore = (await fixture.database.query(
        'SELECT COUNT(*) AS c FROM evidence_outbox',
      )).single['c'];

      fixture.clock.set(DateTime.utc(2026, 11, 2, 3, 30));
      final after1 = await takeSnapshot(fixture, service);
      fixture.clock.advance(const Duration(days: 13));
      final after2 = await takeSnapshot(fixture, service);

      // 到期（departed_at + 30d）之后轮转。
      fixture.clock.set(DateTime.utc(2026, 12, 2, 3, 30));
      final prune = _RecordingPrunePort();
      final report = await buildRotationService(
        fixture,
        remote: remote,
        evidencePrune: prune,
      ).run();

      expect(report.abortReason, isNull);
      expect(report.newestVerifiedId, after2.id);
      // 离开前的两个快照被清除（即使它们在 30 天保留期内）。
      expect(report.removedIds.toSet(), {before1.id, before2.id});
      expect(report.departedPurged['acc-a'], [before1.id, before2.id]);
      expect(archiveFiles(fixture), hasLength(2));
      expect(archiveFiles(fixture).every((p) => p.contains(after1.id) || p.contains(after2.id)), isTrue);
      expect(await remote.listKeys(), hasLength(2));

      final run = BackupRotationRun.fromRow(
        (await fixture.database.query('SELECT * FROM backup_rotations')).single,
      );
      expect(run.departedPurged, {
        'acc-a': [before1.id, before2.id],
      });
      expect(
        run.removed.every((item) => item.reasons.contains('departure')),
        isTrue,
      );
      expect(run.removed.every((item) => item.remoteRemoved), isTrue);

      // 回执/作业状态标记为已轮转。
      final receipt = (await fixture.database.query(
        'SELECT retention_state FROM deletion_receipts WHERE account_id = ?',
        ['acc-a'],
      )).single;
      expect(receipt['retention_state'], 'rotated');
      final job = (await fixture.database.query(
        'SELECT retention_state, state FROM departure_jobs WHERE account_id = ?',
        ['acc-a'],
      )).single;
      expect(job['retention_state'], 'rotated');
      expect(job['state'], 'done');
      final ledger = (await fixture.database.query(
        'SELECT state FROM departure_ledger WHERE account_id = ?',
        ['acc-a'],
      )).single;
      expect(ledger['state'], 'done');
      // 轮转不产生新的证据行（无变化 UPDATE 被 WHEN 守卫拦下）。
      final outboxAfter = (await fixture.database.query(
        'SELECT COUNT(*) AS c FROM evidence_outbox',
      )).single['c'];
      expect(outboxAfter, outboxBefore);

      // 最老的幸存快照里没有 A 的任何行（AC-15 证明）。
      final extracted = await fixture.root.createTemp('d6-');
      final tar = File('${extracted.path}/archive.tar');
      await tar.writeAsBytes(
        MarkerTestCipher.decrypt(await File(after1.path).readAsBytes()),
        flush: true,
      );
      final out = Directory('${extracted.path}/out');
      await extractBackupTar(tar, out);
      final db = sqlite.sqlite3.open(
        '${out.path}/host.sqlite',
        mode: sqlite.OpenMode.readOnly,
      );
      try {
        final aAttachments = (db
                .select(
                  "SELECT COUNT(*) AS c FROM attachments WHERE owner_account_id = 'acc-a'",
                )
                .first['c']
            as num).toInt();
        final aDevices = (db
                .select("SELECT COUNT(*) AS c FROM device WHERE account_id = 'acc-a'")
                .first['c']
            as num).toInt();
        final aTokens = (db
                .select(
                  "SELECT COUNT(*) AS c FROM refresh_token rt JOIN device d ON d.id = rt.device_id WHERE d.account_id = 'acc-a'",
                )
                .first['c']
            as num).toInt();
        expect(aAttachments, 0);
        expect(aDevices, 0);
        expect(aTokens, 0);
        final bAttachments = (db
                .select(
                  "SELECT COUNT(*) AS c FROM attachments WHERE owner_account_id = 'acc-b'",
                )
                .first['c']
            as num).toInt();
        expect(bAttachments, 1);
      } finally {
        db.close();
      }
      // 证据保留：幸存最老快照的 evidence_seq 传给裁剪端口。
      expect(prune.calls, hasLength(1));
      expect(prune.calls.single, greaterThanOrEqualTo(0));
    });

    test('F16: due departure with zero remaining snapshots still marks rotated and prunes all evidence', () async {
      final fixture = await createBackupFixture(now: DateTime.utc(2026, 10, 20, 3, 30));
      addTearDown(fixture.dispose);
      await seedAccount(fixture, id: 'acc-a');
      await seedAttachment(
        fixture,
        id: 'att-a',
        owner: 'acc-a',
        bytes: utf8.encode('a-bytes'),
      );
      final service = buildSnapshotService(fixture);
      final only = await takeSnapshot(fixture, service);

      final departedAt = DateTime.utc(2026, 11, 1);
      fixture.clock.set(DateTime.utc(2026, 11, 1, 0, 5));
      await fixture.database.execute(
        "DELETE FROM attachments WHERE owner_account_id = 'acc-a'",
      );
      await seedDeparture(
        fixture,
        accountId: 'acc-a',
        departedAt: departedAt,
        rotationDueAt: departedAt.add(const Duration(days: 30)),
      );
      fixture.clock.set(DateTime.utc(2026, 12, 2, 3, 30));
      final prune = _RecordingPrunePort();
      final report = await buildRotationService(fixture, evidencePrune: prune).run();

      // 唯一（也是最新已验证）的快照本身早于离开 → 仍被清除：保留期不覆盖删除。
      expect(report.abortReason, isNull);
      expect(report.removedIds, [only.id]);
      expect(report.departedPurged['acc-a'], [only.id]);
      expect(archiveFiles(fixture), isEmpty);
      expect(prune.calls, [-1]);
      final receipt = (await fixture.database.query(
        'SELECT retention_state FROM deletion_receipts WHERE account_id = ?',
        ['acc-a'],
      )).single;
      expect(receipt['retention_state'], 'rotated');
    });

    test('due departure with zero snapshots at all still marks rotated (nothing to delete)', () async {
      final fixture = await createBackupFixture(now: DateTime.utc(2026, 12, 2, 3, 30));
      addTearDown(fixture.dispose);
      await seedAccount(fixture, id: 'acc-a');
      await seedDeparture(
        fixture,
        accountId: 'acc-a',
        departedAt: DateTime.utc(2026, 11, 1),
        rotationDueAt: DateTime.utc(2026, 12, 1),
      );
      final prune = _RecordingPrunePort();
      final report = await buildRotationService(fixture, evidencePrune: prune).run();
      expect(report.abortReason, isNull);
      expect(report.removedIds, isEmpty);
      expect(report.departedPurged['acc-a'], isEmpty);
      expect(prune.calls, [-1]);
      final receipt = (await fixture.database.query(
        'SELECT retention_state FROM deletion_receipts WHERE account_id = ?',
        ['acc-a'],
      )).single;
      expect(receipt['retention_state'], 'rotated');
      final rows = await fixture.database.query('SELECT * FROM backup_rotations');
      expect(rows, hasLength(1));
      expect(rows.single['verified_snapshot_id'], '');
    });

    test('a not-yet-due departure is not purged', () async {
      final fixture = await createBackupFixture(now: DateTime.utc(2026, 10, 20, 3, 30));
      addTearDown(fixture.dispose);
      await seedAccount(fixture, id: 'acc-a');
      await seedAttachment(
        fixture,
        id: 'att-a',
        owner: 'acc-a',
        bytes: utf8.encode('a-bytes'),
      );
      final service = buildSnapshotService(fixture);
      final before = await takeSnapshot(fixture, service);
      fixture.clock.set(DateTime.utc(2026, 11, 1, 0, 5));
      await seedDeparture(
        fixture,
        accountId: 'acc-a',
        departedAt: DateTime.utc(2026, 11, 1),
        rotationDueAt: DateTime.utc(2026, 12, 1),
      );
      fixture.clock.set(DateTime.utc(2026, 11, 15, 3, 30));
      final report = await buildRotationService(fixture).run();
      expect(report.abortReason, isNull);
      expect(report.removedIds, isEmpty);
      expect(report.departedPurged, isEmpty);
      expect(archiveFiles(fixture), hasLength(1));
      expect(archiveFiles(fixture).single, contains(before.id));
      final receipt = (await fixture.database.query(
        'SELECT retention_state FROM deletion_receipts WHERE account_id = ?',
        ['acc-a'],
      )).single;
      expect(receipt['retention_state'], 'pendingRotation');
    });
  });

  group('rotation failure handling', () {
    test('evidence prune failure is reported but does not undo completed deletions', () async {
      final fixture = await createBackupFixture(now: DateTime.utc(2026, 10, 1, 3, 30));
      addTearDown(fixture.dispose);
      await seedAttachment(
        fixture,
        id: 'att-1',
        owner: 'acc-a',
        bytes: utf8.encode('bytes-1'),
      );
      final service = buildSnapshotService(fixture);
      await takeSnapshot(fixture, service);
      fixture.clock.advance(const Duration(days: 40));
      await takeSnapshot(fixture, service);
      final prune = _RecordingPrunePort()..fail = true;
      final report = await buildRotationService(fixture, evidencePrune: prune).run();
      expect(report.abortReason, isNull);
      expect(report.removedIds, hasLength(1));
      expect(report.evidencePruneError, 'evidence_prune_failed');
      expect(archiveFiles(fixture), hasLength(1));
    });

    test('an unreadable departure ledger aborts rotation without deleting anything', () async {
      final fixture = await createBackupFixture(now: DateTime.utc(2026, 10, 1, 3, 30));
      addTearDown(fixture.dispose);
      await seedAttachment(
        fixture,
        id: 'att-1',
        owner: 'acc-a',
        bytes: utf8.encode('bytes-1'),
      );
      final service = buildSnapshotService(fixture);
      await takeSnapshot(fixture, service);
      fixture.clock.advance(const Duration(days: 40));
      await takeSnapshot(fixture, service);
      // 写入无法解析的 departed_at。
      await fixture.database.execute(
        'INSERT INTO departure_ledger (account_id, object_counts, moments_to_anonymize, departed_at) '
        "VALUES ('acc-bad', '{}', 0, 'not-a-timestamp')",
      );
      final report = await buildRotationService(fixture).run();
      expect(report.abortReason, 'departure_ledger_invalid');
      expect(report.removedIds, isEmpty);
      expect(archiveFiles(fixture), hasLength(2));
    });

    test('stale created rows older than 24h are marked failed before selection', () async {
      final fixture = await createBackupFixture(now: DateTime.utc(2026, 10, 1, 3, 30));
      addTearDown(fixture.dispose);
      await seedAttachment(
        fixture,
        id: 'att-1',
        owner: 'acc-a',
        bytes: utf8.encode('bytes-1'),
      );
      // 第一天：验证端口缺失 → created（verification_unavailable）。
      final noVerify = BackupSnapshotService(
        database: fixture.database,
        config: fixture.config(),
        clock: fixture.clock,
        encryptor: MarkerTestEncryptor(),
        evidenceSync: TestEvidenceSync(fixture.database),
        volumeProbe: fixture.secondDiskProbe,
        stagingRoot: fixture.stagingRoot.path,
      );
      final created = await noVerify.runDaily();
      expect(created.snapshot!.state, BackupState.created);
      fixture.clock.advance(const Duration(days: 40));
      final verified = await takeSnapshot(
        fixture,
        buildSnapshotService(fixture),
      );
      final report = await buildRotationService(fixture).run();
      expect(report.abortReason, isNull);
      expect(report.newestVerifiedId, verified.id);
      final row = (await fixture.database.query(
        'SELECT state, failure_reason FROM backup_snapshots WHERE id = ?',
        [created.snapshot!.id],
      )).single;
      expect(row['state'], 'failed');
      expect(row['failure_reason'], 'stale_unverified');
    });
  });
}
