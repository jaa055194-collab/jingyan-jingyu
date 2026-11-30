# 阶段七：语音与通话完整化（通话 / 音色工作台 / 群语音房 / 视觉理解）

> 工单：`6817d096ad941520e10542395b5e0587`（`phase-voice-calls-6817d096ad94`）
> 基线：GitHub `main 043c5e0`（PR #202/#203 合并树）；分支
> `agent/phase-voice-calls-6817d096ad94`。
> 授权：飞书 2026-11-30「1 号可以现在就并行推进吗？」「OK，你并行新开一张工单吧」。
> 硬约束：与阶段六并行（只追加、不改既有条目）；开发与测试全程静音，不播放声音。

## 范围

本切片补齐 M08 语音模块在阶段三（豆包 TTS/ASR 最小朗读路径）之后仍未交付的四块：

| 需求 | 本切片交付 | 未交付/限制 |
|---|---|---|
| FR-31 音色工作台 | 宿主写路由（绑定已有 `voice_id`、参数 revision stage/apply、回滚、历史、同意记录、样本质检元数据、当前/待生效 A/B 试听、删除保留同意）；Android 工作台 UI；参数白名单与严格校验 | 厂商“上传录音→克隆音色”接口未接入（UI 如实 `vendor_voice_clone_unavailable`）；厂商音色目录不可用时如实 `vendor_list_unavailable`；到期/保活策略未知，只展示诚实标签 |
| FR-32 1v1 音视频通话 | WebSocket 实时会话（Bearer + 通话归属）；VAD 分句 WAV → ASR → 人格化 LLM → 固定音色 TTS → 客户端播放；打断（取消 LLM/清 TTS/停播 + `中途被打断`）；实时字幕仅本端内存、不落历史；结束 `kind=card` 摘要卡（时长/话题/画面证据等级/音色 revision）；`call_id` 幂等与 30s 未接沿用既有状态机；AI 以语义口型参数回传，不服务端合成视频轨 | 音频为“分句上传”而非全双工流式 ASR；无 AEC 真机验证；无 Tailscale 真机端到端；Windows 客户端继续暂停 |
| FR-33 视觉理解与画面隐私 | 客户端按需（用户点“让她看”）单帧：Camera2 → 人脸检测外扩像素化 → 重编码去元数据 → 1280 长边/≤1MiB → 出站；宿主 `VisionFrameGuard` 二次校验（magic/大小/长边/空帧熵）；画面描述只作本轮临时上下文、不落历史/记忆；关闭视觉后纯语音可用；视觉模型未配置时诚实降级 | 宿主默认未配置视觉模型出站链路，`VisionUnderstanding` 为可注入端口；默认装配返回 `unavailable`（不伪造“已理解”） |
| FR-34 群语音房 | 每群常驻房间（内存 presence + 进出广播）；推送式 VAD 分句语音转发（宿主内存 relay、不落盘/不写消息）；AI 旁听 → ASR → `voice_room_candidates`（AES-GCM、默认 pending、群主可读/裁决）；点名 AI 参与（房间级 10s 限流、防刷屏）；无人 5 分钟挂起 | 半双工推送式语音（无服务端混音/无 AEC）；默认宿主缺群聊 S2 模型链，AI 点名在未注入 `CallBrain` 时诚实 `model_unavailable`；候选确认不自动注入记忆 |

## 架构

```text
Android 客户端
  voice_call_screen / voice_room_screen / voice_workbench_screen
    ├─ net/voice_call_stream.dart、voice_room_stream.dart  ── WebSocket ─┐
    ├─ net/voice_call_media_api.dart / voice_room_api.dart ── HTTP ───────┤
    ├─ net/voice_workbench_api.dart ── HTTP（工作台写路由）──────────────┤
    └─ platform/voice_call_platform.dart（MethodChannel jingyu/voice_call）│
         ├─ VoiceCallMedia.kt：AudioRecord 16k 单声道 + 能量 VAD 分句 → WAV │
         └─ Camera2 单帧 + FaceDetector 人脸像素化 → JPEG（≤1MiB）          │
宿主（Dart）                                                               │
  http_server.serve(..., voiceStreams)                                    │
    └─ VoiceStreamServer：WebSocket upgrade + Bearer + 归属/成员 404 防护   │
         └─ VoiceSessionHub ──┬─ CallMediaService（FR-32/33）──────────────┘
                              └─ VoiceRoomService（FR-34）
   VoiceModule：既有档案读取/票据/通话 REST + 工作台写路由（FR-31）
   VoiceGateway：唯一 TTS/ASR 入口（客户端永不接触厂商 key）
   MessageStore.append(kind=card)：通话摘要卡；原始音视频不落盘
```

