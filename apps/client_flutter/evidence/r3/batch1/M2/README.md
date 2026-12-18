# R3/M2 修订、已读与旧库缺号补拉 — 验收证据

本目录是 R3 批次 1 工单 **M2**（排单 L112–116；主责 H，协作 C）的独立验收证据。
实现由 `host-m2`（apps/host）与 `client-m2`（apps/client_flutter +
packages/jingyu_client_kit）完成；本目录与 `*/test/m2_*.dart` 由独立验收者
`verify-m2` 编写：先复现缺陷、再在修复后重跑，并做跨单元回归。

## 结论摘要

| 验收项 | 结论 |
| --- | --- |
| P0-01 隐藏 2 保留 3/4、首行缺号、多缺口、整页隐藏、跨页、分页中断、重启、旧快照回补、隐藏不泄露、每条只出现一次 | **通过**（独立测试 + 既有套件） |
| 撤回早于原文（stream 先到 / 同步页修订先于行 / 重启 / 旧修订不复活） | **通过**（独立复现 4/4 失败 → 修复后通过；另有运行时 WebSocket 复现 2/2） |
| 双游标原子入快照（页行 + 删除序号 + seq 游标 + 修订 + 修订游标 + 下界 + 账号已读一次检查点；写失败零副作用） | **通过**（独立测试断言单次落盘与失败不落盘） |
| 已读只在实际可见时推进（后台/隐藏/锁定/未选中不推进；可见打开与可见到达推进并补送回执） | **通过**（修复前 `selectConversation` 在后台/隐藏时仍推进，可见到达从不推进；修复后通过） |
| 旧库缺号盘点/删除补标（pre-1308 离开缺号；守恒证明；损坏/混合不补标；幂等；回滚保留证据；AI 清扫补标；启动模块冷启动） | **通过**（独立测试 5/5 + host-m2 8/8 + 迁移/回滚/冷启动用例） |
| 旧库证据不足（636 之前离场、修复前 AI 清扫删除） | **保持 fail-closed**，不自动修复（见「残余风险」） |
| 独立副本重排（首序号 3 / 中间空洞导入 → 连续序号、floor=1、可读、再导出） | **通过**（独立端到端 2/2 + 既有导入套件） |
| 双端已读一致 / 双端引用一致（搜索、引用、收藏、AI 上下文随编辑/撤回收敛） | **通过**（host 已读/修订/搜索/引用/收藏/上下文套件 + client 套件；未做双真机 GUI 联调，见限制） |

详细映射见 [acceptance-matrix.md](acceptance-matrix.md)，需求→实现→测试追溯见
[traceability.md](traceability.md)，命令、输出摘要与缺陷时间线见
[evidence.md](evidence.md)。

## 独立验收测试（verify-m2 新增，均在本次提交内）

