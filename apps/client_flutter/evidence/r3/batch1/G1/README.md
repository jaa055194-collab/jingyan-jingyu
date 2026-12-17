# R3/G1 · 安装与开关状态机

- 工单：`b065ea8cc710ae51c41b4e3fec7dc070`（R3 G1，D 主责、Q 协作；前置 G0 #421、B1 #422/#423 已合并）
- 交付：两个堆叠 PR
  - 1/2 运行层协调器：`agent/r3-g1-runtime/switch-g1-b065ea8cc710`（证据快照：`runtime-coordinator.json`，17 项协调器用例 / 当时全量 59 项 JVM 测试，仅代表 1/2 提交时点）
  - 2/2 停止与退出核验：`agent/r3-g1-stop-exit/switch-g1-b065ea8cc710`（证据：`stop-exit.json`；含对协调器的追加修正与 29 项停止/退出用例，最终 JVM 全量 88 项）
- 基线：`main@be32e1a7`（合并时以 GitHub merge ref 为准；只新增/追加 `official` 包、客户端 official_agent 与证据，不触碰既有调用点）
- 环境：Windows x64、Dart 3.14.0 / Flutter 3.50.0、JDK 21、Gradle 9.5.0（`--offline --no-daemon`）

## 1. 生产改动

### 1.1 Android 原生运行层（Kotlin，`apps/client_flutter/android/app/src/main/kotlin/com/jingyu/client_flutter/official/`）

| 文件 | 职责 |
|---|---|
| `OfficialRuntimeModels.kt` | 阶段、B1 对齐回执、持久记录、七类退出证据、启动信息、`OfficialRuntimeDriver` 原生驱动边界、`OfficialRuntimeStore`/`OfficialRuntimeScheduler` 接口。纯 JVM，无 Android import。 |
| `OfficialRuntimeCoordinator.kt` | 单一串行协调器（单 actor 队列）：持久开关意愿/账号/运行代次/安装版本；同代幂等与重复开启合并；快速开关按代次串行；安装中关闭撤销启动意图并在安全边界清理；启动中关闭排队停止并由代次丢弃迟到 `onReady`；切号/异账号关闭/撤权封旧代；停服先持久置关→阻止接单/唤醒→保存进度或取消→提交停止→逐项核验实际退出（服务/通知/进程/子任务/端口/启动授权/页面）；超时如实 `stopTimedOut` 并可重试；冷启回收/强停对账。 |
| `OfficialRuntimeExitVerification.kt` | 退出核验模型：七类资源逐项 `pending`/`complete` 判定与证据映射，供协调器与测试共用。 |
| `OfficialRuntimeActions.kt` | 通知/Intent 动作映射：`SYNC`、`STOP_ENGINE`（经协调器关闭引擎）、`STOP_PHONE_TASK`（DshService「停止操作」，只停指定手机任务且永不等于停引擎；缺 taskId 判非法）。 |
| `OfficialRuntimeAndroid.kt` | `SharedPreferences` 持久存储（`commit()` 先落盘；只存开关、账号、代次、已装版本，不存 token/页面/任务数据；损坏记录回默认关闭）与 `HandlerThread` 串行调度器。 |
| `OfficialRuntimeHost.kt` | 进程内单例宿主；`UnavailableOfficialRuntimeDriver` 默认不假装运行（可读错误 `runtime_unavailable`）；私有集成构建经 `installDriver()` 注入真实 DSH 驱动。 |
| `OfficialRuntimeChannel.kt` | `jingyu/official_runtime` MethodChannel 桥：`status`、`setEnabled`、`retryStop`、`revokeAccount`、`stopPhoneTask`、`openOfficialUi`、`leaveOfficialUi`、`notifyNativeChanged`；每次状态变化推送带代次的 `onStatus`。 |
| `OfficialRuntimeService.kt` | 前台通知壳（`specialUse`）：安装/启动/运行/停止/仍在停止；通知「关闭」走引擎关闭，手机任务动作只停任务；`START_NOT_STICKY`，不自动复活。 |

