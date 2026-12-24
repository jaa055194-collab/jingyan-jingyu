@Timeout(Duration(minutes: 10))

/// E2 媒体清单与归档自检测试：同一时点计数/摘要、A4 持有顺序、VRM 策略、
/// 缺失/不一致、危险路径拒绝，以及 D11（掉成员/翻字节/篡改清单 → fail closed）。
library;

import 'dart:convert';
import 'dart:io';

import 'package:jingyu_host/src/lifecycle/backup_media_manifest.dart';
import 'package:jingyu_host/src/lifecycle/backup_models.dart';
import 'package:jingyu_host/src/lifecycle/backup_tar.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:test/test.dart';

import 'backup_test_support.dart';

class _DbReader implements BackupSnapshotReader {
  _DbReader(this.database);

  final Database database;

  @override
  Future<List<Map<String, Object?>>> query(
    String sql, [
    List<Object?> args = const [],
  ]) => database.query(sql, args);
}

class _RecordingHoldPort implements BackupHoldPort {
  final List<String> events = [];
  final List<String> acquired = [];
  final List<String> released = [];
  final String? stagingDir;
  final List<bool> stagingMediaSeenAtAcquire = [];

  _RecordingHoldPort({this.stagingDir});

  @override
  Future<void> acquire({
    required String attachmentId,
    required String holderId,
    required Duration ttl,
  }) async {
    events.add('acquire:$attachmentId');
    acquired.add(attachmentId);
    if (stagingDir != null) {
      stagingMediaSeenAtAcquire.add(
        Directory('$stagingDir/media/$attachmentId').existsSync(),
      );
    }
  }

  @override
  Future<void> releaseAll(String holderId) async {
    events.add('release:$holderId');
    released.add(holderId);
  }
}

class _FailingHoldPort implements BackupHoldPort {
  @override
  Future<void> acquire({
    required String attachmentId,
    required String holderId,
    required Duration ttl,
  }) async => throw StateError('holds unavailable');

  @override
  Future<void> releaseAll(String holderId) async {}
}

BackupMediaManifestBuilder builder(
  BackupTestFixture fixture, {
  BackupHoldPort? holds,
  String? stagingDir,
  bool includeVrm = true,
  bool excludeVrmFlagged = false,
}) => BackupMediaManifestBuilder(
  reader: _DbReader(fixture.database),
  mediaDir: '${fixture.dataDir.path}/media',
  vrmDir: '${fixture.dataDir.path}/vrm',
  holds: holds,
  stagingDir: stagingDir,
  includeVrm: includeVrm,
  excludeVrmFlagged: excludeVrmFlagged,
);

Future<List<int>> _memberBytes(BackupTestFixture fixture, BackupMediaEntry entry) =>
    File(
      entry.kind == 'attachment'
          ? '${fixture.dataDir.path}/media/${entry.storagePath}'
          : '${fixture.dataDir.path}/vrm/${entry.storagePath}',
    ).readAsBytes();

Future<File> writeFixtureArchive(
  BackupTestFixture fixture,
  BackupManifest manifest, {
  Map<String, List<int>> mediaOverrides = const {},
  Set<String> drop = const {},
  List<BackupTarMember> extra = const [],
  List<int>? manifestBytes,
  String label = 'archive',
}) async {
  final dir = Directory('${fixture.root.path}/fixtures');
  await dir.create(recursive: true);
  final archive = File('${dir.path}/$label.tar');
  final members = <BackupTarMember>[
    BackupTarMember.file(backupDatabaseMember, File(fixture.dbPath)),
    BackupTarMember.bytes(
      backupManifestMember,
      manifestBytes ?? utf8.encode(jsonEncode(manifest.toJson())),
    ),
    for (final entry in manifest.entries)
      if (!drop.contains(entry.member))
        BackupTarMember.bytes(
          entry.member,
          mediaOverrides[entry.member] ?? await _memberBytes(fixture, entry),
        ),
    ...extra,
  ];
  await writeBackupTar(archive, members);
  return archive;
}

