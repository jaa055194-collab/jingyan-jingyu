import '../storage/migrations.dart';

/// R3/M2：旧库缺号盘点表（只存序号与计数等元数据，不含任何正文）。
///
/// 1308 之前离开宿主产生的真实序号空洞没有 `message_seq_deletions` 记录；
/// 差集同步与账号导出因此 fail-closed。B1 的 1310 升级框架负责有界回填，
/// 本表记录每个会话的盘点结论（已证明 / 仍无法解释），供对账、运维与
/// `message_seq_deletions.legacy_gaps` 升级的验证证据使用。
const List<Migration> messageSeqGapMigrations = [
  Migration(1313, 'legacy message sequence gap inventory', '''
CREATE TABLE message_seq_gap_inventory (
  conversation_id TEXT PRIMARY KEY NOT NULL,
  head_seq INTEGER NOT NULL CHECK(head_seq >= 0),
  gap_count INTEGER NOT NULL CHECK(gap_count >= 0),
  marked_count INTEGER NOT NULL CHECK(marked_count >= 0),
  unexplained_count INTEGER NOT NULL CHECK(unexplained_count >= 0),
  backfilled_count INTEGER NOT NULL DEFAULT 0 CHECK(backfilled_count >= 0),
  evidence_tombstones INTEGER NOT NULL DEFAULT 0 CHECK(evidence_tombstones >= 0),
  evidence_owners INTEGER NOT NULL DEFAULT 0 CHECK(evidence_owners >= 0),
  status TEXT NOT NULL CHECK(status IN ('clean','proven','unresolved')),
  reason TEXT NOT NULL,
  sample_gap_seqs TEXT,
  sample_unexplained_seqs TEXT,
  updated_at TEXT NOT NULL
);
CREATE INDEX message_seq_gap_inventory_status
  ON message_seq_gap_inventory(status);
'''),
];
