# PR #446（R3/G3b 1/2 · Host 桥与历史准备）独立只读评审

- PR：**#446**（R3/G3b 1/2: Host 桥与历史准备），remote head `57f45c76a3b3cb87b0a7bc14174507fd1e55f2c0`，本地 `4186b957d361a86eda56b2afb02fcecae375df4a`（Lead：内容一致）
- 基线：`main@67150695726d838a6c96c7216ee3dca58e4d5a27`；diff `git diff 6715069..4186b957`：29 文件，+8858/−6
- 评审范围（Lead 指定）：host `owner-direct-history` 路由/加载器；core `official_history_seed.dart` 选择/校验/边界/来源 ID；client `official_session_preparer.dart` 状态机（同 ID 恢复、journal-before-create、冲突、attach 回退、撤权/旧代围栏）；`official_history_source.dart` 分页/解析；`official_session_channel.dart`；Kotlin coordinator 围栏/迟到回调/通道解码
- 方法：**只读**（未改 `repo/`、未改 PR）；逐文件读 PR1 代码 + 测试 + 证据；对 PR2 WIP（`official_session_sync.dart` 等未提交改动）仅在评估 PR1 接口影响时参考，不计入 PR1 缺陷。未本地重跑 PR1 测试（工作树为 PR2 WIP 且 CI 正在跑）；结论为代码审查 + CI 观察。
- 评审时 CI（run `50257475818`，head `57f45c76`）：**10/12 pass**（client-analyze、client-test 0–3、linux-host、android-jvm、client-plugins×2、client-android-web-assets 均 pass）；`check`、`host-report` 仍 in_progress（host 全量，16:30 CST 开始；结束时更新于文末）。

## 结论摘要

**未发现正常私有驱动路径下可被普通用户直接利用的“即时”阻断级漏洞**；但发现 **6 项 Major**（应修或需 Lead/GPT 明确接受）与 **4 项 Moderate**、若干 Minor/测试缺口。最需要处理的三项：

1. **F1** `prepare()`/`prepareSession()` 未把 journal 的 `retired` 当终态：同 `sessionId+sessionGeneration+seedDigest` 的“退休后重试”会把它重置回 `preparing` 并重新 attach/publish；进程重启后 Kotlin `retiredSessionIds` 内存围栏丢失，公开层最后一道防线失效。
2. **F2** `_inspectionMatches` 对缺失的 `seedDigest/boundary/eventCount` 视为“匹配”：驱动未回报校验字段时，已存在且完整的**任意**会话会被当作本 seed 通过读回验证并被 attach/publish（fail-open）。
3. **F3** Kotlin `revokeAgentBinding(account, aiId)` 在 coordinator 内存中**没有该 AI 的绑定记录**时不递增 `sessionFenceEpoch`（代码注释声称总会），迟到的 inspect/create/attach 回调与后续会话操作仍被接受（`isSessionAuthCurrentLocked` 在无 active 绑定且高水位为空时放行任意 `authGeneration`）。

另：**F6** “产物可见”的公开数据路径实际上只存在于“文本消息 + `attachmentId`”这一非真实产品路径（图片/文件/语音轮被 `kind='text' AND kind='text'` 排除，README 已承认），而 core 又把用户侧产物错误归到 assistant 消息/surface op；**F5** 单 journal 设计使 `retire` 失败后一旦新代 journal 覆盖旧 journal，旧会话就永远无法经 PR1 API 重试退役（PR2 WIP 的“下次绑定变化重试”不成立）。

---

## Findings（按严重度）

### F1 [Major] retired journal/session 可被同 ID+同代重新激活（`prepare` / `prepareSession`）

- 位置：`apps/client_flutter/lib/features/official_agent/official_session_preparer.dart:600-647`（retired 仅在 `!sameSession || !sameGeneration` 分支检查；`sessionGeneration <= existing` 守卫被跳过）、`669-681`（`stage: existing.stage == retired ? preparing : existing.stage`）、`474-494`（`prepareSession` 对 `sameSource` 直接复用 `existing.sessionId/sessionGeneration`，不检查 `existing.stage == retired`）。
- 失败场景（可写成回归测试）：
  1. `prepare()` 成功 → `retire(authGeneration:1, sessionGeneration:1)` 被驱动接受 → journal `stage=retired`。
  2. 进程重启（Kotlin `retiredSessionIds`/`agentBindings` 都是内存态，已清空）或驱动的退役未持久化；调用 `prepare(binding: 同一绑定, sessionId: 原 ID, sessionGeneration: 1, snapshot: 同一快照, importBatchId: 原 batch)`（或 B1 `prepareSession(bindingDigest, 同 cutoff, 同 revision)`）：
     - `sameSession/sameGeneration/sameDigest` 都成立 → 跳过所有 stale 守卫；`stage` 从 `retired` 重置为 `preparing`；`boundary` 保留；
     - `inspectSession` 若仍返回 `exists=true, persistedComplete=true` 且摘要匹配（或驱动允许同 ID 重建）→ 跳过 create → 重新 `attachSession` → `onPublished` → 再次 `published`。**已退休的旧代重新生效**。
  3. 同进程内 Kotlin `sessionArrivalRejectionLocked` 会以 `retiredSessionIds` 拒绝 inspect/attach（返回 `stale_generation`），所以同进程表现为“失败”，但**在 inspect 之前 journal 已被改写为 `preparing`**（`669-688`：`retired` → `preparing` 先落盘），`retired` 终态被擦除；进程重启后 `retiredSessionIds` 内存围栏清空、journal 又变成 `preparing`，重试即可 inspect→attach→publish（若驱动/存储仍保留该会话或允许同 ID 重建）——**跨重启真正复活**。公开层不应对内存围栏做这种依赖。
