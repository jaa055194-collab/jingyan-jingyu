# R3/G3b · 历史种子、关联、换代与展示 — 公开证据与验收说明

- 工单：`history-g3b-bbdc9cfa9643`（R3 排单 G3b；来源 trigger `f956ae384b5eefe47b11e4f4240e5229`）
- 基线：`main@67150695726d838a6c96c7216ee3dca58e4d5a27`（G2 #438、G3a #441/#442、M2 #443/#444 已合并）
- 排单：L167–L170 `历史种子、映射、增量与换代；导入中断可补关联，撤权后旧代立即失效`；L75 最长链 G2→G3a→G3b→G3c；L513 换代快照原子切映射。
- 开工前对齐：GPT大人 2026-12-18 15:32 回复（trigger `45e59e5d`），口径如下：
  - “Host 桥”指**手机本机 DSH Host**；公开仓库交付历史准备/映射/换代与 Android 驱动调用，私有 DSH 驱动注入真实 `validateSessionLog → sessionData.create(seed) → agents.createFromData → workspace.attachSession` 与会话持久化；**不在服务器新增 Agent 会话创建 API**。
  - 沿用 B1 `TurnExchange.prepareSession(binding, cutoff, revision) -> SessionReceipt(sessionId, generation, expectedBoundary)`；G3b 实现 `prepareSession`，`commitTurn` 保留显式不可用（`unsupported_capability`，G4b 接入）。
  - 拆 2 个 stacked PR：**G3b-1 Host 桥与历史准备**（来源选择/完整轮次配对/种子转换/B1 准备接口/驱动注入/导入日志/同 ID 恢复）与 **G3b-2 映射与换代**（本机映射/双游标增量与换代/G3a 撤权/G2 真实边界接线/重入与 120 轮翻页展示）。
  - 撤权权威为 **G3a 本地授权账本 `authGeneration`**；`runtimeGeneration` 管 G1 运行实例，`sessionGeneration` 管 G3b 历史映射，`pageGeneration/requestId` 管 G2 页面回调。
- 无用户可见 UI 改动（不修改正式页面视觉/交互）；因此没有 Before/After 截图。G3b 的展示验收由公开分页模型 + WebView fixture / 私有官方页面补证，见下。

## 1. 交付结构

| 交付件 | 分支 | 内容 |
|---|---|---|
| PR 1/2 | `agent/r3-g3b-host-import/history-g3b-bbdc9cfa9643` | Host 只读完整历史接口、core 历史选择/种子/校验、客户端历史源与准备协调器、Android 会话驱动通道/围栏、导入日志与同 ID 恢复 |
| PR 2/2 | `agent/r3-g3b-sync/history-g3b-bbdc9cfa9643`（stacked on PR1） | 核心换代规则与 120 轮分页、账号隔离加密映射/来源表、增量/换代与撤权围栏、G2/G3a 真实 `SessionReceipt` 边界接线、重入与分页展示/证据 |

## 2. PR 1/2 — Host 桥与历史准备

### 2.1 生产改动

