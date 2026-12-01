# 插件 B2 Before / After 视觉证据

这些 PNG 来自 `flutter test` 对真实应用 widget 的 `RenderRepaintBoundary.toImage` 捕获，不是 mockup，也不声称是真机 WebView 截图。fixture 全部为合成插件元数据，不含聊天正文或凭据。

## 主对照：详情页动作区

- 文件：`before/before-details-actions-412x915-light.png` 与 `after/after-details-actions-412x915-light.png`。
- Before：clean detached worktree，main merge `9f93df0cebc561f33fb148adb1ec140b4dc6a243`（含 #207）。
- After：本工单 `agent/plugin-b2-14edd8b40f28` 的候选代码；PR 描述记录实际 head SHA。
- 两边使用**同一个** `../plugin_b2_details_capture_test.dart` 源文件、同一个已安装并启用的 `jingyu.demo.config` 1.2.0 包、同一份权限 / slots / configSchema、412×915、DPR 1、浅色主题、默认字体倍率，并向下滚动到动作区。Before 只有运行/停用/卸载；After 同一位置新增“插件配置”，配置文案也同步更新。

## 新配置表单的补充 After

- `after/after-config-form-412x915-light.png`：手机、浅色、默认表单值。
- `after/after-config-form-1280x800-dark.png`：桌面、深色、同一表单状态。
- 由 `../plugin_b2_form_capture_test.dart` 使用真实 `PluginConfigScreen` 捕获；字段来自包内 schema，包含问候语、整数范围、枚举和布尔开关。

## 字体与复跑

中文使用本机 Microsoft YaHei 替代测试字体，Material Icons 来自 Flutter SDK；这与既有插件证据的限制一致。复跑时在 `apps/client_flutter` 下设置：

```powershell
flutter test --no-pub evidence/plugin_b2_details_capture_test.dart `
  --dart-define=CAPTURE_OUT=<输出目录> `
  --dart-define=CAPTURE_PREFIX=<before|after> `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\msyh.ttc `
  --dart-define=CAPTURE_ICON_FONT=<flutter>/bin/cache/artifacts/material_fonts/materialicons-regular.otf
```

Before 需先把同一驱动复制到上述 clean baseline worktree。After 表单把驱动换成 `plugin_b2_form_capture_test.dart`，无需 `CAPTURE_PREFIX`。

## 文件 SHA-256

| 文件 | SHA-256 |
|---|---|
| Before 详情动作区 | `2DB80DBE430C54231838F2697573D29231C6774B7AB2F5EE4E31E4B333318C22` |
| After 详情动作区 | `7BFC91216372768EFB24814A3F5E9E638C01A209B244DE8380A70DEFCED293B2` |
| After 配置表单 412×915 light | `E90191D7421B798FC4EEE89B2E5B8F67B2E7524A53CD3491F6AC20E9A511FDE1` |
| After 配置表单 1280×800 dark | `9D1C87998D2650EA9214796EC02DF5F9CA4AD94EEFAB77FBD2B1E08A5BFB55AC` |

Android 真实 WebView 的 B2 注册/清理由 `integration_test/plugin_b2_android_test.dart` 另行验证；不能用这些 widget PNG 代替设备结果。
