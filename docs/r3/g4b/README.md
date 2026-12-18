# R3/G4b：绑定私聊回写与交付幂等

- 工单：`2990bf5ba6ce9ef790ef5d3bd37278b0`（`writeback-g4b-2990bf5ba6ce`；R3 排单 L130；D 主责）
- 前置：G3b、G3c、G4a、A1、M1 已合并；基线 `main@5eaeaa5e`。
- 排单口径：绑定会话写回、幂等与交付；跨代重连不二次发送、不重复计费，产物修改生成新版本。
- 工单补充：绑定私聊回写（真实新问题/最终答复/产物版本）、幂等键与去重、独立会话默认不写回、群/对外预览审批；1 个 PR（回写键/去重/重试 + 场景用例）。
- 验收：称呼/周报要求 → 官方界面生成 → 鲸言见文件 → 「第二页改表格」得新版本；重连/跨代不二次发送/不重复扣费；断网重连、跨代恢复、提交成功但 ACK 丢失三种情况重放后消息/产物版本/模型调用/工具执行/用量账本新增记录均为零。
- 开工前对齐：GPT大人 2026-12-18 20:55/20:56 回复（`gpt-reply-g4b.txt`，触发 `97aa0901`/`add5d5cd`）。结论：1 个 PR 四组提交 = core 契约 → host 事务 → client 协调器 → 场景验收；私有 DSH 继续通过驱动注入，真机/私有集成标待验。
- 非 UI 工单：不改正式界面，无 Before/After 截图项。

## 1. 交付结构

| 组 | 提交 | 落点 | 内容 |
|---|---|---|---|
| 1 | core | `packages/jingyu_core/lib/src/agent/official_writeback.dart`（经 `official_session.dart` 导出） | 写回事件/请求/回执、稳定业务键与 `clientMsgId`、产物版本与 `baseVersion`、预览审批、重试/未知先读回规则、纯函数计划 |
| 2 | host | `apps/host/lib/src/composition/**`、`agent/agent_migrations.dart`、`messages/attachments.dart`、`brain/owner_direct_history.dart`、`agent/agent_broker.dart`、`packages/jingyu_protocol/lib/src/routes.dart` | 受权 HTTP 写回 + 回执查询、真 SQLite 事务（M1 `origin: agent`）、A1 受权交付附件、问答配对、产物版本与历史关联、AgentBroker 普通写回单事务修复 |
| 3 | client | `apps/client_flutter/lib/features/official_agent/official_turn_*.dart`、`official_session_preparer.dart`、`shell_app.dart` | `OfficialTurnDriver` 驱动边界、加密持久回执/待同步队列、`OfficialTurnWritebackCoordinator` 接通 `commitTurn`、写回后更新 mapping/sourceMap 防重复导入、独立会话零写回、分享预览审批 |
| 4 | 场景/证据 | `apps/client_flutter/evidence/r3/batch1/G4b/**`、`docs/r3/g4b/README.md` | 两页 RTF 周报 v1→v2 夹具、场景用例、验收矩阵、检查记录、私有/真机待验 |

## 2. 关键口径

### 2.1 写回方向

- 绑定私聊里的**普通新消息不自动转交 DSH**（仍走原私聊链路，避免鲸言与 DSH 同时回答）；只有用户显式选择交给 Agent 时才提交新输入，已有鲸言消息复用原 ID（本单公开层不实现转交，保留在 `OfficialTurnDriver.submitUserTurn` 明确不可用）。
- 官方 DSH 绑定会话内**真实提交的新问题** → 主人消息；**最终答复** → AI 文本消息；**产物** → AI 文件消息（`MessageKind.file`）并建立版本关联。历史已导入轮次禁止再次写回。
- 两侧消息都使用 `origin: MessageOrigin.agent`（M1：`index:true, event:false, observers:false`），`body.source='agent'` 仅作来源展示；提交后由交付方发布 canonical 事件；客户端按消息 ID 去重，断线由 M2 补拉。**不触发第二次 AI 回复、生活动作或观察者。**

### 2.2 稳定键与幂等

- 业务键：`ownerAccountId + aiProfileId + conversationId + stableTurnId + eventKind + stableSourceId`；`operationKey = 'wb_' + sha256(业务键)`；`clientMsgId = 'wb_' + sha256('clientMsgId|'+operationKey)[:56]`（≤64）。问题/答复用稳定来源 ID；产物用 `artifactId + version`。
- **DSH 会话 ID、执行代次、`authGeneration`、事件/调用 ID 只作关联证据与过期拦截**，不进业务键：换代/重连/重放同轮同键。
- 同键同摘要 → 返回原回执（`duplicate: true`，零新增写入）；同键异摘要 → `conflict`；已提交轮次在任何代次下重放都只读回原回执；旧代/撤权后**新增**写回被拒绝（`stale_generation`/`revoked`）。
- 宿主以 `agent_writeback_receipts` 保存业务回执（来源、摘要、稳定轮次、各消息与版本映射、会话/代次关联证据）；消息唯一键 `(conversation,sender,clientMsgId)` 只去重单条消息；`message_dispatch_jobs` 只登记 index。

