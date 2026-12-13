# Agent 技术路线与实际交付（P0–P4）

> 2026-12-13 修订。本文取代 2026-12-11 的「Dart 原生最小 Agent 运行时」方案稿：实际路线是把 pinned `flutter_agent_harness` 进程内嵌进现有宿主，P0–P4 已按切片建成，P5 不在授权范围。
>
> 口径：**已建成**指代码与聚焦测试已落地；**已验证**只指本文列出的测试/静态检查；**未验收**指没有真实设备或真实 provider 的端到端证据。

## 1. 决策结论（P0 选型）

采用 **pinned `flutter_agent_harness` 1.0.869 纯 Dart、进程内嵌** 作为 Agent 运行时，由宿主保留身份、策略、审批、事件、工作区与审计边界。不自研最小运行时，不引入 Python/Node，不拆独立 Agent 服务。

- 复用现有宿主：owner/AI 身份、用户自己的模型绑定、预算与用量结算、审计、AES-GCM 静态加密、既有聊天与授权链。
- **OpenCode sidecar 只保留为回退路径**，默认部署不运行。
- 同一窗口实测：harness CLI 约 **206 MB 峰值 / 199 MB 平均**；OpenCode sidecar 约 **534.5 MiB 峰值**。目标机是 **2C2G**，因此全局单并发，**并行 subagent 永久关闭**。
- 关闭开关时不发送工具 schema、不执行工具，完全沿用原纯文本聊天路径。

首批闭环（P1–P4）现已建成：

```text
用户开启 Agent 能力（默认关闭）
  → 选择已授权能力位与工具
  → 模型收到工具 schema
  → 模型返回 tool_calls
  → 宿主校验、逐次审批、执行
  → 工具结果作为 tool message 回传
  → 生成最终文本；关闭开关时仍走原纯文本路径
```

## 2. 路线比较（按实际结果更新）

| 方案 | 结论 | 依据 |
|---|---|---|
| 进程内嵌 pinned `flutter_agent_harness` | **采用** | 纯 Dart、无新运行时；复用宿主边界；同窗口内存最低 |
| OpenCode sidecar | 只作回退 | 同窗口峰值约 534.5 MiB；多一个进程、端口与生命周期要守 |
| PocketFlow 隔离 sidecar | 未采用 | 多分支图编排需求尚未出现；持久化、恢复、认证、审计成本高 |
| AMV-AIChain sidecar | 不进生产 | 许可、双端一致性与供应链边界未澄清 |
| Android 直接执行任意工具 | 不采用 | 密钥暴露、后台限制、无 OS 级沙箱、跨端一致性差 |
| 仅把 MCP 工具列表交给模型 | 不成立 | 缺 tool 协议、tool message 回传与有限步循环，只能做前置 |

## 3. 实际运行时形态

| 层 | 实现 | 关键边界 |
|---|---|---|
| 运行编排 | 宿主 `AgentBroker`：持久化运行、全局单槽队列、审批状态机、取消 | 容量 1；队列上限 50；重启不重跑 |
| 模型循环 | harness core supervisor：模型调用、工具循环、compaction、planning | 每个运行独立 stack；每次工具调用前重读策略 |
| 模型访问 | 宿主 model proxy 解析 owner 自己的绑定；预算与用量结算 | 不新增 provider/key 路径；队列不改变绑定 |
| 事件 | 每运行单调 `seq`；载荷 AES-GCM 加密；cursor 重放 SSE | 事件含生成文本与审批 preview；审计不带正文/参数 |
| 审批 | `approval_requested` → 待批/超时/拒绝；写与外发逐次确认 | 审批后重查开关与策略修订 |
| 工作区 | 每运行临时根目录 + owner 文件库；终态删除运行根 | run 256 MiB / owner 512 MiB / 全根 2 GiB；写入前 fail-closed |
| 定时 | 只读工具子集、逐 schedule 启用、预算上限、幂等投递 | 默认关；只投本人私聊且默认关 |
| 客户端 | 运行时间线、审批卡、开关中心、运行历史、用量面板 | 验收边界见 §8 |