| 文件 | 职责 |
|---|---|
| `packages/jingyu_core/lib/src/agent/official_history_seed.dart` | 纯 Dart 历史种子契约：完整轮次配对（仅显式 `replyToMessageId`，不猜相邻消息）、来源 ID 去重（同 ID 保留最新修订；同文异 ID 各保留一次）、排除撤回/删除/隐藏/空消息/越界/外部发言者、产物引用（可访问状态/版本/受权引用）、种子元数据与受保护空系统头、`turn/start → step/start → message/surface/op → step/end → turn/end` 连续编号事件、`validateOfficialHistorySeed`、来源 ID/投影辅助。`expectedBoundary = events.length`（排他末端；空会话 0）。 |
| `packages/jingyu_core/lib/official_session.dart` | G3b 独立库导出（不混入 T1/G3a 默认导入面）。 |
| `packages/jingyu_protocol/lib/src/routes.dart` | `Routes.ownerDirectHistory = '/api/v1/ai-profiles/{aiId}/owner-direct-history'`（纯增量）。 |
| `apps/host/lib/src/brain/owner_direct_history.dart` | 新增 `loadPageInTx`/公开 `OwnerDirectHistoryArtifact/Turn/Page`：与既有短上下文同配对规则，SQL 侧过滤完整有效轮次，`turnSeq` 倒序分页，A1 统一裁决产物（`available/unavailable`，保留不可用条目与安全 reason），既有 `loadInTx` 行为/预算不变。 |
| `apps/host/lib/src/brain/owner_ai_reply_status_module.dart` | 挂载 `GET owner-direct-history`：同事务实时凭据复验 + 活跃 owner-AI grant（撤权/换人/异 AI → 404），严格 `beforeSeq`/`cutoffSeq`/`limit` 校验，冻结快照，只读无写入；既有 `owner-reply` 路由不变。 |
| `apps/host/lib/src/references/content_references.dart` | 仅公开既有 `messageAttachmentSlot='attachment'` 常量（值不变），让只读历史查询复用 A1 裁决。 |
| `apps/host/lib/src/composition/brain_modules.dart`、`apps/host/lib/jingyu_host.dart` | 把 `OwnerDirectHistory`（带 `conversation.references`）注入路由模块；无迁移/新表。 |
| `apps/client_flutter/lib/features/official_agent/official_history_source.dart` | `OfficialHistorySource`、`HostOfficialHistorySource`（逐页读取 `owner-direct-history`，验证快照/身份不漂移，映射来源行并调用 core 选择）、`RuntimeOfficialHistorySource`（同一已认证/解锁/在线会话与 owner 复核，离线/陈旧 fail-closed）。 |
| `apps/client_flutter/lib/features/official_agent/official_session_driver.dart` | `OfficialSessionDriver` 契约（`inspectSession`/`createSeededSession`/`attachSession`/`retireSession`/可选 `appendSeededEvents`，每次携带 `account`/`authGeneration`/`sessionGeneration`）、严格回执模型、`UnavailableOfficialSessionDriver` 诚实失败（不假装创建/持久化）。 |
| `apps/client_flutter/lib/features/official_agent/official_session_preparer.dart` | `OfficialSessionPreparer implements TurnExchange`：预分配 sessionId + 导入日志先落盘 → inspect → createSeededSession → 读回验证持久化 → attachSession（校验 workspace/list/follow/firstScreen）→ 发布唯一映射 → journal published；支持未知 create 结果读回、attach 失败同 ID 补关联、未落盘 `persist_failed` 重试、发布失败原地恢复、取消、冲突保护；`prepareSession(binding,cutoff,revision)` 返回真实 `SessionReceipt`；`commitTurn` 抛 `unsupported_capability`；`retire` 退役旧代。日志/来源表复用账号隔离 `ClientPersistence`（`officialAgentSessionJournal`），绝不写消息正文/人格文本。 |
| `apps/client_flutter/lib/features/official_agent/official_session_channel.dart` | `jingyu/official_runtime` 上 `inspectSession`/`createSeededSession`/`attachSession`/`retireSession`/`appendSeededEvents` 的严格编解码；种子只作为 JSON 字符串经私有通道传输；未知/畸形回执与传输错误降级为诚实失败，不假装成功。 |
| `apps/client_flutter/lib/features/official_agent/official_runtime_client.dart` | 暴露 `sessionDriver`（复用同一通道 invoker）。 |
| Android `official/OfficialSessionModels.kt` | 纯 JVM 会话模型/回执/参数严格解码；`OfficialSessionNativeDriver` 契约（默认全部诚实失败/不可用）。 |
| Android `official/OfficialRuntimeModels.kt`、`OfficialRuntimeHost.kt` | `OfficialRuntimeDriver` 扩展 `OfficialSessionNativeDriver`；`SwitchableOfficialRuntimeDriver` 委托到注入的私有驱动。 |
| Android `official/OfficialRuntimeCoordinator.kt` | 会话操作串行 actor：RUNNING+账号+authGeneration 高水位/已撤权代次+已退役 sessionId 围栏；`inspect/create/attach/append` 迟到回调（停服/撤权/绑定撤销后）拒绝为 `engine_not_running`/`stale_generation`；`retire` 允许在引擎同账号运行时清理并幂等；驱动异常归一为 `runtime_unavailable`。 |
| Android `official/OfficialRuntimeChannel.kt` | 暴露 5 个会话方法，结构错误 `bad_args`，语义拒绝以稳定 reason 回执返回（不泄露种子/异常文本）。 |

### 2.2 公开验收对照（PR 1/2）

