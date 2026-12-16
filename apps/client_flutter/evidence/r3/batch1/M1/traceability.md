# R3 M1 traceability

| 需求/验收 | 实现 | 证据 | 状态 |
|---|---|---|---|
| 事务内 `enqueueInTransaction`（仅登记本次提交的后续任务） | `AcceptedMessageDispatcher.enqueueInTransaction`（`apps/host/lib/src/messages/accepted_message_dispatcher.dart`）；`SqliteMessageStore.appendInTransaction` 同事务回调 followUps；迁移 221 `message_dispatch_jobs` | `test/message_dispatch_transaction_test.dart`：事务内登记与 ACK、事务回滚、重复登记幂等；`test/message_revision_sync_test.dart`、`test/messages_append_seam_test.dart` 回归 | 已验证（宿主单测） |
| 按来源分发表：普通/规则问候/模型主动/独立定时/群 AI/Agent/编辑撤回删除 | `dispatchPlanFor` + `MessageOrigin`/`MessageOperation`（`message_dispatch.dart`、`storage/message_append_port.dart`）；`brain_modules.dart` S1；`owner_rule_greeting.dart`；`owner_model_proactive.dart`；`scheduled.dart`；`agent_scheduled_delivery_sqlite.dart`；`messages_module.dart` 编辑/撤回 | `message_dispatch_transaction_test.dart`（6 类 append 来源 + 编辑/撤回）；`group_rules_host_test.dart`（群 AI）；`owner_rule_greeting_host_test.dart`；`owner_model_proactive_test.dart`；`agent_scheduled_delivery_test.dart` | 已验证（宿主单测/默认宿主） |
| 提交前后失败恢复 | 消息与任务同事务；出队前复验修订；启动清租约、ready 行重放；撤回后旧 append 任务 `stale_revision` | `message_dispatch_transaction_test.dart`：回滚、提交后崩溃重启、撤回后 stale 跳过与修订任务执行 | 已验证 |
| 部分目的地失败恢复 | 每目的地独立行/租约/重试/退避/终态 `failure_code`；兄弟目的地按序串行领取但不因退避阻塞 | `message_dispatch_transaction_test.dart`：healthy/flaky/broken 观察者 + index 的独立回执 | 已验证 |
| 单条正文一次观察者效果 | 每个 `observer:<id>` 独立目的地行；默认装配命名观察者表；编辑/撤回/删除不登记观察者目的地 | `message_dispatch_transaction_test.dart`（重复发送/编辑/撤回）；`owner_memory_notes_host_test.dart` 新增用例（4 个命名观察者各 1 行完成 1 次） | 已验证（宿主单测 + 默认宿主） |
| 独立可重试回执 | `message_dispatch_jobs.state/attempts/next_attempt_at/lease_until/completed_at/failure_code`，主键含消息/操作/修订/目的地 | 同上逐行断言；`EnqueueReceipt(indexAck,eventAck)` 断言 | 已验证 |
| 普通 ACK 不回归 | ACK 不等待观察者；事件保持 ACK 前同步尽力推送；HTTP 发送仍返回 canonical message 与 duplicate | `test/accepted_message_dispatcher_test.dart`（ACK 先于观察者、重复幂等、同步事件）；`test/messages_append_seam_test.dart` | 已验证 |
| pending 恢复不回归 | 旧 `accepted_message_jobs` 表与 `prepare/cancel/commit/_recoverPending` 原样保留；新发送不再写旧表 | `test/accepted_message_dispatcher_test.dart`：旧 pending 崩溃恢复、失败 append 取消、旧接口；`group_rules_host_test.dart` 调度重试 | 已验证 |
| 默认宿主来源接入 | 命名观察者表由 `GroupRulesModule`/`brain_modules` 装配；S1 去内联索引/发布；定时回调让位队列 | `group_rules_host_test.dart`（42 项含新增用例）、`owner_rule_greeting_host_test.dart`、`owner_model_proactive_test.dart`、`owner_memory_notes_host_test.dart`、`owner_reply_preferences_host_test.dart`、`sticky_routes_test.dart`、`owner_auto_memory_optout_host_test.dart` | 已验证（默认宿主测试） |
| 模块导入边界 | 来源常量放共享内核 `storage/message_append_port.dart`；命名表由 `AcceptedMessageObservers.asLegacyObserver()` 派生 | `tool/architecture/check_imports.py --fail-on-new` → 0 new edges（106 → 106） | 已验证 |
| 迁移与升级 | 迁移 221 追加到 `messagesMigrations`；`default_assembly_order_test` 与 `host_models_assembly_test` 预期列表更新；`b1_upgrade_test` 升级/断电/回滚路径回归 | `default_assembly_order_test.dart`、`host_models_assembly_test.dart`、`b1_upgrade_test.dart`、`storage_extra_migrations_test.dart` | 已验证（后者由 PR #426 CI linux-host 全量套件发现并修正） |
| 真实设备/多进程并发/外部模型 | 未涉及（M1 为宿主存储与分发层） | — | 未验证（不在本单元范围） |
| Agent 普通最终回答写回 | 不在本次（`agent_broker` 直接 append 未改） | — | 缺口：留待 G4b 回写与幂等键接入 |
| 时间胶囊投递 | 不在 M1 来源表 | — | 缺口：保持原行为，未登记分发 |
| 消息 delete 来源 | 分发表/队列支持删索引操作；当前消息删除走账号离开批量清理 | 单元测试覆盖 revision 操作；delete 行未由产品路径产生 | 部分：delete 操作已支持，产品路径未单独接入 |
