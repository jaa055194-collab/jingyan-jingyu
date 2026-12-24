/// E2 备份/轮转测试夹具（真实 SQLite + 临时目录 + 假时钟）。
///
/// 测试夹具不是产品代码：标记密文、假卷探针、测试用隔离验证端口都只在这里。
/// 生产装配必须注入真实 `age` 加密器与 E2 恢复服务提供的 `BackupVerifyPort`。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/lifecycle/backup_config.dart';
import 'package:jingyu_host/src/lifecycle/backup_encryptor.dart';
import 'package:jingyu_host/src/lifecycle/backup_media_manifest.dart';
import 'package:jingyu_host/src/lifecycle/backup_migrations.dart';
import 'package:jingyu_host/src/lifecycle/backup_models.dart';
import 'package:jingyu_host/src/lifecycle/backup_tar.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;

/// 测试用收件人公钥（合法 `age1...` 形状，非真实密钥）。
const String testAgeRecipient =
    'age1qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqq';

/// 测试用 `age` 可执行文件路径（绝对路径；生产加密器测试会替换/校验存在性）。
String get testAgePath =>
    Platform.isWindows ? r'C:\jingyu-test\age.exe' : '/jingyu-test/age';

/// 完整真实迁移集 + 1333（若 Lead 已把 backupMigrations 注册进默认计划则不重复）。
List<Migration> backupTestMigrations() {
  final plan = defaultMigrationPlan();
  final versions = {for (final migration in plan) migration.version};
  return [
    ...plan,
    for (final migration in backupMigrations)
      if (!versions.contains(migration.version)) migration,
  ];
}

String sha256Hex(List<int> bytes) => sha256.convert(bytes).toString();

Future<String> sha256FileHex(File file) async =>
    (await sha256.bind(file.openRead()).single).toString();

/// 测试夹具：根目录、数据目录、备份根（模拟第二磁盘）、远端目录、暂存目录。
class BackupTestFixture {
  BackupTestFixture({
    required this.root,
    required this.dataDir,
    required this.backupRoot,
    required this.remoteRoot,
    required this.stagingRoot,
    required this.dbPath,
    required this.database,
    required this.clock,
  });

  final Directory root;
  final Directory dataDir;
  final Directory backupRoot;
  final Directory remoteRoot;
  final Directory stagingRoot;
  final String dbPath;
  final SqliteDatabase database;
  final FakeClock clock;

  BackupConfig config({
    bool enabled = true,
    bool requireSecondDisk = true,
    bool allowSameVolumeOverride = false,
    String? remoteRoot,
    bool includeVrm = true,
    bool excludeVrmFlagged = false,
    int retentionDays = 30,
    Duration holdTtl = const Duration(hours: 1),
  }) => BackupConfig(
    dataDir: dataDir.path,
    backupRoot: backupRoot.path,
    enabled: enabled,
    databasePath: dbPath,
    mediaDir: '${dataDir.path}/media',
    vrmDir: '${dataDir.path}/vrm',
    requireSecondDisk: requireSecondDisk,
    allowSameVolumeOverride: allowSameVolumeOverride,
    agePath: testAgePath,
    recipientPublicKey: testAgeRecipient,
    retentionDays: retentionDays,
    includeVrm: includeVrm,
    excludeVrmFlagged: excludeVrmFlagged,
    remoteRoot: remoteRoot,
    holdTtl: holdTtl,
  );

  /// 假卷探针：数据目录 = vol-data，备份根 = vol-backup（模拟第二物理磁盘）。
  BackupVolumeProbe get secondDiskProbe =>
      FakeVolumeProbe({dataDir.path: 'vol-data', backupRoot.path: 'vol-backup'});

  /// 同卷假探针（模拟备份根落在数据卷）。
  BackupVolumeProbe get sameDiskProbe =>
      FakeVolumeProbe({dataDir.path: 'vol-data', backupRoot.path: 'vol-data'});