| 验收点（排单/GPT） | 公开测试 | 结果 |
|---|---|---|
| 完整轮次配对、缺配对排除、空消息排除、同文异 ID 各保留、同 ID 去重最新修订、撤回/删除/隐藏/外部发言者排除、截止排他、群发言者保留与隔离、时间未知保持 null、产物按消息归属与不可用状态、可见下界过滤 | `packages/jingyu_core/test/official_history_seed_test.dart`（18） | 通过 |
| 种子事件连续编号、完整 turn/step 结构、空系统头、空历史 boundary=0、工具调用/结果必须成对且不执行、非连续/缺结构/未配对工具拒绝、用户/助手产物各自 surface 归属校验、来源 ID 与 G3a 投影一致（同 ID 去重依据） | 同上 | 通过 |
| Host 真实 SQLite/HTTP：完整轮次、AI 名、首末轮、120 轮 50/50/20 分页与冻结快照、同文异 ID、编辑/撤回省略、未配对/空/墓碑省略、A1 产物可用/不可用、鉴权/归属/参数/撤权 404 与重开恢复、空历史 | `apps/host/test/owner_direct_history_http_test.dart`（7，真实 `buildHost`+SQLite+HTTP，fixture 仅用于公开路由无法直接产生的负例） | 通过 |
| 客户端历史源逐页读取稳定快照、`cutoffSeq/beforeSeq` 语义、同文异 ID、产物版本/可访问性映射、快照漂移（含 grantRevision/firstVisibleSeq 漂移）/分页不前进/畸形响应/非 UTC 偏移时间/异物归属产物拒绝、owner/AI/会话不符返回 null、空历史 boundary=0 | `apps/client_flutter/test/official_history_source_test.dart`（7） | 通过 |
| 准备顺序（journal 先落盘→inspect→create→读回→attach→发布）、attach 失败同 ID 补关联不重复创建、create 结果未知读回、未完成落盘 `persist_failed` 同预分配 ID 重试、发布失败原地恢复不重建/不重挂、**attach 成功但检查点未落盘的崩溃窗口重试不重复 attach**、取消不触驱动、会话冲突不覆盖、**缺失校验字段不再 fail-open**、**retired 终态不可复活**、**retire 失败后重建保留 pendingRetires 并按旧目标补退役**、**同一 cutoff/revision 下 selection 改变必须换新代**、**带 workspaceId 的日志经 B1 `prepareSession` 幂等复用/同 ID 续挂**、**并发 journal 写不丢更新**、旧代/已退役/越权绑定拒绝、B1 `SessionReceipt`/`commitTurn` 不可用、来源变化新代、真实 `ClientPersistence` 适配器日志往返/损坏拒绝 | `apps/client_flutter/test/official_session_preparer_test.dart`（31） | 通过 |
| 通道令牌：参数与回执、种子 JSON/摘要/计数传递、未知 reason 归一、畸形/缺失回执/通道异常不伪成功 | `apps/client_flutter/test/official_session_channel_test.dart`（4） | 通过 |
| Android JVM：会话操作参数/回执、未运行/错账号/非法种子/退役 ID 栅栏、迟到 create/inspect 回调拒绝、**无绑定记录的定向撤权也推进围栏并拒绝后续会话操作/回调**、驱动异常与未知 reason 归一、append 不支持诚实返回、通道参数严格解码 | `apps/client_flutter/android/app/src/test/kotlin/com/jingyu/client_flutter/official/OfficialSessionImportTest.kt`（8） | 通过 |
| 既有回归：core 5 文件 157 + 新增 18 = 175；client official 既有 10 文件 272 + PR1 新 40；host 既有受影响 8 文件 69；JVM 既有 140 + 新增 8 | 见 §4 | 通过 |
| 独立只读评审（`notes/pr1-review.md`，已归档到 `data/pr1-review.md`） | F1/F2/F3/F4/F5/F6a/F7/F8/F9/F10/F12 修复并补测；F11（跨页墓碑快照一致性）与 F6b（仅文本完整轮次 + 文本消息引用的产物）如实列为限制/待验 | 已修复/已披露 |

### 2.3 中断/同 ID 恢复状态机（公开语义）

```text
preparing（先落盘 sessionId；崩溃无副作用）
  ├─ inspect: 已存在且完整（同 seed 摘要/事件数）→ 不再 create
  ├─ inspect: 缺失/不完整 → createSeededSession(同 sessionId, seed)
  │     ├─ 回执未知/被拒 → 先 inspect 读回；完整则继续，否则失败并可重试
  │     └─ 回执 accepted+persisted → 仍再 inspect 读回核对（防 create 返回但未 flush）
  ├─ persisted（落盘检查点）
  ├─ attachSession(同 sessionId) → 校验 workspace/list/follow/firstScreen
  │     └─ 失败保留 persisted；重试先 inspect 完整日志 → 同 ID 补关联，不再 create
  ├─ attached（发布映射前落盘）
  └─ published（终态；同绑定/同快照幂等返回 receipt）
```

