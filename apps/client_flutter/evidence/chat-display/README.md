# chat-display — 聊天对象头像与名称（Before/After 证据）

All images are rendered by the **real** Flutter widgets (`ConversationList` /
`ChatPane` driven by a real `ClientRuntime` against a scripted local host) — no
mock view model, no hand-drawn mockup.

## Capture script

`apps/client_flutter/test/chat_display_evidence_capture_test.dart` (evidence
tooling; without its `--dart-define` values it registers one skipped test, so an
ordinary `flutter test` run stays green).

```text
flutter test --no-pub test/chat_display_evidence_capture_test.dart \
  --dart-define=CAPTURE_MODE=before|after \
  --dart-define=CAPTURE_DIR=<repo>/apps/client_flutter/evidence/chat-display \
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf \
  --dart-define=CAPTURE_ICON_FONT=<flutter>/bin/cache/artifacts/material_fonts/materialicons-regular.otf
```

`CAPTURE_SCENARIOS`（进程环境变量，逗号分隔）可缩小场景集合。
before 与 after 各跑一次，两次结果都是 `+5: All tests passed!`（各 5 个场景）。

Viewport **390x844** (`physicalSize`, devicePixelRatio 1)，主题
`buildAppTheme(Brightness.light)`，`debugShowCheckedModeBanner: false`。
`RepaintBoundary` 放在 `MaterialApp` 之上，因此备注弹窗也在画面内；PNG 取自
`RenderRepaintBoundary.toImage()`。无头测试引擎的占位字体会让部分中文标题变成
方框，所以取证把 CJK 字体注册为专用 family 并只通过主题指定（字号/字重/颜色与
应用主题一致）。

## Trees

| mode | tree |
| --- | --- |
| `before` | pristine `main` @ `59ca790`，复制到 `<ticket>/before-capture`；**只**把取证脚本加进去，应用源码未动 |
| `after` | branch `agent/chat-display-965a3d311b2e` 工作树 |

两侧用同一脚本、同一脚本化宿主、同一 viewport 与主题。脚本化宿主返回两段私聊
（好友 bob=林雾、本人 AI=米粒）、好友列表、本人 AI 目录和一张人格卡
（`p0.name = 米粒`）；消息内容、未读角标与时间在两侧相同。

## Scenarios and images

| file | before | after |
| --- | --- | --- |
| `chat-list.png` | 两段私聊都显示「私聊」+「私」字母头像 | 好友行「林雾」+「林」；本人 AI 行「米粒」+ AI 图标 |
| `friend-chat-header.png` | 头部「私聊」+「私」，只有置顶入口 | 头部「林雾」+「林」，新增备注入口（铅笔） |
| `ai-chat-header.png` | 头部「私聊」+「私」 | 头部「米粒」（人格卡名称）+ AI 图标 |
| `friend-remark-editor.png` | 同一好友聊天画面：没有备注入口 | 备注编辑弹窗：默认名称、备注输入框、字数上限、「只有你能看到」说明 |
| `friend-remark-saved.png` | 同一好友聊天画面（与上一张逐字节相同） | 头部与头像显示备注「老林」，弹窗已关闭 |

本人 AI 聊天里「天气读取失败」「便利贴暂不可用」两条提示，是因为脚本化宿主没有
实现情绪天气与便利贴路由，与本 PR 无关，两侧一致。

## Hashes

| file | bytes | sha256 |
| --- | ---: | --- |
| `before/chat-list.png` | 15418 | `29cce68de24d29a931b5c797e7beaa34855beb059d14ad2873150f97fe043f62` |
| `before/friend-chat-header.png` | 21423 | `a6d6a43f2b16a0420dc24459a3b2e5054cd13ac90d54ef4a2fa605f1463268f3` |
| `before/ai-chat-header.png` | 26612 | `f70549e19ba384f205787c04644cc34af069a8ddce59fecd9fc95c8177352c31` |
| `before/friend-remark-editor.png` | 21423 | `a6d6a43f2b16a0420dc24459a3b2e5054cd13ac90d54ef4a2fa605f1463268f3` |
| `before/friend-remark-saved.png` | 21423 | `a6d6a43f2b16a0420dc24459a3b2e5054cd13ac90d54ef4a2fa605f1463268f3` |
| `after/chat-list.png` | 15177 | `65476cd5f9cfb27fcafbb6de3853e076848edc2855d8a4e962f679faa69881d2` |
| `after/friend-chat-header.png` | 21513 | `1a02ec84dff8d3f6acea90ee50980b1ff4cf3725d68909739474ba1848a2433d` |
| `after/ai-chat-header.png` | 26628 | `ef040321284d4bf8e088c1dc16f2a72a53e19b896c7f9d8d2065cd2db5598221` |
| `after/friend-remark-editor.png` | 34085 | `e1aad537b264d3f0796d27e516493d8e39099b2e73456237affca022fa5bda55` |
| `after/friend-remark-saved.png` | 21323 | `1acd93df198a0e6193fff8f53d871e6b22519c68b6696bc7788e1d0c03be94ba` |

## Limitations

- Headless widget-harness renders with a scripted host: not a physical device,
  not the real host process, no real provider latency.
- The avatar is a monogram (or the AI glyph): the host has no avatar image API.
- A remark is device-local by design; it is not synced anywhere.
