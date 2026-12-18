# R3/G3a · 本机建档、人格与时间注入 — 证据与验收说明

- 工单：`persona-g3a-fefe422eb298`（R3 排单 G3a；来源 trigger `ee003ab4bee404a48849b49f14fd2d28`）
- 基线：`main@be2fa326cef384111616a2313e60c306699350c5`（T1 #432、G1 #436/#437、G2 #438 已合并）
- 交付：2 个 PR（同一 ticket 分支族，第二片 stacked 在第一片上）
  - PR 1/2 #441：T1 时间内核下沉 `jingyu_core` + 本机资料提供器（离线建档/选 AI/读人格/绑定代次/时间与记忆来源）+ 真实 `OfficialAgentBindingProvider` 接线
  - PR 2/2（本目录所在 PR，base = PR1 分支）：`jingyu-persona` 预设绑定锁定、最终请求投影与核验、默认段/伙伴自动记忆清除契约、运行层 `bindAgentMaterial`/`revokeAgentBinding` 契约与集成同步器
- 合并：找 dsh；不启用 auto-merge。
- 无 UI 改动（不改设置页/壳层视觉），因此没有 Before/After 截图。

## 1. 公开仓库与私有侧边界

私有 DSH Android 运行时（DSH 0.3.0-rc.2 + `@deepseek-ai/dsh-agent-preset` + Cordis 预设声明 + `dsh-go-bridge` 伙伴预设）不在公开仓库。公开仓库交付**可测的契约、参考实现与运行层边界**：

| 交付 | 位置 | 说明 |
|---|---|---|
| 预设声明契约 | `packages/jingyu_core/lib/src/agent/jingyu_persona_preset.dart` | `config.id=jingyu-persona`、`interpolate:false`、`complete:true`、`suppressCompanionAutoMemory:true`、允许记忆来源仅 `owner_recall_authorization`；8 类被抑制默认段 + 9 个稳定短标记（来自私有 DSH 0.3.0-rc.2 源码事实）；人格帧 `⟦鲸言人格｜preset=jingyu-persona｜version=N｜digest=<hex>⟧ … ⟦/鲸言人格⟧`，正文按字面插入 |
| 绑定与锁定 | `packages/jingyu_core/lib/src/agent/agent_preset_binding.dart` | `AgentPresetBinding`（canonical `bindingDigest`，严格 JSON）、`AgentPresetLockRegistry`（先绑定再导入、首轮 `lockForTurn` 锁定、改人格/换 AI/撤权 `retireStale`/`revokeAccount` 旧代 `canContinue=false`；双 AI 各自绑定） |
| 最终请求投影与核验 | `packages/jingyu_core/lib/src/agent/official_request_projector.dart` | `OfficialRequestProjector`（system 约束+人格块一次、历史去重一次、记忆来源段、T1 时间尾块一次、用户输入一次；压缩/重连/撤权拒绝）与 `OfficialFinalRequestVerifier`（8 项检查，证据只含计数/digest/短标记 id） |
| 运行层下发契约 | `apps/client_flutter/lib/features/official_agent/official_agent_binding_channel.dart`、`official_runtime_client.dart`、`android/.../official/OfficialAgentBindingModels.kt`、`OfficialRuntimeChannel.kt`、`OfficialRuntimeCoordinator.kt` 等 | `jingyu/official_runtime` 新方法 `bindAgentMaterial(material)` / `revokeAgentBinding(account, aiId?)`；严格解码与回执；coordinator 校验顺序（`engine_not_running` → `account_mismatch` → `invalid_material` → `stale_generation` → driver；driver 默认诚实 `runtime_unavailable`）；代次账本（仅内存，重启由私有驱动/持久层兜底）；撤权/换号级联；同代仅运行上下文刷新可重投 |
| 集成同步器与接线 | `apps/client_flutter/lib/features/official_agent/official_agent_material_sync.dart`、`official_web_entry.dart`、`lib/app/shell_app.dart` | 本机资料快照 + `runtimeGeneration`/`sessionId` → core `AgentPresetBinding.create`（canonical digest）→ `OfficialAgentMaterial` → `bindAgentMaterial`；页面 open 前必须 accepted 才开页（否则可读脱敏错误、不开页）；身份变化/撤权/换号触发 `revokeAgentBinding`；迟到 publish 结果按身份复核丢弃 |
| 私有侧（未入库，需私有集成验证） | 私有 bundle | `@deepseek-ai/dsh-agent-preset` 声明 `jingyu-persona`（不挂 `dsh-time-context`/`dsh-agent-instructions`/companion 预设与 recall/`companion_remember`、清 `harness:identity`/coding 前缀/dev context）、私有 `OfficialRuntimeDriver.bindAgentMaterial` 实现：把绑定/人格/时间/记忆来源落到 DSH 会话并在 `turn/start` 锁定；私有 provider 插件消费绑定快照 |

