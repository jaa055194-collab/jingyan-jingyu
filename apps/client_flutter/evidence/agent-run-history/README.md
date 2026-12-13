# P4-h1 Agent run history — before/after UI evidence

These are **real Flutter widget renders** (`RenderRepaintBoundary.toImage` →
PNG inside `flutter test`), not mockups, not an Android device/emulator test and
not a live-host/model end-to-end run. The API boundary in every capture is a
deterministic in-test fake.

## Revisions and scope

- **Before**: this checkout with no production edit applied. `before/switch-center.png`
  was rendered from `switch_center_capture_test.dart` while that file still used
  only APIs that existed before this ticket.
- **After**: the same checkout with this ticket's uncommitted `apps/client_flutter/**`
  working-tree diff. No commit, push, branch or git-config change was made.
- The route itself did not exist before this ticket, so there is no honest
  old-route screenshot: the switch-center pair below is the entry-point gate
  evidence, and the list/detail images are **after-only supplementary captures**,
  not paired claims.

## Fixed conditions

| Condition | Value |
|---|---|
| Viewport | 390 × 844 logical pixels |
| Device pixel ratio | 1.0 |
| Theme | `buildAppTheme(Brightness.light)` |
| Capture text font | SimHei loaded as `CaptureCJK`, plus Ahem/Roboto replacement for the headless renderer |
| Icons | `build/unit_test_assets/fonts/MaterialIcons-Regular.otf` |
| Runtime | Windows, Flutter 3.50.0, Dart 3.14.0 |
| Switch-center scenario | One AI profile `ai-1` / 小鲸, host policy v1 default-off snapshot (revision 1) |
| History scenario | Three rows for `ai-1` / `direct-1`, newest first: `run-3` running (1 tool), `run-2` failed with `host_restart` (3 tools), `run-1` completed with `msg-1` (2 tools) |

## Paired evidence

| Scenario | Before | After | What is fixed / expected |
|---|---|---|---|
| Agent switch center, default-off top | `before/switch-center.png` | `after/switch-center.png` | Same policy snapshot, profile, viewport, DPR and theme. The only difference is the new `Agent 运行历史` entry above the master switch. |

After-only supplementary captures:

- `after/history-list.png`: populated, newest-first list; each row shows status,
  local start time, tools-executed count and the conversation id. The caption
  reflects the `aiId` narrowing the entry passes.
- `after/history-empty.png`: host page with zero rows.
- `after/history-error.png`: failed read with the retry action; no stale rows.
- `after/history-detail-failed.png`: detail of a finished run — metadata only,
  including the host error code, and the note that this view does not replay
  events.
- `after/history-detail-running.png`: detail of a still-active run, scrolled to
  the reused `AgentRunTimeline`; the run started, one model text step, one
  `tool_requested` and a pending write approval card rendered by the existing
  `AgentApprovalCard`.

## SHA-256 and byte sizes

| File | Bytes | SHA-256 |
|---|---:|---|
| `before/switch-center.png` | 19044 | `5bf187a9b24408c734d8008ead225cbdb4621713bc3fb3f421e24b50049bde31` |
| `after/switch-center.png` | 23162 | `c04ccc971f9c706809d2e24e8d762211109a144816d48c3919f4b25f66db307e` |
| `after/history-list.png` | 21981 | `5500a812292f58e48ce40786fb084fb4eea4a3f914c9ba312b40f57d79498fd0` |
| `after/history-empty.png` | 17684 | `1dd2085a88bc1f7b1d8241a6edb8a912ccfe71adb09b904c1744c3c7d43e42f2` |
| `after/history-error.png` | 13692 | `4c1fb3c0902ab5fd6c01d6555c512f6d90b519c1a14dd7decc3bbe62e4aaf482` |
| `after/history-detail-failed.png` | 25007 | `48a16f8a925fbb85247b26c9d5e828bcae4906ea29c7223b76883da70b0422b8` |
| `after/history-detail-running.png` | 47078 | `010d8a800c32bf025955f379a45b57fe1a20e7ada3a0a905d39a338de96d7228` |

The `before` hash equals the checked-in `evidence/agent-skeleton/after/switch-center-off.png`
hash: the same default-off scenario rendered by the same technique reproduces
byte-identically, so the baseline is not a different build or theme.

## Reproduce

Run from `apps/client_flutter`. `--no-pub` preserves the locked dependency
resolution. Replace the CJK font path on a non-Windows machine.

```powershell
flutter test --no-pub evidence/agent-run-history/run_history_capture_test.dart `
  --dart-define=CAPTURE_MODE=after `
  --dart-define=CAPTURE_DIR=evidence/agent-run-history `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=build/unit_test_assets/fonts/MaterialIcons-Regular.otf
```

To reproduce `before/switch-center.png`, run `switch_center_capture_test.dart`
with `CAPTURE_MODE=before` on a checkout **without** this ticket's production
change. That harness is baseline-safe, but on the after tree it would render the
new entry (disabled, no history API) — do not overwrite the checked-in `before`
image with an after build.

## Known evidence limits

- No physical device/emulator, provider, tool execution or live host HTTP/SSE
  call was exercised; the history rows, run state and events come from an
  in-test fake implementing the same client interfaces.
- The pending approval card in `history-detail-running.png` uses a far-future
  expiry so it stays decidable at capture time; expiry behaviour is covered by
  the existing approval-card tests.
- Row times are rendered in the capture machine's local zone (UTC+8 here), so a
  different host timezone changes the visible clock text, not the layout.
- A run that had already finished when it was opened shows metadata only: this
  view deliberately does not reconstruct an event log it never received.