| 文件 | 覆盖 | 命令 |
| --- | --- | --- |
| `packages/jingyu_client_kit/test/m2_revision_before_row_test.dart` | stream 撤回/编辑先于原文；同步页修订超出扫描上界；重启；旧修订不复活 | `cd packages\jingyu_client_kit; flutter test --timeout 120s test/m2_revision_before_row_test.dart` |
| `packages/jingyu_client_kit/test/m2_sync_checkpoint_test.dart` | 页+修订+双游标+账号已读一次检查点；写失败零副作用；待合并修订跨重启；撤回终态 | `cd packages\jingyu_client_kit; flutter test --timeout 120s test/m2_sync_checkpoint_test.dart` |
| `apps/client_flutter/test/m2_stream_recall_and_read_test.dart` | 真实 WebSocket 流上撤回先于原文；同步页修订先于行；已读可见性 6 例（后台/隐藏选中/可见到达/隐藏到达/后台到达后恢复/未选中会话） | `cd apps\client_flutter; flutter test --timeout 120s test/m2_stream_recall_and_read_test.dart` |
| `apps/client_flutter/test/m2_gap_mix_runtime_test.dart` | 隐藏闪照 + 已证明删除同页；删除缺号与可见行同页；分页中途失败恢复；旧快照回补 + 修订已越过 | `cd apps\client_flutter; flutter test --timeout 120s test/m2_gap_mix_runtime_test.dart` |
| `apps/host/test/m2_gap_mix_test.dart` | 真实闪照 + 真实离开流程：P0-01 页、整页隐藏、混合缺号、首行缺号、尾部缺号（有/无标记）、隐藏不泄露 | `cd apps\host; dart test -r compact --timeout 120s test/m2_gap_mix_test.dart` |
| `apps/host/test/m2_legacy_gap_test.dart` | 真实 pre-1308 建库 + 真实 `purge` → 升级 1309 → 当前版本：盘点补标、幂等、损坏/混合不补标、全部消息均属离开者、AI 清扫删除留标记 | `cd apps\host; dart test -r compact --timeout 120s test/m2_legacy_gap_test.dart` |
| `apps/host/test/m2_independent_copy_test.dart` | 真实导出→真实导入→真实差集→再次导出：首序号 3 后缀、离开删除空洞、导入后新消息单调 | `cd apps\host; dart test -r compact --timeout 120s test/m2_independent_copy_test.dart` |

## 实现提交（用于复核）

- Client（`client-m2`）：`27dad1a7` fix(sync): atomic page+revision checkpoint, durable pending
  revisions, visible-only read (M2)；`22dd1e6c` style(client): dart format touched M2 files;
  make voice playback fixture open a visible chat。
- Host（`host-m2`）：`3a3e4e93` fix(messages): inventory and backfill legacy sequence gaps,
  record AI-departure deletions (M2)；`38015df2` test(messages): cover startup gap-inventory
  module cold boot and single audit（含启动模块审计去重）。
- 独立验收文档与 `m2_*.dart`：`c9196b66`（verify-m2）及本目录后续补充提交。
- 缺号守恒规则原文：[host-legacy-gap-rule.md](host-legacy-gap-rule.md)（由 host-m2 提供，
  与 `apps/host/lib/src/messages/message_seq_gap_rule.md` 内容一致）。

## 复现命令（完整回归）

```powershell
# host：M2 + 跨单元（修订/缺号/已读/导入导出/搜索/引用/收藏/M1 分发/流）
cd repo\apps\host
dart test -r compact --timeout 120s `
  test/message_revision_sync_test.dart test/message_seq_deletions_test.dart `
  test/message_read_state_test.dart test/message_ack_boundary_test.dart `
  test/sqlite_import_sink_test.dart test/chat_history_export_source_test.dart `
  test/message_edit_test.dart test/message_recall_test.dart test/flash_photo_test.dart `
  test/message_search_test.dart test/content_references_test.dart `
  test/content_ref_backfill_test.dart test/content_visibility_http_test.dart `
  test/favorites_test.dart test/accepted_message_dispatcher_test.dart `
  test/stream_hub_test.dart test/export_import_test.dart `
  test/m2_legacy_gap_test.dart test/m2_gap_mix_test.dart `
  test/m2_independent_copy_test.dart test/message_legacy_gap_backfill_test.dart

# client kit：M2 + 回归
cd repo\packages\jingyu_client_kit
flutter test --timeout 120s `
  test/client_kit_test.dart test/shell_controller_test.dart `
  test/message_edit_recall_revision_test.dart test/shell_read_state_test.dart `
  test/shell_pending_revision_test.dart test/m2_revision_before_row_test.dart `
  test/m2_sync_checkpoint_test.dart test/local_search_index_test.dart `
  test/local_message_cache_test.dart

