# R3/E1 PR2（账号导入导出与多 AI 恢复 · 宿主导入侧）

- 基线：`main@20b901af`（E1 PR1 导出侧已合入）。
- 分支：`agent/r3-e1-import/continue-r3-9fbd3809b5ad`。
- 范围：v2 导入包闭环（登记 / 分块上传 / 预检 / AI 映射 / 发布 / 状态），多 AI 显式映射与
  `create:true`、记忆来源重建、附件与 VRM 字节恢复、非密钥 AI 配置草稿、批次幂等与续跑。
- 不在本片：客户端 Flutter 恢复流程（`apps/client_flutter/**`，客户端负责人）。

## 迁移

`1332`（`lifecycle/import_package_migrations.dart`，已登记进 `defaultMigrationPlan()`）：

- `import_batches`：批次状态机、逐文件上传进度（已写区间/已上传字节/是否已核验）、
  冻结映射、预分配身份、源 AI profile、声明缺件、blockers/problems、最近回执；
  `UNIQUE (owner_account_id, package_digest, mapping_version)`。
- `import_object_map`：批次内「源对象 → 目标对象」映射（AI 身份、persona、conversation、
  message、provider、binding、model）。

版本号：1330/1331 被人格重塑 PR-1 占用，本片取 1332；**推送前需再核对 main 与在途 PR 的最大占号**。

## 路由（只追加，v1 路由与 wire 形状不变）

| 方法 | 路径 | 说明 |
|---|---|---|
| POST | `/lifecycle/import/packages` | 登记 `{manifest, sha256sums[, mappingVersion, confirmCreateCopy]}`；返回 `batchId/state/packageDigest/mappingVersion/files[]/totalBytes`，新版本副本追加 `newCopy/copyOf` |
| POST | `/lifecycle/import/packages/{batchId}/chunks` | `{path, offset, dataBase64, sha256}`；同位置同内容幂等，内容/位置冲突 409 |
| POST | `/lifecycle/import/packages/{batchId}/preflight` | 只读校验 + 映射预检：`ready/files/sourceAiProfiles/declaredMissing/blockers/problems/counts` |
| POST | `/lifecycle/import/packages/{batchId}/mapping` | 冻结 `{aiMapping:{source:{targetAiProfileId}|{create:true}}}`，分配 `mappingVersion` |
| POST | `/lifecycle/import/packages/{batchId}/commit` | 发布；已发布重试直接返回原回执 |
| GET | `/lifecycle/import/packages/{batchId}` | 状态/进度/失败原因/最近回执 |

跨账号/未知批次一律 404；JSON 请求体继续受 1 MiB 限制（建议 256 KiB 分块）。

## 状态与幂等

`staged → mapped → publishing → published/failed`。

- **登记**逐文件校验相对路径、长度、sha256、重复项、总量上限；`manifest.json` 摘要必须与
  SHA256SUMS 一致，SHA256SUMS 必须恰好覆盖 `manifest.json` + 全部数据文件。同 owner 同
  packageDigest 默认登记幂等（返回该包最新映射版本对应的批次）。
  - **新映射版本（换映射另建副本）**：请求可带可选字段 `mappingVersion`（int ≥ 1）与
    `confirmCreateCopy`（bool）。`mappingVersion` 必须大于该 owner+包既有最大版本；等于既有批次版本
    时幂等返回该批次；小于/等于最大版本但无该版本批次 → 409；有新版本但未带 `confirmCreateCopy:true`
    → **409 明确告知会再创建一份数据副本**（body：`{error:'conflict', reason:'confirmCreateCopyRequired',
    willCreateCopy:true, mappingVersion}`，不建任何批次）；确认后创建独立新批次（预留该版本号、
    独立暂存目录与对象映射），响应追加 `newCopy:true` 与 `copyOf:<上一版本 batchId>`；同一显式请求
    重复提交返回同一批次。新版本发布的是**第二份数据副本**（会话/消息按冲突改名新增，同 owner 既有
    记忆/附件/人格不覆盖、不重复），旧版本批次与数据保持不动。
