# ai-reply-states — before/after evidence (AI 回复的等待与失败状态)

All images are rendered by the **real** Flutter widgets (`ChatPane` driven by a
real `ClientRuntime` against a scripted local host) — no mock view model, no
hand-drawn mockup.

## Capture script

`apps/client_flutter/test/ai_reply_states_evidence_capture_test.dart`
(evidence tooling; without its `--dart-define` values it registers one skipped
test, so an ordinary `flutter test` run stays green).

```text
flutter test --no-pub test/ai_reply_states_evidence_capture_test.dart \
  --dart-define=CAPTURE_MODE=before|after \
  --dart-define=CAPTURE_SCENARIO=thinking|failed|failed-empty \
  --dart-define=CAPTURE_DIR=<repo>/apps/client_flutter/evidence/ai-reply-states \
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
| `before` | pristine `main` @ `8d25f96`, copied to `<ticket>/before-capture`; **only** the capture test file was added to that copy, no app source was touched |
| `after` | branch `agent/ui-review-d8f85a57afc8` working tree |

The same script, the same scripted host and the same viewport/theme were used in
both trees. The scripted host replays the event-stream frames the matching host
revision sends; it is not the real host process.

## Scenarios and images

A one-on-one chat (`私聊`) with one history row from the AI. The user sends
`在吗？帮我看看今天的安排`; the host acknowledges the send and then runs the reply
attempt. No canonical AI row exists in any scenario.

| file | moment | before | after |
| --- | --- | --- | --- |
| `chat-ai-thinking.png` | the reply is decided, no token yet | the user's row only — nothing from the AI | a waiting bubble (`…`) with the `AI 正在思考` state |
| `chat-ai-failed.png` | one delta arrived, then the attempt failed with `modelUnavailable` | the user's row only — the preview was discarded | the partial text stays with `回复失败：模型服务暂时不可用` |
| `chat-ai-failed-empty.png` | the attempt failed before the first token (`unavailable`) | the user's row only — the host sent no frame | the reason `服务暂时不可用` with `回复失败` |

In `before` mode the scripted host sends no start frame and no terminal frame
when no delta was sent, because the baseline host did not. The three `before`
images are therefore byte-identical: in every baseline scenario nothing from
the AI is shown.

## Hashes

| file | bytes | sha256 |
| --- | ---: | --- |
| `before/chat-ai-thinking.png` | 22735 | `35cf6dd8d220cf6e4bdd09d9f71d54bc4c582fadafc5fff1fedace012d6019e7` |
| `before/chat-ai-failed.png` | 22735 | `35cf6dd8d220cf6e4bdd09d9f71d54bc4c582fadafc5fff1fedace012d6019e7` |
| `before/chat-ai-failed-empty.png` | 22735 | `35cf6dd8d220cf6e4bdd09d9f71d54bc4c582fadafc5fff1fedace012d6019e7` |
| `after/chat-ai-thinking.png` | 25100 | `efcb9e1482aa53104e9d93562408688a3cddeb48745e767cb27a5b24e06068ed` |
| `after/chat-ai-failed.png` | 28485 | `240566280adfd44e2a62ede78e69a7198686a6e08c2eac7bc1a638ccc572e9b5` |
| `after/chat-ai-failed-empty.png` | 26683 | `de808acee5c21e567eebee9cdfcffdb5e6514673884faaecd6dac3aa76cfad85` |

## Limitations

- Headless widget-harness renders with a scripted host: not a physical device,
  not the real host process, no real provider latency.
- A failed reply is an in-memory row. It is not persisted, it disappears on
  restart and when a new reply attempt starts in the same conversation.
- There is no retry: the host has no route that re-dispatches a failed reply.
- The wait before the host decides whether to reply (merge wait, reply
  prediction) still sends no frame, and a skipped reply still shows nothing.