- 测试缺口：`test/official_session_preparer_test.dart:932-984` 只测了 retire 成功与 auth 不匹配，没有测“retire 后同输入 prepare / prepareSession”。
- 建议修复：
  - `prepare()`：若 `existing.stage == retired`，**禁止复用同一 sessionId**；仅当 `sessionGeneration > existing.sessionGeneration` 且使用新 `sessionId` 时才允许新代；否则抛 `staleGeneration`（即使同 session+同代+同摘要）。
  - `prepareSession()`：`existing.stage == retired` 时分配新 `sessionId` 与 `existing.sessionGeneration + 1`，不得走同 ID 路径。
  - 增测：retire → prepare 同输入被拒且 journal 仍 retired；retire → prepareSession 同源生成新 ID/gen；重启后（新 store/preparer 实例）同样成立。

### F2 [Major] 读回校验 fail-open：`_inspectionMatches` 对缺失的摘要/边界/事件数视为匹配

- 位置：`official_session_preparer.dart:1108-1124`；使用点 `725-733`（inspect 后 `persistedReady`）、`636-645`（published early return 不看校验）、`779-786`、`821-835`、`889-897`、`737-741`（`alreadyAttached`）。
- 失败场景：
  - 私有驱动 `inspectSession` 返回 `exists=true, persistedComplete=true`，但 `seedDigest/boundary/eventCount` 均为 `null`（新驱动未接、或旧版私有集成）；预分配 `sessionId` 上实际是一个**旧/不同的日志**（例如 journal store 写丢失后重试、或驱动侧残留同 ID 会话，本就是 `session_conflict` 想防的情形）。
  - `_inspectionMatches` 逐项只在“非 null 且不等”时返回 false → 三项皆 null 时返回 **true** → `persistedReady=true`；若 `fullyUsable` 也真则 `alreadyAttached=true`；不 create、不 attach（或只 attach），`onPublished` 发布映射，返回 `SessionReceipt(expectedBoundary=seed.boundary)`；journal 置 `published`。之后 `prepareSession` 的 early return 还会继续复用它。实际 DSH 日志内容/边界与 seed 不一致，却对外宣称已验证。
  - 与 README §2.1“读回验证持久化（同 seed 摘要/事件数）”及“会话冲突不覆盖”承诺不符。
- 测试缺口：fake driver 始终回填摘要/边界/事件数；`test:626-646` 只测“完整但有不同摘要”；无 null 字段用例。
- 建议修复：
  - `inspection.exists && inspection.persistedComplete` 时**必须**有 `seedDigest == seed.digest`；`boundary`/`eventCount` 若契约要求则必须存在且相等；缺失视为“不可验证 → fail-closed”（`session_conflict` 或 `persist_failed`，绝不 attach/publish）。
  - 私有驱动必须从**已持久化日志**重算摘要（不得回显请求里的 `seedDigest`）并执行 `validateSessionLog`；把该要求写入 README/驱动契约（当前 coord 的 `seedShapeRejection` 只校验 64 位 hex、`boundary==eventCount`，不做内容校验）。
  - 增测：exists+complete+null 摘要/边界 → 不得 attach/publish；私有驱动回报的摘要与 seed 不一致 → conflict。

### F3 [Major] Kotlin 会话围栏：无内存绑定记录时，按 AI 撤权不递增 epoch，迟到回调与后续会话操作仍被接受

