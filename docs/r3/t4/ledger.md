# R3/T4 宿主账本与对账核心（PR1 host ledger core）

状态：实现完成（待 Lead 复核提交）。基线 `main@94b61f00`；本文件对应迁移 1320 与
`apps/host/test/usage_accounting_test.dart`、`usage_attempts_routes_test.dart`。
最终准入口径按 Lead 2026-12-19/20 转达的 GPT大人最新意见执行；与冻结契约 v2 的差异见 §5。

## 1. 数据模型（迁移 1320，追加在 `composition/migration_plan.dart` 末尾）

`apps/host/lib/src/models/usage_accounting_migrations.dart`：

- `usage_attempts`：`attempt_pk` 自增主键；唯一 `(owner_id,ai_id,request_id)`；业务任务
  `task_id/root_task_id/step_id/attempt_no` 与实际尝试分离；`request_digest/digest_version`
  识别同 ID 异内容；`capability/budget_layer/origin/executor/backend` 为原请求属性；
  `provider_ref/model_ref/provider_request_ref/policy_rev`；`started_at_utc` 首次准入 UTC 时刻
  固定 `budget_day/zone_id/offset_minutes/zone_revision`；`dispatch_state`
  (`none/claimed/handedOff/finished`) 与 `state` (`reserved/settled/noCharge/pendingReview`)
  分离；`reason` 为封闭码；`revision` 乐观并发版本。索引覆盖
  `(owner,ai,day,capability,started,attempt_pk)`、`(owner,ai,state,started,attempt_pk)`、
  `(owner,ai,root_task,step,attempt_no)`。
- `usage_items`：`(attempt_pk,item_key)` 主键；`metric/unit/actual(可空=未知)/source/
  confidence/currency(ISO 三字母)/tariff_version/conversion_version/rounding_rule/status`。
- `usage_allocations`：`(attempt_pk,bucket_id)` 主键；`bucket_kind`
  (`dailyTokens/layerTokens/capabilityTokens/capabilityUnit/parentTask`)、`scope`、`period`
  （预算日）、`initial_bound/remaining_hold/charged`（规范十进制字符串，NULL=未知）、
  `proof_kind/proof_version`、`state` (`held/settled/released/exceeded`)。
  `bucket_id` 编码维度：`dailyTokens|<day>`、`capabilityTokens|<capability>|<day>`、
  `layerTokens|<layer>|<day>`、`capabilityUnit|<capability>|<metric>|<unit>|<itemKey>|<day>`。
- `usage_receipts`：`(attempt_pk,evidence_source,event_id,revision)` 主键；`payload_digest`、
  `kind` (`settle/noCharge/partial/conflict/reconcile`)、`received_at`、`reason`、`actor`、
  `prior_revision`。

全部子表 `attempt_pk REFERENCES usage_attempts ON DELETE CASCADE`。迁移 503/504 与
`usage_ledger/usage_budget/agent_model_usage` 结构不变；`usage_budget` 仍只读使用。

## 2. 统一写入服务

`apps/host/lib/src/models/usage_accounting.dart`（`UsageAccounting.forOwner`）+
`apps/host/lib/src/storage/usage_accounting_store.dart`（只做参数化 SQL）+ 中立端口
`storage/usage_recorder.dart`。组合根实现：`composition/usage_recording.dart`。

- `UsageAccounting.quote(context,bounds)`：纯校验（requestId/摘要/能力/用途层/来源/执行端/
  后端/UTC 起始时刻/边界唯一且非负）；不做 DB 访问、不发起调用。
- `reserve / reserveInTx`：同一写事务内依次执行：归属校验 → **重放优先**（同键同摘要返回
  `Ok(acquired:false,state:<已有状态>,reason:'replay')`；同键异摘要 `conflict`；无 attempt 的
  旧 `usage_ledger` 行不可重放，`conflict`）→ 读取当前预算（缺失/非法返回
  `budgetExhausted + configurationRequired`，不写记录）→ 按 `started_at_utc` 与当前时区
  （`owner_ai_time_zones` 存在则用 IANA/固定偏移解析，否则用 `usage_budget.offset_minutes`）
  固定预算日 → 上界分析 → 旧未知行阻塞 → 桶判定 → 一次写入 attempt/items/allocations/旧表待定投影。