  Future<void> dispose() async {
    try {
      await database.close();
    } catch (_) {}
    try {
      await root.delete(recursive: true);
    } catch (_) {}
  }
}

Future<BackupTestFixture> createBackupFixture({DateTime? now}) async {
  final root = await Directory.systemTemp.createTemp('jingyu-e2-backup-');
  final dataDir = Directory('${root.path}/data');
  await dataDir.create(recursive: true);
  final backupRoot = Directory('${root.path}/backup');
  final remoteRoot = Directory('${root.path}/remote');
  final stagingRoot = Directory('${root.path}/staging');
  final dbPath = '${dataDir.path}/host.sqlite';
  final database = await SqliteDatabase.open(
    dbPath,
    migrations: backupTestMigrations(),
  );
  return BackupTestFixture(
    root: root,
    dataDir: dataDir,
    backupRoot: backupRoot,
    remoteRoot: remoteRoot,
    stagingRoot: stagingRoot,
    dbPath: dbPath,
    database: database,
    clock: FakeClock(now ?? DateTime.utc(2026, 12, 4, 3, 30)),
  );
}

// ---------------------------------------------------------------------------
// Seeding
// ---------------------------------------------------------------------------

Future<void> seedAttachment(
  BackupTestFixture fixture, {
  required String id,
  required String owner,
  required List<int> bytes,
  String kind = 'image',
  String mime = 'image/png',
  String? conversationId,
  bool activeRef = true,
  DateTime? at,
}) async {
  final relPath = '$owner/$id';
  final file = File('${fixture.dataDir.path}/media/$relPath');
  await file.parent.create(recursive: true);
  await file.writeAsBytes(bytes, flush: true);
  final created = (at ?? fixture.clock.now()).toUtc().toIso8601String();
  await fixture.database.execute(
    'INSERT INTO attachments (id, owner_account_id, conversation_id, kind, mime, '
    'size, sha256, rel_path, extraction_status, created_at) '
    'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
    [
      id,
      owner,
      conversationId,
      kind,
      mime,
      bytes.length,
      sha256Hex(bytes),
      relPath,
      'done',
      created,
    ],
  );
  await fixture.database.execute(
    'INSERT INTO content_refs (ref_id, source_kind, source_id, slot, '
    'attachment_id, scope_id, source_seq, revision, state, created_at, updated_at) '
    'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
    [
      'ref-$id',
      'message',
      'msg-$id',
      'attachment',
      id,
      conversationId ?? 'conv-$owner',
      1,
      1,
      activeRef ? 'active' : 'revoked',
      created,
      created,
    ],
  );
}

Future<void> seedVrm(
  BackupTestFixture fixture, {
  required String owner,
  required String assetId,
  required List<int> bytes,
  bool backupExcluded = false,
  bool draft = false,
}) async {
  final file = File('${fixture.dataDir.path}/vrm/$owner/$assetId.glb');
  await file.parent.create(recursive: true);
  await file.writeAsBytes(bytes, flush: true);
  final now = fixture.clock.now().toUtc().toIso8601String();
  await fixture.database.execute(
    'INSERT INTO vrm_assets (asset_id, owner_id, sha256, size_bytes, visibility, '
    'display_name, backup_excluded, created_at, updated_at) '
    'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
    [
      assetId,
      owner,
      draft ? '' : sha256Hex(bytes),
      draft ? 0 : bytes.length,
      'friends',
      assetId,
      backupExcluded ? 1 : 0,
      now,
      now,
    ],
  );
}

Future<void> seedAccount(
  BackupTestFixture fixture, {
  required String id,
  bool admin = false,
  bool disabled = false,
  String kind = 'human',
}) async {
  await fixture.database.execute(
    'INSERT INTO account (id, display_name, kind, is_admin, disabled, '
    'password_hash, failed_passwords, locked_until) '
    'VALUES (?, ?, ?, ?, ?, ?, 0, 0)',
    [
      id,
      'test-$id',
      kind,
      admin ? 1 : 0,
      disabled ? 1 : 0,
      kind == 'human' ? 'synthetic-seeded-password-hash' : null,
    ],
  );
}

