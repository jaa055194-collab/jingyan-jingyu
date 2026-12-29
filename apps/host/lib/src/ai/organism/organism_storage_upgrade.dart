/// O6 实例头回填与升级生命周期（复用 B1 `StorageUpgrader`）。
///
/// 源表取 `ai_profile`（单列主键 `id`，满足 `StorageUpgrader` 的严格分页契约）；
/// 每批在 B1 的同一事务里完成"幂等建头 + 游标/计数推进"，崩溃重启后从已提交游标
/// 继续。`apply` 幂等（已存在的 head 绝不重置），因此：
/// * 空库：0 行也走完整 register→run→verify→cutover，`verify` 证据全过；
/// * 旧库：只为当前能唯一解析到有效 owner/AI/operator 的实例建初始头；
/// * 中断续跑：批次原子提交，游标就是最后提交的主键；
/// * 回填期间新增档案 / 归属变化：先按游标续跑，随后 `verify` 全量比对"有效实例
///   集合 vs 有效头集合"；若不满足（例如新档案主键排在游标之前被跳过），进入
///   有界修复（重置游标做一次全量幂等 ensure），再 `verify`，只有通过才
///   `cutover`（`cutover` 内还会再校验一次）。归属歧义/旧归属残留头不计入有效头，
///   若无法清零则校验失败、不 cutover（fail closed）。
/// * 重复 `cutover` 是 B1 原生 no-op（不重写、不重复写事件）。
/// * `rollback` 只回退 B1 读版本与写者开关，所有 head、回执、偏好（含撤权后的
///   disabled 行）和游标原样保留（回退可读、撤权不丢）。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';

import '../../storage/database.dart';
import '../../storage/storage_upgrader.dart';
import '../context/organism_instance_ports.dart';
import 'organism_instance_service.dart';
import 'organism_state_head_store.dart';
import 'organism_store_support.dart';

final class OrganismUpgradeReport {
  const OrganismUpgradeReport({
    required this.state,
    required this.verified,
    required this.cutover,
    required this.reason,
    required this.repairPasses,
  });

  final UpgradeState? state;
  final bool verified;
  final bool cutover;
  final String? reason;
  final int repairPasses;

  Map<String, Object?> toJson() => <String, Object?>{
    'status': state?.status.name,
    'readVersion': state?.readVersion,
    'writeVersion': state?.writeVersion,
    'writerEnabled': state?.writerEnabled,
    'cursor': state?.cursor,
    'processed': state?.processed,
    'batchCount': state?.batchCount,
    'verified': verified,
    'cutover': cutover,
    'reason': reason,
    'repairPasses': repairPasses,
  };
}

/// 对外接口（`HostServices` 按此类型登记）。
abstract interface class OrganismStorageUpgradeService {
  static const String upgradeName =
      OrganismStorageUpgradeNames.instanceStateHeads;
  static const int fromVersion = 1;
  static const int toVersion = 2;

  UpgradeDefinition get definition;
  Future<UpgradeState> register();
  Future<UpgradeState> run({int? maxBatches});
  Future<UpgradeState> verify();
  Future<UpgradeState> cutover();
  Future<UpgradeState?> state();
  Future<UpgradeState?> rollback();
  Future<OrganismUpgradeReport> runAndCutover({
    int? maxBatches,
    int maxRepairPasses = 2,
  });
}