- `claimDispatch / claimDispatchInTx`：仅 `state=reserved && dispatch_state=none &&
  revision=expectedRevision` 的调用者得到 `acquired:true` 并转为 `handedOff`、revision+1；
  其余返回 `Ok(acquired:false,reason:'replay')`；`revision` 过期返回 `conflict`。不释放占用；
  调用方放弃派发时须自行 `confirmNoCharge`。
- `applyReceipt / applyReceiptInTx`：按 `(attempt,evidence_source,event_id,revision)` 幂等；
  同事件同 `payload_digest` 为无操作，同事件异内容 `conflict` 且不改任何已确认量；新事件/
  修订作为累计值覆盖（不是累加）：部分回执更新已确认量并保留剩余上界，终局回执结清或待核实。
  计量项按 `item_key` 合并（单位/币种冲突为 `conflict`；未知不覆盖已知；`NULL` 不写 0）。
- `markUncertain`：保留占用并进入 `pendingReview`、`reason=awaitingReceipt`；幂等；已结清/已免单
  不可重开（`conflict`）。调用方细节原因记入 receipt。
- `confirmNoCharge`：显式未扣证据；释放全部占用（`state=released, charged='0'`）、删除旧表待定行；
  已结清不可逆（`conflict`）；幂等。带 `noChargeProof` 的 `applyReceipt` 等价。
- `reconcile / reconcileInTx`：从持久 items/state 幂等修复 allocations 与旧表投影；不会把未知变 0，
  也不会在无凭据时释放待核实占用。

### 2.1 桶判定（最新口径）

- **文本/Agent（`chat`/`chatFast` 或 `origin='agent'`）是唯一加入共享 token 桶的尝试**。
  只有**可证明的 token 上界**（`total_tokens` 上界，或 `input+output(+cache)` 均有上界）才创建
  `dailyTokens/capabilityTokens/layerTokens` 占用；否则在派发前以 `FailureCode.unavailable`
  + `details.reason='boundUnavailable'` 拒绝并记 `noCharge/boundUnavailable`、零占用
  （`reserve` 返回 Err，不产生占用）。数值预留必须满足
  `已结算 + 尚占用 + 本次上界 <= 上限`。
- **媒体/生图/向量等原生单位尝试不加入共享 token 桶**（本轮无换算规则）：token 上界被忽略；
  仅为其原生上界创建 `capabilityUnit` 占用。`capabilityUnit` 本轮无上限，仅记录占用；
  原生上界不可证时仍准入，占用记 NULL（未知，不填 0）。能力 token 上限为 0 时仍拒绝
  （`budgetExhausted.scope='capability'`）；正的上限不数值约束媒体。
- `layerTokens` 仍为软降级策略：`token-joining` 尝试在 `已用>=层上限` 或 `已用+上界>层上限`
  时要求 `UsageAttemptContext.allowDegradedLayer`，否则 `budgetExhausted.scope='layer'`；
  日/能力硬上限与未知阻塞不可被该标志覆盖。`origin='agent'` 不参与 B 层检查。
- **旧 `usage_ledger` 未知/无上界行（无 matching attempt）**：标记原因
  `legacyUnknownUnbounded`；阻塞其自身能力；对 token-joining 尝试同时阻塞共享 `dailyTokens`
  （以及同层的 `layerTokens`）；不加入 token 桶的原生/媒体尝试只要能力不同仍可用。
  阻塞以 `unavailable` + `details {sourceUsageUnknown:true, reason:'legacyUnknownUnbounded',
  scope:'capability'|'daily'}` 返回，并记录 `noCharge/legacyUnknownUnbounded` 零占用尝试。
  Agent 层旧行保留 24 小时规则（`usageReservationBlocks`：记录预算日结束 + 24h）。
- **超界**：实结高于证明上界时按实入账（不截断）、`charged=actual`、`remaining_hold='0'`、
  allocation `state='exceeded'`、attempt `state='settled'` 且 `reason='evidenceConflict'`；
  该桶在该预算周期停止新准入（日/能力/层/原生能力），直到新修订回执修正或 `reconcile`。
- **未知**：未收到实际量的 allocation `charged=NULL` 且继续保留 `remaining_hold`；
  旧表投影仍为 `source_usage_unknown=1`、三列 NULL；任何汇总不把 NULL 变 0。

### 2.2 旧 `usage_ledger` 兼容投影

