# R3/E1 PR2 证据：本地账号包恢复（v2）Before/After

## 场景与基线

- 页面：`BackupQuotaScreen` 真实 Flutter widget 渲染（`flutter test` 内 `RepaintBoundary.toImage` 输出 PNG），不是拼接截图。
- Before：基线 `main@20b901af`（E1 PR1 已合入、无本地恢复分区），在本次 UI 修改之前捕获。基线状态下「导入」按钮依赖内存中的 `_exported`（即 `backup_quota_screen.dart` 原第 276 行的依赖）。
- After：同一基线之上的本次工作树，新增「从本地账号包恢复（v2）」分区（本地选 zip → 本地校验 → 登记批次 → 分块上传 → 预检 → 逐 AI 显式映射 → 冻结 → 发布 → 分域结果），入口不依赖 `_exported`，也不依赖源宿主在线。
- 视口与主题（与 batch2/E1 PR1 证据一致）：
  - `390×844`、`devicePixelRatio = 1`、`buildAppTheme(Brightness.light)`；
  - `1280×960`、`devicePixelRatio = 1`、`buildAppTheme(Brightness.dark)`。
- 字体：Microsoft YaHei（`C:/Windows/Fonts/msyh.ttc`）注入 Ahem/Roboto/FlutterTest，MaterialIcons 使用 Flutter SDK 缓存的 `MaterialIcons-Regular.otf`。
- 滚动锚点：Before/After 均用 `Scrollable.ensureVisible(context, alignment: 0)` 把目标分区标题对齐到视口顶部（同一场景同一锚点）。

## 同一份假宿主数据

捕获驱动为 `recovery_capture_test.dart`，只使用基线 20b901af 已存在的公开 API（`BackupQuotaScreen(api:)`、`HostConnection`、`NativePlatform` channel）+ 本次新增的注入参数，因此同一份文件可在基线与修改后编译运行。假连接回答配额/清点/清理预览只读 GET、`GET /accounts/me/ai`（映射目标列表）与 v2 import/packages 路由（register/chunks/preflight/mapping/commit），不连接真实宿主。

- 本地包：驱动内存中构建一个真实 v2 zip（manifest.json + SHA256SUMS + persona.json / conversations/conv-1.jsonl / memories.json / attachments.json / attachments/att-1（300 KiB，2 分块）/ models/index.json / models/model-ok.vrm），写入临时文件；
- 平台 `jingyu/platform` 的 `pickAttachment` 通道被 mock 为返回该临时 zip（`application/zip`），恢复入口走的是真实 `NativeLocalPackagePicker`（解析、SHA-256 校验、临时副本删除逻辑均为真实代码）；
- 预检：`ready=true`，两个来源 AI（`小鲸/profile-src`、`老鲸/profile-old`）；`declaredMissing` = `旧模型（bytesUnavailable）`（manifest 声明缺失，不算阻断）；
- 发布：分域 persona/chatHistory/memories/attachments 各 1，冲突 1（conversation），记忆来源缺失 1、删除水位命中 2，新建 AI 1（`create:true`），回执由宿主保存。

## 图片与 SHA256

