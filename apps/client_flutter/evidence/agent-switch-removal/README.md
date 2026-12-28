# Settings legacy Agent switch removal — real-render evidence

- Baseline: `a7e523f3296e69cf8deb2fedb36985f88c530fa6` (`origin/main`, short `a7e523f32`)
- After: `8b6bf351eba4788d90990377376e04f52234ad62` (implementation commit on this branch)
- Flutter: `3.50.0` stable
- Viewport/theme: `390x844`, DPR `1`, `buildAppTheme(Brightness.light)`
- Scenario: real `SettingsScreen` + real in-memory `PluginController`; legacy
  capability state is default-off; the `插件` header is pinned at y=`260`
- Capture: `RenderRepaintBoundary.toImage(pixelRatio: 1)` (not a mockup)

## Images

| Stage | File | SHA-256 |
|---|---|---|
| Before | `before/settings-plugins-a7e523f32.png` | `dfefddea8e44e49a9611baea183cf0a91350d09db10cbf69ce4ef9d58060a45a` |
| After | `after/settings-plugins-after.png` | `d3d2cd3f20b46208cb039fa6a7fc1f74d0972e12ed1c08851f51dfe409777ef7` |

The before image shows the obsolete `Agent 能力` switch. The after image shows
that switch removed and the read-only `Agent 历史与用量` entry available in its
place. `插件管理` and `私有市场` remain present.

## Commands

Run from `apps/client_flutter`:

```powershell
flutter test --no-pub evidence/agent-switch-removal/capture_settings_plugins_test.dart `
  --dart-define=CAPTURE_STAGE=before `
  --dart-define=CAPTURE_DIR=evidence/agent-switch-removal `
  --dart-define=CAPTURE_NAME=settings-plugins-a7e523f32.png `
  --dart-define=CAPTURE_CJK_FONT=C:/Windows/Fonts/simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=build/unit_test_assets/fonts/MaterialIcons-Regular.otf `
  --reporter expanded

flutter test --no-pub evidence/agent-switch-removal/capture_settings_plugins_test.dart `
  --dart-define=CAPTURE_STAGE=after `
  --dart-define=CAPTURE_DIR=evidence/agent-switch-removal `
  --dart-define=CAPTURE_NAME=settings-plugins-after.png `
  --dart-define=CAPTURE_CJK_FONT=C:/Windows/Fonts/simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=build/unit_test_assets/fonts/MaterialIcons-Regular.otf `
  --reporter expanded
```

For the before capture, the two owned production files matched the baseline
commit (`git diff --quiet HEAD -- <owned files>`). The after capture used the
same unchanged capture test and arguments except stage/file name.
