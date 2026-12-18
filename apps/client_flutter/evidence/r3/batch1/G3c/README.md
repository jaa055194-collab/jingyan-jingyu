# R3/G3c 本机模型与联网切换 — 公开层验收与证据

- 工单：`7b10a7e7d61261ab0b4371712faf6107` / `model-g3c-7b10a7e7d612`
- 基线：`main@66124397b84cc87eb0b2d715622f6c4b0782495d`（G0 #421、G3a #441/#442 已合并）
- 排单：G3c「本机模型与联网切换、tool_calls 和结果回填；飞行模式工具闭环，失败显式降级」；前置 G0、G3a。
- 工单补充：本机 llama 适配（模板/工具 schema/参数/调用 ID/流式回填/取消/终止）与 BYOK 直连；协议样例先行。验收：本机只读工具+合成回执闭环；飞行模式先读文件再生成文档并按产物 ID 二次修改；记录首字/内存/模型版本/成功率。2 PRs。
- 对齐口径：2026-12-18 已向「GPT大人」核对并按回复拆单——官方 DSH 执行 Agent 循环，鲸言提供统一模型适配层；本机模型（Qwen2.5-0.5B-Instruct Q4_K_M，2048 ctx，ARM64 原生）与联网 BYOK 直连共用单轮协议；本机模板为 Qwen2.5 Hermes 风格 `<tools>` / `<tool_call>` / `<tool_response>`，模型输出不含调用 ID，由适配层生成并保存；真实文档二次修改属 G6 联调，G3c 公开层验证只读工具 + 合成回执。
- 交付：2 个 stacked PR
  - **G3c-1（PR1）**：`agent/r3-g3c-model-protocol/model-g3c-7b10a7e7d612` — 协议样例、统一模型协议、单轮 BYOK 适配、模型路由、G3a 授权摘要与切换、官方运行时注入点。
  - **G3c-2（PR2）**：`agent/r3-g3c-local-llama/model-g3c-7b10a7e7d612` — Qwen 模板、原生流式 ABI/FFI、本机工具调用解析与回填、只读工具 + 合成回执闭环、预算与终止、离线验证、G6 待验矩阵。

> 本目录只放脱敏的协议样例索引、测试/构建结果与待验矩阵；不含密钥、人格正文、真实聊天内容或设备私有抓包。

## 1. 协议样例先行（PR1）

- 样例目录：`packages/jingyu_core/test/fixtures/agent_model/`（`README.md`、`manifest.json`、`tools.json`、4 组请求金样、30 个非流式响应、24 个流式 SSE；共 58 个 fixture）。
- 本机模板样例（PR2）：`apps/client_flutter/test/fixtures/agent_model/qwen25/`（`manifest.json`、`tools.json`、`requests/`、`prompts/`、`outputs/`；13 个提示金样 + 27 个解析样例，共 40 个 fixture；金样由官方 `chat_template` 以 Jinja2 + transformers `tojson` 语义渲染并叠加文档化中性化）。
- 驱动脚本：`apps/client_flutter/tool/g3c_evidence.dart` 读取两个 manifest 并把每个样例实际送入真实协议编解码器与本机模板/解析器，生成 `protocol-matrix.json`（当前 core 58/58 + Qwen 40/40，合计 98/98 一致）。
- 覆盖：OpenAI Chat Completions 请求（`messages`、`tools`/JSON Schema、`tool_choice`、生成限制、`stream`）；普通响应（文本、单/多工具、文本+工具、`length` 截断、`content_filter`/`refusal`、空文本等）；流式响应（按 choice/tool index 聚合，ID/名称/参数分片、交错调用、多字节 UTF-8、用量帧、`[DONE]`）；结果回填（assistant `tool_calls` + `role=tool` + `tool_call_id` 配对）；异常（未注册工具、非法/截断 JSON、schema 类型/额外字段、重复/缺失 ID、密钥回显、未知/冲突 finish_reason、finish 后内容等）。
- 终止语义（公开基线）：
  - `stop` → 文本作为最终答案；携带 tool_calls 非法。
  - `tool_calls` → 工具调用必须 ID 唯一、名称已注册、参数为完整 JSON 对象并通过 schema；否则显式失败。
  - `length` → 保留部分文本但**丢弃全部工具调用**（截断参数不执行）；`content_filter`/`refusal` → `contentFilter` 并丢弃工具调用。
  - 缺少 finish_reason → `truncated`（即使收到 `[DONE]`）；`[DONE]` 只是传输结束；有 finish_reason 但无 `[DONE]` 视为正常结束（与既有私聊流式行为一致）。
  - 取消 → `cancelled`；部分结果不当作完成；密钥回显/泄露 → `invalidResponse`。

