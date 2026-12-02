# 创意细节补齐 · 真实 Before/After 无头 Flutter 证据（2026-12-02）

本目录覆盖本工单两张子任务的证据：

- **CR-04 情绪天气 · 聊天头部常驻卡片**（第 1 部分，`chat_mood_*` 驱动与 PNG）
- **CR-03 / REQ-118 报告分享图 · PNG + 水印**（第 2 部分，`creative_share_*` 驱动与 PNG）

两侧都使用同一个基线：Before = upstream main `d7fb89e5`（本地基线提交 `7d8e8b4`，tree
`b8b9f9d49f3f07643c74a40efc5d52fd33a3dc9c`）；After = 本 PR 头提交。两部分的截图
均为 390 × 844 逻辑像素、DPR 1、浅色主题（分享卡片 PNG 为生产 `toImage` 输出），
都是无头 Flutter 渲染，不是真机截图。以下两份原始证据说明按子任务完整保留。

---
# CR-04 情绪天气 · 聊天头部常驻卡片 — 真实 Before/After 无头 Flutter 证据（2026-12-02）

范围：CR-04 的客户端半边（宿主路由已存在，本工单不改宿主）。只给「本人 ↔ 本人 AI」
canonical 1:1 私聊的头部加一条常驻「今日天气」条与设置面板；分组、好友私聊、
锁屏/离线、其他账号一律不渲染。新增 `lib/net/mood_api.dart`（严格解析宿主回执、
不自动重试）与 `lib/features/chat/chat_mood_strip.dart`，在 `chat_pane.dart` 头部
`Divider` 之下接线，ShellViewModel/ClientRuntime 按既有 `stickyApiFor` 模式加
`moodApiFor`。宿主代码、其他页面、其他 ticket 的文档未改动。

## Revision identity

| Side | Identity |
|---|---|
| Before | HEAD **`7d8e8b4ed9d5032d091544fc166fe2b60779ab38`**（tree `b8b9f9d49f3f07643c74a40efc5d52fd33a3dc9c`，等于 upstream main `d7fb89e5`）。在有任何生产代码改动之前运行 Before 驱动；捕获时生产源码相对基线未修改（工作树里只有本证据目录的未跟踪新文件）。 |
| After | 本工单 ticket 分支的提交（最终不可变 SHA 由 PR 头提交给出）；After 截图由最终源码重新生成。 |

源文件 SHA-256（After，小写十六进制）：

| File | SHA-256 |
|---|---|
| `lib/net/mood_api.dart` | `ee45def0b10e47463b84c99872c5e48efd9b88a8731c12a0d692f2ffd0b6e3cc` |
| `lib/features/chat/chat_mood_strip.dart` | `4aa301aae25909d3406a45eed1e52022c5f7d39e01c11c908661ec6bdadc6d0d` |
| `lib/features/chat/chat_pane.dart` | `eac31e05efc2081e0a68d40c1654b2979b55166ec27df6a40afa2bb922ce2902` |
| `lib/app/runtime.dart` | `deb0f165f19048b2257169ecaf23e1ea232e62aa8df0ea1fcfc167871a480655` |
| `lib/app/shell_view_model.dart` | `4e130093bbdb47b564fee0145556ba224db35744a95bbb7fda2101eadd256cb0` |

Toolchain：Flutter 3.50.0（framework `ab2912035e`）、Dart 3.14.0、Windows。
所有截图的视口都是 **390 × 844 逻辑像素，DPR 1，浅色主题**；PNG 就是 390 × 844。

## Method

真实无头 Flutter 渲染，不是设计稿、不是生成的占位图：

- 渲染对象是**生产 `ChatPane`**；外部只注入一个合成 `ShellViewModel`（复用
  `test/ui_test.dart` 的 `TestShellModel`）和合成的会话/消息/账号值。
- Before 驱动运行在基线树（`7d8e8b4`）上，不引用任何新类/新方法，并断言页面上
  没有 `chat-mood-strip`、没有「情绪天气」入口；断言后写 PNG。
