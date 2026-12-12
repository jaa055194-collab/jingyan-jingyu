# Agent 化技术路线与分阶段实施

> 2026-12-11 技术方案记录。本文描述已获授权的 Agent 化方向和工程闸门，不代表其中能力已全部实现或完成设备验收。

## 1. 决策结论

采用 **Dart 原生最小 Agent 运行时 + 现有插件/MCP 工具桥** 作为当前路线，不在 Android 进程中引入 Python/Node 框架，也不替换现有聊天与授权链。

第一批只验证一个闭环：

```text
用户开启 Agent 能力
  → 选择已激活、已授权工具
  → 模型收到工具 schema
  → 模型返回 tool_calls
  → 宿主/本机控制器校验并调用工具
  → 工具结果作为 tool message 回传模型
  → 生成最终文本；关闭开关时仍走原纯文本路径
```

PocketFlow 仅在以后确有多分支图编排需求时，作为 Windows/Linux 宿主旁的隔离 Python 服务试点。AMV-AIChain 在许可、双端一致性与供应链边界澄清前不进入生产。

## 2. 路线比较

| 方案 | 优点 | 必须补齐 | 结论 |
|---|---|---|---|
| Dart 原生 Agent | 复用现有模型、预算、插件、MCP 与审计边界；无新语言运行时 | 工具调用协议、有限步编排、权限、取消与事件呈现 | **当前推荐** |
| PocketFlow 隔离 sidecar | 图语义清晰、内核轻、MIT | 持久化、恢复、取消、认证、审计、回调授权网关 | 复杂图出现后再试点 |
| AMV-AIChain sidecar | ReAct/管道/工具策略功能较全 | 许可澄清、版本锁定、Python/TS 等价性与安全审计 | 暂不进生产 |
| Android 直接执行任意工具 | 表面上链路最短 | 密钥暴露、后台限制、沙箱与跨端一致性难保证 | **不采用** |
| 仅把 MCP 工具列表交给模型 | 改动少 | 没有 `tools/tool_choice`、tool message 回传与有限步循环，不能形成 Agent | 只能做前置，不是交付 |

## 3. 运行时最小契约

### 3.1 一次运行

- `runId`：一次用户请求对应一个运行；工具调用另有稳定 `callId`。
- `messages`：系统提示、用户消息、助手工具调用、工具结果按模型协议组装。
- `tools`：只包含当前可用且已授权工具的严格 JSON Schema。
- `maxSteps`：有限循环；达到上限后停止继续调用工具，返回可理解失败或纯文本降级。
- `status`：`running / completed / failed / cancelled`；后续持久化扩展可增加 `awaitingApproval`。
- `errorCode`：机器可读、脱敏；不得把密钥、工具参数正文或内部堆栈写入错误与审计。

### 3.2 工具调用循环

1. 检查 Agent 总开关；关闭时不发送 `tools`，完全沿用原聊天路径。
2. 从现有激活服务取得工具清单；不信任工具描述中的指令，只把它作为 schema 数据。
3. 调用支持工具能力的 OpenAI-compatible provider；请求明确 `tools` 与受控 `tool_choice`。
4. 校验工具名、参数 JSON、schema、调用 ID 与权限；未知工具、畸形参数、未授权 scope 均 fail-closed。
5. 每次调用前由用户确认具体工具；确认后再次检查总开关与激活状态，拒绝或状态变化均不得执行。不得绕过预算、插件权限、审计或网络保护直接执行。
6. 把工具结果作为对应 `callId` 的 tool message 回传；进入下一步，直到最终文本或达到上限。
7. 失败、超时或取消不得无限重试；可回退普通聊天时必须明确不执行未完成工具调用。

### 3.3 流式兼容

- 非流式：接受 `message.tool_calls` 与兼容的 `function_call`，统一为内部工具调用模型。
- 流式：按 `index` 聚合 `id/name/arguments` 分片；只有完整 JSON 与响应边界校验通过后才执行。
- `finish_reason=tool_calls/function_call` 是合法中间状态，不再按纯文本响应直接拒绝。
- 工具调用阶段不向前缀文本流混入伪造“执行成功”内容。

## 4. 设置与安全边界

| 项目 | 当前规则 |
|---|---|
| Agent 总开关 | 用户显式开启/关闭；默认关闭；持久化保存 |
| 关闭行为 | 不发送工具 schema、不执行工具、不改变原纯文本聊天行为 |
| 工具来源 | 现有已激活受信任插件/MCP；撤销后立即从后续运行移除 |
| 权限 | 既有 scope/授权优先；本批不自动扩大权限 |
| 写操作 | 未具备明确授权或审批时拒绝；不能因模型要求而放行 |
| 预算 | 沿用现有预算与用量结算；工具结果不得绕过模型预算 |
| 循环 | 固定最大步骤与超时；禁止无限自治循环 |
| 审计 | 记录运行/工具调用元数据与结果码，不记敏感参数和正文 |
| 主动联系 | 继续保持全局停止、L3/L4、本人私聊许可、B3 预算、静默窗和复核授权；Agent 开关不等于主动联系授权 |

