# R3/G1 · 安装与开关状态机（1/2 运行层协调器）

- 工单：`b065ea8cc710ae51c41b4e3fec7dc070`（R3 G1，D 主责、Q 协作；前置 G0 #421、B1 #422/#423 已合并）
- 基线：`main@be32e1a7`（PR 分支合并时以 GitHub merge ref 为准；改动仅新增 `official` 包与证据，无冲突面）
- 环境：Windows x64、Dart 3.14.0 / Flutter 3.50.0、JDK 21、Gradle 9.5.0（`--offline --no-daemon`）
- 生产改动：`apps/client_flutter/android/app/src/main/kotlin/com/jingyu/client_flutter/official/`
  - `OfficialRuntimeModels.kt`：阶段、开关记录、退出证据、启动信息、原生驱动边界、串行调度与存储接口（纯 JVM，无 Android import）。
  - `OfficialRuntimeCoordinator.kt`：单一串行协调器（单 actor 队列），负责持久开关意愿/账号/运行代次/安装版本、同代幂等、重复开启合并、快速开关按代次串行、安装中关闭撤销启动意图并在安全边界清理、启动中关闭排队停止并丢弃迟到 `onReady`、切号/撤权封旧代、可读失败与重试。
  - `OfficialRuntimeAndroid.kt`：`SharedPreferences` 持久存储（`commit()` 先落盘再驱动副作用；仅存开关、账号、代次、已装版本，不存 token/页面信息）与 `HandlerThread` 串行调度器。
- 本轮不含：Dart 通道/客户端、退出超时与重试、停任务/停引擎分离入口、冷启回收/强停对账、前台服务与通知（见 2/2：停止与退出核验）。
- UI：无界面改动，无 Before/After 截图；开关入口与官方页面壳由 G2/U1 接入。
- 运行边界：本仓库公开部分只含运行时协调层与原生驱动接口；实际 `RuntimeInstaller`/`DshProcess`/proot 运行时来自 G0 记录的私有构建，由私有集成实现 `OfficialRuntimeDriver`。本 PR 的验收以可控假驱动逐状态驱动，真实引擎冷启在 G0 私有构建中已走通，集成包真实设备证据仍按 R3 在后续单元补齐。

## 验收对照（本 PR）

