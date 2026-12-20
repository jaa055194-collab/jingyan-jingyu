# R3/D2（2/2）：宿主真实接线、SQLite 文档库与发送至会话单独审批

- 单元：R3 批次 2 · D2「文档申请、发布与后续修改」（D/H；前置 D0、D1、A2、G4a、G4b 已合并）。
- 前置 PR：本 PR 堆叠在 **PR 1/2**（`docs/r3/d2/pipeline.md`：`create_document` 契约补齐 + 纯 Dart `packages/jingyu_document_pipeline`）之上；请按 1/2 → 2/2 顺序合并。
- 开工前对齐：GPT大人 2026-12-20 07:51–07:52（`alignment.md`，对照 `main@2a867142`）：公开层必须包含 `apps/host` 真实生产接线；文档生成与发送分别审批；PR2 做宿主注册、SQLite 持久化、版本管理、事务发布、A2 下载、本人卡片与会话交付；私有 DSH 与 Android 离线真机联验交 G6。
- 非 UI 工单：不新增/修改正式界面；无 Before/After 截图项（卡片/文件消息展示与无障碍走查归 U1）。

## 1. 交付结构

| 组 | 落点 | 内容 |
|---|---|---|
| 授权与预览 | `agent/agent_policy_store.dart`、`agent/agent_app_tools.dart`、`agent/agent_core_supervisor.dart` | 新增内部能力 `AgentCapability.appWriteDocuments`（仅加入 `optionalAgentCapabilities`，**不进**任何已发布的 v1/additive/write wire 集合，默认关闭）；`agentAppToolCapability` 映射 `create_document`；审批摘要保持无正文（`format`、`nameProvided`、`targetConversationId`、`baseArtifactId`、`baseVersion`、`irDigest`、`estimatedBytes`）；审批预览复用 PR1 `buildDocumentPreview`（≤280 runes，来源 `agent:<ai>/<run>`），显示目标/内容概览/估算字节/来源与续改版本，文件名与正文不进审计摘要。 |
| 执行器 | `composition/agent_write_tools.dart` | `AgentWriteTools._createDocument()` 挂到真实 `AgentWriteTools` 写工具路径（`tier: write` → 既有 `ApprovalManager`/`agent_approvals` 逐次审批）；用共享 schema 与 `DocumentPipeline.execute` 执行，`callId = sha256(run+tool+canonical args)`：同参数重试复用收据，改参即新调用并重新审批。 |
| 迁移 1321 | `documents/document_migrations.dart` | `document_artifact_versions`（`owner,ai,artifact_id,version` 主键；`attachment_id`、`preview_ref`、`call_key` 唯一、`target_conversation_id`、`delivery`）、`owner_document_cards`（`owner+ai+artifact_id` 主键，升级刷新同一张卡）、`document_receipts`（`call_key` 唯一、`arguments_digest` 等）、`document_staged_blobs`（最终存储已写、事务未提交的暂存账本）。 |
| 持久化 | `documents/{document_ports,document_temp_area,document_persistence}.dart`、`composition/document_admission.dart` | `HostDocumentPersistence` 实现 PR1 端口：`storeBlob` 用真实 `AttachmentService` 写 `kind=file` 附件（≤16 MiB，owner 私有暂存）；`commit` 单事务写 `attachments` + `owner_files` + A2 `agent_artifact` `content_refs`（`previewRef` = `refId`）+ 不可变版本 + 本人卡片 upsert + 收据 + 清理暂存；原子校验 v1 不存在/ vN 当前版本 == `baseVersion`、同 callKey 幂等/冲突、失败回滚；`discardBlob`/`discardStaged`/启动核对清理未提交 blob。`HostDocumentTempArea` 为 owner 私有临时目录；`HostDocumentAdmission` 在两阶段实时复核能力授权与 `owner_files` 配额。 |
| 只读接口 | `composition/document_module.dart`、`packages/jingyu_protocol/lib/src/routes.dart`、`jingyu_host.dart` | `GET /api/v1/ai-profiles/{aiId}/documents`（本人私有卡片列表，每产物一张）与 `GET .../documents/{artifactId}`（当前卡片 + 不可变版本列表）；同事务复核凭据与 owner–AI 授权，无正文/路径；他人/撤权/未认证 fail closed。文件读取复用 A2 `GET /api/v1/content-refs/{refId}` 与 `/content?version=&offset=&length=`（`kind=file`，512 KiB 分块，`text/html` 标 `downloadOnly`）。 |
| 发送审批与交付（迁移 1322） | `documents/document_delivery_migrations.dart`、`composition/document_delivery_service.dart`、`composition/document_delivery_module.dart`、`messages/attachments.dart`、`routes.dart` | 见 §2。 |

