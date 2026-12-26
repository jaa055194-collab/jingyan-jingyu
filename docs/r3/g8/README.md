# R3/G8 S4：宿主 Agent 执行层退役

- **基线**：开工时 `main@0ece5c12de4535aee9976d45a303a44be2157e9c`（#503/#504 人格 PR-3A/3B、#505 V1 合入后）。G8 期间 main 又合入人格/有机体 PR-3C/4A（`a3ed42c6`）与 PR-4B（`031a11bb46a66550ac2e32fc3c6afede2ea24aaa`）；本分支两次 merge `origin/main`，正式性能基线按 `031a11bb` 重测，`0ece5c12`/`a3ed42c6` 样本保留。
- **开工批准**：GPT大人 2026-12-26 04:40 批准按 12-24 S4 裁决单 PR 开工；要求同步最新 main、记录实际 SHA 与退役前性能基线；D2 共享文件服务先解耦；G7 执行权租约/交接保留并独立验证；旧队列冻结归档、旧审批失效、迟到结果仅幂等对账；历史表/用量/回执/owner_files 保留只读；用量兼容 `layer='agent'`；补测升级、重复启动、旧客户端、迟到回执与旧备份恢复；普通聊天历史消息零重复回复、新消息正常；S4 后重跑 V1 关键回归与性能对照；真机/双机/真实模型/私有 DSH/厂商通道缺环境项标「未验证」；CI 全绿、阻断验收通过、前后对照证据齐备后由 dsh 普通 merge commit 合入。
- **范围**：本 PR 只退役宿主 Agent 执行面与对应客户端控制面；普通聊天、人格、记忆、情绪、主动关心、生活心跳、普通定时消息、群聊/同步/附件/在线 3D、已批准的本机工具写回与 D2 文档投递全部保留。

## 1. 删除的旧执行面

宿主：

- `agent_broker.dart`、`agent_core_supervisor.dart`、`agent_plan.dart`、`agent_workspace.dart`、`agent_shell_guard.dart`、`agent_skill_registry.dart`、`agent_web_tools.dart`、`agent_model_proxy.dart`、`agent_model_access.dart`、`agent_app_tools.dart`、`agent_mcp_tools.dart`、`agent_mcp_transport.dart`、`agent_mcp_allowlist.dart`；
- `agent_scheduler.dart`（30 s 专属扫描）、`agent_schedules.dart`、`agent_schedule_routes.dart`、`agent_scheduled_delivery.dart`；
- `agent_event_bus.dart`（含 15 s Agent SSE 心跳）、`agent_policy_store.dart`、`agent_policy_routes.dart`、`agent_approval_tier.dart`、`agent_module.dart`；
- `composition/agent_read_tools.dart`、`composition/agent_write_tools.dart`、`composition/agent_scheduled_delivery_sqlite.dart`、旧启动恢复 `broker.recover()`、旧执行路由与专属 MCP 配置；
- `SCHEDULED_RUNS_NOTES.md` 归档至 `docs/r3/g8/legacy/agent-scheduled-runs-notes.md`。

客户端：

- `agent_chat_run_controller.dart`（5 s 轮询）、`agent_run_controller.dart`（SSE/重连）、`agent_run_timeline.dart`、`agent_approval_card.dart`、`agent_policy.dart`、`agent_policy_controller.dart`；
- Agent policy 写面、运行取消/引导/审批、schedule enable/写路由；
- 保留 `runtime.dart` 普通消息 15 s 重连与本机插件/DSH Agent 能力开关（它们不是宿主 Agent 总开关）。

## 2. 保留与新增

| 面 | 模块 | 行为 |
|---|---|---|
| owner_files / D2 | `src/owner_files/*` + `OwnerFilesModule` | 正常业务读写、附件端口与配额；D2 文档投递不变 |
| 旧 Agent 历史 | `src/agent_history/*` + `AgentHistoryModule` | 只读 `GET /api/v1/agent-runs[?limit&aiId]`、`GET /api/v1/agent-runs/{runId}`、`GET /api/v1/agent-usage`、`GET /api/v1/agent-schedules`；owner/AI 归属校验；旧控制/审批/策略/SSE/写 schedule 全部 `410 host_agent_retired` |
| G7 执行权 | `src/agent_execution/*`（module + lease/routes/migrations） | `/api/v1/agent-execution/lease|operations` 独立保留；迟到回执 evidence-only |
| 迁移 | `src/agent_history/agent_history_migrations.dart` | 1300–1307、1314、1319 等历史表/索引迁移保留；零新迁移、不删表、不回滚 |
| 文档准入 | `HostDocumentAdmission` 中性 `DocumentAuthorization` 回调 + owner_files 配额 | 不再依赖 AgentPolicyStore；D2 共享文件服务已解耦 |
| 用量 | `usage_summary`/`usage_trend` 跳过 `layer='agent'`；`admin_usage_reader` 保留 agent 分类 | 普通 B0–B4 读不被 Agent 行破坏；Agent 历史用量独立授权读 |
| 普通聊天防重 | `owner_ai_direct_reply_observer` 去 Broker | `agent_runs.source_message_id` / `agent_writeback_receipts.message_id` / body `source=agent`+`writebackKey` 的消息直接跳过；历史零重复回复，新消息正常 |
| 客户端 | `AgentRetirementBanner` | 历史/详情/定时/切换中心显示「宿主 Agent 已退役，由本机 DSH 执行；历史仅只读」；历史只读、无审批/取消/引导/写 schedule |

