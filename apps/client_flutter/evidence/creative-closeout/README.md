# Creative closeout — real Before/After headless Flutter evidence (2026-12-02)

Scope: `lib/features/creative/creative_screen.dart` and `creative_report_detail.dart` only —
manual retry wrapped in `JyPressable`, outer refresh pressable disabled while unbound/loading,
already-specified `JyEntrance` staggering of report-detail sections, honest radio copy
(host offline flag vs. this client's lack of audio download/cache/playback), and the
deterministic CR-03 annual detail 「最高频话题」 (maximum `commonTopics` count, host order
breaks ties). Read-only behavior, session invalidation and no-automatic-retry are unchanged.
No host code, ShareCard, PNG layout or other pages were touched. The PR commit contains only these closeout artifacts and the evidence described here.

## Revision identity

| Side | Identity |
|---|---|
| Before | Latest main **`78a1d77e6fe44d5ac72efce5927df01a6ef1a9e8`** merge (PR #217). Captured in a clean detached worktree at that exact revision; the creative page source is unchanged from `e966002c51accfdfedf500bba37a123e746ed290`, and captures ran before any production edit. |
| After | Same base plus this closeout commit, identified by source SHA-256 below; the final PR identifies the committed revision. |
| `creative_screen.dart` (After) | `D586B346BE71CA76807D5623E98A16BDD4FD1F74DF8B1F825B4E794E707FA16A` |
| `creative_report_detail.dart` (After) | `C57A42276CD131B50A10AD0AD3A17AF28DA35352AA2DB05B98BB0EB4A75F5915` |
| Capture driver | `creative_closeout_capture_test.dart`, SHA-256 `AFA1DAFE1205A7D6E725066FD3A50AF63F0F55315A01819B9EB602188DD327D1` |

Toolchain: Flutter 3.50.0 (framework `ab2912035e`), Dart 3.14.0, Windows.
Viewport for **every** capture: **390 × 844 logical pixels, DPR 1, light theme** — PNGs are
390 × 844 pixels. Both Before and After sets were regenerated on 2026-12-02 from the final
baseline and source revisions.

## Method

Real headless Flutter widget captures of the **production `CreativeScreen`** with injected
loaders (the same honest stand-in the unit tests use — no host connection, no mockup, no
generated or retouched pixels). A `RepaintBoundary` render object is read with `toImage()`
and written as PNG; the driver asserts `takeException() == null` and the exact 390×844 size
before writing each file. SimHei is loaded under the `Ahem`/`Roboto` test families and the
SDK MaterialIcons font under `MaterialIcons`, so glyphs are real, not tofu.

Reproduce (from `apps/client_flutter`, `CAPTURE_PHASE=before|after`):

```powershell
flutter test --no-pub --reporter expanded evidence/creative-closeout/creative_closeout_capture_test.dart `
  --dart-define=CAPTURE_DIR=<absolute evidence/creative-closeout dir> `
  --dart-define=CAPTURE_PHASE=after `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=<Flutter SDK>\bin\cache\artifacts\material_fonts\MaterialIcons-Regular.otf
```

## Scenes and PNG SHA-256

| Scene | Before (`78a1d77` main) | After (this closeout) |
|---|---|---|
| Content list (weekly/annual/missed/deferred + 2 radio episodes) | `81DBC1024E612250427AF18CC8A15A8AF982140269D2F53BFC73ADE8CD221993` | `95783B7E9CBBABD438C7949C25F53FBB7B37658F590742D42BBD502935CF9403` |
| Weekly detail expanded | `380FBFAAEA810EFDD5C5DD737B19B124D8386372AFDC644890ABC3B5685D9471` | `380FBFAAEA810EFDD5C5DD737B19B124D8386372AFDC644890ABC3B5685D9471` (identical: settled layout unchanged) |
| Annual detail expanded | `F376306DF04DEDE5134F47F8AFD945A808824EBDE7BD0799E7C177A3702174A7` | `506701DFDB5F109356F4D9FBDADBB64776CE2D5BE89BB9F25C01799D5382CFCD` (adds 最高频话题 / 旅行（3 次）) |
| Failed state + manual retry | `B5A5FD5CC8BBE4353C41DDA7F042E12C800606B7727DDABC296B6EC6950D4FF9` | `B5A5FD5CC8BBE4353C41DDA7F042E12C800606B7727DDABC296B6EC6950D4FF9` (identical: JyPressable wrap changes feedback, not the settled frame) |
| Reduced-motion list | `81DBC1024E612250427AF18CC8A15A8AF982140269D2F53BFC73ADE8CD221993` | `95783B7E9CBBABD438C7949C25F53FBB7B37658F590742D42BBD502935CF9403` (each equals its own settled list: entrance skipped, content fully visible) |
| 2.0x large-text list | `B4CA0EF808FE5A2622D3F3CB094FBDFE4CBF3DF39CEA736EAC912543A68B89B8` | `B4CA0EF808FE5A2622D3F3CB094FBDFE4CBF3DF39CEA736EAC912543A68B89B8` (identical: changed radio rows are below the fold at 2.0x) |
| 2.0x large-text radio rows (scrolled) | `981411176E0950B57E60D0C300A79A56A7A303EB0F81D28B5C47DCE49CA0ABED` (old two-line host claim) | `9EADBC22F4E94C4B42879E00DAD7BF89835EBF991FB4B42F28D79A6FAFCB7721` (adds explicit no-client-audio statement without overflow) |

Before/after list pair: the radio subtitle changes from the misleading
「音色 voice-1 · 可离线播放 / 在线播放」 to the honest three-line
「音色 voice-1 · 宿主标记：可离线播放/在线播放」 + 「本端不提供音频下载、缓存或播放。」 + script.

## Test evidence (same checkout)

- Baseline at `78a1d77`: `flutter test --no-pub test/creative_screen_test.dart test/shell_creative_wiring_test.dart test/honest_copy_test.dart test/jy_interaction_test.dart test/creative_api_test.dart` → **51/51 passed**.
- TDD red (before production edits): `test/creative_closeout_interaction_test.dart` → **6 failed for the missing behavior** (honest radio copy, retry JyPressable ancestor, refresh pressable enabled while unbound and while loading, detail JyEntrance, annual 最高频话题), 5 guards/negative contracts passed. The additional reduced-motion expansion contract was also observed RED (120 ms instead of zero) before its minimal fix.
- After the change: all affected suites → **63/63 passed** (51 baseline + 12 closeout). Closeout file re-run after the final motion fix: **12/12 passed**. The After captures were regenerated from the final source revision; their settled pixels stayed identical.
- Capture driver: **3/3 passed** per phase; the final After recapture after the reduced-motion fix was **3/3 passed**.
- `flutter analyze --no-pub lib/features/creative test/creative_closeout_interaction_test.dart test/creative_screen_test.dart test/shell_creative_wiring_test.dart test/honest_copy_test.dart evidence/creative-closeout/creative_closeout_capture_test.dart` → **No issues found!** `dart format --set-exit-if-changed` clean on all touched Dart files.
- `shell_creative_wiring_test.dart` and `honest_copy_test.dart` were **not modified**: each flag phrase still occurs exactly once (now inside 「宿主标记：」), and the live-note contract is untouched.

## Limitations

- Loaders are injected fixtures; no live host, no audio download/cache/playback exists or was added (intentionally — the copy states this). No on-device/Android capture.
- Captures are settled frames; the 30 ms entrance stagger itself is verified by widget presence/behavior tests, not by animation-frame captures. Identical-hash pairs are reported as identical, not as improvements.
- Session invalidation/no-auto-retry regression evidence comes from the unchanged `shell_creative_wiring_test.dart` (12 tests) and `creative_screen_test.dart` (11 tests), all passing.
