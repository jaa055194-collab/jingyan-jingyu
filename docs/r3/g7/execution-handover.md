# R3/G7 PR2：执行权租约、原子交接与恢复屏障

- 基线：`main@d3615c9a`（G7 PR1 #499 合入后）；分支 `agent/r3-g7-pr2/handover-g7-6c7c24856549`。
- 批准口径：GPT大人 00:32（G7 两段拆分与 PR2 范围）+ 04:43（`main@d3615c9a`、迁移 1334、交接三条件与顺序）。
- 迁移：**1334**（`agent_execution_migrations.dart`，追加在 1333/E2 之后；开工时已复核 main 最大在途号为 1333，无占号冲突）。
- 本 PR 不新增/修改 UI 画面（无 Before/After 截图要求）。

## 宿主：迁移 1334

| 表 | 作用 |
|---|---|
| `agent_execution_leases` | 每个 `(owner_id, ai_id)` 唯一一行：`holder_kind`（device/remote_host/none）、`holder_id`、`generation`、`state`（active/frozen/handover_pending/read_only）、`updated_at_ms` |
| `agent_execution_operations` | 稳定 `operation_key` 主键的台账：`kind`、`state`（planned/claimed/executing/unknown/succeeded/failed/cancelled）、`holder_generation`、`side_effect`、`evidence_json`（只追加证据，不存正文/凭据） |
| `agent_execution_handover_events` | 交接事件（freeze/reconcile/switch/claim/release/revoke/evidence），按 `(owner, ai, seq)` 有序 |

全部增量、无回填。**租约是选择加入的**：迁移不建任何存量 `(owner, ai)` 的行；没有行时所有 fence 放行，行为与 PR2 之前一致。行一旦由 claim/handover 建立，断言严格。

## 宿主：`AgentExecutionLease` 服务

- **claim/renew**：CAS 在 `holder + generation + state='active'` 上；冻结/只读/换端后旧端一律拒绝；`claim` 建行只允许 generation=1，且只对空闲（holder none）或同 holder 幂等成功。
- **freeze**：旧端把自己的租约置 `frozen`，之后所有领取/续租/外部执行/写回拒绝；在途操作保留状态。
- **reconcile**：枚举 `planned/claimed/executing`：有 `agent_writeback_receipts` 权威回执 → `succeeded`；否则 `side_effect=1` → **`unknown`**、无副作用 → `cancelled`。**回执丢失不等于失败，租约到期/换机永远不证明旧操作未执行。**
- **switch**（单事务）：校验 `state='frozen'`、旧 holder、generation；要求没有 `side_effect=1` 的未决态操作（含 `unknown`）；同一事务内旧租约失效、generation+1、注册新 holder、写 `switch` 事件与证据镜像。任一不匹配 → 拒绝、零变更。
- **release**：旧端主动退出执行 → holder none、generation+1（旧端记录代次立即失效；DSH 关闭后的槽位暂停由 G5 `dsh_closed` 语义保持）。
- **revoke**：撤权/登出/恢复屏障 → `read_only`、holder none、generation+1。
- **操作台账**：`beginOperation`（外调**前**持久化 operationKey 与尝试，幂等）、`markExecuting`、`resolveOperation`（终态不可覆盖、证据只追加）、`recordLateReceipt`（旧端迟到回执 = 仅证据，**永不**恢复执行权/复活 claim；只有显式 `resolveOperation` 才能让 `unknown` 进入终态）。
- **断言**：`assertExecutable` / `assertWritebackAllowed` → `AgentExecutionLeaseDenied{execution_lease_frozen|stale|holder_mismatch|reconcile_required|holder_required}`。

## 宿主：fence 接线（领取 / 外部执行前 / 结果提交）

| 复验点 | 位置 | 租约行存在且冻结/陈旧/异主时 |
|---|---|---|
| 聊天领取 | `AgentBroker._admitRun`（与写 run 行同一事务） | 不写 run 行、不调用模型，返回未接管（fail closed） |
| 定时领取 | `AgentBroker._admitScheduledLocked`（同一事务，generation fence 之后） | `skipped`，`claimLost='execution_lease_stale'`，零写入 |
| 排队续跑 | `AgentBroker._startQueuedScheduled` | `_failQueued('execution_lease_stale')`，不启动模型 |
| 写回/外部投递前 | `OwnerDirectTurnsService.commitInTransaction`、`DocumentDeliveryService` 提交事务开头 | `conflict` + `execution_lease_stale`，不投递、不写回执、不扣费 |

组合根把同一 `AgentExecutionLease` 注入 broker 与两个写回服务；holder 默认 `builtin-dsh`（`remote_host` 端）。测试/旧 harness 不传租约时保持原行为。

## 宿主：控制路由（`agent_execution_routes.dart`）

均要求登录态重验 + owner 取 principal（与 agent-schedules 同规则；GET 强制 bodyless，body 严格校验）：

- `GET /api/v1/agent-execution/lease?aiId=` → `{lease, provisioned}`
- `GET /api/v1/agent-execution/operations?aiId=`
- `POST /api/v1/agent-execution/claim|renew|freeze|reconcile|switch|release|revoke`
- `POST /api/v1/agent-execution/operations/{operationKey}/late-receipt`（`{holderGeneration, evidence}`，evidence-only）

拒绝映射：冻结/陈旧/未 reconcile/代次冲突 → 409；异主 → 403；未登录 → 401；未知操作 → 404。