## 2. 模型绑定、授权与切换（PR1）

- 统一模型协议：`packages/jingyu_core/lib/agent_model.dart`（导出 `src/agent/agent_model.dart`、`agent_model_protocol.dart`）：
  - `AgentModelBackend { local, byok }`、`AgentModelCapabilities`（text/streaming/toolCalls/contextTokens/maxOutputTokens/template）、`AgentModelRoute`（backend/providerId/modelId/modelRevision/capabilities/credentialRef；local 必须无凭据引用、providerId=`local`；byok 仅携带受控引用 `ref:`/`credential:`/`provider-config:` 形式，不含明文密钥）。
  - `AgentModelMessage` / `AgentModelTool` / `AgentModelRequest` / `AgentToolCall` / `AgentToolResult`（`executionKind: real|synthetic`）/ `AgentModelTurnResult` / `AgentModelEvent`（TextDelta、ToolCallDelta、Usage、Completed、Failed、Cancelled）/ `AgentModelFailure`。
  - 配对授权：`providers[i]` 与 `models[i]` 是同一 `(providerId, modelId)` 配对；不做两个独立列表的笛卡尔积；长度不一致或空列表 fail-closed（空=待选模）。`agentModelAuthorizationDigest` 为规范化配对集合的 SHA-256。
- G3a 绑定证据与切换（`official_local_material.dart`、`official_agent_material_sync.dart`）：
  - `LocalModelScope` 新增 `selected`（当前路由记录）；运行时 wire `modelScope` 仍保持 G3a 的 `{providers, models, restricted:true}`，不向运行层发送 `credentialRef`/`selected`。
  - `LocalBindingEvidence` 纳入 `modelAuthorizationDigest`：**授权配对变化** → 旧绑定立即退役，下次同步分配新的 `authGeneration`（测试：`official_model_scope_test.dart`「changing authorized pairs retires...」）。
  - **同授权范围切换模型** → 不改变证据摘要、不增加 `authGeneration`；`OfficialModelRouter.selectModel` 将 `modelRevision` 单调递增，旧 revision 请求被 `staleModelRevision` 拒绝，在途请求被取消并得到 `staleModelRevision/model_switched`，不会被当作成功交付。
  - 执行中撤销授权（G3a ledger `setAuthorization(grantEnabled:false)` / `retireActive(revoked)`）→ 在途轮次即使后端随后返回完成事件，也被路由器改写为 `AgentModelFailed(revoked)`；后续同代请求被拒绝；重新授权需新的 `authGeneration`。
  - 旧档案兼容：G3c 之前的证据 JSON（无 `modelAuthorizationDigest`）按旧版摘要校验加载，不报错；重载对账时旧活动绑定以 `evidenceChanged` 退役，再同步得到新代次（测试覆盖持久化归档升级）。
- 官方运行时注入点：`features/official_agent/official_model_driver.dart` 的 `OfficialModelDriver`（`bindingFor` / `complete` / `cancel`）及实现 `OfficialModelRouter`（`official_model_router.dart`）：
  - 构造依赖：`LocalAgentMaterialStore`、`OfficialModelCredentialResolver`、`OfficialLocalModelBackend`、`OfficialModelOnlinePort`（默认 `OfficialModelOnlineAdapter` 包装真实 BYOK 适配器）、`runtimeGeneration`。
  - 每次 `complete` 携带 `owner/ai/authGeneration/modelRevision/runtimeGeneration/requestId`；调用前校验、每个事件与终态提交前复验；`setRuntimeGeneration` 变化取消在途轮次并返回 `staleRuntimeGeneration`；`cancel(requestId)` 终止并返回 `AgentModelCancelled`。
  - **显式降级，不静默回退**：本机不可用 → `unsupported/local_model_unavailable`；本机模型不支持工具而请求带 tools → `unsupported/tool_calls_unsupported`；BYOK 凭据不可用 → `unavailable/credential_unavailable`；输出预算超过路由能力 → `budgetExceeded/max_output_tokens_exceeded`；`length`/`content_filter` 由路由器转为显式 `AgentModelFailed`（`truncated`/`rejected` + `finishReason`），不作为 `Completed` 交付。选择本机绝不联网；选择 BYOK 绝不用本机；不自动重试、不切换 provider。
  - 运行时绑定：`bindingFor` 返回 `pendingSelection` / `ready` / `denied` / `unsupported` 及机器可读原因（`no_authorization`、`no_model_selected`、`model_not_authorized`、`binding_inactive`、`revoked`、`model_unsupported`）。

