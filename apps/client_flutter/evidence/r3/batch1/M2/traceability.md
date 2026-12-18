# R3/M2 需求追溯

## 来源

- R3 排单（`plan-text.txt`）L112–116：M2，主责 H、前置 B1，「新增／修订双游标、已读推进、
  旧缺号与删除补标；隐藏页、分页中断、撤回乱序可恢复」；L61 正确性与权限批次；L302 旧审核
  25 项归入 M2/E1/E2/…；L439 写入责任（M1/M2 管消息）；L450–452 批次 1 撤权/修订/断序可自动检出。
- M2 工单验收：P0-01 场景（隐藏 2 保留 3/4、全隐藏页、旧快照、分页中断）、撤回早于原文、
  双端已读/引用一致；旧缺号盘点/删除补标/独立副本重排。
- GPT 只读审核（`audit-report.md`）：P0-01、P1-01、P1-02、P1-03、P2-01、P2-05。
- 已合入的前置修复（非 M2 工单）：`b3ab07b6`（页+扫描游标原子）、`f98eae22`（删除标记与
  修订重放）、`f6f36350`（整合）、`a896e5bc`（账号合并已读与回执）。
  独立复核结论：这些提交并未覆盖 M2 的撤回早于原文、可见已读、旧库缺号盘点、AI 清扫补标、
  修订下界配额、尾部缺号与双游标单检查点（见缺陷时间线）。

## 需求 → 实现 → 验证

| 来源条目 | 实现 | 验证（测试文件） | 证据 |
| --- | --- | --- | --- |
| P0-01（隐藏过滤后普通消息被跳过） | `messages_module.dart:1735-1936`；`host_connection.dart:22-40,605-776`；`shell_controller.dart:512-710`；`sync_cursor.dart` | `m2_gap_mix_test.dart`、`m2_gap_mix_runtime_test.dart`、`runtime_sync_page_atomicity_test.dart`、`shell_controller_test.dart`、`runtime_revision_before_row_test.dart` | 矩阵 A1–A9 |
| P0-01 验收要求「旧快照跳过记录可补回」 | `shell_controller.dart:712-810`、`runtime.dart:4165-4206`（`_backfillSkippedRows`） | `runtime_sync_page_atomicity_test.dart`、`m2_gap_mix_runtime_test.dart`（旧快照 + 修订已越过） | 矩阵 A6 |
| P1-01（离开保留群缺号阻断同步/导出） | `storage/message_seq_deletions.dart:22-126`；`messages_module.dart:1846-1895`；`chat_history_export_source.dart:170-248`；`sqlite_departure_store.dart:433-450` | `message_seq_deletions_test.dart`、`m2_gap_mix_test.dart`、`m2_independent_copy_test.dart` | 矩阵 A8–A9、F2 |
| P1-01 + M2「旧缺号盘点/删除补标」 | `legacy_seq_gap_backfill.dart:1-39,87-219`（守恒证明、盘点、`runAndCutover`、`repair`）；`message_seq_gap_migrations.dart:10`（1313）；`message_seq_gap_rule.md`；启动模块 `legacy_seq_gap_backfill.dart:627-703` | `m2_legacy_gap_test.dart`（5 例）、`message_legacy_gap_backfill_test.dart`（8 例，含冷启动/回滚/有界批次/repair） | 矩阵 E1–E5 |
| P1-02（中途入群历史包导入后读不回） | `sqlite_import_sink.dart:400-491`（连续重排、`first_visible_seq=1`） | `m2_independent_copy_test.dart`、`sqlite_import_sink_test.dart:313-420`、`chat_history_export_source_test.dart` | 矩阵 F1–F3 |
| P1-03（编辑/撤回不到达已同步设备） | `messages_module.dart:1896-1912`、`sqlite_message_store.dart`（修订号）、`host_connection.dart:605-776`、`shell_controller.dart:512-710,934-1030` | `message_revision_sync_test.dart`、`message_edit_recall_revision_test.dart`、`runtime_revision_before_row_test.dart`、`m2_sync_checkpoint_test.dart` | 矩阵 B5、C1–C2 |
| M2「撤回早于原文」 | 待合并修订 `shell_controller.dart:58-63,934-1030,1041-1175`；`acceptMessage`（830-880）；`runtime.dart:6313-6411` | `m2_revision_before_row_test.dart`、`m2_stream_recall_and_read_test.dart`（真实 WebSocket） | 矩阵 B1–B4 |
| P2-01（已读本机推进，其他设备不一致） | `message_account_reads`（迁移 1309）、`messages_module.dart:1690-1733,1913-1925`；`shell_controller.dart:366-435`；`runtime.dart:5666-5763,5780-5960` | `message_read_state_test.dart`、`shell_read_state_test.dart`、`runtime_read_state_test.dart` | 矩阵 D6–D7 |
| M2「已读只在实际可见时推进」 | `_chatOnScreen`（`runtime.dart:5666-5680`）、`_advanceVisibleRead`（5685-5689）、可见/恢复/解锁/到达钩子（78-85,3983-3991,4152,6072,6351,7511） | `m2_stream_recall_and_read_test.dart`、`runtime_read_visibility_test.dart`、`chat_route_visibility_test.dart` | 矩阵 D1–D5 |
| P2-05（逐条重写快照） | 页级单检查点（`shell_controller.dart:512-710`） | `m2_sync_checkpoint_test.dart`（写次数/失败原子性）；未做性能基准 | 矩阵 C3 |
| M2「双游标原子入快照」 | `SyncPage` + `applySyncPage(revisions, revision, firstVisibleSeq, accountReadSeq)` 单次 `_persist` | `m2_sync_checkpoint_test.dart` | 矩阵 C1–C2 |
| M2「双端引用一致」 | `accepted_message_dispatcher.dart:568-625`（修订驱动索引）、A1 `content_references` / `ContentRefBackfillService` / `content_visibility_http` | `message_search_test.dart`、`content_references_test.dart`、`content_ref_backfill_test.dart`、`content_visibility_http_test.dart`、`favorites_test.dart`、`message_edit_test.dart`、`message_recall_test.dart`、`local_search_index_test.dart`、`runtime_message_favorite_test.dart` | 矩阵 G1 |
| M1 交叉回归（修订分发） | `accepted_message_dispatcher.dart:568-625`；`message_store` 事务内登记 | `accepted_message_dispatcher_test.dart`、`stream_hub_test.dart`、`message_revision_sync_test.dart` | 矩阵 G2 |
| A1 交叉回归（来源引用/可见性/回填） | `content_references`、`content_ref_backfill`、`content_visibility_http` | 同名测试文件（本次全绿） | 矩阵 G1 |
| 导入导出交叉回归 | `export.dart`、`import.dart`、`sqlite_import_sink.dart`、`chat_history_export_source.dart` | `export_import_test.dart`、`sqlite_import_sink_test.dart`、`chat_history_export_source_test.dart` | 矩阵 F1–F3 |

