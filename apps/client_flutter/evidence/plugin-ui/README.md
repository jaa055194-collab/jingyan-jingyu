# 插件界面 Before / After 证据

这些是 `flutter test` 的真实 Flutter widget 渲染（非 mockup），不是真机窗口截图，也不连接宿主。

- Before：基线 **main `c0e585dc`**（PR #191「v2 设计系统」合并后的 main；其树与 PR #191 头 `f81d650` + PR #192 的合并结果一致，已用 `git write-tree` 与 main tree `a08d7677` 逐字节核对）的设置页，没有插件分区。在该基线的 detached worktree（ui-redesign-v4 ticket 的 f81d650 工作树）用 `plugin_ui_before_capture_test.dart` 渲染。
- After：本分支（新 main + 插件界面）的插件中心（已安装 / 私有市场 / 安装预览）与带「插件」分区的设置页；由 `plugin_ui_capture_test.dart` 渲染。
- 视口：`412x915`（手机）与 `1280x800`（桌面）；设置页含浅色/深色，其余页面为浅色。device pixel ratio 1。
- 字体：Microsoft YaHei（`%WINDIR%\Fonts\msyh.ttc`）作为文本字体，Material Icons 来自 Flutter SDK。已知 harness 限制：ChoiceChip 的文字在测试字体替换下显示为方框，真机系统字体正常（与 #191 证据相同的已知限制）。
- 测试数据：`../test/plugin_test_support.dart` 用真实 `buildPluginPackage` 构造 demo 插件包，经真实 `PluginManager` / `PrivatePluginMarket` 安装和加入市场；不是真实用户数据。
- 命名：`before-settings-<size>-<theme>.png`、`after-settings-<size>-<theme>.png`、`after-plugin-center-installed-<size>-light.png`、`after-plugin-market-<size>-light.png`、`after-plugin-install-preview-<size>-light.png`。

运行方式：

```powershell
flutter test --no-pub evidence/plugin_ui_capture_test.dart `
  --dart-define=CAPTURE_OUT=<abs dir> `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\msyh.ttc `
  --dart-define=CAPTURE_ICON_FONT=<flutter>\bin\cache\artifacts\material_fonts\materialicons-regular.otf
```

Before 的基线渲染命令见 `plugin_ui_before_capture_test.dart` 文件头注释。