Future<void> seedAiProfile(
  BackupTestFixture fixture, {
  required String profileId,
  required String aiAccountId,
}) async {
  await seedAccount(fixture, id: aiAccountId, kind: 'ai');
  await fixture.database.execute(
    'INSERT INTO ai_profile (id, account_id) VALUES (?, ?)',
    [profileId, aiAccountId],
  );
}

Future<void> seedDevice(
  BackupTestFixture fixture, {
  required String accountId,
  required String deviceId,
  String? refreshTokenHash,
}) async {
  await fixture.database.execute(
    'INSERT INTO device (id, account_id, device_name, access_hash, '
    'access_expires, last_used_at) VALUES (?, ?, ?, ?, ?, 0)',
    [deviceId, accountId, 'dev-$deviceId', sha256Hex(utf8.encode(deviceId)), 4102444800000],
  );
  await fixture.database.execute(
    'INSERT INTO refresh_token (device_id, token_hash, expires_at) '
    'VALUES (?, ?, ?)',
    [
      deviceId,
      refreshTokenHash ?? sha256Hex(utf8.encode('refresh-$deviceId')),
      4102444800000,
    ],
  );
}

Future<void> seedProactiveSlot(
  BackupTestFixture fixture, {
  required String slotId,
  required String ownerId,
  required String aiProfileId,
  String channel = 'rule_greeting',
  String localDay = '2026-12-04',
  int planSlot = 60,
  int? nominalAt,
  int? dueAt,
  int? validUntil,
  int planRevision = 0,
  String state = 'scheduled',
  int createdAt = 1796000000000,
}) async {
  final nominal = nominalAt ?? createdAt;
  await fixture.database.execute(
    'INSERT INTO proactive_slots (slot_id, owner_id, ai_profile_id, channel, '
    'plan_id, local_day, plan_slot, nominal_at, due_at, valid_until, '
    'plan_revision, state, created_at, updated_at) '
    'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
    [
      slotId,
      ownerId,
      aiProfileId,
      channel,
      'plan-$localDay',
      localDay,
      planSlot,
      nominal,
      dueAt ?? nominal + 600000,
      validUntil ?? nominal + 3600000,
      planRevision,
      state,
      createdAt,
      createdAt,
    ],
  );
}

Future<void> seedProactiveReceipt(
  BackupTestFixture fixture, {
  required String slotId,
  required String ownerId,
  required String aiProfileId,
  String channel = 'rule_greeting',
  String localDay = '2026-12-04',
  int planSlot = 60,
  String clientMsgId = 'proactive-client-1',
  String? messageId = 'msg-proactive-1',
  String state = 'sent',
  String? reason,
  int createdAt = 1796000000000,
}) async {
  await fixture.database.execute(
    'INSERT INTO proactive_receipts (slot_id, owner_id, ai_profile_id, channel, '
    'local_day, plan_slot, client_msg_id, message_id, state, reason, created_at) '
    'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
    [
      slotId,
      ownerId,
      aiProfileId,
      channel,
      localDay,
      planSlot,
      clientMsgId,
      messageId,
      state,
      reason,
      createdAt,
    ],
  );
}

Future<void> seedWritebackReceipt(
  BackupTestFixture fixture, {
  String operationKey = 'op-1',
  String ownerId = 'owner-1',
  String aiId = 'ai-1',
  String conversationId = 'conv-1',
  String part = 'answer',
  String turnKey = 'turn-1',
  String stableSourceId = 'src-1',
  String sessionId = 'session-1',
  String messageId = 'msg-wb-1',
  String? artifactId,
  int? artifactVersion,
}) async {
  await fixture.database.execute(
    'INSERT INTO agent_writeback_receipts (operation_key, owner_id, ai_id, '
    'conversation_id, part, turn_key, stable_source_id, session_id, '
    'session_generation, auth_generation, digest, message_id, message_seq, '
    'artifact_id, artifact_version, attachment_id, created_at) '
    'VALUES (?, ?, ?, ?, ?, ?, ?, ?, 1, 0, ?, ?, 1, ?, ?, NULL, ?)',
    [
      operationKey,
      ownerId,
      aiId,
      conversationId,
      part,
      turnKey,
      stableSourceId,
      sessionId,
      sha256Hex(utf8.encode(operationKey)),
      messageId,
      artifactId,
      artifactVersion,
      fixture.clock.now().toUtc().toIso8601String(),
    ],
  );
}

