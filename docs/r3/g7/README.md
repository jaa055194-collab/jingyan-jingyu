# R3/G7 PR1：独立运行、隔离与换机恢复（客户端）

- 基线：`main@8227f63d`（E2 #496 合入后；与 E1/G7 初问时 main 不同，已按 GPT 建议从最新 main 开分支）。
- 分支：`agent/r3-g7/continue-r3-9fbd3809b5ad`。
- GPT大人 00:32 重新批准 G7 按 PR1（客户端独立运行/隔离/换机恢复）→ PR2（宿主+客户端执行权租约与原子交接）两个独立 PR；PR1 补充验收：localOnly 无账号新机启动、零历史注入/零写回、运行时校验侧栏/最近/搜索/导出/分叉/子任务；JSONL/分代日志/派生索引/工作区按账号+AI隔离；迁移包保留映射/任务进度/稳定操作标识/模型索引、排除设备绑定/凭据/待审批/旧租约、恢复后重新鉴权/缺模型提示/未决操作先核对；G5 续跑等新运行代次 RUNNING 并复验账号/授权/槽位/revision；遥测关闭积压日志禁重传。
- 本 PR 不新增/修改 UI 画面（无 Before/After 截图要求）；无新迁移号（PR2 预留 1334）。

## 交付内容

### 1. 运行时模式与 effective owner
- `official_runtime_mode.dart`：`OfficialRuntimeMode {hostBound, localOnly}`、原因（`no_account`/`no_host_config`/`user_local_only`）、`OfficialRuntimeModeStore`（`ClientPersistence` 持久化 + 内存测试实现）、稳定合成 owner `local_<hex>`；`resolve()` 依据登录账号/host 配置解析，`chooseLocalOnly`/`enterLocalOnly`/`bindHost` 显式切换；`clearHostBinding` 供登出/撤权/删除失效；默认空 store 仍为 hostBound，旧行为不变。
- `shell_view_model.dart` 默认 getter 保持所有测试替身 hostBound；`runtime.dart` 在启动/登录/登出/会话拒绝后解析并暴露 `officialRuntimeMode`、`officialLocalOnly`、`officialOwnerAccountId`；`officialOwnerAccountId` 在 hostBound 为已登录账号，localOnly 为合成本地 owner（**不修改 `connectedAccountId`**，普通聊天/生活/主动消息不受影响）。
- `official_web_entry.dart`、`official_local_provider.dart`、`official_session_sync.dart` 改用 effective owner；localOnly 下不访问宿主历史/写回/同步，使用本地档案。

### 2. localOnly 零历史注入、零自动写回与缺失模型提示
- `official_history_source.dart`：`RuntimeOfficialHistorySource(isLocalOnly: ...)` 在 localOnly 返回空快照（0 turns/cutoff 0/revision 0），不触碰宿主 runtime；hostBound 路径不变。
- `official_session_preparer.dart`：localOnly 忽略宿主 seed，构建空历史/空系统头 seed，`prepareSession` 只接受 0/0 边界；`commitTurn` 返回空回执且不调用写回。
- `official_turn_writeback_coordinator.dart` / `official_turn_writeback_store.dart`：localOnly 下 `commitTurn` 空回执、`retryPending` 0、共享/审批写回抛 `R3Error('local_only')`；store 所有变更抛 `OfficialTurnWritebackLocalOnlyException` 且不落盘；hostBound 行为与 operationKey 不变。
- `official_model_router.dart`：新增 `configStatus({ownerAccountId, aiAccountId, requestedModelId})` → `OfficialModelConfigStatus {ready, reason, action, modelId, providerId, backend, requiresConfig}`，缺模型/未授权/撤销分别给出 `configureModel`/`selectModel`/`reauthorize` 配置入口动作；既有 `complete()` 错误码保留。

