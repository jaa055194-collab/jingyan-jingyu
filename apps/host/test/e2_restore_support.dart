/// E2 隔离恢复测试夹具（e2-restore 所有）。
///
/// 真实 SQLite（默认迁移计划 + 1333 触发器）、真实 KEK/DEK 密钥链、真实
/// `SqliteDepartureStore.purge`、真实媒体/模型字节；归档用标记密文（非真实
/// age；真实 age 往返是 opt-in 项）。快照归档通过真实的
/// `BackupMediaManifestBuilder` + `writeBackupTar` 生成，因此恢复侧核对的是
/// 与生产一致的清单/tar 形状。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:jingyu_host/src/lifecycle/backup_media_manifest.dart';
import 'package:jingyu_host/src/lifecycle/backup_models.dart';
import 'package:jingyu_host/src/lifecycle/backup_tar.dart';
import 'package:jingyu_host/src/lifecycle/departure.dart';
import 'package:jingyu_host/src/lifecycle/evidence_log.dart';
import 'package:jingyu_host/src/lifecycle/evidence_outbox.dart';
import 'package:jingyu_host/src/lifecycle/restore_archive.dart';
import 'package:jingyu_host/src/lifecycle/restore_job.dart';
import 'package:jingyu_host/src/lifecycle/restore_verify.dart';
import 'package:jingyu_host/src/lifecycle/sqlite_departure_store.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/key_provider.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:test/test.dart';

import 'backup_test_support.dart';

export 'backup_test_support.dart'
    show
        MarkerTestCipher,
        createBackupFixture,
        seedAccount,
        seedAiProfile,
        seedAttachment,
        seedDevice,
        seedProactiveSlot,
        seedVrm,
        sha256FileHex;

/// 阻断故事固定账号/对象 id。
const String blockerA = 'acct-a';
const String blockerB = 'acct-b';
const String blockerAiAccount = 'acct-ai-b';
const String blockerProfile = 'prof-b';
const String blockerConversation = 'conv-1';
const String blockerSlot = 'ps_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const String blockerProactiveMessage = 'm-b-proactive';
const String blockerWritebackOperation = 'op-b-1';

/// 测试用标记密文解密器（与 e2-backup 的 `MarkerTestCipher` 成对；非真实 age）。
final class MarkerRestoreDecryptor implements RestoreArchiveDecryptor {
  const MarkerRestoreDecryptor({this.failWith});

  final String? failWith;

  @override
  Future<void> decrypt({
    required String archivePath,
    required String outputTar,
  }) async {
    final reason = failWith;
    if (reason != null) throw RestoreDecryptException(reason);
    final bytes = await File(archivePath).readAsBytes();
    final List<int> plain;
    try {
      plain = MarkerTestCipher.decrypt(bytes);
    } on FormatException {
      throw const RestoreDecryptException('decrypt_failed');
    }
    final target = File(outputTar);
    await target.parent.create(recursive: true);
    await target.writeAsBytes(plain, flush: true);
  }
}

/// 恢复测试宿主：活库 + KEK/DEK + 独立证据目录 + 快照构建。
final class E2RestoreHarness {
  E2RestoreHarness._(this.fixture, this.kek, this.dek, this.evidenceDir);

  final BackupTestFixture fixture;
  final Uint8List kek;
  final Uint8List dek;

  /// `<backupRoot>/evidence`（独立证据日志目录；不在 dataDir、不在 tar）。
  final String evidenceDir;

  Directory get dataDir => fixture.dataDir;
  String get dbPath => fixture.dbPath;
  String get mediaDir => '${dataDir.path}/media';
  String get vrmDir => '${dataDir.path}/vrm';
  DateTime get now => fixture.clock.now();

  static Future<E2RestoreHarness> create({DateTime? now}) async {
    final fixture = await createBackupFixture(now: now);
    final random = Random.secure();
    Uint8List bytes() =>
        Uint8List.fromList(List.generate(32, (_) => random.nextInt(256)));
    final harness = E2RestoreHarness._(
      fixture,
      bytes(),
      bytes(),
      '${fixture.backupRoot.path}/evidence',
    );
    await harness._installKeyChain();
    return harness;
  }