`save_file` 的 256 KiB 文本路径、G4b 既有 512 KiB 内联/复制交付方法均保持原行为，未改动。

## 2. 发送至会话单独审批与交付

1. **申请**：`POST /api/v1/ai-profiles/{aiId}/documents/{artifactId}/share-approvals`（body：`version`、`conversationId`）只创建/返回待批记录，**不发送**。目标仅限 AI 可发言会话：owner–AI 直聊（需该 owner/AI/会话的 active grant）或 AI 为成员的群；未知/无权/人类私聊统一 404。
2. **绑定**：复用 G4b `buildOfficialWritebackPreview` 与 `OfficialPreviewApproval` 语义：`previewKey` 绑定 owner+AI+目标会话+`artifactId@version`+`sha256/size`+实时 owner–AI grant revision（作 `sessionGeneration/authGeneration`）；2 分钟 TTL、仅 owner 可 `once`/`deny`、单次使用、重复决定幂等/冲突。授权代次、目标、版本或摘要任一变化即 `stale`；过期、拒绝、未批准、已用均不可发送。
3. **决定**：`GET .../share-approvals/{approvalId}` 只读；`POST .../share-approvals/{approvalId}`（body：`decision: once|deny`）落库决定，仍**不发送**；发送是独立请求，避免响应丢失导致重复消息。
4. **交付**：`POST .../documents/{artifactId}/deliveries`（body：`approvalId`）在事务内再次复核凭据、grant、目标、审批绑定与版本规则；通过后用新 `AttachmentService.stageDeliveredLibraryCopy` **流式**复制 owner 库原件到 AI 名下、绑定目标会话的附件副本（≤16 MiB，分块复制并校验 SHA-256；不复制/不补发未获批准的旧版本），单事务写入：AI 文件附件 + AI `MessageKind.file` 消息（`origin: agent`，仅 index、不触发第二次回复/生活动作）+ `agent_artifact_versions`（会话作用域）+ `agent_writeback_receipts`（复用 G4b 稳定 `operationKey`/`clientMsgId`/`turnKey` 约定）+ 标记审批已用；提交后尽力发布 canonical 事件。
5. **版本规则**：某会话首次分享可为**任意已提交版本**（例如主人私下生成 v1、改出 v2 后只分享 v2，绝不补发 v1）；之后只允许**严格更新**的版本，旧版本返回 `artifact_version_conflict`。
6. **重放/重启**：同一交付操作键已存在回执时直接返回 `duplicate: true` 的原回执（不复制字节、不新增消息/版本/回执/审批行）；审批已用且无回执、消息幂等键冲突等不可核验状态 fail closed；暂存附件在失败/回滚时删除。
7. **独立任务默认零写回**：`create_document` 生成只落本人库/卡，不向任何会话写消息；`target` 仅记录 `pending_delivery_approval`，任何会话消息都必须经过上述单独审批与交付。

## 3. 验收对照（本机实跑）

环境：Windows x64，Dart 3.14.0；真实 SQLite（`winsqlite3` 离线钩子仅本机临时使用，不入库）+ 真实 loopback HTTP。

