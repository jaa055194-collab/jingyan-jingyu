# R3 M1 · 消息提交与按来源分发 — evidence

- 基线：`main@a41a171c`（B1 已合并：#422 迁移框架、#423 长任务与七组契约）。
- 环境：Windows x64，Dart 3.14.0，SQLite（`sqlite3` 包），本地 `apps/host` 测试；无真机/外部模型依赖。
- 分支/PR：
  1. `agent/r3-m1-tx/commit-m1-a02a19e70d73` — PR #426（事务登记，head commit `d334803a`）。
  2. `agent/r3-m1-origin/commit-m1-a02a19e70d73` — 基于 #426 的堆叠 PR #427（来源分发表接入+测试）。先合 #426，再合 #427。

## 交付

### 1) 事务内登记与按目的地回执

- 迁移 221 `message_dispatch_jobs`：
  - 主键 `(message_id, operation, revision, destination)`：消息 ID + 操作类型（append/edit/recall/delete）+ 修订号 + 目的地。
  - 列：`origin`、`conversation_id`、`state`（ready/done）、`attempts`、`next_attempt_at`、`lease_until`、`created_at`、`completed_at`、`failure_code`。
  - 索引：`(state, next_attempt_at)` 待处理时间索引；`message_id` 反查索引。
  - 旧 `accepted_message_jobs` 保留，只用于升级前遗留 `pending`/`ready` 行的恢复；新发送不再写它。
- `AcceptedMessageDispatcher implements MessageFollowUps<Tx>`：
  - `enqueueInTransaction(tx, messageId, origin, revision)`：在调用方事务内解析会话并插入各目的地行；返回 `EnqueueReceipt(indexAck, eventAck)`（仅登记，不执行）；同键重复登记 `ON CONFLICT DO NOTHING` 且回执一致。
  - `enqueueRevisionInTransaction(tx, StoredMessage, operation: edit|recall|delete)`：键带修订号。
  - `enqueueAfterCommit` / `enqueueRevisionAfterCommit`：仅用于不在 SQLite 事务内的自定义接缝/非 SQLite 存储的幂等兜底。
  - 工作线程先领新表、再领旧表；每目的地独立租约、最多 5 次重试、内容无关退避（2s/8s/18s/32s，测试可注入）、终态 `failure_code`（`observer`/`index`/`event`/`storage`/`missing_message`/`stale_revision`/`observer_unavailable`/`unknown_destination`）。
  - 同一 `(message_id, operation, revision)` 的兄弟目的地按登记顺序串行领取（保持旧 fanout 顺序：索引 → rules → ownerReplies → autoMemory → sticky）；某目的地失败进入退避时不持租约，不阻塞其它目的地，也不重跑已完成目的地。
  - 出队前复验消息修订：append 任务对应消息修订已变化（被编辑/撤回）→ `stale_revision` 且无副作用；被更新修订取代的修订任务同理。
  - `waitForIdle` 同时等待两张表；启动清两表租约；旧 `prepare/cancel/commit/_recoverPending` 原样保留。
- `SqliteMessageStore`：`appendInTransaction` 增加可选 `origin`；同一事务内调用 followUps（抛错随消息与序号回滚）；`edit`/`recall` 在修订事务内登记修订任务；`followUps` 为空时保持旧行为。
- `MessagesModule`：HTTP 发送/生图经存储层事务内登记；HTTP ACK 仍不等待观察者；普通发送实时事件仍在 ACK 前同步尽力推送（既有语义）；`_afterRevision` 有 dispatcher 时交给队列，无 dispatcher 保留旧同步路径。
- `OwnerAiDirectIncoming`：HTTP 入站在同意校验事务内以 `human` 来源登记。

### 2) 按来源分发表（`messages/message_dispatch.dart` 的 `dispatchPlanFor`）

