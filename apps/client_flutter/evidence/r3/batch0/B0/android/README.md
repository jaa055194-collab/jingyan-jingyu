# Android build / device baseline evidence — R3 B0

Ticket directory: `C:\Users\hu888\Documents\deepseek-harness\default-workspace\superagent-state\work\baseline-b0-ac93b90c8ecc`
Collected: 2026-12-16 (Asia/Shanghai, +08:00). All paths below are relative to the ticket directory unless absolute.

## 1. Baseline source

- Baseline commit: `6268097e6a551c011a4cb4b37730032e11eb8380` (main).
- The working tree in `repo/` was reconstructed to that commit's content by `scratch/sync_baseline.py` (local git HEAD is the older commit `140a81178a3a52de3ef994fc914addfd07c0d69f`; `evidence/raw/baseline-sync-report.json` lists the changed/removed paths). I did not run a git-level tree verification myself; the build below was run against that working tree.
- `repo/apps/client_flutter/pubspec.yaml` line 17: `version: 1.1.0+8` → versionName `1.1.0`, versionCode `8`.

## 2. Build

- Command: `flutter build apk --debug` (cwd `repo/apps/client_flutter`). No release build was attempted (no protected keystore).
- Result: **success**. APK written 2026-12-16 14:57:52 local.
  - Cold run (14:25:09 → 14:57:52, ≈32m43s) included the CMake/ninja build of `jingyu_llama_android` (arm64-v8a, 197 objects) and the other native subprojects. **The stdout of that first run was lost**: my log path was relative to the wrong cwd and `Tee-Object` failed with `DirectoryNotFoundException` (the Flutter build itself still completed).
  - Verification re-runs against the same tree, all `EXITCODE=0`, up-to-date (APK file not rewritten): 15:00:53–15:02:38 (Gradle task 83.7s), 15:17–15:18 (33.2s), 15:19:04–15:19:58 (22.0s). The saved log `evidence/android/build.log` is the last of these.
- Toolchain: Flutter 3.50.0 stable (framework `ab2912035e`, engine `bf601093a…`), Dart 3.14.0, Gradle wrapper 9.5.0, JDK 21.0.13.0.2 (Microsoft), Android SDK build-tools 36.0.0 (`aapt.exe`, `apksigner.bat`), adb 1.0.41 (platform-tools 37.0.1), Android emulator 37.2.13.0.

## 3. Baseline debug APK