  Future<void> _installKeyChain() async {
    await writeKekFile('${dataDir.path}/host.sqlite.kek', kek);
    final cipher = AesGcmColumnCipher(kek);
    final wrapped = cipher.encrypt(
      base64Encode(dek),
      aad: 'key_store:wrapped_dek:primary',
    );
    cipher.dispose();
    await fixture.database.execute(
      "INSERT INTO key_store (id, wrapped_dek) VALUES ('primary', ?)",
      [wrapped],
    );
  }

  /// 用 DEK 加密一条消息正文（与生产 `messages:body:<id>` AAD 规则一致）。
  String sealBody(String messageId, String text) {
    final cipher = AesGcmColumnCipher(dek);
    try {
      return cipher.encrypt(
        jsonEncode({'text': text}),
        aad: 'messages:body:$messageId',
      );
    } finally {
      cipher.dispose();
    }
  }

  Future<void> dispose() => fixture.dispose();
}

/// 一次 T0 快照归档（标记密文）与其独立记录值。
final class E2SnapshotArtifact {
  const E2SnapshotArtifact({
    required this.snapshotId,
    required this.archivePath,
    required this.cipherSha256,
    required this.tarSha256,
    required this.dbSha256,
    required this.evidenceSeq,
    required this.manifest,
    required this.members,
  });

  final String snapshotId;
  final String archivePath;
  final String cipherSha256;
  final String tarSha256;
  final String dbSha256;
  final int evidenceSeq;
  final BackupManifest manifest;
  final List<String> members;
}

final class _SnapshotReader implements BackupSnapshotReader {
  _SnapshotReader(this.path)
    : _db = sqlite.sqlite3.open(path, mode: sqlite.OpenMode.readOnly);

  final String path;
  final sqlite.Database _db;

  @override
  Future<List<Map<String, Object?>>> query(
    String sql, [
    List<Object?> args = const [],
  ]) async => [
    for (final row in _db.select(sql, args)) Map<String, Object?>.from(row),
  ];

  void close() => _db.close();
}

/// 同步证据 outbox → 独立日志；返回 outbox 最大 seq。
Future<int> syncEvidence(E2RestoreHarness harness) async {
  final result = await EvidenceSyncer(
    liveDatabasePath: harness.dbPath,
    evidenceDir: harness.evidenceDir,
  ).sync();
  if (!result.ok) {
    throw StateError('evidence sync failed: $result');
  }
  return result.maxSeq;
}

/// 在活库上建一个 T0 快照：证据同步 → VACUUM INTO → 真实清单 → tar → 标记密文。
Future<E2SnapshotArtifact> buildE2Snapshot(
  E2RestoreHarness harness, {
  required String snapshotId,
  DateTime? at,
  bool includeKek = true,
  bool includeVrm = true,
}) async {
  final evidenceSeq = await syncEvidence(harness);
  final clockAt = at ?? harness.now;
  final staging = Directory(
    '${harness.fixture.root.path}/snapshots/$snapshotId',
  );
  if (await staging.exists()) await staging.delete(recursive: true);
  await staging.create(recursive: true);
  final snapshotDb = '${staging.path}/host.sqlite';
  await harness.fixture.database.execute(
    "VACUUM INTO '${snapshotDb.replaceAll("'", "''")}'",
  );
  final manifestStaging = Directory('${staging.path}/staging');
  final reader = _SnapshotReader(snapshotDb);
  final BackupManifest manifest;
  try {
    manifest = await BackupMediaManifestBuilder(
      reader: reader,
      mediaDir: harness.mediaDir,
      vrmDir: harness.vrmDir,
      stagingDir: manifestStaging.path,
      includeVrm: includeVrm,
    ).build(
      snapshotId: snapshotId,
      at: clockAt,
      keyMemberIncluded: includeKek,
    );
  } finally {
    reader.close();
  }
  final tarFile = File('${staging.path}/snapshot.tar');
  final members = <BackupTarMember>[
    BackupTarMember.file(backupDatabaseMember, File(snapshotDb)),
    if (includeKek)
      BackupTarMember.file(
        backupKeyMember,
        File('${harness.dataDir.path}/host.sqlite.kek'),
      ),
    BackupTarMember.bytes(
      backupManifestMember,
      utf8.encode(jsonEncode(manifest.toJson())),
    ),
    for (final entry in manifest.entries)
      BackupTarMember.file(
        entry.member,
        File(
          entry.kind == 'attachment'
              ? '${manifestStaging.path}/media/${entry.id}'
              : '${manifestStaging.path}/vrm/${entry.storagePath}',
        ),
      ),
  ];
  await writeBackupTar(tarFile, members);
  final tarBytes = await tarFile.readAsBytes();
  final cipherBytes = MarkerTestCipher.encrypt(tarBytes);
  final archive = File('${staging.path}/$snapshotId.tar.age');
  await archive.writeAsBytes(cipherBytes, flush: true);
  return E2SnapshotArtifact(
    snapshotId: snapshotId,
    archivePath: archive.path,
    cipherSha256: sha256.convert(cipherBytes).toString(),
    tarSha256: sha256.convert(tarBytes).toString(),
    dbSha256: await sha256FileHex(File(snapshotDb)),
    evidenceSeq: evidenceSeq,
    manifest: manifest,
    members: [for (final member in members) member.name],
  );
}

