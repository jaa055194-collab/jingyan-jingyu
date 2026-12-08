# 小入口（决策 7）Before / After 截图证据

- 分支 / 修订：`agent/small-entry/config-audit-9c0cc84fc4b9`（After），基线 `a286c53`（detached，Before）。
- 视口：390×844 逻辑像素，DPR 1，浅色。
- 驱动：[small_entry_capture_test.dart](small_entry_capture_test.dart)；同一份驱动在基线工作树复制运行，只使用基线已有公开 API。
- 字体：按运行参数加载 `C:\Windows\Fonts\simhei.ttf` 与 SDK `MaterialIcons-Regular.otf`。
- 输出方式：`RepaintBoundary.toImage()` 直接写 PNG；`--update-goldens` 仅按截图命令保留，驱动不比较/更新 golden。

## 运行

在 `apps/client_flutter`：

```powershell
flutter pub get --offline
flutter test --no-pub --reporter expanded --update-goldens `
  evidence/small-entry/small_entry_capture_test.dart `
  --dart-define=CAPTURE_STAGE=before|after `
  --dart-define=CAPTURE_DIR=<absolute evidence/small-entry directory> `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=C:\Users\hu888\AppData\Local\Programs\Flutter\flutter\bin\cache\artifacts\material_fonts\MaterialIcons-Regular.otf
```

状态页通过生产 `SettingsScreen` 的真实入口路由进入；传输层用内存 `HostConnection` 替身，Creative 解析、状态处理与 UI 都是生产实现。截图主题仅额外绑定 SimHei 到 headless 默认字体缺失的控件（chips/按钮），不改变颜色、字号或布局。

## PNG 清单

| 文件 | 场景 |
|---|---|
| [small-entry-login-failure-before-390x844-light.png](small-entry-login-failure-before-390x844-light.png) | 基线登录失败，仅错误，无重置指引。 |
| [small-entry-login-failure-after-390x844-light.png](small-entry-login-failure-after-390x844-light.png) | After 登录失败，显示「忘记密码请联系宿主管理员重置；客户端不提供自助重置。」 |
| [small-entry-report-authorization-before-390x844-light.png](small-entry-report-authorization-before-390x844-light.png) | 基线关系周报页，只读空态，无授权入口。 |
| [small-entry-report-authorization-after-390x844-light.png](small-entry-report-authorization-after-390x844-light.png) | After 关系周报页，显示统计授权入口与宿主当前状态。 |
| [small-entry-authorization-conflict-after-390x844-light.png](small-entry-authorization-conflict-after-390x844-light.png) | After 授权回读冲突：提交与宿主实际状态不一致时如实提示。 |

## SHA-256

```text
small-entry-authorization-conflict-after-390x844-light.png  241ea3bedea69b3bfa5d6ed53dd001ef0d5b2cf2b9f067acf886175ad9d52e33
small-entry-login-failure-after-390x844-light.png           1e51efa6e3f0a3545401ada7da8a1485266e494a9eea0071e282bd75a4cc0f84
small-entry-login-failure-before-390x844-light.png          5df8af34c2f9b70f4bb2085aee6500c022883ae7de73354510e67e0b11f9930f
small-entry-report-authorization-after-390x844-light.png    d5805c09907ef317bc71d131f568537bba51458f4333d6f25bfb61a4d6ac12f4
small-entry-report-authorization-before-390x844-light.png   01d772f9ce47575eb64e5f38b468cdb900b37507e31eb182ca859ad21e00e323
```

登录失败页为了露出新增指引会滚动到指引可见；Before 滚动到同一失败错误可见。状态页均从入口位置截取，Before 无入口、After 显示入口。
