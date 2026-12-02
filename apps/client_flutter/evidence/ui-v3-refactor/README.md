# UI v3 refactor evidence (ticket ui-v3-refactor-296fcca8be1f)

Harness renders of the real Flutter client widgets, captured with
`flutter test` (device pixel ratio 1, light and dark themes, 390x844 phone and
1280x960 wide). They are not native-window captures, and no live host or real
personal data is involved: the models are fakes and every image in the
screenshots is an embedded synthetic PNG.

## What was captured

| Scenario | Before (baseline `d2585e5`) | After (this branch) |
| --- | --- | --- |
| `conversations` | old shell, deep-sea palette | v3 misty-green palette, AI tab in the dock/rail |
| `chat` | image message is an icon+label button; blue bubbles | inline image thumbnail; pine/ember v3 palette |
| `image-open` | image opens in the old AlertDialog viewer | full-screen viewer route |
| `settings` | old flat Settings list with the 我的 AI section | grouped Settings page (账户/外观/隐私/创作/记忆/插件/通用/开发者) |
| `dialog` | long attachment-consent AlertDialog stretches toward the window width | app-wide dialog constraints keep a readable measure |
| `ai-directory` (Before) vs `ai-tab` (After) | old 设置 → 选择 AI directory page | new AI 分页 with 形象预览 and per-AI 设置/私聊 entries |
| `profile` (After) | old account card in Settings (no profile page) | new personal page with avatar, name, signature and local-only note |

## How the Before/After images were produced

- **Before**: a detached worktree at baseline `d2585e5` with the same capture
  harness staged into `evidence/ui-v3-refactor/`; the harness only uses
  `WhaleChatApp`, the `ShellViewModel` data classes and `TestShellModel`, so
  the identical scenarios compile on both sides. The AI-directory page is
  captured by the baseline-only driver `ui_v3_before_extra_capture_test.dart`.
- **After**: the branch with the same harness plus
  `ui_v3_refactor_new_capture_test.dart` for the new AI tab and profile page.
- Command shape (Windows):
  `flutter test --no-pub evidence/ui-v3-refactor/ui_v3_refactor_capture_test.dart`
  with `CAPTURE_OUT`, `CAPTURE_SCENARIO`, `CAPTURE_SIZE`, `CAPTURE_THEME` in the
  environment.

## Limitations

- These are Flutter test-harness renders of production widgets, not
  screenshots of a physical Android device; real-device acceptance is
  separate.
- The harness renders with Microsoft YaHei substituted for every text family.
  A few Material typographic roles that hard-code the bundled Roboto family
  render CJK as boxes in the harness (for example the image dialog title in
  the Before capture); the real Android build uses the system Chinese font.
- No live host, account, or private message content is shown; account ids are
  synthetic (`account-a`, `ai-xiaojing`).