- 位置：`android/.../official/OfficialRuntimeCoordinator.kt:1469-1491`（关键：`1490` 仅在 `removed.isEmpty() && aiId == null` 时 `sessionFenceEpoch++`）、`664-682`（迟到判定）、`684-690`（`isSessionAuthCurrentLocked`）、`321-334`（`revokeAgentBinding` 入口）；测试 `OfficialSessionImportTest.kt:17-25`（`runningRig` 不 bind）、`214-235`（只测 `revokeAgentBinding("p1")` 无 aiId）。
- 失败场景（可在 JVM 测试直接复现）：
  1. 引擎 RUNNING、账号 `p1`，coordinator 中**没有** `agentBindings` 记录（进程重启后 G3a 尚未重投 material；或该 AI 从未成功 bind；测试 rig 即此状态）。`holdInspectSession=true`，发 `inspectSession("p1","sess-1",1,1)`（arrival 通过：无 active 绑定、highWater null、`isSessionAuthCurrentLocked` 返回 true）。
  2. 调 `revokeAgentBinding("p1", "ai-1")`：`removed` 为空、无 pending、`aiId != null` → `sessionFenceEpoch` **不变**；`revokedAgentAuthGenerations`、`agentGenerationHighWater` 均不变。
  3. 放行 held 回调：`sessionLateRejectionLocked` → phase/account/epoch 都“未变”，`isSessionAuthCurrentLocked("p1",1)` 仍 true → **接受**（返回 exists/persisted 等）；随后新的 inspect/create/attach 也会被接受。代码注释 `1488-1490` 明说 “A revoke always invalidates any in-flight session callback, even when no binding record was present in memory”，与实际不符；README §2.1“迟到回调（停服/撤权/绑定撤销后）拒绝”在此状态不成立。
  4. 同源缺陷：`isSessionAuthCurrentLocked:689` 在 `active.isEmpty()` 时放行任何 `authGeneration > highWater`（highWater 为 null 时任意值）；重启后/未绑定状态下，旧代、甚至任取的更大代次都无需 G3a material 即可驱动会话导入（G3a README 已声明“coordinator 内存账本重启丢失、由私有驱动持久围栏兜底”，但会话 arrival/late 路径本身没有兜底，也不校验 `sessionGeneration` 高水位）。
- 建议修复：
  - 只要 `revokeAgentBinding` 的 account 是当前 activeAccount，就**无条件**递增 `sessionFenceEpoch`（或维护 per-account/AI 的撤销代次/代次下限），与 `aiId` 是否命中记录无关；同时把被撤 `aiId` 对应的高水位/撤销集从 Dart 持久账本带入（或要求会话操作只接受已 active 的绑定）。
  - 会话操作（inspect/create/attach/append）入职检查要求：存在与 `(account, authGeneration)` 匹配的 active 绑定记录（或显式持久化的“本代已授权”证明）；至少不能 `active.isEmpty()` 时放行任意 generation。若为避免改既有测试，可在 `revokeAgentBinding(aiId)` 无记录时保守地 `sessionFenceEpoch++` 并加撤销下限。
  - 增测：无绑定 + held inspect/create + `revokeAgentBinding("p1","ai-1")` → 回调拒绝、后续操作拒绝；无绑定/重启态 + 新 authGeneration 未被 `bindAgentMaterial` 接受 → 会话操作拒绝。

### F4 [Major] attach 成功但 `attached` journal 检查点未落盘时，重试会再次调用 `attachSession`（依赖未写明的幂等性）

- 位置：`official_session_preparer.dart:733-741`（`alreadyAttached` 要求 journal stage ∈ {attached, published}）、`861-928`（attach + `_writeJournal(attached)` 失败抛 `persist_failed`）、`official_session_driver.dart:178-184`（attach 契约未声明幂等）；fake driver `test/official_session_preparer_test.dart:237-281` 是幂等的；`905-929` 只测“attach 失败后同 ID 重试（attachCalls=2）”。
- 失败场景：
  1. `attachSession` 实际成功（workspaceReady/listed/followReady/firstScreenReady=true），随后 `_writeJournal(attached)` 失败（磁盘/进程被杀）→ journal 仍 `persisted`。
  2. 重试：inspect 返回 `fullyUsable=true` 且摘要匹配；`persistedReady=true`，但 `alreadyAttached=false`（stage 仍是 persisted）→ 再次调用 `attachSession`。
  3. 若私有 `workspace.attachSession` 对“已关联会话”返回 `attach_failed`/`conflict`（未约定幂等），则每次重试都在 attach 处失败；会话明明已完整可 attach，却永远无法走完恢复——正好落在“导入中断可补关联”的核心场景。
- 建议修复：
  - 把 `alreadyAttached` 改为由**读回**决定：`inspection.fullyUsable && _inspectionMatches` 即跳过 create/attach（仍需写 attached/published 检查点并走 publish）；journal stage 仅作持久化记录。
  - 或把“attach 必须幂等（已 attached 时返回 accepted+fullyReady）”写入 `OfficialSessionDriver`/`OfficialSessionNativeDriver` 契约并由 JVM/驱动测试保证；同时补“attach 成功 + journal 写失败 → 重试不再 attach”的 Dart 测试。