- After 驱动在同一个 fixture 上只额外接线 `stickyAiForConversation` /
  `moodApiFor`（并返回生产 `MoodApi`），`MoodApi` 面对的是一个只返回**与宿主
  完全同形 JSON** 的 fake `HostConnection`（不是 mock 界面）。这样解析、校验、
  渲染都走生产代码路径。After 驱动先断言条上文字
  「你：晴 · 小鲸：雨」来自回执，再写条与面板两张 PNG。
- `RepaintBoundary.toImage()` 读真实渲染树；驱动断言 `takeException() == null`、
  图像恰好 390×844、PNG 非空且非纯色后再写文件。
- 字体：SimHei 注册为 `Roboto`/`Ahem`/`FlutterTest`，SDK MaterialIcons 注册为
  `MaterialIcons`。证据 harness 额外把 chip 标签文字的 fontFamily 指到已加载的
  SimHei：headless `flutter_test` 在 fontFamily 为空时使用的引擎默认字体不含
  CJK 字形（真机上该默认字体由系统提供、可显示中文）；颜色/字号/间距/布局仍
  完全来自生产主题。此项只影响无头 PNG，见 Limitations。

复现（`apps/client_flutter` 下；Before 需在基线树运行）：

```powershell
# After（当前 ticket 工作树）
flutter test --no-pub --reporter expanded evidence/creative-polish/chat_mood_after_capture_test.dart `
  --dart-define=CAPTURE_DIR=<绝对 evidence/creative-polish 目录> `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=<Flutter SDK>\bin\cache\artifacts\material_fonts\MaterialIcons-Regular.otf

# Before（在基线 commit 的干净树运行同一 fixture；不加载 After 符号）
flutter test --no-pub --reporter expanded evidence/creative-polish/chat_mood_before_capture_test.dart `
  --dart-define=CAPTURE_DIR=<绝对 evidence/creative-polish 目录> `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=<Flutter SDK>\bin\cache\artifacts\material_fonts\MaterialIcons-Regular.otf
```

驱动与共享 fixture 的 SHA-256：

| File | SHA-256 |
|---|---|
| `chat_mood_before_capture_test.dart` | `52b67775b81d8d182d3ac17cf65a8ddfd21349d59145971af59c040bd6800a98` |
| `chat_mood_after_capture_test.dart` | `16aabf4f40b61f428efb120ea0ef6175239bdae11af09330c599076fbca501dd` |
| `mood_capture_common.dart` | `c9ab8a29257c05bc939fcb8b76f1916e6e62adf255ee8b2e81fb0b6e30c08b1a` |

## Scenes and PNG SHA-256

| Scene | File | SHA-256 | 大小 |
|---|---|---|---|
| Before：canonical 本人 AI 私聊，头部下无天气条（功能缺失） | `chat-mood-before-390x844-light.png` | `77bb2c60a6bbd13ab7a12709165aee84087d23a3fe7b2360f9e4c95e7a9d2856` | 17,026 B |
| After：同一会话出现「你：晴 · 小鲸：雨」常驻条（来自宿主回执） | `chat-mood-after-390x844-light.png` | `6a0026c355c41f63b39fa9c0c88626b5349e363ae443c8a0968e03f8f4fa7a37` | 19,332 B |
| After：「情绪天气」面板（六种手选天气、三个设置开关、诚实说明） | `chat-mood-after-sheet-390x844-light.png` | `78927252b25b8c9babbbe7d5647eeafa75aba6d30616e972dc86d7bbc0d82aff` | 50,122 B |

两图差异就是本工单的功能：Before 头部 `Divider` 下直接是消息区；After 在同一位置
多出一条 40dp 级、固定不滚动的天气条。面板图为点条后的真实底部面板：`晴/多云/
雨/暴雨/雪/风` 六个选项、`启用/允许推断/允许关怀` 三个开关，以及「只保存宿主设置，
推断与关怀的触发链在宿主侧、当前未实现」的说明。`未记录`、读取失败、禁用等状态由
widget 测试覆盖（见下）。

## Test evidence（同一工作树）

