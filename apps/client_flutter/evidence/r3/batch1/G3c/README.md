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
- 驱动脚本：`apps/client_flutter/tool/g3c_evidence.dart` 读取 manifest 并把每个样例实际送入真实协议编解码器，生成 `protocol-matrix.json`（当前 58/58 一致）。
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

> 由 PR2（stacked）补齐：Qwen 模板与调用 ID 账本、原生流式 ABI `jy_generate_begin/next/end` + FFI + `JingyuLlama.generateStream` + `LlamaLocalModelEngine.streamChat`、本机只读工具 + 合成回执闭环、飞行模式零外呼、预算/终止、G6 待验矩阵。完成后本节更新实测数字与证据链接。

## 5. 指标与真机待验

- `model-metrics.json`（PR2 生成）：设备/ABI、模型版本与 SHA-256、量化、上下文、模板摘要、冷加载时间、首个原生 token、首个可见文本、峰值 PSS、生成速度、调用成功次数/总次数与失败原因。本机 Windows 无法加载 ARM64 `.so` 或运行真实 GGUF 推理；设备项写 `null` 并注明待验原因，Dart/协议层 harness 指标单独标注来源。
- `native-build.json`（PR2 生成）：ARM64 NDK 编译/链接、产物摘要与导出符号；只证明可构建，不冒认真机运行。
- 真机/私有集成待验：真实 GGUF 推理、真实 Qwen 工具调用正确率、真实只读文件与飞行模式端到端、G6 真实文档生成/按产物 ID 二次修改、私有 DSH `openai-completions` 受信 provider 接线、真实 BYOK 凭据库解析、真机首字/内存/成功率。

## 6. 验收矩阵

见 `acceptance-matrix.md`。

## 7. 复验命令

```powershell
# core 协议 + 样例
cd packages/jingyu_core
dart analyze --fatal-infos
dart test

# client 协议矩阵证据
cd apps/client_flutter
dart run tool/g3c_evidence.dart

# 聚焦测试
flutter test --no-pub test/agent_model_online_test.dart test/android_private_model_agent_test.dart `
  test/android_private_model_stream_test.dart test/android_private_model_local_test.dart `
  test/official_model_router_test.dart test/official_model_scope_test.dart `
  test/official_model_byok_http_test.dart test/official_local_material_test.dart `
  test/official_local_provider_test.dart test/official_agent_material_sync_test.dart `
  test/official_agent_binding_channel_test.dart
```
