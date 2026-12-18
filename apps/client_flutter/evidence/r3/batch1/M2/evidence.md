# R3/M2 验证证据：命令、输出、缺陷复现与复验

验证者：`verify-m2`（独立于实现方）。环境：Windows + dart/flutter on PATH；
分支 `agent/cursor-m2-d952f2dacbb8`（起点 `be32e1a7`）。
客户端修复提交：`27dad1a7`（逻辑）+ `22dd1e6c`（格式化/可见性测试夹具调整）。
宿主修复提交：`3a3e4e93`（旧缺号盘点/补标、AI 清扫补标、尾部 fail-closed、修订下界进查询）
+ `38015df2`（启动模块审计去重 + 冷启动测试）。独立验收提交：`c9196b66` + 本文件所在补充提交。

## 1. 独立复现（修复前，基线 `be32e1a7` + 前置修复）

### D1 撤回/编辑早于原文 — kit（修复前 4/4 失败）

```
cd repo\packages\jingyu_client_kit
flutter test --timeout 120s test/m2_revision_before_row_test.dart
```

输出（修复前）：

```
00:00 +0 -1: stream recall before the original row keeps the recall terminal [E]
  Expected: {'recalled': true}
    Actual: {'text': '2'}
  先到的撤回不能在原文到达时丢成旧正文
00:00 +0 -2: recall before the original row survives a restart [E]  (同样 {'text':'2'})
00:00 +0 -3: sync revision for a row beyond the page bound is not skipped [E]
  Expected: {'recalled': true}  Actual: {'text': '3'}
  修订游标已越过，afterRevision 增量补不回被丢弃的撤回
00:00 +0 -4: edit revision before the original row is not lost either [E]
  Expected: {'text': 'edited'}  Actual: {'text': '2'}
00:00 +0 -4: Some tests failed.
```

代码定位（修复前）：`shell_controller.dart` `applyMessageRevisions` 中
`if (index == null) continue;` 丢弃未知 seq，随后仍推进 `_revisions`；`runtime.dart`
`applyRevisions` 回调对全部行取 `max(revision)`；`_applyStreamRevision` 对未知 seq 直接忽略。

### D2 已读推进未受可见性约束（修复前）

`runtime.dart`（修复前 5667-5741）：`selectConversation` 无条件 `unawaited(_markConversationRead(id))`，
`_markConversationRead` 只检查 `authenticated/locked/_switching/_sessionRejected`，不检查
`_voiceFlutterResumed` 或 `_chatVisible`；`_syncVisibleConversation` 只拉取不标记。
修复后 `m2_stream_recall_and_read_test.dart` 的 6 个可见性用例全部通过。

### D3 页与修订两次落盘（修复前）

`host_connection.dart`（修复前 696-739）：先 `await applyPage(...)`（一次快照），再
`await applyRevisions(...)`（另一次快照）；修订游标只在第二次推进。修复后 `SyncPage` 一次
交给 `applySyncPage`。

### D4 旧库缺号（修复前）

`messages_module.dart:1850-1860` 对没有删除记录的缺号返回
`500 internal / message sequence gap`；`chat_history_export_source.dart:236-248` 按坏页失败。
pre-1308 的真实 `purge` 只写 636 水位/墓碑，`message_seq_deletions`（1308 新增）在升级后为空，
全仓没有任何旧缺号盘点入口。`m2_legacy_gap_test.dart` 中 `before['json']['error'] == 'internal'`
断言即为该复现的固化。

## 2. 修复后复验（当前 worktree）

### host：M2 + 跨单元（195 passed）

```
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
```

结果：`01:52 +195: All tests passed!`（exit 0）。

其中独立测试的关键输出：

```
m2_legacy_gap_test.dart（最终 5 例；最初 4 例时同一结论）:
  legacy gap reconcile: {inventory: {proven: {conversations: 1, gaps: 3, marked: 3,
    unexplained: 0, backfilled: 3}}, unresolved: [],
    upgrade: {status: verified, readVersion: 2, writeVersion: 2, processed: 1,
    batchCount: 1, errorCount: 0, lastErrorCode: null,
    verificationDigest: c85b3e659d772be2536950e378e00e204520d065ffeb5ba3ab4c5ca734745ddb}}
  mixed-case markers: {}                       # 损坏缺号所在会话不补标（守恒不成立）
  ai purge markers: {2, 4}                     # AI 清扫删除同样留下删除标记
  保留群全部消息都属于离开者：补标 {1,2,3}，同步 200 空页，导出成功且无保留行
  +5: All tests passed!

m2_gap_mix_test.dart（7 个用例）：
  P0-01（seqs [3,4]、nextAfterSeq 4、无 deletedSeqs）
  整页隐藏（seqs [4]、nextAfterSeq 4、hasMore false）
  隐藏闪照与离开删除同页（[1,5]、nextAfterSeq 5、deletedSeqs [3]；跨页 limit=1 同规则）
  首行即缺号 + 多条缺口（[4,6]、deletedSeqs [2,5]）
  尾部缺号（有标记继续同步并下发 [3,4,5]；无标记 500）
  隐藏闪照混合的无证据缺号仍 500
  +7: All tests passed!

m2_independent_copy_test.dart（2 个用例，真实导出→导入→差集→再导出）：
  首序号 3 后缀导出 → 导入 [1,2,3]、floor=1、重启同步 200、无缺口字段、
    新消息 seq 4、再次导出 [1,2,3,4]
  [1,3,4,5] 导出 → 导入 [1,2,3,4]，同步无需删除标记，再导出 [1,2,3,4]
  +2: All tests passed!
```

