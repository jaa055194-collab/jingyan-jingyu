# API / AI 接入全面审计（2026-12-10）

> 触发：所有者反馈「全面检查并整合所有需要接入 API 的功能，部分功能找不到 AI 接入」，
> 并以「她的日记」页「宿主还没有可用的日记模型（B0 预算层）」截图为例。
> 本文是宿主 + Flutter 客户端两侧的全量审计结论与本次处置记录；逐行证据见
> 各节引用的 `文件:行号`（以审计时 main `5862d61` 为准）。

## 0. 结论

1. **模型接入的配置面本身是齐的**：Provider / 账号默认 / 每 AI 七能力绑定 /
   chat fallback 都在「模型接入」页可写（`model_access_screen.dart`），
   vision/tts/asr/embedding 已由 PR #299 接到真实宿主消费者。
2. **「找不到 AI 接入」的两个结构性根因**：
   - 宿主装配断点：`composeCompanion` / `composeCreative` 的输入没有
     `ModelRuntime`，日记等陪伴功能永远拿不到模型（本次已修日记，见 §1）。
   - 客户端缺「功能页 → 配置面」的路径：预算编辑埋在 AI 运行配置的高级折叠区
     （5 击 + 1 展开），模型接入页只读展示预算并给死路文案；功能页失败时一律
     只给文字不给动作（本次已补关键入口，见 §2）。
3. **先决条件（未修，需产品/框架决策）**：
   - `ModelRuntime` 仅在配置了模型工作进程双路径时构造；非源码
     `dart run bin/server.dart` 部署下所有文本模型消费者静默降级
     （`models_modules.dart:45-59`、`config.dart:56-93`）。
   - `ModelGateway` 只接受 B0–B3（`model_gateway.dart:177-185`），而
     周报/人格复盘/记忆整理属 B4（`jingyu_core/lib/src/budget.dart:22`）——
     B4 合法化前这些功能无法记账。
   - media_ports 系列（tts/asr/vision/embedding）绕过 `ModelGateway`/
     `UsageMeter`，不计 B 层、不做 FR-58 能力硬停（横切计量缺口）。
   - 每次文本调用先读预算配置，缺行/缺时区/层或能力不全即
     `configurationRequired`（`budget_configuration.dart:100-141`）。

## 1. 宿主侧缺口矩阵（节选关键项）

状态：✅ 已接线 / 🔶 条件接线（需 worker + 预算）/ ❌ 未接线 / ⚪ 规则优先无需模型。
难度：L = 端口已存在补生产 adapter + 装配注入；N = 新子系统。