| 验收/要求 | 测试（`apps/host/test/`） |
|---|---|
| v1 生成：`attachments`(kind=file) + `owner_files` + A2 `agent_artifact` 引用 + 不可变版本 + 一张卡 + 收据；A2 元数据与分块下载；DOCX 为真实可读包 | `document_d2_test.dart`（13 项） |
| 同调用重放与并发重放零新增；同 callId 改参 `call_conflict`；旧 `baseVersion`/未知产物 `artifact_version_conflict` | 同上 |
| 续改 v2：两个原件（v1 保留、v2 新增）、一张本人卡片刷新为 v2、两个版本各自 A2 引用 | 同上 |
| 非法参数；生成前撤权、提交前撤权、提交前取消均清理临时区/暂存且零提交；配额与授权拒绝；重启/重开仅一张卡且两原件可读 | 同上 |
| 卡片/版本路由：owner 私有、撤权 404、未认证 401、A2 跨用户 404、重开路由恢复 | `document_d2_http_test.dart`（3 项） |
| **验收线程**：生成 v1 → 修改 v2 → 申请+批准 → 首次分享 v2 → 重放/重启 → 重开：2 个原件、1 张卡（v2）、恰好 1 条获准发送的 AI 文件消息、会话内仅 v2（不回填 v1）、`agent_model_usage`=0、重放零新增行 | `document_delivery_test.dart`（6 项） |
| 审批绑定目标/版本/摘要/授权代次；过期、未批准、拒绝、越权、目标失效、授权代次变化全部拒绝发送（已批准但超时未用可重新申请并重新批准后交付） | 同上 |
| 后续分享必须严格更新；旧版本不回填 | 同上 |
| >512 KiB（16 MiB 以内）文档流式交付、A1/A2 多分块读回；既有 G4b 512 KiB 路径行为不变 | 同上 |

本机实跑结果：`document_d2_test.dart` 13/13、`document_d2_http_test.dart` 3/3、`document_delivery_test.dart` 6/6（共 **22/22**）；`apps/host` 与 `packages/jingyu_protocol` `dart analyze --fatal-infos` 无问题；架构门禁 `python tool/architecture/check_imports.py --fail-on-new` **0 新增跨模块边**（baseline 106、current 104，较基线少 2 条为 main 既有变化）；回归 13 个宿主测试文件（含 `agent_tools`、`agent_write_policy`、`agent_write_tools`、`agent_policy_store`、`default_assembly_order`、`content_download_http`、`agent_owner_files`、`official_agent_writeback_http`、`owner_direct_history_http`、`host_models_assembly`）通过；完整 `tool/check.ps1` 由 CI 运行。

## 4. 边界与限制

- **私有 DSH / Android 真机待验**：`create_document` 的 DSH 工具适配走 G4a `ToolAdapter` + PR1 `DocumentPipeline`（PR1 已测）；本 PR 的真实宿主接线走既有 `AgentWriteTools`/`ApprovalManager` 路径。真实官方 DSH 界面触发的端到端与 Android 离线真机联验交 G6。
- **发送者与目标范围**：交付以 **AI 账号**发送 `MessageKind.file`（满足 A1：附件所有者=消息发送者=AI 且绑定目标会话）；目标限 owner–AI 直接会话（active grant）或 AI 为成员的群。人类私聊或 owner 身份转发到任意会话不在本 PR 范围。
- **进程内调用 ID**：`flutter_agent_harness` 的 `AgentTool.execute` 不提供模型侧 tool-call ID，宿主 `callId` 由 `run+tool+canonical args` 派生：同参数重试复用收据、改参即新调用并重新审批；「同一 call ID 改参 → `call_conflict`」在 `DocumentPipeline` 与 G4a `ToolAdapter` 层实现并测试（`packages/jingyu_document_pipeline` 测试 + 宿主持久化测试）。
- **历史投影**：D2 分享写 `agent_artifact_versions` 与 `agent_writeback_receipts`，但没有问答配对行，因此不进入 `owner_direct_history` 的轮次投影；会话内文件消息可正常显示/重开，产物卡与版本经 `/documents` 路由读取，文件经 A2 读取。若后续要求分享进入问答历史，需单独设计。
- **审批去重**：同一绑定（previewKey）的 `deny` / 已使用是终局；过期未决审批再次申请时原地续期（新的 2 分钟窗口）；授权代次变化产生新绑定并使旧审批 `stale`。
- **生成预算**：沿用 D1 默认（100,000 单元格 / 2,000,000 文本 / 16 MiB / 5 s）与 PR1 两阶段准入；G4a `ToolBudget` 不在宿主 `AgentWriteTools` 路径内叠加（宿主走既有 `AgentBudgets` 工具调用上限）。
- **本机离线测试**：`apps/host` 原生 SQLite/onnxruntime 预编译资产在本机下载受限，测试时临时用 `hooks.user_defines`（`winsqlite3` + 本机缓存 onnxruntime）运行，提交的 `pubspec.yaml`/lock 不含 hooks；CI 用正常依赖运行完整 `tool/check.ps1`。