### 3. 设置白名单与运行时身份权限门
- `official_settings_policy.dart`：`OfficialSettingsPolicy.standard` 允许 5 类（外观、编辑/输入、会话导航、已批准工作区、授权模型选择）；其余（账号/登录/设备凭据、人格/记忆范围、模型凭据/预算/用量/配额/权限授予/插件/MCP/云连接）为 hidden/disabled 并带 `jingyu://settings/...` deep link；`evaluateRoute`/`canNavigate`/`evaluateModelSelection` 拒绝受管或未知路由与未授权模型。
- `official_identity_gate.dart`：每次调用重读 active identity、mapping store、generation；`sidebar/recent/search/exportSession/forkSession/subtask/workspace` 校验账号+AI+活跃映射+代次/授权；stale/revoked/retired/跨账号/跨 AI 拒绝；fork 生成高于源与所有 tombstone 的新 generation（调用方落库）；子任务不得提升审批层级；工作区词法包含于已批准根（POSIX/Windows/UNC 大小写与 traversal 规则）；拒绝时给恢复提示。

### 4. 迁移包与换机恢复
- `official_migration_bundle.dart`：`OfficialMigrationBundleCodec.encode/decode`，manifest + SHA256SUMS + 文件大小/摘要/重复/缺失/多余/超限/版本（仅 v1，旧版拒绝）/路径校验；允许域 `mappings/taskCheckpoints/unresolvedOperations/approvedMemories/fileIndex/modelIndex/sessionArchives`；禁止域（设备凭据/设备绑定/执行租约/待审批/出站队列/凭据/token/KEK 等）出现即拒绝；manifest 必须声明排除设备凭据/执行租约/待审批/出站队列；`unresolvedOperations` 始终 read-only；`modelIndex` 可标 missing。
- `official_migration_restore.dart`：`OfficialMigrationRestoreService.restore` 校验→staging→绑定重建（`bindingRebuilder` 由 E1 mapping/本地档案提供）→映射重写（新 session、generation 递增、新 auth/persona 戳；retired/revoked 保留 tombstone 不复活；旧 session/generation fenced）→会话归档导入（null importer/旧 session id → `needs_rebuild`，不激活）→任务检查点 PENDING/execution_unknown（过期保持过期）→未决操作持久化只读、可按 operationKey 阻断/显式独立本地任务→单次发布（映射/索引/批次/回执同事务语义），重复导入返回原回执；确定性 batchId；严格绑定缺失 fail-closed。
- `official_session_mapping.dart`：新增迁移导出/导入计划与执行、logout/revoke/delete 失效（tombstone 保留、late writer 仍被 fence）、缓存清理 key 列表；迁移导入源 map 的 sources 现从导出源正确带入（修复初始实现丢 sources 的问题）。
- `official_task_recovery.dart`/`_bridge.dart`：任务检查点模型/导出/导入/清理端口（`OfficialTaskCheckpointPort`，native 方法待补）；导入仅非终态未过期项转 PENDING + execution_unknown + 需确认，过期保持过期；`OfficialHandoverGate` 仅在新运行代次 RUNNING、账号一致、授权有效、槽位/revision/session 匹配且未过期时允许续跑；`invalidateIdentity` 撤销许可/回收 offer/撤下任务行。

### 5. 私有 DSH 隔离契约（Kotlin）
- `OfficialDataIsolationContract.kt`：`<dataDir>/official/<accountId>/<aiId>/{sessions,logs,indexes,workspace}` 路径布局/安全段校验/`inspectIsolation`/`purgeIdentity`/`exportSessionArchive`/`importSessionArchive`/`TelemetryState` 与 `validateTelemetryOff`（关闭遥测时积压日志不得上传）。
- `OfficialMigrationBundle.kt`：Dart 侧允许/禁止域与归档路径策略镜像。
- 未改 `AgentLocalSlots.kt`/`OfficialRuntimeCoordinator.kt`/`MainActivity.kt`/`PrivateAiVault.kt`；native `exportCheckpoints/importCheckpoints/purgeCheckpoints` 与真实 DSH JSONL/分代日志/工作区/遥测积压网络行为未在真机/私有构建验证。