# client app：运行时 M2 + 回归
cd repo\apps\client_flutter
flutter test --timeout 120s `
  test/runtime_read_state_test.dart test/runtime_unread_test.dart `
  test/runtime_sync_page_atomicity_test.dart test/runtime_revision_before_row_test.dart `
  test/runtime_read_visibility_test.dart test/chat_route_visibility_test.dart `
  test/network_test.dart test/runtime_flash_photo_test.dart `
  test/runtime_joined_group_sync_test.dart test/runtime_message_operations_test.dart `
  test/runtime_message_favorite_test.dart test/m2_gap_mix_runtime_test.dart `
  test/m2_stream_recall_and_read_test.dart
```

## 残余风险与限制（诚实声明）

1. **无法证明的旧缺号不修复**：证据只存在于 636（删除水位/墓碑）之后的离开流程。636
   之前离场、以及本次修复前 AI 处置清扫删除（未留墓碑）留下的历史空洞没有可核验证据，
   盘点记为 `unresolved`，差集与导出继续显式失败；不会猜测补标。
2. **守恒规则按会话整体 fail-closed**：同一会话里只要有一个无证据缺号，`T != |M|`，
   该会话的合法缺号也不补标（避免把损坏当删除）。修复该缺号后才能重新盘点（`repair`）。
3. **修订积压 >1000**：差集修订页按 `afterRevision` 升序、每页 1000 条，客户端按返回
   的最后修订推进；下界外修订已在 SQL 侧过滤（避免饿死可见修订）。超过 1000 条的
   积压需要多次同步完成，属有界最终一致，未改线协议。
4. **待合并修订上限**：每会话最多 256 条；超限时淘汰最小 seq 的非撤回条目，未到达的
   撤回永不淘汰。理论上 >256 条同行未到达的普通编辑可能被淘汰，之后依赖宿主当前
   状态页修正（可接受，但未做压力实测）。
5. **P2-05 性能量级**：已验证「整页一次快照写」（`writeAttempts` 断言）与崩溃原子性；
   未做 200/2000 条补拉的耗时/字节基准测量。
6. **双真机/双账号 GUI 联调未在本单元执行**：双端已读/引用一致由宿主接口测试
   （`message_read_state_test`、`message_revision_sync_test`、`search`/`content_refs`/
   `favorites`/`context_assembler` 套件）与客户端运行时/kit 测试（各自真实持久化、
   重启、乱序）组合证明；未跑两台模拟器端到端。
7. **撤回先于原文的 stream 场景**依赖客户端待合并修订（已测）与 M1 分发器「过期
   append 不发布」（`accepted_message_dispatcher` 的 `stale_revision`）；真实宿主上
   两者叠加，独立测试用真实运行时 + 真实 WebSocket 回环按乱序注入验证客户端侧。
8. **旧库补标触发点**：`LegacySeqGapBackfill.runAndCutover()` 已由独立测试验证；默认宿主
   启动模块 `MessageSeqGapUpgradeModule` 的冷启动（升级后的旧库文件 → 自动补标 + 一次审计 →
   重启幂等）由 `message_legacy_gap_backfill_test.dart`「启动模块冷启动…」覆盖，装配顺序由
   `default_assembly_order_test` 覆盖；未做完整宿主进程二进制 + 旧库文件的独立脚本演练。
9. **完整宿主全量测试**：本单元只跑与 M2/交叉单元相关的套件（见 evidence.md）；host-m2 报告
   全量套件中 `age_sqlite_operator_test`、`ai_stream_process_test` 两例为环境/既有失败，
   与本工单无关，未纳入本验收结论。
10. **既有已读用例的并行抖动**：client 定向 7 文件并行复跑中，既有
    `runtime_read_state_test.dart` 的「本地已读到头时回执失败，重连刷新仍补送且成功后不再重复」
    曾失败 1 次；单文件运行 6/6 通过，同一 7 文件集合第二次并行复跑 41/41 通过（含该用例），
    未复现为功能缺陷。该用例在 `27dad1a7` 中按「可见才推进已读」语义调整、`22dd1e6c`
    未改动其文件。M2 新增的 `m2_*` 用例与可见性用例稳定通过；此抖动属并行负载下的时序
    敏感，建议 CI 复跑确认，不作为 M2 功能失败。
