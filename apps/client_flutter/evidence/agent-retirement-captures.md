# G8 退役后的历史 Agent 捕获说明

G8（S4）移除了宿主 Agent 执行层、实时运行时间线、审批卡、运行取消/引导、Agent 策略写面与客户端 5s 轮询/15s 心跳。下列历史证据目录中的**捕获测试源码**引用了已被删除的生产 API，已在 G8 一并删除；目录内既有截图、JSON 与 README 作为**历史证据保留**，不再可复跑：

- `agent-approval-preview/approval_preview_capture_test.dart`
- `agent-cost-panel/after_usage_panel_capture_test.dart`
- `agent-cost-panel/baseline_switch_center_capture_test.dart`
- `agent-p2-switches/switch_center_p2_capture_test.dart`
- `agent-p3-switches/switch_center_p3_capture_test.dart`
- `agent-queue/agent_queue_capture_test.dart`
- `agent-run-history/run_history_capture_test.dart`
- `agent-run-history/switch_center_capture_test.dart`
- `agent-skeleton/agent_timeline_capture_test.dart`
- `agent-skeleton/switch_center_capture_test.dart`

仍然保留的 `agent-skeleton/baseline_ui_capture_test.dart` 与 `evidence/agent/agent_ui_capture_test.dart` 只使用未被 G8 移除的本机插件/设置 API，可继续复跑。

G8 的当前 Before/After 证据另见 `apps/client_flutter/evidence/r3/batch3/G8/`：同一 `AgentRunHistoryScreen`、同一 390×844 light 视口与同一合成运行数据，Before 为退役前基线 `main@0ece5c12`，After 为退役分支；退役后页面只读并显示「宿主 Agent 已退役，由本机 DSH 执行；历史仅只读」。