Future<void> seedDeparture(
  BackupTestFixture fixture, {
  required String accountId,
  required DateTime departedAt,
  DateTime? rotationDueAt,
  String? receiptId,
  String aiDisposition = 'delete',
  String objectCounts = '{"messages":1}',
  String retentionState = 'pendingRotation',
  String jobState = 'done',
}) async {
  final due = rotationDueAt ?? departedAt.add(const Duration(days: 30));
  final id = receiptId ?? 'receipt-$accountId';
  await fixture.database.execute(
    'INSERT INTO deletion_receipts (id, account_id, generated_at, object_counts, '
    'backup_rotation_due_at, ai_disposition, pending_cleanup_json, failed_json, '
    'retention_state) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
    [
      id,
      accountId,
      departedAt.toUtc().toIso8601String(),
      objectCounts,
      due.toUtc().toIso8601String(),
      aiDisposition,
      '{"sharedRetained":0}',
      '{}',
      retentionState,
    ],
  );
  await fixture.database.execute(
    'INSERT INTO departure_ledger (account_id, object_counts, moments_to_anonymize, '
    'departed_at, rotation_due_at, state, progress_json) '
    'VALUES (?, ?, 0, ?, ?, ?, ?)',
    [
      accountId,
      objectCounts,
      departedAt.toUtc().toIso8601String(),
      due.toUtc().toIso8601String(),
      jobState,
      '{}',
    ],
  );
  await fixture.database.execute(
    'INSERT INTO departure_jobs (account_id, ai_disposition, state, cleaned_json, '
    'pending_json, failed_json, retention_state, receipt_json, created_at, updated_at) '
    'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
    [
      accountId,
      aiDisposition,
      jobState,
      objectCounts,
      '{}',
      '{}',
      retentionState,
      '{}',
      departedAt.toUtc().toIso8601String(),
      departedAt.toUtc().toIso8601String(),
    ],
  );
}

// ---------------------------------------------------------------------------
// Test doubles
// ---------------------------------------------------------------------------

/// 测试标记密文（非安全加密）：`age-encryption.org/v1` 头 + magic + base64(tar)。
class MarkerTestCipher {
  static const String prefix = 'age-encryption.org/v1\ntest-marker\n';
  static const String magic = 'jingyu-e2-marker-cipher-v1';

  static Uint8List encrypt(List<int> plaintext) => Uint8List.fromList([
    ...utf8.encode('$prefix$magic\n'),
    ...utf8.encode(base64.encode(plaintext)),
  ]);

  static Uint8List decrypt(List<int> ciphertext) {
    final text = utf8.decode(ciphertext);
    if (!text.startsWith('$prefix$magic\n')) {
      throw const FormatException('marker cipher: bad header');
    }
    return base64.decode(text.substring('$prefix$magic\n'.length));
  }
}

/// 测试加密端口：默认标记密文；可注入真实失败类别。
class MarkerTestEncryptor implements BackupEncryptorPort {
  MarkerTestEncryptor({this.failWith});

  String? failWith;
  int calls = 0;
  final List<String> plaintextDigests = [];