- **分块**：同位置重传比对既有字节，相同幂等、不同 409；整文件写满后按声明摘要核验
  （`verified`），不符不删字节，由预检报 `fileChecksum`。
- **预检**：`declaredMissing`（manifest/索引明确声明导出时缺失的字节）**不是** blocker；
  manifest `files[]` 列出但包内缺件或长度/摘要不符才是 blocker（`fileMissing` /
  `fileSize` / `fileChecksum`）。声明了当前宿主不支持的域 → `domainUnsupported`（fail-closed）。
- **映射**：漏映射 400；未知/非本账号/停用/已转交目标 400；重复目标 409；同 mappingVersion
  换映射 409；同映射幂等返回同一版本。`create:true` 预分配目标账号/profile id 并持久绑定批次
  （发布成功前不对外可见，续跑/重试复用同一预分配）。显式登记时**预留版本号**的批次冻结映射时
  沿用该预留版本（不再自增）；未冻结映射的预留批次不得直接发布（409）；`mappingVersion=0` 的普通
  批次首次冻结为版本 1。
- **发布前权限复核**：冻结映射之后目标仍可能被停用/转交，因此 `publish()` 在事务前快速复核
  一次（失败即零写入，连模型恢复都不做），并在发布事务内**再复核一次**（`ai_profile` 存在、
  AI 账号 `kind='ai'` 且 `disabled=0`、`ai_operator.operator_id=owner`、owner 为有效 human；
  同时校验目标 profile 不重复），否则 `targetProfileUnavailable` / `duplicateTargetProfile`
  冲突失败、保留批次可重试。
- **发布**：数据写入、对象映射与回执在**同一数据库事务**落库并把批次置为 `published`：
  - 提交成功但回执丢失 → 重试读到 `published`，直接返回原回执（不重复写入）；
  - 发布中进程崩溃 → 重启时 `recover()` 把 `publishing` 回退为可重试（`mapped`/`staged`），
    事务已回滚，不会重复建 AI/消息/记忆；
  - 失败保留已上传文件与冻结映射，从失败阶段重试。

## 恢复口径

- **多 AI**：源 AI profile 由 `persona.json` / `memories.json` / `ai_config.json` 汇总。
  人格按目标 AI profile 判定冲突（`hasPersona` 不再按整个 owner）；多个来源人格卡按映射逐个恢复，
  目标已有卡则保留并报告。
- **记忆**：按来源 AI profile 分组写入对应目标 profile，scope/source/about 重映射；
  来源链接只由本批次实际写入的消息映射重建（含原 ID 不变），分别统计
  `memorySourceMissing` / `memoryWatermarkHits`（命中删除水位的源消息在换号前过滤，不复活）。
- **附件**：v2 字节走暂存文件（不经 base64 传输），仍校验长度与 sha256；同 id 同 owner 同
  sha256 跳过，异内容/异 owner 整体拒绝。
- **非密钥 AI 配置**：只写白名单（providers 名称/清洗后端点/capabilities、catalog、
  bindings、params）。不含密钥/掩码/认证头/带凭据 URL/用量/预留/授权/设备路径/T2；
  含密钥 provider 以**禁用草稿**承接（`enabled=0`、常量占位密文
  `encrypt('pending-credential', aad:'<owner>:<providerId>:api_key')`、`key_mask='****'`，
  不复制源密文/掩码），设备本地回环端点按缺件承接并报告；provider 同 id 异内容改名承接；
  绑定冲突保留目标并报告。
- **VRM**：经装配层适配的 W7 `VrmAssetService`（与上传共用配额/串行裁决）恢复，不直接写存储层；
  默认私有；按源 assetId 幂等（同摘要已存在即跳过，异内容改名）；失败删除本次新建资产。
