# M08 · voice：音色工作台、语音消息、通话、语音房

> 依据：v4.2 FR-19、FR-30～34、AC-11/13/21；口径 C-1。依赖：models、ai_core。
>
> 状态（2026-11-30，ticket a349c4f2）：真实火山豆包 TTS/ASR 已接入默认宿主（本机密钥、仓库零明文），
> 并打通"本人 AI 私聊文字 → 固定音色合成音频 → Android 客户端朗读"的最小用户路径；
> 通话音视频管线、音色工作台写 UI、群语音房仍未交付。此段不声明 FR-30/31/32 完整验收。

## 要写的文件

```text
apps/host/lib/src/voice/
  voice_module.dart        name 'voice'：档案读取/票据/通话 + 朗读/转写/厂商状态路由
  voice_profiles.dart      音色档案：导入质检、同意记录、revision、回滚
  voice_gateway.dart       TTS/ASR 统一入口；客户端只拿短期票据；本机默认音色懒绑定
  voice_ownership.dart     AI 归属 + 本人 AI 私聊会话 → AI 档案解析
  voice_audio.dart         WAV/PCM 元数据（时长/格式校验，纯本地）
  doubao_ws_protocol.dart  火山 v3 二进制帧编解码（TTS/ASR 共用）
  doubao_ws_transport.dart WebSocket 连接注入点（测试用本地假服务器）
  doubao_voice_config.dart 本机厂商配置（数据目录文件/环境变量，绝不进仓库）
  doubao_tts_adapter.dart  豆包双向流式 TTS（返回真实音频字节；失败只降文字）
  doubao_asr_adapter.dart  豆包大模型流式 ASR（bigmodel_nostream；整段转写）
  calls.dart               1v1 通话状态机：call_id 幂等、30s 未接、打断
  vision_guard.dart        抽帧脱敏管线入口（FR-33；尚未创建）
  voice_rooms.dart         群语音房：进出、旁听转写候选、点名（尚未创建）
apps/host/test/
  voice_test.dart / voice_routes_test.dart / voice_profile_store_contract.dart
  doubao_tts_adapter_test.dart / doubao_asr_adapter_test.dart
  doubao_voice_config_test.dart / voice_host_assembly_test.dart
apps/host/tool/voice_smoke.dart   静音真实厂商自检（只合成/识别字节，不播放）
tool/configure_voice.ps1          本机密钥写入脚本（只写数据目录、只打印脱敏摘要）
```

## 规则

1. 不做本地 TTS。每个 AI 固定 `provider + model + voice_id + 参数`；厂商故障只降文字，**不换音色、不跨厂商**（FR-30）。
   本机默认音色只在首次使用时创建一个固定档案（revision 1），后续配置变化不会自动改已绑定音色。
2. 音色导入：10–30s、单声道、≥16kHz；必须带 `consent_ref`；删除时保留同意记录，不保留音频明文（FR-31）。
3. 客户端永不接触厂商 key；试听与合成都走宿主，客户端只拿 5 分钟有效的会话票据（NFR-06）。
   豆包 Key 只从本机数据目录文件或环境变量读取，不出现在响应/日志/错误/仓库。
4. 通话：服务端只推音频 + 语义口型/表情参数，客户端本地渲染形象；原始音视频不落盘（FR-32）。
5. 打断：取消 LLM、清 TTS 队列、停播；被截断的话标"中途被打断"，不写成完整发言。
6. 视觉：只在开口、打断、帧差超阈值、用户说"你看这个"时抽 1–3 帧；先人脸像素化、文字 PII 抹除、去 EXIF，再送视觉模型；画面理解不落历史、不作事实（FR-33）。
7. 语音房：不录存音频；AI 旁听转写进群记忆候选（pending）；旁听范围与确认人由房主设定（口径 C-1）。
8. 朗读/转写边界：只对当前账号拥有的、已授权的本人 AI 私聊开放朗读；文本 ≤500 字符、音频 ≤2 MiB；
   转写只接受 16kHz 单声道 16-bit WAV/PCM、单次 ≤2 MiB/≤60s；不落盘原始音频、不记录内容。

## 验收

- [x] AC-11（子集）同一 AI 固定 provider+voice_id；真实豆包 TTS 合成返回音频字节；厂商失败只降文字且 voice_id 不变；本机默认音色懒绑定只创建一次（host 单测/假 WS 服务器）。
- [x] AC-11（子集）参数变更产生新 revision、可回滚（既有 `voice_test.dart`；未接 UI）。
- [ ] AC-11 到期提醒/保活、真实音色创建/试听/A-B、客户端音色工作台写入（未实现）。
- [ ] AC-13 打断后 LLM 请求被取消、TTS 队列为空；被截断发言带标记（状态机既有测试；真实通话管线未接）。
- [ ] AC-13 关闭视觉理解后通话仍可纯语音；送出的帧都经过脱敏（未实现）。
- [x] FR-32（子集）30s 未接转未接来电；同一 `call_id` 重复发起不产生第二通（既有契约测试）。
- [x] FR-30（子集）本人 AI 私聊文字可经宿主合成并用同一音色朗读（客户端 Android 入口；未真机音频输出）。
- [ ] AC-21 语音房可进出；旁听转写进候选且为 pending；宿主磁盘上没有房内音频文件（未实现）。

## 本切片证据与限制

- 真实厂商静音自检：`dart run tool/voice_smoke.dart --data-dir <本机数据目录>` 返回
  `tts.wav=true`、`tts.sha256` 与 `asr.transcript`（同一段 WAV 回读），进程内无任何播放调用。
- 密钥只存本机 `%LOCALAPPDATA%\Jingyu\host-data\voice-vendor.json`（或环境变量）；仓库
  tracked/untracked 文件中真实 key 命中 0（独立 verifier 复核，记录见工单报告）。
- 未覆盖：通话媒体管线（VAD/流式 ASR/视觉/LLM→流式 TTS/口型/AEC/打断/字幕/摘要）、群语音房、
  音色工作台创建/试听/到期保活、Windows 端朗读播放、真机音频输出、转写账号级配额/限流。
