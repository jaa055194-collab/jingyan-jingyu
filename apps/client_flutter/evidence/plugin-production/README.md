# 插件生产装配与 UI 前后证据

## 基线与口径

- Before：GitHub `main` `4749d65f31b5bc0e7a36c27854b98cd5eb6466e4`，独立 `baseline-work` worktree；本地基线提交 `9d6106d`，与远端 tree `5133297ad951ec9cc13ee50383c26f7cd8c5e71f` 逐 blob 校验一致。
- After：本 ticket `agent/plugin-production-wiring-e1bb92698d6e` 的应用工作树；最终 commit SHA 在 PR 描述中记录。
- 同一合成包、同一 fixture、DPR 1、text scale 1、浅色，移动 `412×915`，桌面 `1280×800`。所有图片由真实 Flutter widget 的 `RenderRepaintBoundary.toImage` 生成。
- 网络使用有界 fake transport；签名使用真实 Ed25519。没有访问公网服务器、真实发布者、用户数据或实体设备。这些不是 Android 真机、WebView、公网市场或发布签名运营证据。
- `before/after-*.png` 文件名中的 `after` 是复用既有基线捕获器的固定文件名，不代表该图片是候选实现；目录和下方对照表才是语义来源。

## 对照

| 场景 | Before | After |
|---|---|---|
| 安装/更新：没有签名信息 → 可信 keyId 与包身份绑定 | [基线安装预览](before/after-plugin-install-preview-412x915-light.png) | [已验证安装预览](after/after-plugin-install-preview-412x915-light.png) |
| 本地市场 → 同一市场保留本地条目并增加显式远程索引 | [基线市场](before/after-plugin-market-412x915-light.png) | [候选市场](after/after-plugin-market-412x915-light.png) |
| 远程结果：索引声明明确未验证 | 基线无远程入口（见上一行） | [远程结果（滚动至结果）](after/after-plugin-remote-index-412x915-light.png) |
| canonical `cardType` 原文本回退 → host 文本卡片 | [基线卡片回退](before/message-card-412x915-light.png) | [候选消息卡片](after/message-card-412x915-light.png) |

桌面及深色辅助截图保留在同目录。动态卡片 Before 的“安静的海浪”是既有 `body.text` 回退，不是候选卡片；After 的标题/文本来自同一 canonical 合成消息。

## 复现

在 `apps/client_flutter` 下运行捕获器，分别对独立基线和候选目录执行：

```powershell
flutter test --no-pub evidence/plugin_ui_capture_test.dart `
  --dart-define=CAPTURE_OUT=<本证据目录/before 或 after> `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\msyh.ttc `
  --dart-define=CAPTURE_ICON_FONT=<Flutter>\bin\cache\artifacts\material_fonts\materialicons-regular.otf

flutter test --no-pub evidence/plugin_message_card_capture_test.dart `
  --dart-define=CAPTURE_OUT=<本证据目录/before 或 after> `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\msyh.ttc `
  --dart-define=CAPTURE_ICON_FONT=<Flutter>\bin\cache\artifacts\material_fonts\materialicons-regular.otf
```

卡片捕获器对基线的动态注册拒绝作显式捕获；其余 fixture 与捕获条件相同。业务自动化见 `test/plugin_*` 与 `docs/plugins/11-plugin-production.md`。
