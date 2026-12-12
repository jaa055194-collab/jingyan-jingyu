# P3 write capability switches — Before/After evidence

## Revisions and scope

- **Before**: `e58ba7cb32b36c37a901b63e1101ec104830ce80` (`e58ba7c`, PR #350 head).
  Captured before any production edit in this ticket; at capture time the only
  change in the tree was the new untracked harness below
  (`git status` showed `apps/client_flutter/evidence/agent-p3-switches/` only).
  This is the honest baseline for the same screen, scenario and scroll anchor.
- **After**: `11a58de3d302a6bd1c4bd9d31c22e3e3be04a1c7` (`11a58de`) — the local
  implementation commit on `agent/p3c/agent-p0-fb77c5b49c63` (no push, no PR).
  The After capture was taken on that exact tree before it was committed; this
  README is the only file added by the documentation commit that follows it.
- **Harness**: `switch_center_p3_capture_test.dart`
  (SHA-256 `3c6aeddaf39b2fef6e0cb51b4cd68eda625bc15bfae0e1adae1a49850ee68cf3`)
  is byte-identical for both runs and imports only APIs that existed at
  `e58ba7c`. It drives the real `AgentApiClient` through a fixture connection
  and asserts that the fixture answered the exact projection the client asked
  for: 12 keys for the plain GET, 21 for `caps=additive`, 24 for
  `caps=additive-write`.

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
| Scenario | One AI profile `ai-1` / 小鲸; policy fixture is host policy v1 with the master switch and private chat enabled, `appReadConversations`/`appReadMessages` and `appWriteMessage`/`appWriteSchedule` armed in the stored policy, `appWriteMoment` off |
| Scroll | `scrollUntilVisible(agent-parallel-subagents)` then `Scrollable.ensureVisible(..., alignment: 1)` for the write shot |

The fixture is a P3 host: it answers the plain GET with the closed v1
projection of the stored policy (12 capability keys), a `?caps=additive` GET
with the same policy plus the nine additive read keys (21), and a
`?caps=additive-write` GET with all 24 keys. The base client never sends the
write opt-in, so the Before run renders the same stored state through the
projection that client can ask for; the After run renders it through the write
projection.

## Paired evidence

| Scenario | Before | After | What is fixed / expected |
|---|---|---|---|
| Switch center, master off | `before/switch-center-off.png` | `after/switch-center-off.png` | Same model, viewport, theme and state. Byte-identical: the master gate hides every section, so the write rows cannot appear. |
| Switch center, master on, top | `before/switch-center-on.png` | `after/switch-center-on.png` | Same fixtures, theme and scroll origin. Byte-identical: the visible surface is the L0/L1/scenario/capability head, and the new write rows sit far enough below it not to shift this viewport. |
| Switch center, capability-group tail | `before/switch-center-write.png` | `after/switch-center-write.png` | Same scroll command anchored on the permanently-off subagents row. Before ends the group at 人设读取 / `read_persona`; After inserts the three P3 write families directly above that anchor — 消息发送 / `send_message` (on), 定时消息创建 / `create_scheduled_message` (on), 动态发布 / `publish_moment` (off) — exactly as the fixture stores them. The taller After list starts higher in the group because the anchor row is kept at the bottom edge. |

The Before capture cannot show the new controls: they do not exist at
`e58ba7c`. It is the honest baseline for the same screen, scenario and scroll
anchor.

## SHA-256 and byte sizes

| File | Bytes | SHA-256 |
|---|---:|---|
| `before/switch-center-off.png` | 19044 | `5bf187a9b24408c734d8008ead225cbdb4621713bc3fb3f421e24b50049bde31` |
| `after/switch-center-off.png` | 19044 | `5bf187a9b24408c734d8008ead225cbdb4621713bc3fb3f421e24b50049bde31` |
| `before/switch-center-on.png` | 45330 | `c2198c5ff10b91e83d31d16579a68f18b53a5f93af16a7015dc15da1503efb59` |
| `after/switch-center-on.png` | 45330 | `c2198c5ff10b91e83d31d16579a68f18b53a5f93af16a7015dc15da1503efb59` |
| `before/switch-center-write.png` | 47878 | `d812253800b93e94e79cbe6d20d6b939b7fc7ce2ec271ee6453f537ae18fe13d` |
| `after/switch-center-write.png` | 48261 | `524e7e9ccf2e93dd1d8a6dac27e3c7ea8480ab3c6c22982e5462eb8ff7416069` |

The two `off` and two `on` files are byte-identical pairs, which is the
expected result: the master gate and the screen head do not depend on the
write families. Only the scrolled tail grows the three write rows (47878 →
48261 bytes).

### Cross-validation against the P2 evidence set

- `before/switch-center-off.png` and `before/switch-center-on.png` are
  byte-identical to `evidence/agent-p2-switches/after/switch-center-off.png`
  and `after/switch-center-on.png`. The base `e58ba7c` already ships the P2
  `caps=additive` client, so the Before baseline renders the same 21-key
  projection as the P2 After evidence.
- `before/switch-center-write.png` is byte-identical to
  `evidence/agent-p2-switches/after/switch-center-families.png`
  (`d8122538…`), which is the same capability-group tail with the P2 read
  families and the same subagents anchor.
- The existing `agent-p2-switches` and `agent-skeleton` evidence directories
  were not touched, overwritten or re-run.

## Reproduce

Run from `apps/client_flutter`. `--no-pub` preserves the locked dependency
resolution. Replace the CJK font path on a non-Windows machine.

```powershell
flutter test --no-pub evidence/agent-p3-switches/switch_center_p3_capture_test.dart `
  --dart-define=CAPTURE_MODE=after `
  --dart-define=CAPTURE_DIR=evidence/agent-p3-switches `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=build/unit_test_assets/fonts/MaterialIcons-Regular.otf
```

Run the same command with `--dart-define=CAPTURE_MODE=before` **on the clean
base before implementing**; against an implemented tree the new client asks
for `caps=additive-write` first, so it would capture the After state. Do not
overwrite the checked-in Before images with an After build.

## Known evidence limits

- No physical Android device/emulator, real provider, real tool execution or
  live host SSE integration was exercised. The host contract is proven by
  `apps/host/test/agent_policy_routes_write_test.dart` and
  `apps/host/test/agent_write_policy_test.dart`, not by these renders.
- The capture taps no save action, so the 24-key PUT body, the CAS behaviour
  and the never-downgrade-PUT rule are covered by the client and host tests
  (`apps/client_flutter/test/agent_api_client_test.dart`,
  `apps/client_flutter/test/agent_policy_model_test.dart`,
  `apps/client_flutter/test/agent_switch_center_test.dart`).
- The write rows are rendered only when the host projected the 24-key
  document; v1 and 21-key snapshots hide them (covered by the switch-center
  and model tests, not by a screenshot).
- The capture images prove the switch surface only. They intentionally do not
  exercise or depict the approval card, which was left unchanged: adding
  write-payload text there is a separate privacy decision.
- The pre-existing P1 grant list still contains the synthetic aliases
  `memory_read` / `app_read` / `app_write` / `external_mcp`; only the new
  family switches use real host tool ids.
