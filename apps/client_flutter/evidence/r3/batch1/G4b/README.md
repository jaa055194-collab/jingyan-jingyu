# R3/G4b · 绑定私聊回写与交付幂等 — 公开证据与验收说明

- 工单：`2990bf5ba6ce9ef790ef5d3bd37278b0` / `writeback-g4b-2990bf5ba6ce`（R3 排单 L130；D 主责）
- 基线：`main@5eaeaa5e4f2f76ebcff9ffb474211a018954984c`（G3b #446/#448、G3c #450/#452、G4a #449/#451、A1、M1 已合并）
- 排单：绑定会话写回、幂等与交付；跨代重连不二次发送、不重复计费，产物修改生成新版本。
- 工单补充：绑定私聊回写（真实新问题/最终答复/产物版本）、幂等键与去重、独立会话默认不写回、群/对外预览审批。1 PR（回写键/去重/重试 + 场景用例）。
- 开工前对齐：GPT大人 2026-12-18 20:55/20:56 回复（`gpt-reply-g4b.txt`，触发 `97aa0901`/`add5d5cd`）；公开层交付 = core 契约 + client 协调器/加密账本 + host 真实 SQLite/HTTP 写回与必要迁移 + 场景验收，私有 DSH 经驱动注入。
- 无正式 UI 改动：本单不改页面布局/视觉/交互，无 Before/After 截图项。

## 1. 交付结构

| 组 | 内容 | 主要落点 |
|---|---|---|
| 1 core | 写回事件/请求/回执、稳定业务键与 `clientMsgId`、产物版本与 `baseVersion`、预览审批、重试/未知先读回 | `packages/jingyu_core/lib/src/agent/official_writeback.dart`、`test/official_writeback_test.dart` |
| 2 host | 受权写回与回执查询 HTTP、真 SQLite 事务（M1 `origin: agent`）、A1 受权交付附件、问答配对、产物版本、历史重读、AgentBroker 普通写回单事务 | `apps/host/lib/src/composition/owner_direct_turns_{service,module}.dart`、`messages/attachments.dart`、`brain/owner_direct_history.dart`、`agent/agent_broker.dart`、`agent/agent_migrations.dart`、`packages/jingyu_protocol/lib/src/routes.dart` |
| 3 client | `OfficialTurnDriver` 驱动边界、加密回执/待同步队列、`OfficialTurnWritebackCoordinator` 接通 `commitTurn`、写回后更新 mapping/sourceMap、独立会话零写回、分享预览审批 | `apps/client_flutter/lib/features/official_agent/official_turn_*.dart`、`official_session_preparer.dart`、`official_history_source.dart`、`official_session_mapping.dart`、`official_runtime_client.dart`、`shell_app.dart` |
| 4 场景/证据 | 两页 RTF 周报 v1→v2 夹具、周报场景用例、验收对照、检查记录与待验清单 | `apps/client_flutter/evidence/r3/batch1/G4b/**`、`docs/r3/g4b/README.md` |

## 2. 周报夹具（真实可打开的两页 RTF）

`fixtures/` 下为两份可被 RTF 阅读器打开的周报文件（ASCII 控制字 + `\uN?` 中文转义，两页用 `\page` 分页）：

| 文件 | 页 | 内容 | 大小 | SHA-256 |
|---|---|---|---|---|
| `weekly-report-v1.rtf` | 第 1 页 | 项目周报（第一周）/ 本周概要 | 721 B | `3c45bf3882adb1fa342e4aebdff574abd34c9d7597e6b4fb10c447f48eb7c987` |
| `weekly-report-v1.rtf` | 第 2 页 | 下周计划（列表：周报导出 / 启动优化 / 回归测试） | — | — |
| `weekly-report-v2.rtf` | 第 1 页 | 同 v1 第 1 页 | 1339 B | `70d66f31676ffadec7a1887bbdd94c40c5b0cdde1c988b0bc59a2a84d1b9bc67` |
| `weekly-report-v2.rtf` | 第 2 页 | 下周计划（RTF 表格：任务 / 负责人 / 截止 三行） | — | — |

`fixtures/manifest.json` 记录名称、MIME（`application/rtf`）、大小与摘要；v2 第 2 页实际改为 RTF 表格（`\trowd\cellx...\intbl ... \cell ... \row`），两份文件内容与摘要不同。客户端周报场景测试直接读取这两个文件与 `manifest.json` 校验摘要/大小/分页/表格控制字；host 真 SQLite/HTTP 测试使用等价的两页 RTF 常量验证 v1→v2 保留旧版本与文件可读回。真实 DOCX/XLSX 生成与按产物 ID 二次修改由 D1/D2 提供，G6 补官方 DSH 与飞行模式完整联调。