- 备注：这是崩溃安全窗口，不修则恢复能力依存于未文档化的私有驱动行为。

### F5 [Major，跨 PR1/PR2 接口] `retire` 只能退役“当前 journal”的会话；retire 失败后新代覆盖 journal，旧会话永久失去重试入口

- 位置：`official_session_preparer.dart:973-1028`（`retire` 读当前 journal；`authGeneration/sessionGeneration` 必须精确相等否则 `staleGeneration`）、`597-688`（同 key 新代 `prepare` 直接覆盖 journal）；PR2 WIP `apps/client_flutter/lib/features/official_agent/official_session_sync.dart:929-966`（`_fenceAndRetire` 忽略 `retire` 异常并继续）、`732-845`（随后 `_rebuild` 用新 `sessionId/generation` 调 `preparer.prepare` 覆盖 journal；注释“Retry happens on the next binding change”与事实不符）。
- 失败场景：
  1. 映射 rebuild（历史变化/DSH 缺失，auth 与 binding 未变）或撤权触发 `_fenceAndRetire` → `preparer.retire(old)` 因引擎未运行/驱动失败返回 `accepted=false`（或抛错，被 `_fenceAndRetire` 吞掉）；本地 mapping 已 fence，旧 journal 仍 `published`。
  2. `_rebuild` 继续：`preparer.prepare(new sessionId, generation+1)` 成功，journal 被新代覆盖；旧 `sessionId/authGeneration/sessionGeneration` 不再存在于 journal。
  3. 之后任何“下次绑定变化重试”调用 `retire(old auth/session)` → 读到新 journal → 抛 `staleGeneration`；旧 DSH 会话永远无法通过 PR1 API 退役（旧 auth 代在 rebuild 场景下仍可能是当前代，native `retiredSessionIds` 也没有它）。
- 建议修复（PR1/PR2 任一或合力）：
  - PR1：journal 保留一个 per-key 的 retired/pending-retire 列表（或 `retire` 支持按 `sessionId+authGeneration+sessionGeneration` 在无当前 journal 匹配时仍调用驱动退役）；不要用单个覆盖式 journal 作为唯一退役依据。
  - PR2：在 mapping 中持久化旧 `sessionId/auth/sessionGeneration`，把未接受的 retire 作为待重试队列；重建前/后都重试，直到 accepted（本地围栏可先行，但清理不能丢）。
  - 增测：retire 失败 + rebuild 成功 → 旧会话在重试后仍被退役；或在 PR1 层测 `retire` 失败后旧 journal 被覆盖时 API 仍可退役旧 ID。
- 说明：PR2 尚在 WIP，此为跨 PR 集成风险；PR1 的 `retire` 单 journal 设计是根因之一，建议 PR1 合入前决定归属。

### F6 [Major 产品/验收 + 正确性] 产物归属丢失；“产物可见”公开数据路径仅“文本+attachmentId”

- **F6a（代码正确性，应修）**：用户侧产物被错误归到 assistant 消息/surface op。
  - 位置：`packages/jingyu_core/lib/src/agent/official_history_seed.dart:608-635`（把 `user.artifacts` 与 `reply.artifacts` 合并进 `OfficialHistoryTurn.artifacts`，丢弃 `messageId/role`）、`979-1020`（assistant message 带**全部** artifacts；所有 `surface/op` 的 `sourceId` 固定为 `assistantMessageId`）、`1174-1177, 1206-1219`（validator 只要求 surface ops 与 assistant artifacts 多重集相等）；host 实际按消息给出 `role/messageId`：`apps/host/lib/src/brain/owner_direct_history.dart:100-113, 600-610`；client 已按 `sourceMessageId` 拆成 user/assistant 行：`official_history_source.dart:194-227`，但 core 丢失归属；证据测试 `test/official_history_source_test.dart:86-110, 167-200` 中用户产物 `att-u4` 已作为 surface op 输出（只断言 accessible，未断言 sourceId/归属）。
  - 失败场景：owner 文本消息带 `attachmentId`（PR1 唯一产物路径）+ AI 回复 → 种子中该附件出现在 assistant message 的 `artifacts`，`surface/op.sourceId=assistantMessageId`，但 artifact 的 `refId` 仍指向 user 消息 ref → 官方页/展示会把用户发的东西显示成 AI 产物；`messageId` 归属不一致，validator 无法发现。
  - 修复：在 artifact 上保留 `role/messageId`（或 turn 拆 `userArtifacts/assistantArtifacts`）；user message 事件携带自己的 artifacts，`surface/op` 用所属消息的 `sourceId`，validator 按消息分别做多重集校验；host/client 已提供的信息不要丢；补 user artifact 测试。
