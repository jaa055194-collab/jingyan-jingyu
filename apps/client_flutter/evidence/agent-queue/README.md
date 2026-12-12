# Agent global run queue — Before/After evidence

## Revisions and scope

- **Before**: `e7f89929bc02a7716963c6bbfd9eb11383659885` (`e7f8992`, this branch's base =
  `origin/main`), captured before any production edit. At capture time only the harness below
  and the two client test files existed in the tree; `apps/client_flutter/lib` was byte-identical
  to the base.
- **After**: `bc188097a0cf127783a59bb6fa68954ec388e5e4` (`bc18809`, the implementation commit of
  this ticket). The After capture was taken on that commit's tree and re-run once on it: the
  re-run reproduced the byte size and SHA-256 below exactly. This README and the images are
  committed in a follow-up commit that changes no production file.
- **Harness**: `agent_queue_capture_test.dart`
  (SHA-256 `247f04686808e61feef487c69841a3924f5289c92f5e59c015ee2e9b70d64ec7`, 5960 bytes) is
  byte-identical for both runs and imports only APIs that already exist at `e7f8992`. It drives
  the real `AgentRunController` + `AgentRunTimeline` through an `AgentRunsApi` fixture that
  answers `getRun` with the ordinary wire JSON of a queued run (`status: queued`,
  `queuePosition: 1`).

These are **real Flutter widget renders**, not mockups. They are not an Android-emulator/device
test and they do not prove a live host/model/tool run.

## Fixed conditions

| Condition | Value |
|---|---|
| Viewport | 390 × 844 logical pixels |
| Device pixel ratio | 1.0 |
| Theme | `buildAppTheme(Brightness.light)` |
| Capture text font | SimHei loaded as `CaptureCJK`, plus Ahem/Roboto replacement for the headless renderer |
| Icons | `build/unit_test_assets/fonts/MaterialIcons-Regular.otf` |
| Runtime | Windows, Flutter 3.50.0 |
| Scenario | The owner's second Agent request arrives while the first run is still active, so the host reports the second run as `queued` with queue position 1 |

## Paired evidence

| Scenario | Before | After | What is fixed / expected |
|---|---|---|---|
| Run timeline of the second (queued) run | `before/run-timeline-queued.png` | `after/run-timeline-queued.png` | Same fixture, viewport, theme and widget. Before: the baseline model has no `queued` status, so the wire state fails strict parsing and the timeline shows 正在连接 plus 「无法读取 Agent 运行状态；请稍后重试。」, with no cancel action. After: the status line shows 「任务正在排队中（第 1 位）」, the existing 取消运行 action stays available and nothing else changes. |

The Before capture cannot show a queue position: the baseline client has no `queued` state. It
is the honest baseline for the same screen, scenario and fixture.

## SHA-256 and byte sizes

| File | Bytes | SHA-256 |
|---|---:|---|
| `agent_queue_capture_test.dart` | 5960 | `247f04686808e61feef487c69841a3924f5289c92f5e59c015ee2e9b70d64ec7` |
| `before/run-timeline-queued.png` | 13964 | `1da31c5f5e339ba7ac685e35bcf0e0c05354c4b1f14288f48d64d56c478347ec` |
| `after/run-timeline-queued.png` | 15286 | `ca485c81949529fed32d334ef8162a66c72e2c12e84fe649b0206044c4ccf03c` |

## Reproduce

Run from `apps/client_flutter`. `--no-pub` preserves the locked dependency
resolution. Replace the CJK font path on a non-Windows machine.

```powershell
flutter test --no-pub evidence/agent-queue/agent_queue_capture_test.dart `
  --dart-define=CAPTURE_MODE=before `
  --dart-define=CAPTURE_DIR=evidence/agent-queue `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=build/unit_test_assets/fonts/MaterialIcons-Regular.otf
```

Run the same command with `--dart-define=CAPTURE_MODE=after` against the implemented
commit. Do not overwrite the checked-in Before image with an After build.

## Known evidence limits

- No physical Android device/emulator, real provider, real tool execution or live host SSE
  integration was exercised. The host queue contract is proven by
  `apps/host/test/agent_queue_test.dart` (queueing, arrival order, slot held during approval,
  cancel of a queued run, restart semantics, slot release on every terminal path, length guard,
  per-AI model binding, content-free events and audit), not by these renders.
- The capture uses a fixture `AgentRunsApi`; the position text for positions other than 1 is
  covered by `test/agent_run_timeline_test.dart` and `test/agent_run_controller_test.dart`.
- The queue position is the one carried by the `run_queued` event or the run-state read; when an
  earlier queued run leaves the queue no new `run_queued` event is emitted, so a watcher sees the
  new position on its next run-state read.
- The steering input stays enabled while a run is queued (the run is not terminal); no new
  queued-specific steering behaviour was introduced.