### 2.3 产物版本

- 最小版本记录：`artifactId、version、baseVersion、attachmentId、digest、sourceTurnId、sourceMessageId、owner、ai、conversation`；唯一约束 `(owner, ai, conversation, artifactId, version)`。
- v1 必须不存在当前版本；vN>1 必须 `baseVersion == N-1 == 当前版本`；旧 `baseVersion` 或同版本不同内容 → 409 `artifact_version_conflict`，不覆盖；v1 保留，v2 新增。
- 产物摘要 `digest` 覆盖逻辑身份/版本/名称/mime/内容摘要/大小，不含传输 `attachmentId`/`contentBase64`，重试重新上传仍同键。
- **A1 受权交付**：`content_references._messageEvidence` 要求附件上传者 == 消息发送者且附件属于会话；主人名下附件/`owner_files` 不能直接挂到 AI 消息。宿主把产物字节（内联 `contentBase64` 或 owner 附件/`owner_files` 引用）经 `AttachmentService` 暂存并创建 **AI 账号名下、绑定该会话** 的附件副本，再提交 AI 文件消息；A1 原裁决不变。失败/取消清理暂存；重复命中不生成新副本。
- `owner_direct_history` 重新读取写回轮次时带真实逻辑 `artifactId`、`version` 与文件产物：写回产物在历史中 `messageId` 为 AI 文件消息 ID、`role='assistant'`，`artifactId/version` 为逻辑产物 ID/版本；客户端 `official_history_source.dart` 将 `role='assistant'` 的文件产物归属到配对答复消息（外来且无该角色仍拒绝、角色矛盾拒绝），当前已支持；重新进入后可按原产物 ID 修改出 v2。写回产物版本以 `agent_artifact_versions.source_message_id` 关联到本轮最终答复（无答复则新问题）消息。
- 公开验收用两页 RTF 周报夹具：v1 第二页为计划列表，v2 第二页改为 RTF 表格（`fixtures/weekly-report-v1.rtf`、`weekly-report-v2.rtf`，摘要/大小见 `fixtures/manifest.json`）；真实 DOCX/XLSX 生成由 D1/D2 提供，G6 补完整联调。

### 2.4 问答配对与重新导入

- 宿主同一事务写入 `owner_reply_attempts` 完成行（`source_message_id`=新问题消息 ID，`reply_id`=最终答复消息 ID，`request_id`=答复 `client_msg_id`，`grant_revision`=当前 grant），使 `owner_direct_history` 重新读到完整轮次；**不写** `owner_ai_direct_sources`（该表会放行回复/记忆/便利贴等观察者，违反写回不触发第二次回复/生活动作）。
- 客户端写回成功后在同一 checkpoint 更新 G3b `mapping/sourceMap`：追加本轮 question/answer 的来源记录（digest 与 `officialSessionSourceRecords` 同算法）、推进 `sourceCutoffSeq` 与 `expectedBoundary`（取驱动/结果给出的 DSH 日志末端，绝不回退）；下一次 `prepareSession/resolveTarget` 对刚写回的轮次为 `reuse`，不触发 `appendSeededEvents` 或重建新会话，避免同一问答被重新导入 DSH。
- 记录本地来源 ID、宿主 canonical 消息 ID 与官方事件的别名关系（来源记录/回执/产物版本）。

### 2.5 独立会话、群/对外预览审批

- 绑定要求：用户明确选择绑定、本人私聊有效、当前账号/AI/会话匹配、G3a 授权与人格版本有效、mapping active、官方会话及代次匹配；`conversationId` 单独不足以授权。
- 独立会话默认零写回；用户显式分享时才交付。`privateShare/group/external` 复用 G4a `ToolApproval` 语义与预览数据：`buildOfficialWritebackPreview` 绑定目标、内容摘要、产物版本、会话/代次与 2 分钟 TTL，仅 owner 可批准（`once`/`deny`），一次性消费；目标变化、成员资格失效、产物升版、撤权或超时使原审批失效；外部渠道无真实执行器时明确 `unsupported_capability`。
- 顺序：A1 来源/目标资格预检 → 内容与目标预览 → 主人逐次批准 → 提交前复验 → 幂等交付 → 保存回执。

### 2.6 重试与不重复扣费

