# P2 additive capability switches — Before/After evidence

## Revisions and scope

- **Before**: `92c0f0c7451c9c34a6212bf9d18cbbabfbab069d` (`92c0f0c`), captured before any
  production edit in this ticket; the only file present in the tree at capture time
  was the baseline-safe harness below. This PR's base is
  `fb3691b44d70d2313c1fbc42c1a330bc02281b5e`, and the client tree at `92c0f0c` is
  byte-identical to that base (`git diff 92c0f0c fb3691b -- apps/client_flutter` is
  empty), so these images are the honest baseline for this PR.
- **After**: captured on `a9661c6520622c4588ff0dc240f66c6a06341a90` and re-captured on
  this PR's head (host opt-in wire extension plus the client model, API and
  switch-center rows). The client tree is byte-identical between `a9661c6` and this
  PR's head (`git diff a9661c6 <head> -- apps/client_flutter` is empty), and the re-run
  on the head reproduced all three hashes below exactly. No PR and no push were made at
  capture time.
- **Harness**: `switch_center_p2_capture_test.dart`
  (SHA-256 `6e9b2d9c28c6d43523848d60a4b941a709ce73d74a7f80244dcc1ac8a44607fa`) is
  byte-identical for both runs and imports only APIs that already existed at
  `92c0f0c`. It drives the real `AgentApiClient` through a fixture connection and
  asserts the projection the client asked for: no query at the baseline (12
  capability keys), exactly `caps=additive` after the change (21 keys).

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
| Scenario | One AI profile `ai-1` / 小鲸; policy fixture is host policy v1 with the master switch and private chat enabled, `appReadConversations` and `appReadMessages` armed in the stored policy |
| Scroll | `scrollUntilVisible(agent-parallel-subagents)` then `Scrollable.ensureVisible(..., alignment: 1)` for the family shot |

The fixture answers the plain GET with the closed v1 projection of that policy and
answers a `?caps=additive` GET with the same policy plus the nine additive keys, so
both runs render the same stored state through the projection each client asks for.

## Paired evidence

| Scenario | Before | After | What is fixed / expected |
|---|---|---|---|
| Switch center, master off | `before/switch-center-off.png` | `after/switch-center-off.png` | Same model, viewport, theme and state. The two PNGs are byte-identical (same SHA-256): the master gate hides every section. |
| Switch center, master on, top | `before/switch-center-on.png` | `after/switch-center-on.png` | Same fixtures and scroll origin. The visible surface is the same L0/L1/scenario/capability head; the 8 differing pixels are anti-aliasing noise of ±1 per channel inside the capability card edge (see below). |
| Switch center, capability-group tail | `before/switch-center-families.png` | `after/switch-center-families.png` | Same scroll command anchored on the permanently-off subagents row. Before ends the group at `外部 MCP`; After inserts the nine additive families directly above the subagents row, labelled with their real host tool ids, with `list_conversations` and `read_messages` armed exactly as the fixture stores them. |

The Before capture cannot show the new controls: they do not exist at `92c0f0c`.
It is the honest baseline for the same screen, scenario and scroll anchor.

## SHA-256 and byte sizes

| File | Bytes | SHA-256 |
|---|---:|---|
| `before/switch-center-off.png` | 19044 | `5bf187a9b24408c734d8008ead225cbdb4621713bc3fb3f421e24b50049bde31` |
| `after/switch-center-off.png` | 19044 | `5bf187a9b24408c734d8008ead225cbdb4621713bc3fb3f421e24b50049bde31` |
| `before/switch-center-on.png` | 45337 | `4344a3eadaf1d374126fb9aee5d6df3578ef2c89386625bbb0a6d5895398a7ad` |
| `after/switch-center-on.png` | 45330 | `c2198c5ff10b91e83d31d16579a68f18b53a5f93af16a7015dc15da1503efb59` |
| `before/switch-center-families.png` | 49120 | `a3e75dfe5b50756f0510f2e3d82b53e1b1cd4819fe149e6fc6f37f2d7c2e063f` |
| `after/switch-center-families.png` | 47878 | `d812253800b93e94e79cbe6d20d6b939b7fc7ce2ec271ee6453f537ae18fe13d` |

`before/switch-center-off.png` and `before/switch-center-on.png` are byte-identical
to the archived P1 captures `evidence/agent-skeleton/after/switch-center-off.png` and
`after/switch-center-on.png`, which cross-validates the baseline render against the
existing evidence set. The Before capture was re-run once and reproduced all three
hashes exactly.

### Pixel delta of the `on` pair

`before` and `after` `switch-center-on.png` differ in exactly 8 pixels inside
bounding box (16, 710)–(374, 733), each by ±1 in the R, G and B channels (for
example `(368, 710)` `245,248,243` → `246,249,244`). No widget, label, switch state
or scroll offset differs; the delta is card-edge anti-aliasing caused by the taller
After list. The `off` pair has zero differing pixels.

## Reproduce

Run from `apps/client_flutter`. `--no-pub` preserves the locked dependency
resolution. Replace the CJK font path on a non-Windows machine.

```powershell
flutter test --no-pub evidence/agent-p2-switches/switch_center_p2_capture_test.dart `
  --dart-define=CAPTURE_MODE=before `
  --dart-define=CAPTURE_DIR=evidence/agent-p2-switches `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=build/unit_test_assets/fonts/MaterialIcons-Regular.otf
```

Run the same command with `--dart-define=CAPTURE_MODE=after` against the implemented
branch. Do not overwrite the checked-in Before images with an After build.

## Known evidence limits

- No physical Android device/emulator, real provider, real tool execution or live
  host SSE integration was exercised. The host contract is proven by the host route
  tests (`apps/host/test/agent_policy_routes_extended_test.dart`), not by these
  renders.
- The capture taps no save action, so the extended PUT body and its CAS behaviour are
  covered by the client and host tests rather than by a screenshot.
- The family rows are rendered only when the host projected the additive keys; the
  old-host fallback (controls hidden, legacy body kept) is covered by
  `test/agent_api_client_test.dart` and `test/agent_switch_center_test.dart`.
- The pre-existing P1 grant list still contains the synthetic aliases
  `memory_read` / `app_read` / `app_write` / `external_mcp`; only the new family
  switches use real host tool ids.
