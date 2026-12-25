/// R3/G7 PR2 appended migration (1334): execution leases, the stable
/// operation-key ledger and the handover event log.
///
/// 编号：E1 PR2 占用 1332、E2 占用 1333，本迁移按批准口径使用 1334
/// （append-only，不重排）。全部为增量变更：新表 + 新索引，不触碰既有
/// 用户内容，不做数据回填。
///
/// `agent_execution_operations.operation_key` 与
/// `agent_writeback_receipts.operation_key`（G4b）语义一致：跨设备、跨租约
/// 代次稳定的业务键，双方用它指向同一次操作。
///
/// 租约行是**选择加入**的：迁移只建结构，不给存量 (owner, ai) 回填行。
/// 没有行的主人维持现状；一旦通过 claim/handover 建行，所有领取、续租、
/// 外部执行与写回都要复验 `(holder, generation)`。
///
/// 由 Lead 在 `migration_plan.dart` 注册（本文件只导出列表，不改共享装配）。
library;

import '../storage/migrations.dart';

const Migration agentExecutionMigration = Migration(
  1334,
  'agent execution leases and handover ledger',
  '''
CREATE TABLE agent_execution_leases (
  owner_id TEXT NOT NULL,
  ai_id TEXT NOT NULL,
  holder_kind TEXT NOT NULL CHECK(holder_kind IN ('device','remote_host','none')),
  holder_id TEXT,
  generation INTEGER NOT NULL CHECK(generation >= 1),
  state TEXT NOT NULL CHECK(state IN ('active','frozen','handover_pending','read_only')),
  updated_at_ms INTEGER NOT NULL,
  PRIMARY KEY(owner_id, ai_id)
);

CREATE TABLE agent_execution_operations (
  operation_key TEXT PRIMARY KEY,
  owner_id TEXT NOT NULL,
  ai_id TEXT NOT NULL,
  kind TEXT NOT NULL,
  state TEXT NOT NULL CHECK(state IN
    ('planned','claimed','executing','unknown','succeeded','failed','cancelled')),
  holder_generation INTEGER NOT NULL CHECK(holder_generation >= 1),
  side_effect INTEGER NOT NULL DEFAULT 0 CHECK(side_effect IN (0,1)),
  evidence_json TEXT NOT NULL DEFAULT '[]',
  first_claimed_at_ms INTEGER NOT NULL,
  updated_at_ms INTEGER NOT NULL
);
CREATE INDEX idx_agent_execution_operations_owner
 ON agent_execution_operations(owner_id, ai_id, state);

CREATE TABLE agent_execution_handover_events (
  seq INTEGER PRIMARY KEY AUTOINCREMENT,
  owner_id TEXT NOT NULL,
  ai_id TEXT NOT NULL,
  from_generation INTEGER NOT NULL CHECK(from_generation >= 0),
  to_generation INTEGER NOT NULL CHECK(to_generation >= 1),
  step TEXT NOT NULL CHECK(step IN
    ('freeze','reconcile','stage','switch','claim','release','revoke','evidence')),
  detail_json TEXT NOT NULL DEFAULT '{}',
  at_ms INTEGER NOT NULL
);
CREATE INDEX idx_agent_execution_handover_owner
 ON agent_execution_handover_events(owner_id, ai_id, seq);
''',
);
