# R3/E1 PR1（账号导入导出与多 AI 恢复 · 导出侧）

- 基线：`main@b183c16a0`（W7 #487 已合入，A3 #484/#490 已合入）。
- 分支：`agent/r3-e1-export/finish-r3-7a35b0882f2a`。
- 范围：v2 账号导出包（可离线恢复的二进制包）、v2 预检、清单/分块下载路由，以及 Flutter 的导出范围提示与大包（zip）保存。
- 不在本 PR：导入/恢复闭环（多 AI 显式映射、批次幂等、记忆引用修复）——属 E1 PR2。

## v2 包结构

```
manifest.json                 # formatVersion=2、capabilityVersion=2、逐域版本/计数/边界/缺件
SHA256SUMS                    # 全部数据文件 + manifest.json 的 sha256（不含自身）
conversations/<id>.jsonl      # 可见聊天历史（删除空洞证明后的可见后缀）
persona.json                  # 当前人格卡（不含密钥）
memories.json                 # T0/T1 记忆与来源引用；T2 只计数
attachments.json              # 附件索引（bytesIncluded/file 指向独立字节文件）
attachments/<attachmentId>    # 附件字节（独立文件，逐文件大小与摘要）
ai_config.json                # 非密钥 AI 配置（providers/catalog/bindings/params）
models/index.json             # VRM 索引（included/missing、原因）
models/<assetId>.vrm          # 已完成的 VRM 字节（草稿不导出）
```

## 口径（与 GPT大人 2026-12-23 确认）

- 普通附件与 VRM 都走独立二进制文件；v1 JSON 四域包保持兼容（格式与行为未改）。
- 导出冻结范围：沿用 A4 持有；按 A1 可见性导出与读取。
- 授权/数据变化：每次清单或分块读取都按当前授权重算范围指纹（附件可见集、模型、provider/绑定），
  变化后旧导出任务与旧清单立即失效（conflict；同账号重新创建也使旧任务失效）。
- 非密钥 AI 配置白名单：providers（id/name/清洗后的端点/enabled/capabilities）、
  model_provider_catalog（models/features）、model_bindings、model_binding_params。
  不含 encrypted_key、key_mask、认证头、带凭据 URL、用量账本、预留、授权、设备路径与 T2；
  含密钥 provider 以 `requiresCredential=true`、`credentialState='placeholder'` 导出，导入后默认禁用。
- VRM：仅本人已完成资产，经装配层适配的 `VrmAssetService`（与普通上传共用配额/串行裁决）读取；
  源端字节缺失或摘要不符记 `missing`、不随包携带，恢复时回默认形象。
- 架构：`lifecycle` 不直接依赖 `world`，模型端口在 composition 适配（导入门禁 0 新增跨模块边）。

## 路由（只追加，v1 路由不变）

| 方法 | 路径 | 说明 |
|---|---|---|
| POST | `/lifecycle/export/preflight` | body 带 `{"packageFormat":2}` 时返回 v2 预检；无该字段保持 v1 |
| POST | `/lifecycle/export/packages` | 创建导出包：冻结范围并落盘，返回 packageId/manifest/SHA256SUMS/分块清单 |
| GET | `/lifecycle/export/packages/{packageId}` | 清单/状态（授权变化或同账号重建后 404/409） |
| GET | `/lifecycle/export/packages/{packageId}/file?path=&chunk=` | 原始字节分块（默认 256 KiB），带 `x-export-*` 头部与摘要 |

错误语义：未知/跨账号包 404；坏路径或坏分块序号 400；范围指纹变化 409（`conflict`，客户端需重新创建）。

## 验证（实际执行）

- 基线：`main@b183c16a0` 上 12 个导出/导入/VRM 测试文件 **129 passed / 0 failed**。
- 新增：`test/e1_export_package_test.dart`（5 用例：完整包清单/校验和/分块/缺件/密钥边界、授权失效、同账号重建、空账号、TTL）。
- 新增：`test/e1_export_package_routes_test.dart`（默认装配真实 SQLite + 磁盘包目录：v2 预检/创建/清单/分块/隔离/失效 + v1 兼容）。
- `dart analyze --fatal-infos`：No issues found。
- 导入门禁：`check_imports.py --fail-on-new` → 0 new cross-module edges。
- 受影响回归：lifecycle/export/import/VRM/装配相关套件（见 PR 描述计数）。
- 客户端：见 `apps/client_flutter/evidence/r3/batch2/E1/README.md`（Before/After 与流程测试）。

## 未验证与限制

- 真机/Android、双机、真实大文件（>64 MiB）与真实远程宿主场景未验证（按排单真机项跳过并标注）。
- 导出任务为临时凭据：默认 1 小时 TTL、同账号只保留最新任务；模块停止时清理任务与包私有字节。
- 客户端大包保存为单个 zip（内存内构建，默认预算 768 MiB，超出拒绝而非截断）。
- 恢复闭环（多 AI 显式映射/创建、批次幂等、记忆引用修复）在 E1 PR2；三组记忆来源 RED 测试是 PR2 的合入阻断项，不在本 PR。

## E1 PR2（导入/恢复闭环 · 宿主侧）

宿主侧实现与口径见 [`import.md`](import.md)：迁移 1332、6 条只追加路由、批次状态机与同事务发布
（回执丢失/发布中崩溃/续跑不重复）、多 AI 显式映射与 `create:true` 预分配、按目标 AI profile 的
人格/记忆恢复、附件与 VRM 字节恢复（经 `VrmAssetService`）、非密钥 AI 配置禁用草稿、目标权限的
事务内复核。客户端 Flutter 恢复流程由客户端负责人交付，不在宿主文档范围。