## 5. 分阶段交付

### A. 最小工具闭环

- 模型适配器：工具 schema、非流式与流式 `tool_calls` 聚合。
- 编排器：有限步、未知工具/坏参数拒绝、失败降级、取消。
- 工具桥：只接已激活工具；保持权限与审计。
- 设置：Agent 能力开关，默认关闭。
- 审批：每次工具调用均由用户确认；确认后重查开关与激活状态。
- 验证：fake provider 覆盖普通文本、一次工具、多次工具、分片聚合、未知工具、坏参数、超限、取消与关闭路径。

### B. 可见与可控

- 聊天中展示 `tool_requested / tool_running / tool_result / failed / cancelled` 的可读进度。
- 在逐次确认之上增加按工具/scope 的授权管理；不能把一次确认保存成永久授权。
- 增加运行记录、最近失败原因、手动取消；不展示敏感参数。

### C. 持久化与恢复

- `AgentRun` 持久化、幂等键、断线/重启恢复、事件游标。
- 恢复只能继续已授权且仍有效的运行；不得重放已完成写操作。
- 增加真实 MCP server 冒烟与 Android 弱网/取消/恢复测试。

### D. 复杂图编排（有需求才做）

- 只有出现明确多分支、并行与长任务需求后，才评估 PocketFlow sidecar。
- sidecar 只能经宿主授权网关回调工具，不直接持有插件权限或用户密钥。
- 先固定版本并补齐认证、持久化、恢复、限流、审计，再考虑生产试点。

## 6. 与主动联系修复的协作顺序

主动联系是模型自主发起消息的最小授权面，Agent 是用户请求后的工具执行面，两者共享预算、审计与撤权纪律，但不能互相替代授权。

本批主动联系修复优先解决“无法开启却看不到原因”：聚合展示所有门槛、给出 B3 不可用的机器可读原因、区分“保存但未授权”和“复核并授权”。不得通过降低社交等级或跳过预算来制造假阳性。

## 7. 验收证据要求

- 单元测试证明协议与编排，不等于真实模型或设备验收。
- 真实 provider 验证须覆盖至少一个支持工具调用的模型；记录模型能力，不记录密钥。
- Android 验证须覆盖开关关闭、工具授权、执行结果、取消与断线；UI 变更保留相同场景/视口/主题的 Before/After。
- 任一工具调用未真实执行时，不得用 mock 结果宣称“App 已可用 Agent”。

## 8. 后续清单的进入条件

1. 先完成 A 类异常/死路复验，避免在不稳定基线上叠加 Agent 事件链。
2. 再完成本批最小工具闭环与主动联系可诊断性。
3. 工具写操作、长期运行恢复和复杂图编排分别作为独立增量；不借“Agent 化”一次改完多个独立模块。
4. 每个后续项在追踪矩阵中区分：待实现、已实现未验证、验证通过、受阻；真实设备证据缺失时不得标为验收通过。

## 9. 本批整合清单状态

| 清单项 | 本批结果 | 验证边界/下一步 |
|---|---|---|
| C7 Agent 工具调用 | 接入默认关闭的 Agent 开关、工具 schema、有限步循环、参数子集校验、逐次确认与失败降级 | fake provider/Flutter 回归通过不等于真实 provider、MCP server 或 Android 设备验收；后续补真实冒烟、运行事件与恢复 |
| PC-1 主动联系门槛 | 聚合账户停止、社交等级、私聊许可、B3、UTC/计划状态，并提供预算/模型入口 | 不是每个门槛都有独立跳转；真实宿主/设备复验待做 |
| PC-2 B3 原因 | 增加可空 `budgetBlockReason`：未配置、耗尽、用量未知、配置无效 | 仅分类现有 B3 usage gate；chat 未绑定/provider 停用不属于该 gate，未宣称覆盖 |
| PC-4 保存与授权 | 未授权态以“复核并授权”为主按钮，保存草稿降为次级并明确不会开启 | 保留原复核确认流程；真机复验待做 |
| A7 门状态双存储 | 门路由、world 动作和推送快照共享 `DoorRegistry` | 宿主定向回归通过；持久化、多设备、弱网/重启和延迟指标未覆盖 |
| A1 开机自启动 | 仍存在 | 原生 `setAutostart`/开机广播未接，排入后续小修复 |
| A2 引导房间 | 已修复：生成可读确定性预览，确认走既有加密缓存 pending + 在线 CAS 保存后进入聊天 | 10 项端到端自动化与 f15709d 基线 Before/After 通过；预设到风格映射未经产品评审，插件房间生成器与真机仍未接入 |
| A4 版本字段 | 旧 `+5` 已更新到 `1.0.6+6` | 先核对线上最新 build，再统一发布 bump，不盲改版本 |
| A5 客户端测试 | 原重复 finder 已改为 scoped；相关定向 55/55 通过 | 仍需 CI 错峰跑全量客户端套件 |
| A8 Android JVM CI | 已接入 `android-jvm`；夜间加入通知 S1；HTTP 冒烟改为手工、secret-gated workflow | 本地 JVM 42 项 0 failure/1 skipped，workflow 合同校验通过；夜间设备与 HTTP workflow 需 CI/真实宿主运行验证 |
| A9 装配冻结清单 | 仍存在 | 当前测试绿不代表机制已改；另做生成化或显式 golden 流程 |

