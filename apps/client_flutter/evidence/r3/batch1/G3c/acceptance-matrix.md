# R3/G3c 验收矩阵

- 口径来源：排单 G3c（本机模型与联网切换、tool_calls 和结果回填；飞行模式工具闭环，失败显式降级）、工单补充（本机 llama 适配 / BYOK 直连 / 协议样例先行 / 只读工具+合成回执 / 飞行模式先读文件再生成文档并按产物 ID 二次修改 / 首字、内存、模型版本、成功率 / 2 PRs）、GPT大人 2026-12-18 对齐回复。
- 状态口径：**公开已验证** = 本机实际运行自动化测试/脚本/编译通过；**集成待验** = 需要私有 DSH、真实 ARM64 设备、真实模型或 G6 联调，公开层不冒认。

| # | 验收项 | 公开层落点 | 公开验证证据 | 状态 | 集成/真机待验 |
|---|---|---|---|---|---|
| 1 | 协议样例先行（OpenAI 兼容请求/响应/流式/回填/异常） | `packages/jingyu_core/test/fixtures/agent_model/`（58 样例）；`tool/g3c_evidence.dart` | `protocol-matrix.json` 58/58 一致；core `agent_model_protocol_test.dart` 93 项 + `agent_model_test.dart` 51 项 | 公开已验证 | 真实 provider 兼容性差异（仅 OpenAI 兼容基线） |
| 2 | 统一模型协议与事件（Request/Event/ToolCall/ToolResult/Route） | `packages/jingyu_core/lib/agent_model.dart` | core `dart test` 301/301；`dart analyze --fatal-infos` 无问题 | 公开已验证 | — |
| 3 | 单轮 BYOK 直连（不形成第二个工具循环；复用私有聊天解析） | `net/agent_model_online.dart`；`net/android_private_model_api.dart` 重构（`streamAgentTurn`/`completeAgentTurn`） | `agent_model_online_test.dart` 24 项；`official_model_byok_http_test.dart` 4 项（真实 loopback HTTP/SSE：文本+工具分片→回填→第二轮、非 200、超时、取消/撤权）；既有 agent/stream/local/adapters 回归 | 公开已验证 | 真实 BYOK 凭据库解析（Keystore/vault 注入）、真实供应商 |
| 4 | 联网模型路由与显式降级（本机↔联网不静默回退） | `official_model_binding.dart`、`official_model_router.dart`、`official_model_driver.dart`、`official_model_ports.dart`、`official_model_online_port.dart` | `official_model_router_test.dart` 22 项：未选择/未授权/配对越权拒绝；本机缺失→`local_model_unavailable`；无工具能力→`tool_calls_unsupported`；BYOK 凭据缺失→`credential_unavailable`；超预算/模型不匹配拒绝；本机不触网、BYOK 不用本机 | 公开已验证 | 私有 DSH 经 `OfficialModelDriver` 注入接线 |
| 5 | G3a 授权摘要与切换（授权变化→`authGeneration`；同范围切模型→`modelRevision`；旧请求不能提交） | `official_local_material.dart`（`LocalModelScope.selected`、`LocalBindingEvidence.modelAuthorizationDigest`、`upsertProfile` 退役规则）；`official_model_router.dart`（`authorizeModels`/`selectModel`） | `official_model_scope_test.dart` 5 项（含旧档案无字段加载→退役→重绑；wire 不含 selected/凭据）；`official_model_router_test.dart` 切换/旧代拒绝/在途取消项；G3a material/provider/sync/channel 回归通过 | 公开已验证 | 私有 DSH 运行层按新 `authGeneration`/`modelRevision` 重发 |
| 6 | 执行中撤销立即阻断后续请求与提交 | `official_model_router.dart` `_gate` + `_terminate`；G3a ledger `setAuthorization`/`retireActive` | `official_model_router_test.dart`「revocation during execution…」；`official_model_byok_http_test.dart`「cancel and revocation abort an in-flight HTTP stream」：撤权后迟到 HTTP 完成被改写为 `revoked`，不产生 Completed | 公开已验证 | 真实运行层清理/停止时延 |
| 7 | 终止语义（stop/tool_calls/length/拒绝/异常/取消；截断参数不执行） | `agent_model_protocol.dart`（`AgentModelSseDecoder`/`decodeAgentModelTurn`）；`official_model_router.dart` `_incompleteFailure` | core fixture：`length`/`content_filter`/截断参数/未知 finish/缺 finish 样例；router「length and content_filter outcomes are explicit failures」；online 测试 | 公开已验证 | 真实 provider 非标准 finish 行为 |
| 8 | 本机 llama 原生流式 ABI/FFI（begin/next/end，保留 `jy_generate`） | `packages/jingyu_llama_android/**`；`android_local_model_engine.dart` `streamChat` | `native-build.json`：ARM64 NDK 构建/链接成功、9 个导出符号；包测试 33/33；client engine+controller 31/31 | 公开已验证（编译+假体测试） | 真机 ARM64 加载/流式/取消/worker isolate 实跑 |
| 9 | 本机 Qwen 模板、工具 schema、参数校验、调用 ID 生成与持久化、流式回填、取消/终止 | PR2 文件（待合入后更新） | PR2 模板金样与测试（待更新） | PR2 交付 | 真实 Qwen 0.5B 工具调用正确率 |
| 10 | 本机只读工具 + 合成回执闭环（真实临时文件/受限目录/真实 Dart 读取） | PR2 文件（待合入后更新） | PR2 测试（待更新） | PR2 交付 | 真机真实模型输出 |
| 11 | 飞行模式先读文件→生成文档→按产物 ID 二次修改 | PR2 文件（合成回执 `executionKind: synthetic`、`fixture-doc-01` v1→v2；不另建文档引擎） | PR2 测试 + 零外部请求断言（待更新） | PR2 公开层交付 | **G6 联调**：真实文档生成/打开/按产物 ID 二次修改（D1/D2 接入后替换） |
| 12 | 记录首字/内存/模型版本/成功率 | PR2 `model-metrics.json`；`native-build.json` | 模型版本/SHA-256/量化/上下文/模板摘要来自固定目录；harness 指标标注来源；设备项 `null` + 待验原因（待 PR2 更新） | PR2 交付（设备项待验） | 真机首字、冷加载、峰值 PSS、生成速度、真实成功率 |
| 13 | 失败显式降级（本机缺失/模板不支持/内存不足/执行中断） | `official_model_router.dart` + PR2 本机后端 | 路由降级测试（PR1）；PR2 本机降级/取消/终止测试（待更新） | 公开已验证（路由）＋PR2 | 真实内存不足/中断恢复 |
| 14 | 回归：既有私聊/本机模型/BYOK 行为 | `android_private_model_ai`、`android_local_model_*`、`agent_model_online_test` | PR1 聚焦套件全通过（见 README 复验命令） | 公开已验证 | 真机私聊回归 |
| 15 | 两个 stacked PR、CI 全绿、无 auto-merge、dsh 合并 | PR1/PR2 | CI 结果记录在工单报告与 PR | 进行中 | — |