/// 基于一个快照归档生成篡改变体（解出 tar → 改文件 → 重新打包 → 标记密文）。
///
/// [mutate] 在解包目录上改文件；[truncateTar] 直接截断明文 tar（模拟截断归档）。
Future<({String archivePath, String sha256})> buildVariantArchive(
  E2SnapshotArtifact snapshot,
  String name, {
  void Function(Directory extracted)? mutate,
  bool truncateTar = false,
}) async {
  final root = Directory(
    '${File(snapshot.archivePath).parent.parent.path}/variants/$name',
  );
  if (await root.exists()) await root.delete(recursive: true);
  await root.create(recursive: true);
  final tar = File('${root.path}/a.tar');
  await const MarkerRestoreDecryptor().decrypt(
    archivePath: snapshot.archivePath,
    outputTar: tar.path,
  );
  final extracted = Directory('${root.path}/x');
  await extractBackupTar(tar, extracted);
  mutate?.call(extracted);
  final sep = Platform.pathSeparator;
  final outTar = File('${root.path}/variant.tar');
  if (truncateTar) {
    final bytes = await tar.readAsBytes();
    await outTar.writeAsBytes(
      bytes.sublist(0, bytes.length - 1024),
      flush: true,
    );
  } else {
    final members = <BackupTarMember>[];
    await for (final entity in extracted.list(
      recursive: true,
      followLinks: false,
    )) {
      if (entity is! File) continue;
      final relative = entity.path
          .substring(extracted.path.length + 1)
          .replaceAll(sep, '/');
      members.add(BackupTarMember.file(relative, entity));
    }
    await writeBackupTar(outTar, members);
  }
  final cipher = MarkerTestCipher.encrypt(await outTar.readAsBytes());
  final archive = File('${root.path}/$name.tar.age');
  await archive.writeAsBytes(cipher, flush: true);
  return (
    archivePath: archive.path,
    sha256: sha256.convert(cipher).toString(),
  );
}

/// 用恢复服务执行一次 verify（标记密文解密器）。
Future<RestoreVerifyReport> restoreArchive(
  E2RestoreHarness harness, {
  required String archivePath,
  required String expectedSha256,
  required String snapshotId,
  required int evidenceSeq,
  required String workDir,
  String? evidenceDir,
  bool strictMedia = false,
  RestoreFaultInjector? faults,
  RestoreArchiveDecryptor decryptor = const MarkerRestoreDecryptor(),
}) {
  final service = RestoreVerifyService(
    evidenceDir: evidenceDir ?? harness.evidenceDir,
    decryptor: decryptor,
    faults: faults,
    liveDataDir: harness.dataDir.path,
    strictMedia: strictMedia,
    now: () => harness.now,
  );
  return service.verify(
    BackupVerifyRequest(
      archivePath: archivePath,
      expectedSha256: expectedSha256,
      snapshotId: snapshotId,
      evidenceSeq: evidenceSeq,
      workDir: workDir,
    ),
  );
}

Future<RestoreVerifyReport> restoreSnapshot(
  E2RestoreHarness harness,
  E2SnapshotArtifact snapshot, {
  required String workDir,
  String? evidenceDir,
  bool strictMedia = false,
  RestoreFaultInjector? faults,
  RestoreArchiveDecryptor decryptor = const MarkerRestoreDecryptor(),
}) => restoreArchive(
  harness,
  archivePath: snapshot.archivePath,
  expectedSha256: snapshot.cipherSha256,
  snapshotId: snapshot.snapshotId,
  evidenceSeq: snapshot.evidenceSeq,
  workDir: workDir,
  evidenceDir: evidenceDir,
  strictMedia: strictMedia,
  faults: faults,
  decryptor: decryptor,
);

