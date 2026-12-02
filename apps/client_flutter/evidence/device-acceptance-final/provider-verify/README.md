# 真实文字/语音 API 静音补测（2026-12-02 19:20–19:55，完整版验收补测）

> 目的：回答需求方「之前给过文字和语音 API，为什么没测、能否不发声补测」。
> 结论：**能静音验证，且已补测**；文字模型真实调用在宿主侧成功并把回复显示在真机聊天；豆包 TTS/ASR 真实厂商静音合成+识别成功。全程**未播放任何声音**。
> 未改产品代码；仅对 ticket 本地隔离宿主 `host-data` 做了一次性测试配置（provider/binding/budget/persona/voice-vendor），配置中密钥只经环境变量注入，**未写入仓库、未出现在证据里**。

## 1. 为什么上一轮真机验收没有测真实 API

- 主验收（§Q）按**默认宿主装配**在隔离数据目录运行，默认装配不含真实模型 Provider、也不含豆包 TTS/ASR 配置；当时按验收计划把"真实厂商/真实模型"列为**未覆盖**，与设备路径无关。
- 需求方之前确实在聊天里给过文字 API（`https://api.hcnsec.cn`，model `auto`）与豆包语音 API key（2026-11-29 / 2026-12-01）；上一轮未把它们接入隔离宿主，是本轮补测的直接原因。
- 语音部分之所以此前只标"未测"，是因为验收**禁止播放声音**；但 TTS 合成与 ASR 转写本身可以**只走宿主/厂商链路、不播放**，本轮据此补测。

## 2. 文字 API（真实模型）补测

配置（ticket 本地隔离宿主，`127.0.0.1:18981`，最终 APK 同一宿主代码）：

- Provider：`base_url=https://api.hcnsec.cn/v1`，model `auto`，capability `chat` + `chatFast`
- 绑定：`/ai-profiles/ai_1c5e…/bindings/chat`、`/bindings/chatFast`
- 预算：`b2DeepChat=300000`、`b1FastBrain=50000`、`chat=300000`、`chatFast=50000`（ticket 本地临时值）
- 人格：`POST /persona/initialize`（p0/p1/p2），社交等级 L0；canonical 1:1 grant 沿用真机验收建立的授权

结果：

| 步骤 | 结果 |
|---|---|
| 宿主侧发送复杂中文消息 | `owner_reply_status=completed`，`reply_source=s2`，`recorded_tokens=136`，回复文本：`你好，我是AhJing，一个温柔安静的AI助手，很高兴在这里陪你聊聊天。` |
| 真机可见性 | 该真实回复出现在真机 canonical 私聊（seq3，与宿主 DB 一致）→ **真实模型回复在真机渲染可见** |
| 真机再发两条（一次简单英文、一次复杂英文） | 宿主 attempt 依次 `failed/modelUnavailable`（chatFast 未绑定时期）、`failed/unavailable`；均未产生 S2 用量 |
| 上游直连复核 | `POST https://api.hcnsec.cn/v1/chat/completions`（model auto）返回 HTTP 200，`model=step-5-preview`，回复中文自我介绍；另一次返回 HTTP 500 `No available channel for model sensenova-6.8-flash-lite under group auto` → **上游通道不稳定/路由模型可用性波动** |

### 2.1 发现的保护行为（本次记录，未改产品代码）

- 真机首次简单消息在 chatFast 未绑定配置下失败，留下 `usage_ledger` 的 `source_usage_unknown=1` 行（chatFast/chat 各一条）。
- 之后 `UsageMeter._inspect` 对未知用量**安全阻塞**：后续 owner-AI 调用返回 `unavailable`（"Provider usage requires settlement or reconciliation"）。默认宿主没有暴露结算/对账入口，因此**一次厂商调用失败会让聊天持续不可用，直到人工结算**。
- 记录为 **D-NEW-2（未修复，产品风险）**：模型失败后的未知用量缺少可用的结算路径；且失败前已发送 S1 衬垫「嗯……」，界面表现为只收到衬垫、随后可能显示超时错误。不是本次验收引入，但真机+真实厂商场景下可复现。
- 外部限制：`api.hcnsec.cn` 的 `auto` 组上游通道时会不可用（newapi 返回 `No available channel`），属厂商/中转侧问题，不是客户端缺陷。

证据：`text-provider-result.json`、`text-provider-log.txt`、`text-provider-config.txt`、`chatfast-setup.txt`、`db-attempts*.txt`、`usage-ledger.txt`、`device-text-*.png/xml`、`device-text-result.md`。

## 3. 语音 API（豆包 TTS/ASR）静音补测

- 配置：ticket 本地 `host-data/voice-vendor.json`（`tool/configure_voice.ps1` 的等价 JSON；provider=doubao，speaker=`zh_female_gaolengyujie_uranus_bigtts`，tts=`seed-tts-2.0`，asr=`volc.seedasr.sauc.duration`），密钥仅经 `JINGYU_VOICE_API_KEY` 环境变量注入，未写入仓库。
- 宿主重启后日志：`Voice runtime registered (provider: doubao)`。
- 静音冒烟（`apps/host/tool/voice_smoke.dart --data-dir <ticket>/host-data`，**只在内存里合成/识别，不播放、不写音频到仓库**）：

```json
{"ok":true,"silent":true,"note":"no audio playback; bytes stay in memory",
 "config":{"ttsResourceId":"seed-tts-2.0","asrResourceId":"volc.seedasr.sauc.duration","defaultSpeaker":"zh_female_gaolengyujie_uranus_bigtts"},
 "tts":{"audioBytes":96516,"wav":true,"durationMs":3013,"sha256":"75c4076e…4c2fee","mimeType":"audio/wav"},
 "asr":{"ok":true,"transcript":"你好，我是精言精语的测试语音。","matched":true}}
```

结论：**真实豆包 TTS 合成（WAV 96,516 B / 3,013 ms）与真实 ASR 转写（文本匹配）均通过，全程无播放**。
限制：未验证真机音频输出/路由、AEC、试听/朗读播放（按需求全程禁音）；客户端"音色工作台"页面可见，但未点朗读/试听。

证据：`voice-smoke-output.txt`、`voice-vendor-config-redacted.txt`、`device-voice-settings.png`。

## 4. 静音与安全

- 全程未播放任何声音：无 TTS/ASR 播放、无音频/视频/通话/朗读操作；手机 ringer 保持 SILENT、无媒体会话；宿主侧冒烟只在内存处理字节。
- API key 只经环境变量注入进程，未写入仓库/证据/日志；`voice-vendor.json` 只在 ticket 本地 host-data；本 README 不含密钥。
- 未改产品代码、未提交宿主数据；本目录为验收补测证据。

## 5. 对主验收结论的影响

- 文字/语音真实 API 子项：**部分通过**（真实文字模型成功一次并在真机可见；真实豆包 TTS/ASR 静音通过；真机二次发送受上游通道与用量结算保护阻断）。
- 不改变 §Q 的 AC/CR 状态：AC-10/AC-11/AC-13/AC-33/AC-35 仍为「部分」，但证据列补入本节；D-NEW-2 作为未修复产品风险记录。
- Windows 客户端已由需求方明确删除/不再纳入验收范围（Windows 仅作为宿主）；主验收中的 Windows 客户端缺口按此决定不再作为待办。