  @override
  Future<BackupEncryptResult> encrypt({
    required File plaintextTar,
    required File ciphertextOutput,
  }) async {
    calls++;
    final reason = failWith;
    if (reason != null) throw BackupCryptoException(reason);
    final bytes = await plaintextTar.readAsBytes();
    plaintextDigests.add(sha256.convert(bytes).toString());
    final out = MarkerTestCipher.encrypt(bytes);
    await ciphertextOutput.parent.create(recursive: true);
    await ciphertextOutput.writeAsBytes(out, flush: true);
    return BackupEncryptResult(
      sha256: sha256.convert(out).toString(),
      bytes: out.length,
    );
  }
}

/// 假卷探针：按路径前缀映射卷 id。
class FakeVolumeProbe implements BackupVolumeProbe {
  FakeVolumeProbe(this.volumes);

  final Map<String, String> volumes;

  @override
  String volumeIdOf(String path) {
    final absolute = Directory(path).absolute.path;
    String? bestKey;
    for (final key in volumes.keys) {
      if (absolute.startsWith(key) &&
          (bestKey == null || key.length > bestKey.length)) {
        bestKey = key;
      }
    }
    return bestKey == null ? 'vol-unknown' : volumes[bestKey]!;
  }
}

/// 测试用隔离验证端口：真实解密（标记密文）→ 解 tar → 完整性/FK/媒体/证据。
///
/// 这是**测试替身**，用于在没有 E2 恢复服务时覆盖快照步骤 6 与轮转前置；
/// 生产由 `RestoreVerifyService`（e2-restore）实现 [BackupVerifyPort]。
class TestVerifyPort implements BackupVerifyPort {
  TestVerifyPort({
    this.evidenceDir,
    this.requireEvidence = false,
    this.forceOutcome,
    this.forceReason,
    this.evidenceHeadSeq,
  });

  /// 独立证据日志目录（`<evidenceDir>/evidence.sqlite`）。
  final String? evidenceDir;
  final bool requireEvidence;
  RestoreOutcome? forceOutcome;
  String? forceReason;

  /// 直接指定证据日志 head_seq（测试证据缺口/落后用）。
  int? evidenceHeadSeq;

  final List<BackupVerifyRequest> requests = [];