### host：提交后最终定向复跑（61 passed，9 文件）

在 host-m2 提交 `3a3e4e93` + 后续审计去重/冷启动改动、verify-m2 新增第 5 个旧库用例之后：

```
cd repo\apps\host
dart test -r compact --timeout 120s `
  test/m2_legacy_gap_test.dart test/m2_gap_mix_test.dart `
  test/m2_independent_copy_test.dart test/message_legacy_gap_backfill_test.dart `
  test/message_seq_deletions_test.dart test/message_revision_sync_test.dart `
  test/message_read_state_test.dart test/flash_photo_test.dart `
  test/default_assembly_order_test.dart
```

结果：`01:14 +61: All tests passed!`（exit 0）。其中
`message_legacy_gap_backfill_test.dart` 8 例（含「启动模块冷启动：自动盘点补标并写一次审计，
重启幂等」、「回滚只回退升级状态，已证明的删除标记与盘点保留」、「显式 repair 重盘点…」、
「有界批次可中断续跑」）。

### host：补充交叉回归（81 passed，10 文件）

```
cd repo\apps\host
dart test -r compact --timeout 120s `
  test/sqlite_message_store_test.dart test/context_assembler_test.dart `
  test/accepted_message_fanout_test.dart test/message_dispatch_transaction_test.dart `
  test/lifecycle_import_sqlite_test.dart test/default_host_chat_export_test.dart `
  test/attachment_export_import_test.dart test/default_assembly_order_test.dart `
  test/host_models_assembly_test.dart test/b1_durable_task_test.dart
```

结果：`06:47 +81: All tests passed!`（exit 0）。

### client kit：M2 + 回归（127 passed）

```
cd repo\packages\jingyu_client_kit
flutter test --timeout 120s `
  test/client_kit_test.dart test/shell_controller_test.dart `
  test/message_edit_recall_revision_test.dart test/shell_read_state_test.dart `
  test/shell_pending_revision_test.dart test/m2_revision_before_row_test.dart `
  test/m2_sync_checkpoint_test.dart test/local_search_index_test.dart `
  test/local_message_cache_test.dart
```

结果：`00:41 +127: All tests passed!`（exit 0）。
其中 `m2_revision_before_row_test.dart` 4 例、`m2_sync_checkpoint_test.dart` 5 例
（含 `writeAttempts == init+1` 与失败零副作用断言）全部通过。

### client app：运行时 M2 + 回归（101 passed）

```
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

结果：`02:48 +101: All tests passed!`（exit 0）。
其中 `m2_stream_recall_and_read_test.dart` 8 例（撤回早于原文 2 例 + 已读可见性 6 例）、
`m2_gap_mix_runtime_test.dart` 4 例全部通过。

### 提交后最终定向复跑（kit 39 passed；client 见下）

在 client 提交 `27dad1a7` + `22dd1e6c`、host 提交 `3a3e4e93` + `38015df2` 之后：

```
cd repo\packages\jingyu_client_kit
flutter test --timeout 120s `
  test/m2_revision_before_row_test.dart test/m2_sync_checkpoint_test.dart `
  test/shell_pending_revision_test.dart test/message_edit_recall_revision_test.dart `
  test/shell_read_state_test.dart
# 结果：00:04 +39: All tests passed!（exit 0）

cd repo\apps\client_flutter
flutter test --timeout 120s `
  test/m2_stream_recall_and_read_test.dart test/m2_gap_mix_runtime_test.dart `
  test/runtime_read_visibility_test.dart test/runtime_revision_before_row_test.dart `
  test/runtime_sync_page_atomicity_test.dart test/runtime_read_state_test.dart `
  test/runtime_unread_test.dart
