# M08 · voice：音色工作台、语音消息、通话、语音房

> 依据：v4.2 FR-19、FR-30～34、AC-11/13/21；口径 C-1。依赖：models、ai_core。
>
> 状态（2026-11-30，ticket `phase-voice-calls-6817d096ad94`）：真实火山豆包 TTS/ASR 已接入默认宿主
> （本机密钥、仓库零明文），本人 AI 私聊文字朗读最小路径可用；本切片补齐 **FR-31 音色工作台写入、
> FR-32 1v1 实时语音通话、FR-33 视觉理解与画面隐私、FR-34 群语音房** 的纵向首片（宿主 + WebSocket
> 实时会话 + Android 页面 + 自动化测试 + headless Before/After 证据）。
>
> 本切片仍是**部分交付**：视觉理解默认不可用（未配置视觉模型，诚实降级）；厂商音色克隆/目录与
> 到期保活未知；通话是 VAD 分句上传而非全双工流式，无 AEC 真机数据、未做 Tailscale 真机端到端；
> 群语音房无服务端混音/无 AEC。不据此声明 FR-30/31/32/33/34 或 AC-11/13/21 完整验收。

## 要写的文件

```text
packages/jingyu_protocol/lib/src/
  voice_session.dart      实时会话严格帧协议（v1 JSON 控制帧 + 紧随二进制体、上限、白名单）

apps/host/lib/src/voice/
  voice_module.dart        name 'voice'：档案读取/票据/通话 + 朗读/转写/厂商状态 + 工作台写路由
  voice_profiles.dart      音色档案：导入质检、同意记录、revision、回滚
  voice_workbench.dart     工作台纯校验/DTO/预览参数逻辑（参数白名单、样本元数据）
  voice_gateway.dart       TTS/ASR 统一入口；客户端只拿短期票据；默认音色懒绑定；A/B speakWithProfile
  voice_ownership.dart     AI 归属 + 本人 AI 私聊会话 → AI 档案解析
  voice_audio.dart         WAV/PCM 元数据（时长/格式校验，纯本地）
  doubao_ws_protocol.dart  火山 v3 二进制帧编解码（TTS/ASR 共用）
  doubao_ws_transport.dart WebSocket 连接注入点（测试用本地假服务器）
  doubao_voice_config.dart 本机厂商配置（数据目录文件/环境变量，绝不进仓库）
  doubao_tts_adapter.dart  豆包双向流式 TTS（返回真实音频字节；失败只降文字）
  doubao_asr_adapter.dart  豆包大模型流式 ASR（bigmodel_nostream；整段转写）
  calls.dart               1v1 通话状态机：call_id 幂等、30s 未接、打断
  call_media.dart          1v1 实时会话（ASR→人格化 LLM→固定音色 TTS、打断、字幕、摘要卡、视觉上下文）
  call_brain.dart          生产 CallBrain（StatelessOwnerChat + BindingMatrix），未配置时诚实不可用
  vision_guard.dart        抽帧二次校验（JPEG/PNG magic、≤1MiB、长边≤1280、声明尺寸交叉校验、空帧熵）
  vision_understanding.dart 视觉理解端口 + 诚实不可用实现（默认装配 unavailable）
  voice_rooms.dart         群语音房：presence/进出广播、音频内存 relay、旁听候选、点名限流、无人挂起
  voice_room_migrations.dart 迁移 720/721（voice_rooms、voice_room_candidates；候选正文 AES-GCM）
  voice_stream.dart        WebSocket 升级/鉴权/404 探针防护（VoiceSocket、VoiceSessionHub、VoiceStreamServer）
  voice_sessions_module.dart VoiceSessionHub 装配 + 通话目标解析 + 语音房 REST 挂载
  sqlite_voice_profiles.dart 音色档案持久化
apps/host/lib/src/storage/
  migrations.dart          既有迁移注册表；voiceMigrations 由 jingyu_host.dart 默认装配
apps/host/lib/jingyu_host.dart  默认宿主装配 voice 迁移/语音模块/实时会话服务
apps/host/lib/src/http_server.dart  普通 HTTP 与 WebSocket upgrade 分流（voiceStreams）
apps/host/lib/src/voice/voice_migrations.dart  700–703/710/720–721 汇总（编号不重复）
apps/host/test/
  voice_test.dart / voice_routes_test.dart / voice_profile_store_contract.dart
  doubao_tts_adapter_test.dart / doubao_asr_adapter_test.dart
  doubao_voice_config_test.dart / voice_host_assembly_test.dart
  call_media_test.dart / call_brain_test.dart / vision_guard_test.dart
  voice_rooms 对应测试 voice_room_test.dart
  voice_workbench_routes_test.dart / voice_stream_test.dart
apps/host/tool/voice_smoke.dart   静音真实厂商自检（只合成/识别字节，不播放）
tool/configure_voice.ps1          本机密钥写入脚本（只写数据目录、只打印脱敏摘要）

apps/client_flutter/lib/
  app/voice_media.dart                    runtime → 通话/语音房页面适配（唯一接真实网络/原生处）
  net/voice_call_stream.dart              WebSocket 客户端（通话，Bearer、严格解析、不自动重连）
  net/voice_call_media_api.dart           通话 REST DTO / VoiceCallHost
  net/voice_room_stream.dart              WebSocket 客户端（语音房）
  net/voice_room_api.dart                 语音房 REST DTO
  net/voice_workbench_api.dart            工作台写路由 DTO（严格解析、审计字段白名单）
  features/voice/voice_call_screen.dart   真实通话页（idle→preparing→ringing→active→ended）
  features/voice/voice_room_screen.dart   群语音房页
  features/voice/voice_workbench_screen.dart 音色工作台（档案/revision/A-B/回滚/删除/同意/样本/到期提示）
  features/voice/voice_workbench_launcher.dart 工作台入口（按 AI 档案寻址，不猜 id）
  platform/voice_call_platform.dart       原生采集/相机 MethodChannel
apps/client_flutter/android/.../VoiceCallMedia.kt  AudioRecord + VAD 分句 + Camera2 + 人脸像素化
apps/client_flutter/test/   voice_call_stream_test / voice_call_screen_test / voice_call_media_api_test
                            voice_room_api_test / voice_room_stream_test / voice_room_screen_test
                            voice_workbench_api_test / voice_workbench_screen_test
apps/client_flutter/evidence/voice-doubao/  阶段三朗读 Before/After（模拟器）
apps/client_flutter/evidence/phase-seven/   阶段七 headless Before/After（本切片）
```