- 验收命令：`flutter test --no-pub --timeout=180s test/chat_header_layout_test.dart test/chat_first_regression_test.dart test/chat_send_scroll_test.dart test/chat_pins_ui_test.dart test/mood_api_test.dart test/chat_mood_strip_test.dart` → **55/55 通过，exit 0**。
  - `test/mood_api_test.dart`：17 个测试（精确解析、畸形响应、id/时区/天气校验、
    Socket/Http/Timeout 映射、写失败只发一次请求不重试）。
  - `test/chat_mood_strip_test.dart`：15 个测试（只在本人 AI 私聊出现、loading/
    enabled/disabled/error、点条开面板并写 today、禁用时先启用再写、设置部分写、
    会话代次变化清空并重读、锁屏/登出移除、减少动效、375+2x 与 1280 不溢出）。
- 额外受影响回归：`flutter test --no-pub --timeout=180s test/runtime_sticky/client_runtime_sticky_test.dart test/shell_wide_boards_test.dart` → **8/8 通过，exit 0**。
- `flutter analyze --no-pub` → **No issues found!**（exit 0）。
- `dart format --set-exit-if-changed` 对全部改动 Dart 文件干净。
- Before/After 捕获驱动各 **1/1 通过**（每张 PNG 都由断言后的真实渲染写出）。

## Limitations

- **无头 Flutter 渲染，不是真机**：没有在 Android/Windows 真机或模拟器上运行，
  没有连接真实宿主；截图是 headless `flutter_test` 的 390×844 DPR1 浅色帧。
- fixture 的 `ShellViewModel` 与 `HostConnection` 都是合成的（会话/消息/天气都是
  固定值）；真实 HTTP/WebSocket 行为不在截图证据范围内，由 `mood_api_test.dart`
  对同形 fake transport 的严格契约测试覆盖。
- 面板截图是「启用且有数据」状态；禁用、读取中、失败、重试、会话失效等状态由
  widget 测试断言，没有逐状态截图（本轮只要求 enabled + sheet）。
- 证据 harness 把 chip 标签的 fontFamily 显式指到 SimHei（原因见 Method）；真机
  使用系统默认 CJK 字体，因此该设置只影响无头 PNG 的字形来源，不改布局/颜色/文案。
- Before PNG 在基线树上生成并保留原文件；提交里的 Before 驱动也已在 After 树上
  编译并空跑通过（不覆盖 Before PNG）。Before/After 的 fixture、视口、主题一致。

---

# Creative report share image (CR-03 / REQ-118) — real Before/After headless Flutter evidence

Scope: the client-side report share image for the creative reports page — a production
share card composed from host-provided report fields, its preview sheet in the expanded
report detail, and the export of that card as a real PNG (with the host watermark
「由鲸言鲸语生成 · 仅统计已授权范围」) through the existing explicit Android file-save
bridge.

Honesty boundary (read first): the product does **not** implement moments (朋友圈) image
posting or a system/OS share sheet for this image. The deliverable is **生成分享图并保存
PNG**: the user picks a destination in the platform document picker and then shares the
saved file themselves. The sheet copy says exactly that (「仅保存为带水印的 PNG 文件；保存
后由你自行分享，本端不提供朋友圈或系统分享。」). No screenshot here claims otherwise.

The PNGs are headless Flutter widget renders, **not device screenshots**; the native
Android save dialog itself was not exercised on a device. The Kotlin bridge change is
validated by the debug APK build recorded below and by Dart unit tests of the method
channel payload.

## Revision identity

| Side | Identity |
|---|---|
| Before | `7d8e8b4ed9d5032d091544fc166fe2b60779ab38` (worktree HEAD at capture time; its tree equals upstream main `d7fb89e5`). Captured **before any production edit**: the pre-feature driver runs there with `creative-share-image` absent. |
| After | This ticket branch's feature work: production preference + Android bridge + tests + this evidence. The exact after-revision source identity is pinned by the SHA-256 list below. |
| Toolchain | Flutter 3.50.0 (framework `ab2912035e`), Dart 3.14.0, Windows. |
| Viewport | **390 × 844 logical pixels, DPR 1, light theme** for every capture (PNG size 390 × 844). |
| Fonts | SimHei loaded as the test `Ahem`/`Roboto` families, SDK `MaterialIcons-Regular.otf` as `MaterialIcons`, so CJK and icons are real glyphs, not tofu. |

## Method