# 结果见本节末尾的「最终复跑结果」。
```

**最终复跑结果**（client `27dad1a7` + `22dd1e6c`；host `3a3e4e93` + `38015df2`）：

- host 定向 9 文件：**61 passed**（见上）；补充交叉回归 10 文件：**81 passed**。
- kit 定向 5 文件：**39 passed**。
- client 定向 7 文件并行复跑：首次 **40 passed / 1 failed**。失败的是既有
  `runtime_read_state_test.dart`「本地已读到头时回执失败，重连刷新仍补送且成功后不再重复」
  （该用例在 `27dad1a7` 中按「可见才推进已读」语义调整；`22dd1e6c` 未改动该文件）。
  失败输出只保留了尾部，未捕获具体断言；**单文件单独复跑 6/6 通过**；随后同一 7 文件集合
  再次并行复跑 **41/41 全部通过**（含该用例）。判断为并行高负载下的偶发时序抖动，未复现为
  功能缺陷；已在 README「残余风险 10」标注，建议 CI 复跑确认。
- 更宽 13 文件 client 回归（`22dd1e6c` 之前、逻辑等价）：**101 passed**（见上）。
- 结论：M2 独立 `m2_*` 用例、可见性/撤回/旧缺号用例稳定通过；既有 `runtime_read_state_test`
  在并行多文件高负载下出现过 1 次时序抖动，单文件稳定。已在 README「残余风险 10」与最终
  报告里如实标注，建议 CI 重点观察该用例；不将其当作 M2 功能失败。
- 未在本地执行、留给 CI/后续：完整宿主全量套件（host-m2 报告 `age_sqlite_operator_test`、
  `ai_stream_process_test` 两例为环境/既有失败）、双模拟器 GUI 端到端、P2-05 性能基准、
  合并后主干上的全量回归。

### 静态检查与格式化（CI fatal-infos 对齐）

```
cd repo\apps\host
dart analyze --fatal-infos test/m2_legacy_gap_test.dart test/m2_gap_mix_test.dart `
  test/m2_independent_copy_test.dart
# 结果：No issues found!

cd repo\packages\jingyu_client_kit
flutter analyze test/m2_revision_before_row_test.dart test/m2_sync_checkpoint_test.dart
# 结果：No issues found!

cd repo\apps\client_flutter
flutter analyze test/m2_gap_mix_runtime_test.dart test/m2_stream_recall_and_read_test.dart
# 结果：No issues found!
```

为对齐 `--fatal-infos`：`m2_legacy_gap_test.dart` 把 `main()` 内的局部辅助函数去掉前导下划线
（`openDb/seedAccount/seedGroup/storeFor/appendText/legacyDatabase/moduleFor/syncPage/`
`exportAccount/markersOf/runBackfill`）、移除两处多余 import；`m2_independent_copy_test.dart`
删除未使用的局部变量。全部 7 个 `m2_*.dart` 已 `dart format`，随后复跑：
host 独立 m2 三文件 **14/14**、kit m2 两文件 **9/9**、client m2 两文件 **12/12** 通过。

## 3. 独立测试自身的修正记录（避免把夹具错误当缺陷）

首次运行 `m2_gap_mix_runtime_test.dart` 有 3 例失败，经复核均为**测试假设错误**而非客户端缺陷：

1. 「只有删除序号的页…」：页 `hasMore=false` 却期望再请求一次并出现第 4 行。真实宿主只在
   有可见行/扫描上界时给出删除序号，无后续页时客户端正确地停止。已改为「删除序号与后续
   可见行同页」并断言请求序列 `[0,1]`（重启后 `[0,1,4]`）。
2. 「分页中途失败…」：`hasMore=false` 的最后一页之后不应再有请求，期望由 `[0,1,1,3]` 改为
   `[0,1,1]`。
3. 「旧快照…」：初版把 `revision: 5` 放在消息行上而没有 `revisions` 数组，修订游标理应为 0。
   已改为页内携带 `revisions: [recall(rev 5)]`，使快照修订游标确实为 5，再删掉该行验证回补。

`m2_legacy_gap_test.dart` 初次有 2 例夹具错误（把已离开成员的消息当“无证据损坏”删掉、
AI 账号违反 `account.kind` CHECK），已改为删除仍存活且无证据的 `seq 3`、直接插入合法 AI 账号。
**没有任何断言被削弱**：损坏缺号仍必须失败、缺号仍不得被补标。

## 4. 覆盖不到/边界

- 未运行双模拟器端到端；未做 P2-05 性能基准；未做完整宿主冷启动 + 旧库文件的脚本化演练。
- 待合并修订上限 256/会话的淘汰路径未做压力实测（撤回永不淘汰由实现与测试保证）。
- 宿主 `LegacySeqGapBackfill` 的服务级验证充分；启动模块由装配测试覆盖，未做真实旧库文件的
  启动期 e2e。