## 规则

1. 不做本地 TTS。每个 AI 固定 `provider + model + voice_id + 参数`；厂商故障只降文字，**不换音色、不跨厂商**（FR-30）。
   本机默认音色只在首次使用时创建一个固定档案（revision 1），后续配置变化不会自动改已绑定音色。
2. 音色导入：10–30s、单声道、≥16kHz；必须带 `consent_ref`；删除时保留同意记录，不保留音频明文（FR-31）。
   工作台只绑定已有 `voice_id`；厂商克隆/目录接口不可用时如实返回 `vendor_voice_clone_unavailable` /
   `vendor_list_unavailable`，到期/保活策略未知只展示诚实标签。
3. 客户端永不接触厂商 key；试听与合成都走宿主，客户端只拿 5 分钟有效的会话票据（NFR-06）。
   豆包 Key 只从本机数据目录文件或环境变量读取，不出现在响应/日志/错误/仓库。
4. 通话：服务端只推音频 + 语义口型/表情参数，客户端本地渲染形象；原始音视频不落盘（FR-32）。
   打断 = 取消在途 LLM/TTS + 停播，被截断的话标“中途被打断”，不写成完整发言。
5. 视觉：只在用户显式“让她看”时抽 1 帧；客户端先人脸像素化/去元数据/降采样，宿主 `vision_guard`
   二次校验；画面理解只作本轮临时上下文，不落历史/记忆/磁盘；摘要标“画面理解，未经事实核验”；
   关闭视觉后通话仍可纯语音（FR-33）。
6. 语音房：不录存音频；音频只走宿主内存 relay；AI 旁听转写进群记忆候选（待确认），候选正文使用
   AES-GCM 加密列；无人 5 分钟挂起；点名 AI 每房 10 秒至多一次，未配置模型时诚实 `model_unavailable`（FR-34）。
7. 静音：所有自动化测试/截图只断言字节、状态与 DB；不调用真实播放；Android 采集/相机只在用户显式操作时启动。