## 缺陷时间线（独立复现 → 修复 → 复验）

| # | 缺陷（修复前证据） | 归属 | 修复 | 复验 |
| --- | --- | --- | --- | --- |
| D1 | 撤回/编辑先于原文：未知 seq 修订被丢弃且修订游标仍前进（`shell_controller.dart` 修复前 731-804；`runtime.dart` 修复前 4145-4153）；kit 复现 4/4 失败（`m2_revision_before_row_test.dart` 运行输出：实际 `{'text':'2'}` 而非 `{'recalled':true}`） | client-m2 | 待合并修订 `pendingRevisions` + 页级单检查点（`27dad1a7`） | kit 4/4、runtime 2/2 通过 |
| D2 | 后台/隐藏选中仍推进已读并回执；可见打开期间新消息不推进（`runtime.dart` 修复前 5667-5741 无可见性判断，`_syncVisibleConversation` 只读不标记） | client-m2 | `_chatOnScreen` + `_advanceVisibleRead` 及到达/恢复钩子（`27dad1a7`） | runtime 可见性 6 例通过 |
| D3 | 页与修订分两次落盘（`host_connection.dart` 修复前 `applyPage` 后 `applyRevisions`） | client-m2 | `SyncPage` 单检查点（`27dad1a7`） | kit `writeAttempts == init+1`、失败零副作用 |
| D4 | pre-1308 离开缺号升级后无任何删除标记，差集 500 `message sequence gap`、导出失败；宿主没有旧缺号盘点（`messages_module.dart:1850-1860`） | host-m2 | `LegacySeqGapBackfill` + 迁移 1313 + 启动模块；`message_seq_gap_rule.md` | host `m2_legacy_gap_test.dart` 5/5、`message_legacy_gap_backfill_test.dart` 8/8（含模块冷启动） |
| D5 | AI 处置清扫删除保留群消息不写删除标记，离开后立即产生无法证明的缺号 | host-m2 | `sqlite_departure_store.dart:682` 同事务补标 | host `m2_legacy_gap_test.dart` AI 用例（markers {2,4}） |
| D6 | 尾部无证据缺号时差集静默 200 而导出失败 | host-m2 | `messages_module.dart:1862-1882` 尾部 fail-closed | host `m2_gap_mix_test.dart` 尾部两例 |
| D7 | 修订下界在返回后过滤，1000 条配额可被不可见修订占满，可见修订永久饥饿 | host-m2 | `changesSince(minSeq: firstVisibleSeq ?? 1)`（`messages_module.dart:1898-1905`） | host `message_revision_sync_test.dart` 全绿 + 代码复核 |

## 未关闭项（不属于 M2 可验收缺口）

- 无证据旧缺号（636 之前离场、修复前 AI 清扫）保持 fail-closed，等待有界人工修复入口；这是
  设计内的「不猜测」，不是缺陷。
- 双真机 GUI 端到端（两台模拟器同账号交替阅读/撤回）未在本单元执行；当前结论由宿主接口
  与客户端运行时/kit 组合证据证明。
- P2-05 的性能量级（补拉 200/2000 条耗时、写次数与字节）未做基准，只验证了页级单检查点。
