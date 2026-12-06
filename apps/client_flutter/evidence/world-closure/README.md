# 3D world closure — Before / After evidence

## Revision and capture conditions

- **Before:** clean `origin/main` revision `d9ceca7` (after PR #257/#258/#259). The baseline worktree contains only the uncommitted capture-driver/query forwarding needed to run the identical scenario; application sources are unchanged.
- **After:** `agent/world-closure-c5095eaec3cc` on the same base. The PR description identifies the final committed head.
- Both 3D captures: **390 × 844 px, DPR 1, light theme**, actual Three.js page served from each revision with `?demo=1&street=1`, headless Edge + SwiftShader, 6000 ms virtual-time budget. All data are synthetic. The After image includes the labelled synthetic resident `散步的小鲸` on the public road.
- Both Flutter sheet captures: **390 × 844 logical px, DPR 1, light theme**, actual production `Street3DScreen` with an injected synthetic read-only source. The same friend-villa tap is sent on each revision. Before has no visit sheet; After shows the real `拜访 阿青` bottom sheet. Because this capture source is read-only and has no live host journey capability, the displayed button is intentionally disabled; the enabled callback/graph path is covered by `street3d_screen_test.dart`. No live host, credentials, private data, image retouching or mockup is used.

The synthetic renderer fixture is **not** proof of host movement, friendship checks or visit admission. Those behaviors are covered by host Dart tests. These captures are not Android-device or FPS evidence.

## Images

| Scenario | Before (`d9ceca7`) | After (this branch) |
|---|---|---|
| Public street coordinate space | ![Before street](before-street-d9ceca7.png) | ![After street](after-street-working.png) |
| Friend-villa tap / visit sheet | ![Before visit tap](before-visit-sheet.png) | ![After visit sheet](after-visit-sheet.png) |

## Reproduction

Three.js, from `packages/jingyu_street3d_web` on each revision:

```powershell
$env:STREET3D_STREET='1'
$env:BUDGET_MS='6000'
node scripts/smoke.mjs <absolute-output.png> 390 844
node --test test_node/
```

Flutter sheet, from `apps/client_flutter` on each revision, with the same `world_visit_capture_test.dart` driver:

```powershell
$env:CAPTURE_PHASE='before' # or after
$env:CAPTURE_DIR=<absolute-evidence-dir>
$env:CAPTURE_CJK_FONT='C:\Windows\Fonts\simhei.ttf'
$env:CAPTURE_ICON_FONT=<Flutter-SDK>\bin\cache\artifacts\material_fonts\MaterialIcons-Regular.otf
flutter test --no-pub evidence/world-closure/world_visit_capture_test.dart
```

## Limitations

- Journey cursor/current state is process-local. Restart loses the active journey; durable presence remains.
- No autonomous friend visits, LLM destination decisions, indoor invitation UI, SQLite migration, real-device run, or 30 fps claim is included.
- The friend sheet capture proves the actual control and layout only. The callback/graph behavior is asserted separately by `street3d_screen_test.dart` and the host HTTP tests.