**场景前后计数对照**：`scenario.json` 记录 host 真 SQLite/HTTP 与 client 周报场景各步骤前后的消息/分发/配对/产物版本/回执/来源记录/模型与工具调用计数（全部取自测试实跑断言），包括 v1→v2、重放、ACK 丢失读回、并发重复 POST、失败回滚与独立会话/审批围栏。

## 3. 验收对照

| 验收项（排单/GPT大人） | 公开测试/证据 | 结果 |
|---|---|---|
| 稳定业务键与 `clientMsgId`（不含 DSH 会话/代次）、同键同摘要复用、异摘要冲突、跨代稳定性、同文异 ID | `packages/jingyu_core/test/official_writeback_test.dart`（24 项：keys/digests、turn 校验、plan、预览审批、重试、回执、source records） | 通过 |
| 产物版本：v1 新建、v2 `baseVersion=1`、旧基础版本/同版本异内容拒绝、v1 保留 | core 同文件；`apps/host/test/official_agent_writeback_http_test.dart`「artifact versions advance with baseVersion checks and keep old rows」；client coordinator「artifact v2 with baseVersion=1 is accepted after v1; v1 is retained and history reuses」「stale baseVersion and same-version different content are rejected without network」 | 通过 |
| 绑定会话写回：真实新问题=主人文本、最终答复=AI 文本、产物=AI 文件（`MessageKind.file`）；同一事务提交 | `official_agent_writeback_http_test.dart`「a complete turn commits question, answer and AI-owned artifact atomically」；`official_turn_writeback_coordinator_test.dart`「a bound turn writes question+answer+artifact v1, records receipts/versions/ack and updates the mapping/sourceMap」 | 通过 |
| 幂等/重放：同键重放/换会话代次不二次发送、不新增消息/版本/回执；并发重复 POST 只落一套 | `official_agent_writeback_http_test.dart`「replay is idempotent across session generations and ACK loss reads back」「concurrent duplicate POSTs commit one set of rows and receipts」；client「replaying the same turn (same or other generation) returns the same receipts without extra transport or model/tool calls」「a restarted ledger still returns committed receipts without resubmitting」 | 通过 |
| 提交成功但 ACK 丢失：先按 `turnKey`/`operationKey` 读回原回执，不重复提交 | `official_agent_writeback_http_test.dart`（同 replay 用例的 GET 读回）；client「ACK lost after host commit: receipts are read back (per operation) and the turn is not resubmitted」；`official_turn_writeback_transport_test.dart`（真实 loopback HTTP + `HostConnection` 形状，3 项） | 通过 |
| 断网重连/瞬时失败：同键退避重试（2/8/18/32s，最多 5 次），不换键；耗尽/永久/冲突停止 | core 重试测试；client「transient failure backs off, then retryPending retries the SAME operation keys and completes」「five transient attempts then stop; permanent/conflict failures stop immediately」 | 通过 |
| 独立会话默认零写回；显式分享才交付 | core `planOfficialWriteback` standalone；client「an unknown/standalone session returns an empty receipt with zero transport, driver or ledger writes」 | 通过 |
| 撤权/换号/改卡/旧代：新写回拒绝（`revoked`/`stale_generation`），已提交回执只读回原回执；旧代 pending 不提交 | client「revoked binding rejects a new writeback; committed receipts replay as duplicate」「account swap …」「persona change …」「old generation: pending entries are never submitted; committed receipts still replay as duplicate」 | 通过 |
| 群/对外/独立分享预览审批：仅 owner 逐次批准（once/deny）、2 分钟 TTL、一次性、目标/内容/版本变化失效；拒批/过期/改目标/改内容零写回；无真实执行器明确不可用 | core 预览审批测试；client「deny, expired, changed target and changed content all write nothing」「owner once approval delivers privateShare exactly once; the approval cannot be reused」「a host-style privateShare answer keyed by the bound-chat business key is adopted under the share key」「group/external without an executor is unsupported with no write; an injected executor delivers once」 | 通过 |
| 「称呼/周报要求→官方界面生成→鲸言见文件→『第二页改表格』得新版本」 | client「seed + real RTF v1/v2 write-back: history carries real artifact id/version, re-prepare reuses and replays are free」使用 `fixtures/` 两页 RTF v1/v2 与 manifest：G3b 种子含称呼/周报要求 → 绑定轮次写回 v1（问题+答复+文件） → 由回执重建的鲸言历史轮次带真实 `weekly-report` v1/AI 副本附件 → `resolveTarget` 复用（`appendSeededEvents=0`、无新会话/代次） → 「第二页改表格」写回 v2（`baseVersion=1`，表格式 RTF）→ v1 保留；重放零新增调用；host 历史重读测试带真实 `artifactId/version` | 通过 |
| 问答配对与历史重读；不覆盖已有普通私聊问答；不触发第二次回复/生活动作 | `official_agent_writeback_http_test.dart`「history re-read includes the write-back turn and preserves existing Q&A」；三侧消息 `origin: agent`（`message_dispatch_jobs` 仅 index，无 observer）；不写 `owner_ai_direct_sources`；host 测试断言 observer/模型零触发 | 通过 |
| A1 受权交付：AI 名下附件副本（owner==sender==AI、同会话），owner 附件/`owner_files` 不直接挂 AI 消息；失败清理暂存 | `official_agent_writeback_http_test.dart`「owner attachment bytes are copied into an AI-owned delivered artifact」「failed artifact validation rolls back the whole turn and cleans staging」；`official_agent_writeback_attachment_test.dart`（3 项） | 通过 |
| `AgentBroker` 普通最终回答单事务修复（消息+`agent_runs` 终态/`final_message_id`+审计，`origin: agent`，`agent_<runId>` 幂等；重复/回滚） | `official_agent_writeback_broker_test.dart`（3 项）；既有 `agent_broker_test.dart` 等回归 | 通过 |
| 写回后再次 `prepareSession` 不重新导入同一问答 | client coordinator「the written-back turn in host history is reuse: no append, no new session/generation」与周报场景（真实 G3b `OfficialSessionCoordinator.resolveTarget` + 真实 preparer/mapping store） | 通过 |
| 既有 G3b/G4a/A1/M1 回归与架构门禁 | host 回归 17 文件 180 项；client `official_*` 521 项 + `shell_*` 71 项；`check_imports.py --fail-on-new` 0 new edges（106=106）；architecture unittest 10 OK | 通过 |

