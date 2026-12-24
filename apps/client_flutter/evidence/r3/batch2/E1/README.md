# R3/E1 PR1 证据：完整账号包（可离线恢复）Before/After

## 场景与基线

- 页面：`BackupQuotaScreen` 真实 Flutter widget 渲染（`flutter test` 内 `RepaintBoundary.toImage` 输出 PNG），不是拼接截图。
- Before：基线 `main@b183c16a0`，在本次 UI 修改之前捕获；基线没有「完整账号包（可离线恢复）」分区。
- After：同一基线之上的本次工作树。**任务明确禁止任何 git mutation（commit/branch/push 等），因此 After 没有新的 git SHA**；After 即当前未提交工作树。
- 视口与主题：
  - `390×844`、`devicePixelRatio = 1`、`buildAppTheme(Brightness.light)`；
  - `1280×960`、`devicePixelRatio = 1`、`buildAppTheme(Brightness.dark)`。
- 字体：Microsoft YaHei（`C:/Windows/Fonts/msyh.ttc`）注入 Ahem/Roboto/FlutterTest，MaterialIcons 使用 Flutter SDK 缓存的 `MaterialIcons-Regular.otf`。

## 同一份假宿主数据

捕获驱动为 `package_capture_test.dart`，只使用基线已存在的 `BackupQuotaScreen(api:)`、`HostConnection`、`NativePlatform` 通道，因此同一份文件可在基线与修改后编译运行。假连接回答本页的只读 GET 与 v2 导出包路由；不连接真实宿主。平台 `jingyu/platform` 保存通道被 mock 为保存成功。

- 配额/磁盘、生命周期清点、清理预览与 before/after 相同；
- v2 预检：包含聊天/人格/记忆/附件/VRM 模型资产；`aiProviders` 为未导出；`accountSettings`、`deviceLocalModels` 为不支持；
- 账号包：600 KiB 附件（256 KiB 分块，共 3 块）、`attachments/att-empty` 零长度文件（`chunkCount=0`）、`models/index.json` + `models/model-ok.vrm`；
- 缺失 VRM 模型：`旧模型`，恢复时回默认形象；
- 保存结果：`jingyu-account-package-2026-12-24.zip`，ZIP 内含 `manifest.json`、`SHA256SUMS` 与全部宿主数据文件。

## 图片与 SHA256

| 文件 | SHA256 | 内容 |
| --- | --- | --- |
| `before/package-mobile-light.png` | `9f2f147211968b245c919dc06c2eeffbd75917fa9cac47202f38fdbc7d435cd4` | 390×844 light，基线旧操作区/清理预览，无账号包分区 |
| `before/package-desktop-dark.png` | `181c3f9aa6174cb3593b8876340891683b7ff4d17900256f0e0f9f58e4d776f9` | 1280×960 dark，基线同场景 |
| `after/package-mobile-light-preflight.png` | `c22c6517bc50e6281466ee4e785d8e0ce14295d1a2513c04425e3c5e7bb6b60e` | 预检范围：包含/空/未导出/不支持域、八项计数、VRM 缺件口径、「不是完整账号备份」 |
| `after/package-mobile-light-export.png` | `6c038c4f193a92ebf1326b44ce226b5e66c4b1426c1de59a9e92fdaedc56b4aa` | 导出保存结果（文件名/大小/文件数、明文保管提示）+ 范围 + `旧模型（恢复时回默认形象）` |
| `after/package-desktop-dark-preflight.png` | `4b71e6a766cfce2bf03b90dd61fbb685a2b12f3dfc6eba4544edb0c107b215a6` | 1280×960 dark 预检范围 |
| `after/package-desktop-dark-export.png` | `8f80f4ed81756b790c54a9a77ee9ad8feb919005f2adccbe8132299c8658a37c` | 1280×960 dark 保存结果与缺失模型警告 |

注：before 为基线页面底部（没有新分区）；after-preflight 滚到新分区，after-export 滚到保存结果横幅，用于对比新增 UI。

## 复现命令

先解析依赖：

```powershell
cd apps/client_flutter
<flutter>/bin/cache/dart-sdk/bin/dart.exe pub get --offline
```

通用入口（本环境使用直接 Dart 入口，避免 `flutter.bat` 挂起）：

