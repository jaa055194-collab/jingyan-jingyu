# R3/G4a：工具契约、授权、审批与回执

- 工单：`35684c52d6d186b9ca6d4102798bccdd`（R3 排单 G4a；D 主责，H 协作；前置 G1、B1、D0 已合并）
- 交付：两个 PR
  1. **共享工具定义（17+1 逐名）**：`packages/jingyu_core/lib/src/r3_agent_tools.dart` + 宿主工具名单一来源与逐项一致性测试。
  2. **ToolAdapter + 审批、预算、回执、有界事件与终态查询**：`packages/jingyu_tool_adapter/` + 验收入口与测试。
- 基线：`main@203729f6`（PR 创建时目标分支；PR 2 堆叠在 PR 1 上）。
- 非 UI 工单：不改界面，无 Before/After 截图项。

## 1. 共享工具定义（17+1）

`r3_agent_tools.dart` 导出 `jingyuAgentToolDefinitions`（18 项）与 `jingyuAgentToolManifest()`：

- 17 个既有工具逐名：`list_conversations`、`read_messages`、`list_groups`、`get_own_profile`、`search_messages`、`list_favorites`、`list_scheduled_messages`、`list_moments`、`read_memory`、`read_persona`、`send_message`、`create_scheduled_message`、`write_memory`、`publish_moment`、`save_file`、`list_files`、`read_file`。
- 第 18 个（R3 新增，给 D2 注册执行）：`create_document`，schema 为 `{format: docx|xlsx|pptx|html|markdown, name, ir, baseVersion?}`。
- 每项含：`description`、`tier`（保持现网 `ApprovalTier` 分类）、`capability`、`requiresApproval`、`idempotent`、`inputSchema`（宿主实际执行的 JSON Schema 子集）。
- 写工具强制 `requiresApproval=true` 且 `idempotent=true`；严格 `fromJson`/`toJson` 校验未知字段、重复名、空清单、不支持的 version、写工具缺少审批或幂等。
- 规范 JSON（递归键排序）摘要固定为 `26ec46c258e1bea60d293c39b0f0e45d36cb7f31aa04044289152717246b753f`；参数摘要 `jingyuToolArgumentsDigest` 为规范 JSON 的 SHA-256。（D2 在 `create_document` 追加可选 `baseArtifactId` 与 `target` 后，清单摘要更新为 `27d30f4a4e4f8ae5978ccf189700a7001777a9003bdb1a45ddf786877bcb460e`，见 `docs/r3/d2/pipeline.md`。）
- `validateJingyuToolArguments` 在 begin/claim 前校验对象类型、必填、未知字段、枚举与最小/最大值，早于策略与处理器。
- 宿主 `agent_app_tools.dart` 不再自行声明工具名常量，改为重导出 core 常量（并隐藏 `flutter_agent_harness` 的同名 `readFileTool` 内置）；宿主工具的描述/schema/tier 仍由现有注册工厂构造，但已由测试逐项比对共享定义，任何漂移都会失败。

## 2. ToolAdapter、审批、预算、回执、事件与终态查询

纯 Dart 包 `packages/jingyu_tool_adapter`（依赖 `jingyu_core`）：

- **注册**：`register` / `registerManifest` 在写入前检查全体重名；同名重复抛 `tool_already_registered`，首个处理器保持有效；`registerManifest` 对 18 项为全有或全无（预检查后再注册）。
- **授权重读**：`ToolAccessPolicy.authorize` 在 `begin` 与 `dispatch` 认领前各调用一次；`authorizationRevision` 绑定审批；撤权立即阻断未认领调用（`revoked`），扩权或版本变化要求重新审批。
- **审批**：`ToolApproval` 绑定 owner、AI、run、callId、工具、参数摘要、执行代次、授权版本、TTL（默认 2 分钟）；仅 owner 本人能裁决；`once`/`always`/`deny`；相同决定重复调用幂等、不同决定抛 `approval_already_resolved`。`always` 只形成窄会话授权：同 owner+AI+工具+参数摘要+授权版本，任何改参或版本变化都要重新授权，重启即丢失。
- **预算**：`ToolBudget(maxCalls?, maxCost?)` 按 owner+AI+run 绑定；在认领时同步预占一次；重复/重放/拒绝/未认领不重复计费；耗尽后新调用落 `budget_exhausted`。
- **恰好一次认领与回执**：逻辑键 `ownerId+aiProfileId+runId+callId`；`ToolCallReceipt` 持久字段含调用键、运行代次、参数摘要、授权版本、status、attempt、claimCount、claimToken、approvalId/approvalStatus、receiptId、result、errorCode、时间戳。状态迁移（`begin`/`decideApproval`/认领/完成/对账/关闭）在 `await` 之外同步写内存与 `ToolCallLedger`，同一调用至多一次进入处理器；已认领/终态/未知后复用同 ID 改参抛 `call_conflict`。
- **结果未知先对账**：写处理器抛异常或 `dispatchTimeout` 超时 → `unknown`（`result_unknown` / `timeout`）；只读工具失败是确定 `failed`。`unknown` 不会被 `dispatch` 原地重试；`reconcile` 调处理器回执查询，成功/失败/确认未生效分别落 `succeeded`/`failed`/`failed(not_applied)`，查不清保持 `unknown`；超时后的迟到完成不会覆盖对账结果。
- **关闭恰好批准**：`close()` 同步取消所有 pending 审批与尚未认领的 approved 调用，每个审批最多一条 `approvalResolved`；先批准后关闭保留一次批准记录但调用取消不执行；已认领处理器继续完成自身回执；关闭后 `begin`/`dispatch`/`decideApproval`/`reconcile` 抛 `adapter_closed`，`query`/`readEvents` 仍可查终态。
- **有界事件缓冲与终态查询**：`ToolEventBuffer(capacity)` 环形缓冲，溢出淘汰最旧并累计 `droppedEvents`；事件仅含调用键/工具名/调用 ID/参数摘要/代次/授权版本/审批 ID/状态/错误码/回执 ID，不含参数或结果正文。`readEvents(afterSeq)` 在游标落后于最旧事件、超前或来自旧进程时返回 `needsResync=true`，改查 `query`/`queryByCall`/`receiptsForRun` 终态回执。`subscribe` 返回有界待读队列；未读超过 `maxPending` 立即 `slow_consumer` 断开且不阻塞生产；重连按 `lastAckedSeq` 读取并按需重查回执。
- **重启恢复**：适配器构造时扫描共享 `ToolCallLedger`：`awaitingApproval`/`approved` → `expired/restart_expired`（待审批/已批准未认领 fail-closed）；`claimed` → `unknown/restart_unknown`（必须对账）；已有终态保留。