### 6. 接线
- `runtime.dart`：启动/会话恢复/登出/切换/会话拒绝时解析模式；登出/owner 切换调用完整生命周期失效；`confirmAgentResume`/任务恢复使用 effective owner；localOnly 下 `_agentAuthorizationValid` 允许合成 owner（仍要求控制器就绪、未锁定、未被拒）。
- `shell_app.dart` 与独立 localOnly 页共用 `OfficialAgentHost.create(model)`：`RuntimeOfficialHistorySource`、`OfficialTurnWritebackCoordinator`、`OfficialSessionPreparer`、settings policy、identity gate、mapping/writeback store 均由 host 构建；销毁走 `host.dispose()`，注入型 host 不重复 dispose。

### 7. 独立 localOnly 入口、建档与缺模型提示（本轮补齐）
- `OnboardingScreen` 在 `officialLocalOnly` 下新增「本机 Agent（离线，无需登录）」入口（key `onboarding-local-agent-entry`），无账号新机可直接进入独立 Agent 页，不需要登录宿主；hostBound/旧测试保持原行为。
- `OfficialLocalAgentScreen` 提供独立离线页：开关、打开/返回/关闭、离线说明；首次使用显示「尚未创建本机 AI」卡并提供「创建本机 AI（本机小鲸）」（`OfficialAgentHost.createLocalProfile`，`LocalAgentAuthorization.local`，不触宿主）；创建后显示本机 AI，并可按 `OfficialModelRouter.configStatus` 给出缺模型提示与「配置模型」入口（默认打开 `AndroidLocalModelScreen`）。
- `OfficialAgentHost.create(model)` 成为共享构建（shell 与独立页同一路径），包含 settings policy + identity gate；shell 内联构建已切换到该 host。
- Before/After 截图证据：`apps/client_flutter/evidence/r3/batch2/G7/`（基线 `main@8227f63d` 与本分支同场景、同 viewport/theme；390x844 light + 1280x960 dark；`before/onboarding{,-bottom}` 与 `after/…`、`after/local-agent-screen-…`，README 记录命令与限制）。

### 8. 页面层强制接入（本轮补齐）
- `OfficialWebController` 注入 `OfficialSettingsPolicy.standard` 与 `OfficialIdentityGate`（通过 `OfficialAgentController.controllerFactory`），旧测试默认不变。
- 设置白名单：`settingsPolicyScript` 在每次页面 finish/重载/重进时幂等注入，隐藏/禁用受管设置项，拦截受管/未知 `/settings/...` 导航与点击（含 pushState/replaceState/popstate），上报 `settingsApplied/settingsBlocked`；控制器拒绝受管路由，不允许转发。
- 身份门：`open/reenter/locate/reveal/ready-open` 与页面发起 `identityGuard` 都先重验 `OfficialIdentityGate`；拒绝时保持掩码/返回 `identityGateRefused`，不执行任何 runtime/页面副作用；拒绝码含 stale/revoked/retired/cross-account/AI、旧代次、未批准工作区等。页面可见新增文案只有新分支「当前身份或授权已失效，需要重新进入本机 Agent。」（其余既有 UI 不变）。
- 已知缺口：设置 DOM 隐藏依赖页面包装器暴露 `data-settings-id/data-settings-entry` 等标记；`location.assign/window.open/整页刷新` 到受管路由需 native `OfficialWebRules.kt`/可信扩展兜底（控制器与脚本已记录并上报）；fork 由门返回 plan，fence/commit 在 mapping store/coordinator 侧（当前由现有流程处理；控制器不写库）。

