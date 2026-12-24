@Timeout(Duration(minutes: 10))

/// E2 每日快照服务测试（D1/D2/D3/D13、F2/F5/F18/F19、待验证与无验证端口）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:jingyu_host/src/lifecycle/attachment_reclaim.dart';
import 'package:jingyu_host/src/lifecycle/backup_config.dart';
import 'package:jingyu_host/src/lifecycle/backup_encryptor.dart';
import 'package:jingyu_host/src/lifecycle/backup_media_manifest.dart';
import 'package:jingyu_host/src/lifecycle/backup_models.dart';
import 'package:jingyu_host/src/lifecycle/backup_remote_sink.dart';
import 'package:jingyu_host/src/lifecycle/backup_snapshot_service.dart';
import 'package:jingyu_host/src/lifecycle/backup_tar.dart';
import 'package:jingyu_host/src/lifecycle/backup_volume.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:test/test.dart';

import 'backup_test_support.dart';

BackupSnapshotService buildService(
  BackupTestFixture fixture, {
  BackupConfig? config,
  BackupEncryptorPort? encryptor,
  BackupVerifyPort? verify,
  bool noVerify = false,
  BackupHoldPort? holds,
  BackupRemoteSink? remote,
  BackupEvidenceSyncPort? evidenceSync,
  bool withSync = true,
  BackupVolumeProbe? volumeProbe,
}) => BackupSnapshotService(
  database: fixture.database,
  config: config ?? fixture.config(),
  clock: fixture.clock,
  encryptor: encryptor ?? MarkerTestEncryptor(),
  holds: holds,
  verify: noVerify ? null : (verify ?? TestVerifyPort()),
  remote: remote,
  evidenceSync: evidenceSync ?? (withSync ? TestEvidenceSync(fixture.database) : null),
  volumeProbe: volumeProbe ?? fixture.secondDiskProbe,
  stagingRoot: fixture.stagingRoot.path,
);

Future<Map<String, ({int size, String sha256})>> inspectDecrypted(File archive) async {
  final temp = await Directory.systemTemp.createTemp('jingyu-e2-inspect-');
  try {
    final tar = File('${temp.path}/archive.tar');
    await tar.writeAsBytes(
      MarkerTestCipher.decrypt(await archive.readAsBytes()),
      flush: true,
    );
    return await inspectBackupTar(tar);
  } finally {
    await temp.delete(recursive: true);
  }
}

Future<Directory> extractDecrypted(BackupTestFixture fixture, File archive) async {
  final dir = await fixture.root.createTemp('extract-');
  final tar = File('${dir.path}/archive.tar');
  await tar.writeAsBytes(
    MarkerTestCipher.decrypt(await archive.readAsBytes()),
    flush: true,
  );
  final out = Directory('${dir.path}/out');
  await extractBackupTar(tar, out);
  return out;
}

List<String> filesUnder(Directory dir) {
  if (!dir.existsSync()) return const [];
  return [
    for (final entity in dir.listSync(recursive: true, followLinks: false))
      if (entity is File) entity.path,
  ]..sort();
}

Future<void> seedEvidenceWatermark(BackupTestFixture fixture) async {
  await fixture.database.execute(
    'INSERT INTO owner_delete_watermarks (owner_id, scope_key, kind, sequence, updated_at) '
    "VALUES ('acc-a', 'scope-1', 'message', 1, 1700000000000)",
  );
}

