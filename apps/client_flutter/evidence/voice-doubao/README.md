# 语音朗读 Before / After（Android 模拟器）

本目录保存同一台 Android 模拟器、同一账号、同一会话、同一视口与主题下的 Before / After 截图，
用于证明“本人 AI 私聊里 AI 文字消息可朗读（火山豆包 TTS，客户端只拿音频字节）”这一 UI 变更。

## 测试环境

- AVD：`Flutter_API_36`，Android 16 / API 36，`x86_64`，无 Play Store。
- 视口：1080 × 2400，420 dpi；浅色主题；系统动画关闭；模拟器以 `-no-audio` 启动（全程无声音）。
- 应用：debug x86_64，`versionName=1.0.1`，`versionCode=2`，`minSdk=26`，`targetSdk=36`，同一调试签名。
- 宿主：隔离的本机合成宿主（独立数据目录）；账号、AI 与两条 AI 回复为合成数据；宿主已配置本机
  豆包语音厂商（`GET /api/v1/voice/vendor-status` 返回 `ttsConfigured=true`、
  `defaultSpeakerConfigured=true`）。真实豆包 TTS 的静音合成证据在工单内部（不随仓库分发）。

## 版本与 APK

| 组 | 版本 | APK SHA-256 | 大小 |
|---|---|---|---|
| Before | 由 `origin/main` `07e87bd` 构建（本变更之前的聊天客户端树；`9772fc8`/`f3b8a99` 的聊天/朗读相关文件与之相同） | `E42DBC000620E1205C63EC2D1AEE86416A9F03A6EA488DDE624F15D60DAB4FC7` | 162,104,603 B |
| After | 由本 PR 的客户端提交构建（其后只合并 main #198/#199；#199 仅新增 companion 页面/设置入口，未改聊天与朗读组件） | `EFDF1C3F32E7606480D6C9F140520E0C10EDA106AAC3096F669C328235929525` | 162,117,467 B |

两组 APK 均为 `flutter build apk --debug`，构建机同一 Windows x64 + Flutter 3.50.0 / Dart 3.14.0。

## 截图

| 场景 | Before（`07e87bd` 客户端树） | After（本 PR 客户端） | 内容 |
|---|---|---|---|
| 本人 AI 私聊 | `before-main-07e87bd-chat.png` | `after-feature-chat.png` | 同一会话两条 AI 回复；After 在“收藏消息”上方新增“朗读”（喇叭图标）入口。Before 无该入口。 |

- 截图步骤：安装对应 APK（After 覆盖安装保留同一应用数据）→ 打开“聊天下 → 私聊（已连接）”→
  停在会话底部同一位置 → `adb exec-out screencap -p` 原图保存。
- 状态栏时间 Before 5:23 / After 5:25，其余状态（5G、信号、电池）一致；内容与滚动位置一致。
- 未点击“朗读”：本工单要求开发/测试期间不得实际发声，因此截图只验证入口与布局，
  不验证真实音频输出；启动/后台原生播放通道的行为由客户端 mock 测试覆盖。

## 观察（诚实边界）

- 朗读按钮出现条件：Android 播放通道可用 + 宿主 `vendor-status` 为已配置 + 该消息来自当前账号拥有的
  AI（`GET /accounts/me/ai` 中 `disabled=false`）+ 纯文本、未撤回、非本人发送。
- 本证据为**模拟器**级；未在 Android 真机验证音频输出、AEC/打断等通话链路，也未做 Windows 朗读播放。
- 两组 APK 均早于 main #199（记忆陪伴）的客户端文件合并；#199 只新增 `features/companion/*` 页面与设置入口，未改
  `chat_pane.dart`、朗读 DTO/runtime 与原生播放通道，故本页“同一会话/同滚动位置”的朗读入口对比仍成立。
  若之后 main 改写聊天 UI，需要按新的 base 重新构建并重拍。
- 对比基线：本 PR 的 base main 为 `f3b8a99`；截图 Before 使用 `07e87bd` 的聊天客户端树（见上表），
  After 使用本 PR 的客户端提交（PR head 只多出 main #198/#199 合并提交与文档提交）。
  通话音视频管线、音色工作台写入、群语音房不在本切片。
