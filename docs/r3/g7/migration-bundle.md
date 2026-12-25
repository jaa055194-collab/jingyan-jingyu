# R3/G7 PR1 迁移包与换机恢复

实现：`official_migration_bundle.dart`、`official_migration_restore.dart`、`official_session_mapping.dart`（迁移导出/导入/失效）、`official_task_recovery.dart`（检查点导入与 G5 交接门）。测试：`official_migration_bundle_test.dart`、`official_migration_restore_test.dart`、`official_mapping_invalidation_test.dart`、`official_task_recovery_handover_test.dart`。

## 迁移包内容

允许域：`mappings`、`taskCheckpoints`、`unresolvedOperations`、`approvedMemories`、`fileIndex`、`modelIndex`、`sessionArchives`。

**禁止域**（出现即拒绝）：设备凭据/设备绑定/执行租约/待审批授权/出站队列/凭据/token/KEK/PIN/host session/device token。manifest 必须声明至少排除 `deviceCredentials`、`executionLeases`、`pendingApprovals`、`outboundQueues`。

格式：`manifest.json` + `SHA256SUMS` + 数据文件；校验文件路径安全、重复/缺失/多余文件、大小/摘要、总量/成员上限、域计数、版本（仅 v1，旧版拒绝）；`bundleDigest` 稳定。localOnly 包无需账号/宿主；hostBound 包记录源 owner。

- `mappings`：逻辑映射（owner/AI/conversation、sessionId/generation、auth/persona 戳、boundary、seed digest、importBatchId）、source map、retired/revoked tombstone。
- `taskCheckpoints`：槽位 id、账号/AI、sessionId、due/validUntil、revision、state、pendingReason、requiresResumeConfirmation、attemptCount。
- `unresolvedOperations`：稳定 `operationKey`、kind、`verificationState`（`unknown`/`pending_verification`）、`sideEffect`、来源/代次、时间；始终 read-only，禁止自动重试/重发。
- `approvedMemories`、`fileIndex`、`modelIndex`（可标 `missing`）、`sessionArchives`（真实归档字节）。

## 恢复流程

`OfficialMigrationRestoreService.restore(bundle, target, e1ObjectMap, options)`：

1. 校验 bundle 摘要/域/目标（空 target owner/模式不符/旧版本拒绝）。
2. 阶段化（staged），**发布前不改活数据**。
3. `bindingRebuilder` 从 E1 对象映射/本地档案重建目标 AI 绑定（sourceAiProfileId → targetAiProfileId/account/display/persona/auth/bindingDigest/workspace）。缺失绑定：默认记录 `pendingRebuild` 并跳过该行；`strictBindings: true` 时 fail-closed 返回 `failed/missing_ai_binding`，不伪造绑定。
4. 映射重写（单次 section 写入）：新 session id、generation 严格递增（高于源+1 与目标已有最大代次）、新 auth/persona/binding 戳；旧 session/generation 写入 tombstone 并 fence；retired/revoked 保持 retired/revoked，永不激活；源 map 的 `sources` 从导出源带入；重复导入同 batch 幂等返回原回执；复用 tombstone/他人 session id 的归档导入视为不可导入 → `needs_rebuild`。
5. 任务检查点：非终态未过期 → `pending` + `pending_execution_unknown` + `requiresResumeConfirmation=true`；已过期保持 `expired`；cancelled 保持 cancelled；其他账号丢弃；已存在槽位跳过；不自动续跑。
6. 未决操作：持久化只读清单，`isBlocked(operationKey)` 阻断原操作；`markIndependentLocalTask` 仅记录显式独立本地任务（local-only、零写回、不重新执行原操作）；缺端口时如实记 `skippedDomains`。
7. 发布：批次/映射/索引/回执一次提交；发布前崩溃可 resume；已发布批次重放返回原回执零变更；回执损坏 fail-closed。

## G5 交接门

`OfficialHandoverGate.evaluatePermit` 仅在同时满足时允许续跑：
- 存在用户显式确认的许可（无许可 = `noPermit`）；
- 检查点为 `pending` 且 `requiresResumeConfirmation=true`（否则 `notPending`）；
- 账号与许可/检查点一致（`accountChanged`）、授权有效（`authorizationInvalid`）、未过期（`expired`）；
- 新运行代次 `phase == running` 且 `activeGeneration` 严格大于许可记录的旧代次（`generationNotAdvanced`）；
- 当前槽位 revision 与检查点一致（`slotRevisionChanged`）。
- 交接后重新核对账号/授权/真实槽位/revision；不满足则拒绝，无自动续跑。
- 正常关闭保留 offer；`invalidateIdentity()`（登出/撤权/删除）丢弃许可、消费 offer、撤下任务行。

## 未验证/限制

- 私有 DSH 会话归档导出/导入、任务检查点 native `exportCheckpoints/importCheckpoints/purgeCheckpoints`、E1 宿主对象映射适配与 UI 导出/恢复入口未接线（Dart 端口/服务已测试；缺端口时如实 `needs_rebuild`/`skipped`）。
- 真实设备换机、真实归档字节与私有构建行为未验证。
