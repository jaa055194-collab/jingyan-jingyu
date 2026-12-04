# v3 视觉重做证据：批次 6（设置 / AI 模型设置 / 低频工具）

工单：`ui-v3-visual-9380e4052f1b`。Before = `0505668`（批次 4 合并后的 main，本分支切出点）；
After = 本批次分支头。同一 capture 文件在基线 worktree 与批次分支渲染，场景/视口/主题一致。
Flutter test harness 渲染真实生产 widget（非真机截图；字体用微软雅黑替换，无真实账号/宿主/插件内容）。
设置与低频工具页面未被批次 5（插件）改动，故 Before 在 `0505668` 与批次 5 合并头上对这些页面等价。

## 场景

### 设置 / AI 模型设置（`settings_capture_test.dart`）

| 场景名 | 内容 |
|---|---|
| `settings` | 设置首屏：账户身份焦点、外观真实预览、主题/字号/减少动效、通知分组。 |
| `settings-large` / `settings-reduced` | 200% 字号 / 减少动效。 |
| `developer` | 次级开发者页：高级/诊断入口。 |
| `ai-config` | AI 运行配置：当前模型摘要 + 模型与连接分组、密钥遮蔽说明、未连接宿主的诚实不可编辑态。 |
| `profile` | 个人资料页（从账户行进入）。 |

### 低频工具（`tools_capture_test.dart`）

| 场景名 | 内容 |
|---|---|
| `backup` | 备份配额 + 离开清点（真实形状数据）；未接线宿主/文件保存的诚实说明。 |
| `backup-large` / `backup-reduced` | 200% 字号 / 减少动效。 |
| `diagnostics` | 开发者诊断面板：真实模块目录与性能探针表面。 |
| `favorites` | 收藏打开后的诚实未读取态 + 显式读取行动（不伪造收藏）。 |
| `search` | 消息搜索空闲态：范围说明 + 显式搜索控件。 |
| `group-tools` | 群工具面板：单个会话的真实工具列表。 |
| `attachments` / `attachments-list` | 附件元数据查看器与列表，均为诚实未接线态。 |
| `onboarding` / `onboarding-large` | 首次引导第 1 步（连接），真实壳渲染；200% 字号。 |

主场景覆盖 390×844 与 1280×960、light/dark；large/reduced 与部分状态仅手机双主题。

## 如何重跑

在 `apps/client_flutter` 下：

```powershell
$env:CAPTURE_OUT='<absolute output dir>'
flutter test --no-pub evidence/ui-v3-settings/settings_capture_test.dart
flutter test --no-pub evidence/ui-v3-settings/tools_capture_test.dart
```

可选环境变量：`CAPTURE_SCENARIO`、`CAPTURE_THEME`、`CAPTURE_SIZE`。不设置 `CAPTURE_OUT` 时各文件只报告一个 skipped test。

## 限制

- harness 渲染生产 widget，不是真机截图；系统状态栏、输入法、TalkBack、真机触控/滚动/性能需独立验收。
- 收藏/搜索/附件/备份在 capture 中呈现诚实的未读取/未接线态，未伪造数据或进度；AI 配置呈现未连接宿主的不可编辑态。
- 个别分段选择标签在 harness 字体替换下可能显示为占位方块（真机字体正常）；不影响布局与行为断言。
