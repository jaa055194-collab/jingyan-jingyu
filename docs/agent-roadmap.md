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

## 10. P3 方向决定（2026-12-12）

- **决定来源**：orchestrator 依用户常设授权（“按约定持续推进，合并找 dsh”）作出；不再等待用户确认。
- **应用内写工具以 owner 名义（AI 代发）执行**：每次调用强制审批（写/执行/外发不可 `always`），并写一条有界审计；复用现有领域授权（成员可发帖、定时消息 sender 校验、记忆 owner-private 授权、动态要求人类作者）；**AI 不以自身身份发布**。
- **P3b 原始安全决定与未变边界**：harness 的 `policy` 后端自述为“词法检查，不是 shell 解析器，也不是隔离”，`CubeFsGuard` 自认存在 check-then-open 竞态；Windows 侧另有未执行验证的静态风险。因此**沙箱命令行不交付**：`kernel` 只包裹被派生的子命令且需要 `homeDir`（宿主未传，会被拒绝而非降级），Windows `enforces=false`，进程内文件工具无法获得 OS 级隔离。现有 `shell` 沿用 P1 默认（开启但 `bash` 为 `ask`，仅 `echo/printf/pwd`），**不得扩大命令面**。
- **P3b slice 1（宿主用户文件，已实现）**：新增 `owner_files` migration 1304，以及默认关闭的 `save_file` app write tool 与 `list_files`/`read_file` read-tier tools；owner 身份只取自 `launch.ownerId`，文件内容不进入审计。文件内容进入 owner 自己的附件库（`kind=text`、`conversation_id=null`），不在 `agent-workspaces` 保留持久产物；`owner_files` 只保存 owner、run、幂等键、加密文件名、MIME 与大小的元数据。单文件 256 KiB，每 owner 64 MiB/100 文件，每 run 8 次；超限返回固定 `owner_file_budget_exceeded`。幂等键 `(owner, key)` 唯一，重复调用返回既有附件，不占用 pending 槽位。任何失败先 abort pending，完成后的失败删除附件与元数据；审计失败会回滚刚保存的文件。宿主路由只服务 owner：列表元数据、256 KiB 有界 base64 内容、删除；不为通用二进制下载开门。departure purge 已测试删除 `owner_files`、附件索引与 blob。`appWriteOwnerFiles` 不进入 v1/`additive`/`additive-write` 三套既有 wire 投影。
- **P3b slice 1 scratch 边界（已实现）**：agent run 根目录按磁盘真实字节（不跟随 symlink）施加 run 256 MiB、owner 512 MiB、whole-root 2 GiB 上限；超限在写入前 fail-closed，读写/删除仍可用。run 根是仅临时目录：completed、failed、cancelled 与 create 失败都会在 run 终态/finally 删除整个 run 根，不再只删 `.ephemeral-session`。harness 的内置 file read/write tools 仍未注册给模型，shell/cube 策略未修改。
- **P3b 后续边界**：客户端文件管理 UI、Before/After 证据、capability wire/开关中心是后续 slice；attachments blob 仍明文落盘、未纳入导出/导入；owner_files 无 TTL/保留清理，依赖 departure purge；本 slice 未在真实服务器/systemd 或真实 provider 验证。
- **P3b 待决产品问题**：工作区是 owner 可见功能还是内部草稿；AI 删除 / owner 离场 / 策略关闭后的保留；备份与迁移是否纳入；配额数值与超限行为；文件内容是否允许出现在审批卡与审计（`audit_log.meta` 为明文 JSON）；`shell` 是否保持默认开启（已发布客户端每次保存都硬编码 `shell: true`）；在 Windows 无 OS 级隔离、其余平台仅词法策略的前提下是否仍要沙箱命令行；同一 AI 是否允许并发运行（当前仅靠单 worker 调度器串行，且会阻塞消息队列至多 10 分钟）。
- **污点规则**：外部/不可信来源的工具结果不得在无显式审批下触发写入或外发。写工具一律逐次审批（`write`/`edit`/`bash` 不可 `always`，session-allow 仍映射为 prompt），该规则由此满足；当前没有来源/污点标记。
- **已知限制/未决**：领域层不支持 AI 自身身份发布；记忆 `capture` 只接受可信分类器候选，写入需正确标记来源；定时消息在调度后的撤权语义；`echo/printf` 重定向是独立于 `fileWrite` 的写文件路径（现有测试即断言仅开 shell 也能写文件），`echo $VAR` 会把宿主环境变量带进工具结果与模型；内置工具的参数/结果摘要（最多 2 KiB 文件内容或命令文本）会写入明文 `audit_log.meta`。

## 11. C1 审批卡显示写入正文（2026-12-12）