## 2. 验收对照（排单 L126 与工单验收）

| 验收项 | 公开证据 | 结果 |
|---|---|---|
| 本机资料提供器（离线建档/选 AI/读人格） | `test/official_local_material_test.dart`（22）、`test/official_local_provider_test.dart`（16） | 离线建档、选 AI（G2 优先级）、白名单人格（p0/p1/p2+voice，剥离 life/proactive/reply）、加密持久化 fail-closed、时间/记忆来源 |
| `jingyu-persona` 预设绑定与锁定 | `test/agent_preset_test.dart`、`test/official_agent_binding_channel_test.dart`、`test/official_agent_material_sync_test.dart`、`OfficialAgentBindingTest`（JVM 24） | 先绑定后导入、首轮锁定、同代改人格/身份 → `stale_generation`；运行上下文刷新/stop→re-enable 同代重投；双 AI 隔离；撤权/换号级联 |
| 清除 DSH 默认段与伙伴自动记忆 | `test/official_final_request_test.dart`、`data/final-request-checks.json` 的 `dsh-default-negative` | 9 个默认标记探针全部判负（仅报告短标记 id）：harness 身份、coding 前缀、dev context、AGENTS/CLAUDE 工作区指令、DSH 时间上下文、`<system-reminder>` 注入帧、companion 人设/recall/remember；仅保留 DSH 默认人设时 `personaOnce`+`noDefaultDSHSegments` 均失败 |
| 时间与记忆来源 | `test/request_time_t1_test.dart`/`request_time_paths_test.dart`（host）、`test/official_final_request_test.dart`、`data/final-request-checks.json` | 复用 T1 快照（一请求一快照、`(scope,requestId)` 幂等、不读取设备时区、不猜地点、缺项「未知」）；记忆来源仅 `none` 或 `ownerRecallAuthorized(revision)`，无证据时明确缺席不声称有记录；`authorizationSource=local_agent_binding` 时要求 `authorizationVersion == authGeneration` |
| 最终请求：人格/历史/时间各一次 | `test/official_final_request_test.dart`、`data/final-request-checks.json` 全部 9 个场景 | `personaOnce` / `historyOnce` / `timeOnce` / `memorySourceOnce` / `userInputOnce` / `noDefaultDSHSegments` / `noDuplicateInjection` / `bindingCurrent` 全部通过 |
| 花括号卡片 | `brace-card` 场景、`official_local_material_test.dart`、`official_final_request_test.dart` | `{{user_name}}`、`{{ persona.name }}`、`{}`、JSON 片段、多行、未闭合 `{{` 逐字保留，不插值；人格正文引用 DSH 默认句/伙伴/时钟词句不误伤（`persona-quotes-dsh-and-history-clock`） |
| 双 AI | `dual-ai` 场景、`agent_preset_test.dart`、`official_local_*_test.dart` | A/B 各自绑定/请求/代次/摘要互不串；A 请求对 B 绑定核验失败；B 请求混入 A 的历史被拒（`foreignAi`）；A/B 同时 active，切换不互废 |
| 压缩 | `compaction` 场景、`official_final_request_test.dart` | `forCompaction` 保留人格/当前约束/记忆来源，取新快照与新 requestId；各段仍各一次；`compaction` 请求复用同 requestId 被拒 |
| 重连 | `reconnect` 场景、`official_final_request_test.dart`、`official_agent_material_sync_test.dart` | 同 `(binding,scope,requestId)` 重放（`replayed=true`、同 `snapshotId`、段数不变、不重复注入）；材料逐字节幂等；运行重启新 `runtimeGeneration` 新快照 |
| 撤权 | `revoke-and-persona-change` 场景、`official_final_request_test.dart`、`official_agent_material_sync_test.dart`、`official_web_entry_test.dart`、JVM `OfficialAgentBindingTest` | 撤权后 `project` 抛 `revoked`、verifier `bindingCurrent=false`、`canContinue=false`；旧代不重绑；撤权/换号触发 `revokeAgentBinding`；publish 被拒不开页 |
| 完整系统段只内部处理 | `data/final-request-checks.json`、`samples/g3a_final_request.json`、本 README | 证据/样本/verdict 只含计数、digest、检查 id、短标记 id；已扫描确认不含人格正文、系统段、历史/记忆/用户输入文本；`toString` 与异常只输出字段路径/摘要 |