## 验收

阶段三已合并（本表保留历史勾选）：

- [x] AC-11（子集）同一 AI 固定 provider+voice_id；真实豆包 TTS 合成返回音频字节；厂商失败只降文字且 voice_id 不变；本机默认音色懒绑定只创建一次（host 单测/假 WS 服务器）。
- [x] AC-11（子集）参数变更产生新 revision、可回滚（既有 `voice_test.dart`；未接 UI）。

本切片（阶段七，2026-11-30；证据见 [`docs/acceptance.md` §L](../../acceptance.md) 与
[`apps/client_flutter/evidence/phase-seven/`](../../../apps/client_flutter/evidence/phase-seven/README.md)）：

- [x] AC-11（子集）工作台宿主写路由：创建/绑定已有 `voice_id`、参数 stage/apply、历史与回滚、删除保留同意记录、
      样本质检元数据、current/pending 两次预览（A-B）、认证/归属/严格校验；厂商目录不可用与到期未知均诚实标注
      （`voice_workbench_routes_test.dart`，真实 SQLite + 真实认证 HTTP）。
- [x] AC-11（子集）Android 工作台页面：档案卡、revision 历史/回滚、参数编辑、A-B 并列摘要、删除二次确认、
      同意记录、样本质检表、到期未知提示；预览/试听不自动播放（`voice_workbench_screen_test.dart` + evidence）。
- [ ] AC-11 厂商“上传录音→克隆音色”接入、厂商音色目录、到期提醒/保活策略（未实现；UI 如实标注未知/不可用）。
- [x] AC-13（子集）宿主通话管线：VAD 分句 WAV 校验 → ASR → 人格化 LLM → 固定音色 TTS → `speech` + 二进制；
      ASR/LLM/TTS 失败诚实降级不伪造；打断取消在途 LLM/TTS 并下发 `interrupted{marker:中途被打断}`；
      字幕仅下行控制帧不写历史；结束生成 `kind=card` 摘要卡（时长/话题/画面证据等级/音色 revision）、
      `clientMsgId` 幂等；ringing 30s 未接 conflict、未接不写摘要卡（`call_media_test.dart`）。
- [x] AC-13（子集）视觉隐私：客户端脱敏后单帧出站，宿主 `VisionFrameGuard` 二次校验（magic/大小/声明与真实长边/
      空帧）；描述只作临时上下文、用后即清，不落历史/记忆/磁盘；未配置/坏帧诚实 `vision{evidence:unavailable}`，
      通话仍可纯语音；摘要标 `visual_unverified`（`vision_guard_test.dart` / `call_media_test.dart`）。
- [x] AC-13（子集）Android 通话页与原生通道：WebSocket 客户端（Bearer、严格解析、不自动重连）、
      通话页状态机、字幕开关（仅内存）、打断、视觉开关 + “让她看”、摘要展示；AudioRecord 16k VAD 分句、
      Camera2 单帧 + 人脸像素化 + 去元数据（`voice_call_stream_test.dart` / `voice_call_screen_test.dart`，
      静音 fake；未真机）。
- [ ] AC-13 真实 Tailscale 真机通话、AEC/回声消除、真机音频路由与相机全场景（未验证）。
- [x] AC-21（子集）群语音房宿主：每群常驻房间、join/leave presence 广播、断线自动 leave、同账号重复 join 幂等；
      room.speak 原样转发且不落盘/不写消息；AI 旁听 ASR → `voice_room_candidates`（默认 pending、密文列）；
      点名 AI 受 10s 房级限流，无 brain/模型/TTS 失败诚实 `model_unavailable`；无人 5 分钟挂起；
      非成员/未知会话统一 404（`voice_room_test.dart`，真实 SQLite+AES+真实认证 HTTP）。
- [x] AC-21（子集）Android 语音房页面/WS/API + 旁听开关（群主）与候选列表/裁决；房内播放只由用户点击触发
      （`voice_room_screen_test.dart` 等，静音 fake；未真机）。
- [ ] AC-21 服务端混音/全双工/AEC、候选确认自动注入群记忆、断线重连（未实现）。
- [x] FR-32（子集）30s 未接转未接来电；同一 `call_id` 重复发起不产生第二通（既有契约测试 + 本切片会话幂等）。
- [x] FR-30（子集）本人 AI 私聊文字可经宿主合成并用同一音色朗读（客户端 Android 入口；未真机音频输出）。