- **决定**：owner 在批准 `send_message` / `create_scheduled_message` / `write_memory` / `publish_moment` 之前必须看到正文。宿主新增 `agentAppToolPreview(toolName, arguments)`，只对这四个 owner 代发写工具投影 `arguments['text']`（剥离控制字符、按 280 rune 截断并带 `previewTruncated`）；读工具、MCP 与内置工具一律返回 null。
- **边界**：preview 只进入 `approval_requested` 运行事件（服务端再按 280 rune 收敛一次）。`agent_approvals` 行、`tool_requested` / `tool_running` / `tool_result` 事件、`agent.approval.resolved` 与工具审计的 `audit_log.meta` 全部保持无正文（仍只有 `[provided]` 与 `argumentsChars` / `resultChars`）。`_argumentsSummary` 与 `agentAppToolArgumentsSummary` 逐字节不变。运行事件本就加密落库（AES-GCM，AAD `agent_event:runId:seq`）并按 cursor 重放，因此**无需 schema 变更与迁移**，重连仍能看到 preview。
- **客户端**：只在 `approval_requested` 且 tier 为 write 时接受 `preview` / `previewTruncated`；类型宽容（非法值丢弃预览但保留事件，绝不断流），再按 280 rune 截断；**不做掩码**——看不清正文的批准不构成知情同意。卡片在既有“参数摘要（已限长并脱敏）”之上渲染纯文本块（无 Markdown、无链接解析，8 行省略，截断时给出提示），审批决定后仍保留 preview。
- **隐私取舍**：
  1. 运行事件没有保留期与删除路径，preview 会随事件长期存在，**包括被拒绝或超时拒绝的写入**；它只在静态加密下保存，未新增任何明文落点。
  2. 事件流本来就持久化 `text_delta` 分片，正文并非第一次进入运行事件；preview 只是把“即将被写入的正文”提前暴露给 owner。
  3. 明文审计边界未变：`audit_log.meta` 仍只有标量，不含正文。
  4. 卡片内嵌在聊天流中，因此取小上限（280 rune / 8 行）以控制溢出与误触。
  5. 不写入 `agent_approvals` 行（该行当前只写不读），避免把正文扩散到第二个存储。
- **未决**：preview 没有独立的保留期、撤回或清除路径；若后续要求“拒绝后清除”，需要事件保留策略与迁移，属于独立分片。

## 12. 全局运行排队决定（2026-12-12）

- **决定来源**：用户要求“多人同时使用 Agent 时按到达顺序排队、提示用户任务正在排队、一次只跑一个，以降低 2C2G 服务器资源占用”。
- **单槽全局 FIFO**：全局容量常量 `agentRunCapacity = 1`；一个运行在其整个生命周期（`running` 与 `awaiting_approval`）都占用该槽，排队运行严格按到达顺序在槽释放后启动。
- **无时间上限**：排队不设超时，排队运行一直等到轮到自己。
- **队列长度上限**：`agentMaxQueuedRuns = 50`。这是容量闸门而不是时间限制；队列已满时新运行以固定中立错误码 `queue_full` 失败（不调用模型、不创建工作区栈、不丢消息），并回退普通回复。
- **服务端持久化**：排队状态是服务端状态。运行以 `queued` 状态与单调 `queue_seq`（到达顺序）写入 `agent_runs`（迁移 1303），因此关闭手机不会丢失排位；宿主启动时 `AgentBroker.recover()` 按到达顺序重建队列。
- **重启语义**：崩溃前已经开始的运行以固定原因 `host_restart` 失败关闭，**绝不静默重跑**（避免重复副作用），其待审批行置为 `denied`；只有尚未开始的排队运行会恢复。
- **绝不死锁**：槽位在每条终止路径（完成、失败、取消、审批超时后的运行结束）都由 `finally` 释放并触发下一个排队运行；队列拒绝、取消排队运行与启动失败都会继续泵队列。
- **模型绑定不变**：队列不改变模型解析。恢复运行沿用提交时持久化的 owner/AI/AI 账号/会话身份，因此仍是提交它的那个 AI 的模型与 API。
- **状态与事件端到端**：新增 `queued` 运行状态与 `run_queued` 事件（只带 1-based `position`，不带任何消息内容）；`run_started` 仍在真正开始时发出。取消排队运行沿用既有取消路径：离开队列、记录终止取消、下一位启动。
- **审计**：入队写一条有界 `agent.run.queued` 记录，仅含 `position`，不含消息内容。
- **客户端**：运行模型新增 `queued`；时间线在排队期间显示「任务正在排队中（第 N 位）」，其余不变。运行状态读取同时投影实时 `queuePosition`。
- **边界/未决**：位置以入队事件为准，前面的运行出队后不会补发新的 `run_queued` 事件，客户端在下次读取运行状态时才得到新位置；队列长度上限、恢复时来源消息已被撤回/编辑时的 `source_unavailable` 失败、以及客户端侧运行发现（P1 已知限制：ChatPane 仅接收外部注入的 `AgentRunController`）均未在真机验证。
