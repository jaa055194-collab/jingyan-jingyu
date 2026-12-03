# v3 视觉重做证据：批次 2（外壳与导航）

工单：`ui-v3-visual-9380e4052f1b`。本目录是批次 2 的 Flutter test harness 渲染证据，
不是真机截图；没有真实账号、宿主或私人内容参与（模型是 fake，图片是内嵌的合成 PNG）。

基线：main `19e7539`（批次 1 合并后）。Before 在该基线的 detached worktree 上用同一份
harness 渲染；After 在本批分支渲染。场景、视口、主题、字体替换完全一致。

## 场景

| 场景名 | 内容 |
|---|---|
| `conversations` | 聊天 tab：页面头部、AI 伙伴行、顶部操作行、会话行、底部 dock（窄屏）/三栏（宽屏）。 |
| `chat` | 打开好友会话：窄屏头部去重（不再重复页面标题/在线状态）、宽屏开放三栏。 |
| `home-busy` | 宿主忙碌：头部下沿细进度线（手机，浅/深）。 |
| `home-error` | 宿主读取失败：头部下内缩错误 banner（手机，浅/深）。 |
| `home-offline` | 离线：头部状态与列表的诚实离线态（手机/宽屏，浅/深）。 |
| `home-empty` | 没有会话时的空态（手机，浅/深）。 |
| `conversations-large` | 200% 应用字号下的外壳（手机，浅/深）。 |
| `chat-large` | 200% 应用字号下打开会话（手机，浅/深）。 |
| `conversations-reduced` | 减少动效下的外壳（手机，浅/深）。 |

视口：390×844（手机）与 1280×960（宽屏），device pixel ratio 1；主题：light/dark。

## 如何重跑

在 `apps/client_flutter` 下：

```powershell
$env:CAPTURE_OUT='<absolute output dir>'
flutter test --no-pub evidence/ui-v3-shell/ui_v3_shell_capture_test.dart
```

可选环境变量：`CAPTURE_SCENARIO`、`CAPTURE_THEME`（`light|dark|both`）、`CAPTURE_SIZE`
（`390x844|1280x960|both`）。不设置 `CAPTURE_OUT` 时该测试只报告一个 skipped test。

## 限制

- harness 渲染生产 widget，但用微软雅黑代替所有文字字族；原生 Android 的 Live2D 形象卡、
  系统状态栏、输入法与 TalkBack 不在覆盖内，需要独立真机验收。
- 这些图只证明视觉与静态状态；导航、返回、忙碌/错误等行为由 widget 测试覆盖。