实时会话帧协议在 `packages/jingyu_protocol/lib/src/voice_session.dart`：
文本 JSON 控制帧（版本/类型/id/时间/payload，严格解析）+ 紧随其后的二进制数据体
（上行 WAV/JPEG，下行 mp3/WAV）。上限：控制帧 32KiB、语音 2MiB/60s、帧图 1MiB/1280 长边。

## 关键语义

1. **不换音色**：通话、朗读、试听都经 `VoiceGateway` 读取同一份音色档案；厂商故障只降文字/`model_unavailable`，`provider/voice_id` 永不变化（FR-30）。
2. **打断**：客户端 `call.interrupt` → 宿主取消在途 LLM/TTS 结果（单调 generation 丢弃）、清 TTS 队列、停播，复用 `CallService.interrupt` 的 `InterruptionOutcome`；被截断句标 `中途被打断`，不写成完整发言。
3. **视觉隐私**：客户端脱敏后单帧才出站；宿主不再落盘/写历史；描述只进入本轮通话上下文，摘要标“画面理解，未经事实核验”；关闭视觉后通话仍可纯语音（AC-13）。
4. **语音房不录存**：宿主不写音频文件、不写消息、`voice_room_candidates` 仅保存 ASR 文本密文；房内音频只走内存 relay（AC-21）。
5. **静音开发**：所有自动化测试只断言字节/状态/DB，不调用真实播放；Android 音频/相机只在用户显式操作时启动。

## 代码位置

宿主：

```text
apps/host/lib/src/voice/
  voice_stream.dart            WebSocket 升级/认证/路由分发（VoiceSocket、VoiceStreamServer）
  voice_sessions_module.dart   VoiceSessionHub 装配 + 通话目标解析 + 语音房 REST 挂载
  call_media.dart              1v1 通话实时管线（ASR→LLM→TTS、打断、字幕、摘要卡、视觉上下文）
  call_brain.dart              生产 CallBrain（StatelessOwnerChat + BindingMatrix）
  vision_guard.dart            帧图二次校验
  vision_understanding.dart    视觉理解端口 + 诚实不可用实现
  voice_rooms.dart             群语音房（presence/relay/旁听候选/点名限流/挂起）
  voice_room_migrations.dart   720/721 迁移
  voice_workbench.dart         工作台纯校验/DTO/预览逻辑
  voice_module.dart            既有语音路由 + 工作台写路由（追加）
  voice_gateway.dart           新增 speakWithProfile（A/B 预览）
```

客户端：

```text
apps/client_flutter/lib/
  app/voice_media.dart                    runtime → 屏幕/播放/连接 适配（Lead 接线）
  net/voice_call_stream.dart              WebSocket 客户端（通话）
  net/voice_call_media_api.dart           通话 REST DTO
  net/voice_room_stream.dart               WebSocket 客户端（语音房）
  net/voice_room_api.dart                 语音房 REST DTO
  net/voice_workbench_api.dart            工作台写路由 DTO
  features/voice/voice_call_screen.dart   真实通话页
  features/voice/voice_room_screen.dart   群语音房页
  features/voice/voice_workbench_screen.dart 音色工作台
  platform/voice_call_platform.dart       原生采集/相机 MethodChannel
apps/client_flutter/android/.../VoiceCallMedia.kt  AudioRecord + VAD + Camera2 + 人脸像素化
```

## 验证与证据

（具体命令/数字/截图由 verifier 在当前提交上重新运行后填写，见 `docs/acceptance.md` §L 与
`apps/client_flutter/evidence/phase-seven/README.md`。）

计划检查：

```powershell
# 宿主
cd apps/host; dart analyze --fatal-infos; dart test -r expanded --concurrency=1
# 协议
cd packages/jingyu_protocol; dart analyze --fatal-infos; dart test
# 客户端
cd apps/client_flutter; flutter analyze --no-pub; flutter test --no-pub --timeout=180s
# Android（静音）
flutter build apk --debug --no-pub
```

## 已知限制（不当作已验收）

1. 通话语音是 VAD 分句后整句上传（非持续流式 ASR/双向全双工），首响延迟高于规格目标；无 AEC 真机数据。
2. 摘要卡只含时长/最近用户话题/画面证据等级/音色 revision；不生成通话录音或逐句回放。
3. 视觉理解默认不可用：宿主当前没有 vision 能力出站装配；帧脱敏→临时上下文→不落历史链路用注入 Fake 验证。
4. 音色工作台不接入厂商克隆/目录接口（本机豆包配置只提供固定音色）；到期/保活未知。
5. 群语音房无服务端混音、无 AEC、无断线重连；AI 点名默认宿主可能 `model_unavailable`（缺群聊 S2 链路）。
6. Windows 客户端继续暂停：通话/工作台/语音房只在 Android 客户端交付；宿主仍可跑 Windows 作为服务器。
7. 音频/相机原生代码只做过编译与静音级验证，未做真机音频路由/回声/相机权限全场景验收。