Both sides use the **production `CreativeScreen`** with injected fixture loaders (the same
honest stand-in the unit tests use): no host connection, no mockup, no generated or
retouched pixels. The AFTER driver alone references the new symbols
(`CreativeShareCard`, the `creative-share-image` action, the save bridge); it opens the
production modal sheet and taps the production 「保存 PNG」 button. The only substitution is
the final platform write: the bytes the production capture path produces are asserted to be
a real PNG (signature + decoded dimensions), written to files under this directory, and
returned to the sheet as a normal `PlatformSavedFile`.

- `_capture` = `RenderRepaintBoundary.toImage()` on a boundary that wraps the whole app
  (outside `MaterialApp`/`Navigator`), so the open bottom sheet is really part of the
  captured frame. The driver also fails if the sheet frame is byte-identical to the detail
  frame (a silently missed overlay guard).
- The saved share-card PNGs are the card-only `RepaintBoundary` inside the sheet captured at
  `pixelRatio: 3` by the production code: ~1080 px class output (1074 px at 390 px sheet
  width), with the sheet chrome excluded.
- The before driver asserts `find.byKey(Key('creative-share-image'))` and
  `find.text('生成分享图')` find nothing; the after driver asserts both exist.

Reproduce (from `apps/client_flutter`; `CAPTURE_DIR` is this absolute directory):

```powershell
# AFTER (feature tree)
flutter test --no-pub --reporter expanded evidence/creative-polish/creative_share_after_capture_test.dart `
  --dart-define=CAPTURE_DIR=<absolute evidence/creative-polish dir> `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=<Flutter SDK>\bin\cache\artifacts\material_fonts\MaterialIcons-Regular.otf

# BEFORE (must run on the pre-feature baseline; the driver references no new symbol)
flutter test --no-pub --reporter expanded evidence/creative-polish/creative_share_before_capture_test.dart `
  --dart-define=CAPTURE_DIR=<absolute evidence/creative-polish dir> `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=<Flutter SDK>\bin\cache\artifacts\material_fonts\MaterialIcons-Regular.otf
```

The before images in this directory were produced by the before driver on HEAD `7d8e8b4`
(no production edit had happened yet) and are unedited `toImage` output.

## Scenes and PNG SHA-256

| Scene | Before (`7d8e8b4`, pre-feature) | After (feature tree) |
|---|---|---|
| Weekly report detail expanded (390×844) | `F0993212EB5605BA7A3A9AFD86813C7ED4A4BAF35FEE5AFD389DE9C23B649794` | `34CBEC7AFAF56445C86AD71749440E743EA66D7C74229F687CEFA8CABC8FB5F2` — adds 「生成分享图」 + honest local-save note |
| Annual report detail expanded (390×844) | `BAE9E06ACE169683FA0159AE01693275AF191ABEA67CF0C758678E4E79FD2F4C` | `65C70F0567AC8CD02E99B4A12CFDB38D64D6DEA46B96AD5842A4E3AFF9AD7CE7` — same addition |
| Share sheet preview, weekly (390×844) | — (action did not exist) | `56A06EC7C488EEDD0DDD1390FF3B837397DAA1E142DB55671196B122B4376ACC` |
| Share sheet preview, annual (390×844) | — (action did not exist) | `BB258264DC8BDA99B1DA704BEFE5FE238AB6ECE4E5FC2E102E4297F1074016BF` (preview scrolls; full card is the sample PNG) |
| **Saved share-card PNG, weekly** (real production save, 1074 × 1212 px) | — | `AD0222E6341B05EE37F8A3E9362496C481563F9F8E41739FC7A8C9E971D4D0F3` |
| **Saved share-card PNG, annual** (real production save, 1074 × 2052 px; the full CR-03 Wrapped card) | — | `D3FDDA90C2D8DE179B2F485CC096F828948313A31E98A33F4541B5749E96D896` |

The saved-card PNGs are byte-identical when the after driver is run twice (same hashes
recorded above), i.e. the card layout is deterministic and the evidence is reproducible.
They contain the watermark and only host-provided aggregate fields; no letter text or
message content is part of the share card.

## Source identity (SHA-256 of the after-revision files)