### 9. 生产失效与迁移编排（本轮补齐）
- `OfficialAgentLifecycle`：logout/switch/revoke/delete 依次退役本地绑定 → 映射失效+防复活 → 清缓存 keys → 撤销 G5 许可/offer → 清检查点 → 清未决操作 → 清写回台账 → 撤销 runtime owner；每步结构化结果，失败不阻塞其余步骤。
- `runtime.dart` 登出/账号切换已接入该生命周期（沿用旧 owner 的 snapshot persistence），登出与切换都会让旧 owner 的映射/许可/检查点/写回/绑定失效；AI 级 revoke 与删除入口仍待后续接入（native 检查点无 AI 归属，撤销会 owner-wide 清理，已记录）。
- `OfficialMigrationFlow`：真实导出（mapping store + checkpoint port + 未决操作 + 注入 memories/file/model index + private archive exporter）/真实恢复（bounded unzip + codec + restore service + bindingRebuilder/E1 适配）；缺端口/旧版本/超限/损坏/重复导入/缺模型均如实报告；导出/恢复当前以服务 API 暴露，未接 UI 文件选择（模型缺省提示已接）。
- Kotlin `AgentLocalSlotEngine.checkpointSlots/importCheckpoint` 与 `AgentTaskRecoveryChannel.exportCheckpoints/importCheckpoints/purgeCheckpoints` 已实现（android-jvm CI 测试）；真实私有 DSH 会话归档导出/导入与按账号+AI 数据目录/遥测执行仍未验证（契约 + Dart/Kotlin 端口）。

## 验证（实际执行）

见 `docs/r3/g7/verification.md` 与 PR 描述最新记录；本地执行新增 8 个测试文件与受影响 official 既有套件，analyze 全量 clean。

## 未验证与限制

1. 真实设备、真实换机、私有 DSH 构建、真实 JSONL/分代日志/派生索引/工作区隔离执行、真实遥测/积压日志网络行为未验证；本 PR 以注入端口/替身与真实映射/任务存储验证。
2. localOnly 本机档案持久化依赖 `runtime.shell.persistence`（无账号时 guest snapshot）；登录后本地 owner 数据不在宿主账号快照内可见，登出回到 guest 可恢复；真实跨重启/多账号行为未在真机验证。
3. 页面层限制：受管 DOM 隐藏依赖页面包装器暴露 `data-settings-id/data-settings-entry`；`location.assign/window.open/整页刷新` 到受管路由需 native `OfficialWebRules.kt`/可信扩展兜底；fork 由 gate 生成 plan，fence/commit 由 mapping store/coordinator 侧执行；workspace 未配置已批准根（当前拒绝所有工作区路径，fail closed）。
4. 迁移导出/恢复以服务 API（`OfficialMigrationFlow`）接入，无独立导出/恢复 UI 与文件选择；真实私有 DSH 归档导出/导入、E1 宿主适配与 native 私有驱动执行未验证（缺端口/失败均如实 `needs_rebuild`/`skipped`/`rejected`）。
5. 真实账号登出/撤权/删除全链路、AI 级 revoke（native 检查点 owner-wide over-purge）、删除/本地档案持久化/真实设备行为未在真机验证。

## G7 PR2：执行权租约与原子交接（宿主 + 客户端）

PR2 实现与验证记录见 [`execution-handover.md`](execution-handover.md)：迁移 1334（执行权租约 / operationKey 台账 / 交接事件）、`AgentExecutionLease`（claim/renew/freeze/reconcile/switch/release/revoke + 断言）、领取与写回 fence、控制路由、E2 证据镜像与恢复屏障、客户端 `official_execution_lease.dart` 与 `OfficialHandoverGate` 服务端代次复验。七组阻断验收、三条件与未验证边界在该文件中逐条列明。

## V2 候选复核（2026-12-27）

- 候选 `8d7f0747` 的宿主 `agent_execution_lease_test` 12/12、`agent_execution_operations_test` 5/5、`agent_execution_routes_test` 5/5 在 CI run `52029410031` 全绿；G8 退役后仍保留租约/operations 路由与迟到回执 evidence-only 语义。
- `agent_retirement_test` 2/2、`agent_history_module_test` 4/4、`g8_writeback_fence_test` 2/2 覆盖旧执行链不复活、旧客户端控制路由 410 而 G7 继续可用、冻结/错误持有者/撤权写回被拒。
- 上述证据是公开层自动化，不是私有 DSH 真机交接、真实远程宿主、外部 operationKey 查询或真实扣费回执。私有包补验仍按 [`execution-handover.md`](execution-handover.md) 与 [`isolation-contract.md`](isolation-contract.md) 执行；V2 索引见 [`../v2/README.md`](../v2/README.md)。