| 文件 | SHA256 | 内容 |
| --- | --- | --- |
| `before/recovery-mobile-light.png` | `957300d38e73a5339389372e08547895cabeab385322162a78e49fcc4b3b92cf` | 390×844 light，基线「完整账号包」分区顶部；无恢复入口，旧导入依赖 `_exported` |
| `before/recovery-desktop-dark.png` | `7ff7d9ca4aa251d7900d1e62c8b3ce6dffa04ded04e6783d5c10ede326b096b8` | 1280×960 dark，基线同场景 |
| `after/recovery-mobile-light-entry.png` | `d7c7c6cba6e2db13f9a2d88a6413d940e14afb3ec14a02aa33d0033fb1162fb0` | 390×844 light，点击「从本地账号包恢复」后：解析/上传进度结束、预检结果（计数、声明的缺失、无阻断） |
| `after/recovery-desktop-dark-entry.png` | `7373c536a1a03f7711230be955b2421c2bd10d4d8af4c45e0818565897e6884e` | 1280×960 dark 同场景 |
| `after/recovery-mobile-light-mapping.png` | `5470c43a7a62b259ff286023639debb0809a78ecfe2dd219eb9341741e81aebf` | 逐 AI 映射分区：两个来源 AI 各自的「现有目标 / 新建 AI」显式选择 |
| `after/recovery-desktop-dark-mapping.png` | `dc066df2f5bb4dcf00f21a1d6ceda5a438147cf3927e3867810015c53cdba516` | 1280×960 dark 同场景 |
| `after/recovery-mobile-light-published.png` | `513f5ae2f155d65d1edd40c6b73ca99100e96c31140290a265f78fade4291f3a` | 冻结映射（新建 1 个 AI）→ 发布后的分域结果、冲突、记忆来源缺失/水位命中、回执 |
| `after/recovery-desktop-dark-published.png` | `7b552fcee5772e22cdfac138e88ef44fc441ecdd6f90be5db8fa61f1a41e9ca4` | 1280×960 dark 同场景 |

注：before 为基线页面「完整账号包（可离线恢复）」分区顶部（该位置之后是清理预览，没有恢复分区）；after-entry 将「从本地账号包恢复（v2）」标题对齐视口顶部；after-mapping/after-published 分别将预检/映射分区与结果分区对齐顶部。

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

Before（在 UI 修改前的基线树运行；本单 Before 已在 `20b901af` 工作树捕获后未改动 UI）：

```powershell
& $dart --packages=$pkg $snap test --no-pub evidence/r3/batch2/E1-pr2/recovery_capture_test.dart --dart-define=CAPTURE_MODE=before --dart-define=CAPTURE_THEME=light --dart-define=CAPTURE_VIEWPORT=mobile --dart-define=CAPTURE_OUT=evidence/r3/batch2/E1-pr2/before/recovery-mobile-light.png --dart-define=CAPTURE_CJK_FONT=$font --dart-define=CAPTURE_ICON_FONT=$icon
& $dart --packages=$pkg $snap test --no-pub evidence/r3/batch2/E1-pr2/recovery_capture_test.dart --dart-define=CAPTURE_MODE=before --dart-define=CAPTURE_THEME=dark --dart-define=CAPTURE_VIEWPORT=desktop --dart-define=CAPTURE_OUT=evidence/r3/batch2/E1-pr2/before/recovery-desktop-dark.png --dart-define=CAPTURE_CJK_FONT=$font --dart-define=CAPTURE_ICON_FONT=$icon
```

After（本工作树）：

