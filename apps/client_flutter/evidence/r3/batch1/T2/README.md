# R3/T2 · 主动计划、租约与事务投递 — evidence

- 工单：`460ddba9bacb8b662451ddb0b58a6e1f`（R3 排单 T2「主动计划/租约/事务投递」；H 主责；前置 M1、T1 已合并）。
- 基线：`origin/main` at `9c89368773ecbfa6f9dfd09ca9a990cbb70d6539`（G4b #455 合并后）。
- 环境：Windows x64，Dart 3.14.0，SQLite（`sqlite3` 包，真实文件/WAL），`FakeClock`；无真机、无真实模型提供方、无外部网络。
- 分支 / PR（stacked，先合 PR1 再合 PR2）：
  1. `agent/r3-t2-slots/proactive-t2-460ddba9bacb` — PR #456（迁移 1315 + 槽位引擎 + 24 项引擎测试 + 通道接入钩子）。
  2. `agent/r3-t2-delivery/proactive-t2-460ddba9bacb` — PR（本证据所在；两套主动器接入槽位事务投递、清理未回停发/降频、migration 1316、宿主端到端验收）。

## 交付

### 1) 四表与迁移

- 迁移 **1315**（`apps/host/lib/src/ai/life/proactive_slot_migrations.dart`）：
  - `proactive_slots`：逻辑槽 `(owner, AI, channel, plan, local_day, plan_slot)` 唯一；存 `nominal_at`/`due_at`/`valid_until`（到期 UTC、有效截止）、`plan_revision`、`state`、`executor`、`lease_generation`、`lease_until`、`attempt_count`、`quota_reserved`/`quota_scopes`。
  - `proactive_attempts`：`(slot_id, attempt_no)` 唯一，`request_id` 唯一；记录 `call_issued`、`outcome`、`failure_code`、`followup_ref`、`sealed_body`/`body_expires_at`（列加密短存）、`usage_state`。
  - `proactive_receipts`：`slot_id` 唯一；`client_msg_id` 为稳定短编码（`rg_`/`mp_` + 槽哈希，43 字符）；`message_id` 绑定实际消息；`state` 终态。**部分唯一索引 `(owner, AI, local_day, plan_slot) WHERE state='sent'`** 保证同一逻辑槽跨通道至多一条可见消息。
  - `proactive_quotas`：`(owner, billing_day, scope, scope_key)` 唯一，`scope ∈ {account, ai, channel}`；`reserved_count`/`sent_count`/`last_sent_at`。
- 迁移 **1316**（`apps/host/lib/src/ai/life/proactive_unblock_migration.dart`）：只把可证明由旧「两未回自动暂停」规则置停的 `owner_noreply_items`（`pause_reason='two_unanswered'`）解开，其它暂停原因、手动停止开关、禁用计划、独立定时与梗图专属暂停不动。

### 2) 槽位引擎（`apps/host/lib/src/ai/life/proactive_slots.dart`，`ProactiveSlotEngine implements ScheduledDelivery`）

- **先登记再认领**：`register(points, inSameTx:)` 幂等登记计划点，并在同一事务回调写扫描水位；已过有效期的点直接落 `expired` 回执（跨日补扫只留每计划最新有效槽）；计划版本升级重登记同一逻辑槽并废止旧租约；`expire()`/`recover()` 回收过期槽与租约。
- **抢槽与租约代次**：`claimDue`/`claimDueSlots` 条件更新 `WHERE state='scheduled' AND lease_generation=?` 并递增代次、登记执行端；过期租约可被接管（保留已生成尝试/正文）；`renewLease` 仅续存活租约（`lease_until>now`）；`revokePlanInTx` 在设置/停止事务内终止未决槽。
- **尝试与正文复用**：`beginAttempt`/`markCallIssued`/`finishAttempt`/`recordUsage`/`reusableBody`/`reusableAttempt`/`previewRequestId`；每次真实调用独立 `request_id`；生成正文列加密保存（AAD 绑定槽与尝试号）；静默顺延或租约接管后可复用同一正文与 `followup_ref`，不重复调用模型；租约失效的旧执行者只能写 `recordUsage`。
- **事务提交**：`commitDelivery(lease, result)` 同事务：已有回执直接返回 → 复验租约 → 跨通道可见槽检查（先提交者胜，另一通道 `superseded`）→ 通道 `gateInTx(commit:true)` → 通道 `appendInTx`（真实通道写 `appendInTransaction` + M1 分发 + 水位 + 审计）→ 回执 → 槽 `committed` → 配额结算 → 尝试收口；`terminal:<reason>` 落终态；`deferred:<reason>` 同槽有效窗内顺延不落回执；同一事务失败整体回滚。
- **限额交集**：claim 事务内依次核对 `account`/`ai`/`channel` 规则（日计数 `sent+reserved<limit`、跨计费日 `MAX(last_sent_at)+cooldown`），全部通过才原子预占；提交结算（reserved−1/sent+1/last_sent_at）、终态或顺延释放；`register`/`recover` 按存活认领重算预留数。
- **有界重试**：`retryLater(lease, dueAt, reason, outcome:)` 在有效窗内退避重排；超出 `valid_until` 落终态失败。

