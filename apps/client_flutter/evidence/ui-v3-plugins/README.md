# v3 视觉重做证据：批次 5（插件中心 / 安装配置 / 宿主槽位）

工单：`ui-v3-visual-9380e4052f1b`。Before = `0505668`（批次 4 合并后的 main）；
After = 本批次分支头。同一 capture 文件在基线 worktree 与批次分支渲染，场景/视口/主题一致。
Flutter test harness 渲染真实生产 widget（非真机截图；字体用微软雅黑替换，无真实账号/宿主/插件内容）。

## 场景

### 插件中心（`plugin_center_capture_test.dart`）

| 场景名 | 内容 |
|---|---|
| `plugins-center` | 首屏：真实计数、焦点插件、主行动、开放已安装列表。 |
| `plugins-center-empty` | 真实空态 + 安装主行动。 |
| `plugins-center-disabled` | 未启用焦点 + 启用主行动。 |
| `plugins-center-update` | 可更新焦点 + 查看市场更新。 |
| `plugins-center-unreadable` | 状态不可读横幅 + 禁用不安全写操作。 |
| `plugins-details` / `plugins-details-disabled` | 详情焦点头部、权限组、包文件说明与底部操作行。 |
| `plugins-market` | 私有市场真实本地条目、可安装/可更新、远程索引默认关闭。 |
| `plugins-center-large` / `plugins-details-large` | 200% 字号。 |
| `plugins-center-reduced` | 减少动效。 |

### 安装/配置/槽位（`plugin_install_capture_test.dart`）

| 场景名 | 内容 |
|---|---|
| `install-pick` / `install-impact` / `install-confirm` | 安装三步：选包、看懂影响、确认结果。 |
| `install-invalid` | 非法包不可确认，说明原因与下一步。 |
| `install-permissions` | 新增/高风险权限短句单独突出；技术详情折叠。 |
| `config-slider` / `config-stepper` / `config-segmented` / `config-dropdown` / `config-switch` / `config-text` / `config-chips` | 各 schema 控件、当前值/范围/默认/保存反馈与离开保护。 |
| `slot-loading` / `slot-empty` / `slot-error` / `slot-offline` / `slot-disabled` | 宿主槽位加载/空/失败/离线/停用静态状态与预留空间。 |
| `page-source` | 宿主外壳、来源标识、关闭/返回、安全区。 |
| 各场景的 `*-large` / `*-reduced` | 200% 字号 / 减少动效。 |

主场景覆盖 390×844 与 1280×960、light/dark；large/reduced 仅手机双主题。

## 如何重跑

在 `apps/client_flutter` 下：

```powershell
$env:CAPTURE_OUT='<absolute output dir>'
flutter test --no-pub evidence/ui-v3-plugins/plugin_center_capture_test.dart
flutter test --no-pub evidence/ui-v3-plugins/plugin_install_capture_test.dart
```

可选环境变量：`CAPTURE_SCENARIO`、`CAPTURE_THEME`、`CAPTURE_SIZE`。不设置 `CAPTURE_OUT` 时各文件只报告一个 skipped test。

## 限制

- harness 渲染生产 widget，不是真机截图；系统状态栏、输入法、TalkBack、真机触控/滚动/性能需独立验收。
- WebView 在 Windows harness 上显示真实不支持状态，未伪造真实 WebView 内容。
- 宿主无撤销/回拨/发布者可信证明时不伪造；权限与风险在主流程可见，技术详情按需展开。