## 4. 实际执行的检查

环境：Windows x64；Dart 3.14.0；Flutter 3.50.0。host 本地运行 `dart test` 时因环境无法下载 GitHub 预编译 SQLite/onnxruntime 资产，临时使用 `pubspec.yaml` 的本机 `hooks.user_defines` 覆盖（`sqlite3` 系统 `winsqlite3` + 本机缓存 onnxruntime），**未提交**（`apps/host/pubspec.yaml`/lockfile 与基线一致）。

| 范围 | 命令 | 结果 |
|---|---|---|
| core 静态 | `cd packages/jingyu_core && dart analyze --fatal-infos` | No issues found |
| core 全量 | `dart test -r compact` | **383/383**（含新增 `official_writeback_test.dart` 24 项） |
| host 静态 | `cd apps/host && dart analyze --fatal-infos` | No issues found |
| host 新增 | `dart test test/official_agent_writeback_http_test.dart test/official_agent_writeback_attachment_test.dart test/official_agent_writeback_broker_test.dart` | **14/14**（http 8 + attachment 3 + broker 3） |
| host 回归 | 17 文件（`owner_direct_history_http_test`、`owner_direct_history_test`、`owner_reply_attempts_test`、`agent_broker_test`、`agent_recovery_test`、`agent_queue_test`、`agent_scheduled_delivery_test`、`agent_scheduled_claim_test`、`agent_scheduled_queue_test`、`default_assembly_order_test`、`host_models_assembly_test`、`host_test`、`b1_durable_task_test`、`content_references_test`、`owner_ai_reply_status_test`、`android_private_chat_test`、`android_private_chat_shared_history_test`） | **180/180** |
| client 静态 | `cd apps/client_flutter && flutter analyze --no-pub` | No issues found |
| client official 全量 | `flutter test --no-pub test/official_*_test.dart` | **521/521**；新增/更新：driver 4、store 9、writeback coordinator 20（含周报 RTF 场景）、transport 3、history source 8、preparer 32；G3b coordinator 28、mapping 12、wiring 10 |
| client shell | `flutter test --no-pub test/shell_*_test.dart` | **71/71** |
| client 独立复跑 | `flutter test --no-pub test/official_turn_driver_test.dart test/official_turn_writeback_store_test.dart test/official_turn_writeback_coordinator_test.dart test/official_turn_writeback_transport_test.dart test/official_history_source_test.dart test/official_session_preparer_test.dart` | **76/76** |
| 架构门禁 | `python tool/architecture/check_imports.py --repo-root . --policy tool/architecture/import_policy.json --baseline tool/architecture/import_baseline.json --fail-on-new`；`python -m unittest discover -s tool/architecture -p 'test_*.py'` | **0 new edges（106=106）**；10 tests OK |
| CI | PR 检查 | 见 PR 页面 |

## 5. 限制与待验（诚实边界）