## 3. BYOK 直连（PR1）

- `lib/net/agent_model_online.dart`：`AgentModelOnlineAdapter`（单轮请求，不形成第二个工具循环）：
  - 单次 HTTPS POST（`stream` 由请求决定）；`Authorization: Bearer <key>`、`accept: application/json, text/event-stream`、`accept-encoding: identity`；`followRedirects=false`、无环境代理、无重试、无 fallback、无宿主/网关；`HttpClient.enableTimelineLogging` 开启时 fail-closed。
  - 真实 SSE 增量读取（任意字节边界、多字节 UTF-8 跨块、CRLF、多行 `data:`、注释/`event:`/`id:`/`retry:` 忽略、末尾无空行事件、1 MiB 上限）；非 SSE JSON 回退走同一核心校验；单次 deadline 覆盖连接/响应头/正文；订阅取消或 `close()` 真正中止请求并重建传输；所有失败只暴露脱敏类别与短代码。
  - 流式事件恒以且仅以一个终态事件结束：`AgentModelCompleted` / `AgentModelFailed` / `AgentModelCancelled`；异常不携带 endpoint/key/正文/prompt/参数。
- `AndroidPrivateModelApi` 重构：原有 `reply` / `replyStream` / `replyAgent` / `replyAgentStream` / `parseEndpoint` / `AgentToolSpec` 调用方兼容；新增单轮 `streamAgentTurn` / `completeAgentTurn` 供官方路由复用；`replyAgent*` 的工具循环保留有限步数、超时、schema 校验、失败回退普通聊天、流式最终答案缓冲等既有语义；`parseEndpoint` 委托给 `parseAgentModelEndpoint`。
  - 有意语义变化：Agent/turn 路径的 `finish_reason` 收敛为严格语义（任何非空即终止的旧行为被替换）；`length`/`content_filter` 不执行工具；`[DONE]` 单独不构成终止。普通私聊文本流（`replyStream`）保持既有行为。Agent 回填的 assistant `content` 统一为字符串（仅工具调用时为 `""`，原为 `null`），已更新对应断言。
- 真实验证（本机 loopback `HttpServer` + `HttpOverrides` 连接工厂，非 mock 传输）：
  - `test/agent_model_online_test.dart`（24 项）、`test/official_model_byok_http_test.dart`（4 项：真实 HTTP/SSE 流式文本+工具分片→结果回填→第二轮最终答案；非 200；超时中止；取消与执行中撤权中止在途流）。
  - 请求去向：仅命中测试 provider 端点；零鲸言服务器请求；无代理、无重定向、无重试。

## 4. 本机 llama 与工具闭环（PR2）