## 4. 运行时契约

### 4.1 一次运行

- `runId`：一次请求一个运行；工具调用另有稳定 `callId`。
- `messages`：系统提示、用户消息、助手工具调用、工具结果按模型协议组装。
- `tools`：只包含当前能力位允许且策略装配的工具，schema 严格。
- 预算：默认单次 8 步 / 8 次工具 / 32,768 token / 1,000,000 micros / 600 秒；每日 100,000 token / 5,000,000 micros；工具数上限 16。策略可改小，不能绕过。
- `status`：`queued / running / awaiting_approval / completed / failed / cancelled`。
- `errorCode`：机器可读、脱敏；不写密钥、工具参数正文或内部堆栈。

### 4.2 工具调用循环

1. 检查总开关与场景闸门；关闭时不发送 `tools`，完全沿用原聊天路径。当前只有 owner–AI 私聊可触发。
2. 按能力位装配工具；工具描述只作 schema 数据，不当作指令。
3. 用 owner 自己的绑定调用模型，请求 `tools` 与受控 `tool_choice`。
4. 校验工具名、参数 JSON、schema、调用 ID 与领域权限；未知工具、畸形参数、未授权 scope 全部 fail-closed。
5. 写、执行、外发逐次确认；读工具可按 run 作用域 session-allow。确认后重查开关与策略修订，拒绝或状态变化不得执行。
6. 把结果按 `callId` 作为 tool message 回传，进入下一步，直到最终文本或达到上限。
7. 失败、超时或取消不无限重试；回退普通聊天时明确未执行未完成的工具调用。

### 4.3 流式与事件

- 非流式接受 `message.tool_calls` 与兼容的 `function_call`，统一为内部工具调用模型。
- 流式按 `index` 聚合 `id/name/arguments` 分片；只有完整 JSON 与响应边界校验通过后才执行。
- `finish_reason=tool_calls/function_call` 是合法中间状态；不向前缀文本混入伪造的“执行成功”。
- 事件按运行 `seq` 排序并加密落库；客户端凭 cursor 重放，断线重连不跳事件。

## 5. 设置与安全边界（常设规则）

| 项目 | 规则 |
|---|---|
| 默认 | **默认拒绝**：开关、场景、读/写能力位默认关闭。唯一例外是 `shell` 默认开，但命令面仅 `echo/printf/pwd` 且逐次审批。 |
| 身份 | owner 只取认证 principal；不接受 body、query 或模型给出的 owner/会话身份。 |
| 场景 | 只有 owner–AI 私聊；群聊、主动联系、语音不在本轨道。 |
| 加密 | 消息正文、审批正文、运行事件、定时 prompt 静态 AES-GCM；AAD 绑定行/运行/序号。 |
| 审计 | 不记消息正文、工具参数、凭据；只记标量元数据、结果码与有界长度。 |
| 写与外发 | **每次调用**确认；`write/edit/bash` 不可 `always`；session-allow 仍映射为 prompt。 |
| 读 | 可按 run 作用域 session-allow；`read/ls` 是唯一允许 `always` 的工具。 |
| 并发 | 全局容量 1 的 FIFO；**并行 subagent 永久关闭**（解析层直接拒绝 `true`，不是默认值）。 |
| 设备侧旧 Agent | **在完整 Agent 完全上线前保留**现有设备侧轻量 Agent，不提前删除。 |
| 外部 MCP | 仅 operator allowlist 的只读工具；guarded transport；每次调用重读策略。 |
| Web | 仅 keyless DuckDuckGo 搜索与经宿主 guarded HTTP 的单页 fetch；Brave/Tavily 与 harness host-gateway 模式保持关闭。 |
| Shell | 默认开启但只允许 `echo/printf/pwd`；重定向、管道、串联、变量/命令展开在审批前拦截。 |
| 定时 | 只读工具子集、默认关、逐 schedule 启用、预算只能收紧、幂等、全量审计、失败可见。 |
| 定时投递 | 只进 owner 与该 AI 已有的私聊；逐 schedule 开关默认关；不进群、不外发。 |
| 主动联系 | Agent 开关不等于主动联系授权；继续受全局停止、L3/L4、本人私聊许可、B3、静默窗约束。 |