- **F6b（验收范围，需 Lead/GPT 决定）**：真实 owner-AI 私聊中图片/文件/语音消息不进入历史种子。
  - 位置：`owner_direct_history.dart:416`（`u.kind = 'text' AND r.kind = 'text'`）；host 证据测试的产物路径是合成 fixture：`apps/host/test/owner_direct_history_http_test.dart:5-7`（注明“public send routes cannot produce directly”）、`611-698`（用 `insertPair` 构造 text+attachmentId + 手插 `content_refs`）；README §5.3（`evidence/r3/batch1/G3b/README.md:104`）已声明图片/文件/语音轮、agent 产物不进入 PR1 种子。
  - 影响：正常客户端发图/文件是 `kind='image'/'file'`（`attachment_message_test.dart:138-154`），这些轮次及其附件/产物全部被遗漏；owner-AI 私聊中“产物”只可能来自不可经正常发送路径产生的 text+attachmentId。因此验收短语“**产物可见**”在 PR1 公开数据路径下只有“fixture 级”证据（PR2 计划用 fixture 模拟），真实会话的产物/媒体历史在官方页不可见。`agent_artifact`（A1 owner_files）也不进入。
  - 需 Lead/GPT 明确：是否接受“G3b 仅 text 完整轮次 + fixture 演示产物/后续问答，真实产物/媒体留待后续/G4a/G4b”；若不接受，PR1 需扩展轮次选择/种子结构以支持媒体轮与 A1 产物（不是几行改动，需重新评估范围与验收）。

### F7 [Moderate] B1 `prepareSession` 幂等 early-return 只比较 `(cutoff, revision, binding)`，不比较当前 selection/seed 摘要

- 位置：`official_session_preparer.dart:435-494`（`sameSource` 464-470 只比 `sourceCutoffSeq/sourceRevision/bindingDigest/authGeneration/personaVersion/aiAccountId`；485-494 直接返回 `existing.boundary`）。
- 失败场景：source 已加载（`loadOfficialHistory` 在上方），但 early-return 不使用其 `selection`/`turns`。若某轮被移除/变更而 `message_heads` 与 `conversation_revisions` 未变，例如：
  - 删除水位/墓碑（`owner_delete_tombstones`，owner 数据删除、清理、备份恢复回放、离场清扫）使某轮不再被 `/owner-direct-history` 选中（`conversationRevision` 不递增）；
  - `owner_reply_attempts`/`message_edits` 维护或配对修正，不产生新 seq/revision；
  - 则 `prepareSession` 仍返回已发布旧 receipt，旧 DSH 会话继续包含已删除/旧内容；不会进入 `prepare()` 的 `seedDigest` 比较。当前普通编辑/撤回会递增 revision、追加会推进 head，故常规路径可被覆盖；但该缓存键并不完整，且方法注释称“unchanged snapshot resumes”。
- 建议修复：加载 snapshot 后在 early-return 前构建 seed/摘要（或对 `selection.turns` 的来源 ID+revision+artifact 状态+watermarks 做 digest），仅当 `existing.seedDigest == 当前摘要` 才复用；否则按来源变化处理（新代/新 ID）。增测：`cutoff/revision` 不变但 selection 变化 → 不得复用已发布 receipt。

### F8 [Moderate] `HostOfficialHistorySource` 严格解析/漂移校验缺口

- 位置：`official_history_source.dart:402`（`hasMore: json['hasMore'] == true`）、`314-319`（`DateTime.tryParse` 允许无时区时间，按本地时区转 UTC）、`164-172`（跨页只比对 owner/aiProfile/aiAccount/conversation/snapshotSeq/conversationRevision；`grantRevision`、`firstVisibleSeq` 在 `179-180` 被逐页覆盖）、`205-208/221-224`（artifact 的 `messageId` 不在本 turn 两消息中时被静默丢弃）。
- 失败场景：
  - 第 1/2 页响应缺 `hasMore` 或类型错误（如 `"false"`）：不抛错而当作 `false` 提前停止；selection 只有最新一页但 `sourceCutoffSeq=snapshotSeq+1`；`prepare` 发布缺少旧历史的种子且无错误；后续 `prepareSession` 同 cutoff/revision 又会复用。与 README“严格拒绝畸形页”不符。
  - 跨页期间 owner 先撤权再重新授权（grantRevision 变、历史不变）：不检测漂移，接受混合快照；`firstVisibleSeq` 若变化同样被吞（direct 恒 1，但接口允许）。
  - 无时区时间戳（`2026-12-14T09:00:00`）按设备本地时区解析 → 时间错位且不报错；契约要求真实 UTC。
