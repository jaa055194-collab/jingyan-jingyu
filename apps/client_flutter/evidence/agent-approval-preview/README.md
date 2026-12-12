# C1 approval write-payload preview — Before/After evidence

## Revisions and scope

- **Before**: `4f4d6a87fa03001d13f779cef61d0f76aaade97c` (`4f4d6a8`, origin/main
  including the C4 tier-wire fix). Captured before any production edit in this
  ticket; at capture time the only change in the tree was the new untracked
  harness below.
- **After**: `f92b00315dc4449144afd85b1ec2e3210e2cac2e` (`f92b003`) — the
  local implementation commit on `agent/c1/agent-p0-fb77c5b49c63` (no push, no
  PR). The After capture was taken on that exact tree; this README is the only
  file added by the documentation commit that follows it.
- **Harness**: `approval_preview_capture_test.dart`
  (SHA-256 `346a778388c024dd2b746e3d780d1cba404b82e016d01731fed7468c8e1aead1`)
  is byte-identical for both runs and imports only APIs that exist at
  `4f4d6a8`. It drives the real `AgentRunEvent.fromJson`, the real
  `AgentRunController` and the real `AgentApprovalCard` with one host-shaped
  `approval_requested` event per shot: the body-free `argumentsSummary` the
  host already sends plus the optional `preview` / `previewTruncated` fields a
  C1 host adds. The base client ignores the unknown fields, so both runs render
  the same event through the same parser, controller and card.

These are **real Flutter widget renders**, not mockups. They are not an
Android-emulator/device test and they do not prove a live host/model/tool run.

## Fixed conditions

| Condition | Value |
|---|---|
| Viewport | 390 × 844 logical pixels |
| Device pixel ratio | 1.0 |
| Theme | `buildAppTheme(Brightness.light)` |
| Capture text font | SimHei loaded as `CaptureCJK`, plus Ahem/Roboto replacement for the headless renderer |
| Icons | `build/unit_test_assets/fonts/MaterialIcons-Regular.otf` |
| Runtime | Windows, Flutter 3.50.0 |
| Scenario | One pending write approval `approval-1` / `call-1` in run `run-1`, tier `write`, expiry `2026-12-11T10:02:00Z`, card mounted at the top of a scrollable column like the chat surface |
| Shot 1 | `send_message`, body-free summary `{"conversationId":"conv-1","text":"[provided]"}`, preview `今晚七点一起吃饭吧，我订了靠窗的位置。`, `previewTruncated=false` |
| Shot 2 | `create_scheduled_message`, body-free summary with `deliverAt`, preview already sliced to the host's 280-rune cap, `previewTruncated=true` |

## Paired evidence

| Scenario | Before | After | What is fixed / expected |
|---|---|---|---|
| `send_message` approval | `before/approval-preview-send.png` | `after/approval-preview-send.png` | Same event, viewport, theme and card. Before shows only the body-free summary box; After renders 即将发送的正文 with the payload verbatim above it, keeps the 参数摘要（已限长并脱敏） box untouched, and keeps every decision rule (允许一次 / 拒绝 / 拒绝并停止, no session allow for a write). |
| `create_scheduled_message` approval, capped preview | `before/approval-preview-truncated.png` | `after/approval-preview-truncated.png` | Same event and state. After renders the preview at 8 lines with an ellipsis plus the 内容较长，已截断显示。 note, above the unchanged body-free summary. |

The Before capture cannot show the preview block: the field does not exist at
`4f4d6a8`. It is the honest baseline for the same card, event and viewport.

## SHA-256 and byte sizes

| File | Bytes | SHA-256 |
|---|---:|---|
| `before/approval-preview-send.png` | 28937 | `874184e167a69485a2157d90ea36bbfdf2432ab95357b00c512e811374c94954` |
| `after/approval-preview-send.png` | 35447 | `49ececee409524b2b055063121a33c920b23353e07b44aab1fe21aca38471f3d` |
| `before/approval-preview-truncated.png` | 31625 | `1935dc8bdb683a6b8d27bbe7ce1d385d9185b3223b015dc3e6fa55b8c96abdb3` |
| `after/approval-preview-truncated.png` | 58906 | `7595f60f4429099eaf4720f20b5e01a4a6495dd4626d67ceb2d966219c08e3ca` |

The existing `agent-skeleton`, `agent-p2-switches` and `agent-p3-switches`
evidence directories were not touched, overwritten or re-run.

## Reproduce

Run from `apps/client_flutter`. `--no-pub` preserves the locked dependency
resolution. Replace the CJK font path on a non-Windows machine.

```powershell
flutter test --no-pub evidence/agent-approval-preview/approval_preview_capture_test.dart `
  --dart-define=CAPTURE_MODE=after `
  --dart-define=CAPTURE_DIR=evidence/agent-approval-preview `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=build/unit_test_assets/fonts/MaterialIcons-Regular.otf
```

Run the same command with `--dart-define=CAPTURE_MODE=before` **on the clean
base before implementing**; against an implemented tree it would capture the
After state. Do not overwrite the checked-in Before images with an After build.

## Known evidence limits

- No physical Android device/emulator, real provider, real tool execution or
  live host SSE integration was exercised. The host contract is proven by
  `apps/host/test/agent_broker_test.dart` and
  `apps/host/test/agent_write_tools_test.dart`, not by these renders.
- The capture taps no decision, so the resolve path, the
  preview-after-`approval_resolved` behaviour and the malformed-preview
  tolerance are covered by `apps/client_flutter/test/agent_approval_card_test.dart`
  and `apps/client_flutter/test/agent_run_preview_test.dart`.
- The captures show the card only. They deliberately do not prove the privacy
  boundary; that is covered by the host tests asserting that
  `tool_requested` / `tool_running` / `tool_result`, the `agent_approvals` row
  and every `audit_log.meta` stay body-free.
- The preview text in the fixture is synthetic and carries no owner data.
