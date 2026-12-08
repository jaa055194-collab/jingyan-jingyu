# 群 AI 配置 UI 证据

- 视口：390 × 844，DPR 1，浅色主题（`buildAppTheme(Brightness.light)`）。
- `RepaintBoundary` 包裹整个 `MaterialApp`，因此底部弹层与推入的配置页都会进入截图。
- 驱动文件：[group_ai_evidence_test.dart](group_ai_evidence_test.dart)。
- Before 基线：detached `a286c53`（无客户端群 AI 配置改动）。
- After：`agent/group-ai/config-audit-9c0cc84fc4b9` 工作树。
- 字体：`simhei.ttf` 注入测试字体家族；Material Icons 注入 `MaterialIcons`。

## 文件

| 阶段 | 文件 | 说明 |
|---|---|---|
| Before | [01-group-tools-panel-390x844.png](before/01-group-tools-panel-390x844.png) | 群工具面板最后一屏；无「群设置」分组 |
| After | [01-group-settings-entry-390x844.png](after/01-group-settings-entry-390x844.png) | 群工具面板新增「群设置 → 群 AI 配置」 |
| After | [02-owner-config-390x844.png](after/02-owner-config-390x844.png) | 群主可见完整可编辑配置页 |
| After | [03-member-readonly-390x844.png](after/03-member-readonly-390x844.png) | 非群主只读说明与禁用控件 |
| After | [04-conflict-390x844.png](after/04-conflict-390x844.png) | 快照变化后的冲突提示与重新读取 |

## 复现

在对应工作树的 `apps/client_flutter` 目录执行。Before 生成后拷回本目录：

```powershell
flutter test evidence/group-ai/group_ai_evidence_test.dart --no-pub --update-goldens `
  --dart-define=CAPTURE_STAGE=before `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=C:\Users\hu888\AppData\Local\Programs\Flutter\flutter\bin\cache\artifacts\material_fonts\MaterialIcons-Regular.otf
```

After 使用同一命令，但 `CAPTURE_STAGE=after`。