1. **私有 DSH/官方页面不在公开仓**：官方 Web 输入框真实提交、私有驱动 `readCommittedTurns/lookupTurn/acknowledgeTurn` 真实事件与回执、产物读取由私有集成实现并注入 `OfficialTurnDriver`；公开层用测试驱动/假传输验证契约、真实持久化、SQLite 事务与场景，不把测试驱动当真实 DSH。默认 `UnavailableOfficialTurnDriver` 诚实失败；G2 只读页面状态不作为真实提交证据。
2. **真机/私有集成待验**：Android Keystore 跨进程恢复、ARM64 真机断网重连与换代、真实官方页面输入与产物展示、真实文档（DOCX/XLSX）二次修改、供应商实际用量/扣费对账；以 G6/真机结果为准。真实供应商扣费以可查询用量/供应商回执补验；公开层以消息/版本/回执/调用计数证明重放零新增。
3. **输入转交**：普通鲸言私聊新消息不自动转交 DSH（避免双 Agent 同时回答）；本单公开层不实现「显式把鲸言私聊消息交给 Agent」的输入通道（`OfficialTurnDriver.submitUserTurn` 默认明确不可用），保留驱动接口。
4. **群/对外投递**：复用 G4a 审批语义与预览数据，公开层验证预览审批、失效与「无真实执行器明确不可用」；真实群发/外发执行器不在本单。`privateShare` 到本人 AI 私聊经 host 路由交付；host 业务键按绑定私聊计算，客户端按内容把回执归并到分享业务键并持久化（`official_turn_writeback_transport_test.dart` 与 coordinator 用例覆盖）。
5. **产物格式**：公开夹具为两页 RTF 文本文件（v1 列表/v2 表格，摘要不同）；D1/D2 后续复用同一交付契约，真实文档引擎不在本单。
6. **`owner_ai_direct_sources` 不写入**：写回消息使用 `origin: agent`（仅 index，无 observer），不进入回复/记忆/便利贴等生活观察者；写回问答在历史中通过 `owner_reply_attempts` 配对、在来源表中通过写回回执/产物版本关联。若产品后续要求写回问答进入记忆，需另立工单并保持 `origin: agent` 的观察者隔离。
7. **B1 `prepareSession` journal 路径**：复用保证落在 G3b mapping/sourceMap（`OfficialSessionCoordinator.resolveTarget`/`prepare`，应用实际路径）而非 `OfficialSessionPreparer.prepareSession` 的导入 journal；后者未被写回更新（需整个新 selection 的 seed 摘要，写回层不持有）。B1 `commitTurn` 已接通写回；未注入时保持 `unsupported_capability`。
8. **实际页面/宿主集成**：客户端与 host 分别用真实持久化/真实 SQLite+HTTP 验证；未在公开环境跑「真实 host 服务器 + 客户端 transport」端到端（transport 用真实 HTTP loopback 按 host 响应形状验证，host 用真实 HTTP 验证；契约字段逐项对齐）。真机/集成包补验。

## 6. 复验命令

```powershell
# core
cd packages/jingyu_core
dart analyze --fatal-infos
dart test -r compact

# host（无网络下载原生资产时，本地临时在 apps/host/pubspec.yaml 加 hooks.user_defines，
# 跑完恢复 pubspec.yaml；不要提交）
cd apps/host
dart analyze --fatal-infos
dart test test/official_agent_writeback_http_test.dart test/official_agent_writeback_attachment_test.dart test/official_agent_writeback_broker_test.dart -r compact
dart test test/owner_direct_history_http_test.dart test/owner_direct_history_test.dart test/owner_reply_attempts_test.dart test/agent_broker_test.dart test/agent_recovery_test.dart test/agent_queue_test.dart test/agent_scheduled_delivery_test.dart test/agent_scheduled_claim_test.dart test/agent_scheduled_queue_test.dart test/default_assembly_order_test.dart test/host_models_assembly_test.dart test/host_test.dart test/b1_durable_task_test.dart test/content_references_test.dart test/owner_ai_reply_status_test.dart test/android_private_chat_test.dart test/android_private_chat_shared_history_test.dart -r compact

# client
cd apps/client_flutter
flutter analyze --no-pub
flutter test --no-pub test/official_turn_driver_test.dart test/official_turn_writeback_store_test.dart test/official_turn_writeback_coordinator_test.dart test/official_turn_writeback_transport_test.dart test/official_history_source_test.dart test/official_session_preparer_test.dart -r compact
flutter test --no-pub test/official_*_test.dart -r compact

# 架构门禁
python tool/architecture/check_imports.py --repo-root . --policy tool/architecture/import_policy.json --baseline tool/architecture/import_baseline.json --fail-on-new
python -m unittest discover -s tool/architecture -p 'test_*.py'
```
