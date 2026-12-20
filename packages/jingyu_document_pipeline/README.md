# jingyu_document_pipeline

R3/D2 的纯 Dart 文档流水线：`create_document` 的参数解析、D1 IR 校验/预算、私有临时区生成、回读结构校验、真实大小与 SHA-256、生成前/提交前授权与额度复检、单事务落库端口、重放/冲突/对账以及有界审批预览。复用 `jingyu_documents`（D1）与 `jingyu_tool_adapter`（G4a），不依赖 Flutter / SQLite / 网络。

## 组合方式

```dart
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_document_pipeline/jingyu_document_pipeline.dart';
import 'package:jingyu_tool_adapter/jingyu_tool_adapter.dart';

final pipeline = DocumentPipeline(
  persistence: myPersistence, // DocumentPersistence：SQLite/附件/引用/卡片/收据（见 docs/r3/d2/README.md）
  tempArea: myTempArea,       // DocumentTempArea：owner 私有临时目录
  admission: myAdmission,     // DocumentAdmission：实时授权与额度
  clock: myClock,
);
adapter.register(pipeline.definition, pipeline);

final request = DocumentCreateRequest.fromArguments(
  ownerId: ownerId,
  aiProfileId: aiProfileId,
  arguments: invocation.arguments,
);
final preview = buildDocumentPreview(
  request: request,
  ir: validateDocumentIr(request.ir),
  source: 'agent:$aiProfileId/${invocation.runId}/${invocation.callId}',
);
final pending = await adapter.begin(invocation, preview: preview.text);
final decided = adapter.decideApproval(
  pending.approvalId!,
  actorId: ownerId,
  decision: ToolApprovalDecision.once,
);
final receipt = await adapter.dispatch(invocation);
if (receipt.needsReconciliation) {
  final resolved = await adapter.reconcile(invocation);
}
```

## 行为要点

- **注册与审批**：执行器挂在 G4a `ToolAdapter` 的 `create_document` 定义上；逐次审批、预算、恰好一次认领、回执与事件由适配器负责，本包不绕过审批生成字节。
- **生成**：`writeDocument`（D1）流入私有临时文件，带 `DocumentCancelToken`、D1 默认预算（10 万单元格 / 200 万文本 / 16 MiB / 5 s）；`readDocument` 回读真实字节验证结构并计算 SHA-256。
- **落库**：`storeBlob` 写完整文件，`commit` 单事务写不可变版本、本人来源记录、A2 引用、本人卡片（`ownerId+aiProfileId+artifactId` 唯一，升级刷新同一张卡）与收据。
- **续改**：`baseArtifactId` + `baseVersion` 必须成对；仅当前版本等于 `baseVersion` 才生成下一版，旧版本保留；旧 base、未知产物、并发落败统一 `artifact_version_conflict`。
- **幂等**：同 callKey 同参数返回原收据且零新增；异参数 `call_conflict`；`reconcile` 在无收据时返回 `notApplied` 并清理暂存。
- **清理**：取消、生成前/提交前撤权、额度不足、写出/回读/存储失败均删除临时文件且不提交；提交异常留给 G4a `unknown` 对账，不在原地重试。
- **预览**：`buildDocumentPreview` ≤280 runes，含目标、内容概览、估算字节与来源；声明了 `target` 时明确标注“发送需单独审批”。
- **发送**：本包不发送到任何会话；`delivery=pending_delivery_approval` 只表示待单独审批，交付由宿主 PR 2/2 完成。

## 参考实现与测试

- `lib/src/reference.dart`：`InMemoryDocumentPersistence`、`InMemoryDocumentTempArea`、`StaticDocumentAdmission`（含故障注入钩子），供 DSH/Android 适配层与测试使用；生产宿主必须实现 `DocumentPersistence` 的事务语义。
- 本机：`dart analyze --fatal-infos` 无问题；`dart test` 27/27 通过。完整验收对照与端口契约见 `docs/r3/d2/pipeline.md`。