- 仅 `chat/chatFast/imageGen`（以及 `origin='agent' && capability='chat'`）写旧表；
  `reserve` 写 `source_usage_unknown=1` 的待定行；`applyReceipt` 终局且 token 投影完整时写
  `unknown=0` 真实 token；`markUncertain` 保持/补建待定行；`confirmNoCharge` 仅删除待定行
  （`unknown=1`），绝不删已结清行。文本投影要求 `input+output=total`；Agent 投影把
  cacheR/cacheW 折入 input 并保持 `input+output=total`；imageGen 保持 `0/<images>/<images>`。
- 头部旧写入者（`UsageMeter`）继续可用；新账的 gate/读端把旧行按
  `(owner_id,ai_id,request_id) NOT EXISTS usage_attempts` 作为历史计入，所以新投影不会与新桶
  双计。旧表与旧读端（summary/trend/admin/agent-usage）形状未改。
- 旧表投影完整性与新账状态分离：文本终局缺少 input/output 时新账可结清，但旧表行保持待定；
  旧读端继续 fail-closed。

## 3. 工厂与端口

`composition/usage_recording.dart`：
- `usageRecorderFor({db,clock,ownerId,ai})`：同步、惰性；首次调用探测完整预算，缺配置时委托
  `NoopUsageRecorder`（`reserve` 返回 `reason=usageNotMeteredReason('notMetered')`，调用方视为
  未计量并走旧路径），不写任何账。若仅归属失败则保留真实 recorder，使 `reserve` 以 `notFound`
  fail-closed。
- `usageRecorderOrNullFor(...)`：异步变体，供组合根在派发前选择路径；`null` = 无完整预算配置
  （走旧 `UsageMeter`/直写路径），非 null = 新账。真实 recorder 每次 `reserve` 重读配置。
- `UsageAttemptContext.origin` 由调用方给定，服务不推断；`budgetLayer` 必须是 BudgetLayer 名
  （`agent` 仅兼容 `origin='agent'` 的旧调用，读接口会排除）。

## 4. Owner 读接口

- `GET /api/v1/ai-profiles/{aiId}/usage/attempts`（query 白名单
  `days(1..30,缺省7),capability,state,executor,origin,limit(1..100,缺省20),cursor`）
- `GET /api/v1/ai-profiles/{aiId}/usage/attempts/{publicId}`（详情 + 脱敏回执历史）
- 路由挂在既有 `models/usage_routes.dart`（保持 `accounts/db_authenticator.dart` 既有 import
  边；`usage_attempts_routes.dart` 已删除）；`usage_attempts_reader.dart` 只依赖 models/core 与
  shared storage 路径。import checker：`0 new cross-module edges`。
- 响应形状：`{schemaVersion:'usageAttempts/1', asOfUtc, budgetDay, zoneRevision, summary,
  outstanding, items, nextCursor}`；`summary={startDay,endDay,buckets[]}`，`buckets` 为
  **当前预算日**的 daily/layer/capability/capabilityUnit 桶（`limit/settled/held/available`
  为规范非负十进制字符串或 null；`available` 下限 0；存在旧未知行时 `boundState='unknown'` 且
  `available=null`；`capabilityUnit` 无上限 `boundState='notApplicable'`）；`items[]` 精确键
  `publicId(att_<pk>),startedAtUtc,budgetDay,capability,budgetLayer,origin,executor,backend,
  state,reason,measures[{metric,unit,actual,conversionVersion}],holds[{bucketKind,scope,unit,
  currency,initialBound,remainingHold,charged}],costStatus(known|unknown|notApplicable),revision`；
  `nextCursor` 仅在确有下一页时给出（≤512 字符，base64url JSON，绑定 owner/AI/筛选/窗口/
  首查最大 attempt_pk，`limit` 不绑定，篡改或串用返回 400）。
- `outstanding` 覆盖全部 `pendingReview`（尊重 capability/origin/executor，不受 days/state 影响）；
  `pendingCount=0` 时 `oldestStartedAtUtc=null`、数组为空；`outsideWindow` 为最早待核实预算日
  早于窗口起点。`publicId` 不暴露 requestId；响应不含请求正文/prompt/密钥/provider 内部信息。
- 认证：`accounts.scope+authenticate` 并与 `principal.accountId/deviceId` 比对；owner 只来自
  principal；匿名/过期/错配 401；他人 AI 或未归属 404；`GET` body、详情 query/body、未知
  query key、非法枚举/整数/游标均 400。
- 无完整预算配置：200 单键 `{"configurationRequired": true}`。
- 预算日与 `zoneRevision`：`owner_ai_time_zones` 存在时用 T1 resolver，`zoneRevision` 为其
  字符串版本；否则用 `usage_budget.offset_minutes`，`zoneRevision=null`。