## 3. 阻断验收

- **重复启动 + 旧备份恢复**：预置 running/queued/awaiting_approval 与 pending approval，boot 两次并恢复副本后行数/摘要不变、无新 running、无新消息/用量、无重复计费；迟到回执 evidence-only。
- **旧客户端请求**：policy GET/PUT、schedule 写、run cancel/approval/events 全部 410；pending approval 保留但不可再执行（无控制面可解析它，且消息/用量行数不变）；G7 lease/operations 仍 200。
- **owner_files / D2**：普通业务写入、读取、配额与文档投递正常。
- **用量兼容**：混合账本（agent + B0–B4 + 未知用量 + 未决预留）普通读不失败，admin 保留 agent 分类，跨账号隔离。
- **V1 关键回归**：双端会话、调度中断、执行权交接、离线恢复、人格与历史、迁移与恢复、D2 文件服务与 P2-13 语音格式回归按 G8 后代码重跑；删除的旧 Agent 套件不再作为通过依据。
- **发布阻断**：任何跨用户错误可见、旧执行链路复活、重复执行或计费、历史数据丢失、G7 交接失效均阻断。

## 4. 性能与资源对照

- 探针：`apps/host/tool/g8_resource_probe.dart`（合成 200 条消息；35 s idle 覆盖旧 30 s Agent 调度窗口；200 次生产 `SqliteMessageStore.since`（每次 50 行）+ 20 次 append；G7 租约 50 次读 + 10 次完整 handover 单独统计）。
- 原始数据：`baseline/resource-baseline-4.json` 与 `after/resource-after-4.json`（合并后 `031a11bb` 基线连续同负载样本），以及 `baseline/resource-baseline.json`/`after/resource-after.json`、`baseline/resource-baseline-2.json`/`after/resource-after-2.json`（`0ece5c12`）、`baseline/resource-baseline-3.json`/`after/resource-after-3.json`（`a3ed42c6`）样本。
- 指标：CPU 秒、RSS、SQLite/WAL 字节、Agent 表行数、module 列表、聊天读 P50/P95/P99、G7 租约流量。正式样本（baseline4→after4）：idle CPU 1.047→0.813 s、idle RSS 约 1.04 GB→0.59 GB（四组样本一致）、chat CPU 1.094→1.438 s、chat P95 9.121→12.059 ms；其余样本延迟方向随机。**本 PR 只声明 RSS 基线明显更低这一重复观察，不声明聊天延迟或 CPU 改善**；性能结论须在安静机器按同口径重复。确定性结论是旧 Agent module/周期执行面已移除、Agent 表行数与 SQLite/WAL 增长相同、G7 流量单独统计且相同。
- 旧客户端 5 s 轮询：baseline `g8_client_poll_probe_test.dart` 16 s 实测 4 次 list 请求；after 控制器删除、静态扫描无 5 s 轮询/Agent SSE（`retired-scan-after.log`），旧 Agent 周期请求归零；G7 租约流量单独统计。
- 限制：探针 chat P95 是生产 `SqliteMessageStore.since`，非 HTTP 往返；`agentPeriodicHttpRequests=0` 为探针构造，不代表旧客户端真实流量，客户端轮询由 baseline poll 探针单独实测。真实设备/真实模型/私有 DSH 未验证。

## 5. 证据

`apps/client_flutter/evidence/r3/batch3/G8/`：

- `before/history-390x844-light.png`（基线 `main@0ece5c12` 真实 Flutter 渲染）与 `after/history-390x844-light.png`（同一 390×844 light、同一合成运行数据、退役分支，差异为退役横幅）；
- `baseline/`、`after/` 资源/库存/日志；
- `retired-scan-after.log`、宿主/客户端测试日志；
- `agent-retirement-captures.md`（历史捕获源码删除说明）。

## 6. 未验证

真机、双机、真实模型、私有 DSH 集成包、厂商 ASR/推送、真实外部 `age`/第二盘/远端、生产部署切换与真实监控基线均未验证；不以桌面/合成证据放行生产切换。未验证项写明原因、所需环境与补验步骤，V2 继续追溯。

## 7. 回滚

零迁移：不删表、不回滚已生效迁移；回滚代码即可恢复旧装配，但旧队列/审批在退役期间保持冻结，回滚后须重新按切换门槛验收，不得静默重领旧任务。
