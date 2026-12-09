# 应用内更新（服务器拉取安装包）证据

需求：App 里加"更新版本"入口，点击后从服务器拉取最新安装包并安装；之后只需把
APK 上传服务器。实现见 `docs/app-update.md`。

## Before / After（设置页入口）

同一驱动 `settings_capture_test.dart` 在两个 revision 上运行，视口 390x844、
浅色 Material 3 主题、滚动到页底，框住同一段区域（通用 → 开发者）：

| 文件 | revision | 说明 |
|---|---|---|
| `app-update-settings-before.png` | 基线 `main` `ce84022`（tree `e294f7e`） | 设置页底部只有"通用 / 开发者"，没有更新入口 |
| `app-update-settings-after.png` | 本 PR 分支 `agent/app-update-c20ba83fa7fa` | "通用"与"开发者"之间新增"关于 → 应用更新" |

复现（在 `apps/client_flutter` 下；Before 在基线 worktree 里跑同一个测试文件）：

```powershell
flutter test --no-pub --update-goldens evidence/app-update/settings_capture_test.dart `
  --dart-define=CAPTURE_STAGE=before|after `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=<Flutter SDK>\bin\cache\artifacts\material_fonts\materialicons-regular.otf
```

## After（更新页各状态，新页面）

`screen_capture_test.dart` 用固定假状态驱动真实 `AppUpdateScreen` 组件，
视口与主题同上。基线 revision 没有这个页面，因此只有 After：

| 文件 | 状态 |
|---|---|
| `app-update-screen-idle.png` | 未检查，显示本机版本与"检查更新" |
| `app-update-screen-available.png` | 发现新版本（版本号、大小、下载并安装） |
| `app-update-screen-downloading.png` | 下载中（进度条、已下载/总量、取消） |
| `app-update-screen-ready.png` | 已下载并校验，等待安装 |
| `app-update-screen-permission.png` | 已下载但缺"安装未知应用"授权（去允许安装） |
| `app-update-screen-installing.png` | 已调起系统安装程序 |
| `app-update-screen-uptodate.png` | 已是最新版本 |
| `app-update-screen-failed.png` | 失败原因与重试 |

```powershell
flutter test --no-pub --update-goldens evidence/app-update/screen_capture_test.dart `
  --dart-define=CAPTURE_MODE=idle|available|downloading|ready|permission|installing|uptodate|failed `
  --dart-define=CAPTURE_CJK_FONT=... --dart-define=CAPTURE_ICON_FONT=...
```

## 验证边界（诚实说明）

- 以上截图来自真实应用组件的渲染（widget 捕获），不是设计稿。
- 宿主侧清单/下载路由有真实 HTTP 服务器测试（`apps/host/test/app_update_module_test.dart`），
  客户端下载校验有真实 HTTP 测试（`apps/client_flutter/test/app_update_api_test.dart`）。
- **Android 端未产出整机 APK**：Gradle 的 `:app:compileDebugKotlin` 任务在本机反复停滞
  （网络重置 + 资源受限），`--offline`、`--no-daemon`、in-process Kotlin 三种方式均未完成。
  作为替代，新增的 `AppUpdateInstaller.kt` 已用本机缓存的 Kotlin 2.4.20 编译器
  **独立编译通过**（classpath：android-36 `android.jar` + `androidx.core:core:1.13.1`
  + kotlin-stdlib，产出 `AppUpdateInstaller.class`），确认 `FileProvider`、
  `canRequestPackageInstalls`、`ACTION_MANAGE_UNKNOWN_APP_SOURCES` 等 API 与导入全部可解析。
  `MainActivity.kt` 的改动只是对该类方法的委托调用。整机 APK 构建与真机安装路径
  仍由 CI 的 release 构建与后续真机验收覆盖；本 PR 不声称已完成真机端到端验证。