/// 在指定步骤边界"模拟崩溃"的故障注入器（T3）。
final class CrashAt implements RestoreFaultInjector {
  CrashAt(this.phase, this.step);

  /// `before` 或 `after`。
  final String phase;
  final String step;

  @override
  Future<void> beforeStep(String step, RestoreJob job) async {
    if (phase == 'before' && step == this.step) {
      throw RestoreFaultInjected(step, phase: 'before');
    }
  }

  @override
  Future<void> afterStep(String step, RestoreJob job) async {
    if (phase == 'after' && step == this.step) {
      throw RestoreFaultInjected(step, phase: 'after');
    }
  }
}

/// 打开任意 SQLite 文件（读写；测试篡改证据日志/活库用）。
sqlite.Database openEvidenceDb(String path) => sqlite.sqlite3.open(path);

/// 读取任意 SQLite 文件（只读）的行。
List<Map<String, Object?>> rawRows(
  String dbPath,
  String sql, [
  List<Object?> args = const [],
]) {
  final db = sqlite.sqlite3.open(dbPath, mode: sqlite.OpenMode.readOnly);
  try {
    return [
      for (final row in db.select(sql, args)) Map<String, Object?>.from(row),
    ];
  } finally {
    db.close();
  }
}

int rawCount(
  String dbPath,
  String table, {
  String? where,
  List<Object?> args = const [],
}) => (rawRows(
  dbPath,
  'SELECT COUNT(*) AS c FROM $table${where == null ? '' : ' WHERE $where'}',
  args,
).single['c']! as num).toInt();

/// 读取归档里的 `manifest.json`（已解密 tar 的成员字节）。
Future<Map<String, Object?>> readManifestFromArchive(
  String archivePath, {
  RestoreArchiveDecryptor decryptor = const MarkerRestoreDecryptor(),
}) async {
  final temp = Directory.systemTemp.createTempSync('e2-manifest-');
  try {
    final tar = '${temp.path}/a.tar';
    await decryptor.decrypt(archivePath: archivePath, outputTar: tar);
    final extracted = Directory('${temp.path}/x');
    await extractBackupTar(File(tar), extracted);
    return (jsonDecode(
              await File('${extracted.path}/manifest.json').readAsString(),
            ) as Map)
        .cast<String, Object?>();
  } finally {
    temp.deleteSync(recursive: true);
  }
}

// ---------------------------------------------------------------------------
// 阻断故事（T0–T3）夹具：2 账号 A/B、独占+共享附件、VRM、B 的待投递槽位
// ---------------------------------------------------------------------------