| 来源（origin） | 同次提交 | 提交后目的地 |
|---|---|---|
| `human` 人类普通消息 | 消息、序号、分发意图 | `index` + 全部命名观察者（默认装配：`rules`/`ownerReplies`/`autoMemory`/`sticky`）；实时事件保持 ACK 前同步推送 |
| `rule_greeting` 规则问候 | 消息、槽位、水位、审计、事件任务 | 仅 `event`；不进入观察者 |
| `model_proactive` 模型主动 | 消息、槽位、水位、审计、事件任务 | 仅 `event`；不进入观察者 |
| `scheduled` 独立定时 | 消息、定时终态、索引/事件任务 | `index` + `event`；不进入观察者 |
| `group_ai` 群 AI（S1） | 群 AI 名额、消息、索引/事件任务 | `index` + `event`；不进入观察者（已处理轮次不二次触发 AI 回复） |
| `agent` Agent 最终回答（独立定时投递） | 运行/定时回执、消息、索引任务 | `index`；canonical 事件仍由 Agent broker 提交后发布；不进入观察者 |
| `revision` 编辑 / 撤回 / 删除 | 修订、墓碑、索引/修订事件任务 | 编辑：`index` + 修订 `event`；撤回：删索引（`index`）+ 修订 `event`；删除：删索引 |

未知来源：返回空计划与全 false 回执，不回滚已提交消息。`index` 仅在实际装配盲索引时登记，回执不虚报。

### 3) 默认装配与来源接入

- `brain_modules.dart`：`GroupRulesModule(composeObservers: ...)` 提供 `AcceptedMessageObservers`（rules/ownerReplies/autoMemory/sticky），旧的整体 `AcceptedMessageObserver` 由命名表经 `asLegacyObserver()` 派生（子项失败隔离语义与旧 `AcceptedMessageFanout` 一致）。人类消息在事务内拆成 `index` + 4 个 `observer:<id>` 行。
- 群 AI：S1 事务内 `origin: group_ai`；移除提交后内联 publish 与 S1 内联索引回调；`OwnerS1Dispatch.indexMessage` 改为可选（自定义调用保留）。
- 规则问候 / 模型主动：投递事务内传 `origin`；`MessagesModule`/默认宿主队列在提交后发布可见事件。
- 独立定时：`scheduled.dart` 事务内传 `origin: scheduled`；`_publishScheduledDelivered` 在消息已有队列任务时让位，定时服务仍写 `delivered_published_at`；升级前已投递未发布的旧行仍走内联恢复。
- Agent 独立定时回答：`agent_scheduled_delivery_sqlite.dart` 事务内传 `origin: agent`，broker 继续发布 canonical 事件。
- 编辑/撤回：`edit`/`recall` 的索引与修订事件在 store 事务内登记；HTTP 层不再内联二次处理（无 dispatcher 时保留旧内联路径）。

## 验收对照

| 验收项 | 证据 |
|---|---|
| 提交前失败恢复 | 事务回滚测试：append + 登记后抛错 → 无消息、无 `message_dispatch_jobs`、无观察者/事件效果；被拒 append 不登记。 |
| 提交后失败恢复 | 提交后不启动/崩溃再重启：ready 行保留并在重启后补处理；撤回后旧 append 任务 `stale_revision` 无副作用，修订任务删索引并发布修订事件。 |
| 部分目的地失败恢复 | 命名观察者 healthy/flaky/broken：healthy 1 次、flaky 失败 1 次后成功且只 1 次效果、broken 达上限终态 `observer`；index 独立完成；互不重跑/阻塞。 |
| 单条正文一次观察者效果 | 每条消息每个 `observer:<id>` 仅一行一目的地；默认宿主人类发送拆为 4 个命名观察者各完成 1 次；编辑/撤回/重复发送不重复触发观察者。 |
| 独立可重试回执 | `message_dispatch_jobs` 每目的地独立 `state/attempts/next_attempt_at/lease_until/completed_at/failure_code`；测试断言逐行回执。 |
| 普通 ACK 不回归 | `accepted_message_dispatcher_test`：观察者门控下 HTTP ACK 200 先返回、事件同步 1 次；重复幂等不二次登记。 |
| pending 恢复不回归 | 旧 `accepted_message_jobs` 崩溃恢复测试保留通过；`prepare/cancel` 旧接口测试保留通过。 |
| 按来源分发表 | 单元测试覆盖 6 类 append 来源 + 编辑/撤回/删除修订目的地与回执；默认宿主测试覆盖规则问候、模型主动、独立定时、群 AI、Agent、人类发送。 |