2/2 对协调器的追加修正（均含测试）：在途停止遇到撤权/切号时按"绝不降级"规则升级 `cancelTasks` 与原因并重发停止；安装安全边界改为轮询 `inspect()` 可观察（不依赖驱动回调），安装等待超时后到边界重新计时；启动失败先封禁接单并撤销待启动，再核验半启动资源退出后才报 `FAILED`；回收/清理遇到 `installing=true` 必须等安装边界；停止超时使用 deadline 纪元防止过期超时误伤重试，超时后降频轮询且忽略仅时间戳变化；`reconcileFromNative()` 供驱动注入后重新对账；`revokeAccount` 在无存活实例的 `FAILED/INTERRUPTED` 下也持久置关；在途停止期间意愿变化立即推送状态。

### 1.2 Flutter 客户端

| 文件 | 职责 |
|---|---|
| `lib/features/official_agent/official_runtime_models.dart` | 类型化状态/错误/退出证据/阶段/关闭模式；严格解码（未知增量字段忽略，缺字段/错类型/未知阶段抛 `FormatException`）。 |
| `lib/features/official_agent/official_runtime_client.dart` | 实现 B1 `OfficialService`（`setEnabled`、`states`、`openOfficialUi`、`leaveOfficialUi`）并补充 `statuses`、`refresh`、`retryStop`、`revokeAccount`、`stopPhoneTask`、`notifyNativeChanged`；服务生命周期与页面路由分离；`states` 仅在代次/启用态变化时发。 |
| `lib/app/runtime.dart` | 惰性 `ClientRuntime.officialRuntime` 客户端；无 UI 改动。 |
| `MainActivity.kt` / `AndroidManifest.xml` | 注册/解绑通道；声明 `FOREGROUND_SERVICE_SPECIAL_USE` 权限与 `OfficialRuntimeService`。 |

## 2. 验收对照

### 2.1 运行层协调器（1/2，`OfficialRuntimeCoordinatorTest`，17 项）