- 落点文件：`features/official_agent/official_local_model_template.dart`（Qwen 模板/解析/流式过滤/调用 ID 账本）、`official_local_model_budget.dart`（预算与终止）、`official_local_model_backend.dart`（`LocalEngineOfficialModelBackend`、可注入 runtime 接缝与 `localOfficialModelRoute`）。`jingyu_llama_android` 原生流式 ABI/FFI 与 `LlamaLocalModelEngine.streamChat` 已合入本分支（原生 ABI 证据见 `native-build.json`）；`official_model_router.dart`/binding/driver/ports/online 未改动。
- **Qwen2.5-0.5B-Instruct Hermes 模板**：以官方 `tokenizer_config.json` 的 `chat_template` 为准，SHA-256 = `cd8e9439f0570856fd70470bf8889ebd8b5d1107207f67a5efb46e342330527f`（见 `qwen25OfficialChatTemplateSha256` 与 `model-metrics.json`，原文不复制进证据）。无工具时不输出 `# Tools`；无系统消息时使用官方默认系统提示；工具有 `# Tools` 段（官方英文指令原文 + 每个工具一个 `{name, description, parameters}` JSON）；assistant 工具调用渲染为 `<tool_call>\n{"name": "…", "arguments": {…}}\n</tool_call>`；连续 tool 结果按调用顺序合并进一个 `<|im_start|>user` 的 `<tool_response>` 块，按 `tool_call_id` 配对；JSON 文本遵循 transformers `tojson` 语义（`ensure_ascii=False`、保留插入顺序、Python 默认 `, `/`: ` 分隔符、非 ASCII 原样）。`renderEngineMessages` 交给既有 `formatLocalChatMl`/`streamChat`，`renderPrompt == formatLocalChatMl(renderEngineMessages)`，所以金样就是发给 llama.cpp 的实际字节。
  - 有意偏离原始 Jinja（安全）：不可信文本（人格/用户/工具结果/assistant 文本/工具 schema 与参数 JSON）中 `<|`→`< |`，`<tool_call>` 等六个标签变为 `< tag>`，花括号与 JSON 保持字面；原始 Jinja 不做转义。正常内容与官方模板逐字节一致，恶意样例证明不能越权生成新角色或伪造工具标记。
  - 调用 ID：模型输出没有 ID，由适配层生成 `call_qwen_<8hex>_t<turn>_<index>`（`<8hex>`=SHA-256(taskId) 前 8 位，冲突时扩展）；`(taskId, turnIndex, callIndex)→id` 由 `OfficialLocalToolCallLedger` 保存（持久化接口 + 内存实现，重载后 ID 不变），轮次索引 = 已有 assistant 消息数，重试同一轮复用同一 ID、跨轮不重复；`lookupById` 支持乱序完成的工具结果按 ID 配对。