| 验收项 | 测试（`OfficialRuntimeCoordinatorTest`） | 结果 |
|---|---|---|
| 默认关闭、冷启不启动任何运行时 | `coldStartDefaultsOffAndDoesNotTouchRuntime` | 通过：`OFF`、无 install/start/stop、无持久写入 |
| 冷启开启：安装→启动→就绪，同代就绪返回 | `coldStartEnableInstallsStartsAndRunsAsNewGeneration` | 通过：gen 1 落盘先于 install；`onReady` 后返回 `(1,true)`，启动信息来自当前实例 |
| 已装版本复用，跳过重复安装 | `enableReusesInstalledRuntimeVersionWithoutReinstalling` | 通过：gen 4→5，直接 `STARTING` |
| 同代幂等/重复开启合并 | `duplicateEnableDuringInstallMergesIntoOneRun` | 通过：安装中重复开启只安装/启动一次，两个请求同得 `(1,true)`；运行中再开启立即 `(1,true)` |
| 安装中关闭：撤销启动意图，安装结束后也不启动 | `closeDuringInstallRevokesStartIntentAndNeverStarts` | 通过：先写 off、`blockAdmission`、`cancelPendingStart`；安装完成后只做清理 `requestStop`，`startCalls` 为空；已装版本保留供下次直接启动 |
| 安装中关闭且安装失败 | `closeDuringInstallWithFailedInstallStillCleansUpToOff` | 通过：清理到 `OFF`，不启动、不暴露旧错误 |
| 启动中关闭：排队停止、迟到 ready 丢弃 | `closeDuringStartQueuesStopAndIgnoresLateReady` | 通过：`STOPPING`、停止请求同代、迟到 `onReady` 未进入 `RUNNING`；实际退出后关闭完成 |
| 运行中快速关→开：旧代真正退出后才开新代 | `rapidOffOnWhileRunningSerializesNextGenerationAfterRealExit` | 通过：慢退出 50ms 内新代不启动；退出核验后先完成关请求再以 gen 2 启动 |
| 安装中快速开→关→开：按代次串行 | `rapidToggleDuringInstallSerializesNextGenerationAfterCleanup` | 通过：gen 1 永不启动并在安全边界清理，随后 gen 2 用已装版本启动 |
| 切号：封旧账号执行，旧代迟到回调失效 | `accountSwitchDuringStartingSealsOldGenerationAndStartsNewAccount` | 通过：旧代 `requestStop(cancelTasks=true, SWITCH_ACCOUNT)`、`cancelPendingStart`/`blockAdmission`；旧代迟到 `onReady` 被丢弃；新账号 gen 2 启动 |
| 异账号关闭：只封旧账号且不重启 | `disableWithDifferentAccountSealsOldRuntimeAndStaysOff` | 通过：旧代取消停止，保持 `OFF` |
| 撤权隔离：无关账号不受影响；本人账号封停 | `revokeAccountIsolatesOtherAccountsAndSealsOwner` | 通过：`revokeAccount("B")` 无副作用；`revokeAccount("A")` 以 `cancelTasks=true, REVOKE` 停服并等待退出 |
| 安装失败可读错误与重试新代 | `installFailureKeepsReadableErrorAndRetryUsesNewGeneration` | 通过：`FAILED` + `install_failed/存储空间不足`；重试为 gen 2 重新安装并运行 |
| 启动失败可读错误；失败后关闭回到关闭态 | `startFailureIsReadableAndCloseAfterFailureSettlesOff` | 通过：`service_unavailable`；关闭后 `OFF`，已装版本保留 |
| 上一可用运行时保留并在重试复用 | `previousRuntimeVersionSurvivesStartFailureAndIsReusedOnRetry` | 通过：失败不清空已装版本，重试 gen 4 不重装 |
| 持久意愿/代次跨协调器重启 | `persistedIntentAndGenerationSurviveCoordinatorRestart` | 通过：仅凭持久记录重建 `OFF`、gen 1、已装版本；再开启用 gen 2 |
| 已关闭时再次关闭幂等 | `disableWhileAlreadyOffIsIdempotent` | 通过：`(3,false)`，无驱动调用 |

## 实际执行的检查

```powershell
# apps/client_flutter/android
./gradlew :app:testDebugUnitTest --no-daemon --offline --tests "com.jingyu.client_flutter.official.*"
#   17 tests completed, 0 failed（BUILD SUCCESSFUL；本机增量构建 1m52s）
./gradlew :app:testDebugUnitTest --no-daemon --offline
#   全量 Android JVM 单元测试（含既有 5 个测试类）结果见 runtime-coordinator.json 与最终 PR CI
```

## 失败后的持久状态与恢复

- 关闭/切换/撤权在调用驱动前先持久化 `desiredEnabled=false`（或新账号/新代次）；即使进程立即被杀，冷启对账也只会继续关闭，不会按旧意愿启动。
- 安装成功但被关闭撤销时仍持久化已校验的 `installedVersion`，下次开启直接启动、不重复解包；安装失败保留旧版本字段。
- 失败态 `FAILED` 保留可读错误码（不含密钥/提示词/正文）；重试或关闭后清空错误，不自动重试安装/启动。
- 回退：仅新增文件，无迁移、无旧数据改写；撤销该目录两份 Kotlin 文件与测试即可完全回退，已持久化的 `jingyu_official_runtime` 键不会被旧代码读取。

## 未完成 / 边界（交 2/2 与后续单元）

- 停服超时/重试、全部七类退出资源逐项核验、`DshService` 手机任务“停止操作”与停引擎分离、冷启回收/强停对账、Android 通道与 Dart `OfficialService` 客户端见 2/2。
- 真实 DSH 运行时驱动的安装/启动/PRoot 回退与私有构建未在本 PR 中实现；本 PR 验证的是协调层对任意驱动必须保持的意愿、代次、串行与清理语义。
- 官方 Web 页面壳、会话定位、关闭前未完成任务提示 UI 属 G2/U1。