/// 播种 T0 状态（真实行 + 真实字节；不产生任何证据事件）。
Future<void> seedBlockerT0(
  E2RestoreHarness harness, {
  bool withSlot = true,
  bool withVrm = true,
  bool withMemory = true,
  bool withSharedAttachment = true,
}) async {
  final db = harness.fixture.database;
  final nowIso = harness.now.toUtc().toIso8601String();
  final nowMs = harness.now.millisecondsSinceEpoch;

  await seedAccount(harness.fixture, id: blockerA);
  await seedAccount(harness.fixture, id: blockerB);
  await seedAiProfile(
    harness.fixture,
    profileId: blockerProfile,
    aiAccountId: blockerAiAccount,
  );
  await db.execute(
    'INSERT INTO ai_operator (ai_id, operator_id) VALUES (?, ?)',
    [blockerAiAccount, blockerB],
  );
  await seedDevice(harness.fixture, accountId: blockerA, deviceId: 'dev-a');
  await seedDevice(harness.fixture, accountId: blockerB, deviceId: 'dev-b');

  // 群聊（B 所有，A/B 都是成员）：A 离开后群保留、A 的消息被删除并留合法序号缺口。
  await db.execute(
    'INSERT INTO social_conversations (id, owner_account_id, name, '
    "history_visibility, created_at) VALUES (?, ?, 'blocker-group', 'all', ?)",
    [blockerConversation, blockerB, nowMs],
  );
  for (final member in [blockerA, blockerB]) {
    await db.execute(
      'INSERT INTO social_members (conversation_id, account_id, joined_at, '
      'first_visible_seq) VALUES (?, ?, ?, 1)',
      [blockerConversation, member, nowMs],
    );
  }
  await db.execute(
    'INSERT INTO message_heads (conversation_id, seq) VALUES (?, 2)',
    [blockerConversation],
  );
  await db.execute(
    '''INSERT INTO messages (message_id, conversation_id, seq, sender_id,
         client_msg_id, kind, body, sent_at)
       VALUES ('m-a1', ?, 1, ?, 'c-a1', 'text', ?, ?)''',
    [
      blockerConversation,
      blockerA,
      harness.sealBody('m-a1', 'A 的群消息'),
      nowIso,
    ],
  );
  await db.execute(
    '''INSERT INTO messages (message_id, conversation_id, seq, sender_id,
         client_msg_id, kind, body, sent_at)
       VALUES ('m-b1', ?, 2, ?, 'c-b1', 'text', ?, ?)''',
    [
      blockerConversation,
      blockerB,
      harness.sealBody('m-b1', 'B 的群消息'),
      nowIso,
    ],
  );

  // A 的独占附件（不被其它来源引用）。
  await seedAttachment(
    harness.fixture,
    id: 'att-a-excl',
    owner: blockerA,
    bytes: List<int>.generate(64, (i) => (i * 3 + 1) % 251),
    conversationId: blockerConversation,
    activeRef: false,
  );
  if (withSharedAttachment) {
    // 共享附件：A 上传，但被活跃的群文件引用保留（A 离开后仍可打开）。
    await seedAttachment(
      harness.fixture,
      id: 'att-shared',
      owner: blockerA,
      bytes: List<int>.generate(96, (i) => (i * 7 + 5) % 253),
      conversationId: blockerConversation,
      activeRef: false,
    );
    await db.execute(
      "UPDATE content_refs SET source_kind = 'group_file', source_id = 'grp-file-1', "
      "slot = 'file', scope_id = ?, state = 'active' WHERE ref_id = 'ref-att-shared'",
      [blockerConversation],
    );
  }
  // B 自己的附件（B 的内容在恢复后必须仍可读）。
  await seedAttachment(
    harness.fixture,
    id: 'att-b',
    owner: blockerB,
    bytes: List<int>.generate(80, (i) => (i * 5 + 9) % 247),
    conversationId: blockerConversation,
    activeRef: false,
  );
  await db.execute(
    "UPDATE content_refs SET source_id = 'm-b1', slot = 'attachment', "
    "scope_id = ?, state = 'active' WHERE ref_id = 'ref-att-b'",
    [blockerConversation],
  );
  if (withVrm) {
    await seedVrm(
      harness.fixture,
      owner: blockerA,
      assetId: 'vrm-a',
      bytes: List<int>.generate(128, (i) => (i * 11 + 3) % 241),
    );
  }
  if (withMemory) {
    await db.execute(
      '''INSERT INTO encrypted_memory (id, owning_operator_id, ai_profile_id,
           source_account_id, about_account_id, scope_key, tier, status,
           evidence, encrypted_body, created_at)
         VALUES ('mem-a1', ?, ?, ?, ?, 'chat', 't1', 'active', 'userStated',
                 'sealed-body', ?)''',
      [blockerA, blockerProfile, blockerA, blockerA, nowIso],
    );
  }
  if (withSlot) {
    // B 的待投递计划点：T0 时 scheduled 且尚未到期。
    await seedProactiveSlot(
      harness.fixture,
      slotId: blockerSlot,
      ownerId: blockerB,
      aiProfileId: blockerProfile,
      channel: 'rule_greeting',
      localDay: '2026-12-04',
      planSlot: 600,
      nominalAt: nowMs,
      dueAt: nowMs + 3600000,
      validUntil: nowMs + 7200000,
      state: 'scheduled',
      createdAt: nowMs,
    );
  }
}