## 6. 分阶段实际交付

| 阶段 | 主题 | 状态 |
|---|---|---|
| P0 | 选型 | 已建成 |
| P1 | 宿主 + 客户端骨架 | 已建成 |
| P2 | 只读工具 | 已建成 |
| P3 | 写工具与工作区 | 已建成 |
| P4 | 完整能力 | 已建成（验收边界见 §8） |
| P5 | 群聊、主动联系、语音、审批推送、升级加固 | **不包含**（owner 决定） |

### P0 选型

- 进程内嵌 pinned harness 1.0.869；OpenCode sidecar 只作回退；2C2G 单并发；subagent 永久关闭。

### P1 宿主 + 客户端骨架

- per-owner/per-AI 默认关闭开关；持久化策略与修订号；已发布客户端的 12 键 wire 合同保持闭合。
- 运行 broker：持久化 `agent_runs`、状态机、取消、待审批超时。
- 模型访问走 owner 自己的绑定；预算代理与每日用量台账。
- 每运行 `seq` 事件、SSE cursor 重放、断线重连。
- Android 运行时间线、审批卡、取消；写操作审批卡展示正文（见 §9.2）。

### P2 只读工具

- 10 个 owner 作用域应用内只读工具：会话、消息、群、资料、搜索、收藏、定时消息、动态、记忆、人格。
- operator allowlist 的只读外部 MCP 桥：UrlGuard 校验、只读工具、guarded POST、逐次重读策略、值无关审计、结果截断。
- 9 个读能力位以 `caps=additive` opt-in wire 扩展交付；旧客户端缺键即关闭。

### P3 写工具与工作区

- 4 个 owner 代写工具：发消息、定时消息、写记忆、发动态；另有 `save_file` 与 `list_files`/`read_file` 文件工具。
- 写能力位客户端开关；`caps=additive-write` 24 键 opt-in；写工具逐次审批，审批卡显示写入正文，审计无正文。
- owner 文件工具不进入 v1/`additive`/`additive-write` 三套 wire 投影，经可信 store API 启用。
- 每运行工作区 + owner 文件库（单文件 256 KiB、每 owner 64 MiB/100 文件、每 run 8 次）；终态删除运行根；存储配额。
- shell 守卫：审批前拦截重定向/串联/展开；命令面不扩大。
- 定时消息与记忆写入的调用方幂等键。
- 宿主 systemd 内存上限：默认 `MemoryMax = 75% MemTotal`、`MemoryHigh = 85% × MemoryMax`，可关闭。
- 全局运行队列容量 1（见 §9.3）。

### P4 完整能力

- 运行历史：宿主只读 owner-scoped 列表 API + 客户端列表/详情。
- 用量与费用：宿主只读聚合 API + 客户端面板；不估算缺失值，不写台账。
- 宿主 pinned 上下文压缩：75% 触发、保留约一半窗口，只用主模型与主连接，不读 CLI/项目/客户端设置，不引入第二 provider 路径。
- 规划模式：现有开关后的单次无工具规划轮，最多 6 步 × 160 rune、脱敏、复用 `text_delta` 事件；失败降级为无计划。
- Skills：宿主自有注册表，默认空，不内置 skill；模型与工作区都不能新增；上限 16 个 / 32 KiB。
- Web：keyless DuckDuckGo + 单页 fetch，全部走 guarded HTTP；Brave/Tavily 与 host-gateway 模式关闭。
- 定时触发：见 §9.4。

## 7. 明确不做与仍未交付

- 并行 subagent：永久关闭。
- 沙箱命令行：不交付。harness `policy` 自述为词法检查而非 shell 解析器/隔离，`CubeFsGuard` 存在 check-then-open 竞态，Windows `enforces=false`；现有 shell 保持 `echo/printf/pwd` 与逐次审批。
- PocketFlow / AMV-AIChain：不进入生产。
- 客户端 owner 文件管理页：未交付；宿主路由已存在。
- 定时触发的“立即运行”按钮：无；启用一个已到期 schedule 即下一次 tick 触发。
- 定时触发的外部/群投递：结构上不存在。
- P5 全部项：不做。