## 命令与结果

（命令均在 `apps/host` 执行；本机默认 30s 单测超时对重型默认宿主文件偏紧，重型文件用显式 `--timeout` 单独复跑。）

- `dart test test/message_dispatch_transaction_test.dart test/accepted_message_dispatcher_test.dart` → 通过（17 项：新增事务/恢复 8 项 + 旧 dispatch 8 项等）。
- `dart test test/agent_scheduled_delivery_test.dart` → 通过（含新增 agent 来源登记用例）。
- 回归批次（Dart 3.14.0 / Windows）：`message_dispatch_transaction_test`、`accepted_message_dispatcher_test`、`accepted_message_observer_test`、`accepted_message_fanout_test`、`messages_append_seam_test`、`message_tx_append_port_test`、`sqlite_message_append_transaction_test`、`sqlite_message_store_test`、`message_revision_sync_test`、`message_edit_test`、`message_recall_test`、`message_search_test`、`message_scheduled_test`、`default_assembly_order_test`、`storage_extra_migrations_test`、`b1_upgrade_test`、`message_read_state_test` → 134 项通过（`default_assembly_order_test` 迁移序号期望已加入 221 并复跑通过）。
- `dart test test/group_rules_host_test.dart test/owner_rule_greeting_host_test.dart --timeout 180s` → 42 项通过（含新增群 AI 来源用例与规则问候事件目的地用例）。
- `dart test test/owner_model_proactive_test.dart --timeout 180s` → 29 项通过（含新增模型主动事件目的地用例；夹具主动服务与宿主共享分发注册器）。
- `dart test test/owner_memory_notes_host_test.dart --timeout 120s` → 10 项通过（含新增人类发送 4 个命名观察者目的地用例）。
- `dart test test/owner_reply_preferences_host_test.dart --timeout 90s` → 24 项通过。
- `dart test test/message_scheduled_test.dart test/group_rules_composition_test.dart test/owner_s1_dispatch_test.dart test/accepted_message_dispatcher_test.dart test/message_revision_sync_test.dart --timeout 90s` → 39 项通过。
- `dart test test/message_dispatch_transaction_test.dart test/agent_scheduled_delivery_test.dart` → 17 项通过。
- 迁移期望：`default_assembly_order_test` 与 `host_models_assembly_test` 均加入 221（后者由 PR #426 CI linux-host 全量套件发现并修正；该次全量 3661 项中仅此 1 项失败）。
- `python tool/architecture/check_imports.py --repo-root . --policy tool/architecture/import_policy.json --baseline tool/architecture/import_baseline.json --fail-on-new` → `0 new cross-module edges; baseline 106, current 106`。
- `dart analyze --fatal-infos` → `No issues found!`（最终 M1 树；并见两 PR 的 CI）。

## 限制与后续

- 普通 HTTP 实时事件保持 ACK 前同步尽力推送（维持「普通 ACK 不回归」与既有流测试）；其它来源的事件/索引由队列异步完成，实时丢失由 M2 补拉，每个目的地的执行结果有独立回执。
- `agent_broker` 普通最终回答写回（非独立定时路径）未改，留待 G4b 写回与其幂等键一并接入 `agent` 来源。
- 时间胶囊投递（M09）不在 M1 列出的来源内，保持原行为（不登记分发）。
- `delete` 操作在分发表/队列中已支持（删索引），当前宿主消息删除走账号离开的批量清理事务，未单独登记 delete 任务。
- 未验证真实设备/多进程并发抢占（单宿主进程假设与旧队列一致）；旧 pending 行与新队列并存时按表分别恢复。