- 建议修复：`hasMore` 用严格 bool 解析（缺失/错型抛 `FormatException`）；时间戳要求显式 `Z`/偏移；跨页同时要求 `grantRevision` 与 `firstVisibleSeq` 不变；artifact 的 `messageId` 必须等于 user/assistant 之一，否则抛错。补对应单测（当前 `test/official_history_source_test.dart:203-230` 只改 `snapshotSeq`，`251-288` 未覆盖 `hasMore`/时间戳/漂移字段）。

### F9 [Moderate] journal store 的 read-modify-write 不在串行化区间内，并发写会丢更新

- 位置：`official_session_preparer.dart:310-345`（`write`: `_sectionMap()` 读取 section 快照 → 改本地 map → `writeClientSection`）；`packages/jingyu_client_kit/lib/src/persistence.dart:10-34`（`writeClientSection` 只串行化“重读整 snapshots + 写入预计算好的 section 值”）。`OfficialSessionJournalStore` 接口未声明必须串行调用。
- 失败场景：两个并发 `journalStore.write`（例如两个 AI 的 prepare，或 `prepare` 与 `retire` 并发、或两个协调器共享持久化）：
  - A、B 都先读到 `{}`；A 组装 `{kA: journalA}`，B 组装 `{kB: journalB}`；`writeClientSection` 串行执行：先写 `{section:{kA}}`，再写 `{section:{kB}}` → **A 的 journal 丢失**。
  - 若丢失的是 create 前的预分配 ID 写入，崩溃恢复会丢失 ID 并可能重复创建；若丢失的是 `published` 检查点，会重复 attach/publish 或误判。
- 缓解现状：PR2 WIP coordinator 用 `_serialTail` 串行其自身操作（`official_session_sync.dart:158, 285-295`），单 coordinator 下不触发；但公共 store/接口未声明该约束，测试也是单线程。
- 建议修复：提供原子的 section 更新（在 `writeClientSection` 的串行回调内读取当前 section 并修改，例如 `updateClientSection(store, key, (current) => next)`），或在 `ClientPersistenceOfficialSessionJournalStore` 内用按 persistence 实例的锁包住 read-modify-write；补并发写测试（两个 key 同时写都保留）。

### F10 [Minor] `OfficialHistorySelection.fromJson` 丢弃 `firstVisibleSeq`

- 位置：`official_history_seed.dart:429-447`（`toJson` 输出 `firstVisibleSeq`）vs `449-474`（`fromJson` 构造参数未传 `firstVisibleSeq`）。
- 场景：selection 经 JSON 往返（证据/持久化/跨进程）后 floor 丢失；PR2 换代规则以 floor 上移作为重建原因（`firstVisibleSeq` 变化）会漏判。当前 PR1 生产未调用 `fromJson`（仅 `official_history_seed_test.dart:523-534`，且该测试没有设置非空 floor）。
- 修复：fromJson 补 `firstVisibleSeq: json['firstVisibleSeq'] == null ? null : _int(...)`，并加非空往返测试。

### F11 [Minor] 分页只冻结 seq，不冻结墓碑/内容；跨页删除可能出现撕裂快照

- 位置：host `owner_direct_history.dart:386-390, 452-454`（每页现查 tombstone）、`owner_ai_reply_status_module.dart:177-194`（只冻结 cutoff/seq；`conversationRevision` 每页现读）；client 跨页检查 `official_history_source.dart:164-172`。
- 场景：owner 正在分页拉取历史（第 1 页已含某轮），期间发生 `owner_delete_tombstones` 写入（owner 数据删除/离场清扫/备份恢复回放；不递增 `conversation_revisions` 与 head）：第 2 页看不到变化，跨页 revision 相等 → 客户端接受包含已 tombstone 轮次的 selection 并可能 seed。普通编辑/撤回会递增 revision，可被跨页检查捕获；追加被 cutoff 排除。
- 修复/缓解：把删除水位/墓碑版本纳入快照 token 或跨页比对；或在合并后对来源 ID 再做一次 tombstone 校验；至少加测试与文档。发生窗口窄（分页期间发生数据删除），优先级低。

### F12 [Minor] 选择器信任 `firstVisibleSeq` 但不过滤低于 floor 的行

- 位置：`official_history_seed.dart:544-563`（只按 `cutoffSeq`/可见性/发送者过滤，`firstVisibleSeq` 仅透传，不检查 `row.seq < firstVisibleSeq`）。
- 场景：调用方传入 `firstVisibleSeq: 5` 但 rows 仍含 seq 1–4（host 现为 direct 恒 1 且已过滤，但 core 是对外契约、group 模式开放）；floor 以下内容进入 seed。PR2 以 floor 判定换代，但 PR1 选择器本身没有 fail-closed。
- 修复：`row.seq < (firstVisibleSeq ?? 0)` 计入 `skippedInvisible` 并排除；补测试。

---

## 其他观察 / 非缺陷（已核对）