| File | SHA-256 |
|---|---|
| `lib/features/creative/creative_share_card.dart` (new share card) | `3A7D57E8065305010F17C3F335192DDD534B216E1E925EBA7D7D92B4992092F3` |
| `lib/features/creative/creative_report_detail.dart` (action + sheet + capture) | `A316C84E74F5DFBBE713D96EAFA5DD751EE4257AB92AF86E21E837D3C701D0CF` |
| `lib/features/creative/creative_screen.dart` (optional save callback) | `D82721DB35782978B2C01ADBED434E52B4FF3C542BE2908810896706F672BEB3` |
| `lib/platform/native_platform.dart` (`saveImageFile`, shared validation) | `B88F2E89A230E1AF136D44CA42590B1903814EF63BDDDDC2D3109F00E9802340` |
| `lib/features/settings/settings_screen.dart` (shell wiring) | `90091DCF305C4D8A05DBD9D80E41BA0EF10D0BF99B65E58C37F7498D5112C7A1` |
| `android/app/src/main/kotlin/com/jingyu/client_flutter/MainActivity.kt` (validated `mime`) | `7AE0973BE98907E58CE47585F3349AC4E73E09E0DD27C1C0D80BC128F6F2579E` |
| `test/creative_share_card_test.dart` (7 tests) | `6A603B798FC2F0FB3261DEADC7BDDAE06A091BBBCBA5721EBC89F97FF4DE667A` |
| `test/creative_share_image_test.dart` (8 tests) | `FF5E9E7402A04436BC40A725F3F619FF4E9597ABDA89015A0C995EBEF02A0BE5` |
| `test/native_platform_save_test.dart` (extended bridge tests) | `E5986441661663B88B4A2ABB33453C9CD731911575128E0BD3CF305A597E7903` |
| `evidence/creative-polish/creative_share_before_capture_test.dart` | `0957EE1ADDBD6159927DECDD3A87900A06C6D1BA67B8970D76883F3A657D8E05` |
| `evidence/creative-polish/creative_share_after_capture_test.dart` | `90C8778469277A04FBE86207897B8CC57F90B4C7E93C8FD72056CDA283E450D7` |

## Test evidence (same checkout)

- New tests: `test/creative_share_card_test.dart` (7) + `test/creative_share_image_test.dart`
  (8) → **15/15 passed**. The save-flow test decodes the bytes produced by the production
  sheet: PNG signature `89 50 4E 47`, 1080 px wide at a 1280 px viewport, height > 600, and
  the sheet shows 「已保存：<name>」; cancel shows 「已取消保存」; a failing bridge shows
  「保存失败，请重试」 without leaking the platform error.
- Extended `test/native_platform_save_test.dart`: backup saves still send
  `mime: application/json`; `saveImageFile` sends `mime: image/png`, the same size limit,
  and keeps the path-free display metadata / format-failure behavior.
- Required regression suites:
  `test/creative_screen_test.dart test/creative_api_test.dart test/creative_closeout_interaction_test.dart test/shell_creative_wiring_test.dart test/creative_share_card_test.dart test/creative_share_image_test.dart test/native_platform_save_test.dart test/honest_copy_test.dart`
  → **71/71 passed**.
- Evidence drivers: before **1/1 passed** (no share action), after **1/1 passed**.
- `flutter analyze --no-pub` → **No issues found!** (152.9 s), after `dart format` on every
  touched Dart file.
- `flutter build apk --debug --no-pub` → **√ Built build\app\outputs\flutter-apk\app-debug.apk**
  (`assembleDebug` 117.4 s). The Kotlin `mime` validation/type change compiles in a real
  Android debug build. The APK is a build artifact and is not committed.

## Limitations

- Headless Flutter render, not a device/emulator screenshot. The Android document picker,
  the actual file write and the final `PlatformSavedFile` callback were not exercised on a
  device here; the native side is covered only by the debug APK compile plus the Dart
  method-channel tests.
- No moments (朋友圈) posting and no system/OS share intent was implemented or claimed; the
  deliverable is a local PNG save, after which the user shares the file themselves.
- The annual card preview scrolls inside the 390 × 844 sheet; the committed sample PNG is
  the complete card. No image input was available to the worker that produced this
  evidence beyond rendering checks; a human visual review of the committed PNGs is still
  worthwhile.
- Captures use the light Material theme (`ThemeData.light()`), the same convention as the
  earlier creative-closeout evidence; the production shell supplies the full app theme.