### 3) 两套主动器接入（PR2）

- `OwnerModelProactive`（`owner_model_proactive.dart`）与 `OwnerRuleGreeting`（`owner_rule_greeting.dart`）的 `poll()` 改为：`recover` → 按 `observed_through` 持久水位扫描 `(watermark, high]` 计划点并与水位同事务登记（`inSameTx`） → `claimDueSlots`（各自 `claimChannels` 单通道领取，共享配额/回执约束）→ 生成（模型在事务外，心跳每 60s 续租，租约 5 分钟；规则问候固定文案）→ 同事务提交。
- 通道适配器 `_ModelProactiveAdapter` / `_RuleGreetingAdapter`：
  - `gateInTx`：计划版本一致（`revision == slot.planRevision`）、直聊 grant/等级 L3–L4、全局停、静默窗（顺延到静默结束）、B3 预算（未配置/耗尽/未知均记 `budget` 终态；提交时用当前预算日复验）；配额规则：账号（可选注入，默认不新增产品上限）∩ AI（1 条/24h 共享准入，消除两器同日双发）∩ 通道（模型：`daily_limit` + `interval_minutes`；规则：1 条/24h）。
  - `appendInTx`：`appendInTransaction`（`origin=model_proactive/rule_greeting`，M1 分发同事务登记）→ 原发送水位表（`owner_model_proactive_delivery` / `owner_rule_greeting_delivery`，供 T1 与设置读取）→ 审计（无正文；沿用原字段）。
  - `requestIdFor`：`mp_<槽哈希>_<尝试号>`，与 T1 快照 `requestId` 一致；每次尝试独立计量。
- 首次启用仍按设置接口语义从下一有效计划点开始；设置变更/回滚/自调/全局停在同一事务调用 `revokePlanInTx` 废止未决槽与旧租约；触发器引起的撤权/降级由 gate 版本校验落 `revoked`。
- 生命周期与重试：模型 `modelUnavailable`/预算 → 终态（不重试）；超长或坏输出 → 终态 `failed`；其余瞬时失败最多 3 次尝试、`+2min×尝试号` 退避（每次独立 `request_id`/用量状态）；提交失败整体回滚，租约到期后新代次接管并按稳定 `client_msg_id` 只产生一条消息。

### 4) 清理未回停发/降频

- `OwnerModelProactive`：删除 `autoAdjustNow`/`_autoAdjustDue`（两天未回降日限、有回自动升日限/降间隔）与 `_summarize`/`_lifeAllows`（上条未回当天不发、连续两天未回停发）；`courtesyGate` 仅反映计划开关与全局停；`selfAdjust`/历史/回滚 API 保留但不再被自动调用。
- `OwnerNoReply.recordDelivery`：保留 `delivered_count`/`unanswered_streak` 供可见性健康读取，**不再自动 `paused`**；`resume`/`recordResponse` 保留。
- `owner_meme_library` 的 `paused_unanswered` 过滤保留（仅影响梗图这一专用来源；普通主动不读取 `owner_noreply_items`）。
- 迁移 1316 解开历史 `two_unanswered` 暂停；手动停止/禁用/其它暂停原因不动。
- 现有主动器日限/用量口径：T2 限额表只做发送次数/冷却/预留；token 用量仍由 `usage_budget`/`usage_ledger` 记账，不新建 token 预算表；“未知不填零”不变（T4 对账）。

## 验收对照