- **预算与终止**：`OfficialLocalModelBudget` 计入人格/系统、历史、工具 schema、工具结果与输出预留（`maxOutputTokens ≤ 512`，路由能力上限 512；上下文 2048）。token 估算用可注入 `LocalTokenCounter`（默认 `ceil(UTF-8字节/4)`；精确 tokenizer 计数属真机集成，原生层对真实超窗也会拒绝）。裁剪顺序：先丢与最新工具调用无关的工具声明，再丢最老历史单元，始终保留人格 + 最新完整调用/结果对 + 输出预留；仍超窗 → `budgetExceeded/context_budget_exceeded`（不打开引擎）。输出未出现停止标记且估算 token 达到请求上限 → `length`（不返回工具调用）；未闭合 `<tool_call>` → `truncated/unclosed_tool_call`；非法 JSON/非对象参数/schema 不符 → `toolArgumentsInvalid`；未注册工具 → `toolUnregistered`；坏调用信封/游离 `</tool_call>` → `invalidResponse`；空输出 → `invalidResponse/empty_output`。路由器把 `length` 转成显式 `truncated` + `finishReason: length`，不当成完成交付。
- **流式与后端**：`LlamaLocalModelEngine.streamChat` 增量输出经 `Qwen25HermesOutputFilter` 扫描：只把 `<tool_call>` 块之外的安全可见文本作为 `AgentModelTextDelta` 发出（标签可跨任意块边界、中文逐 rune 跨块、停止标记截断尾部），工具块缓存并结构化解析，终态恰好一个 `AgentModelCompleted`（`stop`/`tool_calls`/`length`）/`AgentModelFailed`/`AgentModelCancelled`。后端只在 local 路由 + `qwen25-hermes` 模板 + 目录模型一致 + runtime selected/installed/supported 时可用；单实例一次一个生成（并发 → `unavailable/local_model_busy`）；`cancel()` 取消原生流并终止为 `AgentModelCancelled`，取消后可开新一轮；`close()` 释放并拒绝后续请求。错误映射：`notLoaded`/`unavailable`→`unsupported/local_model_unavailable`；`busy`/`disposed`→`unavailable`；`invalidInput`→`invalidInput`（预算越界 → `budgetExceeded`）；`timeout`→`timeout`；`cancelled`→`AgentModelCancelled`；`invalidResponse`→`invalidResponse`；`invalidModel`→`unsupported`；模型/模板不支持 → `unsupported`；非零温度 → `unsupported/temperature_unsupported`（0.5B 本地只支持贪心解码）。无重试、无静默回退、不联网、不记录 prompt/模型文本。
- **可注入接缝**：`LocalOfficialModelRuntime`（spec/supported/installed/selected + `ensureReady`/`streamChat`/`cancel`/`close`）是 controller/engine 抽象；生产适配 `AndroidLocalOfficialModelRuntime` + `LlamaOfficialChatEngine` 包公开 controller 状态与共享 `LlamaLocalModelEngine`。`AndroidLocalModelController` 的引擎是私有的，把共享引擎交给该适配器属于 G4a/G6 接线；`localOfficialModelRoute()` 生成能力匹配（2048/512、`qwen25-hermes`）的本地路由。
- **公开验收（真实实现 + 确定性 fixture 模型输出）**：`test/official_local_tool_loop_test.dart`（11 项）用真实临时目录 + `LlamaLocalModelEngine`（假体 `LocalLlamaAdapter` 脚本化 Qwen 输出，明确标注为 fixture）+ 真实 `OfficialModelRouter`：
  - 真实只读工具 `read_file`：受限根目录、拒绝绝对路径/`..`/分隔符/驱动器与流冒号/未知文件/非文件/符号链接与 junction 逃逸，字节上限（默认 4096、上限 8192），真实 `File.readAsString`；断言传回的就是临时文件真实内容且进入下一轮 `<tool_response>`。本机 Windows 无创建文件符号链接的特权：目录 junction 逃逸已实测为 `path_escape`；文件符号链接子断言在宿主允许创建时执行（同一解析路径包含校验；真机/有权限宿主可补测）。
  - 测试专用 `create_document`/`modify_document`：回执显式 `executionKind: synthetic`、`artifactId: fixture-doc-01` v1→v2，第二轮必须带同一 `artifactId` + `baseVersion: 1`，错误 ID/版本返回错误回执；文档 IR 用 `packages/jingyu_documents` 的 `validateDocumentIr` 真校验（仅测试内相对导入纯 Dart 包源，未改 pubspec、未建文档引擎，存储只在 fixture map）。
  - 飞行模式：整轮跑在 `HttpOverrides` 禁止联网区（`createHttpClient` 抛错）+ 计数 online port/凭据 resolver 全零；读文件 → 创建文档 → 按产物 ID/版本二次修改 → 中文最终答案，断言调用 ID 精确值/唯一/持久化、乱序完成按 ID 配对且回填保持调用顺序、artifactId/baseVersion/version 2、最终文本、零 HTTP 创建/零 online/零 resolver。
  - 失败降级：本机不可用、未闭合/畸形工具调用、未注册工具、schema 不符、超预算、输出超限（`truncated/length`）、取消后新轮成功；工具调用失败时 ID 账本不分配 ID、工具不执行。
- **金样**：`test/fixtures/agent_model/qwen25/`（13 个提示金样 + 27 个解析样例，含乱序回填、恶意角色边界、中文逐 rune 跨块、停止标记、未闭合/非法调用、length 截断等 40 个）；`official_local_template_test.dart` 51 项（40 个样例 + 结构/中性化/账本/分块边界测试）；`official_local_budget_test.dart` 8 项（裁剪顺序、保留策略、超窗、输出上限、注入计数器、引擎消息数上限）；`official_local_backend_test.dart` 17 项（可用性/能力、流式/中文跨块、错误映射、预算前置、取消/关闭/并发、任务 ID 与用量估算）。PR2 新增本机测试合计 **87/87 通过**。
- **证据**：`model-metrics.json`（模型版本/SHA-256/量化/上下文/模板摘要 + harness 实测与待验 null）、`protocol-matrix.json`（core 58/58 + Qwen 40/40 = 98/98）、`native-build.json`（ARM64 NDK 构建/导出符号，见 §5）、`acceptance-matrix.md`。
- **限制（不冒认）**：真实 ARM64 GGUF 推理与真机性能、真实 Qwen 0.5B 工具调用成功率与多步 Agent 能力、真实文档生成/打开/按产物 ID 二次修改（G6）、私有 DSH provider 接线与共享引擎暴露、持久化账本落盘，均未在本机 Windows 验证；模型输出在此为确定性 fixture，真实模型表现另行验收。

