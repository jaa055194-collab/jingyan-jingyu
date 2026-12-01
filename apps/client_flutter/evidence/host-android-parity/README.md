# 宿主 / Android 兼容性 Before–After 证据

- 基线：本地 `8a5496e`，其 tree `12ec5a49` 与 GitHub `main 21a0d23` 完全一致。
- 修复后：`agent/host-android-parity-581253eaedcd` 上本文件所在提交。
- 方式：把同一 `host_android_parity_capture_test.dart` 放入基线和候选的 `apps/client_flutter/evidence/`，分别以 `EXPECT_*` 声明该源码的旧/新行为。不是把新实现截图冒充基线。
- 公共条件：390×844、DPR 1、浅色、中文合成 fixture、同一 CJK/Material Icons 字体；headless Flutter，不是 Android 真机。
- 隐私：不包含真实账号、宿主正文、媒体、密钥或本机路径；截图里的名称和消息均为合成数据。
- 附件画面把同一合成 JSON 直接交给真实 `AttachmentMetadata.fromJson` 与真实页面，避免视觉驱动里的额外异步传输；真实回环 HTTP 请求/旧正文兼容由 `attachment_api_test.dart` 单独验证，不把该截图称为端到端网络证据。

| 同一场景 | Before：main 21a0d23 | After：本分支 |
|---|---|---|
| 旧同协议宿主没有 `GET /host`；刷新已经缓存的会话（离线 → 在线，创建群聊恢复） | ![before legacy](before-legacy-host-390x844-light.png) | ![after legacy](after-legacy-host-390x844-light.png) |
| 旧宿主在单条附件元数据响应中仍带 `extractedText`（读取失败 → 显示元数据，不显示正文） | ![before attachment](before-attachment-metadata-390x844-light.png) | ![after attachment](after-attachment-metadata-390x844-light.png) |

第一组同时由 `chat_pins_ui_test.dart` 的 `/host` 404 回归验证：核心聊天与置顶读取继续。第二组由 `attachment_api_test.dart` 验证：客户端请求 `includeExtractedText=false`，并兼容忽略旧宿主仍返回的正文字段；其他未知字段仍拒绝。宿主的默认响应和鉴权边界由 `attachments_test.dart` 回归。

## 复跑

在两个 worktree 的 `apps/client_flutter` 下执行；`OUT` 指向上表对应的输出目录。基线使用 `EXPECT_ONLINE=false` / `EXPECT_SUCCESS=false`，候选使用 `true`。

```powershell
flutter pub get --offline
$CJK = 'C:\Windows\Fonts\simhei.ttf'
$ICONS = '<Flutter SDK>\bin\cache\artifacts\material_fonts\MaterialIcons-Regular.otf'
flutter test --no-pub evidence/host_android_parity_capture_test.dart `
  --dart-define=CAPTURE_SCENE=legacy-host `
  --dart-define=EXPECT_ONLINE=false `
  --dart-define="CAPTURE_PATH=$OUT\before-legacy-host-390x844-light.png" `
  --dart-define="CAPTURE_CJK_FONT=$CJK" `
  --dart-define="CAPTURE_ICON_FONT=$ICONS"
flutter test --no-pub evidence/host_android_parity_capture_test.dart `
  --dart-define=CAPTURE_SCENE=attachment-metadata `
  --dart-define=EXPECT_SUCCESS=false `
  --dart-define="CAPTURE_PATH=$OUT\before-attachment-metadata-390x844-light.png" `
  --dart-define="CAPTURE_CJK_FONT=$CJK" `
  --dart-define="CAPTURE_ICON_FONT=$ICONS"
```

候选截图仅把两个 `EXPECT_*` 改为 `true`，文件名改为 `after-*`，其余参数不变。

这些截图证明同一应用源码在指定合成场景下的状态差异，不证明真实手机、HTTPS 反代、音视频通话或大媒体高并发性能已经验收。
