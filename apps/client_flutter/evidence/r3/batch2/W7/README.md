# W7 PR #487 — emulator app-screen Before/After captures

These captures are from the real Android app installed on the local AVD **`jy-street3d`** (Android 16 / API 36, x86_64, 1080×2400, light theme, default font scale). They are the quick emulator evidence accepted for W7; they are **not** a capture of the revoked-friend-room scenario and do not prove VRM rendering or cache retirement on device.

## Revisions and APKs

| Role | Revision | App version | Debug APK |
|---|---|---|---|
| Before | `main` `4e68c9b63e1802ded9c7527909502947be901301` | 1.1.0+8 | 224,139,404 bytes, built from `/w7-baseline` worktree |
| After | PR #487 head `bb578824e1d3e106afc480df1f30731aef1ea4a5` | 1.1.0+8 | 224,025,063 bytes, built from the `nudibranch` worktree |

Both are `flutter build apk --debug --no-pub` builds. The same AVD, app data, page, tab and offline state were used for both captures. The baseline APK was installed with `adb install -r -d`, then the W7 APK was installed the same way over it; app data was retained. Both builds launched offline and showed the same existing local account/chat fixture (`audit-group-1`, offline). The emulator clock differs between captures; the page content is otherwise identical.

## Captures

| Scenario | Before (`4e68c9b6`) | After (`bb578824`) |
|---|---|---|
| 世界 tab, offline, unset world/room state | `before-world-main-4e68c9b6.png` (SHA-256 `ff94ed33f3c469e48a0c92788f7ac11fb950920489513da4c94163fab5f10a26`) | `after-world-w7-bb578824.png` (SHA-256 `bfcf9d78b308fade455eb2232428ecffdde9a75fff2b5f4169c8c13ed46e296b`) |
| 聊天 tab after launch, offline | `before-home-main-4e68c9b6.png` (SHA-256 `969447842567f455df66679d3516eac5f03a115338e57d096d58e0e9bc3b5abf`) | `after-home-w7-bb578824.png` (SHA-256 `1d958154d0e887a8fb0daee4175a6231f63fed8fa766132894c2549fdab59d20`) |

The world screen is unchanged between baseline and W7, as expected: W7 changes VRM lifecycle/authorization behavior, not the world settings layout. The world page in this offline, unset state does not enter the 3D room and does not display any friend VRM.

## What this does and does not verify

- **Verified here:** both revisions build, install, launch and navigate to the same app screens on the API 36 emulator; the app does not crash at launch or on the world tab.
- **Not verified here / still unverified:** the W7 behavioral scenario itself (friend VRM revoke/deny/budget/replacement, shared-digest cache retention, roomFiles teardown and re-registration) was not driven on the emulator; there is no host-linked friend room, no real Android WebView `/vrm-cache` load, no real GLB draw/release, no physical device and no dual-client run. Those remain unverified and are covered only at the automated test/harness level described in PR #487.
- The installed AVD data was an existing local offline fixture, not a freshly seeded account; no private Feishu content or credentials are included.
