# W-7 插件签名门禁 Before / After 证据

场景：本机安装一个**未签名**插件包时，`InspectedPluginInstallSheet` 的安装确认界面。
固定条件：真实 Flutter widget 渲染（非 mockup）、412×915 逻辑像素、DPR 1、浅色主题、同一 fixture（`buildTestPluginPackage()`）。

| 图片 | 修订 | 说明 |
| --- | --- | --- |
| `before/plugin-unsigned-install-412x915-light.png` | main（应用 W-7 前，`c5ccdb79` 的 `plugin_inspected_install_sheet.dart`） | 仅显示“未签名：无法验证发布者”，确认按钮直接可用 |
| `after/plugin-unsigned-install-412x915-light.png` | PR #253（W-7 提交） | 新增“我已知晓发布者未验证，仍要安装”逐次勾选；未勾选时确认按钮禁用 |

同一 fixture 在两种修订下都由 `test/plugin_test_support.dart` 生成；插件包字节、插件位、权限与文案上下文一致。

复现命令（在 `apps/client_flutter`）：

```powershell
flutter test --no-pub evidence/w7_unsigned_install_capture_test.dart `
  --dart-define=CAPTURE_OUT=<绝对输出目录> `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\msyh.ttc `
  --dart-define=CAPTURE_ICON_FONT=<flutter>\bin\cache\artifacts\material_fonts\materialicons-regular.otf
```

Before 图通过临时替换为 main 版本的安装面板文件后运行同一 capture test 生成，随后恢复本分支文件；未使用 mockup 或手绘。