| 验收项 | 测试 | 结果 |
|---|---|---|
| 默认关闭、冷启不启动任何运行时 | `coldStartDefaultsOffAndDoesNotTouchRuntime` | 通过：`OFF`、无 install/start/stop、无持久写入 |
| 冷启开启：安装→启动→就绪 | `coldStartEnableInstallsStartsAndRunsAsNewGeneration` | 通过：gen 1 先落盘；`onReady` + 服务可用 + 认证成功后才 `RUNNING` 并返回 `(1,true)`；启动信息取自当前实例 |
| 已装版本复用，跳过重复安装 | `enableReusesInstalledRuntimeVersionWithoutReinstalling` | 通过：gen 4→5，直接 `STARTING` |
| 同代幂等/重复开启合并 | `duplicateEnableDuringInstallMergesIntoOneRun` | 通过：安装中重复开启只安装/启动一次，两个请求同得 `(1,true)`；运行中再开启立即 `(1,true)` |
| 安装中关闭：撤销启动意图，安装结束后也不启动 | `closeDuringInstallRevokesStartIntentAndNeverStarts` | 通过：先写 off、`blockAdmission`、`cancelPendingStart`；安装完成后仅清理 `requestStop`，`startCalls` 为空；已装版本保留供下次直接启动 |
| 安装中关闭且安装失败 | `closeDuringInstallWithFailedInstallStillCleansUpToOff` | 通过：清理到 `OFF`，不启动、不暴露旧错误 |
| 启动中关闭：排队停止、迟到 ready 丢弃 | `closeDuringStartQueuesStopAndIgnoresLateReady` | 通过：`STOPPING`、停止请求同代、迟到 `onReady` 未进入 `RUNNING`；实际退出后关闭完成 |
| 运行中快速关→开：旧代真正退出后才开新代 | `rapidOffOnWhileRunningSerializesNextGenerationAfterRealExit` | 通过：慢退出期间新代不启动；退出核验后先完成关请求再以 gen 2 启动 |
| 安装中快速开→关→开：按代次串行 | `rapidToggleDuringInstallSerializesNextGenerationAfterCleanup` | 通过：gen 1 永不启动并在安全边界清理，随后 gen 2 用已装版本启动 |
| 切号：封旧账号执行，旧代迟到回调失效 | `accountSwitchDuringStartingSealsOldGenerationAndStartsNewAccount` | 通过：`requestStop(cancelTasks=true, SWITCH_ACCOUNT)`、`cancelPendingStart`/`blockAdmission`；迟到 `onReady` 丢弃；新账号 gen 2 启动 |
| 异账号关闭：只封旧账号且不重启 | `disableWithDifferentAccountSealsOldRuntimeAndStaysOff` | 通过：旧代取消停止，保持 `OFF` |
| 撤权隔离：无关账号不受影响；本人账号封停 | `revokeAccountIsolatesOtherAccountsAndSealsOwner` | 通过：`revokeAccount("B")` 无副作用；`revokeAccount("A")` 以 `cancelTasks=true, REVOKE` 停服并等待退出 |
| 安装失败可读错误与重试新代 | `installFailureKeepsReadableErrorAndRetryUsesNewGeneration` | 通过：`FAILED` + `install_failed/存储空间不足`；重试为 gen 2 重新安装并运行 |
| 启动失败可读错误；失败后关闭回到关闭态 | `startFailureIsReadableAndCloseAfterFailureSettlesOff` | 通过：`service_unavailable`；关闭后 `OFF`，已装版本保留 |
| 上一可用运行时保留并在重试复用 | `previousRuntimeVersionSurvivesStartFailureAndIsReusedOnRetry` | 通过：失败不清空已装版本，重试 gen 4 不重装 |
| 持久意愿/代次跨协调器重启 | `persistedIntentAndGenerationSurviveCoordinatorRestart` | 通过：仅凭持久记录重建 `OFF`、gen 1、已装版本；再开启用 gen 2 |
| 已关闭时再次关闭幂等 | `disableWhileAlreadyOffIsIdempotent` | 通过：`(3,false)`，无驱动调用 |

### 2.2 停止与退出核验（2/2，`OfficialRuntimeStopExitTest`，29 项）

