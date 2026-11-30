# 插件 B1 运行接入 Before / After 证据

这些是 `flutter test` 的真实 Flutter widget 渲染（不是 mockup，也不是真机窗口截图），使用与既有 `../plugin-ui/` 证据相同的 fixture、字体和视口。

- **Before**：基线 main `5e34d728c15f46c8e1112c6ee70a430afc4eac29`，由 `../plugin_details_before_capture_test.dart` 在从该提交导出的 clean tree 中渲染。
- **After**：本分支，由 `../plugin_runtime_ui_capture_test.dart` 渲染。After 的 controller 打开测试专用的 `runtimeSupported`，因此可以显示 Android 页面插件的“运行页面插件”动作；它不执行 WebView，仅证明界面状态与文案。
- **视口**：`412x915`（手机）与 `1280x800`（桌面）；详情页含浅色/深色，插件中心为浅色。device pixel ratio 1。
- **状态**：同一个 `jingyu.demo.notes` 1.2.0 fixture，经真实 `PluginManager` 安装并启用；权限 `storage` / `ui.slot`，slot `settings.section` / `page.plugin`。不是用户数据。
- **详情页动作区**：`*-details-actions-*` 是同一详情页向下滚动后的截图，用来呈现底部动作与说明文字；`*-details-*` 是顶部安装信息。
- **字体限制**：Microsoft YaHei（`%WINDIR%\Fonts\msyh.ttc`）替代测试字体；Material Icons 来自 Flutter SDK。该限制与既有插件证据相同，不代表真机字体。

命名：

```text
before/after-plugin-center-installed-<size>-light.png
before/after-plugin-details-<size>-<theme>.png
before/after-plugin-details-actions-<size>-<theme>.png
```

复跑命令（Before 先解出基线树，并复制 `plugin_details_before_capture_test.dart`）：

```powershell
flutter test --no-pub evidence/plugin_details_before_capture_test.dart `
  --dart-define=CAPTURE_OUT=<abs dir> `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\msyh.ttc `
  --dart-define=CAPTURE_ICON_FONT=<flutter>\bin\cache\artifacts\material_fonts\materialicons-regular.otf

flutter test --no-pub evidence/plugin_runtime_ui_capture_test.dart `
  --dart-define=CAPTURE_OUT=<abs dir> `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\msyh.ttc `
  --dart-define=CAPTURE_ICON_FONT=<flutter>\bin\cache\artifacts\material_fonts\materialicons-regular.otf
```

真实 WebView 的运行证据不在这里，而由 `integration_test/plugin_page_android_test.dart` 在 Android 设备/模拟器上执行；两者不能互相替代。