```powershell
$flutter = 'C:\Users\hu888\AppData\Local\Programs\Flutter\flutter'
$dart = "$flutter\bin\cache\dart-sdk\bin\dart.exe"
$pkg = "$flutter\packages\flutter_tools\.dart_tool\package_config.json"
$snap = "$flutter\bin\cache\flutter_tools.snapshot"
$font = 'C:/Windows/Fonts/msyh.ttc'
$icon = "$flutter/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf"
```

Before（在 UI 修改前的基线树运行）：

```powershell
& $dart --packages=$pkg $snap test --no-pub evidence/r3/batch2/E1/package_capture_test.dart --dart-define=CAPTURE_MODE=before --dart-define=CAPTURE_THEME=light --dart-define=CAPTURE_VIEWPORT=mobile --dart-define=CAPTURE_OUT=evidence/r3/batch2/E1/before/package-mobile-light.png --dart-define=CAPTURE_CJK_FONT=$font --dart-define=CAPTURE_ICON_FONT=$icon
& $dart --packages=$pkg $snap test --no-pub evidence/r3/batch2/E1/package_capture_test.dart --dart-define=CAPTURE_MODE=before --dart-define=CAPTURE_THEME=dark --dart-define=CAPTURE_VIEWPORT=desktop --dart-define=CAPTURE_OUT=evidence/r3/batch2/E1/before/package-desktop-dark.png --dart-define=CAPTURE_CJK_FONT=$font --dart-define=CAPTURE_ICON_FONT=$icon
```

After（本工作树）：

```powershell
& $dart --packages=$pkg $snap test --no-pub evidence/r3/batch2/E1/package_capture_test.dart --dart-define=CAPTURE_MODE=after --dart-define=CAPTURE_STAGE=preflight --dart-define=CAPTURE_THEME=light --dart-define=CAPTURE_VIEWPORT=mobile --dart-define=CAPTURE_OUT=evidence/r3/batch2/E1/after/package-mobile-light-preflight.png --dart-define=CAPTURE_CJK_FONT=$font --dart-define=CAPTURE_ICON_FONT=$icon
& $dart --packages=$pkg $snap test --no-pub evidence/r3/batch2/E1/package_capture_test.dart --dart-define=CAPTURE_MODE=after --dart-define=CAPTURE_STAGE=export --dart-define=CAPTURE_THEME=light --dart-define=CAPTURE_VIEWPORT=mobile --dart-define=CAPTURE_OUT=evidence/r3/batch2/E1/after/package-mobile-light-export.png --dart-define=CAPTURE_CJK_FONT=$font --dart-define=CAPTURE_ICON_FONT=$icon
& $dart --packages=$pkg $snap test --no-pub evidence/r3/batch2/E1/package_capture_test.dart --dart-define=CAPTURE_MODE=after --dart-define=CAPTURE_STAGE=preflight --dart-define=CAPTURE_THEME=dark --dart-define=CAPTURE_VIEWPORT=desktop --dart-define=CAPTURE_OUT=evidence/r3/batch2/E1/after/package-desktop-dark-preflight.png --dart-define=CAPTURE_CJK_FONT=$font --dart-define=CAPTURE_ICON_FONT=$icon
& $dart --packages=$pkg $snap test --no-pub evidence/r3/batch2/E1/package_capture_test.dart --dart-define=CAPTURE_MODE=after --dart-define=CAPTURE_STAGE=export --dart-define=CAPTURE_THEME=dark --dart-define=CAPTURE_VIEWPORT=desktop --dart-define=CAPTURE_OUT=evidence/r3/batch2/E1/after/package-desktop-dark-export.png --dart-define=CAPTURE_CJK_FONT=$font --dart-define=CAPTURE_ICON_FONT=$icon
```

## 验证边界

- 桌面 widget 捕获与单元/小组件测试覆盖，不代表真机行为；**真机未验证**。
- 平台保存通道在证据中是 mock；真实 Android 文档选择器需要后续真机确认。Android 端已补充 `application/zip` 目标类型与 `.zip` 名称规则，但本环境没有 `gradlew`/Gradle 可执行文件，未跑 Kotlin 测试。
- 页面只显示域名、计数、模型显示名与保存结果，不显示文件内容、密钥或本机路径。