| 验收项 | 测试 | 结果 |
|---|---|---|
| 退出核验逐项独立判定 | `exitVerifierReportsEachMissingResource` | 通过：空快照完整；七类资源各自单独持有都使 `complete=false`，`pending` 精确报出该项 |
| 关闭后无残留：七类资源逐项核验 | `closeWaitsForEveryExitResourceBeforeReportingOff` | 通过：服务/通知/进程/子任务/端口/启动授权/页面逐个释放，`pending` 逐项缩短；全部释放前保持 `STOPPING` 且关闭回执未完成；全部释放后 `(1,false)` 且 `OFF` |
| 慢退出与超时如实显示 | `stopTimeoutReportsStillStoppingAndLateExitSettlesOff` | 通过：永不退出时到时限 `stopTimedOut=true`、`error=stop_timeout`、回执 `(1,true)`、`receipt.enabled=true`；资源随后释放时慢速轮询收敛到 `OFF`；关闭回调不重复 |
| 超时重试与再次核验 | `retryStopReissuesStopAndSettlesAfterVerifiedExit` | 通过：重试重新提交停止并重新计时；仍不退出则再次 `(1,true)`；可退出后重试得 `(1,false)` 并清空超时错误 |
| 超时后开/关快速切换：不悬挂等待者 | `timeoutThenEnableThenDisableResolvesAllWaiters` | 通过：超时后开启请求进入等待，随后关闭将其以 `(1,false)` 撤销；第二次关闭超时得 `(1,true)`；退出后 `OFF` 且不启动新代 |
| 停止中开→关：等待者均被结算、不启动新代 | `enableWhileStoppingCancelledByNewerDisableResolvesBothWaiters` | 通过：停止中的重开等待被后续关闭以 `(1,false)` 撤销；实际退出后两次关闭都 `(1,false)`，不发生 gen 2 启动 |
| 停止中切账号：旧账号等待者撤销，新账号新代 | `newAccountIntentWhileStoppingCancelsOldAccountEnableWaiter` | 通过：停止中先排队的旧账号重开被切到新账号的意图以 `(1,false)` 撤销；停止升级为 `cancelTasks=true, SWITCH_ACCOUNT`；退出后 gen 2 为新账号启动并就绪 |
| 停止中撤权：升级为取消+REVOKE | `revokeWhileStoppingEscalatesStopWithCancelAndRevokeReason` | 通过：先以保存进度停止，再撤权 → 重新提交 `requestStop(cancelTasks=true, REVOKE)`；退出后关闭回执 `(1,false)` |
| 停止中后续关闭不降级 | `disableWhileStoppingDoesNotDowngradeCancelTasks` | 通过：已升级为 `cancelTasks=true` 的停止不会被之后的保存进度关闭改写或重复提交 |
| 超时后撤权重试：使用升级后的原因与模式 | `retryAfterTimeoutWithRevokedAccountUsesRevokeReasonAndCancel` | 通过：超时后撤权重试重新提交 `cancelTasks=true, REVOKE` 并重新计时；再次超时后迟到的退出仍能结算 `OFF` |
| 安装中关闭：不依赖 onDone 回调 | `closeDuringInstallWithoutCallbackStillSettlesAtSafeBoundary` | 通过：驱动完成安装但不回调 `onDone`；轮询观察到 `installing=false` 后采纳已校验版本、提交清理停止、不启动并回到 `OFF` |
| 安装等待超时后到达安全边界 | `installCancelTimeoutThenInstallCompletesSettlesOff` | 通过：安装等待本身超时先如实回执 `(1,true)`；安装完成到达安全边界后为清理停止开启新时限并核验到 `OFF`，不启动 |
| 启动失败：立即封禁并核验半启动资源 | `startFailureBlocksAdmissionAndVerifiesExitBeforeFailure` | 通过：回执立刻 `(1,false)`；先 `blockAdmission`/`cancelPendingStart` 再以 `cancelTasks=true, FAILURE` 停止；进程资源被持有期间保持 `STOPPING` 并显示 `start_failed`，释放并核验后进入 `FAILED` 且不重启 |
| 安装中关闭：迟到回调携带版本时采纳 | `lateInstallCallbackAfterSafeBoundaryAdoptsRuntimeVersion` | 通过：安全边界已由 `inspect()` 观察到且快照尚无版本时，迟到的安装成功回调只采纳并持久化版本，不启动；下次开启直接用该版本启动 gen 2 |
| 回收时安装未完成：等安全边界再清理 | `reclaimDuringInstallWaitsForInstallBoundaryBeforeOff` | 通过：回收对账遇到孤立安装时不提前判 `OFF`、不发停止；观察到 `installing=false` 后采纳版本并 `RECONCILE` 清理至 `OFF` |
| 保存进度 vs 立即取消 | `saveProgressAndCancelTasksArePassedToTheStopRequest` | 通过：默认 `cancelTasks=false`；显式 `CANCEL_TASKS` 传 `true`；原因均为 `CLOSE` |
| DshService 停任务与停引擎分离 | `phoneTaskStopOnlyStopsThatTaskAndKeepsEngineRunning` | 通过：停一个手机任务只移除该任务；未知任务返回 false；引擎保持 `RUNNING`/同代/同意愿且无停止请求；关闭引擎走另一路径并清空子任务 |
| 通知动作分离 | `notificationActionsSeparateStopPhoneTaskFromStopEngine` | 通过：`STOP_PHONE_TASK` 必须带 taskId 且映射为 `StopPhoneTask`；`STOP_ENGINE` 只映射为 `StopEngine`（即使带 taskId）；未知动作非法 |
| 回收：存活服务同代接管 | `reclaimWithLiveMatchingServiceAdoptsRunningInstance` | 通过：持久 gen 3/账号 A 与真实 ready 实例一致时接管 `RUNNING`，baseUrl/token 取自当前实例、沿用页面；不 install/start/stop、不改写记录；返回只离开页面不停止引擎 |
| 回收：旧代残留清理且不自动启动 | `reclaimWithStaleGenerationCleansItAndWaitsForExplicitReenable` | 通过：真实 gen 2 与记录 gen 3 不符 → 以 `cancelTasks=true, RECONCILE` 封停并等退出；退出后 `INTERRUPTED`、不自动启动、保留 gen 3；显式再开启用 gen 4 |
| 驱动注入后重新对账：接管存活实例 | `reconcileFromNativeAdoptsMatchingLiveInstance` | 通过：冷启先 `INTERRUPTED`，注入驱动后真实实例与持久 gen 3/账号 A 匹配 → 接管 `RUNNING`，启动信息取自当前实例，无写入/无启动 |
| 驱动注入后重新对账：关闭态清理残留 | `reconcileFromNativeCleansResidueWhenClosed` | 通过：冷启 `OFF` 后注入驱动发现残留实例 → `RECONCILE` 清理，保持 `OFF`、不启动、不安装 |
| 强停：已关闭保持关闭并清理残留 | `forceStopWhileClosedCleansResidualInstanceAndNeverStarts` | 通过：意愿为关但残留实例/手机任务/页面 → 清理至 `OFF`，始终不启动、不安装 |
| 强停：运行中死亡不自动复活 | `forceStopWhileRunningWithDeadServiceDoesNotAutoRevive` | 通过：意愿为开但服务/进程已死 → `INTERRUPTED`、旧代失效、不自动启动；显式再开启用 gen 3 |
| 中断/失败后撤权持久置关 | `revokeAccountWhileInterruptedPersistsOff`、`revokeAccountWhileStartFailedPersistsOff` | 通过：`INTERRUPTED`/`FAILED` 且无存活实例时撤权也会持久置关并回到 `OFF`，不再以旧意愿冷启 |
| 持久化失败：开启不产生副作用 | `enablePersistFailureDoesNotInstallOrChangeIntent` | 通过：回执 `(0,false)`、错误 `persist_failed`、不安装/不启动、不写记录 |
| 持久化失败：关闭不误停或假装关闭 | `closePersistFailureLeavesRunningIntentAndRuntimeUntouched` | 通过：回执 `(1,true)`、错误 `persist_failed`、引擎继续运行、意愿仍开、无停止请求；恢复后再次关闭正常完成 |
| 页面路由与服务分离 | `coldStartPageRoutingIsSeparatedFromEngine` | 通过：关闭时拒绝打开；运行中开/关页面不动引擎；页面资源被持有会阻塞退出并如实超时，释放后重试核验为 `OFF` |