1. **host 路由鉴权与撤权（设计确认，无需改）**：`owner_ai_reply_status_module.dart:66-218` 先 `_accounts.scope/authenticate`，再同事务实时凭据（access hash/device/account/expiry/disabled）+ human kind + `resolveForAiInTx`（canonical pair、enabled grant、live AI/operator/human、未拉黑）；非法/撤权/异主/异 AI 统一 404，未知 query/body/limit/seq 400，`cache-control: no-store`；无写入/审计/派发/建会话。`owner_direct_history_http_test.dart:700-765` 验证匿名 401、他人 404、非法 aiId 400、参数 400、撤权后 404、`/sync` 仍 200、重新授权后恢复且 `grantRevision` 前进。**注意**：撤权后新路由 404 而 `/sync` 仍允许 owner 读自身历史——这是有意的（禁止从旧历史再准备/继续旧 DSH 会话，不删除 owner 聊天历史），与 GPT“撤权后旧代立即失效”一致；验收文案应写清，避免被理解为“owner 不能读自己历史”。
2. **分页/快照**：120 轮 50/50/20、`nextBeforeSeq` 数学与 SQL（`u.seq < cursor AND r.seq < cursor`）在正常 user.seq < reply.seq 下与 `MAX(u.seq,r.seq)` 排序等价；`snapshotSeq` 取 `message_heads` 已分配最大 seq，含墓碑尾部但由 cutoff/tombstone 过滤；`cutoffSeq` 回传冻结 append；跨页 conversationRevision 漂移会被 client 拒绝（`official_history_source.dart:164-172`）；`plans` 扫描上限/截断时 `nextBeforeSeq` 仍前进（client 有 `next == beforeSeq` 断死循环）；`limit≤100`、`beforeSeq=0` 空页、空历史 boundary 0 均有测试。**未发现分页丢行/重复的确定性缺陷**；仅在极端“大量被跳过候选”下有重复扫描的性能放大（非正确性）。
3. **core 选择**：显式 `replyToMessageId` 配对、不猜相邻；同 ID 去重保留最新 revision、同文异 ID 各保留；recalled/deleted/hidden/空/外部发言者/越界/无配对/回复先于提问均排除；group 保留允许发言者并隔离；产物 artifact 去重/不可用保留；种子事件 seq 连续、空 header、turn/step 结构、工具调用/结果成对校验、`boundary=events.length`、空种子 boundary 0、`officialSeedSourceIds`/投影同一来源 ID。**除 F6/F10/F11/F12 外未发现结构性错误**。
4. **preparer 顺序与恢复**：journal 先落盘（`preparing`）→ inspect（读回先于 create）→ create（拒绝/未知均先读回）→ 读回核对 → `persisted` 检查点 → attach（失败保留 persisted；未知 attach 读回 fullyUsable）→ `attached` → `onPublished` → `published`；published 同摘要幂等；同 session/gen 不同摘要 conflict；旧/越权 binding 拒绝；取消检查点（inspect/create/attach/publish 前）；`commitTurn` 抛 `unsupported_capability`；`retire` 记 retired/failed 可重试（但见 F1/F5）。测试 23 项覆盖上述多数路径。**未发现 create 重复调用或 attach 失败误报成功的路径**（F4 是 attach 已成功但检查点未落盘的重试问题；F2 是读回校验 fail-open）。
5. **Dart channel**：`official_session_channel.dart` 严格 bool/int/string 解码，未知/缺失/畸形 reason 归一到 `runtime_unavailable`/`attach_failed`，传输异常一律返回 accepted=false 或 `Inspection(exists=false, errorCode=runtimeUnavailable)`（不会伪装 absent）；`appendSeededEvents` 不支持时 `supported=false`。`official_runtime_client.dart` 仅暴露 `sessionDriver`。测试 4 项覆盖令牌/噪声/异常。未发现“畸形回执被当成功”。
6. **Kotlin 通道/解码**：5 个方法名与 Dart 一致；`OfficialSessionArgs` 严格校验 account/sessionId/非负 auth/session≥1/64-hex 摘要/`boundary==eventCount`/eventCount≥1（append）/workspaceId 类型；解码错误 `bad_args` 不回显内容；未知 reason `normalize` 到 `runtime_unavailable`；迟到回调在停服（`lateCreateCallbackAfterStop`）和无 aiId 撤权（`lateInspectCallbackAfterRevokeBinding`）下被拒；retire 幂等；驱动异常归一。**除 F3 的“无记录 + 带 aiId 撤权”与“空账本放行任意代次”外，围栏路径与注释一致**；`retiredSessionIds` 在 retire accepted 后生效且对 inspect/create/attach 全拒（`OfficialSessionImportTest:124-142`）。
7. **证据/README 诚实性**：`evidence/r3/batch1/G3b/README.md` 与 `checks.json` 明确列出私有待验（真实 DSH validate/create/flush/createFromData/attach、官方页 AI 名/首末轮/翻页/产物/后续问答、真实模型请求各一次、长历史上限、真实 Keystore 等）；无 UI 改动声明与回退；host 证据声明 fixture 用途（`owner_direct_history_http_test.dart:5-7`）。**没有发现把 fixture/模拟声称为真实 DSH/官方页面的表述**。`checks.json` 中 CI 字段 `ci_notes: []` 尚未填（合并前应补实际 run 链接/结论）。