- 明确未提交的瞬时失败：最多 5 次，`2 × attempt²` 秒退避（2/8/18/32），同键重试。
- 已提交但 ACK 丢失：先按稳定 `turnKey`/`operationKey` 读回原回执，再决定是否重试；不重复提交。
- 权限/代次/摘要冲突：停止自动重试并刷新授权/绑定。
- 模型/工具/外发结果未知：进入待核对；无法证明结果时停住。
- 扣费验收同时对照模型调用计数、工具 handler 执行次数、`ToolBudget.usedCalls/usedCost`、实际用量账本与交付回执；重放前后增量全部为零。真实供应商扣费以可查询用量/供应商回执补验。

## 3. 验收对照

| 验收项 | 公开实现/测试（实跑通过） |
|---|---|
| 稳定键/去重/冲突/产物版本/预览审批/重试规则 | `packages/jingyu_core/test/official_writeback_test.dart`（24 项，core 全量 383/383） |
| 真 SQLite/HTTP：完整一轮写回（问题+答复+AI 文件）单事务、M1 `origin: agent`、仅 index 分发、`owner_reply_attempts` 配对、产物版本、回执、AI 名下附件副本、A1 可用 | `apps/host/test/official_agent_writeback_http_test.dart`（8 项）+ `official_agent_writeback_attachment_test.dart`（3 项） |
| 重放（同键/换会话代次）不新增消息/版本/回执；并发重复 POST 只落一套；ACK 丢失按 `turnKey`/`operationKey` 读回 | `official_agent_writeback_http_test.dart`；client `official_turn_writeback_coordinator_test.dart`；`official_turn_writeback_transport_test.dart`（3 项，真实 loopback HTTP） |
| 产物 v1→v2（`baseVersion=1`）、旧版本保留、旧 baseVersion/同版异内容 409、失败整轮回滚清理暂存 | core、host HTTP 测试（v1→v2 与 rollback 用例）、client coordinator（v2/stale base 用例） |
| 历史重读：写回轮次可重新读取（真实 artifactId/version、文件可读回），不覆盖既有普通私聊问答 | `official_agent_writeback_http_test.dart`「history re-read includes the write-back turn and preserves existing Q&A」 |
| 独立会话零写回；撤权/换号/改卡/旧代拒绝新写回、已提交回执只读重复；旧代 pending 不提交 | client coordinator（standalone、revoked、account swap、persona change、old generation 用例） |
| 群/对外/独立分享预览：仅 owner、once/deny、2 分钟 TTL、一次性、目标/内容/版本变化失效；拒批/过期/改目标/改内容零写回；无执行器明确不可用 | core 预览审批测试；client coordinator（deny/expired/changed、owner once、privateShare、group/external 用例） |
| 称呼/周报要求→绑定轮次 v1→鲸言见文件→「第二页改表格」v2；写回后再次 `resolveTarget` 复用不重新导入 | client coordinator「seed + real RTF v1/v2 write-back…」「the written-back turn in host history is reuse: no append, no new session/generation」使用 `evidence/r3/batch1/G4b/fixtures/` 两页 RTF 与 manifest |
| 写回不触发第二次 AI 回复/生活动作 | host 三侧消息 `origin: agent`（index-only 分发）、不写 `owner_ai_direct_sources`、测试断言 observer/模型零触发 |
| `AgentBroker` 普通最终回答单事务（消息+run 终态/`final_message_id`+审计，重复/回滚） | `apps/host/test/official_agent_writeback_broker_test.dart`（3 项） |
| 回归/门禁 | host 回归 17 文件 180/180；client `official_*` 521/521、`shell_*` 71/71；架构门禁 0 new edges；unittest 10 OK |

完整对照、命令与限制见 `apps/client_flutter/evidence/r3/batch1/G4b/README.md` 与 `docs/r3/g4b/README.md` §5。

## 4. 实际执行的检查

环境：Windows x64；Dart 3.14.0；Flutter 3.50.0。host 测试在本机因无法下载 GitHub 预编译 SQLite/onnxruntime 资产，临时通过 `apps/host/pubspec.yaml` 的 `hooks.user_defines` 使用系统 `winsqlite3` 与本机缓存 onnxruntime 运行，**已恢复、未提交**；`pubspec.yaml`/lockfile 与基线一致。

