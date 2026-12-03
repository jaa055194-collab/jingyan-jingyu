# v3 视觉重做证据：批次 1（聊天与世界样板）

工单：`ui-v3-visual-9380e4052f1b`。本目录只放 Flutter 测试 harness 渲染的真实 widget 截图，
不是真机截图；没有真实账号、宿主或私人内容参与（模型是 fake，图片是内嵌的合成 PNG）。

## 场景

| 场景名 | 内容 |
|---|---|
| `conversations` | 聊天 tab 的会话列表（手机/宽屏）。 |
| `chat-list` | 会话列表（与 `conversations` 同一数据，用于聊天样板对比）。 |
| `chat` | 好友私聊：双方文本、图片缩略图、已编辑、已撤回、待补传与发送失败。 |
| `chat-ai` | 本人 AI「小鲸」私聊：伙伴在场与 AI 回复。 |
| `chat-empty` | 已选会话但没有消息：空会话焦点态。 |
| `chat-large` | 聊天在 200% 应用字号（390×844，浅/深）。 |
| `chat-reduced` | 聊天在减少动效下（390×844，浅/深）。 |
| `world` | 世界页：已设置状态、形象模型、别墅/街区、探针入口。 |
| `world-unset` | 世界页未设置形象与房间时的焦点态。 |
| `world-status` | 设置 → 开发者 → 世界状态（只读检查页）。 |
| `world-large` | 世界页在 200% 应用字号（390×844，浅/深）。 |
| `world-reduced` | 世界页在减少动效下（390×844，浅/深）。 |

视口：390×844（手机）与 1280×960（宽屏），device pixel ratio 1；主题：light/dark。
`before/` 是本批改动前的基线渲染，`after/` 是本分支的渲染。

## 如何重跑

在 `apps/client_flutter` 下：

```powershell
$env:CAPTURE_OUT='<absolute output dir>'
flutter test --no-pub evidence/ui-v3-visual/ui_v3_visual_capture_test.dart
```

可选环境变量：`CAPTURE_SCENARIO`（场景名/逗号列表/`all`）、`CAPTURE_THEME`（`light|dark|both`）、
`CAPTURE_SIZE`（`390x844|1280x960|both`）。不设置 `CAPTURE_OUT` 时该测试只报告一个 skipped test。

Before 图在一份 `origin/main`（9d2cc90）的 detached worktree 上、用同一份 harness 渲染得到；
两边只有应用代码不同，场景驱动、视口、主题与字体替换完全一致。

## 限制

- harness 渲染的是生产 widget，但用微软雅黑代替所有文字字族；个别 Material 排版角色
  （如某些弹窗标题）在 harness 里可能显示为方框。真机使用系统中文字体。
- Android 的 Live2D 形象卡与真机 3D 街区不在 harness 覆盖范围内；真机触控、滚动、
  性能与 TalkBack 需要独立真机验收。
- 这些图只证明视觉与静态状态；流式跟随、发送真实链路、离线队列等行为由 widget/集成测试覆盖。