| 功能 | 服务 | 端口 | 状态 | 能力/层 | 处置 |
|---|---|---|---|---|---|
| AI 日记 FR-52 | `ai/companion/diary.dart` | `DiaryWriter` | ❌→✅ **本次接通** | chat / B0 | `companion_ports.dart` 生产 writer + 素材汇总；`composeCompanion` 注入 runtime |
| 晨间规划/活动详情 | `ai/life/life_scheduler.dart` | `LifeChatPort` | 🔶 | chat / B0 | 已接（`life_modules.dart:42-49`） |
| 主动消息 OwnerModelProactive | `ai/life/owner_model_proactive.dart` | `ProactiveChatPort` | 🔶 | chat / B3 | 已接 |
| Owner 私聊 S2 | `brain/owner_ai_direct_reply_observer.dart` | `StatelessOwnerChat` | 🔶 | chat / B2 | 已接 |
| 回链预判 | `ai/prediction/reply_prediction.dart` | `ReplyPredictionSource` | 🔶 | chatFast / B1 | 已接 |
| 生图 7 场景 + producer | `models/image_generation.dart` | `ImageGenerationService` | ✅ | imageGen / B2·B0·B3 | 已接（场景→层映射 `:382-396`） |
| Voice TTS/ASR/通话视觉 | `voice/voice_gateway.dart`、`call_media.dart` | binding resolvers | ✅（无计量） | tts/asr/vision | PR #299 已接；计量见 §0.3 |
| 语义记忆 embedding | `brain/semantic_memory.dart` | `ContextualMemorySemanticRanker` | ✅（无计量） | embedding | PR #299 已接，本地 Kurolace 回退 |
| 语音房点名 AI | `voice/voice_rooms.dart` | callBrain | 🔶 | chat / B2 | 已接 |
| 约定抽取 FR-53 | `ai/companion/commitments.dart` | **无** | ❌ | chat（层未钉） | N：抽取器+触发链+幂等；`model_extract` 来源已预留 |
| 关于我 AI 提议 FR-51 | `ai/companion/about_me.dart` | **无**（propose 仅 owner HTTP） | ❌ | chat / B4? | N |
| 生活事件总结/S1 轻分享/串门/签名 | `ai/life/life_rules.dart:7-13` | **无** | ❌ | chat / B0·B1 | N |
| 人格 P1 自迭代 FR-41 | `ai/persona/persona_service.dart` | **无** | ❌ | chatFast / B4 | N（需 B4 合法化） |
| 记忆 T1 LLM 辅助 / 自然语言忘掉 | `ai/memory/owner_auto_memory.dart` | **无** | ❌ | chatFast / B4 | N（低优先，规则可用） |
| S1 小模型分类 FR-46 | `brain/classifier.dart` | **无**（注释预留） | ❌ | chatFast / B1 | L（建议默认关 flag） |
| 梗库 embedding 语义匹配 FR-47 | `brain/meme_library.dart:50` | `SemanticMemeMatcher`（**同步** seam） | ❌ | embedding | L+：seam 需改异步或预计算向量 |
| 梗库 AI 提议生产者 | `brain/meme_store.dart` | propose 仅 owner HTTP | ❌ | chat / B4 | N |
| 群聊 S2 / 自主插话 | `brain/router.dart`（脚手架，默认不构造） | **无** | ❌ | chat / B2 | N |
| CR-03 周报信件 | `creative/reports/` | `ReportLetterWriter` | ❌（模板+generationEnabled:false） | chat / B4 | 半 L 半 N：需 B4+activity 生产源+timer |
| CR-07 电台脚本+TTS | `creative/radio/` | `RadioScriptSource`+`VoiceSynthesizer` | ❌（模板+恒 null TTS） | chat+tts | L+N：需预算层决策+generation/timer |
| CR-05 小剧场 Narrator | `creative/theater/theater_models.dart:39` | `TheaterNarrator` | ❌ | chat / B2 | L+：**端口无 owner/AI 入参**，需扩 request 身份才能解析绑定 |
| CR-01 画布 AI 参与 | `creative/canvas/canvas_models.dart` | `CanvasAiParticipant` | ❌ | chat | L+N（调度桥接） |
| CR-11 语音信箱转写 | `creative/voicemail/voicemail_service.dart:44` | `VoicemailTranscriber` | ❌ | asr+chat | L+：**端口无 owner/AI 入参** |
| CR-04/08/09/10/02/12 生成侧 | mood/hosting/gifts/museum/capsules/sticky | **无** | ❌ | 各异 | N |
| Moments AI 自主发帖 | `moments/moments_service.dart:141-152` | **无**（fail-closed 403） | ❌ | chat / B3 | N |
| FR-55 重新生成 / FR-60 斜杠 | 无路由/服务 | **无** | ❌ | chat / B2 | N |
| 插件模型工具调用 | 适配器不支持 tools（`docs/plugins/12-plugin-agent-mcp.md:20`） | **无** | ❌ | chat(tool-calling) | N（协议级） |
| 60s 心跳 / 规则问候 / 社交等级 / 群工具 / 搜索 / 时间线 / 生图词表审核 / 本机私聊 | 各处 | — | ⚪ | 无需模型 | 不要过度接线 |

## 2. 客户端入口缺口与本次处置

审计全表见工单 `audit-client.md`（39 个功能面）。本次处置：

| 缺口 | 处置 |
|---|---|
| 模型接入页预算只读死路（`model_access_screen.dart:857/894`） | ✅ 新增「配置预算」编辑器（可选 `AiConfigWriter` 注入，复用 `PUT Routes.aiBudget`），未配置/已配置均可进入，预填现值 |
| 无 `openModelAccess` 路由 helper | ✅ 新增 `features/settings/model_access_route.dart`，设置页改用 helper |
| 日记页 modelUnavailable 死路（截图主诉） | ✅ notice 保留原句 + 「去配置模型与预算」按钮（可选回调） |
| 记忆陪伴首页缺口文案 | ✅ 日记移出「尚未接入」，注明 B0 配置路径 + 按钮 |
| 语音通话失败死路 | ✅ 「检查语音模型绑定」按钮（可选回调） |
| AI 页缺宿主模型只给本机直连 | ✅ 弹窗增加「去配置宿主模型」 |
| 主动联系/规则问候卡预算死路、聊天 /画图 死路、语义记忆开关互指、生图工作台错误行 | ⏭ 后续：同模式可选回调，见工单审计 P1/P2 |
| 插件工具调用 / 提议收件箱子域「未接入」 | ⚪ 能力缺口，**不应**加配置链接误导 |
| 孤立页面 android_ai_directory_screen / voice_screen、两套「模型接入」页 | ⏭ 结构性清理另立票 |

## 3. 验证

- 宿主：`apps/host/test/composition/companion_ports_test.dart`（真实 SQLite +
  假 HTTP：B0 绑定真调用、素材只含标签/计数、未绑定/未配置预算/B0 超支/停用
  provider/无素材诚实跳过、同日幂等、默认装配有/无 worker 的 writer 注入）。
- 客户端：日记/陪伴/模型接入/设置入口相关 widget 测试 + 导航与预算编辑器测试。
- Before/After 视觉证据：`apps/client_flutter/evidence/api-integration/`
  （412×915 DPR1 浅色，合成数据；before 基线 `5862d61`）。

## 4. 后续建议顺序

1. B4 合法化 + 媒体能力计量（横切先决条件）。
2. 剧场/语音信箱端口补 owner/AI 身份后注入（L+）。
3. 约定抽取、群 S2、Moments AI（N，按用户价值排序）。
4. 客户端 P1/P2 死路批量加固与结构性清理。