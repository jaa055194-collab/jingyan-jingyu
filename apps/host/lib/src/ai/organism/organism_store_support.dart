/// O6 存储共用的只读/门控小工具（模块内文件，不对外暴露装配细节）。
library;

import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';

import '../../storage/database.dart';

/// 规范实例键（owner_id + ai_profile_id），`aiAccountId` 是账号键域的 1:1 映射。
typedef OrganismInstanceIdentity = ({
  String ownerId,
  String aiProfileId,
  String aiAccountId,
});

/// 只信 principal 提供的 owner；卡名/模板摘要/客户端 resident id 都不是身份。
/// 解析必须恰好一行（有效的 ai_profile、AI 账号、ai_operator、活跃人类主人），
/// 缺失或歧义一律返回 null，调用方按 notFound 处理（不暴露存在性）。
Future<OrganismInstanceIdentity?> canonicalInstanceInTx(
  Tx tx, {
  required String ownerId,
  String? aiProfileId,
  String? aiAccountId,
}) async {
  if (ownerId.trim().isEmpty) return null;
  final hasProfile = aiProfileId != null && aiProfileId.isNotEmpty;
  final hasAccount = aiAccountId != null && aiAccountId.isNotEmpty;
  if (!hasProfile && !hasAccount) return null;
  final where = hasProfile && hasAccount
      ? 'p.id = ? AND p.account_id = ?'
      : (hasProfile ? 'p.id = ?' : 'p.account_id = ?');
  final args = <Object?>[
    ownerId,
    if (hasProfile) aiProfileId,
    if (hasAccount) aiAccountId,
  ];
  final rows = await tx.query('''
SELECT p.id AS ai_profile_id, p.account_id AS ai_account_id
FROM ai_profile p
JOIN account a ON a.id=p.account_id AND a.kind='ai' AND a.disabled=0
JOIN ai_operator o ON o.ai_id=a.id AND o.operator_id=?
JOIN account h ON h.id=o.operator_id AND h.kind='human' AND h.disabled=0
WHERE $where
''', args);
  if (rows.length != 1) return null;
  final row = rows.single;
  return (
    ownerId: ownerId,
    aiProfileId: row['ai_profile_id']! as String,
    aiAccountId: row['ai_account_id']! as String,
  );
}

/// P0/P1 身份版本：`selfIterate` 是 P2 实时态，单独变化不推进 persona_rev。
Future<int> personaIdentityRevisionInTx(
  Tx tx, {
  required String ownerId,
  required String aiProfileId,
}) async {
  final rows = await tx.query(
    'SELECT COALESCE(MAX(version), 0) AS rev FROM persona_history '
    'WHERE owner_id = ? AND ai_profile_id = ? '
    "AND kind IN ('initialize','edit','revert','lock')",
    [ownerId, aiProfileId],
  );
  return (rows.single['rev']! as num).toInt();
}

/// 已提交来源水位（只含已提交账本序号，不是瞬时内存位置）。
Future<Map<String, Object?>> sourceCursorsInTx(
  Tx tx, {
  required String ownerId,
  required String aiProfileId,
}) async {
  final rows = await tx.query(
    'SELECT COALESCE(MAX(instance_seq), 0) AS seq FROM organism_events '
    'WHERE owner_id = ? AND ai_profile_id = ?',
    [ownerId, aiProfileId],
  );
  return <String, Object?>{
    'organism_events': (rows.single['seq']! as num).toInt(),
  };
}

String encodeSourceCursors(Map<String, Object?> cursors) {
  final sorted = <String, Object?>{
    for (final entry
        in cursors.entries.toList()..sort((a, b) => a.key.compareTo(b.key)))
      entry.key: entry.value,
  };
  return jsonEncode(sorted);
}

/// O6 写者门：升级已登记且 `writer_enabled=0`（未 cutover、校验失败或已回滚）
/// 时写路径一律关闭；读取不受影响（回退可读、撤权保留）。升级行尚未登记时
/// （新库首次启动、回填尚未登记）按"无回滚生效"放行初始化。
Future<bool> organismWritersEnabledInTx(Tx tx) async {
  final rows = await tx.query(
    'SELECT writer_enabled FROM storage_upgrades WHERE name = ?',
    [OrganismStorageUpgradeNames.instanceStateHeads],
  );
  if (rows.isEmpty) return true;
  return (rows.single['writer_enabled']! as int) == 1;
}

abstract final class OrganismStorageUpgradeNames {
  static const String instanceStateHeads = 'organism.instance_state_heads';
}

String organismNowIso(Clock clock) => clock.now().toUtc().toIso8601String();