## E2 恢复屏障

- **独立证据**：租约立即生效/工作流中的代次推进与撤销在同事务写 `evidence_outbox(kind='agent_execution_lease', payload{owner_id, ai_id, generation, state})`（1333 表存在时；payload 不含 holder_id/凭据）。`EvidenceKind` 增加该 kind 与 payload 校验（`evidence_outbox.dart`）。
- **恢复重放**（`restore_replay.dart`）：新 kind 重放为租约推进 —— 旧快照里的租约行被推进到证据最新代次、holder 清空、`read_only` 落库；新端必须重新 claim，旧端的 `(holder, generation)` 在恢复库中无法续租/领取/提交。
- **恢复核对**（`restore_verify.dart`）：若恢复库存在 `agent_execution_leases`，逐 `(owner, ai)` 核对恢复代次 ≥ 独立证据最新代次、证据为 `read_only` 时恢复行必须仍为 `read_only`；否则报告 `execution_lease_not_aligned` / `execution_lease_not_readonly`（保持只读，不宣告通过）。

## 客户端

- `official_execution_lease.dart`：`OfficialExecutionLeaseSnapshot`（严格 JSON 解析）、`OfficialExecutionLeaseReader` 端口、`OfficialExecutionLeaseGate.evaluate(snapshot, holderId, recordedGeneration)`。规则：未配置（null）放行；非 active 拒绝；异主拒绝；代次不一致**双向**拒绝（更高 = 已交接，更低 = 从旧快照恢复）；未知/不可达不补造许可。
- `official_task_recovery.dart`：
  - `OfficialTaskCheckpoint.executionLeaseGeneration`（可选，随检查点 JSON 迁移往返；旧包省略仍合法）；
  - `OfficialHandoverGate.evaluatePermit` 新增 `serverExecutionLeaseGeneration` / `serverExecutionLeaseState`：两者都已知时任何不一致 → 拒绝 `executionLeaseStale`；`read_only` 一律拒绝；null 保持 PR2 前行为；
  - 迁移导入保留源记录的执行租约代次，恢复后 gate 用服务端当前代次核对（恢复旧快照后旧 claim 不能续跑）。
- Kotlin `AgentLocalSlots` 未改：本 PR 的宿主代次 fence 在 Dart 交接门层，真实 cross-device claim 的 Kotlin 侧接线列为未验证/后续。

## 验收对照（GPT大人 七组阻断 + 三条件）

| 要求 | 自动化证据 |
|---|---|
| 双端同时抢占只有一个成功 | `agent_execution_lease_test.dart`：`two ends racing one claim produce exactly one winner`（真实文件库、双连接） |
| 交接中断重启 / 无序请求 | `handover: freeze → reconcile → atomic switch; out-of-order refuses`；`switch refuses while an unresolved side-effecting operation remains`；`agent_execution_routes_test.dart` 顺序强制 |
| 旧端迟到结果 | `agent_execution_operations_test.dart`：迟到回执 evidence-only、`state` 不变、不重执行、旧端续租被拒 |
| 已执行但回执丢失 | `the new side reconciles by the original operationKey`：计数执行器 1 次；reconcile→unknown；按原键查证；不重发 |
| 租约到期不等于未执行 | `lease expiry never implies non-execution`：操作保持 `executing` → reconcile 后 `unknown`，switch 拒绝、执行器仍 1 次 |
| 重复导入 / 恢复屏障 | `restore_replay` 租约推进 + `restore_verify` 代次/只读核对（见验证记录）；旧快照恢复后 `read_only`/旧代次拒绝 |
| 撤权后恢复 | `revoke makes the lease read-only for everyone`；证据镜像；恢复重放 |
| 跨账号 / 跨 AI 隔离 | `cross-account and cross-AI isolation`（一个键上的交接不影响另一 owner/AI）；路由 owner 取 principal |
| operationKey 跨端稳定 | 台账主键即 `agent_writeback_receipts.operation_key` 语义；阻塞链路按原键查证 |
| 至少一次/至多一次（执行、扣费、写回） | 计数执行器替身 + 无回执不重发 + 迟到回执不触发写回；真实计费网关未接（单测替身） |

## 未验证与限制（如实标注）

1. **真机、真实换机、双设备在线时序**未验证：全部以真实 SQLite 文件库 + 双连接 + 固定时钟 + 测试替身验证；无 Android 真机/真实远程宿主实例。
2. **私有 DSH 构建**未验证：内置 DSH 的真实执行端口与手机端 Kotlin 槽位未接本租约代次；客户端 fence 在 Dart 交接门与服务端路由层。
3. **真实遥测/积压日志网络行为**沿用 PR1/G7 未验证声明。
4. **真实外部服务与计费**：执行器为计数替身；未接真实外部系统按 operationKey 查询/扣费回执。
5. **恢复屏障端到端**：重放/核对逻辑与证据校验有单测；完整 E2 备份→交接→恢复流程依赖 E2 备份夹具，真实 `age` 演练未在本 PR 重跑。
6. 租约为**选择加入**：只有被 claim/handover 建立过的 `(owner, ai)` 才受 fence 约束；未建行的存量主人行为与 PR2 之前一致。
7. 旧端在收到 `switch` 前已发起的在途操作，若其本地回执无法送达，则在新端表现为 `unknown` 并阻断自动续跑；操作员需通过证据/显式决定解决，不会自动重试。