```powershell
& $dart --packages=$pkg $snap test --no-pub evidence/r3/batch2/E1-pr2/recovery_capture_test.dart --dart-define=CAPTURE_MODE=after --dart-define=CAPTURE_STAGE=entry --dart-define=CAPTURE_THEME=light --dart-define=CAPTURE_VIEWPORT=mobile --dart-define=CAPTURE_OUT=evidence/r3/batch2/E1-pr2/after/recovery-mobile-light-entry.png --dart-define=CAPTURE_CJK_FONT=$font --dart-define=CAPTURE_ICON_FONT=$icon
& $dart --packages=$pkg $snap test --no-pub evidence/r3/batch2/E1-pr2/recovery_capture_test.dart --dart-define=CAPTURE_MODE=after --dart-define=CAPTURE_STAGE=mapping --dart-define=CAPTURE_THEME=light --dart-define=CAPTURE_VIEWPORT=mobile --dart-define=CAPTURE_OUT=evidence/r3/batch2/E1-pr2/after/recovery-mobile-light-mapping.png --dart-define=CAPTURE_CJK_FONT=$font --dart-define=CAPTURE_ICON_FONT=$icon
& $dart --packages=$pkg $snap test --no-pub evidence/r3/batch2/E1-pr2/recovery_capture_test.dart --dart-define=CAPTURE_MODE=after --dart-define=CAPTURE_STAGE=published --dart-define=CAPTURE_THEME=light --dart-define=CAPTURE_VIEWPORT=mobile --dart-define=CAPTURE_OUT=evidence/r3/batch2/E1-pr2/after/recovery-mobile-light-published.png --dart-define=CAPTURE_CJK_FONT=$font --dart-define=CAPTURE_ICON_FONT=$icon
& $dart --packages=$pkg $snap test --no-pub evidence/r3/batch2/E1-pr2/recovery_capture_test.dart --dart-define=CAPTURE_MODE=after --dart-define=CAPTURE_STAGE=entry --dart-define=CAPTURE_THEME=dark --dart-define=CAPTURE_VIEWPORT=desktop --dart-define=CAPTURE_OUT=evidence/r3/batch2/E1-pr2/after/recovery-desktop-dark-entry.png --dart-define=CAPTURE_CJK_FONT=$font --dart-define=CAPTURE_ICON_FONT=$icon
& $dart --packages=$pkg $snap test --no-pub evidence/r3/batch2/E1-pr2/recovery_capture_test.dart --dart-define=CAPTURE_MODE=after --dart-define=CAPTURE_STAGE=mapping --dart-define=CAPTURE_THEME=dark --dart-define=CAPTURE_VIEWPORT=desktop --dart-define=CAPTURE_OUT=evidence/r3/batch2/E1-pr2/after/recovery-desktop-dark-mapping.png --dart-define=CAPTURE_CJK_FONT=$font --dart-define=CAPTURE_ICON_FONT=$icon
& $dart --packages=$pkg $snap test --no-pub evidence/r3/batch2/E1-pr2/recovery_capture_test.dart --dart-define=CAPTURE_MODE=after --dart-define=CAPTURE_STAGE=published --dart-define=CAPTURE_THEME=dark --dart-define=CAPTURE_VIEWPORT=desktop --dart-define=CAPTURE_OUT=evidence/r3/batch2/E1-pr2/after/recovery-desktop-dark-published.png --dart-define=CAPTURE_CJK_FONT=$font --dart-define=CAPTURE_ICON_FONT=$icon
```

哈希清单（`Get-FileHash -Algorithm SHA256`）：

```text
957300d38e73a5339389372e08547895cabeab385322162a78e49fcc4b3b92cf  before/recovery-mobile-light.png
7ff7d9ca4aa251d7900d1e62c8b3ce6dffa04ded04e6783d5c10ede326b096b8  before/recovery-desktop-dark.png
d7c7c6cba6e2db13f9a2d88a6413d940e14afb3ec14a02aa33d0033fb1162fb0  after/recovery-mobile-light-entry.png
7373c536a1a03f7711230be955b2421c2bd10d4d8af4c45e0818565897e6884e  after/recovery-desktop-dark-entry.png
5470c43a7a62b259ff286023639debb0809a78ecfe2dd219eb9341741e81aebf  after/recovery-mobile-light-mapping.png
dc066df2f5bb4dcf00f21a1d6ceda5a438147cf3927e3867810015c53cdba516  after/recovery-desktop-dark-mapping.png
513f5ae2f155d65d1edd40c6b73ca99100e96c31140290a265f78fade4291f3a  after/recovery-mobile-light-published.png
7b552fcee5772e22cdfac138e88ef44fc441ecdd6f90be5db8fa61f1a41e9ca4  after/recovery-desktop-dark-published.png
```

## 验证边界

- 桌面 widget 捕获与单元/小组件测试覆盖，不代表真机行为；**真机未验证**。
- Android 系统选择器的 zip 过滤（`EXTRA_MIME_TYPES`）在 `MainActivity.kt` 增加，但本环境没有 `gradlew`/Gradle 可执行文件，Kotlin 侧未编译未测试，**未验证**。
- 真机双机迁移（A 机器导出 → B 机器恢复）、iOS/桌面原生文件选择器与保存对话框、大包（数百 MiB）分块上传性能：**未验证**。
- 平台通道在证据中是 mock（`pickAttachment` 返回临时 zip 路径）；恢复流程的解析/校验/分块上传/映射/发布逻辑为真实代码，走假宿主。
- 页面只显示域名、计数、状态与固定文案，不显示文件内容、密钥或本机路径。
