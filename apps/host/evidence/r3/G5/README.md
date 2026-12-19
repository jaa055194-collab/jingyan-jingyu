# R3/G5 宿主侧：定时任务的启用、改期与代次栅栏

范围：宿主 PR。Android 本机 DSH 持久槽位账本、WorkManager 补偿、N1 `taskRun`/审批通知、
续办双次确认 UI、DSH 关闭后的 pending/expired 状态由 client PR 负责；宿主没有 DSH 运行态，
不新增 DSH 唤醒或续办状态。宿主独立定时任务（M3）照常运行，T2 槽位语义未改动。

## 缺口（P1-05 的队列半边）

`agent_scheduler.dart` / `agent_schedules.dart` 的 admission 已在写 run 行的同一事务里
对照 live 行比较 `enabled` 与 `due_at`，但 durable queue 的恢复路径
`AgentBroker._startQueuedScheduled` 只检查 `enabled` / `consumed`：

* 排队中的 occurrence 被 owner 停用后再启用（re-arm 改期）时，`enabled` 回到 1、
  `consumed` 不匹配，旧时隙仍会启动新的模型调用。
* 一次性任务耗尽后，其 consumed 标记会被 re-arm 后的旧排队 run 当成合法例外。
* 冻结时钟下，停用再启用可能落在与扫描时相同的 `due_at`，仅靠 `enabled`/`due_at`
  无法区分 owner 意图是否变化。
* 旧 run 完成后的 `markFired` CAS 只比较 `due_at`/`enabled`；同瞬 re-arm 后旧代次
  可能把新代次的时隙推进到下一周期。

## 改动

### 1. 追加式迁移 1319

`agentScheduleGenerationMigration`（`apps/host/lib/src/agent/agent_migrations.dart`，
登记在 `migration_plan.dart` 的 `proactiveOccurrenceMigration` 之后，未插入
`agentMigrations` 以免顺序倒置）：

* `agent_schedules.generation INTEGER NOT NULL DEFAULT 1 CHECK(generation >= 1)`
* `agent_runs.schedule_generation INTEGER`
* 回填：已有 scheduled run 写入所属 schedule 的当前 generation，使升级前合法排队的
  occurrence 仍可启动；聊天 run 与 schedule 已不存在的 run 保持 NULL，继续 fail closed。

### 2. 代次规则（仅 owner 调度意图递增）

`AgentSchedule.generation` 与 `AgentScheduledRun.scheduleGeneration`（内部字段，**不进入
`toJson` / T3 白名单投影**）：

| 动作 | generation |
|---|---|
| `create` | 1 |
| `setEnabled` 真实切换（含 re-arm、停用） | +1；同值幂等 no-op |
| `reschedule` 且 `dueAt` 实际变化 | +1；同值 no-op（无审计） |
| `reschedule` / `setEnabled` 保持 `enabled` 原值 | 仅按上表变化 |
| `markFired` / `advanceOccurrence` 推进下一时隙 | 不变 |
| `setDelivery` 投递开关 | 不变 |
| 运行失败/策略拒绝/重启恢复 | 不变 |

### 3. admission 与队列恢复双重栅栏

* `_admitScheduledLocked`：同一事务读取 live 行的 `due_at`/`enabled`/`consumed`/`generation`。
  顺序保持既有语义：改期到其它时刻 → `schedule_rescheduled`；直接停用 →
  `schedule_disabled`；仍启用（或 re-arm 后同瞬）但代次不等于扫描代次 →
  `schedule_rescheduled`，不写 run 行、不调用模型、不推进时隙。
* 新建 scheduled run 写入 `schedule_generation = run.scheduleGeneration`。
* `_startQueuedScheduled`：在策略/工具校验前先比对 run 记录代次与 live schedule 代次；
  不等（或缺失）→ `_failQueued('schedule_rescheduled')`，沿用既有双表面：
  `agent_runs.status='failed'` + `run_failed` 事件 + `agent.run.failed` 审计 +
  `agent.schedule.failed` 审计，并把 `agent_schedules.last_status` 置为 `failed`
  （受 `last_run_id` 守卫）。直接停用仍走 `schedule_disabled`。
* 领取事务内再次读取 live schedule 行复验 `enabled`/`consumed`/`generation`，
  关闭读取与领取之间的 TOCTOU 窗口；丢失时同样走 `_failQueued`。
* `markFired` / `advanceOccurrence` 增加可选 `generation` 条件，scheduler 传入扫描代次；
  旧代次 run 的推进不会移动 re-arm 后新代次的时隙（CAS 返回 false，下一 tick 正常触发
  新代次）。

### 4. 显式改期入口

`POST /api/v1/agent-schedules/{scheduleId}/reschedule`，body 严格仅
`{"dueAt": "<ISO-8601>"}`（复用创建时的过去 1 天 / 未来 366 天窗口校验）；保持
`enabled` 不变、同值 no-op；成功返回既有 `{schedule: ...}` 投影；写一条 body-free 审计
`agent.schedule.rescheduled`（`{dueAt, generation}`）。`AgentScheduleStore.reschedule`
在事务内按 owner 作用域读取并校验。旧客户端不调用该路由不受影响。

### 5. 投影与通知契约

* `/api/v1/agent-schedules` 列表投影字段与 T3 追加字段**不变**；`lastSkipReason` 不新增枚举；
  改期/停用导致的排队失败以既有 `lastStatus=failed` 与审计行可见。客户端
  `AgentScheduleItem` 严格白名单解析无需改动。
