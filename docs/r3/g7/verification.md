# R3/G7 PR1 验证记录

所有结果为本分支实际执行；真实设备/真实换机/私有 DSH/真实遥测网络行为未验证。

## 夹具

- 纯 Dart/Flutter 单元与 widget 测试，无平台通道/网络依赖；真实 `OfficialSessionMappingStore`、`OfficialTurnWritebackStore`、`OfficialTaskRecoveryCoordinator`/`OfficialResumeGate`、真实 SHA-256 迁移包编解码与内存持久化。
- 迁移恢复使用真实 mapping store + 注入的绑定重建器/归档导入器/检查点端口/未决操作 store；任务交接使用真实检查点与运行状态模型。

## 新增套件

| 套件 | 覆盖 |
|---|---|
| `official_runtime_mode_test.dart` | hostBound/localOnly 解析与原因、合成 owner 稳定、显式 local 选择、bindHost 仅显式离开、clearHostBinding、持久化往返、损坏归档 fail-closed |
| `official_settings_policy_test.dart` | 5 类允许设置、受管/未知路由拒绝、模型仅授权集合内、deep link、序列化 |
| `official_identity_gate_test.dart` | sidebar/recent/search 过滤与跨账号/AI 拒绝、导出需批准、fork 代次高于 tombstone、子任务不得提权、工作区 POSIX/Windows/UNC 包含与 traversal、无身份/存储不可读 fail-closed |
| `official_runtime_mode_wiring_test.dart` | ShellViewModel 默认 hostBound 兼容、localOnly effective owner、官方入口/local provider 对合成 owner 的接受与 host owner 拒绝、hostBound 旧路径不变 |
| `official_migration_bundle_test.dart` | 编解码/manifest/SHA256SUMS、重复/缺失/多余/超限/路径/版本、允许/禁止域、unresolved read-only、missing model、归档字节 |
| `official_migration_restore_test.dart` | 本地/宿主模式校验、映射重写与 fence、tombstone 保留、源 map sources、归档导入/拒绝旧 session、缺失绑定 fail-closed、任务检查点、未决操作只读/独立本地任务、重复导入幂等、发布前崩溃恢复、回执损坏 fail-closed |
| `official_mapping_invalidation_test.dart` | logout/revoke/delete 失效与 tombstone、late writer fence、缓存 key、迁移导出/导入计划、幂等/代次 |
| `official_task_recovery_handover_test.dart` | 检查点序列化、导入状态转换（过期保持过期/其他账号丢弃/已有跳过）、G5 交接门（无许可/非 pending/账号/授权/过期/新代次 RUNNING/槽位 revision）、失效与正常关闭差异 |

## 结果（实际执行）

- 新增 8 个套件：**112 passed / 0 failed**（首轮 105 passed / 7 failed，失败为 3 处测试期望与实现语义不一致/一处源 map 丢失实现缺陷；已修复实现缺陷 `applyMigrationImport` 从导出源带入 `sources`，并修正测试中的路径大小写、过期窗口/空许可期望、缺失绑定计数与 map 结构匹配；修复后全绿）。
- 新增 8 套件 + 15 个受影响 official 既有套件（web entry/local provider/session wiring/coordinator/writeback/material sync/resume/mapping store/task recovery/history/model router/model scope/writeback store+transport）：**339 passed / 1 skipped / 0 failed**（2m51s）。
- `dart analyze --fatal-infos lib` + 新增测试：**No issues found**。
- Kotlin 纯 JVM 契约 `OfficialDataIsolationContractTest`：见 CI `android-jvm`（本地未执行 Gradle；如 CI 失败按日志修复）。
- 架构导入门禁：客户端改动不新增宿主跨模块依赖；PR CI `check` 复核。

## 未验证边界

1. 真实设备、真实换机、私有 DSH 构建、真实 JSONL/分代日志/派生索引/工作区隔离执行、真实遥测关闭后积压日志重连零上传——未验证（契约 + 单测）。
2. 无新增独立 UI 入口/截图；页面 DOM/导航拦截、设置白名单在官方 Web 的实际执行、身份门在 Web 控制器各操作上的强制调用、缺模型配置入口的实际 UI 呈现未接线（策略/门/模型状态 API 已测试）。
3. 私有 runtime 的会话归档导出/导入、任务检查点 native 方法、E1 映射/本地档案绑定重建适配、真实导出/恢复 UI 未接线（Dart 服务以注入端口测试，缺端口如实 `needs_rebuild`/`skipped`）。
4. 真实账号登出/撤权/删除全链路与 native `AgentLocalSlots.purgeAccount` 对合成 owner 的行为未在真机验证。