void main() {
  group('D1 daily snapshot happy path', () {
    test('consistent snapshot + same-point manifest + tar whitelist + ledger created→verified', () async {
      final fixture = await createBackupFixture(now: DateTime.utc(2026, 12, 4, 3, 30));
      addTearDown(fixture.dispose);
      await seedAccount(fixture, id: 'acc-a');
      await seedAccount(fixture, id: 'acc-b');
      await seedAttachment(
        fixture,
        id: 'att-exclusive-a',
        owner: 'acc-a',
        bytes: utf8.encode('exclusive-a-bytes'),
      );
      await seedAttachment(
        fixture,
        id: 'att-shared',
        owner: 'acc-a',
        bytes: utf8.encode('shared-bytes'),
      );
      // 共享附件被 B 的消息再次引用（同一对象、多个 active 引用）。
      await fixture.database.execute(
        'INSERT INTO content_refs (ref_id, source_kind, source_id, slot, '
        'attachment_id, scope_id, source_seq, revision, state, created_at, updated_at) '
        "VALUES ('ref-shared-b', 'message', 'msg-shared-b', 'attachment', "
        "'att-shared', 'conv-b', 1, 1, 'active', ?, ?)",
        ['2026-12-04T00:00:00.000000Z', '2026-12-04T00:00:00.000000Z'],
      );
      await seedVrm(
        fixture,
        owner: 'acc-a',
        assetId: 'vrm-1',
        bytes: utf8.encode('glb-model-bytes'),
      );
      await seedAiProfile(fixture, profileId: 'ai-1', aiAccountId: 'ai-acc-1');
      // B 有一条已排期但尚未投递的主动消息（slot scheduled，无回执）。
      await seedProactiveSlot(
        fixture,
        slotId: 'slot-b',
        ownerId: 'acc-b',
        aiProfileId: 'ai-1',
      );
      await seedEvidenceWatermark(fixture);
      await File('${fixture.dbPath}.kek').writeAsString('synthetic-kek-bytes');

      final encryptor = MarkerTestEncryptor();
      final verify = TestVerifyPort();
      final service = buildService(
        fixture,
        encryptor: encryptor,
        verify: verify,
      );
      final report = await service.runDaily();

      expect(report.noop, isFalse);
      expect(report.failureReason, isNull);
      expect(report.verified, isTrue);
      final snapshot = report.snapshot!;
      expect(snapshot.state, BackupState.verified);
      expect(snapshot.target, BackupTarget.local);
      expect(snapshot.evidenceSeq, 1);
      expect(snapshot.remoteVerified, isFalse);
      expect(snapshot.failureReason, isNull);

      final archive = File(snapshot.path);
      expect(
        archive.path,
        '${fixture.backupRoot.path}${Platform.pathSeparator}snapshots${Platform.pathSeparator}${snapshot.id}.tar.age',
      );
      expect(archive.existsSync(), isTrue);
      expect(await sha256FileHex(archive), snapshot.ageSha256);
      expect(snapshot.tarSha256, encryptor.plaintextDigests.single);
      expect(snapshot.dbSha256, matches(RegExp(r'^[0-9a-f]{64}$')));

      // 解密后 tar 成员白名单精确：无额外成员、无证据日志、无媒体目录路径。
      final members = await inspectDecrypted(archive);
      expect(
        members.keys.toSet(),
        {
          backupDatabaseMember,
          backupKeyMember,
          backupManifestMember,
          'media/att-exclusive-a',
          'media/att-shared',
          'vrm/acc-a/vrm-1',
        },
      );
      expect(members[backupDatabaseMember]!.sha256, snapshot.dbSha256);

      final extracted = await extractDecrypted(fixture, archive);
      final manifest = BackupManifest.fromJson(
        (jsonDecode(
                  await File('${extracted.path}/manifest.json').readAsString(),
                )
                as Map)
            .cast<String, Object?>(),
      );
      expect(manifest.snapshotId, snapshot.id);
      expect(manifest.keyMemberIncluded, isTrue);
      expect(manifest.counts['attachments'], 2);
      expect(manifest.counts['attachmentsCaptured'], 2);
      expect(manifest.counts['attachment.image'], 2);
      expect(manifest.counts['vrmAssets'], 1);
      expect(manifest.counts['vrmCaptured'], 1);
      expect(manifest.contentRefCounts['active'], 3);
      expect(manifest.missing, isEmpty);
      expect(manifest.mismatch, isEmpty);
      expect(
        {for (final entry in manifest.entries) entry.member},
        {
          'media/att-exclusive-a',
          'media/att-shared',
          'vrm/acc-a/vrm-1',
        },
      );
      for (final entry in manifest.entries) {
        expect(members[entry.member]!.size, entry.size);
        expect(members[entry.member]!.sha256, entry.sha256);
      }
      expect(
        members[backupManifestMember]!.sha256,
        sha256Hex(utf8.encode(jsonEncode(manifest.toJson()))),
      );
      // 媒体字节确实在归档里可读（共享附件 / 独占附件 / VRM）。
      expect(
        await File('${extracted.path}/media/att-shared').readAsString(),
        'shared-bytes',
      );
      expect(
        await File('${extracted.path}/vrm/acc-a/vrm-1').readAsString(),
        'glb-model-bytes',
      );

      // 台账：完整一行，created → verified，manifest_json 为计数+摘要。
      final rows = await fixture.database.query('SELECT * FROM backup_snapshots');
      expect(rows, hasLength(1));
      final row = rows.single;
      expect(row['id'], snapshot.id);
      expect(row['state'], 'verified');
      expect(row['target'], 'local');
      expect(row['evidence_seq'], 1);
      expect(row['remote_verified'], 0);
      expect(row['failure_reason'], isNull);
      expect(row['path'], archive.path);
      expect(row['db_sha256'], snapshot.dbSha256);
      expect(row['tar_sha256'], snapshot.tarSha256);
      expect(row['age_sha256'], snapshot.ageSha256);
      final summary = (jsonDecode(row['manifest_json']! as String) as Map)
          .cast<String, Object?>();
      expect(summary['manifestSha256'], manifest.manifestSha256);
      expect(summary['counts'], manifest.counts);
      expect(summary['missingCount'], 0);
      expect(summary['mismatchCount'], 0);
      expect(summary['sameVolumeOverride'], false);
      expect(summary.containsKey('entries'), isFalse);

      // 验证端口被调用一次，参数正确，隔离工作目录在暂存目录内且已清理。
      expect(verify.requests, hasLength(1));
      final request = verify.requests.single;
      expect(request.archivePath, archive.path);
      expect(request.expectedSha256, snapshot.ageSha256);
      expect(request.snapshotId, snapshot.id);
      expect(request.evidenceSeq, 1);
      expect(request.workDir, startsWith(fixture.stagingRoot.path));
      expect(Directory(request.workDir).existsSync(), isFalse);

      // 第二磁盘上只有密文归档；没有明文 tar / sqlite / 媒体副本。
      final backupFiles = filesUnder(fixture.backupRoot);
      expect(backupFiles, [archive.path]);
      expect(backupFiles.where((path) => path.endsWith('.tar')), isEmpty);
      expect(backupFiles.where((path) => path.endsWith('.sqlite')), isEmpty);
      expect(backupFiles.where((path) => path.endsWith('host.sqlite')), isEmpty);
      // 暂存目录已清理。
      expect(filesUnder(fixture.stagingRoot), isEmpty);

      // 查询接口。
      final listed = await service.listSnapshots();
      expect(listed.map((s) => s.id), [snapshot.id]);
      expect((await service.latestVerified())!.id, snapshot.id);
      expect(report.toJson()['state'], 'verified');
    });
  });

  group('D2 consistency under concurrent writes', () {
    test('VACUUM INTO yields a single consistent prefix while a writer commits parent+child pairs', () async {
      final fixture = await createBackupFixture(now: DateTime.utc(2026, 12, 4, 3, 30));
      addTearDown(fixture.dispose);
      await fixture.database.execute(
        'CREATE TABLE probe_parent (id INTEGER PRIMARY KEY, name TEXT NOT NULL)',
      );
      await fixture.database.execute(
        'CREATE TABLE probe_child (id INTEGER PRIMARY KEY, '
        'parent_id INTEGER NOT NULL REFERENCES probe_parent(id), payload TEXT NOT NULL)',
      );
      for (var i = 0; i < 20; i++) {
        await fixture.database.transaction((tx) async {
          await tx.execute(
            'INSERT INTO probe_parent(id, name) VALUES (?, ?)',
            [i, 'p$i'],
          );
          await tx.execute(
            'INSERT INTO probe_child(id, parent_id, payload) VALUES (?, ?, ?)',
            [1000 + i, i, 'c$i'],
          );
        });
      }

      final writer = () async {
        for (var i = 0; i < 120; i++) {
          await fixture.database.transaction((tx) async {
            await tx.execute(
              'INSERT INTO probe_parent(id, name) VALUES (?, ?)',
              [100 + i, 'p${100 + i}'],
            );
            await tx.execute(
              'INSERT INTO probe_child(id, parent_id, payload) VALUES (?, ?, ?)',
              [5000 + i, 100 + i, 'c${100 + i}'],
            );
          });
        }
      }();

      final service = buildService(fixture);
      final report = await service.runDaily();
      await writer;
      expect(report.verified, isTrue);

      final extracted = await extractDecrypted(fixture, File(report.snapshot!.path));
      final db = sqlite.sqlite3.open(
        '${extracted.path}/host.sqlite',
        mode: sqlite.OpenMode.readOnly,
      );
      try {
        final integrity = db.select('PRAGMA integrity_check');
        expect(integrity.single.values.first, 'ok');
        final fk = db.select('PRAGMA foreign_key_check');
        expect(fk, isEmpty);
        final parents =
            (db.select('SELECT COUNT(*) AS c FROM probe_parent').first['c']
                    as num)
                .toInt();
        final children =
            (db.select('SELECT COUNT(*) AS c FROM probe_child').first['c']
                    as num)
                .toInt();
        // 单一一致前缀：父子计数相等（不会出现半对）且 >= 初始 20。
        expect(parents, children);
        expect(parents, greaterThanOrEqualTo(20));
        expect(parents, lessThanOrEqualTo(140));
        final live = await fixture.database.query(
          'SELECT COUNT(*) AS c FROM probe_parent',
        );
        expect(live.single['c'], 140);
      } finally {
        db.close();
      }
    });
  });

  group('D3 A4 cleanup race', () {
    test('hold taken before reading bytes prevents reclaim; manifest is complete; hold released after', () async {
      final fixture = await createBackupFixture(now: DateTime.utc(2026, 12, 4, 3, 30));
      addTearDown(fixture.dispose);
      await seedAccount(fixture, id: 'acc-a');
      // 视频附件 100 天前创建 → 已到期，可被 A4 回收。
      await seedAttachment(
        fixture,
        id: 'att-race',
        owner: 'acc-a',
        kind: 'video',
        bytes: utf8.encode('expiring-video-bytes'),
        at: fixture.clock.now().subtract(const Duration(days: 100)),
      );
      final reclaim = AttachmentReclaimService(
        database: fixture.database,
        mediaDir: '${fixture.dataDir.path}/media',
        clock: fixture.clock,
      );
      final barrier = _BarrierHoldPort(AttachmentHoldRegistryBackupHold(reclaim));
      final service = buildService(
        fixture,
        holds: barrier,
        encryptor: MarkerTestEncryptor(),
        verify: TestVerifyPort(),
      );

      final run = service.runDaily();
      await barrier.acquired.future;
      // 快照持有期间 A4 回收运行：对象被持有，不能删除。
      final during = await reclaim.run();
      expect(during.held, greaterThanOrEqualTo(1));
      expect(during.reclaimed, 0);
      expect(File('${fixture.dataDir.path}/media/acc-a/att-race').existsSync(), isTrue);

      barrier.release.complete();
      final report = await run;
      expect(report.verified, isTrue);
      final members = await inspectDecrypted(File(report.snapshot!.path));
      expect(members.containsKey('media/att-race'), isTrue);

      // 快照结束已释放持有：随后回收可以真实删除该对象。
      final after = await reclaim.run();
      expect(after.reclaimed, 1);
      expect(File('${fixture.dataDir.path}/media/acc-a/att-race').existsSync(), isFalse);
      final holds = await fixture.database.query('SELECT COUNT(*) AS c FROM reclaim_holds');
      expect(holds.single['c'], 0);
    });

    test('hold failure fails the snapshot with hold_failed and never publishes a partial manifest', () async {
      final fixture = await createBackupFixture(now: DateTime.utc(2026, 12, 4, 3, 30));
      addTearDown(fixture.dispose);
      await seedAttachment(
        fixture,
        id: 'att-1',
        owner: 'acc-a',
        bytes: utf8.encode('bytes-1'),
      );
      final encryptor = MarkerTestEncryptor();
      final service = buildService(
        fixture,
        holds: _FailingHoldPort(),
        encryptor: encryptor,
      );
      final report = await service.runDaily();
      expect(report.verified, isFalse);
      expect(report.failureReason, 'hold_failed');
      expect(report.snapshot!.state, BackupState.failed);
      expect(encryptor.calls, 0);
      expect(filesUnder(fixture.backupRoot), isEmpty);
      final rows = await fixture.database.query(
        'SELECT state, failure_reason, path FROM backup_snapshots',
      );
      expect(rows.single['state'], 'failed');
      expect(rows.single['failure_reason'], 'hold_failed');
      expect(rows.single['path'], '');
    });
  });

  group('D13 second physical disk guard', () {
    test('same volume is refused before any write and recorded in the ledger', () async {
      final fixture = await createBackupFixture(now: DateTime.utc(2026, 12, 4, 3, 30));
      addTearDown(fixture.dispose);
      await seedAttachment(
        fixture,
        id: 'att-1',
        owner: 'acc-a',
        bytes: utf8.encode('bytes-1'),
      );
      final encryptor = MarkerTestEncryptor();
      final service = buildService(
        fixture,
        volumeProbe: fixture.sameDiskProbe,
        encryptor: encryptor,
      );
      final report = await service.runDaily();
      expect(report.verified, isFalse);
      expect(report.failureReason, 'second_disk_required');
      expect(encryptor.calls, 0);
      expect(filesUnder(fixture.backupRoot), isEmpty);
      expect(fixture.backupRoot.existsSync(), isFalse);
      final rows = await fixture.database.query(
        'SELECT state, failure_reason, path, manifest_json FROM backup_snapshots',
      );
      expect(rows.single['state'], 'failed');
      expect(rows.single['failure_reason'], 'second_disk_required');
      expect(rows.single['path'], '');
      final summary = (jsonDecode(rows.single['manifest_json']! as String) as Map)
          .cast<String, Object?>();
      expect(summary['sameVolumeOverride'], false);
    });

    test('explicit operator override is allowed and ledger-recorded', () async {
      final fixture = await createBackupFixture(now: DateTime.utc(2026, 12, 4, 3, 30));
      addTearDown(fixture.dispose);
      await seedAttachment(
        fixture,
        id: 'att-1',
        owner: 'acc-a',
        bytes: utf8.encode('bytes-1'),
      );
      final service = buildService(
        fixture,
        config: fixture.config(allowSameVolumeOverride: true),
        volumeProbe: fixture.sameDiskProbe,
      );
      final report = await service.runDaily();
      expect(report.verified, isTrue);
      expect(report.sameVolumeOverride, isTrue);
      final row = (await fixture.database.query(
        'SELECT manifest_json FROM backup_snapshots',
      )).single;
      final summary = (jsonDecode(row['manifest_json']! as String) as Map)
          .cast<String, Object?>();
      expect(summary['sameVolumeOverride'], true);
      expect(File(report.snapshot!.path).existsSync(), isTrue);
    });

    test('default volume probe refuses two temp directories on the same real volume', () async {
      final fixture = await createBackupFixture(now: DateTime.utc(2026, 12, 4, 3, 30));
      addTearDown(fixture.dispose);
      await seedAttachment(
        fixture,
        id: 'att-1',
        owner: 'acc-a',
        bytes: utf8.encode('bytes-1'),
      );
      const probe = DefaultBackupVolumeProbe();
      expect(probe.volumeIdOf(fixture.dataDir.path), probe.volumeIdOf(fixture.backupRoot.path));
      final service = buildService(fixture, volumeProbe: probe);
      final report = await service.runDaily();
      expect(report.failureReason, 'second_disk_required');
      expect(filesUnder(fixture.backupRoot), isEmpty);
    });
  });

  group('F2 encryption failures (no plaintext fallback)', () {
    test('age_failed fails the snapshot and publishes nothing', () async {
      final fixture = await createBackupFixture(now: DateTime.utc(2026, 12, 4, 3, 30));
      addTearDown(fixture.dispose);
      await seedAttachment(
        fixture,
        id: 'att-1',
        owner: 'acc-a',
        bytes: utf8.encode('bytes-1'),
      );
      final encryptor = MarkerTestEncryptor(failWith: 'age_failed');
      final service = buildService(fixture, encryptor: encryptor);
      final report = await service.runDaily();
      expect(report.verified, isFalse);
      expect(report.failureReason, 'age_failed');
      expect(report.snapshot!.state, BackupState.failed);
      expect(encryptor.calls, 1);
      expect(filesUnder(fixture.backupRoot), isEmpty);
      expect(filesUnder(fixture.stagingRoot), isEmpty);
      final row = (await fixture.database.query(
        'SELECT state, failure_reason FROM backup_snapshots',
      )).single;
      expect(row['state'], 'failed');
      expect(row['failure_reason'], 'age_failed');
    });

    test('age_unavailable fails the snapshot and publishes nothing', () async {
      final fixture = await createBackupFixture(now: DateTime.utc(2026, 12, 4, 3, 30));
      addTearDown(fixture.dispose);
      await seedAttachment(
        fixture,
        id: 'att-1',
        owner: 'acc-a',
        bytes: utf8.encode('bytes-1'),
      );
      final service = buildService(
        fixture,
        encryptor: MarkerTestEncryptor(failWith: 'age_unavailable'),
      );
      final report = await service.runDaily();
      expect(report.failureReason, 'age_unavailable');
      expect(filesUnder(fixture.backupRoot), isEmpty);
    });
  });

  group('F18 same-day idempotency', () {
    test('second run same UTC day is a no-op; next day creates a new verified snapshot', () async {
      final fixture = await createBackupFixture(now: DateTime.utc(2026, 12, 4, 3, 30));
      addTearDown(fixture.dispose);
      await seedAttachment(
        fixture,
        id: 'att-1',
        owner: 'acc-a',
        bytes: utf8.encode('bytes-1'),
      );
      final encryptor = MarkerTestEncryptor();
      final service = buildService(fixture, encryptor: encryptor);
      final first = await service.runDaily();
      expect(first.verified, isTrue);
      final second = await service.runDaily();
      expect(second.noop, isTrue);
      expect(second.snapshot!.id, first.snapshot!.id);
      expect(encryptor.calls, 1);
      expect(filesUnder(fixture.backupRoot), hasLength(1));
      expect(await fixture.database.query('SELECT COUNT(*) AS c FROM backup_snapshots'), [
        {'c': 1},
      ]);

      fixture.clock.advance(const Duration(days: 1));
      final third = await service.runDaily();
      expect(third.noop, isFalse);
      expect(third.verified, isTrue);
      expect(third.snapshot!.id, isNot(first.snapshot!.id));
      expect(encryptor.calls, 2);
      expect(filesUnder(fixture.backupRoot), hasLength(2));
    });

    test('a failed attempt is replaced by a retry on the same day (verified is never replaced)', () async {
      final fixture = await createBackupFixture(now: DateTime.utc(2026, 12, 4, 3, 30));
      addTearDown(fixture.dispose);
      await seedAttachment(
        fixture,
        id: 'att-1',
        owner: 'acc-a',
        bytes: utf8.encode('bytes-1'),
      );
      final verify = TestVerifyPort(
        forceOutcome: RestoreOutcome.failed,
        forceReason: 'injected_verify_failure',
      );
      final service = buildService(fixture, verify: verify);
      final failed = await service.runDaily();
      expect(failed.verified, isFalse);
      expect(failed.failureReason, 'injected_verify_failure');
      expect(failed.snapshot!.state, BackupState.failed);

      verify.forceOutcome = null;
      final retried = await service.runDaily();
      expect(retried.noop, isFalse);
      expect(retried.verified, isTrue);
      expect(retried.snapshot!.id, isNot(failed.snapshot!.id));
      final rows = await fixture.database.query(
        'SELECT id, state FROM backup_snapshots ORDER BY created_at, id',
      );
      expect(rows, hasLength(2));
      expect(
        {for (final row in rows) row['state']! as String},
        {'failed', 'verified'},
      );
    });
  });

  group('F19 evidence sync gate', () {
    test('outbox ahead of checkpoint fails the snapshot with evidence_not_synced and publishes nothing', () async {
      final fixture = await createBackupFixture(now: DateTime.utc(2026, 12, 4, 3, 30));
      addTearDown(fixture.dispose);
      await seedAttachment(
        fixture,
        id: 'att-1',
        owner: 'acc-a',
        bytes: utf8.encode('bytes-1'),
      );
      await seedEvidenceWatermark(fixture);
      final encryptor = MarkerTestEncryptor();
      final service = buildService(
        fixture,
        encryptor: encryptor,
        withSync: false,
      );
      final report = await service.runDaily();
      expect(report.verified, isFalse);
      expect(report.failureReason, 'evidence_not_synced');
      expect(encryptor.calls, 0);
      expect(filesUnder(fixture.backupRoot), isEmpty);
      expect(report.snapshot!.evidenceSeq, 0);
    });

    test('a failing sync port leaves the snapshot refused with evidence_not_synced', () async {
      final fixture = await createBackupFixture(now: DateTime.utc(2026, 12, 4, 3, 30));
      addTearDown(fixture.dispose);
      await seedAttachment(
        fixture,
        id: 'att-1',
        owner: 'acc-a',
        bytes: utf8.encode('bytes-1'),
      );
      await seedEvidenceWatermark(fixture);
      final sync = TestEvidenceSync(fixture.database)..fail = true;
      final service = buildService(fixture, evidenceSync: sync);
      final report = await service.runDaily();
      expect(report.failureReason, 'evidence_not_synced');
      expect(sync.syncCalls, 1);
      expect(filesUnder(fixture.backupRoot), isEmpty);
    });

    test('sync port advances the checkpoint and the snapshot records the outbox max as evidence_seq', () async {
      final fixture = await createBackupFixture(now: DateTime.utc(2026, 12, 4, 3, 30));
      addTearDown(fixture.dispose);
      await seedAttachment(
        fixture,
        id: 'att-1',
        owner: 'acc-a',
        bytes: utf8.encode('bytes-1'),
      );
      await seedEvidenceWatermark(fixture);
      final sync = TestEvidenceSync(fixture.database);
      final service = buildService(fixture, evidenceSync: sync);
      final report = await service.runDaily();
      expect(report.verified, isTrue);
      expect(sync.syncCalls, 1);
      expect(report.snapshot!.evidenceSeq, 1);
      final checkpoint = await fixture.database.query(
        'SELECT synced_seq FROM evidence_checkpoint WHERE id = 1',
      );
      expect(checkpoint.single['synced_seq'], 1);
    });
  });

  group('F5 optional remote ciphertext sink', () {
    test('ciphertext-only upload is re-read and SHA-256 verified; no plaintext artifact remotely', () async {
      final fixture = await createBackupFixture(now: DateTime.utc(2026, 12, 4, 3, 30));
      addTearDown(fixture.dispose);
      await seedAttachment(
        fixture,
        id: 'att-1',
        owner: 'acc-a',
        bytes: utf8.encode('bytes-1'),
      );
      final remote = DirectoryRemoteSink(rootDirectory: fixture.remoteRoot.path);
      final service = buildService(
        fixture,
        config: fixture.config(remoteRoot: fixture.remoteRoot.path),
        remote: remote,
      );
      final report = await service.runDaily();
      expect(report.verified, isTrue);
      final snapshot = report.snapshot!;
      expect(snapshot.remoteVerified, isTrue);
      expect(snapshot.state, BackupState.verified);
      final remoteKey = 'snapshots/${snapshot.id}.tar.age';
      final remoteFiles = filesUnder(fixture.remoteRoot);
      expect(remoteFiles, [
        '${fixture.remoteRoot.path}${Platform.pathSeparator}snapshots${Platform.pathSeparator}${snapshot.id}.tar.age',
      ]);
      expect(await remote.sha256Of(remoteKey), snapshot.ageSha256);
      expect(await remote.listKeys(), [remoteKey]);
      // 远端只有密文（age 头），没有任何明文 tar/sqlite/媒体。
      final remoteBytes = await File(remoteFiles.single).readAsBytes();
      expect(
        utf8.decode(remoteBytes.sublist(0, 22)),
        startsWith('age-encryption.org/v1'),
      );
      expect(remoteFiles.where((p) => p.endsWith('.tar')), isEmpty);
      final row = (await fixture.database.query(
        'SELECT remote_verified FROM backup_snapshots',
      )).single;
      expect(row['remote_verified'], 1);
    });

    test('remote SHA-256 mismatch marks the run failed with remote_verified=0 while the local ciphertext stays', () async {
      final fixture = await createBackupFixture(now: DateTime.utc(2026, 12, 4, 3, 30));
      addTearDown(fixture.dispose);
      await seedAttachment(
        fixture,
        id: 'att-1',
        owner: 'acc-a',
        bytes: utf8.encode('bytes-1'),
      );
      final service = buildService(
        fixture,
        remote: _MismatchRemoteSink(),
      );
      final report = await service.runDaily();
      expect(report.verified, isFalse);
      expect(report.failureReason, 'remote_sha256_mismatch');
      final snapshot = report.snapshot!;
      expect(snapshot.state, BackupState.failed);
      expect(snapshot.remoteVerified, isFalse);
      // 本地密文仍保留（本地副本不受远端失败影响），绝无明文。
      expect(File(snapshot.path).existsSync(), isTrue);
      expect(filesUnder(fixture.backupRoot), [snapshot.path]);
      final row = (await fixture.database.query(
        'SELECT state, failure_reason, remote_verified FROM backup_snapshots',
      )).single;
      expect(row['state'], 'failed');
      expect(row['failure_reason'], 'remote_sha256_mismatch');
      expect(row['remote_verified'], 0);
    });
  });

  group('verification outcomes', () {
    test('pending verification keeps the snapshot created (not a rotation prerequisite)', () async {
      final fixture = await createBackupFixture(now: DateTime.utc(2026, 12, 4, 3, 30));
      addTearDown(fixture.dispose);
      await seedAttachment(
        fixture,
        id: 'att-1',
        owner: 'acc-a',
        bytes: utf8.encode('bytes-1'),
      );
      final service = buildService(fixture, verify: PendingVerifyPort());
      final report = await service.runDaily();
      expect(report.verified, isFalse);
      expect(report.failureReason, 'pending_verification');
      expect(report.snapshot!.state, BackupState.created);
      final row = (await fixture.database.query(
        'SELECT state, failure_reason FROM backup_snapshots',
      )).single;
      expect(row['state'], 'created');
      expect(row['failure_reason'], 'pending_verification');
      expect(await service.latestVerified(), isNull);
    });

    test('missing verify port leaves the snapshot created with verification_unavailable', () async {
      final fixture = await createBackupFixture(now: DateTime.utc(2026, 12, 4, 3, 30));
      addTearDown(fixture.dispose);
      await seedAttachment(
        fixture,
        id: 'att-1',
        owner: 'acc-a',
        bytes: utf8.encode('bytes-1'),
      );
      final service = buildService(fixture, noVerify: true);
      final report = await service.runDaily();
      expect(report.verified, isFalse);
      expect(report.failureReason, 'verification_unavailable');
      expect(report.snapshot!.state, BackupState.created);
      expect(File(report.snapshot!.path).existsSync(), isTrue);
    });

    test('invalid config fails with config_invalid and writes nothing', () async {
      final fixture = await createBackupFixture(now: DateTime.utc(2026, 12, 4, 3, 30));
      addTearDown(fixture.dispose);
      final bad = BackupConfig(
        dataDir: fixture.dataDir.path,
        backupRoot: fixture.backupRoot.path,
        databasePath: fixture.dbPath,
        agePath: testAgePath,
        recipientPublicKey: null,
      );
      final service = buildService(fixture, config: bad);
      final report = await service.runDaily();
      expect(report.failureReason, 'config_invalid');
      expect(filesUnder(fixture.backupRoot), isEmpty);
      final row = (await fixture.database.query(
        'SELECT state, failure_reason FROM backup_snapshots',
      )).single;
      expect(row['state'], 'failed');
      expect(row['failure_reason'], 'config_invalid');
    });
  });
}