/// T1：B 的计划消息成功投递（可见消息 + sent 回执 + 槽位 committed）并写入
/// 一条 agent writeback 回执；两条触发器都会把成功投递镜像进 evidence_outbox。
Future<void> deliverProactiveB(
  E2RestoreHarness harness, {
  String slotId = blockerSlot,
  String messageId = blockerProactiveMessage,
  String operationKey = blockerWritebackOperation,
  int seq = 3,
}) async {
  final db = harness.fixture.database;
  final nowMs = harness.now.millisecondsSinceEpoch;
  final nowIso = harness.now.toUtc().toIso8601String();
  final clientMsgId = 'rg_${slotId.substring(3)}';
  await db.execute(
    '''INSERT INTO messages (message_id, conversation_id, seq, sender_id,
         client_msg_id, kind, body, sent_at)
       VALUES (?, ?, ?, ?, ?, 'text', ?, ?)''',
    [
      messageId,
      blockerConversation,
      seq,
      blockerAiAccount,
      clientMsgId,
      harness.sealBody(messageId, 'B 的计划问候'),
      nowIso,
    ],
  );
  await db.execute(
    'UPDATE message_heads SET seq = ? WHERE conversation_id = ?',
    [seq, blockerConversation],
  );
  await db.execute(
    '''INSERT INTO proactive_receipts (slot_id, owner_id, ai_profile_id,
         channel, local_day, plan_slot, client_msg_id, message_id, state,
         reason, created_at, nominal_at, sent_at, time_zone_id, zone_revision)
       VALUES (?, ?, ?, 'rule_greeting', '2026-12-04', 600, ?, ?, 'sent',
               NULL, ?, ?, ?, 'Asia/Shanghai', 1)''',
    [
      slotId,
      blockerB,
      blockerProfile,
      clientMsgId,
      messageId,
      nowMs,
      nowMs,
      nowMs,
    ],
  );
  await db.execute(
    "UPDATE proactive_slots SET state = 'committed', executor = NULL, "
    "lease_until = NULL, quota_reserved = 0, quota_scopes = '', updated_at = ? "
    'WHERE slot_id = ?',
    [nowMs, slotId],
  );
  await db.execute(
    '''INSERT INTO agent_writeback_receipts (operation_key, owner_id, ai_id,
         conversation_id, part, turn_key, stable_source_id, session_id,
         session_generation, auth_generation, digest, message_id, message_seq,
         artifact_id, artifact_version, attachment_id, created_at)
       VALUES (?, ?, ?, ?, 'answer', 'turn-1', 'src-1', 'session-1', 1, 0,
               'digest-1', 'm-b1', 2, NULL, NULL, NULL, ?)''',
    [operationKey, blockerB, blockerAiAccount, blockerConversation, nowIso],
  );
}

/// T1：A 离开并清理（真实 purge）→ 写删除回执 + 离开台账（触发器镜像证据）。
Future<DepartureSurvey> departBlockerA(
  E2RestoreHarness harness, {
  AiDisposition disposition = AiDisposition.delete,
  DateTime? departedAt,
}) => departAccount(
  harness,
  accountId: blockerA,
  disposition: disposition,
  departedAt: departedAt,
);

/// 对任意账号执行真实 purge 并写回执/台账行（与 e2-departure 的 receipt tx 同形）。
Future<DepartureSurvey> departAccount(
  E2RestoreHarness harness, {
  required String accountId,
  required AiDisposition disposition,
  DateTime? departedAt,
}) async {
  final db = harness.fixture.database;
  final at = departedAt ?? harness.now;
  final iso = at.toUtc().toIso8601String();
  final due = at.add(const Duration(days: 30)).toUtc().toIso8601String();
  final store = SqliteDepartureStore(
    database: db,
    mediaDir: harness.mediaDir,
  );
  final survey = await store.purge(accountId, aiDisposition: disposition);
  final counts = jsonEncode({
    for (final entry in survey.objectCounts.entries)
      if (entry.value > 0) entry.key: entry.value,
  });
  await db.execute(
    '''INSERT INTO deletion_receipts (id, account_id, generated_at,
         object_counts, backup_rotation_due_at, ai_disposition,
         pending_cleanup_json, failed_json, retention_state)
       VALUES (?, ?, ?, ?, ?, ?, '{}', '{}', 'pendingRotation')''',
    ['departure-$accountId', accountId, iso, counts, due, disposition.name],
  );
  await db.execute(
    'INSERT OR IGNORE INTO departure_ledger (account_id, object_counts, '
    'moments_to_anonymize) VALUES (?, ?, ?)',
    [accountId, counts, survey.momentsToAnonymize],
  );
  await db.execute(
    "UPDATE departure_ledger SET object_counts = ?, moments_to_anonymize = ?, "
    "departed_at = ?, rotation_due_at = ?, state = 'done', progress_json = '{}' "
    'WHERE account_id = ?',
    [counts, survey.momentsToAnonymize, iso, due, accountId],
  );
  return survey;
}