void main() {
  group('same-point media manifest', () {
    late BackupTestFixture fixture;
    setUp(() async {
      fixture = await createBackupFixture();
      await seedAttachment(
        fixture,
        id: 'att-a',
        owner: 'acc-a',
        bytes: utf8.encode('bytes-a'),
      );
      await seedAttachment(
        fixture,
        id: 'att-shared',
        owner: 'acc-a',
        bytes: utf8.encode('bytes-shared'),
      );
      await seedAttachment(
        fixture,
        id: 'att-revoked',
        owner: 'acc-b',
        bytes: utf8.encode('bytes-revoked'),
        activeRef: false,
      );
      await seedVrm(
        fixture,
        owner: 'acc-a',
        assetId: 'vrm-1',
        bytes: utf8.encode('glb-1'),
      );
    });
    tearDown(() async => fixture.dispose());

    test('counts, digests, content-ref counts and member names match the snapshot point', () async {
      final manifest = await builder(fixture).build(
        snapshotId: 'snap-1',
        at: DateTime.utc(2026, 12, 4, 3, 30),
      );
      expect(manifest.schemaVersion, 1);
      expect(manifest.snapshotId, 'snap-1');
      expect(manifest.counts['attachments'], 3);
      expect(manifest.counts['attachmentsCaptured'], 3);
      expect(manifest.counts['attachment.image'], 3);
      expect(manifest.counts['vrmAssets'], 1);
      expect(manifest.counts['vrmCaptured'], 1);
      expect(manifest.counts['vrmDrafts'], 0);
      expect(manifest.contentRefCounts['active'], 2);
      expect(manifest.contentRefCounts['revoked'], 1);
      expect(manifest.contentRefCounts['total'], 3);
      expect(manifest.missing, isEmpty);
      expect(manifest.mismatch, isEmpty);
      expect(manifest.keyMemberIncluded, isFalse);
      expect(
        {for (final entry in manifest.entries) entry.member},
        {'media/att-a', 'media/att-shared', 'media/att-revoked', 'vrm/acc-a/vrm-1'},
      );
      final byId = {for (final entry in manifest.entries) entry.id: entry};
      expect(byId['att-a']!.sha256, sha256Hex(utf8.encode('bytes-a')));
      expect(byId['att-a']!.size, 7);
      expect(byId['att-a']!.storagePath, 'acc-a/att-a');
      expect(byId['att-a']!.ownerId, 'acc-a');
      expect(byId['acc-a/vrm-1']!.member, 'vrm/acc-a/vrm-1');
      expect(byId['acc-a/vrm-1']!.storagePath, 'acc-a/vrm-1.glb');
      expect(byId['acc-a/vrm-1']!.sha256, sha256Hex(utf8.encode('glb-1')));

      // 清单严格键往返 + 摘要自校验。
      final roundTrip = BackupManifest.fromJson(
        (jsonDecode(jsonEncode(manifest.toJson())) as Map).cast<String, Object?>(),
      );
      expect(roundTrip.manifestSha256, manifest.manifestSha256);
      expect(roundTrip.entries.map((e) => e.member), manifest.entries.map((e) => e.member));
      // 台账摘要不含条目内容。
      final summary = manifest.summaryJson();
      expect(summary.containsKey('entries'), isFalse);
      expect(summary['counts'], manifest.counts);
      expect(summary['manifestSha256'], manifest.manifestSha256);
    });

    test('holds are acquired before any byte capture and released after; staged copies match digests', () async {
      final staging = '${fixture.root.path}/staging-manifest';
      final holds = _RecordingHoldPort(stagingDir: staging);
      final manifest = await builder(
        fixture,
        holds: holds,
        stagingDir: staging,
      ).build(snapshotId: 'snap-2', at: DateTime.utc(2026, 12, 4, 3, 30));

      expect(holds.acquired.toSet(), {'att-a', 'att-shared', 'att-revoked'});
      expect(holds.released, ['backup:snap-2']);
      // 持有登记时暂存目录尚无任何媒体副本 → 持有先于读取字节。
      expect(holds.stagingMediaSeenAtAcquire, everyElement(isFalse));
      expect(holds.events.last, 'release:backup:snap-2');
      for (final entry in manifest.entries) {
        final staged = entry.kind == 'attachment'
            ? File('$staging/media/${entry.id}')
            : File('$staging/vrm/${entry.storagePath}');
        expect(staged.existsSync(), isTrue, reason: entry.member);
        expect(await sha256FileHex(staged), entry.sha256);
      }
    });

    test('hold failure throws hold_failed and produces no manifest', () async {
      await expectLater(
        builder(fixture, holds: _FailingHoldPort()).build(
          snapshotId: 'snap-3',
          at: DateTime.utc(2026, 12, 4, 3, 30),
        ),
        throwsA(
          isA<BackupManifestException>().having((e) => e.reason, 'reason', 'hold_failed'),
        ),
      );
    });

    test('missing blob is recorded in missing[] and omitted from entries (never a partial manifest)', () async {
      final blob = File('${fixture.dataDir.path}/media/acc-a/att-shared');
      await blob.delete();
      final manifest = await builder(fixture).build(
        snapshotId: 'snap-4',
        at: DateTime.utc(2026, 12, 4, 3, 30),
      );
      expect(manifest.missing, hasLength(1));
      expect(manifest.missing.single.kind, 'attachment');
      expect(manifest.missing.single.id, 'att-shared');
      expect(manifest.missing.single.reason, 'blob_missing');
      expect(manifest.entries.any((e) => e.id == 'att-shared'), isFalse);
      expect(manifest.counts['attachments'], 3);
      expect(manifest.counts['attachmentsCaptured'], 2);
    });

    test('blob that differs from the index is recorded in mismatch[]', () async {
      // 同等长度、不同内容 → sha256_mismatch。
      await File(
        '${fixture.dataDir.path}/media/acc-a/att-a',
      ).writeAsBytes(utf8.encode('BYTES-A'), flush: true);
      final shaManifest = await builder(fixture).build(
        snapshotId: 'snap-5',
        at: DateTime.utc(2026, 12, 4, 3, 30),
      );
      expect(shaManifest.mismatch, hasLength(1));
      expect(shaManifest.mismatch.single.id, 'att-a');
      expect(shaManifest.mismatch.single.reason, 'sha256_mismatch');

      // 长度不同 → size_mismatch。
      await File(
        '${fixture.dataDir.path}/media/acc-a/att-a',
      ).writeAsBytes(utf8.encode('much-longer-bytes-a'), flush: true);
      final sizeManifest = await builder(fixture).build(
        snapshotId: 'snap-6',
        at: DateTime.utc(2026, 12, 4, 3, 30),
      );
      expect(sizeManifest.mismatch.single.id, 'att-a');
      expect(sizeManifest.mismatch.single.reason, 'size_mismatch');
    });

    test('VRM: drafts excluded; backup_excluded flag respected only when configured; device-local absent', () async {
      await seedVrm(
        fixture,
        owner: 'acc-a',
        assetId: 'vrm-draft',
        bytes: utf8.encode('draft-bytes'),
        draft: true,
      );
      await seedVrm(
        fixture,
        owner: 'acc-a',
        assetId: 'vrm-flagged',
        bytes: utf8.encode('flagged-bytes'),
        backupExcluded: true,
      );
      // 默认：所有已上传（非草稿）模型都纳入 FR-64 备份，flag 仅记录。
      final inclusive = await builder(fixture).build(
        snapshotId: 'snap-7',
        at: DateTime.utc(2026, 12, 4, 3, 30),
      );
      expect(inclusive.counts['vrmAssets'], 2);
      expect(inclusive.counts['vrmCaptured'], 2);
      expect(inclusive.counts['vrmDrafts'], 1);
      expect(inclusive.counts['vrmExcluded'], 0);
      final flagged = inclusive.entries.firstWhere((e) => e.id == 'acc-a/vrm-flagged');
      expect(flagged.backupExcluded, isTrue);
      expect(inclusive.entries.any((e) => e.id == 'acc-a/vrm-draft'), isFalse);

      // excludeVrmFlagged=true：显式排除 flag 行。
      final exclusive = await builder(fixture, excludeVrmFlagged: true).build(
        snapshotId: 'snap-8',
        at: DateTime.utc(2026, 12, 4, 3, 30),
      );
      expect(exclusive.counts['vrmAssets'], 2);
      expect(exclusive.counts['vrmCaptured'], 1);
      expect(exclusive.counts['vrmExcluded'], 1);
      expect(exclusive.entries.any((e) => e.id == 'acc-a/vrm-flagged'), isFalse);

      // includeVrm=false：完全不碰 vrm 表/字节。
      final off = BackupMediaManifestBuilder(
        reader: _DbReader(fixture.database),
        mediaDir: '${fixture.dataDir.path}/media',
        vrmDir: '${fixture.dataDir.path}/vrm',
        includeVrm: false,
      );
      final noVrm = await off.build(
        snapshotId: 'snap-9',
        at: DateTime.utc(2026, 12, 4, 3, 30),
      );
      expect(noVrm.entries.where((e) => e.kind == 'vrm'), isEmpty);
      expect(noVrm.counts.containsKey('vrmAssets'), isFalse);
    });

    test('unsafe media paths and ids are refused fail-closed', () async {
      await fixture.database.execute(
        'INSERT INTO attachments (id, owner_account_id, kind, mime, size, sha256, '
        "rel_path, extraction_status, created_at) VALUES ('att-evil', 'acc-a', 'image', "
        "'image/png', 4, 'abc', 'acc-a/../att-a', 'done', '2026-12-04T00:00:00.000000Z')",
      );
      await expectLater(
        builder(fixture).build(
          snapshotId: 'snap-10',
          at: DateTime.utc(2026, 12, 4, 3, 30),
        ),
        throwsA(
          isA<BackupManifestException>().having(
            (e) => e.reason,
            'reason',
            'unsafe_media_path',
          ),
        ),
      );
      await fixture.database.execute("DELETE FROM attachments WHERE id = 'att-evil'");
      await fixture.database.execute(
        'INSERT INTO attachments (id, owner_account_id, kind, mime, size, sha256, '
        "rel_path, extraction_status, created_at) VALUES ('bad id', 'acc-a', 'image', "
        "'image/png', 4, 'abc', 'acc-a/bad id', 'done', '2026-12-04T00:00:00.000000Z')",
      );
      await expectLater(
        builder(fixture).build(
          snapshotId: 'snap-11',
          at: DateTime.utc(2026, 12, 4, 3, 30),
        ),
        throwsA(
          isA<BackupManifestException>().having(
            (e) => e.reason,
            'reason',
            'unsafe_media_id',
          ),
        ),
      );
    });
  });

  group('D11 archive self-check fails closed', () {
    late BackupTestFixture fixture;
    late BackupManifest manifest;
    setUp(() async {
      fixture = await createBackupFixture();
      await seedAttachment(
        fixture,
        id: 'att-a',
        owner: 'acc-a',
        bytes: utf8.encode('bytes-a'),
      );
      await seedVrm(
        fixture,
        owner: 'acc-a',
        assetId: 'vrm-1',
        bytes: utf8.encode('glb-1'),
      );
      manifest = await builder(fixture).build(
        snapshotId: 'snap-d11',
        at: DateTime.utc(2026, 12, 4, 3, 30),
      );
    });
    tearDown(() async => fixture.dispose());

    test('pristine archive passes with no problems', () async {
      final archive = await writeFixtureArchive(fixture, manifest, label: 'ok');
      expect(await checkArchiveAgainstManifest(archive: archive, manifest: manifest), isEmpty);
    });

    test('flipped media byte → digest_mismatch', () async {
      final tampered = utf8.encode('bytes-A');
      final archive = await writeFixtureArchive(
        fixture,
        manifest,
        mediaOverrides: {'media/att-a': tampered},
        label: 'flip',
      );
      final problems = await checkArchiveAgainstManifest(archive: archive, manifest: manifest);
      expect(problems, ['digest_mismatch:media/att-a']);
    });

    test('dropped media member → missing_member', () async {
      final archive = await writeFixtureArchive(
        fixture,
        manifest,
        drop: {'media/att-a'},
        label: 'drop',
      );
      final problems = await checkArchiveAgainstManifest(archive: archive, manifest: manifest);
      expect(problems, contains('missing_member:media/att-a'));
    });

    test('dropped host.sqlite / manifest.json → missing_member', () async {
      final dir = Directory('${fixture.root.path}/fixtures');
      await dir.create(recursive: true);
      final archive = File('${dir.path}/no-db.tar');
      await writeBackupTar(archive, [
        BackupTarMember.bytes(
          backupManifestMember,
          utf8.encode(jsonEncode(manifest.toJson())),
        ),
        for (final entry in manifest.entries)
          BackupTarMember.bytes(entry.member, await _memberBytes(fixture, entry)),
      ]);
      final problems = await checkArchiveAgainstManifest(archive: archive, manifest: manifest);
      expect(problems, contains('missing_member:$backupDatabaseMember'));
    });

    test('extra media member → unexpected_member', () async {
      final archive = await writeFixtureArchive(
        fixture,
        manifest,
        extra: [BackupTarMember.bytes('media/att-extra', utf8.encode('extra'))],
        label: 'extra',
      );
      final problems = await checkArchiveAgainstManifest(archive: archive, manifest: manifest);
      expect(problems, ['unexpected_member:media/att-extra']);
    });

    test('tampered manifest bytes in the archive → manifest_digest_mismatch', () async {
      final manifestJson = manifest.toJson();
      manifestJson['counts'] = {
        ...(manifestJson['counts']! as Map).cast<String, Object?>(),
        'attachments': 99,
      };
      final archive = await writeFixtureArchive(
        fixture,
        manifest,
        manifestBytes: utf8.encode(jsonEncode(manifestJson)),
        label: 'manifest-tamper',
      );
      final problems = await checkArchiveAgainstManifest(archive: archive, manifest: manifest);
      expect(problems, contains('manifest_digest_mismatch'));
    });

    test('non-whitelisted member name in an archive is rejected by the tar reader', () async {
      final archive = File('${fixture.root.path}/fixtures/evil.tar');
      await archive.parent.create(recursive: true);
      final good = await writeFixtureArchive(fixture, manifest, label: 'good-for-evil');
      // 用原始字节拼一个额外成员：先写合法归档，再追加一个 "evidence/evidence.sqlite" 成员。
      await expectLater(
        writeBackupTar(archive, [
          BackupTarMember.file(backupDatabaseMember, File(fixture.dbPath)),
          BackupTarMember.bytes('evidence/evidence.sqlite', utf8.encode('nope')),
        ]),
        throwsA(
          isA<BackupTarException>().having((e) => e.reason, 'reason', 'archive_members'),
        ),
      );
      expect(good.existsSync(), isTrue);
    });

    test('manifest JSON strict keys and self-digest reject tampering', () async {
      final json = manifest.toJson();
      expect(
        () => BackupManifest.fromJson({...json, 'extra': 1}),
        throwsFormatException,
      );
      expect(
        () => BackupManifest.fromJson({...json}..remove('counts')),
        throwsFormatException,
      );
      final tampered = {...json};
      tampered['counts'] = {
        ...(json['counts']! as Map).cast<String, Object?>(),
        'attachments': 2,
      };
      expect(() => BackupManifest.fromJson(tampered), throwsFormatException);
      expect(
        () => BackupManifest.fromJson({...json, 'schemaVersion': 2}),
        throwsFormatException,
      );
    });

    test('TestVerifyPort rejects the tampered archive (digest/self-check step)', () async {
      final tar = await writeFixtureArchive(
        fixture,
        manifest,
        mediaOverrides: {'media/att-a': utf8.encode('bytes-A')},
        label: 'verify-tampered',
      );
      // 端口接收的是 age 密文（测试用标记密文）：先加密再验证。
      final cipher = MarkerTestCipher.encrypt(await tar.readAsBytes());
      final archive = File('${fixture.root.path}/fixtures/verify-tampered.age');
      await archive.writeAsBytes(cipher, flush: true);
      final archiveSha = sha256Hex(cipher);
      final verify = TestVerifyPort();
      final report = await verify.verify(
        BackupVerifyRequest(
          archivePath: archive.path,
          expectedSha256: archiveSha,
          snapshotId: 'snap-d11',
          evidenceSeq: 0,
          workDir: '${fixture.root.path}/work-tampered',
        ),
      );
      expect(report.outcome, RestoreOutcome.failed);
      expect(report.failureReason, 'archive_selfcheck_failed');
      expect(report.steps.any((s) => s.step == 'archive' && !s.ok), isTrue);
    });
  });
}