class _BarrierHoldPort implements BackupHoldPort {
  _BarrierHoldPort(this.inner);

  final BackupHoldPort inner;
  final Completer<void> acquired = Completer<void>();
  final Completer<void> release = Completer<void>();

  @override
  Future<void> acquire({
    required String attachmentId,
    required String holderId,
    required Duration ttl,
  }) async {
    await inner.acquire(
      attachmentId: attachmentId,
      holderId: holderId,
      ttl: ttl,
    );
    if (!acquired.isCompleted) acquired.complete();
    await release.future;
  }

  @override
  Future<void> releaseAll(String holderId) => inner.releaseAll(holderId);
}

class _FailingHoldPort implements BackupHoldPort {
  @override
  Future<void> acquire({
    required String attachmentId,
    required String holderId,
    required Duration ttl,
  }) async {
    throw StateError('hold registry unavailable');
  }

  @override
  Future<void> releaseAll(String holderId) async {}
}

class _MismatchRemoteSink implements BackupRemoteSink {
  @override
  bool get configured => true;

  @override
  Future<BackupRemotePushResult> pushCiphertext({
    required String key,
    required File ciphertext,
    required String expectedSha256,
  }) async => BackupRemotePushResult(
    ok: false,
    verified: false,
    bytes: await ciphertext.length(),
    remoteSha256: '0' * 64,
    reason: 'remote_sha256_mismatch',
  );

  @override
  Future<void> delete(String key) async {}

  @override
  Future<String?> sha256Of(String key) async => null;

  @override
  Future<List<String>> listKeys() async => const [];
}
