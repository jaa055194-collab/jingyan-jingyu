# meme-read-failure — before/after evidence (梗库读取失败文案)

All images are rendered by the **real** Flutter widget tree
(`MemeLibraryScreen` with its own host bindings) in the widget harness — no
hand-drawn mockup and no edited pixels. Only the host bindings are scripted so
the two documented failure modes reproduce deterministically.

## Capture script

`apps/client_flutter/evidence/meme-read-failure/meme_read_failure_capture_test.dart`
(evidence tooling; without its `--dart-define` values it registers one skipped
test, so an ordinary `flutter test` run stays green). Run from
`apps/client_flutter`:

```text
flutter test --no-pub evidence/meme-read-failure/meme_read_failure_capture_test.dart \
  --dart-define=CAPTURE_MODE=before|after \
  --dart-define=CAPTURE_SCENARIO=all|not-found|unavailable \
  --dart-define=CAPTURE_DIR=<repo>/apps/client_flutter/evidence/meme-read-failure \
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf \
  --dart-define=CAPTURE_ICON_FONT=<flutter>/bin/cache/artifacts/material_fonts/materialicons-regular.otf
```

Viewport **390x844** (`physicalSize`, devicePixelRatio 1), theme
`buildAppTheme(Brightness.light)`, `debugShowCheckedModeBanner: false`,
`MaterialApp > RepaintBoundary > MemeLibraryScreen` (the screen owns its
`Scaffold`). Each PNG is captured from that `RepaintBoundary` with
`RenderRepaintBoundary.toImage()`.

## Trees

| mode | tree |
| --- | --- |
| `before` | branch `agent/misc-fix-1e3e2412da86` working tree **before** the client change: the original `lib/features/brain/meme_library_screen.dart` and `lib/net/meme_api.dart`, no app source touched (only this capture test file was added) |
| `after` | the same branch working tree **after** the client change (`MemeLibraryApi.listMemes` typed failure + case-specific failure copy) |

The same script, the same scripted bindings and the same viewport/theme were
used in both modes. Baseline revision: branch `agent/misc-fix-1e3e2412da86` as
checked out at capture time; the changed revision is the uncommitted working
tree with the four client files edited (`lib/net/meme_api.dart`,
`lib/features/brain/meme_library_screen.dart` and their two tests). No commit
was created by this capture.

## Scenarios and images

The screen is bound (`loadProfiles` resolves one AI profile `小鲸`), and the
meme read fails. The injected failure is the same `HostRequestException` the
real `HostConnection` raises for the matching HTTP status; the API layer's typed
`MemeLibraryReadException` maps to the identical rendered copy (covered by
`test/meme_api_test.dart` and `test/meme_library_screen_test.dart`).

| file | scenario | before | after |
| --- | --- | --- | --- |
| `meme-read-not-found.png` | the host answers 404 for the meme routes (deployed host predates FR-47) | generic `暂时无法读取梗库 / 读取宿主失败，不会自动重试。请检查连接后手动重试。` — tells the user to check the network | `宿主还没有梗库接口 / 当前宿主版本较旧，未提供梗库接口；请更新宿主后再试。` — the user is told to update the host |
| `meme-read-unavailable.png` | the host route exists but the host is down | generic `暂时无法读取梗库 / 读取宿主失败，不会自动重试。请检查连接后手动重试。` | **unchanged** — the same transient copy |

Both images keep the manual `重试` button and no automatic retry. The two
`before` images are byte-identical, and `after/meme-read-unavailable.png` is
byte-identical to the `before` images, which demonstrates that only the
stale-host diagnosis changed.

## Hashes

| file | bytes | sha256 |
| --- | ---: | --- |
| `before/meme-read-not-found.png` | 17270 | `aefc2f413f9c6c8780a1da798671a048d61ea773852c68d2a678f1f2ee62380d` |
| `before/meme-read-unavailable.png` | 17270 | `aefc2f413f9c6c8780a1da798671a048d61ea773852c68d2a678f1f2ee62380d` |
| `after/meme-read-not-found.png` | 17295 | `f1939109d9c640ffa804908e07c0c3c64e8f92f6b834e0ae17f32304c97ac432` |
| `after/meme-read-unavailable.png` | 17270 | `aefc2f413f9c6c8780a1da798671a048d61ea773852c68d2a678f1f2ee62380d` |

Regenerate hashes with:

```text
Get-ChildItem apps/client_flutter/evidence/meme-read-failure -Recurse -Filter *.png |
  ForEach-Object { Get-FileHash $_.FullName -Algorithm SHA256 }
```

## Limitations

- Headless widget-harness renders with scripted host bindings: not a physical
  device and not the real host process; the HTTP status classification itself is
  asserted in `test/meme_api_test.dart`.
- A third failure mode, malformed responses (`FormatException`), is covered by
  the widget tests but has no image here because the change request scoped the
  evidence to the two user-visible states above.
- Fonts are the machine's `simhei.ttf` and the Flutter cache's
  `materialicons-regular.otf`; glyph rasterisation can differ on another machine
  even though the widget tree is identical.