### 2.3 Dart 契约与通道（`apps/client_flutter/test/official_runtime_client_test.dart`，8 项）

- `setEnabled posts desired, account and close mode and returns receipt`：默认 `save_progress`、显式 `cancel_tasks` 与回执解析。
- `implements OfficialService and separates page routing from engine control`：实现 B1 `OfficialService`；`openOfficialUi(target)`/无参/`leaveOfficialUi` 只走页面动作，不调用 `setEnabled`。
- `states emits only when the settled receipt changes`：安装→启动→运行→停止中→关闭事件下，`states` 仅在 `(generation, enabled)` 变化时发（`1:false → 1:true → 1:false`）；`stopping` 仍算活动直到退出核验。
- `refresh decodes full status and ignores additive fields`：完整解码状态、计数、超时、错误、退出证据 `pending`，忽略未知增量字段。
- `refresh rejects malformed or missing fields`：缺字段、未知阶段、错类型、退出证据缺项、错误缺 message、`updatedAtMs` 浮点均抛 `FormatException`。
- `platform and missing-channel errors surface as typed exceptions`：`PlatformException` → `OfficialRuntimeException(code,message)`；缺通道 → `runtime_unavailable`。
- `retryStop, revokeAccount and stopPhoneTask route to native`：参数/返回值映射与 `notifyNativeChanged`。
- `timeout status keeps honest stopping evidence and pending resources`：超时状态保留未释放资源与 `receipt.enabled=true`。