- 架构：`lifecycle` 不依赖 `world`，模型端口（导入/导出）都在 `composition` 适配；
  `check_imports.py --fail-on-new` → 0 新增跨模块边。

## 验证（实际执行）

`apps/host` 下：

- `dart test test/e1_import_package_routes_test.dart` → **4 passed / 0 failed**（roundtrip 全流程、
  中断续跑/回执丢失/校验和 blocker/声明缺件/非法映射/v1 wire、冻结后目标失效复核、新映射版本
  `mappingVersion`+`confirmCreateCopy` 建副本/幂等/跨账号不可见）。
- `dart test test/e1_import_package_migration_test.dart` → **2 passed / 0 failed**（1331→1332 升级、
  唯一约束与外键）。
- `dart test test/e1_memory_conflict_repro_test.dart` → **3 passed / 0 failed**（三组 RED 转绿，未删减断言）。
- `dart test test/e1_memory_conflict_repro_test.dart test/e1_export_package_test.dart test/e1_export_package_routes_test.dart test/e1_import_package_migration_test.dart`
  → **11 passed / 0 failed**（Q5 改动不触及 v1 路径，未重跑此组）。
- `dart test test/memory_export_import_test.dart` → **7 passed / 0 failed**（口径调整后）。
- 12 文件基线（owner_data_export / export_import / export_preflight / sqlite_import_sink /
  lifecycle_import_sqlite / persona_export_import / memory_export_import / attachment_export_import /
  chat_history_export_source / default_host_chat_export / vrm_asset / vrm_chunk_contract）：
  - 默认并发全量（最终树）：**129 passed / 0 failed**（exit 0）。
  - 串行 `-j 1`（无并发 dart 测试）：**128 passed / 1 failed** — 唯一失败是
    `default_host_chat_export_test` 在机器高负载下触发其 3 分钟 `TimeoutException`（无断言失败）；
    该文件单独复跑 **1 passed / 0 failed**（3:12，exit 0），A-02 四个用例在串行运行中全部通过。
- 装配/lifecycle 回归（default_assembly_order、lifecycle_module、lifecycle_routes、
  lifecycle_migrations）通过；`host_models_assembly_test` 的迁移清单断言补 1332 后单独复跑
  **1 passed**（`--timeout 300s`；默认 30s 在高负载下会超时）。
- `dart analyze --fatal-infos lib` 及新增/改动测试 → **No issues found**。
- `python tool/architecture/check_imports.py --fail-on-new` → **0 new cross-module edges**
  （baseline 106、current 104）。

`host_models_assembly_test.dart` 的另一个用例（`trusted process worker configuration assembles
runtime without starting a child`）在本沙箱里出现过失败/挂起：它不涉及本片的改动域
（models 装配），同文件批跑通过，按环境性不稳定项记录，不作为本片回归。

## 基线口径调整（不是回归）

`memory_export_import_test.dart` 的「干净宿主导入」用例原本断言：目标库已存在同 ID 消息时，
记忆来源链接按**目标存在性**建立（`mem-*:m-src-1`）。E1 PR2 的固定口径是来源链接只由
**本批次实际写入的消息映射**重建，因此该用例改为断言链接为空、`memorySourceMissing=3`，
并新增两条分组计数。`default_assembly_order_test.dart` 的精确迁移清单追加 1332。

## 未验证与限制

- 真机/双机/真实大文件与远程宿主场景未验证（按排单真机项跳过并标注）。
- 附件 blob 与模型字节在进程崩溃时可能残留孤儿文件（事务回滚只清理数据库行与本次已写
  blob 的正常失败路径）；重试会覆盖同路径内容，不产生重复索引行。
- 会话类型/名称仍按 v1 口径承接为 owner 可见的 `joined` 会话（导出包未携带会话元数据）。
- 供应商草稿需要用户重新填写密钥与端点后才能启用（设计如此，不是缺陷）。