## 8. 验证状态（诚实边界）

下表区分 **已验证**（有聚焦测试或静态检查）与 **未验收**（没有真实设备/真实 provider 端到端证据）。

| 范围 | 已有证据 | 未覆盖、未验收 |
|---|---|---|
| 宿主协议与编排 | `apps/host/test/agent_*` 聚焦测试：broker/queue/supervisor/policy/审批/事件/工作区配额/owner 文件/MCP/web/planning/usage；迁移与装配顺序测试；`dart analyze --fatal-infos` | 真实 provider、真实 MCP server、真实 2C2G 服务器 |
| 客户端交互 | `apps/client_flutter/test/agent_*` widget 测试；`evidence/agent-*` 的 Before/After **真实 Flutter 渲染**（390×844、固定主题） | Android 真机/模拟器、live host SSE、真实工具执行 |
| 定时触发 | 宿主聚焦测试：store/routes/admission/scheduler | 真实时间到点、真实 provider、真实设备上的投递 |
| 部署上限 | systemd unit/drop-in 的脚本检查与模板渲染 | cgroup v2 对子进程的计入方式、OOM/restart 行为、容量是否合适 |
| 选型内存 | harness CLI 与 OpenCode sidecar 同窗口实测 | 嵌入宿主后的 RSS 未按同一口径复测 |
| 真实端到端 | **无** | **截至本文没有真实设备或真实 provider 的 Agent 端到端验收记录** |

- 单测证明协议与编排，不等于真实模型或设备验收。
- Flutter widget 渲染证明布局与交互，不等于 Android 真机、live 宿主或真实 SSE。
- 任一工具调用未真实执行时，不得用 mock 结果宣称“App 已可用 Agent”。
- 本文基线 `origin/main 337691ff`（2026-12-13）；P4 的定时触发/投递与用量面板为收口切片，写作时仍在合并前，合并后应按同一口径复核测试与验收边界。
- 旧版 §9 的 C7/PC-1/A7 等整合清单属于 2026-12-11 批次，已由 `implementation-status.md` 与 `requirements-traceability.md` 接管；其中 C7 的后续项（真实冒烟、运行事件、恢复）已在本轨道 P1/P4 建成，真实环境验收仍按本表口径。

## 9. 关键决定记录

### 9.1 P3 写工具与工作区（2026-12-12）

- **owner 代写**：AI 以 owner 名义，不以自身身份发布；每次写/外发审批；有界审计；复用领域授权（成员可发、定时 sender 校验、记忆 owner-private、动态人类作者）。
- **沙箱命令行不交付**（原因见 §7）；`shell` 沿用 P1 默认，不扩大命令面。
- **owner 文件**：迁移 1304；只存 owner/run/幂等键/加密文件名/MIME/大小元数据；内容进 owner 附件库；单文件 256 KiB、每 owner 64 MiB/100 文件、每 run 8 次；`(owner, key)` 唯一；失败先 abort pending 并回滚；离场 purge 覆盖 `owner_files`、附件索引与 blob。
- **run 根**：按磁盘真实字节限制（不跟随 symlink），终态/finally 删除；配额在写入前 fail-closed，读写/删除仍可用。
- **未决**：attachments blob 仍明文落盘且未纳入导出；`owner_files` 无 TTL，依赖离场 purge；工作区是 owner 可见功能还是内部草稿；文件内容是否允许进入审批卡/审计（`audit_log.meta` 为明文 JSON）；同一 AI 的并发当前只靠单槽队列串行。

### 9.2 C1 审批卡显示写入正文（2026-12-12）

