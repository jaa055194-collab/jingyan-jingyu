# v3 视觉重做证据：批次 3（关系 / 待处理 / 时光）

工单：`ui-v3-visual-9380e4052f1b`。Before = `949da3e`（批次 2 头，Telegram 反馈修正也未包含）；
After = 本批次分支头。同一 capture 文件在基线 worktree 与批次分支上渲染，场景/视口/主题一致。
Flutter test harness 渲染真实生产 widget（非真机截图；字体用微软雅黑替换，无真实账号/私人内容）。

## 场景

### 关系与待处理（`contacts_inbox_capture_test.dart`）

| 场景名 | 内容 |
|---|---|
| `contacts` | 联系人列表 + 待处理好友申请焦点（圆形头像、发丝线、状态驱动主行动）。 |
| `contacts-empty` / `contacts-offline` / `contacts-error` | 关系页空/离线/失败状态。 |
| `contacts-large` / `contacts-reduced` | 200% 字号 / 减少动效。 |
| `inbox` | 待处理：当前提议焦点 + 开放分组列表。 |
| `inbox-empty` / `inbox-offline` / `inbox-error` | 待处理空/离线/失败状态。 |
| `inbox-handled` | 处理后进入历史、结果一次反馈。 |
| `inbox-large` / `inbox-reduced` | 200% 字号 / 减少动效。 |

### 时光（`moments_capture_test.dart`）

| 场景名 | 内容 |
|---|---|
| `feed` | 动态信息流：最新一条为焦点、按日期分组、普通圆形头像与发丝线。 |
| `detail` | 旧条目一次展开的详情态（无虚构播放/波形）。 |
| `empty` / `offline` / `denied` / `unbound` | 空/离线/拒绝/未连接状态。 |
| `feed-large` / `feed-reduced` | 200% 字号 / 减少动效。 |

数据场景覆盖 390×844 与 1280×960、light/dark；large/reduced 仅手机双主题。

## 如何重跑

在 `apps/client_flutter` 下：

```powershell
$env:CAPTURE_OUT='<absolute output dir>'
flutter test --no-pub evidence/ui-v3-social/contacts_inbox_capture_test.dart
flutter test --no-pub evidence/ui-v3-social/moments_capture_test.dart
```

可选环境变量：`CAPTURE_SCENARIO`、`CAPTURE_THEME`、`CAPTURE_SIZE`。不设置 `CAPTURE_OUT` 时各文件只报告一个 skipped test。

## 限制

- harness 渲染生产 widget，不是真机截图；系统状态栏、输入法、TalkBack 与真机触控/滚动/性能需独立验收。
- 时光页当前版本是 FR-26/27 朋友圈信息流，数据模型没有封面/期号/音频/波形字段，因此没有伪造播放态或波形。
