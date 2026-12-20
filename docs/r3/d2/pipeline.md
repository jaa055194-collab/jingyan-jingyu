# R3/D2（1/2）：`create_document` 申请、审批与生成流水线

- 单元：R3 批次 2 · D2「文档申请、发布与后续修改」（D/H；前置 D0、D1、A2、G4a 已合并）。
- 本 PR：共享契约补齐 + 纯 Dart 包 `packages/jingyu_document_pipeline`（申请、逐次审批、临时生成、校验、取消、授权复核、幂等与对账端口）。
- 下一 PR（2/2）：`apps/host` 真实生产接线（SQLite 持久化、不可变版本、事务发布、A2 下载、本人卡片、发送至会话单独审批与交付），见 `docs/r3/d2/README.md`。
- 对齐：GPT大人 2026-12-20 07:51–07:52 回复（`alignment.md`）；对照 `main@2a867142`。

## 1. 共享契约变更（`packages/jingyu_core`）

`create_document` 仍为 17+1 中的第 18 个写工具（`tier: write`、`requiresApproval: true`、`idempotent: true`、capability `appWriteDocuments`），schema 追加两个可选字段：

| 字段 | 类型 | 语义 |
|---|---|---|
| `baseArtifactId` | string | 可选，继续修改的前一产物 ID；必须与 `baseVersion` 同时出现（或都不出现，表示新建）。 |
| `baseVersion` | integer ≥ 1 | 可选，继续修改所基于的前一版本；与 `baseArtifactId` 成对。 |
| `target` | object `{conversationId}` | 可选，期望交付到的会话；只记录意图与展示在预览中，**不会**随生成一起发送，发送必须另行审批。 |

- 必填仍为 `format`、`name`、`ir`；`additionalProperties: false`；`format` 枚举 docx/xlsx/pptx/html/markdown（旧 RTF 仍走 `save_file`，不进入本工具）。
- 清单规范摘要随之更新为 `27d30f4a4e4f8ae5978ccf189700a7001777a9003bdb1a45ddf786877bcb460e`（原 `26ec46c2…` 在 G4a 文档中注明历史值）。
- `r3_contracts.dart` 增加 `DocumentDeliveryState`：`library`（仅本人库/卡）、`pending_delivery_approval`（声明了 target，待单独发送审批）、`delivered`（交付侧记录用）。`DocumentReceipt` 线上字段不变：`artifactId / version / bytes / digest / previewRef / delivery`。

## 2. 纯 Dart 流水线包

`packages/jingyu_document_pipeline` 只依赖 `jingyu_core`、`jingyu_documents`、`jingyu_tool_adapter` 与 `crypto`；不依赖 Flutter / SQLite / 网络，宿主与 Android/DSH 适配层可共用。

### 2.1 入口

```dart
final pipeline = DocumentPipeline(
  persistence: hostPersistence, // 真实 SQLite/附件实现；测试可用 InMemoryDocumentPersistence
  tempArea: hostTempArea,       // 私有临时区（宿主磁盘目录；测试可用 InMemoryDocumentTempArea）
  admission: hostAdmission,     // 生成前与提交前各读一次实时授权/额度
  clock: clock,
  budgets: DocumentBudgets.defaults, // D1 默认：10 万单元格 / 200 万文本 / 16 MiB / 5 s
);

adapter.register(pipeline.definition, pipeline); // 与 G4a ToolAdapter 组合
final pending = await adapter.begin(invocation, preview: preview.text);
// owner 批准后：
final receipt = await adapter.dispatch(invocation);
// 结果未知时：
final resolved = await adapter.reconcile(invocation);
```

- `DocumentPipeline implements ToolHandler`（`execute` / `reconcile`），是 `create_document` 的唯一执行器；注册、逐次审批、预算、恰好一次认领、回执/事件由 G4a `ToolAdapter` 负责。
- `buildDocumentPreview(request, ir, source: ...)` 生成 ≤280 runes 的有界预览：文件名、格式、新产物/续改版本、来源、目标（`library` 或 `conversation:<id>`，标注“发送需单独审批”）、内容概览、估算字节；不包含正文。
- `cancel(callKey)` / `close()` 请求协作取消；`DocumentCancelToken` 传入 D1 `writeDocument`，在下一分块/取消切片边界生效。

### 2.2 执行顺序（`execute`）

1. 校验共享 schema 与参数语义（格式、文件名 1..200、无路径分隔/控制字符、`baseArtifactId` 与 `baseVersion` 成对、target 仅 `conversationId`）。
2. `validateDocumentIr` + 格式/IR `kind` 一致 + `enforceDocumentBudgets`（D1）。
3. 解析产物与版本：新建 → `artifactId = doc_<sha256('v1|callKey')[0..24]>`、`version=1`；续改 → 读取当前版本，必须等于 `baseVersion`，否则 `artifact_version_conflict`（生成任何字节之前）。
4. **生成前准入**：`DocumentAdmission.admit(beforeGenerate)`；`revoked` / `quota_exceeded` / 自定义拒绝码直接失败，不创建临时文件；准入端口异常 fail-closed。
5. 打开私有临时区，`writeDocument` 流入临时文件并同时计算字节；`DocumentCancelledException → cancelled`、`DocumentBudgetException → document_budget_exceeded`、写出错误 → `document_write_failed`。
6. 用 D1 安全读取器 `readDocument` 回读真实字节（结构/关系/宏/外部引用/预算），失败 → `invalid_document_output`；计算真实大小与 SHA-256。
7. **提交前准入复检**：`admit(beforeCommit)`（实时授权/额度 + 实际字节数）；拒绝或已取消 → 清理临时文件，不写最终存储。
8. `storeBlob` 写完整文件到最终存储（数据库事务之外）；失败 → `document_store_failed`，不提交。
9. `commit` 单事务发布：不可变版本 + 本人来源记录 + A2 引用 + 本人卡片 upsert（`ownerId+aiProfileId+artifactId` 唯一）+ 收据。并发续改由 `commit` 原子拒绝 → `artifact_version_conflict` 并丢弃刚写入的 blob；同 callKey 异摘要 → `call_conflict`；其它异常原样抛出，由 G4a 记 `unknown` 并走 `reconcile`。
10. 无论成功失败，`finally` 删除临时文件；成功返回 `DocumentReceipt` 形状输出与 `receiptId`。