- 只对 4 个 owner 代写工具投影 `arguments['text']`：剥离控制字符、280 rune 截断；读工具、MCP 与内置工具一律 `null`。
- 只进入 `approval_requested` 事件；`agent_approvals` 行、`tool_requested/running/result`、`agent.approval.resolved` 与审计全部保持无正文。
- 客户端按 280 rune 再截断，纯文本 8 行，不做掩码；拒绝或超时后 preview 仍随事件保留。
- **未决**：preview 没有独立保留期、撤回或清除路径；若要求“拒绝后清除”，需要事件保留策略与迁移，属于独立分片。

### 9.3 全局运行排队（2026-12-12）

- **单槽 FIFO**：`agentRunCapacity = 1`；`running` 与 `awaiting_approval` 都占槽；排队无超时。
- **队列上限**：50。满时新运行以固定 `queue_full` 失败（不调模型、不建工作区、不丢消息），回退普通回复。
- **服务端状态**：`queued` + 单调 `queue_seq`（迁移 1303）；重启按到达顺序恢复；已开始的运行以 `host_restart` 失败关闭，**绝不静默重跑**，待审批置 `denied`。
- **绝不死锁**：终止路径 `finally` 释放槽并泵下一个；队头启动失败也继续泵。
- **模型绑定不变**：恢复运行沿用提交时持久化的 owner/AI/AI 账号/会话身份。
- **客户端**：显示「任务正在排队中（第 N 位）」；位置以 `run_queued` 事件为准，出队后不补发，下次读取运行状态才看到新位置。

### 9.4 P4 定时触发（2026-12-13）

- **只读由构造保证**：工具注册与硬闸门都限制在 `agentScheduledReadToolIds`；无写工具、无 shell、无外部 MCP、无 subagent；不靠 prompt。
- **默认关**：创建即禁用，`enabled` 必须单独调用；外层闸门仍是 `enabled + privateChat`，逐 schedule 的 `enabled` 是 opt-in。
- **预算**：per-schedule caps 只收紧 live 预算，不放大；三处读取预算的路径同时生效。
- **幂等**：`source_message_id = scheduled:<scheduleId>:<occurrenceMs>` 的唯一约束保证一个到期时刻最多一个运行；崩溃窗口的重复投递记 `duplicate` 并推进槽位。
- **审计与可见性**：`agent.schedule.fired` / `<status>` / `duplicate`；运行状态、`last_status`、`last_delivery_status` 都可见，失败不是静默丢弃。
- **投递**：只解析 owner 与该 AI 已有的 direct conversation（由既有 consent grant 指向），不新建会话；群与其他账号结构上不可能；正文走既有消息加密；一个运行最多一条、确定性幂等键；开关 `deliverToChat` 默认关，失败记录在运行行、schedule 行与审计。
- **未决**：无客户端专用界面；无“立即运行”按钮；排队中的定时运行只有自由槽路径有测试覆盖；真实到点触发未在服务器验证。

## 10. 与主动联系的协作顺序

主动联系是模型自主发起消息的最小授权面，Agent 是用户请求后的工具执行面，两者共享预算、审计与撤权纪律，但不能互相替代授权。**Agent 开关不等于主动联系授权**。

本轨道不交付主动联系（P5 不做）。后续若做，仍先解决“无法开启却看不到原因”：聚合展示所有门槛、给出 B3 不可用的机器可读原因、区分“保存但未授权”和“复核并授权”；不得通过降低社交等级或跳过预算制造假阳性。

## 11. 验收证据要求与后续进入条件

- 单元测试证明协议与编排，不等于真实模型或设备验收。
- 真实 provider 验证须覆盖至少一个支持工具调用的模型；记录模型能力，不记录密钥。
- Android 验证须覆盖开关关闭、工具授权、执行结果、取消与断线；UI 变更保留相同场景/视口/主题的 Before/After。
- 任一工具调用未真实执行时，不得用 mock 结果宣称“App 已可用 Agent”。
- 每个后续项在追踪矩阵中区分：待实现、已实现未验证、验证通过、受阻；真实设备证据缺失时不得标为验收通过。
- 后续增量各自独立：群聊、主动联系、语音、审批推送、升级加固；不借“Agent 化”一次改多个独立模块。