## 3. 实际执行的检查

```powershell
# apps/client_flutter/android（JDK 21 / Gradle 9.5.0，离线）
./gradlew :app:testDebugUnitTest --no-daemon --offline
#   88 tests, 0 failed（既有 42 + 协调器 17 + 停止与退出 29）；BUILD SUCCESSFUL（含新 Android 源文件编译与 Manifest 处理）

# apps/client_flutter
flutter test --no-pub test/official_runtime_client_test.dart
#   8 tests, All tests passed!
flutter analyze --no-pub
#   No issues found! (ran in 293.3s)；Dart 文件在最后一次改动后运行，见 stop-exit.json
```

Dart 侧未改动既有业务文件的行为；`runtime.dart` 仅新增惰性 getter。Android 侧既有测试与新增测试全部通过；完整 CI 结果以 GitHub Actions 的 `check`/`client-analyze`/`client-test`/`client-plugins`/`android-jvm` 为准。

## 4. 失败后的持久状态、回退与恢复

- 关闭/切换/撤权在调用驱动前先持久化 `desiredEnabled=false`（或新账号/新代次）；进程立即被杀时冷启只会继续关闭，不会按旧意愿启动。
- 安装成功但被关闭撤销时仍持久化已校验的 `installedVersion`，下次开启直接启动；安装/启动失败保留旧版本字段与可读错误，不自动重试。
- 超时状态持久化为 `desiredEnabled=false`；实际实例可能仍在退出，重试或迟到退出都会继续核验；`hasResidue` 对账会清理任何进程/服务/端口/授权/通知/页面残留。
- 回退：仅新增 `official` 包、`features/official_agent/`、测试与证据，以及 `MainActivity` 通道注册、Manifest 服务声明和 `ClientRuntime.officialRuntime` getter；撤销这些文件/片段即可完全回退。新增私有偏好 `jingyu_official_runtime`，旧代码不读取，无需迁移；已有数据库/协议无改动。

## 5. 边界与未完成

- **真实运行时驱动不在公开仓库**：按 G0 记录，DSH 私有构建、rootfs、proot 启动与许可归档留在私有环境；公开部分保留 `OfficialRuntimeDriver` 边界与默认 `UnavailableOfficialRuntimeDriver`（可读失败、不假装运行）。私有集成构建通过 `OfficialRuntimeHost.installDriver` 注入真实驱动。真实引擎的冷启已在 G0 私有 x86_64 AVD 走通；本单在仓库内以可控假驱动确定性验证状态机、退出核验与通道契约，**尚未产出集成包在真实设备/模拟器上端到端冷启与停服证据**，该证据按 R3 在后续集成单元补齐。
- **DshService 通知中的手机任务入口**：动作映射与协调器 `stopPhoneTask` 已实现并测试；当前默认驱动不产生手机任务通知，真实手机任务由私有驱动的 PhoneGuest 路径接入后复用同一动作。
- **与 G8 宿主 Agent 退役的开关语义**：本开关是设备端 DSH 运行时独立开关（默认关、关闭后不唤醒、关闭后不自动复活）；不修改宿主 `JINGYU_AGENT_EXECUTION_ENABLED` 的默认值/行为，二者互不替代。
- **UI**：无界面改动，无 Before/After 截图；开关入口、关闭前未完成任务提示与官方页面壳由 G2/U1 接入。
- **官方 DSH 页面/会话定位/人格历史注入/工具写回**：属 G2、G3a–G3b、G4a–G4b 与 G5；本单不涉及。
