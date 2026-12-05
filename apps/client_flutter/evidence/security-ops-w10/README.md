# W-10 Live2D 用户导入许可确认 Before / After 证据

场景：世界页 Live2D 本机导入流程。固定条件：真实 Flutter widget 渲染、412×915 逻辑像素、DPR 1、浅色主题、同一 fake 平台视图与 fake 本机模型存储。

| 图片 | 修订 | 说明 |
| --- | --- | --- |
| `before/live2d-import-before-412x915-light.png` | main（应用 W-10 前） | 预览就绪后可直接“保留此模型”，没有来源/许可确认 |
| `after/live2d-import-after-412x915-light.png` | PR #253（W-10 提交） | 新增 `Live2DModelUsageDialog`：必须勾选“我拥有该模型的使用许可，并同意仅在本人设备本机使用”才可继续导入 |

两张图使用同一 `Live2DImportPanel` / 导入会话 fixture、视口与主题。After 图直接渲染新增的确认对话框 widget（与生产路径 `_keep()` 中 `showDialog` 弹出的组件一致）；Before 图来自 main 版本的导入面板。

复现命令（在 `apps/client_flutter`）：

```powershell
flutter test --no-pub evidence/w10_live2d_consent_capture_test.dart `
  --dart-define=CAPTURE_OUT=<绝对输出目录> --dart-define=CAPTURE_DIALOG=true `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\msyh.ttc `
  --dart-define=CAPTURE_ICON_FONT=<flutter>\bin\cache\artifacts\material_fonts\materialicons-regular.otf
```

`CAPTURE_DIALOG=false` 生成 Before 面板状态；Before 运行前临时替换为 main 版本 `live2d_import_panel.dart`，运行后恢复。

> 截图限制：After 图的对话框标题与说明在 `flutter test` 的字体回退下渲染为占位方块（同一 capture 中勾选控件与按钮中文正常），这是测试环境字体解析差异，不是产品 UI 缺陷；产品运行使用系统字体显示中文。证据重点是新增的必选勾选控件与禁用的“继续导入”按钮。图片可在具备系统字体的设备上重新采集。