| 验收项 | 实现/证据 | 测试 |
|---|---|---|
| 两执行者抢同一槽 | 条件更新抢槽 + 租约代次；同库双执行者竞态、独立连接在活跃租约下不可抢占、过期租约接管 | `proactive_slots_test.dart`：`two executors racing one slot: exactly one lease, one visible message`；`lease expiry: new generation wins; old executor only writes usage receipt` |
| 两 AI 抢最后额度；账号+AI/通道限额交集 | 账号/AI/通道三级规则同一事务核对并原子预占/结算/释放；跨计费日冷却 | `account, AI and channel quota limits are intersected atomically`；`two AIs racing for the last quota: one wins, one gets quota terminal`；`cooldown spans billing days for the same scope` |
| 慢模型跨静默 | 模型在事务外运行；租约 5 分钟 + 心跳续租；提交遇静默顺延到静默结束（有效窗内）；正文密封短存并复用，不二次调用模型 | `owner_model_proactive_test.dart`：`slow model across quiet: deferred, sealed body reused, one visible message`；`proactive_slots_test.dart`：`slow model across quiet window defers, reuses sealed body, sends once` |
| 模型返回前降到 L0 | 提交事务复验计划版本/等级/grant；落 `revoked` 终态，无消息，尝试与配额收口 | `owner_model_proactive_test.dart`：`level dropped to L0 while the model runs: no message, attempt and quota settled`；`proactive_slots_test.dart`：`level revoked before the model returns: no message, quota released` |
| 写消息前失败（坏输出/缺预算/模型不可用/审计不可写） | 失败尝试保留计量；终态或回滚；租约到期新代次重试且只发一条 | `owner_model_proactive_test.dart`：`unusable model output stays silent and ends as a failed terminal`、`model failure stays silent and records a model_unavailable receipt`、`uncommittable audit rolls back text, sequence and watermark; retry stays one message`；`owner_rule_greeting_host_test.dart`：`failed commit rolls back and is retried once after the lease expires` |
| 写完未发布退出 / 重启只补分发 | 提交事务写入消息 + 回执 + M1 分发意图；重启后槽已 committed 不重发，M1 队列补发事件 | `owner_model_proactive_test.dart`：`one B3 model greeting is visible by sync, encrypted, and audited once`（重启前）+ `proactive_slots_test.dart`：`commit before process exit: restart only replays committed receipts`；`recover releases expired claims and reservations without touching committed slots` |
| 跨日补扫与回拨 | 持久扫描水位 `observed_through` 与登记同事务；启动/休眠补扫有效窗内最新一条，过期点落 `expired`；回拨不回退水位、不重复 | `owner_rule_greeting_host_test.dart` / `owner_model_proactive_test.dart`：`enable|boot|late: only the newest valid window is backfilled, never twice`、`clock rollback and same-day reschedule cannot duplicate`；`proactive_slots_test.dart`：`cross-day rescan keeps only the newest valid slot of a plan` |
| 每槽至多一条可见消息 | 槽唯一 + 回执唯一 + 稳定 `client_msg_id` + 部分唯一索引跨通道；两通道共享准入（AI 1 条/24h + 同逻辑槽先提交者胜） | `owner_model_proactive_test.dart`：`rule greeting and model proactive share admission: one visible message per plan slot`、`a competing append with the stable slot key is adopted, not duplicated`；`proactive_slots_test.dart`：`only one channel may produce a visible message for a logical plan slot` |
| 尝试与成功分开计费 | 每次真实调用独立 attempt/`request_id`/`usage_state`（pending/settled/unknown）；成功发送另记回执与配额 `sent_count` | `proactive_slots_test.dart`：`attempts and success are separate: failed call stays billed, retry settles`、`transient failure retries within validity with a new attempt, then fails closed`；`owner_model_proactive_test.dart`：`level dropped...`（1 次尝试、0 成功、配额 sent_count=0） |
| 静默跨午夜/重启 | 静默窗内计划点顺延到静默结束；槽持久化，重启续投一次 | `owner_rule_greeting_host_test.dart` / `owner_model_proactive_test.dart`：`cross-midnight quiet deferral survives ...; reboot=false|true` |
| 清理未回停发/降频 | 见上节；迁移 1316 仅解开 `two_unanswered` | `owner_model_proactive_v2_test.dart`：`T2 取消未回停发...`、`T2 取消自动降频...`；`owner_noreply_test.dart`：`unanswered deliveries keep counters but never auto-pause or block`、`migration 1316 unpauses only items auto-paused by two unanswered` |
| 计划改版废止旧租约 | 设置/自调/回滚/停止事务内 `revokePlanInTx`；登记新计划版本重排同槽；gate 版本校验兜底 | `proactive_slots_test.dart`：`a plan revision voids the previous lease`、`revokePlanInTx terminalizes a plan and voids active leases inside the caller tx` |
| B1 契约 | `claimDue`/`commitDelivery`/`snapshotForRequest`（T1 `RequestTimeClock`） | `proactive_slots_test.dart`：`ScheduledDelivery contract: claimDue leases, snapshot and terminal commit` |

