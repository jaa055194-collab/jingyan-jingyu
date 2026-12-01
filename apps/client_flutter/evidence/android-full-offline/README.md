# 已配置 Android 日常离线：Before / After

## 基线与共同条件

- Before：`54adf6d6db3eeadbb33d90d432f0339d17af5ec7` 的独立 worktree，未混入候选实现。
- After：`agent/android-full-offline-0bed86a9cb05` 本文件所在候选提交。
- 私聊与语音：390×844、DPR 1、浅色主题、同一 CJK/Material Icons 字体、同一合成会话；真实生产 Widget，headless Flutter。
- 住宅：390×844、DPR 1、浅色、同一 three.js demo fixture；真实 headless-Edge WebGL，不是平面图或后期合成图。
- 所有名称、模型和密钥都是合成值，无真实账号、会话、媒体或厂商凭据。捕获和测试没有播放音频；语音 After 特意不接播放器，因此显示“只显示字幕”，这不是生产播放失败的证据。

## 对比

| 场景 | Before（基线源码） | After（候选源码） |
|---|---|---|
| 本人 AI 私聊：待同步标签、无本机语音入口 → 仅本机标签与语音入口 | ![before private](before-private-chat-390x844-light.png) | ![after private](after-private-chat-390x844-light.png) |
| 宿主不可用时的语音页：未接线、不能开始 → 本机直连 ASR→聊天→固定音色 TTS（字幕与状态，静音捕获） | ![before voice](before-voice-call-390x844-light.png) | ![after voice](after-voice-call-390x844-light.png) |
| three.js 世界：街区外景 → 进入自己的房间与家具 | ![before home](before-home-390x844-light.png) | ![after home](after-home-390x844-light.png) |

语音 Before 的 `VoiceCallScreen` 使用与宿主不可达一致的未接线状态；After 使用真实 `OfflineVoiceCallRoute` 和 `OfflineVoiceCallHost`，以内存 fake ASR/chat/TTS 完成一句状态链，未创建播放器。私聊两侧使用各自的 `AndroidPrivateAiScreen`，候选只追加显式语音回调和 `localOnly` 状态，不把新截图当作旧实现。

## 复跑

在两个 worktree 的 `apps/client_flutter` 下，分别运行 `evidence/android_full_offline_private_capture_test.dart` 与 `evidence/android_full_offline_voice_capture_test.dart`，传入：

```powershell
--dart-define="CAPTURE_PATH=<绝对输出路径>" `
--dart-define="CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf" `
--dart-define="CAPTURE_ICON_FONT=<Flutter SDK>\bin\cache\artifacts\material_fonts\MaterialIcons-Regular.otf"
```

住宅在两个 worktree 的 `packages/jingyu_street3d_web` 下运行：

```powershell
node scripts/smoke.mjs <before.png> 390 844
# 候选：
$env:STREET3D_HOME = '1'
node scripts/smoke.mjs <after.png> 390 844
```

`STREET3D_HOME` 是捕获专用标志，避免与操作系统 `HOME` 冲突。

## 验证边界

- 本证据不包括零宿主首次安装；用户已明确首装不在本票范围。
- 直连模型/ASR/TTS 仍需要公网服务；截图不代表真实厂商或实体手机麦克风、音频路由、AEC 已验收。
- 家具使用本机基础几何，不是下载的资产专用模型；未据此承诺实体机帧率。
- Android 模拟器原生 Keystore 与 WebView 集成检查见 `integration_test/offline_daily_native_test.dart`；它与上述 headless 证据分别记录，不互相替代。
- 本机执行 `flutter test --no-pub integration_test/offline_daily_native_test.dart -d <API-36-emulator> --timeout=180s`：Keystore 与原生 WebView 两项均有**独立通过**记录。Keystore 用例通过；WebView 在并发构建时曾首帧超时，随后独立诊断复跑通过，日志中的渲染进程销毁发生在用例结束阶段。覆盖不可达 loopback 宿主下的真实 Keystore 聊天/语音配置恢复与原生 WebView 本机默认自宅渲染。未连接实体手机；测试未播放音频或调用真实厂商。首帧启动等待仍需实体机复验。
