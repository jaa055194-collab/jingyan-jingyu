# R3/G7 私有 DSH 隔离与遥测契约

本文件对应 GPT 00:32 对 PR1 的验收口径；公开仓库交付契约与复核步骤，私有 DSH 构建中的实际 JSONL/分代日志/派生索引/工作区/遥测行为在真机与私有构建核验（当前 **未验证**）。

## 隔离布局

每个 `(accountId, aiId)` 一个隔离根：

```
<dataDir>/official/<accountId>/<aiId>/
  sessions/    会话 JSONL / 原始记录
  logs/        分代日志
  indexes/     派生索引
  workspace/   已批准工作区
```

- `accountId`：hostBound 为已登录账号；localOnly 为稳定合成 owner `local_<device-local-id>`（不来自宿主账号）。
- 路径段必须为安全段（无 `/`、`\`、`..`、控制字符、空段）；所有读写/导出/导入/清理都先解析到该根内，拒绝跨根/符号链接逃逸。
- 公开仓库实现：`android/.../official/OfficialDataIsolationContract.kt`（纯 JVM 路径/域策略 + `inspectIsolation`/`purgeIdentity`/`exportSessionArchive`/`importSessionArchive`/`TelemetryState` 驱动接口）+ JUnit `OfficialDataIsolationContractTest.kt`。
- 私有驱动必须：跨身份根拒绝读写；logout/revoke/delete 清理该根及缓存；删除/撤销后旧映射/旧会话不能复活（Dart 侧 `OfficialSessionMappingStore.invalidateForLogout/Revoke/Delete` + fence）。

## 关闭、登出、撤权、删除

| 动作 | 行为 |
|---|---|
| 正常关闭（`save_progress`） | 保留合法进度与可续跑 offer；不丢会话映射/检查点 |
| 登出 | 立即失效该 owner 的映射与续跑许可、清理缓存/旧绑定；旧 late writer 被 fence |
| 撤权（某 AI） | 仅该 AI 的映射/绑定/续跑许可失效；其余 AI 不受影响 |
| 删除账号/本地档案 | 全 owner 映射/检查点/缓存失效并清理；tombstone 保留以防复活 |

Dart 侧已实现并测试：`OfficialMappingInvalidation`、`OfficialSessionMappingStore.invalidateForLogout/Revoke/Delete`、`OfficialResumeGate.invalidate`、`OfficialTaskRecoveryCoordinator.invalidateIdentity`、`runtime.dart` 登出/切换 owner 时调用 `revokeAccount`。native 清理/私有驱动侧执行与真机行为 **未验证**。

## 遥测关闭 ⇒ 积压日志禁补传

- 公开客户端无遥测/分析上传代码路径；`TelemetryState` 契约要求 `telemetryEnabled=false` 时 `backlogUploadedOnReconnect` 必须为 0 且不得产生上传请求。
- 复核步骤（私有构建/真机）：关闭遥测 → 离线产生会话/错误日志 → 恢复网络重连 → 抓包/驱动计数确认零上传；日志仅保留本地并受隔离根/保留策略约束。
- 当前公开仓库仅以契约 + 单测验证 `validateTelemetryOff`；真实网络/积压日志行为 **未验证**。

## 复核清单

1. `OfficialIsolationPaths` 对非法段/跨根/符号链接拒绝；`purgeIdentity` 仅删除该身份根。
2. JSONL/日志/索引/工作区路径均在对应根内，不含其他账号/AI 数据。
3. 登出/撤权/删除后旧会话、旧映射、旧续跑许可失效；重启后仍失效。
4. 遥测关闭时重连零上传；积压日志只留本地。
5. 真实设备与私有 DSH 构建执行以上步骤并记录证据（V1/V2）。
