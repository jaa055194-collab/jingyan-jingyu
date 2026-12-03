# v3 反馈修正证据：Telegram 风格头像（去掉软体伙伴/黄色光核）

工单：`ui-v3-visual-9380e4052f1b`。按用户反馈：UI 重构参考 Telegram 的列表/会话结构；
去掉之前的软体伙伴光核与中间大黄点，相关位置改为普通圆形头像或文字标题。

Before = `949da3e`（批次 2 头，仍带光核/伙伴卡）；After = 本反馈分支头提交。
同一份 harness、同一场景/视口/主题，Flutter test harness 渲染真实生产 widget（非真机截图）。

## 场景

| 场景名 | 内容 |
|---|---|
| `conversations` | 聊天列表：AI 会话置顶但渲染为普通 Telegram 式行（圆形头像），没有 ember 伙伴卡/光核。 |
| `chat-ai` | 本人 AI 私聊：头部与消息气泡使用普通圆形头像，不再有光核。 |
| `chat-empty-ai` | 本人 AI 空会话焦点：普通圆形头像，不再有中间大黄点。 |
| `splash` | 启动页：应用字标「鲸言鲸语 / 正在启动」，中间不再有光核。 |
| `ai-tab` | AI 页的形象预览不可用提示：普通圆形头像。 |
| `conversations-large` | 200% 字号下的列表（手机，浅/深）。 |
| `conversations-reduced` | 减少动效下的列表（手机，浅/深）。 |

视口：390×844 与 1280×960（`ai-tab`/200%/减少动效为手机），device pixel ratio 1；主题 light/dark。

## 如何重跑

在 `apps/client_flutter` 下：

```powershell
$env:CAPTURE_OUT='<absolute output dir>'
flutter test --no-pub evidence/ui-v3-telegram/ui_v3_telegram_capture_test.dart
```

可选环境变量：`CAPTURE_SCENARIO`、`CAPTURE_THEME`（`light|dark|both`）、`CAPTURE_SIZE`
（`390x844|1280x960|both`）。不设置 `CAPTURE_OUT` 时该测试只报告一个 skipped test。

## 限制

- harness 渲染生产 widget，不是真机截图；字体用微软雅黑替换，系统状态栏、输入法与 TalkBack 不在覆盖内。
- 语音通话页的状态头像也同步换成圆形头像，但其页面状态较难在 harness 中稳定驱动，未单独收录截图；
  由 `voice_call_screen_test` 的既有行为测试覆盖。
