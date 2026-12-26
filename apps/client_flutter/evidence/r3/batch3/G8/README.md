# R3/G8 S4 退役证据索引（宿主 Agent 执行层）

- **基线**：`main@0ece5c12de4535aee9976d45a303a44be2157e9c`；**After**：本 PR 分支（最终 head 见 PR 描述）。
- **口径**：GPT大人 2026-12-26 04:40 批准；真机/双机/真实模型/私有 DSH/厂商通道未验证，桌面/合成证据不用于生产切换放行。

## 1. UI Before/After（同一场景、视口、主题、数据）

| 场景 | Before（`main@0ece5c12`） | After（本 PR） | 说明 |
|---|---|---|---|
| Agent 运行历史 390×844 light | `before/history-390x844-light.png` | `after/history-390x844-light.png` | 同一 `AgentRunHistoryScreen`、同一合成两条历史运行；After 新增退役横幅「宿主 Agent 已退役，由本机 DSH 执行；历史仅只读」，无审批/取消/引导/写 schedule 控件 |

- 捕获：真实 Flutter widget 渲染（`RepaintBoundary.toImage`），不是 mockup；After 捕获脚本 `history_capture_test.dart`，Before 脚本因引用已删除 API 以文本归档于 `docs/r3/g8/legacy/history_capture_baseline.dart.txt`（在基线工作树原样运行）。
- 视口 390×844、devicePixelRatio 1、light、同一 CJK/图标字体、同一 2 条历史运行数据。

## 2. 资源/库存对照（同机、同构建配置、同数据量、同负载、同观察时长）

探针：`apps/host/tool/g8_resource_probe.dart`；库存探针：`apps/host/tool/g8_inventory_probe.dart`。

| 阶段 | 固定口径 |
|---|---|
| seed | 默认宿主 + 200 条合成消息（生产 `SqliteMessageStore`） |
| idle | 35 s（覆盖旧 30 s Agent 调度窗口） |
| chat | 200 次 `SqliteMessageStore.since`（每次 50 行）+ 20 次 append |
| G7 | 50 次租约读 + 10 次完整 claim→freeze→reconcile→switch→release，单独统计 |

- Baseline：`baseline/resource-baseline.json`（首轮）、`baseline/resource-baseline-2.json`（与 After 连续复跑）；After：`after/resource-after.json`（首轮）、`after/resource-after-2.json`（与 Baseline 连续复跑）；库存：`baseline/inventory-baseline.json`、`after/inventory-verify.json`；客户端轮询：`baseline/client-poll-baseline.log`。
- **连续复跑（baseline2 → after2，同一时刻、同一机器负载）**：

| 指标 | Baseline2 | After2 | 读法 |
|---|---:|---:|---|
| idle CPU 秒（35 s） | 2.031 | 1.672 | After 较低（−17.7%），单次样本 |
| idle RSS（before → after） | 1,020,919,808 → 1,023,668,224 | 591,650,816 → 593,756,160 | After 进程基线显著更低；绝对值受装配差异影响 |
| chat CPU 秒（200 读 + 20 写） | 2.094 | 3.031 | 本次 After 较高，未声明改善 |
| chat `since` P95 | 14.380 ms | 32.681 ms | 本次 After 较高，未声明改善 |
| SQLite/WAL 增长 | 73,728 B / 0 B | 73,728 B / 0 B | 相同 |
| Agent runs/schedules 行数 | 0 → 0 | 0 → 0 | 相同（探针不产生旧 Agent 任务） |
| G7 租约流量 | 50 读 + 10 handover（100 调用、10 lease 行、50 事件） | 同上 | 单独统计，相同 |
| module 列表 | 含 `agent` | 含 `agent_execution`/`agent_history`/`owner_files`，无 `agent` | 退役面确定 |

