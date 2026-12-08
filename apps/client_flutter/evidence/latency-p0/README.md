# latency-p0 — before/after evidence (消息延迟 P0，客户端)

All images are rendered by the **real** Flutter widgets (`ChatPane` driven by a
real `ClientRuntime` against a scripted local host) — no mock view model, no
hand-drawn mockup.

## Capture script

`apps/client_flutter/test/latency_p0_evidence_capture_test.dart`
(evidence tooling; without its `--dart-define` values it registers one skipped
test, so an ordinary `flutter test` run stays green).

```text
flutter test --no-pub test/latency_p0_evidence_capture_test.dart \
  --dart-define=CAPTURE_MODE=before|after \
  --dart-define=CAPTURE_SCENARIO=send|ai \
  --dart-define=CAPTURE_DIR=<repo>/apps/client_flutter/evidence/latency-p0 \
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf \
  --dart-define=CAPTURE_ICON_FONT=<flutter>/bin/cache/artifacts/material_fonts/materialicons-regular.otf
```

Viewport **392x800** (`physicalSize`, devicePixelRatio 1), theme
`buildAppTheme(Brightness.light)`, `debugShowCheckedModeBanner: false`,
`MaterialApp > Scaffold > RepaintBoundary > ListenableBuilder > ChatPane(model: runtime)`.
Each PNG is captured from that `RepaintBoundary` with `RenderRepaintBoundary.toImage()`.

## Trees

| mode | tree |
| --- | --- |
| `before` | pristine `main` @ `7f04f979876be3fb08945105a54398c6ed448460`, copied to `<ticket>/before-capture`; **only** the capture test file was added to that copy, no app source was touched |
| `after` | branch `agent/latency-fix-8a77ae11a5a2` working tree (task-3 client changes; the working tree also contains the `ai.reply.delta` protocol frame from the host-event-stream workstream) |

The same script, the same scripted host and the same viewport/theme were used in
both trees.

## Scenario and images

Scenario `send` (P0-1, optimistic echo). A one-on-one chat (`私聊`) with one
history row from the AI. The user taps send; the scripted host accepts the
submission and **keeps the HTTP acknowledgement pending** while it "generates"
the reply — the audited slow-host case, host online.

| file | moment | what it shows |
| --- | --- | --- |
| `before/chat-after-send.png` | the frame right after tapping send | nothing from the user: the composer is empty and **no own bubble exists** |
| `after/chat-after-send.png` | same moment | the user's own bubble is already on screen in its pending state (`发送中`) |
| `before/chat-send-in-flight.png` | while the host still holds the acknowledgement | after a forced rebuild the queued row finally appears, but as offline semantics: `等待补传` plus the strip `1 条待发送 · 联网后自动重试` |
| `after/chat-send-in-flight.png` | same moment | the same bubble stays `发送中`, and there is **no** offline/retry strip (the item is in flight, not queued) |

Scenario `ai` (P0-3, streamed AI reply preview). Same chat, viewport and theme.
The host acknowledges the send quickly and streams the reply as
`ai.reply.delta` frames (`我在看今天的安排` + `，稍等一下。`) while the canonical
AI row does not exist yet.

| file | moment | what it shows |
| --- | --- | --- |
| `before/chat-ai-draft.png` | while the reply is still arriving | the user's canonical row only — **no AI reply bubble at all** (the baseline never opens the event stream) |
| `after/chat-ai-draft.png` | same moment | the ephemeral AI reply preview bubble with the partial text and the `AI 正在回复` state |

The replacement of that preview by the canonical AI row (draft removed on
`done`, on `errorCode` and on the canonical `message.event`) is asserted by the
automated test `test/latency_p0_stream_test.dart`; it is not captured as a
screenshot because the follow-up history read could not be completed
deterministically inside the headless harness.

## SHA-256

| file | bytes | sha256 |
| --- | --- | --- |
| `before/chat-after-send.png` | 19209 | `599f3d0c89af288b938a0f19cdd6b720f133636984f6b17ab6ccea4a9c2b4e03` |
| `before/chat-send-in-flight.png` | 25612 | `d4bc7d95e452ce3b7b7e24aed33acd43d1b6b5846f1bb75817f68ce8f8139cd0` |
| `before/chat-ai-draft.png` | 22735 | `35cf6dd8d220cf6e4bdd09d9f71d54bc4c582fadafc5fff1fedace012d6019e7` |
| `after/chat-after-send.png` | 23311 | `22b340a6bec25103d56782cee7fb52c21db5ec16220749e0d44154d463089be6` |
| `after/chat-send-in-flight.png` | 23311 | `22b340a6bec25103d56782cee7fb52c21db5ec16220749e0d44154d463089be6` |
| `after/chat-ai-draft.png` | 27829 | `7810376c15d60d2bc25421d7d5e60432335ac14b942dc4069cd2121b2ad8d52a` |

(`after/chat-after-send.png` and `after/chat-send-in-flight.png` are byte
identical: the bubble is already there in the first frame and stays.)

## Limitations

- Headless widget rendering (`flutter test`, software rasteriser), **not** a
  physical device or an emulator; no real network latency is measured here.
- The host is a scripted local HTTP/WebSocket server, not the production host.
- Stream frames and HTTP reads complete in the real async zone while the test
  harness only produces frames from the widget zone, so the capture calls
  `runtime.notifyListeners()` once before the frame (`_CaptureSession.refreshFrame`).
  It changes no state; it only makes the pane rebuild what the runtime already
  holds. That is why `before/chat-send-in-flight.png` shows a row that the
  unmodified baseline would not repaint on its own at that moment.
- Text is rendered with the system CJK font passed as `CAPTURE_CJK_FONT`
  (SimHei) and Flutter's bundled MaterialIcons; glyph shapes are not the
  production font.
