# Chat/session fix evidence

Synthetic regression fixture only; no Feishu screenshots or private conversation content are included.

Both images use a 390×844 viewport, light theme, `Microsoft YaHei`, the same authenticated own-AI route, and the same `inactive` → `resumed` lifecycle sequence. The Windows fixture cannot read the Android-only vault, so the retained chat shows its existing local-vault notice; this does not affect the session-validity assertion.

- `before.png`: production baseline `main@26bb54358ffc47145dee4781634ace452406527c`, with only the original route predicate restored for the capture.
- `after.png`: ticket branch with the route fix; the exact head SHA is recorded in the PR description.

Capture from `apps/client_flutter`:

```powershell
flutter test test/runtime_own_ai_direct_test.dart `
  --name 'private AI chat survives lifecycle epoch refresh and directory reload' `
  --dart-define=CAPTURE_PRIVATE_AI_SESSION=true `
  --update-goldens --timeout 120s
```

The test writes `test/goldens/private-ai-lifecycle.png`. The baseline run restores only the original route predicate temporarily and is expected to fail the no-expired-session assertion after producing the image. The fixed run must pass.