* N1 待审批召回同一任务复用既有 `GET /api/v1/agent-runs`、
  `GET /api/v1/agent-runs/{runId}`、`approval_requested` 事件（含 `runId`/`approvalId`）与
  `POST /api/v1/agent-runs/{runId}/approvals/{approvalId}`（once/always/deny）；宿主不新增
  通知通道或 DSH 运行态字段。

## 验收映射（宿主可验证部分）

| G5 / P1-05 口径 | 宿主证据 |
|---|---|
| 同批停用/改期旧时隙不执行 | `agent_scheduled_claim_test.dart` 既有两例 + 新 `agent_schedule_generation_test.dart` 同瞬 disable/re-enable admission 代次例 |
| 排队中改期旧时隙不执行 | 新测试：`a queued occurrence re-armed while waiting fails closed, only the new slot runs`；`the explicit reschedule route fences a queued old occurrence without changing enabled` |
| once 耗尽后 re-arm 不重放旧时隙 | 新测试：`re-arming an exhausted one-off fences its still-queued old occurrence`；既有 `a queued one-off still runs when the slot frees` 保持通过（正常耗尽不被误杀） |
| 直接停用语义不回归 | 既有 `agent_scheduled_queue_test.dart` `schedule_disabled` 例；admission `agent_scheduled_claim_test.dart` 停用例 |
| 代次只由 owner 意图改变 | 新测试：`owner intent is the only generation source`（含 markFired/advance CAS、同值 no-op、delivery 不变） |
| 旧数据升级不丢合法排队 | 新测试：`1319 backfills queued scheduled runs to their live schedule generation` |
| 严格改期输入/owner 作用域/未认证 | 新路由测试 `R3/G5 reschedule is a strict owner-scoped dueAt-only route` |
| T2 槽位/时间/写回不回归 | 既有 `proactive_slots_test.dart`、`timezone_t3_test.dart`、`owner_model_proactive_test.dart`、`owner_rule_greeting_host_test.dart`、`official_agent_writeback_*` |
| 重启/强停恢复不回归 | 既有 `agent_recovery_test.dart`、`agent_scheduled_*`、`agent_queue_test.dart` |
| 迁移登记与装配顺序 | `default_assembly_order_test.dart`、`host_models_assembly_test.dart`、`b1_durable_task_test.dart`（schemaVersion 1319） |

以下 G5 验收项由 client PR 负责并在其证据中覆盖，宿主无对应运行态：锁屏/强停/重启/长离线/
切号下的 Android 本机 DSH 服务、关闭后通知点击、WorkManager 补偿、续办双次确认、
关闭后 DSH 依赖工作记 pending/expired、关闭不唤醒 DSH。

## 验证命令

在 `host/apps/host` 下：

```
dart test test/agent_schedule_generation_test.dart test/agent_schedule_routes_test.dart \
  test/agent_schedule_store_test.dart test/agent_scheduled_claim_test.dart \
  test/agent_scheduled_queue_test.dart test/agent_scheduled_run_test.dart \
  test/agent_scheduled_delivery_test.dart test/agent_scheduled_supervisor_test.dart \
  test/agent_recovery_test.dart test/agent_queue_test.dart test/agent_queue_migration_test.dart \
  test/agent_broker_test.dart test/proactive_slots_test.dart test/timezone_t3_test.dart \
  test/owner_model_proactive_test.dart test/owner_rule_greeting_host_test.dart \
  test/official_agent_writeback_broker_test.dart test/official_agent_writeback_http_test.dart \
  test/official_agent_writeback_attachment_test.dart test/default_assembly_order_test.dart \
  test/host_models_assembly_test.dart test/b1_durable_task_test.dart \
  --timeout 180s -j 4 -r compact
dart analyze lib/src/agent test/agent_schedule_generation_test.dart test/agent_schedule_routes_test.dart
```

结果见 PR 描述/提交说明。

## 验证结果（2026-12-19）

* 上述 22 个测试文件合并跑：**199 项全部通过**（`-j 4 -r compact`，约 7 分钟；包含既有
  T2/T3/写回/恢复/队列/装配回归，无失败、无跳过）。
* 精简重跑（恢复无关格式化 diff 后）：`agent_schedule_generation_test`、
  `agent_schedule_routes_test`、`agent_schedule_store_test`、`agent_scheduled_run_test`
  共 **30 项通过**。
* `dart analyze`（改动生产文件 + 测试文件）：**No issues found**。
* 新增/更新用例数：新 `agent_schedule_generation_test.dart` 8 例；路由测试新增 1 例；
  `agent_schedule_store_test`/`agent_scheduled_run_test` 仅补 1319 迁移入口。
* 证据日志在工作区外 `research/g5-regression.log`、`research/g5-run6.log`、
  `research/g5-analyze3.log`（不入库）。

## 已知边界

* 宿主不新增 T2 的 15 分钟补发窗到 `agent_schedules`：本 PR 保持既有「错过的时隙跳过、
  重启后只触发一次」语义，避免改变既有产品行为；T2 槽位自身语义未改。
* occurrence 幂等键仍是 `(scheduleId, dueAt)`。若 owner 在旧 occurrence 已被领取后把
  新代次 re-arm 到**同一毫秒**，新时隙会按既有唯一键判为 duplicate 并推进，不会重复执行
  也不会产生第二次模型调用；正常改期/停用再启用（时间前移）不受影响。
* 运行中的 run 不因改期/停用被取消（与既有停用语义一致）；本 PR 只保证旧时隙不会**新**执行。
