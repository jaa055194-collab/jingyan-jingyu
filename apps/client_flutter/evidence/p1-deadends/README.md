# P1 模型/预算配置死路修复 — Before/After 证据

任务：task-7（分支 `agent/p1-deadends/overnight-audit-b5ecff4115d2`，基线 `7864d53`）。
范围：复用既有 `onOpenModelAccess` 可选回调模式，为确认的 P1 文本死路补“去配置”动作；
默认 `null` 保持现状（纯增量、无宿主改动）。不碰通知 S1 文件，不做孤儿页/双入口结构清理。

## 截图（headless，静音，无音频）

- `before-proactive-budget.png`：可选回调为 `null`（基线行为）。预算死路仅文本
  「预算暂不可用；目前不能授权。」，无配置入口。
- `after-proactive-budget.png`：注入回调后，同一死路下出现「去配置预算/模型」动作。

同一 390×844 / DPR1 / 浅色主题、同一合成预算 outage 夹具（`budgetReady:false`，
`socialLevel:L3`，`chatRevision:1`）。CJK 字体 SimHei（`C:/Windows/Fonts/simhei.ttf`），
图标字体 Flutter SDK `material_fonts/materialicons-regular.otf`。

复跑命令（在 `apps/client_flutter` 下；`FLUTTER_ROOT` 换成实际 SDK 路径）：

```powershell
flutter test --no-pub test/p1_deadend_evidence_capture_test.dart `
  --dart-define=CAPTURE_MODE=before `
  --dart-define=CAPTURE_DIR=<abs>/apps/client_flutter/evidence/p1-deadends `
  --dart-define=CAPTURE_CJK_FONT=C:/Windows/Fonts/simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=FLUTTER_ROOT/bin/cache/artifacts/material_fonts/materialicons-regular.otf
# 再把 CAPTURE_MODE 换成 after 复跑一次
```

无 `--dart-define` 时该捕获测试自动 skip，普通 `flutter test` 保持绿。

## 行为证据（widget 测试，RED→GREEN）

`test/p1_deadend_model_access_test.dart`（11 项）覆盖：
- `OwnerModelProactiveCard` / `OwnerRuleGreetingCard`：预算 outage 且注入回调→出现配置按钮、点击触发回调；
  回调 `null`→仅文本；预算 ready→无按钮。
- `showImageGenerationWorkbench`：配置类错误（未绑定/模型不可用）且注入回调→出现「去配置生图模型」；
  提示词校验错误→无按钮；回调 `null`→仅文本。
- `ChatPane` /画图 内联死路：配置类错误通知→出现「去配置生图模型」，点击经 `openModelAccess`
  的诚实前置 SnackBar（合成 model 非 ClientRuntime）；成功通知→无按钮。

RED：首次运行因 `onOpenModelAccess`  named parameter 不存在而编译失败（EXIT=1）。
GREEN：`flutter test --no-pub test/p1_deadend_model_access_test.dart test/owner_model_proactive_ui_test.dart
test/owner_rule_greeting_ui_test.dart test/chat_image_generation_ui_test.dart` → **45 passed / 0 failed**（EXIT=0）。

## 接线（生产，默认 null 保持现状）

- `ai_config_route.dart`：`connection != null` 时向 `AiConfigEditor` 注入
  `onOpenModelAccess = () => openModelAccess(context, model)`。
- `AiConfigEditor` → 两张卡透传；`android_ai_config_details.dart` 好友生图工作台透传。
- `chat_pane.dart`：`_openImageWorkbench` 与内联 /画图 死路经 `openModelAccess(context, widget.model)`。
- 工作台/卡片/编辑器参数默认 `null`，旧调用方与既有测试不受影响。

## 限制

- 工作台 bottom-sheet 的 headless 截图在 CPU 高负载下 `pumpAndSettle` 易停滞，故截图仅覆盖
  主动联系卡死路（代表性 P1）；工作台/聊天死路由上述 widget 测试与生产 diff 佐证。
- 未做真机/模拟器设备验收；未跑全量套件（其他项目测试占用 CPU）。