final class SqliteOrganismStorageUpgradeService
    implements OrganismStorageUpgradeService {
  SqliteOrganismStorageUpgradeService({
    required Database database,
    required Clock clock,
    required OrganismAuthorizationPort authorization,
    this.batchSize = 64,
    StorageUpgrader? upgrader,
  }) : _database = database,
       _clock = clock,
       _authorization = authorization,
       _upgrader = upgrader ?? StorageUpgrader(database, clock: clock) {
    if (batchSize < 1 || batchSize > 1000) {
      throw ArgumentError.value(batchSize, 'batchSize', 'Must be 1..1000');
    }
  }

  final Database _database;
  final Clock _clock;
  final OrganismAuthorizationPort _authorization;
  final StorageUpgrader _upgrader;
  final int batchSize;

  @override
  UpgradeDefinition get definition => UpgradeDefinition(
    name: OrganismStorageUpgradeService.upgradeName,
    sourceTable: 'ai_profile',
    keyColumn: 'id',
    fromVersion: OrganismStorageUpgradeService.fromVersion,
    toVersion: OrganismStorageUpgradeService.toVersion,
    batchSize: batchSize,
    apply: _applyBatch,
    verify: _verify,
  );

  @override
  Future<UpgradeState> register() => _upgrader.register(definition);
  @override
  Future<UpgradeState> run({int? maxBatches}) =>
      _upgrader.run(definition, maxBatches: maxBatches);
  @override
  Future<UpgradeState> verify() => _upgrader.verify(definition);

  @override
  Future<UpgradeState> cutover() => _upgrader.cutover(definition);

  @override
  Future<UpgradeState?> state() async {
    try {
      return await _upgrader.state(OrganismStorageUpgradeService.upgradeName);
    } on UpgradeException {
      return null;
    }
  }

  /// 只对已生效 cutover 回滚；重复调用幂等，保留全部业务行与撤权记录。
  @override
  Future<UpgradeState?> rollback() async {
    final current = await state();
    if (current == null) return null;
    if (current.status != UpgradeStatus.verified ||
        current.readVersion != current.writeVersion ||
        !current.writerEnabled) {
      return current;
    }
    return _upgrader.rollback(OrganismStorageUpgradeService.upgradeName);
  }

  @override
  Future<OrganismUpgradeReport> runAndCutover({
    int? maxBatches,
    int maxRepairPasses = 2,
  }) async {
    await register();
    // B1 的 run 对 rolledBack 直接抛 UpgradeException，这里先做状态短路。
    final pre = await state();
    if (pre != null && pre.status == UpgradeStatus.rolledBack) {
      return OrganismUpgradeReport(
        state: pre,
        verified: false,
        cutover: false,
        reason: 'rolled_back',
        repairPasses: 0,
      );
    }
    var current = await run(maxBatches: maxBatches);
    if (current.status == UpgradeStatus.rolledBack) {
      return OrganismUpgradeReport(
        state: current,
        verified: false,
        cutover: false,
        reason: 'rolled_back',
        repairPasses: 0,
      );
    }
    var repairs = 0;
    var verified = await verify();
    while (verified.status != UpgradeStatus.verified &&
        repairs < maxRepairPasses) {
      if (verified.status == UpgradeStatus.rolledBack) {
        return OrganismUpgradeReport(
          state: verified,
          verified: false,
          cutover: false,
          reason: 'rolled_back',
          repairPasses: repairs,
        );
      }
      final repaired = await _resetForRepair();
      if (!repaired) break;
      repairs++;
      current = await run();
      if (current.status == UpgradeStatus.rolledBack) {
        return OrganismUpgradeReport(
          state: current,
          verified: false,
          cutover: false,
          reason: 'rolled_back',
          repairPasses: repairs,
        );
      }
      verified = await verify();
    }
    if (verified.status != UpgradeStatus.verified) {
      final latest = await state();
      return OrganismUpgradeReport(
        state: latest,
        verified: false,
        cutover: false,
        reason: latest?.lastErrorCode ?? 'verification_failed',
        repairPasses: repairs,
      );
    }
    final cutoverState = await cutover();
    return OrganismUpgradeReport(
      state: cutoverState,
      verified: cutoverState.status == UpgradeStatus.verified,
      cutover:
          cutoverState.status == UpgradeStatus.verified &&
          cutoverState.readVersion == cutoverState.writeVersion &&
          cutoverState.writerEnabled,
      reason: null,
      repairPasses: repairs,
    );
  }

  /// 仅对**尚未 cutover 且非 rolled_back** 的升级重置游标重扫，防止运维对已
  /// 切换或已回滚的库误重置。
  Future<bool> _resetForRepair() async {
    return _database.transaction((tx) async {
      final rows = await tx.query(
        'SELECT revision, status, read_version, writer_enabled '
        'FROM storage_upgrades WHERE name = ?',
        [OrganismStorageUpgradeService.upgradeName],
      );
      if (rows.isEmpty) return false;
      final row = rows.single;
      final status = row['status']! as String;
      if (status == 'rolled_back') return false;
      if (row['read_version'] == OrganismStorageUpgradeService.toVersion &&
          row['writer_enabled'] == 1) {
        return false;
      }
      final updated = await tx.execute(
        'UPDATE storage_upgrades SET cursor = NULL, status = ?, processed = 0, '
        'batch_count = 0, revision = revision + 1, updated_at = ? '
        'WHERE name = ? AND revision = ?',
        [
          'pending',
          organismNowIso(_clock),
          OrganismStorageUpgradeService.upgradeName,
          row['revision'],
        ],
      );
      return updated == 1;
    });
  }

  /// 在 `ai_profile` 行上解析唯一有效归属；0 行或 >1 行（多 operator 歧义）都
  /// 返回 null（跳过，不为歧义归属建状态）。
  static Future<String?> _uniqueOwnerForProfile(Tx tx, String profileId) async {
    final rows = await tx.query(
      '''
SELECT o.operator_id AS owner_id
FROM ai_profile p
JOIN account a ON a.id=p.account_id AND a.kind='ai' AND a.disabled=0
JOIN ai_operator o ON o.ai_id=a.id
JOIN account h ON h.id=o.operator_id AND h.kind='human' AND h.disabled=0
WHERE p.id = ?
''',
      [profileId],
    );
    if (rows.length != 1) return null;
    return rows.single['owner_id']! as String;
  }

  Future<void> _applyBatch(Tx tx, List<Map<String, Object?>> rows) async {
    final nowIso = organismNowIso(_clock);
    for (final row in rows) {
      final profileId = row['id']! as String;
      final owner = await _uniqueOwnerForProfile(tx, profileId);
      if (owner == null) continue;
      final existing = await readOrganismHeadInTx(
        tx,
        ownerId: owner,
        aiProfileId: profileId,
      );
      if (existing != null) continue;
      final auth = await _authorization.readInTx(
        tx,
        ownerId: owner,
        aiProfileId: profileId,
      );
      final personaRev = await personaIdentityRevisionInTx(
        tx,
        ownerId: owner,
        aiProfileId: profileId,
      );
      final cursors = await sourceCursorsInTx(
        tx,
        ownerId: owner,
        aiProfileId: profileId,
      );
      final requestId = 'backfill';
      final receiptId =
          'init-backfill-${owner.length}_$owner:'
          '${profileId.length}_$profileId';
      await insertOrganismHeadIfAbsentInTx(
        tx,
        ownerId: owner,
        aiProfileId: profileId,
        authEpoch: auth.authEpoch,
        personaRev: personaRev,
        sourceCursors: cursors,
        initReceiptId: receiptId,
        nowIso: nowIso,
      );
      await insertOrganismInitReceiptInTx(
        tx,
        ownerId: owner,
        aiProfileId: profileId,
        requestId: requestId,
        receiptId: receiptId,
        authEpoch: auth.authEpoch,
        personaRev: personaRev,
        created: true,
        asOf: nowIso,
        nowIso: nowIso,
      );
    }
  }

  Future<BackfillEvidence> _verify(Tx tx, UpgradeState state) async {
    final expected = await tx.query('''
SELECT p.id AS ai_profile_id, o.operator_id AS owner_id
FROM ai_profile p
JOIN account a ON a.id=p.account_id AND a.kind='ai' AND a.disabled=0
JOIN ai_operator o ON o.ai_id=a.id
JOIN account h ON h.id=o.operator_id AND h.kind='human' AND h.disabled=0
ORDER BY p.id, o.operator_id
''');
    // 每个 profile 只允许一个有效 owner；歧义归属不计入期望实例。
    final ownersByProfile = <String, Set<String>>{};
    for (final row in expected) {
      ownersByProfile
          .putIfAbsent(row['ai_profile_id']! as String, () => <String>{})
          .add(row['owner_id']! as String);
    }
    final expectedKeys = <String>{
      for (final entry in ownersByProfile.entries)
        if (entry.value.length == 1) '${entry.value.single}|${entry.key}',
    };

    final heads = await tx.query(
      'SELECT owner_id, ai_profile_id, init_receipt_id, view_rev, auth_epoch, '
      'persona_rev, revision FROM ai_state_heads ORDER BY owner_id, ai_profile_id',
    );
    var effective = 0;
    var orphans = 0;
    var referencesOk = true;
    final headKeys = <String>{};
    for (final head in heads) {
      final key = '${head['owner_id']}|${head['ai_profile_id']}';
      headKeys.add(key);
      if (!expectedKeys.contains(key)) {
        orphans++;
        continue;
      }
      effective++;
      final receipt = await tx.query(
        'SELECT 1 FROM ai_instance_init_receipts '
        'WHERE owner_id = ? AND ai_profile_id = ? AND receipt_id = ?',
        [head['owner_id'], head['ai_profile_id'], head['init_receipt_id']],
      );
      if (receipt.isEmpty) referencesOk = false;
    }
    // 同一实例出现重复键不可能（PK），但仍显式校验行数与集合大小一致。
    if (headKeys.length != heads.length) referencesOk = false;

    final integrity = await tx.query('PRAGMA integrity_check');
    if (integrity.length != 1 ||
        integrity.single.values.first?.toString() != 'ok') {
      referencesOk = false;
    }

    final plan = await tx.query(
      'EXPLAIN QUERY PLAN SELECT * FROM ai_state_heads '
      'WHERE owner_id = ? AND ai_profile_id = ?',
      ['owner', 'profile'],
    );
    final sample = heads.length <= 32 ? heads : heads.sublist(0, 32);
    final digest = sha256
        .convert(
          utf8.encode(
            jsonEncode(<Object?>[
              'o6-head-verify',
              for (final row in sample)
                <Object?>[
                  row['owner_id'],
                  row['ai_profile_id'],
                  row['view_rev'],
                  row['auth_epoch'],
                  row['persona_rev'],
                  row['revision'],
                ],
            ]),
          ),
        )
        .toString();

    return BackfillEvidence(
      effectiveRows: effective,
      observedRows: expectedKeys.length,
      orphanCount: orphans,
      referencesOk: referencesOk,
      queryPlan: [for (final row in plan) row.values.join('|')],
      sampleDigest: digest,
    );
  }
}
