# P1 Agent UI Before/After evidence

## Revisions and scope

- **Before**: `f15709defe74be7b79a652968b44604bb9c81c2a` (`f15709d`, current main at capture time).
- **After**: uncommitted working tree on `agent/agent-gap-review-3210358ac258`, based on the same `f15709d`. The file list is the ticket's `apps/client_flutter/**` diff; the image hashes below pin the captured artifacts. No PR, push or git-config change was made.
- The baseline images were rendered before any production edit in this ticket. The harness files themselves were added under `evidence/agent-skeleton/`; the baseline-safe harness imports only APIs that already existed at `f15709d`.
- The ticket's stated `evidence/agent/agent_ui_capture_test.dart` was absent at this revision. These captures use the same `tester.runAsync` + `RenderRepaintBoundary.toImage` technique as the existing `test/chat_display_evidence_capture_test.dart`.

These are **real Flutter widget renders**, not mockups. They are not an Android-emulator/device test and do not prove a live host/model/tool end-to-end run.

## Fixed conditions

| Condition | Value |
|---|---|
| Viewport | 390 × 844 logical pixels |
| Device pixel ratio | 1.0 |
| Theme | `buildAppTheme(Brightness.light)` |
| Capture text font | SimHei loaded as `CaptureCJK`, plus Ahem/Roboto replacement for the headless renderer |
| Icons | `build/unit_test_assets/fonts/MaterialIcons-Regular.otf` |
| Runtime | Windows, Flutter 3.50.0, Dart 3.14.0 |
| Chat scenario | Direct conversation `direct-ai`, title 小鲸, the same two text messages and the same draft state |
| Switch-center scenario | One AI profile `ai-1` / 小鲸; policy fixture is host policy v1 |

## Paired evidence

| Scenario | Before | After | What is fixed / expected |
|---|---|---|---|
| Chat, Agent off | `before/chat-agent-off.png` | `after/chat-agent-off.png` | Same model, messages, viewport and theme. The two PNGs are byte-identical (same SHA-256). |
| Chat, Agent on | `before/chat-agent-on.png` | `after/chat-agent-on.png` | Before is the unchanged baseline chat. After drives the real controller with `run_started`, two text deltas, `tool_requested`, `tool_running` and a pending write `approval_requested`; the view follows the newest event and shows the complete approval card, cancel and steering controls. |
| Settings, existing Agent switch off | `before/settings-agent-off.png` | `after/settings-agent-off.png` | Same scroll position at the plugin group. The PNGs are byte-identical; no new switch-center entry. |
| Settings, existing Agent switch on | `before/settings-agent-on.png` | `after/settings-agent-on.png` | Same switch and scroll position. Only the gated `Agent 开关中心` entry is added. |

The new switch-center route did not exist on the baseline, so there is no honest old-route screenshot. The Settings pair above is its Before/After gate evidence. The following are **After-only supplementary captures**, not paired claims:

- `after/switch-center-off.png`: L0 master off; no scenario/capability/tool/budget sections.
- `after/switch-center-on.png`: L0 and private-chat scenario on; other scenarios remain disabled.
- `after/switch-center-budgets.png`: same enabled policy and theme, scrolled to the budget and audit-detail area. The audit selector is intentionally disabled because host policy v1 has no audit-detail field.

## SHA-256 and byte sizes

| File | Bytes | SHA-256 |
|---|---:|---|
| `before/chat-agent-off.png` | 20557 | `f8ed514743a775ff5dee81d9591d426a1c3117829cd749482390bbde5c3aeb98` |
| `after/chat-agent-off.png` | 20557 | `f8ed514743a775ff5dee81d9591d426a1c3117829cd749482390bbde5c3aeb98` |
| `before/chat-agent-on.png` | 20557 | `f8ed514743a775ff5dee81d9591d426a1c3117829cd749482390bbde5c3aeb98` |
| `after/chat-agent-on.png` | 54809 | `399f131bc60e451c34ac59073dcebc321eeda547819824254280a39ae41c9bc4` |
| `before/settings-agent-off.png` | 50770 | `dbefa02c14ecc26ac1f734f7518262892fd268bd89c19e97501a3dd16ff77b06` |
| `after/settings-agent-off.png` | 50770 | `dbefa02c14ecc26ac1f734f7518262892fd268bd89c19e97501a3dd16ff77b06` |
| `before/settings-agent-on.png` | 50495 | `16acc3d620cdc89f2fdce683db058338a0fb3487ac588815ae8998bc2691b5f8` |
| `after/settings-agent-on.png` | 50649 | `55024b07d8cada180dd21d9b187c8c9f70a2d70dfa91278ec21324bbf4f2c75f` |
| `after/switch-center-off.png` | 19044 | `5bf187a9b24408c734d8008ead225cbdb4621713bc3fb3f421e24b50049bde31` |
| `after/switch-center-on.png` | 45337 | `4344a3eadaf1d374126fb9aee5d6df3578ef2c89386625bbb0a6d5895398a7ad` |
| `after/switch-center-budgets.png` | 40495 | `4e1dbf3aeb1c8191ccfb3ff6de8e984a68b8102223ebf2881a50b2e4d25f9dc7` |

## Reproduce

Run from `apps/client_flutter`. `--no-pub` preserves the locked dependency resolution. Replace the CJK font path on a non-Windows machine.

```powershell
flutter test --no-pub evidence/agent-skeleton/baseline_ui_capture_test.dart `
  --dart-define=CAPTURE_MODE=after `
  --dart-define=CAPTURE_DIR=evidence/agent-skeleton `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=build/unit_test_assets/fonts/MaterialIcons-Regular.otf

flutter test --no-pub evidence/agent-skeleton/agent_timeline_capture_test.dart `
  --dart-define=CAPTURE_MODE=after `
  --dart-define=CAPTURE_DIR=evidence/agent-skeleton `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=build/unit_test_assets/fonts/MaterialIcons-Regular.otf

flutter test --no-pub evidence/agent-skeleton/switch_center_capture_test.dart `
  --dart-define=CAPTURE_MODE=after `
  --dart-define=CAPTURE_DIR=evidence/agent-skeleton `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=build/unit_test_assets/fonts/MaterialIcons-Regular.otf
```

To reproduce Before, check out `f15709d` in a separate clean worktree, add only `baseline_ui_capture_test.dart` (or apply the ticket diff restricted to that evidence file), and run the first command with `CAPTURE_MODE=before`. Do not overwrite the checked-in Before images with an After build.

## Known evidence limits

- No physical Android device/emulator, real provider, real tool execution or live host SSE integration was exercised.
- The approval-card screenshot uses a deterministic fixed clock so the request is pending at capture time; expiry behavior is covered by a separate widget test.
- The host currently exposes no `POST /steer` route or run-discovery-by-conversation route in the inspected revision. Those integration gaps are called out in `P1-CLIENT.md`; the screenshots do not claim those paths work in production.