- `expectedBoundary` = 已验证导入的 DSH 日志排他末端（种子事件数）；空会话 0；G2 侧按 `evaluateOfficialUiReadiness` 校验。
- 导入中断与 attach 失败同 ID 补关联：`official_session_preparer_test.dart` 的 attach 失败/创建未知/未 flush/发布失败/取消/冲突用例。
- “导入过程零工具执行”：种子构建/校验从不执行工具（core 仅允许成对 `tool/call`+`tool/result` 数据并校验配对）；准备协调器只调用会话驱动五操作，不接任何工具执行器；测试断言历史种子不含未配对工具事件且驱动调用仅 inspect/create/attach/retire/append。

## 3. PR 2/2 — 映射与换代（stacked PR；内容见该 PR 提交补充）

- 核心换代规则（复用/追加/重建；同文异 ID、旧消息修订/撤回先于原文、产物可访问性/版本变化、切 AI/换号/撤权/DSH 重启）。
- 账号隔离加密映射/来源表/导入日志终态消费；原子换代；旧代墓碑与迟到回调拒绝。
- G2/G3a 真实 `SessionReceipt` 接线：修复 `resolve()` 固定 `expectedBoundary=0` 与入口单 `sessionId`；目标/代次变化清理旧页面；重入 `expectedBoundary ≤ 已证明边界`；撤权立即遮罩并待清理。
- 120 轮首屏/翻页、首末轮、产物、AI 名、后续问答展示（公开分页模型 + fixture/集成证据，明确标注测试来源）。

> 具体实现文件、验收对照与测试计数在 PR 2/2 中补充；两 PR stacked，PR1 合并后 PR2 对齐 main 并复核。

## 4. 实际执行的检查（PR 1/2）

环境：Windows x64；Dart 3.14.0 / Flutter 3.50.0；JDK 21 / Gradle 9.5.0（`--offline --no-daemon`）；host 复用 G3a 同版本 native build hooks 缓存（sqlite3/onnxruntime 原生资产）。

| 范围 | 命令 | 结果 |
|---|---|---|
| core 全量 | `cd packages/jingyu_core && dart analyze --fatal-infos && dart test -r compact` | No issues；**175/175**（既有 157 + G3b 18） |
| host 新增 | `cd apps/host && dart test -r compact test/owner_direct_history_http_test.dart` | **7/7**（真实 buildHost+SQLite+HTTP，1:42） |
| host 静态 | `cd apps/host && dart analyze --fatal-infos` | **No issues found** |
| host 回归 | 既有 8 文件（owner_ai_reply_status / owner_direct_history / android_private_chat_shared_history / delete_watermark / owner_history_context_observer / content_references / default_assembly_order / owner_ai_direct_routes） | **69/69**（host-bridge 执行；见 `host/README.md`） |
| client PR1 新增 | `cd apps/client_flutter && flutter test --no-pub test/official_session_preparer_test.dart test/official_history_source_test.dart test/official_session_channel_test.dart test/official_runtime_client_test.dart -r compact` | **50/50**（新增 42 = preparer 31 + source 7 + channel 4，+ 既有 runtime_client 8）；随后整包 `flutter analyze --no-pub` 结果见 `checks.json`/CI |
| client 静态（PR1 文件） | `dart analyze lib/features/official_agent/official_{session_driver,session_preparer,history_source,session_channel,runtime_client}.dart test/...` | **No issues found**；整包 `flutter analyze --no-pub` 结果见 `checks.json`/CI |
| 架构门禁 | `python tool/architecture/check_imports.py ... --fail-on-new`；`python -m unittest discover -s tool/architecture -p 'test_*.py'` | **0 new edges（106=106）**；10 tests OK |
| Android JVM（G3b 定向） | `flutter build apk --debug --config-only && cd android && ./gradlew :app:testDebugUnitTest --tests "…OfficialSessionImportTest" --no-daemon --offline` | **8/8**；既有 140 项基线见 `checks.json`；整包 JVM 由 CI 复核 |
| CI | 见 PR 与 `checks.json` | 待填 |

## 5. 限制与待验（诚实边界）