## 验证

（命令在 `apps/host` 执行；结果见本节与 PR CI。）

- `dart test test/proactive_slots_test.dart --timeout 20s` → 24 项通过。
- `dart test test/proactive_slots_test.dart test/owner_noreply_test.dart test/owner_rule_greeting_host_test.dart test/owner_model_proactive_v2_test.dart test/owner_model_proactive_test.dart --timeout 180s -j 6` → **86 项通过**（24 引擎 + 62 主动器/未回/宿主端到端；真实 SQLite 文件/WAL + FakeClock + 确定性模型端口 + 真实宿主装配/HTTP 路由/M1 分发器）。
- 回归：`dart test test/request_time_paths_test.dart test/phase_one_memory_proactive_e2e_test.dart test/owner_visibility_test.dart test/meme_library_host_test.dart test/life_routes_test.dart test/default_assembly_order_test.dart test/host_models_assembly_test.dart test/storage_extra_migrations_test.dart test/b1_upgrade_test.dart test/b1_durable_task_test.dart --timeout 180s -j 4` → 全部通过（T1 请求快照路径、自动记忆 E2E、可见性、梗图库、生活路由、迁移装配/升级回退；`b1_durable_task_test` 的 schemaVersion 期望随迁移更新：PR1 分支为 1315，本 PR 为 1316）。
- `dart analyze --fatal-infos`（apps/host）→ `No issues found!`。
- 架构门禁：`python tool/architecture/check_imports.py --repo-root . --policy tool/architecture/import_policy.json --baseline tool/architecture/import_baseline.json --fail-on-new` → `0 new cross-module edges; baseline 106, current 106`。
- 证据为真实 SQLite 文件 + `FakeClock` + 确定性模型端口/内存通道；模型端到端用例通过真实宿主模块装配、HTTP 设置路由、`SqliteMessageStore` 与 M1 分发器运行。

## 限制与后续（交接 T3/T4/O11/N1）

- **有效窗口径**：T2 以「下一计划点到期」为 `valid_until`（自动问候只补发有效窗内最新一条、静默顺延可跨夜）；T3 接管 15 分钟补发窗、IANA/DST、重复小时与设置页展示，届时可收紧 `valid_until` 与静默顺延边界。当前固定偏移下无 DST 跳变。
- **账号级上限**：现网无账号级跨 AI 产品上限先例；T2 实现 `account`/`ai`/`channel` 三级交集与 `accountQuota` 注入点（`OwnerModelProactive`/`OwnerRuleGreeting` 构造参数，`composeLife` 默认 null 不新增产品限额）；账号级默认值/设置项留 T3 设置页，由 T3 负责人确认后注入即可生效。已在 03:16 向 GPT大人 对齐该口径与有效窗/慢模型/PR 切分，交付时尚未收到回复，故按证据中默认值落地；如口径不同可局部调整（配额规则集中在两个适配器）。
- **并发范围**：覆盖单宿主内双执行者竞态（SQLite 写入串行 + 条件更新）、独立连接在活跃租约下不可抢占、过期租约接管；未做多进程压力/真机测试（与 M1 单宿主进程假设一致），跨进程互斥由条件更新与 WAL 约束保证。
- **计费**：真实 provider 用量仍由 `ModelRuntime.chat` → `usage_ledger` 结算；尝试表记录 `call_issued`/`usage_state` 与独立 `request_id`，未知结果保留 `unknown` 不填零，跨日对账/预留结算细化归 T4；测试用确定性端口未写入真实 token 账（生产路径已由既有 usage 测试覆盖）。
- **未回计数**：`owner_noreply_items` 计数与 `owner_visibility` 健康信息保留（仅信息用途，不再自动暂停）；`owner_meme_library` 的旧暂停过滤保留，迁移 1316 只清除 `two_unanswered`。
- 未验证真实设备、真实模型提供方与生产数据；`owner_model_proactive` 旧 `nominal_at`/`due_at` 列继续随设置接口维护以兼容既有读取，调度以槽位表与 `observed_through` 水位为准。