  @override
  Future<RestoreVerifyReport> verify(BackupVerifyRequest request) async {
    requests.add(request);
    final steps = <RestoreStepResult>[];
    final archive = File(request.archivePath);
    final snapshotId = request.snapshotId;
    final evidenceSeq = request.evidenceSeq;

    RestoreVerifyReport result(
      RestoreOutcome outcome,
      String? reason, {
      List<String> mediaMissing = const [],
      int? headSeq,
    }) => RestoreVerifyReport(
      archiveSha256: request.expectedSha256,
      snapshotId: snapshotId,
      evidenceSeq: evidenceSeq,
      evidenceHeadSeq: headSeq,
      outcome: outcome,
      steps: List.unmodifiable(steps),
      failureReason: reason,
      mediaMissing: mediaMissing,
    );

    final forced = forceOutcome;
    if (forced != null && forced != RestoreOutcome.verified) {
      steps.add(const RestoreStepResult(step: 'forced', ok: false));
      return result(forced, forceReason ?? 'forced_failure');
    }
    if (!await archive.exists()) {
      steps.add(const RestoreStepResult(step: 'digest', ok: false));
      return result(RestoreOutcome.failed, 'archive_missing');
    }
    final actualSha = await sha256FileHex(archive);
    if (actualSha != request.expectedSha256) {
      steps.add(const RestoreStepResult(step: 'digest', ok: false));
      return result(RestoreOutcome.failed, 'digest_mismatch');
    }
    steps.add(const RestoreStepResult(step: 'digest', ok: true));

    final Uint8List tarBytes;
    try {
      tarBytes = MarkerTestCipher.decrypt(await archive.readAsBytes());
    } catch (_) {
      steps.add(const RestoreStepResult(step: 'decrypt', ok: false));
      return result(RestoreOutcome.failed, 'decrypt_failed');
    }
    steps.add(const RestoreStepResult(step: 'decrypt', ok: true));

    final work = Directory(request.workDir);
    if (await work.exists()) {
      steps.add(const RestoreStepResult(step: 'workdir', ok: false));
      return result(RestoreOutcome.failed, 'workdir_not_isolated');
    }
    await work.create(recursive: true);
    final tarFile = File('${work.path}/archive.tar');
    await tarFile.writeAsBytes(tarBytes, flush: true);
    final extracted = Directory('${work.path}/extracted');
    try {
      await extractBackupTar(tarFile, extracted);
    } catch (_) {
      steps.add(const RestoreStepResult(step: 'extract', ok: false));
      return result(RestoreOutcome.failed, 'archive_invalid');
    }
    final manifestFile = File('${extracted.path}/$backupManifestMember');
    BackupManifest manifest;
    try {
      manifest = BackupManifest.fromJson(
        (jsonDecode(await manifestFile.readAsString()) as Map)
            .cast<String, Object?>(),
      );
    } catch (_) {
      steps.add(const RestoreStepResult(step: 'manifest', ok: false));
      return result(RestoreOutcome.failed, 'manifest_invalid');
    }
    steps.add(const RestoreStepResult(step: 'manifest', ok: true));

    final archiveProblems = await checkArchiveAgainstManifest(
      archive: tarFile,
      manifest: manifest,
    );
    if (archiveProblems.isNotEmpty) {
      steps.add(
        RestoreStepResult(
          step: 'archive',
          ok: false,
          detail: archiveProblems.join(','),
        ),
      );
      return result(RestoreOutcome.failed, 'archive_selfcheck_failed');
    }
    steps.add(const RestoreStepResult(step: 'archive', ok: true));

    final dbFile = File('${extracted.path}/$backupDatabaseMember');
    if (!await dbFile.exists()) {
      steps.add(const RestoreStepResult(step: 'integrity', ok: false));
      return result(RestoreOutcome.failed, 'database_missing');
    }
    final db = sqlite.sqlite3.open(
      dbFile.path,
      mode: sqlite.OpenMode.readOnly,
    );
    try {
      final integrity = db
          .select('PRAGMA integrity_check')
          .map((row) => row.values.first?.toString() ?? '')
          .join('\n');
      if (integrity != 'ok') {
        steps.add(const RestoreStepResult(step: 'integrity', ok: false));
        return result(RestoreOutcome.failed, 'integrity_failed');
      }
      steps.add(const RestoreStepResult(step: 'integrity', ok: true));

      final fkRows = db.select('PRAGMA foreign_key_check');
      if (fkRows.isNotEmpty) {
        steps.add(const RestoreStepResult(step: 'foreignKeys', ok: false));
        return result(RestoreOutcome.failed, 'foreign_key_failed');
      }
      steps.add(const RestoreStepResult(step: 'foreignKeys', ok: true));

      final attachmentCount =
          (db.select('SELECT COUNT(*) AS c FROM attachments').first['c'] as num)
              .toInt();
      final vrmCount =
          (db
                      .select(
                        "SELECT COUNT(*) AS c FROM vrm_assets WHERE sha256 <> '' AND size_bytes > 0",
                      )
                      .first['c']
                  as num)
              .toInt();
      final expectedAttachments = manifest.counts['attachments'] ?? 0;
      final expectedVrm = manifest.counts['vrmAssets'] ?? 0;
      if (attachmentCount != expectedAttachments ||
          vrmCount != expectedVrm) {
        steps.add(const RestoreStepResult(step: 'mediaCounts', ok: false));
        return result(RestoreOutcome.failed, 'media_count_mismatch');
      }
      final missing = <String>[];
      for (final entry in manifest.entries) {
        final blob = entry.kind == 'attachment'
            ? File('${extracted.path}/media/${entry.id}')
            : File('${extracted.path}/vrm/${entry.storagePath}');
        if (!await blob.exists()) {
          missing.add('${entry.kind}:${entry.id}');
          continue;
        }
        if (await blob.length() != entry.size ||
            await sha256FileHex(blob) != entry.sha256) {
          steps.add(const RestoreStepResult(step: 'mediaDigest', ok: false));
          return result(RestoreOutcome.failed, 'media_digest_mismatch');
        }
      }
      for (final gap in manifest.missing) {
        missing.add('${gap.kind}:${gap.id}');
      }
      steps.add(const RestoreStepResult(step: 'media', ok: true));

      int? headSeq = evidenceHeadSeq;
      if (headSeq == null && evidenceDir != null) {
        final evidenceDb = File('$evidenceDir/evidence.sqlite');
        if (await evidenceDb.exists()) {
          final raw = sqlite.sqlite3.open(
            evidenceDb.path,
            mode: sqlite.OpenMode.readOnly,
          );
          try {
            final rows = raw.select(
              'SELECT head_seq FROM evidence_meta WHERE id = 1',
            );
            if (rows.isNotEmpty) {
              headSeq = (rows.first['head_seq'] as num).toInt();
            }
          } finally {
            raw.close();
          }
        }
      }
      if (requireEvidence || headSeq != null) {
        if (headSeq == null || headSeq < evidenceSeq) {
          steps.add(
            RestoreStepResult(
              step: 'evidence',
              ok: false,
              detail: 'head=${headSeq ?? 'missing'} required=$evidenceSeq',
            ),
          );
          return result(
            RestoreOutcome.pendingVerification,
            'evidence_behind',
            headSeq: headSeq,
          );
        }
        steps.add(const RestoreStepResult(step: 'evidence', ok: true));
      }
      steps.add(const RestoreStepResult(step: 'replay', ok: true));
      steps.add(const RestoreStepResult(step: 'gate', ok: true));
      return result(
        RestoreOutcome.verified,
        null,
        mediaMissing: missing,
        headSeq: headSeq,
      );
    } finally {
      db.close();
    }
  }
}