## 3. 最终请求证据（脱敏）

`data/final-request-checks.json` 由公开工具生成，可复现：

```bash
cd packages/jingyu_core
dart run tool/g3a_evidence.dart > ../../apps/client_flutter/evidence/r3/batch1/G3a/data/final-request-checks.json
```

9 个场景（`brace-card`、`dual-ai`、`compaction`、`reconnect`、`revoke-and-persona-change`、`dsh-default-negative`、`persona-quotes-dsh-and-history-clock`、`unknown-time`、`legacy-unknown-history-time`）全部符合预期：

- `brace-card`：`ok=true`、`personaBlocks=1`、`historyTurns=3`（同正文不同 ID 各一次）、`memorySegments=1`（`ownerRecallAuthorized` revision=3）、`timeTailSegments=1`、`userInputSegments=1`、`markerIds=[]`、`bracesPreservedLiterally=true`
- `dual-ai`：A/B 各自 `ok=true`，`distinctBindingDigests=true`、`distinctPersonaDigests=true`，A 请求对 B 绑定核验失败（`bindingCurrent`/`personaOnce` 等），B 混入 A 历史被拒（`foreignAi`）
- `compaction`：`ok=true`、`compaction=true`、`previousSnapshotId=true`、`newSnapshot=true`、约束与记忆来源保留
- `reconnect`：`ok=true`、`replayed=true`、`sameSnapshotId=true`、`sameSegmentCount=true`
- `revoke-and-persona-change`：撤权/改人格后 `project` 拒绝（`revoked`/`retired`），撤权前请求以 `revoked=true` 复核 `bindingCurrent=false`，`canContinueAfterRevoke=false`、`canContinueAfterPersonaChange=false`
- `dsh-default-negative`：9 个探针全部 `ok=false` 且各自 `expectedMarker` 命中（仅输出短标记 id）；用 harness 身份替换人格块时 `personaOnce`+`noDefaultDSHSegments` 均失败
- `persona-quotes-dsh-and-history-clock`：人格正文引用 DSH/伙伴/时钟词句时仍 `ok=true`、`markerIds=[]`；历史中注入的 DSH 时钟/提醒帧被拒（`defaultMarker`）
- `unknown-time`：缺 IANA/偏移/地点时 `localTimeUnknown=true`、`zoneUnknown=true`、`locationUnknown=true`、`noGuessedZone=true`
- `legacy-unknown-history-time`：旧历史缺时间戳保留并标 `[时间未知]`

`data/final-request-checks.json` 仅含计数、digest、检查 id、短标记 id；已用脚本确认不含测试人格正文、花括号片段、记忆文本、默认段原文或用户输入。

## 4. 实际执行的检查（本地）

环境：Windows x64；Dart 3.14.0 / Flutter 3.50.0；JDK 21 / Gradle 9.5.0（`--offline --no-daemon`）。

| 范围 | 命令 | 结果 |
|---|---|---|
| core 包 | `cd packages/jingyu_core && dart pub get && dart analyze --fatal-infos && dart test` | **No issues found**；**145/145 通过**（既有 52 + 新增 93） |
| host 回归 | `cd apps/host && dart pub get && dart analyze --fatal-infos && dart test test/request_time_t1_test.dart test/request_time_paths_test.dart test/agent_core_supervisor_test.dart` | **No issues found**；**53/53 通过** |
| client 静态分析 | `cd apps/client_flutter && flutter pub get --enforce-lockfile && flutter analyze --no-pub` | **No issues found** |
| client 测试 | `flutter test --no-pub test/official_web_models_test.dart test/official_web_scripts_test.dart test/official_web_controller_test.dart test/official_web_screen_test.dart test/official_web_entry_test.dart test/official_runtime_client_test.dart test/official_local_material_test.dart test/official_local_provider_test.dart test/official_agent_binding_channel_test.dart test/official_agent_material_sync_test.dart` | **265/265 通过**（`official_local_material` 22、`official_local_provider` 16、`official_agent_binding_channel` 16、`official_agent_material_sync` 13、`official_web_entry` 24（既有 17 + G3a 7）、`official_web_models` 32、scripts 32、controller、screen、runtime_client 8） |
| 壳层回归 | `flutter test --no-pub test/chat_favorites_route_test.dart test/favorites_crud_test.dart` | **13/13 通过**（G2 时 101/101 含 controller 复核，见 PR 说明） |
| Android JVM | `cd apps/client_flutter && flutter build apk --debug --config-only && cd android && ./gradlew :app:testDebugUnitTest --no-daemon --offline` | **BUILD SUCCESSFUL**；9 个测试类 **134 tests, 0 failures, 0 errors, 1 skipped**（既有 Live2D skip）；新增 `OfficialAgentBindingTest` 24/24，既有 G1/G2 测试 110 项全过 |
| 架构门禁 | `python tool/architecture/check_imports.py --repo-root . --policy tool/architecture/import_policy.json --baseline tool/architecture/import_baseline.json --fail-on-new`；`python -m unittest discover -s tool/architecture -p 'test_*.py'` | **0 new cross-module edges（106=106）**；10 tests OK |
| 证据生成 | `cd packages/jingyu_core && dart run tool/g3a_evidence.dart > …/data/final-request-checks.json` | 17,316 字节、9 场景、内容脱敏扫描 0 命中 |