## 本切片证据与限制

- 本票本机实测（修复前快照，2026-11-30）：host `dart analyze --fatal-infos` 0 issue、定向
  **94/94 通过**、全量 **2025 passed / 17 skipped / 2 failed**（2 项为本切片新增默认装配的断言清单
  未同步——Lead 已更新迁移清单补 720/721、模块清单补 `voice_sessions`；**最终以 PR CI 为准**）；
  protocol analyze 0 issue、**65/65 通过**；client `flutter analyze --no-pub` 0 issue、全量
  **2008 passed / 3 skipped / 24 failed**（20 项与同一基线 worktree 逐名一致=本机既有环境失败，
  3 项旧「语音音色」入口测试已由 Lead 更新，1 项并发 flake 隔离复跑通过）。
- 本切片命令/数字/exit code 与 AC-11/13/21 的「部分（子集）」判定见
  [`docs/acceptance.md` §L](../../acceptance.md)；Before/After（headless widget render，390×844/DPR1/浅色，
  Before = 本地快照 `3232a28` / GitHub main `043c5e0`）见
  [`apps/client_flutter/evidence/phase-seven/`](../../../apps/client_flutter/evidence/phase-seven/README.md)。
- 默认装配：`jingyu_host.dart` 注册 `voiceMigrations`（700–703/710/720–721）、`VoiceSessionsModule`
  （`CallMediaService` + `VoiceRoomService` + `VoiceStreamServer`）；`http_server.serve` 只对命中
  `VoiceSessionHub` 的 WebSocket upgrade 分流，普通 HTTP 不变。
- 静音：宿主/客户端测试与截图全程未调用真实播放；证据驱动不接原生通道、不触网。
- 未覆盖：真实视觉模型出站链路（默认 `UnavailableVisionUnderstanding`）；厂商克隆/音色目录/到期保活；
  真机音频输出/AEC/回声；Tailscale 真机端到端；群聊 S2 模型链（点名默认可能 `model_unavailable`）；
  服务端混音与全双工。上述客户端能力只交付 Android；Windows/Linux 保留为宿主服务器。

## 已配置 Android 本机直连通话（2026-12-01）

- 仅用于已完成首次安装与既有配置的本人 AI 私聊；不包含零宿主首次安装，也不把 canonical 群聊/他人 AI 通话改成本机模式。
- `OfflineVoiceCallHost` + 进程内 `OfflineVoiceCallSessionStream` 复用既有通话页和原生 VAD WAV 采集；每轮新建 `DirectVoiceApi` 与 `AndroidPrivateModelApi`，经 `OfflineVoiceTurnPorts` 在打断、结束、关闭时真正取消 ASR/chat/TTS，并允许下一轮使用新实例。canonical `profileId` 必须与加密私聊记录一致。
- ASR/TTS 地址、模型、密钥、固定 voice 与 WAV 格式由用户显式配置；配置写入当前账号/设备/AI 作用域的 Keystore vault。直接公网厂商是用户确认的例外，不声称断网推理，也不把宿主 key 导出到手机。
- 本机模式没有视觉、宿主摘要卡、通话列表/恢复、普通消息或音频落盘；锁屏/切号停止采集与播放并退出。生产播放使用既有内存字节通道，自动化只用 fake/内存字节，不发声。
- 证据：`offline_voice_call_test.dart`、`direct_voice_api_test.dart`、设置/记录/route/screen 测试及 `evidence/android-full-offline/`。真实厂商、实体机麦克风/音频路由/AEC 仍需单独验收。
- **2026-12-01 豆包直连补充**：设置页可显式选择“豆包（火山引擎）”，记录 v2 保存 WSS ASR/TTS endpoint、resourceId、voiceModel、固定 voice、WAV/16k 和同一 key；旧 OpenAI 记录 v1 保持可读。每轮新建 `DirectDoubaoVoiceApi` 并复用同一取消边界，协议在客户端本地编解码，不导入宿主。真实豆包服务静音自检已通过（内存合成 102162 字节 WAV，ASR 回读匹配），全程无播放；本机验收不得触发系统播放器。