/// 测试用证据同步端口：把 evidence_outbox 的当前最大 seq 写进检查点。
///
/// 模拟 e2-restore 的 `EvidenceSyncService`（真实实现写独立证据日志）；
/// 测试快照步骤 0 闸门与 `evidence_seq` 记录。
class TestEvidenceSync implements BackupEvidenceSyncPort {
  TestEvidenceSync(this.database);

  final Database database;
  int syncCalls = 0;
  bool fail = false;

  @override
  Future<BackupEvidenceSyncStatus> sync({
    Duration timeout = const Duration(seconds: 5),
  }) async {
    syncCalls++;
    if (fail) {
      return const BackupEvidenceSyncStatus(
        ok: false,
        syncedSeq: 0,
        maxSeq: 0,
        reason: 'sync_failed',
      );
    }
    final maxRows = await database.query(
      'SELECT COALESCE(MAX(seq), 0) AS m FROM evidence_outbox',
    );
    final maxSeq = (maxRows.single['m']! as num).toInt();
    await database.execute(
      'UPDATE evidence_checkpoint SET synced_seq = ?, updated_at = ? WHERE id = 1',
      [maxSeq, DateTime.now().millisecondsSinceEpoch],
    );
    return BackupEvidenceSyncStatus(
      ok: true,
      syncedSeq: maxSeq,
      maxSeq: maxSeq,
    );
  }
}

/// 恒返回 `pendingVerification` 的验证端口（证据缺口场景）。
class PendingVerifyPort implements BackupVerifyPort {
  int calls = 0;

  @override
  Future<RestoreVerifyReport> verify(BackupVerifyRequest request) async {
    calls++;
    return RestoreVerifyReport(
      archiveSha256: request.expectedSha256,
      snapshotId: request.snapshotId,
      evidenceSeq: request.evidenceSeq,
      outcome: RestoreOutcome.pendingVerification,
      steps: const [RestoreStepResult(step: 'evidence', ok: false)],
      failureReason: 'evidence_missing',
    );
  }
}