| Field | Value |
|---|---|
| Source path (absolute) | `C:\Users\hu888\Documents\deepseek-harness\default-workspace\superagent-state\work\baseline-b0-ac93b90c8ecc\repo\apps\client_flutter\build\app\outputs\flutter-apk\app-debug.apk` (identical copy at `...\build\app\outputs\apk\debug\app-debug.apk`) |
| Size | 221,422,586 bytes |
| SHA256 | `0948e17b95055ebc1f3f21c52dd8300f9a55867e6240ef1b2868b0132d71c536` |
| package / versionCode / versionName | `com.jingyu.client_flutter` / `8` / `1.1.0` |
| sdkVersion / targetSdkVersion / compileSdk | `26` / `36` / `36` |
| label | `鲸言鲸语` |
| launchable-activity | `com.jingyu.client_flutter.MainActivity` |
| native-code | `'arm64-v8a' 'armeabi-v7a' 'x86_64'` |
| lib/* total | 136,047,412 bytes (stored uncompressed) |
| signer | DN `C=US, O=Android, CN=Android Debug`; cert SHA-256 `5cefef894411a93c866ad8c5a15f67a5ffecc79a65928d97e704552eb641fdc9`; v2 scheme verified (v1/v3/v3.1/v4 false, no SourceStamp) |

`lib/*` entries in the zip:

| ABI | file | bytes |
|---|---|---|
| arm64-v8a | `libVkLayer_khronos_validation.so` | 15,684,360 |
| arm64-v8a | `libflutter.so` | 38,075,368 |
| arm64-v8a | `libjingyu_llama.so` | 10,736,328 |
| armeabi-v7a | `libflutter.so` | 32,657,468 |
| x86_64 | `libflutter.so` | 38,893,888 |

Permissions (`aapt dump permissions`): `INTERNET`, `POST_NOTIFICATIONS`, `RECORD_AUDIO` (declared twice in the manifest dump), `FOREGROUND_SERVICE`, `FOREGROUND_SERVICE_REMOTE_MESSAGING`, `USE_BIOMETRIC`, `CAMERA`, `REQUEST_INSTALL_PACKAGES`, `com.jingyu.client_flutter.DYNAMIC_RECEIVER_NOT_EXPORTED_PERMISSION`.

Raw metadata: `evidence/android/apk-metadata/baseline_debug_1_1_0_plus8.txt`, `evidence/android/apk-metadata/baseline-debug.json`.

## 4. Package inventory (baseline vs. comparison artifacts)

| Artifact | Absolute path | Size (bytes) | SHA256 | versionName / versionCode | min / target SDK | native-code | lib/* bytes | Signer DN / cert SHA-256 |
|---|---|---|---|---|---|---|---|---|
| **Baseline debug (this ticket)** | `...\baseline-b0-ac93b90c8ecc\repo\apps\client_flutter\build\app\outputs\flutter-apk\app-debug.apk` | 221,422,586 | `0948e17b95055ebc1f3f21c52dd8300f9a55867e6240ef1b2868b0132d71c536` | 1.1.0 / 8 | 26 / 36 | arm64-v8a, armeabi-v7a, x86_64 | 136,047,412 | `C=US, O=Android, CN=Android Debug` / `5cefef89…fdc9` |
| Current branch release +11 | `...\work\release-fixes-b5a3d53b2cb8\scratch\apk-plus11\jingyu-1.2.0+11.apk` | 221,422,546 | `eb6a5bb0307e99ed177d53a933712ccd5fd2a2c404769281c9c1324f73a125b3` | 1.2.0 / 11 | 26 / 36 | arm64-v8a, armeabi-v7a, x86_64 | 136,048,372 | same debug cert |
| Branch release +10 (extra) | `...\work\fix-chat-approval-93f79ce904e7\release\jingyu-1.2.0+10.apk` | 221,333,178 | `800a910786a0cb3db3e19baec30602dc836e842c29e7a8d39499726b474ff4a5` | 1.2.0 / 10 | 26 / 36 | arm64-v8a, armeabi-v7a, x86_64 | 136,048,372 | same debug cert |
| Older 1.0.2 | `...\work\ui-phone-install-78b1ba27a0bd\baseline\installed-base.apk` | 88,278,543 | `395ac87be8851ab9aa8006d933861c1e12b12985b5358c8f43aecaafd99a1858` | 1.0.2 / 3 | 26 / 36 | arm64-v8a | 53,759,728 | same debug cert |
| Older 1.0.3 | `...\work\ui-phone-install-78b1ba27a0bd\artifacts\jingyu-android-1.0.3-test-0300369.apk` | 88,293,987 | `6d793f8c0139bf6f89afea577408e4bfe0380a5576143875dfe2a033ec913657` | 1.0.3 / 4 | 26 / 36 | arm64-v8a | 53,759,728 | same debug cert |

Notes:
- The +11 and +10 "release" APKs are signed with the **same Android Debug certificate** as the baseline debug APK (v2 scheme only); they are not protected-keystore releases.
- The older 1.0.2/1.0.3 APKs ship arm64-v8a only (2 files each) and a smaller permission set: `INTERNET`, `POST_NOTIFICATIONS`, `FOREGROUND_SERVICE`, `FOREGROUND_SERVICE_REMOTE_MESSAGING`, `USE_BIOMETRIC`, `DYNAMIC_RECEIVER_NOT_EXPORTED_PERMISSION`.
- All five APKs have label `鲸言鲸语` and launchable activity `com.jingyu.client_flutter.MainActivity`.
- Raw metadata per APK: `evidence/android/apk-metadata/*.txt`, combined `evidence/android/apk-metadata/comparison-apks.json` and `baseline-debug.json`. The APKs themselves are not copied into the ticket (large); only path + hash are recorded.

## 5. Device — **Android emulator, not a physical phone**

| Field | Value |
|---|---|
| Device label | **Android emulator (AVD `jy-street3d`), not a physical phone** — no physical device was attached |
| adb serial | `emulator-5554` (`product:sdk_gphone64_x86_64 model:sdk_gphone64_x86_64 device:emu64xa`) |
| Launch command | `emulator.exe -avd jy-street3d -no-window -no-audio -no-boot-anim -no-snapshot -gpu swiftshader_indirect` (headless; WHPX accelerator in use; AVD data not wiped) |
| AVD image | `system-images\android-36\google_apis\x86_64`, tag `google_apis`, Play Store disabled, RAM 2G, data partition 10G |
| ro.product.model | `sdk_gphone64_x86_64` |
| ro.build.version.release / sdk | `16` / `36` (Android 16, API 36) |
| ro.product.cpu.abi / abilist | `x86_64` / `x86_64,arm64-v8a` |
| ro.build.fingerprint | `google/sdk_gphone64_x86_64/emu64xa:16/BE2A.250530.026.F3/13894323:userdebug/dev-keys` |
| Security patch | 2025-07-05 |
| Screen | 1080x2400, density 420 |
| WebView provider | `com.google.android.webview` **133.0.6943.137** (versionCode 694313738, targetSdk 34), `dumpsys webviewupdate` reports it as current/preferred |
| Boot | `sys.boot_completed=1`, `dev.bootcomplete=1` |

Raw: `evidence/android/device-info.txt` (includes full `dumpsys webviewupdate` and AVD `config.ini` excerpt), emulator stdout `scratch/android-emulator/emulator.log`.

## 6. Install / launch / screenshot / recording

| Step | Command | Result | Evidence |
|---|---|---|---|
| Prior state | `dumpsys package com.jingyu.client_flutter` before install | AVD already had `1.2.0` / versionCode 11 (lastUpdateTime 2026-12-15, firstInstallTime 2026-12-10) | `evidence/android/install/prior-installed-package.txt` |
| Install | `adb -s emulator-5554 install -r -d <baseline debug apk>` (`-d` added because 8 < installed 11) | `Performing Streamed Install` / `Success`, exit 0, ~13 s | `evidence/android/install/install-output.txt`, `install-exit.txt` |
| Installed version | `dumpsys package com.jingyu.client_flutter` | `versionCode=8`, `versionName=1.1.0`, `minSdk=26 targetSdk=36`, `primaryCpuAbi=x86_64`, `secondaryCpuAbi=null`, `legacyNativeLibraryDir=/data/app/~~JNBLtAM2mEA724DCuXBNhQ==/com.jingyu.client_flutter-L3YPbdCOjjzcTWIMPDJKLQ==/lib` | `evidence/android/install/installed-baseline-package.txt` |
| Clear logs | `adb logcat -c`, `adb logcat -b crash -c` | cleared | — |
| Launch | `adb -s emulator-5554 shell am start -W -n com.jingyu.client_flutter/.MainActivity` | `Starting: Intent { cmp=com.jingyu.client_flutter/.MainActivity }`, `Status: timeout`, `WaitTime: 15625`, `Complete` — the `-W` wait timed out, but the activity became `topResumedActivity` and the process (pid 9636) stayed alive for the rest of the session | `evidence/android/install/launch-am-start.txt`, `launch-exit.txt` |
| Screenshot 1 | `adb exec-out screencap -p` (15:06:33) | 1080x2400 PNG, 106,864 bytes — **聊天 (chat) tab**, "离线" badge, unread 3, group row `audit-group-1`, bottom nav 聊天/AI/联系人/动态/收件箱/世界 | `evidence/android/screenshots/baseline-launch-01.png` |
| Screenshot 2 | tap "我的收藏" (740,385) then `screencap` (15:09:22) | 1080x2400 PNG, 85,767 bytes — **我的收藏** page (empty state, 新建收藏 / 读取收藏 buttons) | `evidence/android/screenshots/baseline-launch-02-favorites.png` |
| Screenshot 3 | `screencap` (15:16:15) | 1080x2400 PNG, 107,095 bytes — chat tab, final state | `evidence/android/screenshots/baseline-launch-03-final-chat.png` |
| Screen recording (native) | `adb shell screenrecord --time-limit 12/15` | see caveat 4 — frames are emitted only on content change on this headless emulator | `evidence/android/recordings/baseline-launch-12s-attempt1-static-1frame.mp4` (1 frame, duration 0, 39,985 B), `baseline-launch-12s-attempt2.mp4` (7 frames / 9.50 s, 169,769 B), `baseline-launch-15s-attempt3.mp4` (6 frames / 7.45 s, 154,491 B) |
| Screen recording (sequence) | 13 × `screencap` (1 fps) during neutral tab navigation, encoded with ffmpeg (H.264, 10 fps) | 13.000 s, 130 frames, 1080x2400, 259,919 B — **this is a screenshot sequence, not a native `screenrecord`** | `evidence/android/recordings/baseline-launch-sequence-13s.mp4` (source frames in `scratch/android-emulator/seq/`) |
| Logcat | `adb logcat -d -v threadtime`, `adb logcat -d -b crash` | 491,493 bytes of logcat; **crash buffer empty**; no `FATAL EXCEPTION`, `ANR in`, `E/flutter` or `Force finishing` matches | `evidence/android/logcat/after-launch-full.txt`, `evidence/android/logcat/crash-buffer.txt` |

Screenshot verification: all three screenshots were inspected with `read_image` and show the real app UI (chat tab, 我的收藏 page, chat tab). None is blank, black, or a crash dialog. Frames extracted from `baseline-launch-12s-attempt2.mp4` (2 s and 6 s) show the chat tab and the 联系人 tab, and sequence frame `f04.png` shows the 动态 tab with its offline empty state.

## 7. Caveats / failures

1. **Emulator only.** No physical Android device was attached; everything above is AVD `jy-street3d` (x86_64, API 36, WebView 133.0.6943.137).
2. **No fresh-install onboarding capture.** The AVD kept app data from the previously installed 1.2.0+11 (account avatar "A", group `audit-group-1`, unread 3), so the baseline debug APK opened directly on the chat tab in **offline** mode ("离线"), not on an onboarding/login screen. No credentials were entered and no private account was accessed; only neutral taps were used (我的收藏, 联系人, 动态, 收件箱, 聊天, back arrow, one swipe on the chat list). A clean-slate first-run screen was not captured because that would require wiping app/emulator data, which the task told me not to do unless needed.
3. **`am start -W` reported `Status: timeout`** (15.6 s) even though the activity resumed and the process stayed alive; treat the launch as "started, wait timed out".
4. **Native `screenrecord` is sparse on this headless emulator.** The virtual display only pushes frames when content changes, so the three native recordings contain 1 / 7 / 6 frames (durations 0 / 9.50 / 7.45 s) instead of a continuous 10–15 s stream. The 13 s MP4 assembled from screenshots is provided as the continuous-looking alternative and is labelled as such.
5. **Concurrent activity by another agent in this ticket.** I did not create `evidence/android/recordings/baseline-launch-walkthrough.mp4` (70,590 B, 15:12:35) or `scratch/capture_launch_recording.py` (15:11:24); another agent was driving the same AVD at the same time. My attempt-2 recording window (15:11:18–15:11:35) overlaps with that activity, so its content may include taps from that agent. The install (15:04), screenshot 1 (15:06:33), screenshot 2 (15:09:22), the screenshot sequence (≈15:14–15:15) and screenshot 3 (15:16:15) are outside that window; the app pid (9636) never changed, so no reinstall occurred.
6. **Cold-build log not preserved** (see section 2); the saved `build.log` is an up-to-date verification re-run that still reports `√ Built build\app\outputs\flutter-apk\app-debug.apk` with exit code 0.
7. **APK not stored in git.** Only path, size and SHA256 are recorded.
8. **Emulator stopped after capture**; the baseline debug APK remained installed in the AVD data, but no local emulator process is required for review.

## 8. File index

- `evidence/android/README.md` (this file)
- `evidence/android/build.log`
- `evidence/android/device-info.txt`
- `evidence/android/apk-metadata/baseline_debug_1_1_0_plus8.txt`, `baseline-debug.json`
- `evidence/android/apk-metadata/branch_release_plus11.txt`, `branch_release_plus10.txt`, `older_installed_base_1_0_2.txt`, `older_test_1_0_3.txt`, `comparison-apks.json`
- `evidence/android/install/prior-installed-package.txt`, `install-output.txt`, `install-exit.txt`, `installed-baseline-package.txt`, `launch-am-start.txt`, `launch-exit.txt`
- `evidence/android/screenshots/baseline-launch-01.png`, `baseline-launch-02-favorites.png`, `baseline-launch-03-final-chat.png`
- `evidence/android/recordings/baseline-launch-12s-attempt1-static-1frame.mp4`, `baseline-launch-12s-attempt2.mp4`, `baseline-launch-15s-attempt3.mp4`, `baseline-launch-sequence-13s.mp4`
- `evidence/android/logcat/after-launch-full.txt`, `crash-buffer.txt`
- Scratch (not evidence): `scratch/android-build/`, `scratch/android-emulator/`, `scratch/android-metadata/collect.py`
