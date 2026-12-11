# Agent 工具调用 UI 证据

- 基线：`origin/main` `c156089`（本分支 `agent/agent-route-325d7b64b0ee` 的工作树）。
- 新修订：本 PR head；截图时为同一 Agent 工具闭环工作树，随后只整理证据说明并提交。
- 视口：390×844、DPR 1、浅色主题；两张对应图使用相同 fixture。
- 光栅化：真实 Flutter `tester.runAsync` + `RenderRepaintBoundary.toImage/toByteData`，非 mockup。
- 字体：`C:/Windows/Fonts/simhei.ttf`（capture 专用 `CaptureCJK`，含 dialogTheme 覆盖）与 Flutter SDK `materialicons-regular.otf`。旧方框图已删除。

## 设置页开关

- `settings-before.png`：临时将 `settings_screen.dart` 还原为 c156089，其它文件保持新实现；仍使用同一真实 `rig.controller` 和 fixture，插件分区无 Agent 开关。捕获后立即恢复并校验新版文件。
- `settings-after.png`：新实现，使用同一真实 `rig.controller` 和 fixture；新增“Agent 能力”开关，默认关闭，副标题说明“逐次确认后”才调用已激活受信任工具。

## 逐次工具确认

- `tool-confirmation-before-chat.png`：同一 `AndroidPrivateAiScreen` 聊天状态，未发起工具调用。
- `tool-confirmation-after-dialog.png`：在该聊天状态上调用真实 `showAgentToolConfirmation` 后的确认弹层，只显示工具名 `mcp__demo__weather`，不显示参数或结果。
- 此前无此界面：旧版本没有模型工具确认弹层，因此 After 不是旧弹层的改版，而是新增安全闸门。

## 复现

在 `apps/client_flutter` 下，对 `settings-before`、`settings-after`、`tool-confirmation-before-chat`、`tool-confirmation-after-dialog` 分别执行：

```powershell
flutter test --no-pub evidence/agent/agent_ui_capture_test.dart `
  --dart-define="CAPTURE_MODE=<mode>" `
  --dart-define="CAPTURE_DIR=evidence/agent" `
  --dart-define="CAPTURE_CJK_FONT=C:/Windows/Fonts/simhei.ttf" `
  --dart-define="CAPTURE_ICON_FONT=C:/Users/hu888/AppData/Local/Programs/Flutter/flutter/bin/cache/artifacts/material_fonts/materialicons-regular.otf"
```

`agent_ui_capture_test.dart` 不带这些 define 时自动 skip，不进入普通测试套件。
