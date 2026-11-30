# 阶段五：人格框架 v2.1（人格卡 / 预判 / 回不回 / 主动消息 / 她的日常）

- 工单：`phase-persona-v21-ab47bcd44251`
- 分支：`agent/phase-persona-v21-ab47bcd44251`
- 基线：`origin/main 58bf0fd`（阶段三语音合并后；本分支已 rebase 到阶段四合并后的 main `fa83b0a`）
- 授权来源（飞书，内部自用产品）：
  - [『鲸言鲸语』人格框架改进方案 v2.1](https://gcnvm1vcuqry.feishu.cn/docx/N7jldER6UouADkx883gcDttOnbh)（11-30 四项决定）
  - [『鲸言鲸语』人格框架改进方案 v2 讨论稿](https://gcnvm1vcuqry.feishu.cn/docx/LpbQdxwFaoqJ5zxXMk6cq2S5nbe)

v2.1 只写四项决定的落地方式：预判默认 deepseek-flash 且保留本机小模型方案；主动消息可调、她可自改、客户端可见；日常同时接街景；回不回做成 always/judge 开关。本切片按此实现，不宣称 v2 全部阶段（最近对话/旧聊天检索/梗注入、日记夜间整理、本地模型评测集）已完成。

## 1. 四层结构

| 层 | 职责 | 本次落点 |
|---|---|---|
| 人格卡（数据） | 她是谁、怎么说话、怎么过日子、回不回 | `PersonaCardV2`（voice.samples/habits/avoid、life.routine/hobbies/places/small_things、proactive、reply.policy），存加密卡 JSON 的 `layers.v2` |
| 引擎（流程） | 消息怎么走、一天怎么过、何时主动找你 | `OwnerAiDirectReplyObserver` + `OwnerReplyDecisionService`、`LifeScheduler`、`OwnerModelProactive` |
| 模型插座（能力绑定） | 每个能力用哪家/哪个模型、参数、超时 | `model_binding_params` + `BindingMatrix` + `ModelGateway`/`ModelRuntime`；本机供应商登记 |
| 共享包（直连复用） | 不依赖 Flutter 的人格解析/提示拼装 | `packages/jingyu_core/lib/src/persona_v2*.dart`，宿主与 Android 直连共用 |

## 2. 决定 1：预判默认 flash + 本机小模型可切换/更换/卸载

- 预判：`apps/host/lib/src/ai/prediction/reply_prediction.dart` → `ChatFastReplyPrediction`，走 `ModelRuntime.chat(layer: BudgetLayer.b1FastBrain)`，提示含 json 字样与样例，1.5s 超时，严格解析（`ReplyPredictionParser`），失败/空/超时一律“无条子” fail-open（judge 直回，不静默）。
- 条子字段：`should_reply`、`why_not`、`wait_more`、`reply_len`、`mood`、`joke`、`meme_terms`、`need_recall`、`recall_query`、`about_her`、`topic`。本切片只把条子放进主模型提示，检索/梗注入留后续切片。
- chatFast 默认绑定参数：deepseek-flash、非思考、JSON 输出、`max_tokens≈150`、`timeout_ms=1500`；chat 默认：非思考、`temperature=1.3`。见 `binding_params.dart`。
- 本机小模型：`Providers.kind=local`（Migration 615）+ `local_model_configs`（Migration 616）+ `LocalModelService` + 本机路由。设置页「本机小模型」显示当前后端（flash/local）、模型名、端点脱敏、登记/更换/切换/卸载。切换只改绑定；卸载删登记并回退切换前保存的 fallback 绑定（无 fallback 时清除绑定、状态明确 clear，不留坏配置）。
- **未内置推理运行时/权重下载**：用户需在本机 `127.0.0.1:<登记端口>` 运行 OpenAI 兼容服务（Ollama/llama.cpp）。这是本切片的明确限制，不声称已打包 0.6B 运行时。
- 本机状态不主动探活；`installed` 表示已登记且 provider enabled。多 AI 的本地路由当前操作 owner 最早注册的 AI 档案。

## 3. 决定 2：主动消息可调、她可自改、客户端可见

- 既有 `owner_model_proactive`（静默窗/间隔/授权）基础上：Migration 619 增加 `owner_model_proactive_history`（含 actor owner/self、changed_at、加密 reason、旧值/新值快照）与当前行 `changed_at/changed_by/daily_limit`。
- 护栏：每天上限 1–3 条、间隔不小于 60 分钟、静默窗至少 6 小时，并沿用既有上下限（60–1440、0–1439）。她自改不需要主人同意，但必须写历史（actor=self + 理由）。
- 主人可一键回滚到历史 revision（`POST .../owner-model-proactive/revert`）；历史与回滚本身也写历史。
- 主动消息内容从当天日程/到期跟进里挑（`LifeProactiveContext`），不再只有固定问候；上条未回当天不发、连着两天没回等既有分寸保留。
- 客户端 AI 配置面板「她的主动联系」显示当前值、来源（主人/她自己）、时间与理由、最近变更历史、一键改回。

## 4. 决定 3：她的日常同时接街景

- Migration 617：`scheduler_state`（每日计划加密）、`life_activity_details`（补出的细节永久保存）、`life_hobbies`、`life_presence`；618：`life_small_things`、`life_followups`。
- 每早用 chat（`BudgetLayer.b0Life`）生成当日计划；模型失败/额度不足/非法输出退回纯规则。活动/地点只能取既有 `life_rules` 清单，非法段丢弃。开机过大半天按当前时间重排剩余；关机只写 gap，不补造。
- 按需补细节：`POST /ai-profiles/{aiId}/life/detail`，同 activity 幂等返回已存细节，写了不改。
- 生活→presence：`LifePresenceBridge` + `SqlitePresenceService`（同一单例给 WorldModule）。presence JSON 新增可选 `label`（≤32）/`status`（online|busy|away|offline），旧回执省略。街景客户端同源显示：在家（owner 空间）可绘制，街区/朋友家/别墅是 v1 3D 协议缺口，卡片如实显示「不在已显示的街区里」，不编造位置；宿主不可达显示「离开 · 宿主不在线，她暂停了」。
- 客户端「她的生活」页：她此刻/今日日程/今天的小事/爱好进度/跟你有关的跟进；离线只读缓存或「离线时她暂停」。

## 5. 决定 4：回不回做成开关

- 人格卡 `reply.policy`：`always`（每句都回）/ `judge`（她自己判断），默认 `judge`；`force_after_skips` 默认开。
- `OwnerReplyDecisionService`：always 直回；judge 按条子回/不回，无条子 fail-open 直回；同一人连续 3 条被略过→下一条强制回（可关）。
- 每条不回都写 `ai_skipped_messages`（Migration 613，owner/AI 隔离、reason/excerpt 加密、≤1000 行），客户端「她略过的消息」可查可清。
- 连发合并等待 1.5s/最长 3s（可关）；该模式下发送 HTTP 响应最多多等 3s。
- 路由：GET/PUT `/ai-profiles/{aiId}/reply-policy`（CAS + 历史）、GET/DELETE `/ai-profiles/{aiId}/skipped-messages`。

## 6. 提示拼装与引擎模板

- `PersonaPromptAssembler`（`packages/jingyu_core/lib/src/persona_v2_prompt.dart`）：引擎规则（`defaultReplyEngineRules`）→ 人格卡（p0/p1/p2 + life/proactive/reply + voice.habits/avoid）→ 示例对话 →（变化块：预判条子）→ 用户消息。超预算先整段裁示例对话，再裁生活细节。
- 引擎模板只放流程约束，不再有人格专属口吻字符串；口吻来自人格卡 v2 + 示例对话。
- Android 直连：`apps/client_flutter/lib/app/android_private_ai_route.dart` 用同一共享拼装器；v2 有 voice 时按 v2 拼，否则逐字节保持旧三行文本；直连保持 always、不接预判、不改离线/待同步/最近 5 轮语义。

## 7. 安卓独立运行与安全

- Android 直连与离线缓存路径保持：客户端可在宿主离线时启动、打开直连私聊、读离线缓存（`CompanionCache` 沿用 Keystore）。新 UI 在未连接宿主时进入明确的不可用/离线态，不发写请求。
- NFR-05 唯一例外：本机模型供应商。`UrlGuard.checkLocalEndpoint` 只允许字面量 `127.0.0.1` + 当前 owner 已启用登记端口 + `/v1`，无 userinfo/query/fragment；localhost、其它 127/8、::1、https、重定向均拒。cloud 路径与既有 worker 完全不变；`GuardedHttpTransport.allowedLocalPorts` 默认空集。
- 仓库零密钥；本机 key 可为空占位 `local`，响应只脱敏。开发与测试全程静音（无音频播放、无 IM）。

## 8. 已知限制与后续切片

- 不内置推理运行时/权重下载；本机模型需用户自行运行 OpenAI 兼容服务。
- 宿主私聊直回仍是 stateless（无最近对话块）；旧聊天检索/梗注入/她此刻块留后续切片（条子 JSON 已传递）。
- v1 3D 协议无公共街道空间，街区/朋友家/别墅位置为占位 spaceId，卡片如实说明不绘制。
- 生活规划/补细节使用 `b0Life` 预算层（已放开），额度不足退回纯规则。
- 日记与夜间整理、本地小模型评测集、主聊天后备链不在本切片。