CI 状态记录在 `checks.json`（PR 运行结束后更新）。

## 5. 限制与待验（诚实边界）

1. **私有 DSH 运行时未在公开环境执行**：本仓没有 `@deepseek-ai/dsh-agent-preset`、Cordis 预设声明、私有 `OfficialRuntimeDriver` 实现与真实模型请求抓包。公开层验证的是：预设/绑定/锁定/默认段清除/最终请求投影与核验的**参考契约与实现**、本机资料与绑定代次、运行层下发/撤权/旧代栅栏的 Dart+Kotlin 行为。真正把 `jingyu-persona` 预设装载进 DSH 0.3.0-rc.2 并在真实模型请求中抓取「人格/历史/时间各一次、无默认人设」需在私有集成构建 + 真机完成，属私有集成证据；本目录不声称已验证该项。
2. **候选默认段标记来自对 DSH 0.3.0-rc.2 / 私有 companion 源码的既有核对**（见 `evidence/r3/batch0/G0/isolation-review.md` 与 G3a 设计记录），若私有 bundle 锁定版本或补丁变化，需同步更新 `suppressionMarkers` 并重跑负例。
3. **历史种子不在 G3a**：`history` 由 G3b 的 Host 桥导入/映射提供；本 PR 只定义最终请求中历史段的投影、去重与来源/时间标注，并用测试历史覆盖。
4. **记忆召回未在 G3a 实现**：只标注来源与授权证据（`none` / `ownerRecallAuthorized(revision)`）；实际召回仍走鲸言 `MemoryRecallService` + `owner_recall_authorization`（G4a 工具/审批路径），DSH 不自动写记忆、不挂 companion 自动记忆。
5. **运行层代次账本为进程内存**：`OfficialRuntimeCoordinator` 的绑定账本在进程重启后丢失；公开层不假装持久，重绑/旧代拦截由私有驱动/持久层兜底（已写入类注释）。
6. **预设的 `modelScope`**：G3c 负责本机模型/联网模型绑定；本 PR 仅携带受限 `modelScope`（`restricted:true`）与默认空列表。
7. **JVM 通道装配层**：`OfficialRuntimeChannel.onMethodCall` 的 Android MethodChannel 装配没有 JVM 单测（与 G1 相同，需 Android 组件）；参数/语义解码全部在纯 JVM 层测试，通道代码由 `:app:compileDebugKotlin` 编译验证。
8. **首次离线授权**：无 UI 入口，生产首启只从 chat vault 缓存水合档案、不自动授权/不自动触网；离线建档/授权/撤权由 `OfficialLocalAgentService` API 提供并测试。
9. **未在真机/模拟器运行**：无设备端到端证据；需私有集成包按 G3a 验收顺序补抓最终请求（抓包只留私有环境，公开证据只放计数/digest/判定）。

## 6. 回退

- 两个 PR 相互独立于其他单元：撤销即移除本目录与相关新增文件、回退 `official_web_entry.dart`/`shell_app.dart`/`official_runtime_client.dart`/`official_runtime_*` Kotlin 增量、`packages/jingyu_core` 的 `agent/` 与 `request_time` 文件及 host shim 改动。
- 无 DB 迁移、无旧数据改写；不触达既有聊天/生活/主动行为；G2 占位绑定与 G1 既有行为在未注入新回调时逐字不变。