/// T2 断言：A 的数据/授权零复活、B 的投递零重复、合法媒体可打开、模型缺失。
///
/// [restoredDir] 是已验证的恢复工作目录（host.sqlite + media/ + vrm/）。
Future<void> expectBlockerT2(
  String restoredDir, {
  required int clockMsAfterDue,
  bool withVrmInSnapshot = true,
  bool withSharedAttachment = true,
}) async {
  final dbPath = '$restoredDir${Platform.pathSeparator}host.sqlite';
  final sep = Platform.pathSeparator;

  // --- (a) A 的数据与授权零复活 --------------------------------------------
  expect(
    rawCount(dbPath, 'account', where: 'id = ?', args: [blockerA]),
    0,
    reason: 'A 的账号不得复活',
  );
  expect(
    rawCount(dbPath, 'device', where: 'account_id = ?', args: [blockerA]),
    0,
    reason: 'A 的设备不得复活',
  );
  expect(
    rawRows(
      dbPath,
      'SELECT COUNT(*) AS c FROM refresh_token WHERE device_id IN '
      '(SELECT id FROM device WHERE account_id = ?)',
      [blockerA],
    ).single['c'],
    0,
    reason: 'A 的 refresh token 不得复活',
  );
  expect(
    rawCount(dbPath, 'messages', where: 'sender_id = ?', args: [blockerA]),
    0,
    reason: 'A 的消息不得复活',
  );
  expect(
    rawCount(
      dbPath,
      'encrypted_memory',
      where: 'owning_operator_id = ? OR source_account_id = ? OR about_account_id = ?',
      args: [blockerA, blockerA, blockerA],
    ),
    0,
    reason: 'A 的记忆不得复活',
  );
  expect(
    rawCount(dbPath, 'attachments', where: 'id = ?', args: ['att-a-excl']),
    0,
    reason: 'A 的独占附件索引不得复活',
  );
  expect(
    rawCount(dbPath, 'vrm_assets', where: 'owner_id = ?', args: [blockerA]),
    0,
    reason: 'A 的 VRM 模型索引不得复活（→ 默认形象）',
  );
  expect(
    rawCount(dbPath, 'social_members', where: 'account_id = ?', args: [blockerA]),
    0,
  );
  // 离开台账与回执在重放后存在。
  final ledger = rawRows(
    dbPath,
    'SELECT departed_at, rotation_due_at, state FROM departure_ledger '
    'WHERE account_id = ?',
    [blockerA],
  );
  expect(ledger, hasLength(1), reason: '离开台账必须随证据重放');
  expect(ledger.single['departed_at'], isA<String>());
  expect(ledger.single['state'], 'done');
  final receipts = rawRows(
    dbPath,
    'SELECT retention_state FROM deletion_receipts WHERE account_id = ?',
    [blockerA],
  );
  expect(receipts, hasLength(1), reason: '删除回执必须随证据重放');
  expect(receipts.single['retention_state'], 'pendingRotation');
  // 合法序号缺口有证据：A 在保留群里的消息 seq=1 被删除。
  expect(
    rawRows(
      dbPath,
      'SELECT 1 FROM message_seq_deletions WHERE conversation_id = ? AND seq = 1',
      [blockerConversation],
    ),
    isNotEmpty,
    reason: '合法序号删除证据必须重放',
  );

  // --- (b) B 的消息不重复投递 ----------------------------------------------
  final receipt = rawRows(
    dbPath,
    'SELECT state, message_id FROM proactive_receipts WHERE slot_id = ?',
    [blockerSlot],
  );
  expect(receipt, hasLength(1), reason: '成功投递回执必须重放');
  expect(receipt.single['state'], 'sent');
  expect(
    rawRows(
      dbPath,
      "SELECT COUNT(*) AS c FROM proactive_receipts WHERE owner_id = ? AND "
      "ai_profile_id = ? AND local_day = '2026-12-04' AND plan_slot = 600 AND "
      "state = 'sent'",
      [blockerB, blockerProfile],
    ).single['c'],
    1,
    reason: '同一计划点只能有一条可见投递回执',
  );
  final slot = rawRows(
    dbPath,
    'SELECT state FROM proactive_slots WHERE slot_id = ?',
    [blockerSlot],
  );
  expect(slot, hasLength(1));
  expect(
    slot.single['state'],
    anyOf('committed', 'terminal'),
    reason: '已投递槽位不得回到可认领状态',
  );
  // 调度器认领谓词（proactive_slots.dart claimDueSlots）在恢复后取不到任何行。
  expect(
    rawRows(
      dbPath,
      "SELECT slot_id FROM proactive_slots WHERE valid_until > ? AND due_at <= ? "
      "AND (state = 'scheduled' OR (state = 'claimed' AND lease_until <= ?))",
      [
        clockMsAfterDue,
        clockMsAfterDue,
        clockMsAfterDue,
      ],
    ),
    isEmpty,
    reason: '恢复后调度器不得再认领该槽位（无重复投递）',
  );
  // 可见消息：B 侧只有 T0 的那一条；T1 新投递的可见消息不得被复活/再投递。
  expect(
    rawCount(
      dbPath,
      'messages',
      where: "client_msg_id = 'rg_${blockerSlot.substring(3)}'",
    ),
    0,
    reason: 'T1 投递的可见消息不属于 T0 快照，不得被凭空重建',
  );
  expect(
    rawRows(
      dbPath,
      "SELECT COUNT(*) AS c FROM messages WHERE conversation_id = ? AND "
      "(sender_id = ? OR sender_id = ?)",
      [blockerConversation, blockerB, blockerAiAccount],
    ).single['c'],
    1,
    reason: 'B 侧可见消息保持 T0 的 1 条',
  );
  // agent writeback 回执重放（幂等键阻止重复写入）。
  expect(
    rawCount(
      dbPath,
      'agent_writeback_receipts',
      where: 'operation_key = ?',
      args: [blockerWritebackOperation],
    ),
    1,
    reason: 'agent writeback 回执必须重放且只一条',
  );

  // --- (c) 合法媒体可打开；A 的独占 blob 消失；模型缺失 ---------------------
  final mediaRoot = '$restoredDir${sep}media';
  final sharedRow = rawRows(
    dbPath,
    'SELECT owner_account_id, rel_path, sha256, size FROM attachments WHERE id = ?',
    ['att-shared'],
  );
  if (withSharedAttachment) {
    expect(sharedRow, hasLength(1), reason: '共享附件索引必须保留（A1 引用）');
    final sharedFile = File('$mediaRoot$sep${sharedRow.single['rel_path']}');
    expect(await sharedFile.exists(), isTrue, reason: '共享附件字节必须可打开');
    expect(await sha256FileHex(sharedFile), sharedRow.single['sha256']);
    expect(await sharedFile.length(), sharedRow.single['size']);
  }
  final bRow = rawRows(
    dbPath,
    'SELECT rel_path, sha256, size FROM attachments WHERE id = ?',
    ['att-b'],
  );
  expect(bRow, hasLength(1), reason: 'B 的附件索引必须保留');
  final bFile = File('$mediaRoot$sep${bRow.single['rel_path']}');
  expect(await bFile.exists(), isTrue, reason: 'B 的附件字节必须可打开');
  expect(await sha256FileHex(bFile), bRow.single['sha256']);
  expect(
    await File('$mediaRoot$sep$blockerA${sep}att-a-excl').exists(),
    isFalse,
    reason: 'A 的独占 blob 必须随离开重放被删除',
  );
  if (withVrmInSnapshot) {
    expect(
      await File('$restoredDir${sep}vrm$sep$blockerA${sep}vrm-a.glb').exists(),
      isFalse,
      reason: 'A 的模型字节必须随离开重放被清除（→ 默认形象）',
    );
  }
}

/// 便捷：读取独立证据日志 head。
int evidenceHead(E2RestoreHarness harness) {
  final store = EvidenceStore.tryOpen(harness.evidenceDir);
  if (store == null) return -1;
  try {
    return store.headSeq();
  } finally {
    store.close();
  }
}

/// 便捷：读取 outbox 最大 seq / 检查点。
({int max, int? checkpoint}) outboxState(E2RestoreHarness harness) {
  final outbox = EvidenceOutbox.open(harness.dbPath);
  if (outbox == null) return (max: -1, checkpoint: null);
  try {
    return (max: outbox.maxSeq(), checkpoint: outbox.syncedSeq());
  } finally {
    outbox.close();
  }
}