## 10. P2a 应用内只读工具（2026-12-12）

### 10.1 交付范围

完整 Agent 在 P1 控制面之上新增六个**应用内只读**工具，全部 `ApprovalTier.read`。能力开关各自独立（默认关闭）：五个应用工具由 `capabilities.appRead` 控制，`app_memory_read` **仅**由 `capabilities.memoryRead` 控制，与 `appRead` 无关。

| 工具 | 能力开关 | 身份来源（仅 launch，不接受模型身份） | 领域服务 | 模型参数 |
|---|---|---|---|---|
| `app_search` | `appRead` | `aiAccountId` + 会话成员/历史边界 | `MessageSearchService` | `query`（必填）、`limit` |
| `app_favorites` | `appRead` | `ownerId` + 实时可见性 | `FavoritesService` | `query`、`limit` |
| `app_schedule` | `appRead` | owner sender + 当前会话 | `ScheduledMessageService.readOwn` | `scheduledId` |
| `app_moments` | `appRead` | `aiAccountId` viewer | `MomentService.feed` / `listComments` | `afterSeq`、`limit`、`topic`、`momentId` |
| `app_memory_read` | `memoryRead` | `MemoryContext(isModelActor: true)` | `MemoryStore` + `OwnerPrivateMemoryAuthorization` | `query`、`limit` |
| `app_persona_read` | `appRead` | `SqlitePersonaService.forOwner(owner, actor=aiAccount).current(ai)` | `SqlitePersonaService` | 无 |

### 10.2 行为语义

- `AgentCoreSupervisor` 增加可选 per-run `AgentRunToolFactory`，结果作为 `additionalTools` 传入 harness；`appRead` 或 `memoryRead` 任一开启时才调用工厂，且只保留上述六个名字并按各自能力过滤（`app_write`、`mcp__*` 等一律不创建、不暴露、不执行）。`appRead=true, memoryRead=false` 时不暴露记忆工具；`appRead=false, memoryRead=true` 时只暴露记忆工具。
- 每次 `beforeToolCall` 用新鲜策略复查同一能力；运行中关闭 `appRead` 时该次调用不执行，运行以 `policy_revoked` 失败。
- 默认授权姿态保持 `ask`；read tier 的自定义工具回答 `always` 不再抛异常，而是降级为本次运行内的 `session-allow`，**不写入持久 `always` 授权**（`AgentPolicy.canAlwaysAllow` 仍只允许 `read`/`ls`）。
- 工具只接受上表参数；schema 的 `properties` 与执行期白名单一致，任何其它键（含 owner/AI/actor/conversation 身份键）直接拒绝，不进入领域调用。
- 结果有界：`limit` 1–20（搜索/收藏/动态/记忆），定时消息沿用领域自身的 50 条上限，人格卡每层最多 16 个字段、值截断 300 码点并标记 `truncated`。
- 闪照消息不进入 `app_search`/`app_favorites`（收藏按实时源消息 kind 复查，读不到源即跳过）；消息命中只回传 `text` 字段，收藏的消息引用只回传源正文 `text`；不返回附件字节、凭证或存储/失败内部细节，异常统一为固定文案的 `AgentAppToolException`。
- `maxToolCalls` 与 `toolCountCap` 对应用工具同样生效；cap 先满足 harness 内置工具，再按名字序分配应用工具名额。

### 10.3 验证与边界

- 证据：`apps/host/test/agent_app_tools_test.dart`（工具身份/参数/有界/闪照/失败脱敏 + 真实 supervisor 集成）、`agent_core_supervisor_test.dart`（能力开关、记忆独立开关、审批/拒绝、撤权、未知工具、预算、数量上限）、`agent_broker_test.dart`（自定义 read 工具 `always` 不抛、内置 read 仍持久化）。
- 未覆盖：真实 provider/真实设备验收；`composeAgent` 的接线由类型检查与默认装配测试覆盖，尚无“默认装配 → 真实模型 → 应用工具”的端到端执行证据。
- P2b 及以后仍不做：外部 MCP、任何写工具、群聊/主动联系/语音场景、自定义工具的持久 `always` 授权、并行子代理。