## 5. 指标与真机待验

- `model-metrics.json`：记录环境（Windows 11 26200 x64、`windows_x64` ABI、Dart 3.14.0 / Flutter 3.50.0）、目录模型版本/修订（`9217f5db79a29953eb74d5343926648285ec7e67`）、量化 Q4_K_M、SHA-256、大小与 license、上下文 2048、输出上限 512、模板 `qwen25-hermes` 与官方模板 SHA-256，以及渲染/中性化/调用 ID 规范。
  - harness 实测（`source: fixture_harness`，脚本化本地流，非真实推理）：首个可见文本增量中位 **0.5125 ms**（min 0.406 / max 1.503，40 次样本，预热 5 次），整轮假流式完成中位 **1.281 ms**（min 1.068 / max 2.533）。
  - 闭环 **1/1**（真实读文件→合成 v1→v2→最终文本，真实文件内容进入回填，零 HTTP 创建/零 online/零 resolver），工具失败降级 **5/5**、本机不可用变体 **3/3**、预算与终止、取消后新轮、乱序配对均通过；`failureCodesCovered` 列出 26 个显式失败码；`AgentModelUsage` 的 token 数为默认估算器（UTF-8 字节/4）的近似值，不是 Qwen tokenizer 计数。
  - 协议样例：core 58/58 + Qwen 40/40 = 98/98（见 `protocol-matrix.json`）；PR2 新增本机测试 87/87。
  - 设备项 `coldLoadMs`、`firstNativeTokenMs`、`firstVisibleTextMsOnDevice`、`peakPssBytes`、`tokensPerSecond`、`realToolSuccessRate` 全部 `null` 并注明待验原因（无 ARM64 设备、Windows 无法加载原生库、无真实 GGUF 推理），未编造设备数字。
- `native-build.json`：ARM64 NDK 编译/链接、产物摘要与导出符号（`jy_generate_begin/next/end` 等 9 个）；只证明可构建，不冒认真机运行。client engine/controller 31/31、`jingyu_llama_android` 包测试 33/33 已在 PR2 前半部分验证。
- 真机/私有集成待验：真实 GGUF 推理与设备指标、真实 Qwen 工具调用正确率、真实只读文件与飞行模式端到端、G6 真实文档生成/按产物 ID 二次修改（D1/D2 接入后替换合成回执）、私有 DSH `openai-completions` 受信 provider 接线、共享引擎接入 `AndroidLocalOfficialModelRuntime` 与账本持久化落盘、真实 BYOK 凭据库解析、真机首字/内存/成功率。

## 6. 验收矩阵

见 `acceptance-matrix.md`。

## 7. 复验命令

```powershell
# core 协议 + 样例
cd packages/jingyu_core
dart analyze --fatal-infos
dart test

# client 协议矩阵证据（core + Qwen 本机模板，98/98）
cd apps/client_flutter
dart run tool/g3c_evidence.dart

# PR2 本机模板/预算/后端/飞行模式工具闭环（87 项）
flutter test --no-pub test/official_local_template_test.dart test/official_local_budget_test.dart `
  test/official_local_backend_test.dart test/official_local_tool_loop_test.dart

# 合成文档 IR 校验包（PR2 仅在测试内导入，未改动该包）
cd packages/jingyu_documents
dart analyze --fatal-infos
dart test

# 本机引擎/控制器与 PR1 回归
cd apps/client_flutter
flutter test --no-pub test/android_local_model_engine_test.dart `
  test/android_local_model_controller_test.dart test/official_model_router_test.dart `
  test/official_model_scope_test.dart test/official_model_byok_http_test.dart

# 聚焦测试
flutter test --no-pub test/agent_model_online_test.dart test/android_private_model_agent_test.dart `
  test/android_private_model_stream_test.dart test/android_private_model_local_test.dart `
  test/official_model_router_test.dart test/official_model_scope_test.dart `
  test/official_model_byok_http_test.dart test/official_local_material_test.dart `
  test/official_local_provider_test.dart test/official_agent_material_sync_test.dart `
  test/official_agent_binding_channel_test.dart
```