## 5. 与冻结契约 v2 / GPT 建议的偏离（需在 PR 说明）

1. **chat/agent 本轮不接入 recorder**（core-integrate 回退）：新账中的文本/Agent 路径已实现并
   测试（可证明上界时数值预留），但生产调用仍走旧 `UsageMeter`/Agent 直写路径；因此
   `legacyUnknownUnbounded` 仅由旧 `usage_ledger` 未知行产生；无上界的新文本/Agent 尝试以
   `boundUnavailable` 拒绝而不是“同能力 fail-closed 且记 legacyUnknownUnbounded”。
2. **媒体/生图/向量不加入共享 token 桶**；`capabilityUnit` 无上限；不可证原生上界允许准入并
   记未知占用（NULL）。能力 token 上限为 0 仍拒绝；正上限不数值约束媒体。`imageGen` 旧表投影
   仍按 1 图=1 历史 token 写 `usage_ledger` 供旧读端，但新桶不计入。既有 `image_generation_test`
   的日/能力限额用例走旧路径（未注入真实 recorder）；若未来真实 recorder 接管 imageGen 且
   业务要求旧的“1 图=1 token”硬停，需要另行定义换算规则或由网关保留旧闸门。
3. **不新增价格表/金额硬限**；`currency` 仅作为计量项属性，`costStatus` 由回执币种项与
   backend 推导（云端无币种项=unknown；显式币种 0 或全部已知=known；本机=notApplicable）。
   未写金额桶；`parentTask` 桶类型保留但本轮无受信父任务上限来源，不创建/不判定。
4. **不做** 供应商查单 `recheck`、手机 BYOK/本地推理计量、离线额度分配、独立语音转写计量、
   历史全量回填；旧 `usage_ledger` 仅按三元键只读合并。
5. **详情接口**已实现但不被 PR2 客户端消费（ui-recon 说明为未接线偏离）。
6. `summary.buckets` 为当前预算日口径（`startDay/endDay` 为明细窗口）；`agent` 层（旧表行/
   `budget_layer='agent'` attempt）不出现在 attempts 明细中，Agent 用量仍由 `/agent-usage` 展示，
   但 Agent 旧未知行仍计入共享日/能力桶的 unknown 状态。
7. 回执冲突不额外写 `conflict` receipt（同主键冲突直接返回 `conflict` 且保持原记录）；
   `applyReceipt` 对同事件不同内容不变更任何金额/状态。
8. `HostRequest.query` 为 `Map`，重复 query 参数在到达路由前已被折叠，无法在路由层拒绝重复参数；
   未知 key、非法值、长度上限、游标串用均已拒绝。
9. `origin` 枚举额外接受 `transcription`（本轮不计量）；`budgetLayer='agent'` 仅为旧调用兼容，
   读接口拒绝输出。
10. 父任务共享上界、T2 `call_issued` 同步、群 AI 业务计数与费用账独立核验由网关/业务侧
    （core-integrate/media-audit）承担；本核心提供端口与桶占位。

## 6. 验收覆盖（宿主测试）

`apps/host/test/usage_accounting_test.dart`（31 例）：A01 拒绝（硬限、层降级策略、能力 0、不可证
上界零占用）、A02 中止/部分/重复终帧/迟到终局/滞后不确定、A03 计费后超时+重启+迟到 62 释放 38、
A04 次日回执原日固定、A05 10 并发重放与并发 claim、A06 同 ID 异内容（含回执事件）、A07 70+70 /
60+40 / +1 与故障回滚、A08 独立桶与媒体不占 token 池、A09 部分/超界/修正/未知/免单、A12 旧未知
行阻塞范围与 Agent 24h、旧历史单计、旧 ID 不可重放、旧 `UsageMeter` 共存、imageGen 投影、Agent
投影折叠、跨账号同号、工厂 Noop/真实/端口冲突。

`apps/host/test/usage_attempts_routes_test.dart`（7 例）：精确响应形状与桶/挂起/明细断言、分页与
游标绑定/详情、严格 query/body/路径校验、owner-only 认证（匿名/过期/伪造/他人/管理员）、
未配置单键、跨日窗口与 outsideWindow、Agent 层排除。

迁移与清理测试：`default_assembly_order_test.dart`、`host_models_assembly_test.dart`、
`b1_durable_task_test.dart`（1320）、`lifecycle_departure_delete_test.dart`（新表清理）。