| 范围 | 命令 | 结果 |
|---|---|---|
| core | `cd packages/jingyu_core && dart analyze --fatal-infos && dart test -r compact` | No issues；**383/383** |
| host 静态 | `cd apps/host && dart analyze --fatal-infos` | No issues found |
| host 新增 | `dart test test/official_agent_writeback_http_test.dart test/official_agent_writeback_attachment_test.dart test/official_agent_writeback_broker_test.dart` | **14/14**（http 8 + attachment 3 + broker 3） |
| host 回归 | 17 文件（owner_direct_history / owner_reply_attempts / agent_broker+recovery+queue+scheduled / default_assembly_order / host_models_assembly / host_test / b1_durable_task / content_references / owner_ai_reply_status / android_private_chat+shared_history） | **180/180** |
| client 静态 | `cd apps/client_flutter && flutter analyze --no-pub` | No issues found |
| client official | `flutter test --no-pub test/official_*_test.dart -r compact` | **521/521**（driver 4、store 9、writeback coordinator 20、transport 3、history source 8、preparer 32；G3b coordinator 28、mapping 12、wiring 10） |
| client shell | `flutter test --no-pub test/shell_*_test.dart -r compact` | **71/71** |
| 架构门禁 | `python tool/architecture/check_imports.py … --fail-on-new`；`python -m unittest discover -s tool/architecture -p 'test_*.py'` | **0 new edges（106=106）**；10 tests OK |
| CI | PR 检查（ GitHub Actions ） | 见 PR 页面 |

## 5. 限制与待验（诚实边界）

1. **私有 DSH 运行时/官方页面/受信扩展不在公开仓**：真实提交事件、终态事件、产物读取、执行回执由私有驱动实现并注入 `OfficialTurnDriver`（`readCommittedTurns/lookupTurn/acknowledgeTurn`）；默认 `UnavailableOfficialTurnDriver` 诚实失败，G2 只读页面状态不作为真实提交证据。公开层以测试驱动/假传输验证契约、真实持久化、SQLite 事务与场景，不宣称真实官方界面端到端已验。
2. **真实 Android Keystore 跨进程恢复、ARM64 真机重连/换代、真实官方界面输入与产物展示、真实文档（DOCX/XLSX）二次修改、供应商实际用量/扣费对账**留待私有集成/G6 真机补验。真实供应商扣费以可查询用量/供应商回执补验；公开层以消息/版本/回执/模型与工具调用计数证明重放零新增。
3. **本单公开层不实现「显式把鲸言私聊消息转交 DSH」的输入通道**（`OfficialTurnDriver.submitUserTurn` 默认明确不可用）；普通鲸言私聊新消息不自动转交 DSH，避免双 Agent 同时回答。
4. **群聊/对外真实投递执行器不在本单**：公开层交付预览审批契约、失效规则与「无真实执行器明确不可用」；`privateShare` 到本人 AI 私聊经 host 路由交付（host 业务键按绑定私聊计算，客户端按内容把回执归并到分享业务键并持久化，见 `official_turn_writeback_transport_test.dart`）。
5. **写回文件为公开夹具两页 RTF**（v1 列表、v2 表格，摘要/大小见 evidence manifest；可打开、可读回）；真实文档引擎由 D1/D2 提供，G6 联调。
6. **`owner_ai_direct_sources` 不写入**：写回消息使用 `origin: agent`（仅 index，无 observer），不进入回复/记忆/便利贴等生活观察者；写回问答在历史中通过 `owner_reply_attempts` 配对、在来源表中通过回执/产物版本关联。如后续产品要求写回问答进入记忆，需另立工单并保留 `origin: agent` 的观察者隔离。
7. **B1 `prepareSession` journal 路径**：复用保证落在 G3b mapping/sourceMap（`OfficialSessionCoordinator.resolveTarget`/`prepare`，应用实际路径）而非 `OfficialSessionPreparer.prepareSession` 导入 journal；后者未被写回更新（需完整新 selection 的 seed 摘要，写回层不持有）。B1 `commitTurn` 已接通写回，未注入时保持 `unsupported_capability`。
8. **客户端与 host 分别用真实持久化/真实 SQLite+HTTP 验证**；未在公开环境跑「真实 host 服务器 + 客户端 transport」端到端（transport 用真实 HTTP loopback 按 host 响应形状验证，host 用真实 HTTP 验证，契约字段逐项对齐）；真机/集成包补验。
9. **宿主导出附件策略**：owner 附件复制要求源 MIME 与产物 MIME 一致（额外保守校验）；重复 POST 回执 `duplicate:true`，GET 读回 `duplicate:false`，409 体为 `{error:'conflict', code:'conflict'|'artifact_version_conflict'}`；ACK 丢失重放跳过已提交产物暂存（不需要原始字节）。

## 6. 回退

- core：删除 `official_writeback.dart` 与导出/测试即可，不影响 G3b/G3c/G4a 既有契约。
- host：路由、模块、迁移 1314（两张新表）、附件交付方法、历史产物关联、AgentBroker 事务修复均为追加；回退删除/还原即可，旧数据不受影响（新表保留不读）。
- client：新增 `official_turn_*` 与接线；回退后 `commitTurn` 回到 `unsupported_capability`，G3b 行为不变。
