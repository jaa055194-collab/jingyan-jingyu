# 快慢脑模型设置 · Before/After 证据

本目录是“快慢脑模型加入 AI 设置，用户可主动设置模型”的实际应用截图证据。

## 场景与基线

- 场景：设置 → 我的 AI → AI 配置 → 读取配置 → 「模型与 API」。
- 视口：390 × 844，DPR 1，浅色主题；字体使用 `msyh.ttc` 与 Flutter MaterialIcons。
- 基线：main `a286c53`，在独立 baseline 目录按该 commit 恢复源代码后采集。
- After：本分支 `agent/memory-upgrade-6468b9d5acab`，同驱动、同 fixture、同视口、同主题。
- 数据：合成账号/档案，不包含真实用户数据或密钥。

## 文件

| 场景 | Before | After |
| --- | --- | --- |
| 「模型与 API」中的聊天/快脑绑定 | `brain-settings-before.png` | `brain-settings-after.png` |
| 修改快脑模型对话框 | — | `brain-settings-fast-edit-after.png` |

Before 仅只读展示「聊天模型」「快脑模型」；After 改为「慢脑模型」「快脑模型」，各带「修改模型」入口，用户可填写 Provider ID 与模型 ID，保存后强制重新读取宿主绑定。对话框截图展示同一设置页上实际打开的快脑编辑表单。

## 复现

```powershell
# 在基线 a286c53 的等价工作树中
flutter test --no-pub --update-goldens evidence/brain-settings/before_capture_test.dart `
  --dart-define=CAPTURE_CJK_FONT=C:/Windows/Fonts/msyh.ttc `
  --dart-define=CAPTURE_ICON_FONT=C:/Users/hu888/AppData/Local/Programs/Flutter/flutter/bin/cache/artifacts/material_fonts/materialicons-regular.otf

# 在 ticket 分支工作树中
flutter test --no-pub --update-goldens evidence/brain-settings/after_capture_test.dart `
  --dart-define=CAPTURE_CJK_FONT=C:/Windows/Fonts/msyh.ttc `
  --dart-define=CAPTURE_ICON_FONT=C:/Users/hu888/AppData/Local/Programs/Flutter/flutter/bin/cache/artifacts/material_fonts/materialicons-regular.otf
```

说明：`before_capture_test.dart` 只使用基线已有的 `AiConfigWriter` 构造参数，以便在基线源码上编译；`after_capture_test.dart` 使用当前 main 已提供的 `AiConfigWriter.setChatFastBinding`，展示打开编辑表单的真实状态。两个驱动使用相同的 `capture_support.dart` 合成宿主与屏幕。