- 首轮（`resource-baseline.json` vs `resource-after.json`）不是连续同负载样本，原始值保留但不用于改善结论：baseline idle CPU 0.953 s、chat P95 6.132 ms；after idle CPU 3.250 s、chat P95 52.583 ms。两次样本的 chat 延迟方向相反，说明本机 Node/其他工单负载足以淹没差异；**本 PR 不声明聊天延迟改善，CPU/RSS/延迟需在安静机器按同口径重复后才可作发布性能结论**。
- 指标：CPU 秒、RSS、SQLite/WAL 字节、Agent 表行数、module 列表、聊天读 P50/P95/P99、G7 租约流量。
- **口径限制**：`agentPeriodicHttpRequests=0` 是探针构造值，不代表旧客户端真实流量；旧客户端 5 s 轮询由 baseline `g8_client_poll_probe_test.dart` 单独实测（16 s = 4 次 list 请求），After 控制器删除且 `retired-scan-after.log` 无 5 s 轮询/Agent SSE。chat P95 是生产 `SqliteMessageStore.since` 延迟，不是 HTTP 往返。

## 3. 旧数据冻结与不可再执行

- `baseline/inventory-baseline.json`：合成旧 Agent fixture（4 runs：running/queued/awaiting_approval/completed、1 pending approval、1 schedule、1 policy、1 model usage、2 agent ledger 行含 1 条未决预留、1 owner_file）及每表计数/摘要。
- `after/inventory-verify.json`：同一 fixture 经两次默认宿主启动后的计数/摘要与状态；旧队列不恢复、不领取，pending approval 保留但没有任何控制面可解析它。
- `agent_history_module_test.dart`：旧 policy/schedule/run cancel/approval/events 全部 `410 host_agent_retired`；pending approval 状态与 messages/usage 行数不变；G7 lease/operations 仍 200。
- `g8_writeback_fence_test.dart`：owner_direct_turns/document_delivery 共用的 `assertWritebackAllowedInTx` 在 active 放行、frozen/holder mismatch/revoked 拒绝，且拒绝路径不写 receipt。

## 4. 退役扫描与自动化

- `retired-scan-after.log`：客户端无 5 s Agent 轮询/Agent SSE/旧控制器；宿主无旧 Broker/Scheduler/EventBus 源码引用（保留的普通 30 s 定时消息、推送、3D 等不属于 Agent）。
- 宿主：G8 新增/适配套件（`agent_history_module_test`、`agent_retirement_test`、`document_admission_test`、`g8_writeback_fence_test`、V1 A-04/F-03 适配、G7 lease/routes、owner_files、usage、observer 防重、D2 HTTP/delivery）与 V1 关键回归实际执行日志见本目录 `*-test.log`。最终隔离串行宿主回归 `host-g8-targeted-final.log`：**283 passed / 0 skipped / 0 failed**；`host-analyze.log` **No issues found**。
- 客户端：`client-targeted.log` **75 passed / 0 skipped / 0 failed**；`client-analyze.log` **No issues found**。完整客户端套件此前的 3 个失败中，`vrm_http_race_test` 已在宿主迁移完成后复跑通过；`chat_pins_ui_test`（Windows `FilePersistence.rename` 锁）与 `recall_auth_evidence_test`（golden 像素差）在**基线工作树同样失败**（`baseline-client-previous-failures.log`），不是 G8 回归，保留为环境/既有缺口。
- 本地完整宿主套件首轮 `g8-host-full-suite.log`：**4182 passed / 23 skipped / 4 failed**；3 个为 owner_reply_preferences 的并发 30 s 超时（隔离通过），1 个为已删除的旧 Agent schedule 写测试（已从 `timezone_t3_test` 移除）。第二轮在机器并发负载下出现大量超时（`g8-host-full-suite-2.log`，无 G8 断言失败）；不把并发超时计为通过，CI 以本 PR checks 为准。

## 5. 未验证

真机、双机、真实模型、私有 DSH 集成包、厂商 ASR/推送、真实外部 `age`/第二盘/远端、生产部署切换与真实监控基线；未验证项写明原因、所需环境与补验步骤，V2 继续追溯。
