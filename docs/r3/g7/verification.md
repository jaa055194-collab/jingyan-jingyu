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
| `official_web_policy_gate_test.dart` | 设置白名单注入幂等、受管/未知路由拒绝、允许路由通过、受管点击/导航不转发 |
| `official_web_identity_gate_test.dart` | open/locate/reveal/ready-open/页面发起 guard 的身份重验与拒绝，拒绝无副作用 |
| `official_local_agent_entry_test.dart` | localOnly 引导页入口/独立页、建档→可解析绑定、缺模型提示、生产工厂注入 policy+gate、hostBound 行为不变 |
| `official_agent_lifecycle_test.dart` | logout/switch/revoke/delete 每步失效、tombstone、缓存/检查点/未决操作/写回清理、late writer 防复活 |
| `official_migration_flow_test.dart` | 真实导出/恢复、E1 适配、缺端口/旧版本/损坏/超限/重复导入/缺模型报告 |
| `official_task_recovery_bridge_checkpoints_test.dart` | native 检查点通道 export/import/purge 的 Dart 桥 |
| `official_turn_writeback_clear_test.dart` | 写回台账按 owner/AI 清理且 localOnly 允许 |
| `official_local_agent_capture_test.dart` / `_baseline_capture_test.dart` | 真实渲染 Before/After 截图生成（见 `apps/client_flutter/evidence/r3/batch2/G7/README.md`） |

## 结果（实际执行）

- 第一轮 8 个新套件：112 passed / 0 failed。
- 第二轮补齐后最终全量（33 个测试文件，含 8 个新策略/门/建档/生命周期/迁移/桥/写回清理套件与既有 official 套件）：**573 passed / 0 failed / 1 skipped（此前 1 skipped 为既有）**，约 6m16s。
- `dart analyze --fatal-infos lib` + 全部新测试：**No issues found**（多轮）。
- Before/After 截图：`apps/client_flutter/evidence/r3/batch2/G7/`（基线 `main@8227f63d`，改动为当前分支；390x844 light + 1280x960 dark；onboarding before/bottom、after/bottom 与独立页 after；README 记录命令与限制；After 底部图与独立页人工核对含本机 Agent 入口与建档/缺模型卡）。
- Kotlin JUnit `OfficialDataIsolationContractTest`、`AgentLocalSlotCheckpointTest`：android-jvm CI 执行（本地无 Gradle wrapper）。
- 架构导入门禁：客户端改动不新增宿主跨模块依赖；PR CI `check` 复核。

## 未验证边界

1. 真实设备、真实换机、私有 DSH 构建、真实 JSONL/分代日志/派生索引/工作区隔离执行、真实遥测关闭后积压日志重连零上传——未验证（契约 + 单测）。
2. localOnly 本机档案持久化当前依赖 `runtime.shell.persistence`（无账号时为 guest snapshot）；登录后本地 owner 数据不在宿主账号快照内可见，登出回到 guest 可恢复；真实跨重启/多账号行为未在真机验证。
3. 页面层限制：受管 DOM 隐藏依赖页面包装器暴露 `data-settings-id/data-settings-entry`；`location.assign/window.open/整页刷新` 到受管路由需 native `OfficialWebRules.kt`/可信扩展兜底；fork 由 gate 生成 plan，fence/commit 由 mapping store/coordinator 侧执行；workspace 未配置已批准根（当前拒绝所有工作区路径，fail closed）。
4. 迁移导出/恢复以服务 API（`OfficialMigrationFlow`）与 lifecycle API 接入，无独立导出/恢复 UI 与文件选择；真实私有 DSH 归档导出/导入、E1 宿主适配与 native 私有驱动执行未验证（缺端口/失败均如实 `needs_rebuild`/`skipped`/`rejected`）。
5. 真实账号登出/撤权/删除全链路、AI 级 revoke（native 检查点 owner-wide over-purge）、删除/本地档案持久化/真实设备行为未在真机验证。
