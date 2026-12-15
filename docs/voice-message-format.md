# 语音消息格式契约与新旧端兼容矩阵（v4.3 协议修订）

> 审核项：P2-13「Android 语音消息实际上传格式与 FR-19 不一致」。
> 决策：2026-12-15 业主确认 **2B——保留 WAV，修订规格并明确大小与兼容矩阵**（不改 Android 录音编码，不引入 AAC 转码）。
> 修订记录：**v4.3（2026-12-15）** FR-19 语音消息容器由「统一 AAC-LC 单声道 48k `.m4a`」修订为「Android 录音与聊天留存为 16 kHz 单声道 16-bit PCM `.wav`；AAC-LC 单声道 48 kHz `.m4a` 作为历史/其它来源容器继续兼容读取与播放」。

## 1. 边界：聊天留存格式 = 录音格式 = 转写输入

- **聊天留存**：Android 录音端直接产出 16 kHz、单声道、16-bit PCM、标准 44 字节 WAV 头（RIFF/WAVE + `fmt ` + `data`），≤ 60 s（`VoiceRecorder.kt`）。
- **转写输入**：复用同一份 WAV（宿主 `/api/v1/voice/transcription`，16 kHz 单声道 16-bit PCM WAV 或裸 PCM，≤ 2 MiB、≤ 60 s；厂商适配器按 16 kHz/单声道/16-bit 校验）。**不做转码**。
- **AAC-LC `.m4a`**：不是 Android 现行产物；作为历史/其它来源容器继续被附件层与客户端读取/播放。转写只接受 WAV/PCM，`m4a` 消息不提供转写（诚实显示不可用，不静默转码）。

## 2. 契约常量（与代码一致）

| 项 | 值 | 代码位置 |
|---|---:|---|
| 录音采样率 | `16000` Hz | `apps/client_flutter/android/.../VoiceRecorder.kt`（`SAMPLE_RATE = 16000`）、`VoiceClip.sampleRateHz` |
| 声道 / 位深 | 单声道 / 16-bit PCM | 同上（`CHANNEL_IN_MONO`、`ENCODING_PCM_16BIT`） |
| 最大时长 | `60000` ms（60 s） | `VoiceRecorder.kt`（`MAX_DURATION_MS = 60000`）、`VoiceClip.maxDurationMs` |
| 最大时长文件大小 | `1920044` B（44 + 16000×2×60） | 60 s 上限低于转写上限 `2097152` B（2 MiB） |
| 语音消息读取/回放上限 | `8388608` B（8 MiB） | `MessageVoice.maxBytes`（`apps/client_flutter/lib/net/voice_message_api.dart`） |
| 转写输入上限 | `2097152` B（2 MiB） | `VoiceTranscriptionApi.maxBytes`；宿主 `VoiceModule.maxTranscriptionBytes = 2 * 1024 * 1024` |
| MIME | `audio/wav`、`audio/mp4` | `MessageVoice.allowedMimes`；宿主附件 `_voiceMimeTypes`、`transcriptionMimeTypes` |
| 容器头校验 | WAV：RIFF/WAVE、PCM、单声道、16000 Hz、16-bit、`data` 精确等于负载；MP4：`ftyp` 盒（`M4A `） | `MessageVoice._hasWaveHeader/_hasFileTypeBox` |
| 附件层上界 | 声明单文件 ≤ 128 MiB、语音预览 ≤ 8 MiB | `docs/host-android-compatibility.md` §4、`attachments.dart` |

## 3. 新旧端兼容矩阵

| 场景 | 录音/发送 | 读取/回放 | 转写 |
|---|---|---|---|
| 新客户端 + 新宿主 | WAV（16 kHz 单声道 16-bit，≤60 s）→ `audio/wav` 附件 | WAV 与历史 `audio/mp4` 均可 | WAV 可转写；`m4a` 诚实不可用 |
| 新客户端 + 旧宿主（已支持 `audio/wav` 附件与 `/voice/transcription`） | 同上 | 同上 | 旧宿主缺转写路由时诚实失败，不阻塞播放 |
| 旧客户端（只产/只读 `m4a`）+ 新宿主 | `audio/mp4` 继续被接受 | 继续可读可播 | 无（`m4a` 不转写） |
| 历史 WAV 语音消息 + 任一端 | — | 继续可读可播 | 可转写 |
| 历史 AAC-LC `m4a` 语音消息 + 任一端 | — | 继续可读可播 | 不可用（诚实提示） |

兼容要点：MIME 白名单同时保留 `audio/wav` 与 `audio/mp4`；客户端 `MessageVoice` 对两种容器分别做头部/摘要/长度校验；宿主附件与转写路由只接受上述 MIME，不做隐式格式探测或转码；旧消息不迁移、不重写。

## 4. 自动化验证

- `apps/client_flutter/test/message_voice_wav_test.dart`：合成 300 ms（4,800 样本）与最大 60 s（960,000 样本）WAV，断言文件头（PCM/单声道/16000 Hz/16-bit）、时长、MIME、长度上界；拒绝 48 kHz、双声道、8-bit 的 PCM WAV；保留历史 `audio/mp4` 接收。
- `apps/client_flutter/test/voice_transcription_api_test.dart`：60 s 最大时长 WAV（1,920,044 B）经转写 API 发出；结构合法但超过 2 MiB 的 WAV 在发请求前被拒。
- `apps/client_flutter/test/voice_format_contract_test.dart`：规格 FR-19、本文件与客户端常量（采样率/时长/上限/MIME）三方一致性守卫。
- 既有：`voice_message_recording_test.dart`（录音→上传→发送流程）、宿主 `voice_test.dart`/`voice_routes_test.dart`（转写路由/格式边界）。

复跑（在本工作树 `apps/client_flutter` 下）：

```powershell
flutter test --no-pub test/message_voice_wav_test.dart test/voice_transcription_api_test.dart test/voice_format_contract_test.dart
```

## 5. 未做 / 限制（诚实记录）

- 不在 Android 端生成 AAC-LC；也不对历史 `m4a` 转码。若未来需要播放之外的 `m4a` 转写，需另行设计转码链路。
- 波形展示、上滑取消的完整手势、<300 ms 误触、变速播放（0.5–2.0x）、续播记忆仍未实现（FR-19 既有缺口，见 `docs/requirements-traceability.md` REQ-089）。
- 真实 Android 设备的麦克风录音、音频路由与回放未在本修订中验证；本文的自动化为合成音频与组件/路由级验证，真机验收另行记录。