## 3. 验收对照

| 验收项 | 测试（全部本机实跑通过） |
|---|---|
| 共享 17+1 逐名与固定摘要、严格 manifest、参数校验 | `packages/jingyu_core/test/r3_agent_tools_test.dart`（7 项） |
| 宿主 17 工具描述/schema/tier/capability 与共享定义一致 | `apps/host/test/agent_tools_test.dart`（4 个 app 工具）、`agent_read_tools_test.dart`（8 个读工具）、`agent_write_tools_test.dart`（5 个写工具） |
| 同名工具只注册一次、清单全有或全无、未知工具/坏参数早失败 | `packages/jingyu_tool_adapter/test/tool_adapter_test.dart`：`registration and shared manifest` 组（3 项） |
| 逐次审批、主体绑定、TTL、改参/改代次/改授权版本重新授权、撤权阻断、`always` 窄授权 | 同文件 `approval and reauthorization` 组（9 项） |
| 同调用只认领一次、回执与冲突 | 同文件 `exactly-once claim and receipts` 组（3 项） |
| 结果未知先对账、超时、迟到结果、只读失败、代次/改参校验 | 同文件 `unknown results and reconciliation` 组（4 项） |
| 预算预占、拒绝不计费、并发抢最后额度 | 同文件 `budget` 组（3 项） |
| 关闭恰好批准、多审批恰好一次、已认领完成不重复 | 同文件 `close and exactly-once approval resolution` 组（4 项） |
| 重启 fail-closed 与 `claimed→unknown` 对账、事件淘汰后终态查询 | 同文件 `restart recovery and terminal query` 组（4 项） |
| 有界事件环、慢消费者断开重连、恢复与取消 | 同文件 `bounded events and slow consumers` 组（2 项）+ `packages/jingyu_tool_adapter/test/event_buffer_test.dart`（7 项） |

实跑结果（Windows x64，Dart 3.14.0，`dart analyze --fatal-infos` 无问题）：

- `packages/jingyu_core`：`dart analyze --fatal-infos` 无问题；`dart test` 全量通过（含新增 `r3_agent_tools_test.dart` 7 项）。
- `packages/jingyu_tool_adapter`：`dart test` **39/39 通过**（`tool_adapter_test.dart` 32 项 + `event_buffer_test.dart` 7 项）。
- `apps/host` 聚焦：`dart test test/agent_tools_test.dart test/agent_read_tools_test.dart test/agent_write_tools_test.dart test/agent_write_policy_test.dart` **101/101 通过**（17 + 84）。

## 4. 范围边界与后续

- 本单交付共享契约、ToolAdapter 参考实现、端口与行为测试；**未**在生产 `apps/host` 的 `AgentBroker`/supervisor 工具循环里替换现有 `flutter_agent_harness` 工具路径（避免在本单改动现网审批行为），也**未**改私有 DSH Go 适配层；DSH/宿主生产接线需注入真实 `ToolAccessPolicy`、持久化 `ToolCallLedger` 与各工具 `ToolHandler`（含 `reconcile` 回执查询）。
- `InMemoryToolCallLedger` 与 `StaticToolAccessPolicy` 是测试/参考实现；真实持久化与策略由宿主现有 SQLite/策略存储或 DSH 侧注入，未接前不宣称重启持久/真实 DSH 端到端已验。
- 未实现真实厂商调用、真机、`create_document` 执行器（属 D2）；`create_document` 仅完成共享定义与 schema 注册。
- 下一单元：**G4b 绑定会话写回与交付幂等**（`commitTurn(source, result)`、回执唯一键、独立会话默认不写回、群/对外预览审批），前置 G3b/G3c/G4a/A1/M1 已具备/待合入。