## 测试缺口清单（建议随修复补）

- [ ] Dart：retire 后同输入 `prepare`/`prepareSession` 被拒或新代新 ID；重启（新 store/preparer）后同结论。（F1）
- [ ] Dart：inspect 返回 exists+complete 但 `seedDigest/boundary/eventCount` 为 null → 不 attach/publish、journal 不得 published；摘要不符 → conflict。（F2）
- [ ] Dart：attach 成功但 `_writeJournal(attached)` 失败 → 重试不再调用 attach（或驱动幂等性契约测试）。（F4）
- [ ] Dart：`prepareSession` 在 cutoff/revision 不变、selection 变化（删一轮/改归属）时不复用旧 receipt。（F7）
- [ ] Dart：`HostOfficialHistorySource`：`hasMore` 类型错误/缺失、grantRevision/firstVisibleSeq 跨页漂移、无时区时间戳、未知 messageId artifact 均抛错。（F8）
- [ ] Dart：两个并发 `journalStore.write` 都保留；或文档声明并测试串行化要求。（F9）
- [ ] Dart/JVM：`retire` 失败 + rebuild → 旧 session 仍可退役/被记录。（F5）
- [ ] JVM：无 active binding 记录时 `revokeAgentBinding(account, aiId非空)` 使在途 inspect/create/attach 回调与后续操作被拒。（F3）
- [ ] JVM：空账本/重启态下未 `bindAgentMaterial` 的新 authGeneration 不能驱动会话操作（或明确契约/限制并写入证据）。（F3）
- [ ] Core：user 侧 artifact 归属/`surface/op.sourceId`；`fromJson` 保留 `firstVisibleSeq`；`firstVisibleSeq` 行过滤；跨页 tombstone 一致性。（F6a/F10/F12/F11）
- [ ] Host：AI 账号 token 访问 `owner-direct-history` 被拒；AI 被移除/禁用/转移/拉黑后 404；移除 `attachments` 元数据预先读取对非本人附件的泄露面（F13）。
- [ ] 证据：`checks.json` 补 PR1 CI run 结果；README 增补“owner 撤权后 `/sync` 仍可读自己历史、新路由 404”的语义说明；补 F6b 范围决定记录。

## 对 Lead 的问题/建议

1. **F1/F2/F4/F5 是否要求在 PR1 合入前修**：F1/F2/F4 改动集中、测试可控，建议合入前修；F5 可先在 PR1 加退役 backlog/按 ID retire，或明确由 PR2 承担并写进接口约定；若暂不修，PR 描述/README 应如实记录“retired 非终态、读回字段缺失 fail-open、attach 依赖幂等、retire 失败后不可重试”的限制（当前 README §5 未列前两项）。
2. **F6b 产物范围**：请 GPT/Lead 确认“G3b 仅文本完整轮次，图片/文件/语音与 agent 产物不进种子，官方页产物/后续问答验收以 fixture + 私有真实页面为准”是否可接受；若不可接受，需在 PR1 扩展到媒体轮/产物（影响 PR1/PR2 范围）。
3. **F3 的类型**：若 G3a 保证“会话操作前必先 bindAgentMaterial 且有记录”，可在 README/coordinator 注释里写明该前置条件并补一条 JVM 测试；否则建议按上文加固。
4. **F8/F9 等 Moderate** 可在 PR1 顺手修（改动小），或登记为已知风险由 PR2/后续处理。

## CI 状态（评审时点）

- PR #446 head `57f45c76`，run `50257475818`：
  - **pass (10)**：`client-analyze`（58s）、`client-test (0..3)`（9m36s / 8m11s / 11m29s / 9m35s）、`linux-host`（13m53s）、`android-jvm`（3m13s）、`client-plugins`×2（45s/48s）、`client-android-web-assets`（1m11s）。
  - **in_progress (2)**：`check`（windows 全量，step "Run package checks"，08:30:56Z 开始）、`host-report`（Linux host 全量 + 覆盖率，08:31:01Z 开始）；评审时约运行 30 分钟，未 fail、未超时（60min 上限）。
  - 结论：已完成的 10 项全绿，无 CI 失败；最终结果以 Lead 监控/合并前为准（本文在结束前会再 poll 一次并更新）。