1. **私有 DSH Host/驱动未在公开环境执行**：`validateSessionLog`、`sessionData.create(header,{seed})`/首次 `flush`、`agents.createFromData`、`workspace.attachSession`、真实中断恢复由私有集成构建实现并验证；公开层验证契约、参考校验器、驱动注入围栏与同 ID 状态机。默认 `UnavailableOfficialSessionDriver`/`UnavailableOfficialRuntimeDriver` 诚实失败。
2. **官方 Web 真实展示与后续问答待私有集成/真机**：真实 DSH 页面显示 AI 名、首末轮、120 轮翻页、产物可读、官方输入框后续问答、真实模型请求中人格/历史/时间/当前输入各一次、历史工具零重放，均以私有集成包+真机为准；公开层提供分页模型、fixture/集成测试与脱敏证据（见 PR2）。
3. **产物范围**：宿主只读接口沿用 `OwnerDirectHistory` 的文本轮配对（双方 `kind='text'`）；图片/文件/语音轮、未配对生图与 agent 产物不进入 PR1 种子；配对文本消息可通过 `attachmentId` 引用产物（A1 裁决 available/unavailable）。若产品验收要求多媒体轮进入种子，需另立扩展。
4. **编辑/撤回轮次**：Host 省略被编辑/被撤回的轮次（保留 `conversationRevision`）；PR2 通过来源 ID 消失/修订变化检测并换代，不保留旧上下文。
5. **本机未同步私聊与本地/服务端 ID 别名**：PR1 直接读取已 canonical 的宿主历史；离线未同步私聊的本地稳定 ID 别名映射需后续在来源表增量中补（公开测试覆盖服务端 ID 为准）。
6. **映射/换代持久化在客户端加密存储**；不使用远程 host 账本。测试中的 `ClientPersistence` 为真实适配器 + 内存测试替身（与 G3a 既有做法一致）；真实 Keystore 加密跨进程恢复由 Android 集成/CI 之外的真机待验。
7. **Android 通道装配层**（`OfficialRuntimeChannel.onMethodCall`）无 JVM 单测（与 G1–G3a 相同，需 Android 组件）；参数/语义解码与协调器均在纯 JVM 层测试，通道由 `:app:compileDebugKotlin` 编译验证。
8. **无 Before/After**：本单没有用户可见 UI 改动；若后续在正式页面增加可见 UI，需按排单 L499 补同场景/视口/主题 Before/After。
9. **并发/资源**：多账号同时导入串行协调由客户端调用顺序与驱动保证；长历史（>2000 轮/20000 事件）在公开种子契约中被拒绝并显式失败，分页与私有侧上限按 GPT 口径另行验证。
10. **跨页并发变更（评审 F11 残留）**：宿主只读历史按页查询并以 `cutoffSeq` 冻结上界；极端情况下跨页之间发生删除/撤回时，单页结果仍由实时 A1 裁决与 M2 下界约束，但“同一事务内的完整跨页墓碑快照”未在公开测试中覆盖；客户端校验 `snapshotSeq/conversationRevision/grantRevision/firstVisibleSeq` 不漂移，PR2 并以来源 ID 消失触发换代。
11. **产物范围（评审 F6b，已披露）**：当前仅“配对文本轮 + 文本消息引用的 attachmentId 产物（A1 available/unavailable）”；图片/文件/语音轮、未配对生图与 agent 产物进入种子需另立扩展。真实官方页的产物展示/后续问答以私有集成+真机补验。
12. **PR1 独立评审修复**：`data/pr1-review.md` 记录的 F1/F2/F3/F4/F5/F6a/F7/F8/F9/F10/F12 已在 PR1 修订提交中修复并补测；F11 与 F6b 保留为上述披露限制。第二轮评审新增 F13（B1 `prepareSession` 丢失 workspaceId 导致带工作区的日志误报冲突）已修复并补两条测试（published 幂等复用 + attach 失败同 ID 续挂）；F15（PR2 消费 `pendingRetires` 补退役）在 PR2 处理。
13. **私有驱动读回契约（R5）**：`inspectSession` 在 `exists && persistedComplete` 时必须返回真实的 `seedDigest`、`boundary`、`eventCount`；缺失/不匹配按 `session_conflict` fail-closed；私有 DSH 驱动实现必须满足此契约。
14. **评审残留（非阻断）**：无 active 绑定且未发生撤权时仅允许 bootstrap 代次 1（真实流程先发布 G3a 绑定，PR2 协调器强制）；`preparing` 阶段旧日志不进入 `pendingRetires`（尚无驱动侧会话，无孤儿需退役）；retire 与 prepare 的跨调用非原子，由 PR2 串行协调保证顺序；跨页墓碑快照一致性见 F11。

## 6. 回退

- PR1 全部为新增文件/纯增量路由与可选注入：回退删除 `OfficialSession*`、`official_history_source.dart`、core `official_history_seed.dart`/`official_session.dart`、host `loadPageInTx` 与新路由、Android 会话模型/方法、`content_references` 常量；无 DB 迁移、无旧数据改写、不影响既有 `/sync`、owner-reply 路由、G1/G2/G3a 行为。
- PR2 在其自身提交中说明；可整体回退到 PR1 状态。
