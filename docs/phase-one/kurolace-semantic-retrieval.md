# Kurolace 语义检索开关（宿主侧首片）

## 用户可见行为

- 每个本人 AI 在「AI 设置 → 自动记忆」下方有独立开关，默认关闭。
- 开启后，仅对**已获授权、当前生效的本人私聊 T0/T1 自动记忆**按语义相关性重排，再走原有注入路径：最多 5 条、合计 ≤1024 UTF-8 字节。
- 关闭时不加载 ONNX、不读取模型文件、不改变原有「最新优先」顺序。
- pending、T2、群聊、第三人内容和手动便签不进入候选；不新增采集、不改写记忆、不主动发送。
- 模型缺失、初始化失败、推理异常或结果不可用时，本次自动回退到原有的最新优先，不阻断回复。

## 接口

`GET /api/v1/ai-profiles/{aiId}/owner-auto-memory/semantic`

```json
{"revision": 0, "semanticEnabled": false, "defaults": true, "updatedAt": null}
```

`PUT` 同一路径，严格两字段：

```json
{"expectedRevision": 0, "semanticEnabled": true}
```

成功返回同样的状态对象，`revision` 加一、`defaults=false`。匿名 401；非 owner/未知 AI 404；字段或类型错误 400；旧 revision 409。状态以每 owner/AI 一行的 CAS revision 持久化，写入审计只含开关与 revision，不含正文。

## 模型与运行

- 内置 `apps/host/assets/kurolace/kurolace-embed-small-zh-v1.1`（512d bi-encoder）与 `kurolace-reranker-tiny-zh-v1`（cross-encoder）。
- `KurolaceRuntime` 惰性加载 ONNX 会话和 `vocab.txt`，遵循 Kurolace 参考实现：CJK 逐字隔离、保留中英文标点、WordPiece、CLS 归一化、query/doc pair 编码、长度排序微批与 0.4/0.6 cosine/reranker 混合。
- 模型与权重来源、SHA-256、Apache-2.0 文本及“学习/研究/个人项目”限制见根目录 [THIRD_PARTY_NOTICES](../../THIRD_PARTY_NOTICES.md) 与 `apps/host/assets/kurolace/licenses/`。商业用途需先核验上游数据集许可。
- 宿主启动时只解析资产目录，不加载权重。部署需把 `assets/kurolace/` 与宿主可执行文件/工作目录一起分发；可用 `JY_KUROLACE_ASSET_DIR` 指向实际目录。

## 接入点

- `apps/host/lib/src/ai/memory/semantic_memory_migration.dart`（Migration 622，仅设置表）
- `apps/host/lib/src/brain/semantic_memory.dart`（CAS 设置、候选读取、排序、freshness、降级）
- `apps/host/lib/src/ai/memory/kurolace_{tokenizer,runtime,assets}.dart`
- `apps/host/lib/src/brain/semantic_memory_module.dart`（GET/PUT）
- `apps/host/lib/src/brain/owner_ai_direct_reply_observer.dart`（仅替换 `untrusted_owner_memory` 段的排序；不增加段、长度或授权）
- 客户端 `lib/net/owner_semantic_memory_api.dart`、`lib/features/ai_config/owner_semantic_memory_section.dart`

## 验证

```powershell
# 宿主（apps/host）
dart test test/owner_semantic_memory_test.dart test/default_assembly_order_test.dart test/kurolace_runtime_test.dart test/kurolace_tokenizer_test.dart
dart run tool/kurolace_smoke.dart   # 真实内置权重：embedding=512、norm=1、相关旧记忆排第一

# 客户端（apps/client_flutter）
flutter test test/owner_semantic_memory_api_test.dart test/owner_semantic_memory_ui_test.dart
```

Before/After 截图：`apps/client_flutter/evidence/kurolace-toggle-before.png`（基线 main 的自动记忆设置）与 `...after.png`（新增默认关闭的 Kurolace 开关，390×844、浅色、DPR1）。

## 未覆盖

- 未在 Android 真机上运行模型推理；当前模型运行在宿主进程，客户端只负责开关与状态展示。
- 未对真实长期对话集校准相关性阈值；本切片只做重排，不按分数丢弃候选。
- 未覆盖商用许可核验、跨设备模型版本管理或模型热更新；模型固定随应用分发。