### 2.3 重放、冲突、对账

- 同一调用键（`ownerId+aiProfileId+runId+callId`）重放：先查持久收据，同参数摘要直接返回原收据，不重新生成、不新增版本/卡片/blob；异摘要返回 `call_conflict`（与 G4a 对已认领/终态调用的 `call_conflict` 一致）。
- `reconcile`：查到收据且摘要一致 → `succeeded`；摘要不一致 → `failed(call_conflict)`；查不到 → 调 `discardStaged` 清理暂存后返回 `notApplied`（收据与版本同事务，故无收据即证明未生效）。
- 收据携带 `target` 与 `delivery`；`delivery = pending_delivery_approval` 仅表示待单独发送审批，不代表已发送。

### 2.4 端口契约（宿主实现要点）

| 端口 | 方法 | 必须保证 |
|---|---|---|
| `DocumentTempArea` / `DocumentTempFile` | `open` / `write` / `readAll` / `delete` | 按 owner 隔离的私有临时区；`delete` 幂等。 |
| `DocumentPersistence` | `findReceipt`、`currentVersion`、`storeBlob`、`commit`、`discardBlob`、`discardStaged`、`listOwnerCards` | `commit` 单事务写版本、owner_files 来源记录、A2 引用、卡片 upsert、收据；原子校验版本连续（v1 不存在当前版本；vN 当前版本 == `baseVersion`）；同 callKey 幂等/冲突；`storeBlob` 失败自清残留，未提交 blob 可被 `discardBlob` / `discardStaged` / 启动核对清理。 |
| `DocumentAdmission` | `admit(phase, ...)` | 每次实时读取授权与剩余额度；`beforeGenerate` 与 `beforeCommit` 各一次；拒绝码 `revoked` / `quota_exceeded` 透传。 |

参考实现（`reference.dart`）：`InMemoryDocumentPersistence`（含 `throwAfterNextCommit` 模拟 ACK 丢失、`nextCommitError` 模拟提交失败、`nextStoreBlobError`）、`InMemoryDocumentTempArea`（可断言临时文件已清理）、`StaticDocumentAdmission`。

## 3. 验收对照（本机实跑）

环境：Windows x64，Dart 3.14.0。`packages/jingyu_document_pipeline`：`dart analyze --fatal-infos` 无问题；`dart test` **27/27 通过**。

| 验收/要求 | 测试（`test/document_pipeline_test.dart`） |
|---|---|
| 五格式生成确定性、真实字节数/摘要、D1 回读结构校验、一次版本/卡片/收据、临时区清理 | `create_document v1 generation`（2 项） |
| 同 call 重放零新增；同 ID 改参 `call_conflict`；重启后收据仍生效；不同 call 各自建产物 | `replay and conflicts`（5 项） |
| G4a 逐次审批门禁、拒绝不生成、已认领改参 `call_conflict`、ACK 丢失对账成功、提交未生效对账 `not_applied` 并清暂存 | `G4a adapter integration`（5 项） |
| 生成前撤权直接失败；生成中取消清理临时文件；生成后撤权/额度复检失败清理；存储失败不提交 | `cancellation, revocation and quota cleanup`（5 项） |
| 续改 `baseArtifactId+baseVersion` 产 v2 保留 v1、刷新同一张卡；旧 `baseVersion`/未知产物冲突；并发续改仅一胜者且丢弃败者 blob | `continue modification and version conflicts`（4 项） |
| 非法 IR/格式不符/旧 RTF；不安全文件名/半截 base 引用/非法 target；单元格/输出字节预算；只读参数解析 | `request validation and budgets`（4 项） |
| 预览含目标/内容概览/估算/来源、≤280 runes、不含正文、截断正确 | `preview`（2 项） |

G4a 共享定义测试 `packages/jingyu_core/test/r3_agent_tools_test.dart` 覆盖新 schema 字段与固定摘要；`tool/check.ps1` 将 `packages/jingyu_documents` 与 `packages/jingyu_document_pipeline` 纳入全量包检查。

## 4. 边界与未决

- 本 PR 不接生产宿主：`apps/host` 的注册、SQLite 落库、A2 下载、本人卡片、发送审批与交付在 PR 2/2；私有 DSH / Android 离线真机联验交 G6。
- `beforeCommit` 撤权/额度复检是提交前最后一次检查；`commit` 事务内不再重复读取授权（宿主在 PR 2/2 把授权快照与版本写入放在同一事务/调用链，并在交付侧再次校验）。
- 生成中取消依赖 D1 `writeDocument` 的分块/取消切片边界（D0 已记录的 zlib 单步限制）；压缩单步阻塞时只能在下一个边界生效。
- 收据 `digest` 为生成字节的 SHA-256；`previewRef` 由持久化实现分配（宿主为 A2 `content_refs.refId`）。
