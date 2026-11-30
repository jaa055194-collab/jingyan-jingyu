# 阶段六：语音消息录制/发送/转写（FR-19）—— 证据

**状态：After 捕获已完成（headless widget render）。** 语音录制（16kHz 单声道 16-bit WAV）、发送、
播放复用与「转文字」是纯新增能力；基线（rebase 后 PR 基底 `043c5e0`；旧基线 `fa83b0a` 同样）有语音播放控件
但无录制/转写入口。After 图见下表，Before 在基线不可达（如实说明）。

## 场景

| 场景 | 界面类型 | Before | After | 说明 |
| --- | --- | --- | --- | --- |
| 语音录制控件（空闲） | 纯新增 | 基线不可达 | [after-voice-recorder-idle](<after-voice-recorder-idle-390x844-light.png>) | `record-voice` / `record-voice-start`（麦克风按钮） |
| 语音录制控件（录音中：计时/停止/取消） | 纯新增 | 基线不可达 | [after-voice-recorder-recording](<after-voice-recorder-recording-390x844-light.png>) | `record-voice-timer` / `record-voice-stop` / `record-voice-cancel` |
| 转写动作（空闲） | 既有气泡新增动作 | 基线不可达 | [after-voice-transcription-idle](<after-voice-transcription-idle-390x844-light.png>) | `transcribe-<id>`「转文字」 |
| 转写结果（仅本机内存） | 纯新增 | 基线不可达 | [after-voice-transcription-result](<after-voice-transcription-result-390x844-light.png>) | `transcript-<id>` + 「转写结果 · 仅本机内存」 |
| 转写失败（诚实提示） | 纯新增 | 基线不可达 | [after-voice-transcription-failure](<after-voice-transcription-failure-390x844-light.png>) | `transcribe-failure-<id>`「转写暂不可用，语音仍可播放。」 |
| 聊天页：语音气泡播放/转文字 + composer 录音动作 | 既有界面改动 + 新增动作 | 基线不可达 | 见 [群工具证据 after-chat-group-flash-voice](../group-tools/README.md) | 合成 `ShellMessage` + `_AfterChatModel`（声明 `supportsVoiceRecording`/`supportsVoicePlayback`） |

## 证据约定

- 视口 **390 × 844 logical，DPR 1，浅色**；字体 SimHei + Flutter Material Icons；
  platform channel 使用 fake（**不真实录音/播音**），转写回调为 fake（空闲/成功/失败三态）。
- 驱动：`evidence/group-tools/group_tools_after_capture_test.dart`（after-only），`CAPTURE_OUT=<dir>`。
- 复现命令与字体/依赖 SHA-256 见 [群工具证据 README](../group-tools/README.md) §4/§5。

| PNG（均 390×844） | SHA-256 |
| --- | --- |
| after-voice-recorder-idle-390x844-light.png | `1159CD68BECD607126EF5ED11EC467A225D68ADD7881F8EE04C5E8126DAFD49A` |
| after-voice-recorder-recording-390x844-light.png | `9221B7BE86A816CA27DD809BCD8C3095FB5AF321DB24321DB74E602CF34C7822` |
| after-voice-transcription-idle-390x844-light.png | `CCEC2EDC67183C3359D7D2B5E1E9E2B988A2EE29EA57689C9B8FC57103F36BB6` |
| after-voice-transcription-result-390x844-light.png | `6089CDD7F1E4BE72C01CF20232E5F368DCC204A89D164491EEBD4D3ADDCF40CA` |
| after-voice-transcription-failure-390x844-light.png | `482645048F92D037B16FF34F5F23169144E040322152112F94A472049DCDAD1D` |
| 驱动 SHA-256 | `E52806ACE24F2AE39302B9E5B86485C6C4C98216B45F7D69D612FC917A92BE10`（after-only 驱动） |

## 诚实限制

1. **Headless widget 渲染，不是真机截图**。证据验证 UI 状态与 fake 通道命令顺序，**不是音频质量、
   WAV 兼容性或 ASR 准确率证据**。
2. 语音消息使用 16kHz 单声道 16-bit WAV PCM（契约 §8.1 允许限制），不是 FR-19 的 AAC-LC 48k `.m4a`；
   波形/变速/续播记忆不在本切片。
3. 真机音频输出、真实 `AudioRecord` 权限/录制、真实宿主 ASR（本机未配置豆包语音时 `/voice/transcription`
   诚实返回 503）均不在本证据范围；未连接真实宿主。
4. 既有已知失败（旧基线 `fa83b0a` 全量）：`message_favorite_action_test:169`、`runtime_voice_playback_test:413`、
   `voice_message_playback_test:164`；二次 rebase 后 PR 基底 `478a4ac` 全量由 Lead 重跑为 2183 passed / 3 skipped /
   20 failed（10×settings_chat_model_picker + 10×settings_persona_history_route，均为 main `478a4ac` 已有失败，文件/测试名与 rebased 分支一致；本阶段新增 171 tests 全部通过），
   候选全量必须与基线失败对比，不得把既有失败当新回归或反之。
5. 真机（<redacted-device>）在证据捕获期间未连接；候选 APK 在模拟器上的冒烟只到「登录并进入群聊」
   （最终 APK `AA7424F7…` 重装后登录一次成功，但 App 仍为「离线」；群工具入口诚实显示
   「宿主未连接，群工具需要在线使用。」），录音/转写未在设备上走通（详见
   [群工具 README](../group-tools/README.md) §3/§7 与 `<ticket>/verify/PHASE-B-record.md`）；不声明设备验收。

> **二次 rebase 说明（2026-11-30）**：main 前进到 `478a4ac`（PR #205 阶段七语音与通话）后本目录 PNG 在
> `baseline-478a4ac` 与 rebase 分支（`7f066cc`）重摄；**全部 PNG 与上一次证据逐字节一致**。
> 最终候选 APK 为 `478a4ac`-rebase HEAD `7f066cc` 构建：`AA7424F7…` / 163,167,843 B（模拟器安装/启动/登录一次成功、仍离线，语音转写未在设备上走通）；全量测试（Lead）client 2183/3/20（20 个为 main `478a4ac` 既有失败）、host 2103/17/0；host_smoke 二次 rebase 后 77/77。
