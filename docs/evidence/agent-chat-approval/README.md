# Owner private-chat Agent approval — production shell evidence

Before/after renders of the real `WhaleChatApp` + `ClientRuntime` shell against
a scripted loopback host. No production code path is stubbed: the shell, the
runtime, `AgentApiClient` (typed wire client), the SSE parser and the existing
`AgentRunTimeline` / `AgentApprovalCard` are the shipped implementations.

| File | Layout | Tree |
| --- | --- | --- |
| `before-narrow.png` | 390×844, DPR 1, light | baseline `0a70798d` |
| `before-wide.png` | 1280×900, DPR 1, light | baseline `0a70798d` |
| `after-narrow.png` | 390×844, DPR 1, light | this change |
| `after-wide.png` | 1280×900, DPR 1, light | this change |

## Scenario (identical for every image)

* Session: synthetic owner `alice`, own AI account `demo-ai-account`
  (profile `demo-ai-profile`), canonical owner↔AI chat `demo-owner-chat`,
  plus a friend chat `demo-friend-chat`.
* Chat content: two synthetic text messages.
* One host run `demo-run` is already `awaiting_approval` when the chat opens;
  its `approval_requested` event (seq 3, `write_memory`, tier `write`,
  payload preview `周五下午讨论展览计划。`) predates chat entry.
* The chat is opened by tapping the conversation row, exactly as a user does.

## What the images show

* Before: the owner chat renders with no Agent surface at all — the pending
  approval is invisible, so it cannot be approved or denied.
* After: the existing run panel appears with status `等待审批`, the approval
  card (tool, tier, redacted argument summary, reason, TTL) and the
  `允许一次` / `拒绝` / `拒绝并停止` controls. `本会话允许` is absent because a
  write-tier tool never offers a session grant.

## Sanitization

Every id, display name, message body and tool payload is invented for the
capture (`demo-*`, `alice`, `小鲸`, `示例好友`). No host address, token, real
account or private message is in the images; the fixture token is the literal
string `old-access` from the shared test fixture.

## Reproduce

```
flutter test --no-pub test/shell_agent_approval_test.dart \
  --dart-define=AGENT_CHAT_CAPTURE=before|after \
  --dart-define=AGENT_CHAT_FONT=<cjk font file> \
  --dart-define=AGENT_CHAT_ICONS=<MaterialIcons-Regular.otf>
```

The capture run is skipped by an ordinary `flutter test` (no dart-defines), so
the full suite stays green.

## Known capture artifact

The fixture serves no mood or sticky-board route. The before frame was taken
while the weather strip was still loading (`正在读取今日天气…`); the after frame
was taken after that read had already failed honestly
(`天气读取失败；不会自动重试。`). That difference comes from capture timing in the
fixture, not from this change; the chat header, messages and layout are the
same scenario.
