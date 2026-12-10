# chat-image-preview — 私聊大图预览上限（Before/After 证据）

私聊里一张约 11 MB 的手机照片可以发送成功，但内联预览永远显示
「图片暂不可用」+ 无法成功的「重试」。根因是图片预览单独设了比上传更紧的
上限（宿主 `readImageContent` 8 MiB、客户端 `MessageImage.maxBytes` 8 MiB），
而上传契约允许到 128 MiB。本 PR 让预览不再比上传更紧。

## Capture script

`apps/client_flutter/test/chat_image_preview_evidence_capture_test.dart`
（取证工具；没有 `--dart-define` 时只注册一个跳过用例，普通 `flutter test`
保持绿色）。

```text
flutter test --no-pub test/chat_image_preview_evidence_capture_test.dart \
  --dart-define=CAPTURE_MODE=before|after \
  --dart-define=CAPTURE_DIR=<repo>/apps/client_flutter/evidence/chat-image-preview \
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf \
  --dart-define=CAPTURE_ICON_FONT=<flutter>/bin/cache/artifacts/material_fonts/materialicons-regular.otf
```

画面是真实的 `ChatPane` / `ChatImagePreview`，图片读取走真实的消息作用域路由
（`AttachmentApi.readMessageImage`，连本地回环 HTTP 宿主），宿主返回一个真实可
解码的 ~13 MiB PNG（确定性噪声，高于旧的 8 MiB 上限，也高于用户 11 MB 的照片）。
脚本只使用基线树上已存在的 API，因此同一脚本可在干净的 `main` 上跑出 `before`。

Viewport **390x844**（`physicalSize`，devicePixelRatio 1），主题
`buildAppTheme(Brightness.light)`，`debugShowCheckedModeBanner: false`，PNG 取自
`RenderRepaintBoundary.toImage()`。无头测试引擎的占位字体会让中文变方框，所以取证
把 CJK 字体注册为专用 family 并只通过主题指定（字号/字重/颜色与应用主题一致）。

## Trees

| mode | tree |
| --- | --- |
| `before` | pristine `main` @ `221b579`，复制到 `<ticket>/before-capture`；**只**把取证脚本加进去，应用源码未动 |
| `after` | branch `agent/chat-image-649c58a3a43d` 工作树 |

两侧同一脚本、同一回环宿主、同一 payload、同一 viewport 与主题。

## Scenario and image

| file | before | after |
| --- | --- | --- |
| `chat-image.png` | 私聊气泡「01.jpg」显示「图片暂不可用」+「重试」（与用户截图一致） | 同一气泡显示真实缩略图 |

## Hashes

| file | bytes | sha256 |
| --- | ---: | --- |
| `before/chat-image.png` | 16084 | `459e5755ae2edb8375beafa03abc21158772e98c75abe5baf7828e433b24bfe5` |
| `after/chat-image.png` | 148721 | `bfb993f923a5d9b65c57ef257f2c9bcc30faf6ed7631c1a08b36eccca8f0f709` |
