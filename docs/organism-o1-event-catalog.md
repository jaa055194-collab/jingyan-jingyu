# 有机体 O1 · 事件目录与契约差异

> **交付物 3/4｜O1 零代码准备**。依据方案稿（《鲸言鲸语｜人格卡与 App 有机连接技术路线及 R3 排期建议》2026-12-16）A.5、A.6、B.1 O1 行、C.3、C.4 编写；代码基线 `main@6268097e6a551c011a4cb4b37730032e11eb8380`。
> **口径**：基线**没有**统一事件收件箱/事件日志；WS 帧是可选的瞬时载体（`H/message_event_publisher.dart:1-16`），多数「事件」目前是业务行/内存状态/审计行。本目录把**候选事件 ID、真实唯一写入者、载体与来源 ID/修订、受众、补拉、失效、R3 计划、O 消费者与降级**一次写清；事件 ID 是 O1 建议，供 O4 回放、O6/O7 建收件与回执表、O8 路由、O11 投递、O12 展示。
> **状态标签（方案稿 C.3）**：**已满足**＝基线已有该语义，字段可直接消费；**可适配**＝R3 已规划（未合并）/基线同义不同名，由 O 适配器转换；**须后补**＝基线与 R3 均无现成字段/事件，O 线在 V2 后自补，或需 R3 提前加字段/改事务（走原修订流程）。R3 的 44 单元在基线**均未实现**；B0 报告 PR #419 未合并，以 PR 分支为准。
> **路径缩写**：`H/` = `apps/host/lib/src/`；`C/` = `apps/client_flutter/lib/`；`P/` = `packages/`；`ORIG/` = `apps/host/lib/`。
> **配套**：[总览与身份映射](organism-o1-overview.md) · [能力对照表](organism-o1-capability-map.md) · [三层状态图](organism-o1-state-models.md) · [复现材料](organism-o1-repro-cases.md)

---

## 0. 读法：事件信封与判定规则

### 0.1 候选事件信封（O4/O6/O7 落地；语义是 O1 要求，字段名可调）

| 字段 | 含义 | 基线可复用来源 | 缺口 |
|---|---|---|---|
| `event_id` | 事件唯一键（来源内稳定） | 各表 PK/`id`、`messageId`、`operation_id` 候选 | 无统一事件表（`ai_event_inbox` 不存在） |
| `source` | 唯一来源模块（动作/审批/撤回/世界/Agent/…） | 代码路径区分 | 消息无 `origin` 列（M1 计划） |
| `instance` | `(owner_id, ai_profile_id)` | 各表按不同键（见能力对照表 §4） | 需统一适配；`ai_state_heads` 须后补 |
| `source_id` / `source_rev` | 领域来源 ID 与修订/序号 | `messageId+revision+seq`（已有）；`activity_log.id`；`scheduler_state.revision`；`grant.revision`；`image_generations.id`；`agent_runs.id` 等 | 多数域无 revision：约定、跟进、记忆、life_state、世界对象、收藏、附件 |
| `world_rev` / `seq` | 世界/空间事件序号与 epoch | 仅内存每空间 `seq`/`epoch`（重启变、不可补拉） | W2 可靠事件序号（计划） |
| `occurred_at` / `recorded_at` | 事实发生/被登记时间（UTC） | 多数表有 `created_at`/`at`/`*_at` | 需统一 + `asOf` 水位 |
| `cause_id` | 因果来源（消息 ID、操作 ID、窗口 ID、请求 ID） | `clientMsgId`、`source_message_ids`、`owner_reply_attempts` | 目标/步骤级因果链（O6/O7） |
| `audience` | 可见受众（实例私有、会话成员、群、访客、公开） | 各域分散裁决 | 无统一受众字段/投影（G-12） |
| `confirmer` | 确认/审批人（主人、系统、触发规则） | 审批表/审计部分有 | 多数无记录（主动跳过、不打扰原因等） |
| `payload refs` | 只存引用/摘要，不复制正文 | 消息/记忆/附件/收藏已引用式 | O 线须坚持不把正文写进事件/审计 |
| `invalidation` | 如何失效（撤回、删除、撤权、过期、替换、迟到） | 各域见下表 | 无跨模块失效广播 |
| `debounce/dedupe` | 幂等键与合并窗口 | `capture_key`、`dedupe_key`、`clientMsgId`、`requestId`、`(run_id,seq)` 等 | 无统一去重/水位 |

### 0.2 全局规则

1. **每个事实只有一个唯一写入者**（见 §1.2）；事件由该写入者在同一事务登记，协调器只消费，不改写源事实。
2. **位置帧（2–5 Hz）不进入协调器/模型**；进入协调器的是业务变化（到达、门锁、座位易主、来源失效、时间窗到期）。样式化渲染数据只作显示。
3. **受众过滤先于消费者**：群聊/访客/其他实例看不到私聊约定、收藏、关闭原因；世界快照 `occupants` 的原始账号列表不得直接进群/访客投影。
4. **没有可靠事件时**：走显式刷新取快照，标**只读**；不能据此声称「自主反应/不打扰选择」已验证（方案稿 A.6 第 1 条）。
5. **回执/重复/迟到**：同 `(instance, goal_id, operation_id, source, receipt_id)` 只推进一次；迟到回执只校正事实；旧 `authEpoch`/`exec_gen`/`intent_rev` 结果只校正、不复活意图（状态图 1.2）。
6. **模型输出、AI 自述、预览帧、推送受理、TTS 合成 200、本地展示都不等于领域事实回执**。
7. **R3 计划未合并前**：所有「可适配」都必须有降级路径；不在 O1 声称已验证。
8. **B0 校准**：B0 报告 PR #419（OPEN，head `a07ba8ddf3a531cc0e8874d3786cea87dc3635a4`，分支 `agent/r3-b0/baseline-b0-ac93b90c8ecc`，17 个文件）声明 main 与基线同为 `6268097e`；基线 schema 1309 / 137 migrations，协议 1、`/api/v1`，17 工具、无 `create_document`；AVD 非真机、Nightly 红为模拟器启动超时、release 未重建。引用 B0 证据写 PR 分支相对路径，不写成已合入。

---

## 1. 事件目录

### 1.1 目录结构

按域分表；每行给出：**候选事件 ID**、**唯一写入者（生产者）**、**来源 ID / 修订 / 序号**、**触发条件**、**受众 / 确认人**、**当前载体·补拉·失效**、**C.3 状态**、**R3/O 消费与未接通降级**。

### 1.2 唯一写入者总表（按效果）

| 效果/事实 | 唯一写入者（基线） | 事件来源 ID | 计划/缺口 |
|---|---|---|---|
| 消息行/序号/修订/撤回/编辑 | `MessagesModule._send`/`SqliteMessageStore.appendInTransaction`（`H/messages/sqlite_message_store.dart:157-579`） | `messageId`、`seq`、`revision`、`clientMsgId` | M1 补 `origin`/事务内登记/按目的地回执；M2 双游标与修订去重 |
| 已读游标 | `MessageStore.ack`（设备 `message_acks` + 账号 `message_account_reads`） | `conversationId`、`deviceId`、`seq`、`accountReadSeq` | 已读 ≠ 送达；N1/N2 四时间点未实现 |
| 定时消息 | `ScheduledMessageService`（`H/messages/scheduled.dart`） | `scheduledId`、`status`、`deliverAt` | 不进 AI 回复；M3 游标/取消索引；无送达 |
| 收藏 | `FavoritesService`（`H/messages/favorites.dart`） | `favoriteId`、来源 `messageId` | 无事件；O9 补 `resolveFavorite`/来源修订 |
| 附件/媒体 | `AttachmentService`（`H/messages/attachments.dart`） | `attachmentId`、`sha256` | 无 refId/版本/统一裁决；A1–A4 计划 |
| AI 回复认领 | `OwnerAiDirectReplyObserver`→`owner_reply_attempts` | `(sourceMessageId, aiProfileId)`、`requestId` | M1 统一输入路由后对齐；O8/O11 |
| 主动消息（规则问候/模型主动） | `OwnerRuleGreeting` / `OwnerModelProactive`（各自单写） | 消息 `clientMsgId=rg_/mp_…`、设置 `revision`、`delivery.last_at/day`、audit | T2 统一槽位/尝试/回执/限额；M1 分发；N1/N2 送达证据 |
| 生活活动/空档 | `LifeEngine.tick`（`H/ai/life/life_engine.dart:103-223`） | `activity_log.id`（`activity_*`/`gap_*`）、`life_state` | 无事件/版本广播；T1/T2/T3 |
| 每日计划/细节 | `LifeScheduler._generateAndStore/_saveDetail` | `scheduler_state.revision`（读接口不吐）、`activity_id` | 无事件；W4 活动映射 |
| 生活→世界位置镜像 | `LifePresenceBridge.sync` + 世界 `PresenceService` / `WorldJourneyService` | `life_presence.updated_at`；世界 `world_presence` | **基线桥直视 presence 并自行启程**；O10 需收敛到世界端口单写/动作实例 |
| 约定/提醒 | `CompanionCommitments`（`H/ai/companion/commitments.dart`） | `commitmentId`、`status`、`source_message_ids`、`reminder_kind`/`delivered_at` | 无 revision/事件；自动提取无生产者；T2/O11 提醒与送达 |
| 记忆 | `MemoryStore.capture/transition` + `OwnerAutoMemory`（自动记忆管理） | `encrypted_memory.id`、`capture_key`、`status/tier`、`memory_source_messages` | 无 revision/事件；来源修订/撤回失效待补 |
| 人格卡 | `SqlitePersonaService._write`（`H/ai/persona/persona_service.dart:593-637`） | `persona_cards.version` + `persona_history.id` | 无事件广播；P2 每 30 分钟 bump 版本；建议拆分 P0/P1 身份版本与 P2 实时状态 |
| 权限/同意/开关 | `owner_ai_direct_grants` 触发器、各设置表 owner 写、`ai_social_levels`、群策略 | `grant.revision`/`enabled`；各设置 `revision`；群成员表 | 无统一事件；撤权在各域执行前重查；世界/群撤权弱（G-17） |
| 图像生成/审批 | `ImageGenerationService`、`ImageApproval` | `image_generations.id/status/attachment_id`、审批 `status` | 无事件/操作 ID；O 线后续域 |
| 朋友圈 | `MomentService` | `momentId`、`moment_seq`、`visibility` | 无事件/通知；AI 仅生图审批路径 |
| 世界位置/拜访/布局/门 | `PresenceService`（位置/拜访持久化）、`WorldSyncService`（帧/动作）、`DoorRegistry`（内存） | 每空间 `seq`/`epoch`、`visitId`、`world_presence_events.id` | 门/行程/seq 内存；无对象版本/座位/动作实例；W1–W5 计划 |
| 独立 Agent 运行/工具/审批/回写 | `AgentBroker` + `AgentCoreSupervisor`（`H/agent/agent_broker.dart`） | `runId`、`agent_run_events(run_id,seq)`、`approvalId`、`final_message_id`、`schedule_id` | 自研 Agent，非 DSH；无 DSH Go/官方 UI/人格历史注入/续办；G0–G7/O13 计划 |
| 插件状态/工具调用 | `PluginController`（设备本地）/ `PluginAgentToolBridge`（内存审计） | 工具名/ok（无参数）；无 ID | 仅 Android 私有聊天；无宿主入库；O13 边界 |

---

## 2. 逐域事件目录

### 2.1 身份、人格与授权事件

| 事件 ID | 唯一写入者 | 来源 ID·修订/序号 | 触发条件 | 受众·确认人 | 当前载体·补拉·失效 | C.3 状态 | R3 计划 · O 消费 · 未接通降级 |
|---|---|---|---|---|---|---|---|
| `identity.profile_registered` / `identity.operator_changed` / `identity.removed` | `AiIdentityResolver.register`（`H/models/ai_identity.dart:66-104`）；`sqlite_departure_store` / `db_authenticator.removeOwnAi` | `ai_profile.id`、`ai_operator`、`account.disabled`；**无 revision** | owner 注册 AI 档案；owner 离开处置（transfer/delete/retain）；删除自有 AI | owner/系统；无逐次确认 | 读：`GET /ai-profiles/{aiId}`、`GET accounts/me/ai`；无事件、无推送；失效：改绑/禁用后各解析点重查 + grant 触发器 | 可适配（事件须后补） | G3a/G3b 绑定、E1/E2 映射、O3/O6/O13/O14；未接通：每请求重查；无授权代次统一事件 |
| `persona.changed`（含 `initialized`/`selfIterate`/`edit`/`lock`/`revert`） | `SqlitePersonaService._write`（`H/ai/persona/persona_service.dart:508-545,593-837`）；`LifePersonaSync` 触发 P2 selfIterate（`H/ai/life/life_persona_sync.dart:61-136`） | `persona_cards.version`、`persona_history.id/version/kind/actor_id`、`evidenceIds` | owner initialize/edit/lock/revert；或心跳后 P2 自迭代（≥30min，仅 P2）；**P0/P1 提议/自迭代无生产者** | owner 私有；Agent `read_persona` 按授权；确认人：owner 操作；P2 自迭代为系统规则、无逐次审批 | 读 `GET persona`、`GET persona/history?afterVersion`；无推送；失效：新版本覆盖当前、revert 追加新版本、locked 拒 P0/P1；E1 导入重置 version=1、丢历史 | 可适配（P0/P1 提议须后补） | O3/O12 卡面与模型同版本；O13 最小投影；O14；未接通：下一轮/下一拍读取，缓存可能滞后；**不要把 P2 频繁 bump 直接当 personaRev** |
| `grant.changed`（owner↔AI 直聊同意） | `OwnerAiDirectConsent.open/revoke` + 触发器（`H/social/owner_ai_direct_consent.dart:156-284`；`H/social/owner_ai_direct_migration.dart:19-70`） | `owner_ai_direct_grants.revision`、`enabled`、`ai_account_id`、`conversation_id`；**无事件** | 主人显式开/关；改绑/停用/拉黑/改 operator/删 AI 触发器 `enabled=0,revision+1` | owner；审计 `owner_ai_direct.open/revoke`（无正文） | 读 `GET /ai-profiles/{aiId}/direct-conversation`；无推送；失效：回复/主动/记忆/Agent 执行前实时重查 grant+来源戳 | 可适配 | T1 授权证据、M1/M2、G4b；O3/O4/O7/O8/O13；未接通：触发器和重查即时拦截，**旧审批/旧代次依赖各执行点复验** |
| `capability.changed`（主人开关/四态原因源，O 线聚合） | 各设置表 owner 写（主动/回忆/自动记忆/图像/群策略/Agent 策略等）；无统一写者 | 各表 `revision`/`enabled`/`blocked` | 主人改任意开关/静默/限额/权限 | 实例/按能力；确认人 owner | 读各接口；无统一事件；失效：下一轮判定/触发器清 slot | **须后补**（聚合事件与四态原因；源字段可适配） | T1/T3/O6/O12：`describe`/四态、卡面/模型同源；未接通：各域读取时计算，无法解释「为何不能/为何没做」 |

### 2.2 生活、心情、时间与主动事件

| 事件 ID | 唯一写入者 | 来源 ID·修订/序号 | 触发条件 | 受众·确认人 | 当前载体·补拉·失效 | C.3 状态 | R3 计划 · O 消费 · 未接通降级 |
|---|---|---|---|---|---|---|---|
| `life.activity.changed` | `LifeEngine.tick`（`H/ai/life/life_engine.dart:103-223`） | `activity_log.id`（`activity_*`）、`life_state.last_activity_at`；**无 revision** | 60s tick 且距上次活动 ≥60s；活动枚举/位置/精力/心情/存在感/专注 | owner 私有（生活读路由）+ 世界镜像短标签；无逐次确认 | `GET life`（state+最近 20 条）；无事件/订阅；无撤回；下一活动覆盖 state（历史留 log） | 可适配（事件与版本须后补） | T1 时间/上下文、T2 槽位、T3 时区、W4 活动映射；O3/O4/O5/O11/O12；未接通：显式快照只读，不能声称自主反应已验证 |
| `life.gap.recorded` | `LifeEngine.tick`（`H/ai/life/life_engine.dart:121-154`） | `activity_log.id`（`gap_*`）、`gap_start` | 首个 tick 或恢复后距 `last_heartbeat_at` > `gapThreshold`（默认 5min） | owner 私有；无确认 | `GET life`；无事件；离线只记空档不补写活动 | 可适配 | T1/T3、O11/O15（恢复不重放旧槽）；未接通：空档只在读时可见 |
| `life.plan.generated` | `LifeScheduler._generateAndStore`（`H/ai/life/life_scheduler.dart:324-408`） | `scheduler_state.day`、`revision`、`plan_json.generatedBy`（读接口不吐 revision/item id） | 当日首 tick 且本地 ≥08:00（硬编码 UTC+8）；模型失败/超预算回退规则 | owner 私有；无逐次确认 | `GET life/plan`；无事件/增量；当日计划不改、跨日新行 | 可适配（版本曝光须后补） | T1/T3、W4、O5/O11/O12；未接通：轮询/快照；缺「改地点→局部重排」的步骤载体 |
| `life.detail.generated` | `LifeScheduler._saveDetail`（`H/ai/life/life_scheduler.dart:799-816`） | `life_activity_details.activity_id` | owner 查看某活动且尚无细节（1 次模型；B0Life 预算） | owner 私有 | `POST life/detail`；无事件；一次生成不重写 | 可适配 | T1；O12；未接通：按需拉 |
| `life.followup.created` | **无生产者**（`LifeScheduler.addFollowup` 仅测试调用，`H/ai/life/life_scheduler.dart:252-285`） | `life_followups.id`（`lf_*`）、`due_at`、`asked_at`；**无 status/revision** | 设计：记忆提取/约定关联；基线无入口（无 HTTP/工具/模型调用） | owner 私有；无确认 | `GET life/plan` 含当日/逾期；无事件；无取消/改期；过期只在读取过滤 | **须后补** | O11（面试牵挂来源→目标）；未接通：基线不能从对话自动建立跟进；需 O8/O11 补来源、目标关联与取消 |
| `life.followup.due` / `life.followup.asked` | `LifeProactiveContext` 读；`LifeScheduler.markFollowupAsked`（由 `OwnerModelProactive._poll:769-780` 调） | `life_followups.id`、`asked_at` | 模型主动槽：due < now+12h 最早未问一条；消息入库成功后补标 asked | owner 私有；`asked_at` 为发送后标记 | 标记是 `try/catch` 后置 UPDATE；**非送达/非事务**；无事件；失败该槽可能重复选中 | 可适配（送达证据须后补） | T2/M1/N1/N2；O5/O11；未接通：`asked_at` 只是「已尝试写入消息」，不证明送达 |
| `life.presence.projected` | `LifePresenceBridge.sync`（`H/ai/life/life_presence.dart:101-220`）→ `life_presence` + 世界 `PresenceService`/`WorldJourneyService` | `life_presence.updated_at`；世界 `world_presence`/`seq` | 每次活动记录且桥注入；有活动行程只刷元数据；房间内保坐标；否则按 location 映射/`startStroll`/`startRoomMove` | owner 卡面 + 世界可见受众（短标签）；无确认 | 无事件；世界走帧/快照；`markHostOffline` 只改标签 | 可适配（写入口需收敛） | W2/W4/W5、T1、E2；O3/O4/O10；**基线心跳直写 presence 并自行启程**，O10 必须以世界端口/动作实例为准，禁止双写覆盖到达位置 |
| `life.proactive.due`（O11/T2 触发） | T2 槽位/时钟（计划）；基线为 `OwnerModelProactive.poll` / `OwnerRuleGreeting._poll` 10s 轮询 | 计划：槽位 ID/租约代次；基线 `due_at`/`nominal_at`/`observed_through` | 有效槽到期；开关/L3-L4/静默/间隔/日限/预算/模型可用 | owner 私聊；确认人：主人预先开启设置，无逐次审批 | 轮询；`observed_through` 提前推进；无事件；失效：关闭/停/换绑触发器清 slot | 可适配（T2 未实现） | T2/T3/T4/M1/N1/N2；O11；未接通：只跑纸面/隔离回放，真实发送数 0；不另起发送器 |
| `life.proactive.decided`（候选；决策记录） | **不存在**（O5/O11 新建） | 计划：`decision_id`、`cause_id`、原因码、`defer` 条件、`recheck` | 忽略/稍后/询问/行动/本次不打扰 | owner/审计（获准原因）；O12 展示 | 无载体；不可拉 | **须后补** | O5/O11/O12；未接通：不打扰/跳过不可解释（只有设置读时计算 `budgetBlockReason`） |
| `life.proactive.sent`（规则/模型） | `OwnerRuleGreeting._deliver`（`H/ai/life/owner_rule_greeting.dart:306-402`）或 `OwnerModelProactive._deliver`（`H/ai/life/owner_model_proactive.dart:1011-1087`） | 消息 `clientMsgId=rg_…/mp_…`；`owner_rule_greeting_delivery.last_day/last_sent_at` 或 `owner_model_proactive_delivery.last_at`；audit `*.sent` | 槽到期 + 全部门控通过；消息/水位/审计同事务 | owner 私聊；无逐次审批 | 消息同步可见；无送达回执；失效：关闭/停/换绑清 slot，**已发不可撤回**（消息域 24h 撤回另办） | 可适配（送达须后补） | T2/M1/N1/N2、O11/O12；未接通：只能标「已发待确认」，禁止当送达；两套主动器各自计数，存在同日双发（G-21/G-25） |
| `life.proactive.skipped` | **无落库者**（跳过只推进游标）；设置读时可算 `budgetBlockReason` | 无 | 静默/关闭/等级不足/B3 不足/间隔未到/礼貌规则/慢模型跨槽/换绑 | 无 | 无载体；T3 计划「下次计划/跳过原因」 | **须后补** | T2/T3/O11/O12；未接通：无法解释「为何没发」 |
| `life.proactive.settings.changed` / `life.proactive.self_adjusted` | `OwnerModelProactive.settings/selfAdjust/revert/stopSettings`（`…:148-284,286-550,574-710`）；`OwnerRuleGreeting.settings/stopSettings` | `owner_model_proactive.revision` + `_history(actor=owner/self)` + audit；`owner_rule_greetings.revision`（无历史） | owner 改设置/全局停/回滚；到期槽前自动调整（两天未回→日限 1；有回→日限+1/间隔−60） | owner 私有；self_adjust 不经审批 | 读设置/历史/回滚；无事件；失效：`revision+1` 清 slot | 可适配 | T2/T3/O11/O12；未接通：轮询设置；规则问候无历史/回滚 |

### 2.3 记忆、约定与目标事件

| 事件 ID | 唯一写入者 | 来源 ID·修订/序号 | 触发条件 | 受众·确认人 | 当前载体·补拉·失效 | C.3 状态 | R3 计划 · O 消费 · 未接通降级 |
|---|---|---|---|---|---|---|---|
| `memory.captured` | `OwnerAutoMemory.captureAccepted`→`MemoryStore.capture`（`H/ai/memory/owner_auto_memory.dart:470-509`；`H/ai/memory/memory_store.dart:166-284`）；或 Agent `write_memory` 工具 | `encrypted_memory.id`、`capture_key`、`status`、`tier`、`evidence`、`memory_source_messages`；**无 revision** | 自动记忆开启 + owner 私聊来源戳匹配 + 规则（T0/T1；≤512B；≤50 条）；或 Agent 审批写入（`modelClaim`→pending） | owner 私有；T0 自动 active，T1/模型声明 pending 待 owner 确认（Agent 不能自确认） | 读 `GET owner-auto-memory*`/memory-library；无事件；来源事后撤回/编辑不自动失效；删除/离开清理 | 可适配（事件/来源修订须后补） | M1/M2、A1、E1/E2、T1；O4/O8/O11/O14；未接通：轮询/上下文读取；来源失效只在下次查询过滤 |
| `memory.transitioned` | `OwnerAutoMemory._transitionEntry` / `_private`（`…:394-466,797-834`） | `encrypted_memory.status/tier`；audit `memory.transition/private`；设置 `revision` | owner 确认/拒绝/删除/清空/转 T2（管理页/收件箱） | owner；模型不得确认自己的记忆 | 行状态 + audit；无事件；T2 不进召回/导出/注入（向量触发器删除） | 可适配 | O11（结果入记忆候选）、O14；未接通：卡面/后续轮次读当前行 |
| `memory.recalled` | `MemoryRecallService.recall`（`H/ai/memory/memory_recall_service.dart:105-146,385-404`） | `memory_recall_log`（metadata only：request_id/status/counts/latency）；无正文/query | S2 owner 私聊模型请求召回或 Agent `read_memory`；需 per-AI 回忆授权（默认关）+ live grant | 当前 owner 私聊/授权 Agent；无逐次确认 | 只作用于当前轮；日志可查；失效：hydrate 二次过滤撤回/编辑/越权；关闭授权/换绑 → blockedStale | 可适配 | T1、M2、A1；O3/O4/O8；未接通：无「为何记得/为何不记得」可解释事件；已注入内容不可收回 |
| `memory.notes.changed` | `OwnerMemoryNotes`（`H/ai/memory/owner_memory_notes.dart`） | `owner_memory_notes` 行 + `owner_memory_note_settings.revision`/`target_token` | owner 增删/清空/开授权 | owner 私有；独立注入段 | 读设置/列表；无事件；关闭/换绑清授权 | 可适配 | E1/E2（域外待核）、M1/T1；O8；未接通：按轮注入 |
| `commitment.candidate.created` | `CompanionCommitments.createCandidate`（`H/ai/companion/commitments.dart:204-264`），经 `POST commitments/candidates` 或便利贴升级（`H/creative/sticky/sticky_service.dart:633-…`） | `companion_commitments.id`、`status=candidate`、`source`（`owner_manual/chat_rule/model_extract`）、`evidence_level`、`source_message_ids`、`dedupe_key`、`candidate_expires_at`；**无 revision** | **基线仅 owner HTTP 或便利贴升级；无自动模型/规则对话提取生产者**（`model_extract` 只有枚举/校验） | owner 私有；收件箱 `commitment_candidate`；确认人 owner | 读 `GET commitments`/`GET proposal-inbox`；无事件/通知；过期惰性转 cancelled（list/confirm） | 可适配（自动提取与修订须后补） | A1（来源校验）、T2、E1、M1/M2；O5/O8/O11；未接通：面试候选需 O11 补「对话→候选」生产者；来源消息无修订复验 |
| `commitment.decided`（confirm/reject/cancel/complete/expire） | `CompanionCommitments.confirmCandidateInTransaction/rejectCandidateInTransaction/transition`（`…:310-495`） | `status`、`decided_at`、`completed_at`；audit `commitment.*`；确认时同事务写两条 `companion_commitment_reminders`；无 revision | owner 收件箱/约定页动作；惰性过期 | owner 必须确认；收件箱事务入口 | 读约定/收件箱；无事件；取消/完成不可回退；提醒行保留、JOIN 过滤不再返回 | 可适配（事件/修订须后补） | T2/T3/O11/O14；未接通：轮询；旧槽结果需复核来源修订与效期 |
| `commitment.reminder.due` / `.acknowledged` | `CompanionCommitments.dueReminders` 读；`acknowledgeReminder` 写 `delivered_at`（`:497-585`）；提醒位点在确认时创建（`:773-816`） | `(commitment_id, reminder_kind)`、`due_at`、`delivered_at` | 客户端轮询到期提醒；owner 点击后 ack；静默窗移位到 08:00 | owner；ack 非送达确认 | 拉取式 `GET commitments/reminders`；无推送；失效：取消/完成后过滤；`delivered_at` 只是已展示 | 可适配（T2/N1/N2 须后补） | T2/T3/N1/N2；O11/O12；未接通：无后台推送/离线补偿；`delivered_at` ≠ 送达/已读 |
| `goal.changed` / `goal.checked` | `GoalService`（`H/creative/goals/goal_service.dart`） | `goals.id`/`goal_checks(goal_id, check_day)`；无 revision | 仅 owner 创建/归档/打卡/撤销今日（CR-06 每日目标；subject 可为自己或名下 AI 账号） | owner 私有；AI 无读写路由 | `GET /goals`；无事件/通知；归档不删；撤销只删当日 | 不纳入 O（owner 功能） | 与 `ai_life_goals`（角色行动目标）**不是同一物**；O6/O14 数据清单需覆盖；未接通：无 AI 动作 |

### 2.4 消息、聊天、群与权限事件

| 事件 ID | 唯一写入者 | 来源 ID·修订/序号 | 触发条件 | 受众·确认人 | 当前载体·补拉·失效 | C.3 状态 | R3 计划 · O 消费 · 未接通降级 |
|---|---|---|---|---|---|---|---|
| `message.accepted` | `MessagesModule._send`/`appendGeneratedImage`→`SqliteMessageStore.appendInTransaction`；`accepted_message_jobs`（仅 HTTP+生图） | `messageId`、`seq`、`conversationId`、`revision=0`、`clientMsgId`；`accepted_message_jobs.state` | 成员可发 → 校验 → `prepare` → `appendIncoming` → commit；同键幂等返回 duplicate | 会话可读成员（含历史下界）；无确认人 | WS `MessageEventFrame`（可选瞬态）+ `GET …/sync?afterSeq&afterRevision&readState=1`；失效：撤回/编辑/离开删除 | 可适配（**已满足**：消息身份/序号/修订/下界/删除水位；M1 补 `origin`/按目的地回执/同键异摘要冲突） | M1/M2；O4/O7/O8/O11；未接通 WS：轮询 sync；无可靠事件→协调器只读；同键异内容基线返回 duplicate（除生成投递）→ 须 M1 坐实冲突语义 |
| `message.edited` | `SqliteMessageStore.edit`（`H/messages/sqlite_message_store.dart:501-579`） | `messageId`、新 `revision`、`editId`、`message_edits`（旧正文） | 发送者编辑自己的未撤回消息 | 会话可读成员 | `MessageRevisionFrame`（可选）+ sync 差集；`afterRevision` 增量；失效：后续引用以最新正文（收藏/历史复验） | 可适配 | M2；O4/O8；未接通：靠 sync 比较 revision；无权威修订事件给协调器 |
| `message.recalled` | `SqliteMessageStore.recall`（`:451-498`） | `messageId`、`recalled_at`、`revision+1`；seq 不变；正文占位 `{"recalled":true}`；**不改 seq** | 发送者本人 24h 内；非撤回 | 会话可读成员；审计只记 ID | `MessageRevisionFrame` + sync；失效：收藏隐藏、附件 404、历史配对跳过、观察者若未认领不再回复；**不自动失效已生成记忆/已播内容** | 可适配 | M2/A1；O4/O8/O9；未接通：无撤回派发；播前/引用复验必须同步；记忆/候选来源修订待补（G-21） |
| `message.removed`（离开/移出删除标记） | 成员离开/被移出路径→`message_seq_deletions` | 会话 `seq` 空洞 + 删除标记；无正文 | 账号离开或移出群 | 相关会话；历史下界抬高 | sync 合法空洞 + `firstVisibleSeq`；失效：历史下界前不可见 | **已满足**（P1-01） | M2/E2；O4/O14；未接通：下界/删除水位需 E2 重放；无事件 |
| `message.read` | `MessagesModule._ack`→`MessageStore.ack`（设备 `message_acks` + 账号 `message_account_reads`） | `conversationId`、`deviceId`、`acknowledgedSeq`、`accountReadSeq`、`accountId` | 客户端 ack 读到某 seq 且可见 | 同账号设备/会话可读者；无确认 | `message.read` 帧 + `MessageReadFrame`；只进不退；撤设备不回退 | **已满足**（读游标语义） | M2/N1；O11/O12；**这是已读，不是送达**；不能完成「送达」目标；N1 点击已读联动未实现 |
| `message.delivered` / `message.delivery.failed`（投递收件确认） | **无**（计划 T2/M1 提交 + N1/N2 收到/展示/阅读） | 计划：消息 ID + 目的地/设备 + 最大修订 + 回执 ID | 真实设备收到/展示；离线补偿 | 发送者/协调器（获准）；确认人为收件设备 | **不存在**；WS 帧/本地通知不是回执；基线只有发送水位/已读 | **须后补（待核）** | O11：真实送达完成关心目标；无证据保持「已发待确认」，不自动重发；见 §4 待核项 |
| `message.scheduled.delivered` | `ScheduledMessageService`/`MessagesModule._publishScheduledDelivered` | `scheduledId`、`status=delivered/expired/cancelled`、`deliverAt`、`delivered_published_at`、`client_scheduled_id` | 到点投递；`scheduled:<id>` 幂等；超 24h 未投递 → expired | 会话可读成员；定时发送者 | `MessageEventFrame`+消息 sync；定时列表 `status/cursor`；**不进 AI 回复观察者** | 可适配（M3 客户端续页须后补） | M1/M3/M4、T2/T3；O11（区分主人定时/AI 主动/系统提醒）；未接通：无来源标记，O11 无法区分；`delivered` 仅指已入库 |
| `message.ai_reply.requested` / `.completed` / `.failed_or_discarded` | `OwnerAiDirectReplyObserver`→`owner_reply_attempts`（`H/brain/owner_reply_attempts.dart:54-110`） | `(source_message_id, ai_profile_id)` PK；`requestId`；`reply_id`/`status`/`safe_failure_code` | owner 直聊文本通过 `_load`（grant+来源戳+未撤回未编辑+非群）且 `claimInTx` 成功 → completed/failed/discarded（及重复批 leader） | owner 私有；grant 同意；无逐次审批 | `GET …/owner-reply` 状态路由 + WS 预览 `AiReplyDeltaFrame`（瞬态，终态以 canonical 行为准）；失败不重派 | 可适配 | M1 输入侧、O8/O11；未接通：协调器只能读状态/消息；**认领后崩溃留 pending 不重领**；无结构原因码 |
| `membership.changed` | `ConversationService`（增/移/退/删 AI）；`onMemberRemoved` 仅回调语音房 | 无事件；`social_members` 行；`firstVisibleSeq`；无 revision | 加群/移出/退群/撤回 AI | 群成员/相关会话；群主审批入群 | 全量成员查询；历史下界/seq 空洞；无统一权限事件 | **须后补（待核）** | M4/O4/O8/O10/O13；撤权即时依赖各域重查；**基线群成员移除不广播到 world/agent/brain**（G-17） |
| `permission.changed`（群策略/拉黑/好友/访客） | `GroupAiPolicy` 设置写；`friendship_service`/block 路径；世界拜访准入 | 群 AI 设置无事件；好友/拉黑表；`world_visits` | 群主改策略/静音；拉黑/好友变化；请出/到点结束 | 相关账号/实例；无统一确认 | 各域表重查；世界帧按 `visiblePositions` 下一拍收敛；**`_canWatch`/门动作不查拉黑**（未核实） | **须后补（待核）** | O4/O8/O10/O13；撤权「即时生效」在世界/群边界证据不足（G-17） |

### 2.5 收藏、附件、图像、朋友圈与插件事件

| 事件 ID | 唯一写入者 | 来源 ID·修订/序号 | 触发条件 | 受众·确认人 | 当前载体·补拉·失效 | C.3 状态 | R3 计划 · O 消费 · 未接通降级 |
|---|---|---|---|---|---|---|---|
| `favorite.added` / `favorite.removed` | `FavoritesService.add/remove/updateMeta`（`H/messages/favorites.dart:54-257`） | `favorites.id`、来源 `message_id/conversation_id`；无 revision/事件 | owner 收藏/移除可见消息、文本、链接、文件 | owner 私有；无确认 | `GET /favorites`、搜索；无事件；源撤回/下界变化→下次读跳过（行仍在） | 可适配（事件须后补） | O9：`resolveFavorite`/来源修订/失效信号；未接通：轮询/播前复验；AI 聊天不可读收藏 |
| `favorite.source.invalidated` | **无显式生产者**；`FavoritesService._render` 惰性判定（`:406-451`） | 依据 `messages.recalled_at/seq<first/行删除/不可见` | 来源撤回/编辑（跟随最新正文）/历史下界变化/删除 | owner 私有；无确认 | 下次 list/search/`resolveFavorite` 时判；无推送 | **须后补** | A1 `resolveVisibleRef`；O9：播前复验失败终止；未接通：已播/缓存内容不能追回 |
| `attachment.uploaded` / `attachment.deleted` / `attachment.expired` | `AttachmentService.completeUpload/deleteAttachment`（`H/messages/attachments.dart`）；过期无（`CleanupService` 仅 `media_assets`） | `attachments.id`、`sha256`、`kind`、`conversation_id/owner_account_id`；**无 refId/版本** | 分片上传完成；owner 删除；A4 计划到期/回收 | owner 或会话成员（按消息引用）；owner 删除确认 | 元数据/字节路由（no-store）；撤回消息/删附件→404；无事件；90 天清理未接 attachments | 可适配（A1–A4 计划；过期须后补） | A1/A2/A3/A4；O9（媒体需 A2）、O14；未接通：消息级复验；无统一裁决/引用回收/到期信号 |
| `image.generation.completed` / `.failed` | `ImageGenerationService.generate`（`H/models/image_generation.dart:629-798,821-1085`） | `image_generations.id`、`status`、`attachment_id`、`scene`、`request_id`；audit `image_generation.*` | 用户 HTTP 请求或 60s 生产者（场景开、日未用、静默/L0/停止外、预算） | owner+AI 私有；日记/朋友圈审批前不公开；好友交付需 grant | `GET …/image-generations/{id}`；无事件；已产出无撤回/取消；`producer-<scene>-<usageDay>`/`requestId` 幂等 | 可适配（事件/动作壳须后补） | 后续域（D.2/G6）；无 O 专属单元；未接通：读状态；**聊天无 `generate_image` 工具** |
| `image.approval.requested` / `.decided` | `ImageProducerService` 建 `companion_image_approvals`；`ImageApproval` 决定→`ImageApprovalComposition` 应用 | `generation_id`（唯一 pending）、`target_kind=diary/moment`、`status`、`payload.attachment_id` | 日记/朋友圈配图生成后待审；owner 通过/拒绝/过期 | owner 决定；收件箱显示；AI 无确认权 | `GET proposal-inbox`/审批路由；无事件；批准后日记附件/带图动态写同事务，失败清 AI 副本 | 可适配 | 后续域；O12 可展示待决定；未接通：轮询 |
| `image.delivered`（生图交付/审批后动态） | `GeneratedImageDeliveryService`→`MessagesModule.appendGeneratedImage`；或 `MomentService.publishGeneratedInTransaction` | 消息 `generationId/generated/generatedLabel`/`clientMsgId=producer-<scene>-<generationId>`；动态 `moments.id`/`moment_seq`；无送达回执 | 生成完成交付 owner 直聊/好友直聊（需 grant+owner REST）；审批通过发动态 | 会话可读成员/动态可见者；owner 授权/审批 | 消息 sync；feed `afterSeq`；无事件；消息 24h 撤回、动态作者删除 | 可适配（事件/回执须后补） | 后续域；O11/O15 可复用消息回执；未接通：以消息行代替送达 |
| `moment.published` / `moment.deleted` | `MomentService.publish/deleteMoment`（`H/moments/moments_service.dart:395-497,637-660`）；AI 唯一路径 `publishGeneratedInTransaction`（`:499-615`） | `moments.id`、`moment_seq`、`visibility∈self/friends/all`、`generated/genared_label`；无 revision/事件 | 活跃人类发布（owner 或 Agent `publish_moment` 以 owner 身份+审批）；AI 经生图审批；作者删除 | 按 visibility/好友/拉黑裁剪；Agent 逐次审批；AI 生图审批 | `GET /moments?afterSeq`（向下翻更早，不是事件游标）；无推送；删除级联 | 可适配（事件须后补） | 后续域（FR-26 自主动态未实现）；O15；未接通：拉取；AI 自主/评论/点赞均未实现 |
| `moment.interaction.changed`（评论/点赞） | `MomentService.addComment/deleteComment/like/unlike`（`:768-963`） | `moment_comments`/`moment_likes`、计数；无事件 | 活跃人类对可见动态操作 | 动态可见者；无确认 | `GET comments`/feed 计数；无事件/通知 | 可适配 | 后续域；O15；未接通：无感知 |
| `plugin.state.changed` / `plugin.tool.invoked` | `PluginController`（设备本地）/ `PluginAgentToolBridge`（客户端内存审计 32 条） | 工具名/ok/issue（**无参数、无 ID**）；设备本地 store | 安装/启停/卸载；Android 私有聊天模型 `tool_calls` 且用户每次确认 | 本机；用户确认；无宿主审计 | 设备本地状态；无宿主事件/入库 | 可适配（宿主事件/审计须后补） | O13 边界；未接通：不进入宿主协调器；页面桥仅 host/document/ui/storage/config |

### 2.6 语音与播放事件

| 事件 ID | 唯一写入者 | 来源 ID·修订/序号 | 触发条件 | 受众·确认人 | 当前载体·补拉·失效 | C.3 状态 | R3 计划 · O 消费 · 未接通降级 |
|---|---|---|---|---|---|---|---|
| `voice.transcript.final`（聊天/通话） | 聊天：`POST /voice/transcription`→`VoiceGateway.transcribeAudio`（返回 text 即弃）；通话：`CallMediaService._runUtterance` WS `transcript final:true` 帧 | **无持久 ID/修订**；通话 `turnSeq`；聊天仅内存 | 用户点「转文字」（WAV 消息）；或通话每轮 ASR 完成 | 请求者本机/通话连接；无确认 | 仅 HTTP 响应/WS 帧；不落库、无补拉；通话摘要仅截断 topic | **须后补** | O8：需最终转写对象/发言 ID/受理一次（T1/M1）；未接通：普通语音入口无法关联消息/目标 |
| `voice.synthesis.completed` / `.failed` | `VoiceGateway.speak`（`H/voice/voice_gateway.dart:381-414`；`H/voice/voice_module.dart:471-534`） | 仅 HTTP 响应 `{mime,size,sha256,durationMs,dataBase64}`；无合成记录/无缓存/无 ID | 人点 AI 文本「朗读」或通话回应（按 AI 绑定/音色档案） | 请求者本机；用户点击即同意 | 无回执实体；失败降级 `textOnly`；无补拉 | 可适配（回执实体须后补） | O9：`reportPlayback` 区分合成/开始/中断/结束；**合成 200 ≠ 播放**；通话 `transcribe(ai:)`/`speak(ai:)` 按绑定，聊天转写不按绑定 |
| `voice.playback.started` / `.progress` / `.interrupted` / `.completed` | **基线无上传**；本机 `_VoiceAttempt`/`ShellVoicePlayback{messageId,phase}`（`C/app/runtime.dart:2734-2906`；`C/app/shell_view_model.dart:457-485`） | 计划：播放实例 ID、播放会话/设备、进度、位置、回执 ID；基线仅本地 `requestId`（自增 int） | 本机原生播放器 start/停止/自然结束/12s 超时 | 当前播放设备/owner；无确认 | 仅客户端内存；无补拉；`_discardVoice` 清空；**无播放实例/进度/完成回执** | **须后补（待核）** | O9/O10/O11/O12：一次朗读绑定获准播放会话；换设备先核断点并作废旧会话；未接通：协调器只能标「已发待确认」，不得宣称读完 |
| `voice.call.state.changed` | `CallService`（`H/voice/calls.dart`；表 `voice_calls`） | `call_id`、`state∈ringing/active/ended/missed`、30s 超时 | 发起/接听/结束/超时/打断 | 发起账号/peer；无确认 | `GET /voice/calls`、`/voice/calls/{id}`；WS `state` 帧；无事件；终态持久 | 可适配 | O8（若消费通话入口）；未接通：轮询；摘要消息 `type=call` 入 owner 直聊（不进 AI 回复） |
| `voice.call.interrupted` | `CallMediaService.interrupt`→`CallService.interrupt`（`H/voice/calls.dart:316-346`） | `call_id`；`playbackStopped` 仅宿主运行时标志；WS `interrupted` 帧 | 用户/系统打断（LLM 取消/清队列/停播标志） | 通话连接 | WS 帧；无持久回执；**不证明客户端真实停播** | 可适配 | O8/O9；未接通：只能记录「已请求打断」，真实停止以播放设备回执为准 |

### 2.7 世界/3D 事件

| 事件 ID | 唯一写入者 | 来源 ID·修订/序号 | 触发条件 | 受众·确认人 | 当前载体·补拉·失效 | C.3 状态 | R3 计划 · O 消费 · 未接通降级 |
|---|---|---|---|---|---|---|---|
| `world.presence.updated` | `PresenceService`（`H/world/sqlite_presence_service.dart`）经 journey/walk/sync；`WorldSyncService` 帧扇出 | 每空间内存 `seq`/`epoch`；`world_presence` 行；`updated_at`；**无对象版本** | 位置/动作/房间/朝向变化；250ms tick 或动作 | 订阅该空间且 `_canWatch` 的设备；居民经 `visiblePositions`；无确认 | `world.snapshot` 帧 + WS；无补拉；重启 epoch 变；**仅渲染/显示，不进协调器/模型** | 可适配 | W2/W3；O4 作噪声过滤；O10 用业务事件；未接通：显式快照只读 |
| `world.room.entered` / `world.room.left` | journey `_advance` / sync `_roomAction`→`PresenceService` | `world_presence.cell_id/location`；帧；无持久事件序号 | 跨 cell/进房/换房 | 同空间可见者 | 帧/快照收敛；**AI roomMove 无专门事件**（仅内存 journey） | 可适配（W4 补动作事件） | W2/W4；O10；未接通：快照；不能声称「已到达」 |
| `world.journey.started` / `.arrived` / `.denied` / `.timed_out` / `.returning` | `WorldJourneyService`（`H/world/journey.dart`）；拜访日志 `world_presence_events` | 内存 `journeyId`/`status`；拜访日志自增 `id`；无对外流 | 发起拜访/散步/`roomMove`；到达/被拒/超时/返程 | 本人 AI 快照；主人可读日志；无确认 | 无持久/事件；重启丢失；`world_presence_events` 仅内部读，无路由 | 可适配（W4 动作实例/回执） | W4/W5；O10/O5/O11；**无取消 API**；未接通：只能轮询快照，不能区分在途/到达 |
| `world.visit.started` / `.ended` / `.denied` | `PresenceService.requestVisit/endVisit/timeoutVisit`（`:494-609`）；`world_visits` + `world_presence_events` | `visitId`；无 revision；日志 `visit.*` | 好友/室内邀请/容量 4/拉黑/主人不在接待关；结束/超时 | 主人、访客；主人邀请/好友关系/容量 | 持久行 + 内部日志；**无实时通知/事件**；有效性缺失即拒 | 可适配 | W2/W5；O3/O4/O10；未接通：重查/日志；请出/超时未广播到 agent/brain |
| `world.door.changed` / `.denied` | `DoorRegistry.set`（`H/world/doors.dart`）+ 两入口：`/world/actions` 只发帧；`/world/spaces/{spaceId}/door` 另写 `door.changed` 日志 | 内存 `DoorState.revision`；帧 `world.event`/快照 `doors`；日志；无持久 | 开/关门成功/拒绝 | 订阅者；权限（自家/室内拜访） | 无重放；重启回 closed；帧 `eventId` 内存；双入口日志不一致 | 可适配（W3 持久化/对象版本） | W3；O10；未接通：快照 doors；不能证明持久状态 |
| `world.action.executed`（客户端动作） | `WorldSyncService.applyAction`（`H/world/sync.dart:288-348,416-467`） | `commandId` 去重（LRU 内存）；`world.event{kind:action,reason}`；无动作持久 | 客户端 wave/sit/stand/knock/enter/room；速率闸 | 订阅者；`_canWatch` 部分校验 | 即时帧；无持久/补拉；`sit` 仅改 motion 动画 | 可适配（W4/W5 动作实例） | W4/W5；O10；**不能把 `sit` 帧当落座/占用** |
| `world.seat.occupied` / `world.seat.released` | **不存在**（W5 计划：预约/占用/释放、对象版本） | 计划：座位 ID、对象版本、动作实例 ID、占用者（按受众裁剪） | 主人直接 3D 入座/离座/掉线释放/抢座 | 同一获准空间内可见者；**不向群/访客泄露占用者身份** | 无表/事件/补拉 | **须后补（待核）** | W5/W2；O10/O5/O12；未接通：不得显示「已坐下」；只能询问/站立/等待；**占用事件是否进 W2 可靠事件须与 W 核**（见 §4） |
| `world.object.version.changed` | **不存在**（W3/W5 计划：门/家具/座位对象版本） | 计划：对象 ID + 版本 | 对象状态变更（座位、灯等） | 获准空间内；无确认 | 无 | **须后补** | W3/W5；O5/O10；未接通：以快照为准，不宣称原子占用 |
| `world.action.started` / `.arrived` / `.interrupted` / `.completed` | **不存在**（W4 计划：动作实例 + 状态机 + 回执） | 计划：动作实例 ID、锚点、开始/中断/到达/落座、对象版本 | 寻路/门前等待/对齐/落座/拿放/中断 | 相关实例/受众；无确认 | 无；基线 journey 仅内存 | **须后补（待核）** | W4/W5；O5/O10/O12/O15；未接通：到达/落座/完成只能待核对，不能声称完成 |
| `world.invitation.created` / `world.reception.changed` | `SqlitePresenceService` 邀请路由 / `SqliteReceptionSettingsStore` | `world_invitations.token`；`world_reception_settings`；无过期/撤销字段 | 房主生成邀请/改接待开关 | 房主/访客；无确认 | 无客户端 UI/事件；邀请无过期/撤销/接受事件 | 可适配（W2/W5 补生命周期） | O10/O14；未接通：无入口 |
| `world.revoked`（请出/拉黑/订阅失效） | 无统一事件；`endVisit`/`timeoutVisit` 改 `world_visits`；帧投递按 `visiblePositions` 下一拍裁 | `visitId`/`status`；无 revision | 请出/到点/撤权 | 访客/被请出者 | 帧停止 + 行状态；`_canWatch`/`applyAction` 不查拉黑（未核实） | **须后补（待核）** | O4/O10/O13；未接通：撤权依赖请求时重查；旧设备动作可能仍被接受（G-17） |

### 2.8 独立 Agent / DSH 事件

| 事件 ID | 唯一写入者 | 来源 ID·修订/序号 | 触发条件 | 受众·确认人 | 当前载体·补拉·失效 | C.3 状态 | R3 计划 · O 消费 · 未接通降级 |
|---|---|---|---|---|---|---|---|
| `agent.policy.changed` | `SqliteAgentPolicyStore.save`（`H/agent/agent_policy_store.dart`） | `agent_policies` revision CAS；无宿主事件 | owner 改 Agent 开关/场景/能力/工具授权/预算 | owner 本人 | `GET agent-policies`；运行前复读；无推送 | 可适配 | G1/G4a；O13；未接通：以 revision 轮询/复读；**关闭/撤权重查** |
| `agent.run.queued` / `.completed` / `.failed` / `.cancelled` | `AgentBroker`（`H/agent/agent_broker.dart:340-428,1444-1554`）；每 run 进程内 `AgentCoreSupervisor` | `agent_runs.id`、`status`、`source_message_id`、`policy_revision`、`final_message_id`；`agent_run_events(run_id,seq)`；SSE | 接受本人私聊文本且策略/grant/来源通过；完成/失败/取消；重启运行中/待审批→failed | owner 本人；来源消息/grant；无逐次确认（除工具审批） | 运行历史 `GET /api/v1/agent-runs`、事件 SSE/`seq`；持久；失败终态；**无 DSH 续办/断点** | 可适配（DSH 侧计划） | G4a/G4b/G5/G7；O13/O14；未接通：只恢复 queued；运行中不续；**不得当 DSH 证据** |
| `agent.tool.requested` / `.result` / `agent.approval.requested` / `.resolved` | `AgentBroker`/`AgentCoreSupervisor`（审批 `H/agent/agent_core_supervisor.dart:329-361,436-446`；`agent_approvals`） | `runId`、`toolName`、`tier`、`arguments_summary`（加密）、`approvalId`、`decision`；`agent_run_events` 类型；审计 `agent.tool_*` | 模型调用工具；`grantFor=ask` 且非定时/非禁止；owner once/always/deny；2min TTL；策略撤销 | owner 本人；审批逐次；无正文/参数入审计 | 审批行 + 事件（`approval_requested` 独有写预览）；SSE `seq`；重启待审批→denied | 可适配 | G4a；O13；审批绑定主体/操作/参数摘要/策略 revision，**无对象版本/执行代次**（G-14） |
| `agent.writeback.completed` | `AgentBroker`（`H/agent/agent_broker.dart:1471-1554`）；定时经投递适配器 | 私聊消息 `source:'agent'`、`clientMsgId=agent_<runId>`、`final_message_id`；定时 `last_delivery_status` | run 成功且策略在完成前有效；写回 AI 账号到触发私聊；**不进 accepted 队列/观察者** | owner 私聊；无确认 | 消息 sync；无专门回执 ID/送达；客户端本地通知对 `source:'agent'` 中性屏蔽正文 | 可适配（G4b DSH 写回计划） | G4b；O13：证「写回不触发新生活动作」；未接通：只私聊；群/对外/独立任务分享无 |
| `agent.schedule.fired` / `agent.resumed` | `AgentScheduler` 30s 扫描；`AgentBroker.recover`（`H/agent/agent_scheduler.dart`、`agent_broker.dart:340-428`） | `agent_schedules`、`agent_runs(schedule_id)`、`last_*`；无事件 | 到期且 enabled（默认关、只读工具、`deliver_to_chat` 默认关）；重启 queued run | owner 本人；无逐次审批 | 运行历史；无系统后台唤醒/WorkManager | 可适配 | G5/G7/N1/N2；O13；未接通：queued 恢复，非 DSH 续办；关闭不唤醒未实现 |
| `agent.context.handoff`（显式「在 Agent 中继续」）/ `agent.binding.changed` | **不存在**（G3a/G3b/G4b 计划：`prepareSession`/`commitTurn`、`jingyu-persona`、历史种子、绑定 revision） | 计划：绑定/代次/截止/修订、工具调用/回执唯一键、产物版本 | 用户显式选择、历史/人格最小投影、写回去重 | 用户显式；撤权/换号/改卡失效 | 无；基线 `read_persona` 返回整卡 v2（含 life/proactive）给 Agent → 泄漏面 | **须后补** | O13：字段白名单、来源过滤、不二次触发；未接通：禁止将 DSH 接入描述为已实现 |
| `agent.app_tool.call`（审计，不是可订阅事件） | `AgentReadTools`/`AgentAppTools`/`AgentWriteTools._guard`（`H/composition/agent_read_tools.dart:646-667` 等） | `audit_log` 行：tool/capability/outcome/itemCount/argsSummary；无正文/完整参数；无 O 可读路由（未核实） | 独立 Agent 每次应用工具调用 | owner（审计）；按策略 | 审计查询（路由未核实）；不可撤回；非回执 | **须后补**（O 回执不消费审计代替回执） | O13；不能当动作回执/送达证据；工具输出仍发给模型提供方 |

### 2.9 通知与推送事件（N1/N2 计划）

| 事件 ID | 唯一写入者 | 来源 ID·修订/序号 | 触发条件 | 受众·确认人 | 当前载体·补拉·失效 | C.3 状态 | R3 计划 · O 消费 · 未接通降级 |
|---|---|---|---|---|---|---|---|
| `notification.intent.created` / `.accepted` / `.received` / `.displayed` / `.read` | **不存在**（N1/N2 计划）；基线仅：好友邀请列表（`GET /notifications` 只读）、Android 进程存活期本地消息通知、`message_acks`/`message.read` | 计划：账号+设备+类型+业务 ID+最大修订；渠道；四时间点（受理/收到/展示/阅读） | 主动/定时/消息到达/任务完成；离线补偿；点击已读 | 账号设备范围；无逐次确认 | **无通知表/服务/推送/WorkManager**；本地通知仅同步消息时进程内发；无补拉/去重键 | **须后补（待核）** | N1/N2；O11/O15；未接通：保持「已发待确认」；已读 ≠ 送达；**不得仅凭推送受理标送达** |

### 2.10 O 线协调器/视图内部事件（候选；非领域事件，供状态图引用）

> 这些是 O 线协调器或视图侧的候选事件，不是基线已有的领域事件；列此表是为了让 [状态图 §1.5](organism-o1-state-models.md) 的引用可追到定义。

| 事件 ID | 生产者 | 含义 | 受众·补拉 | 未接通降级 |
|---|---|---|---|---|
| `intent.accepted` | 协调器（O8） | 主人文字/最终转写/受权时间窗被接受并命中或新建目标；含受影响步骤与版本；最终转写按本次发言 ID 受理一次 | 实例；来源为消息 ID、最终转写 ID 或受权窗口 ID；不公开 | M1 输入侧未统一时只接 owner 私聊文本；语音/群/定时/Agent 写回标待核；同一输入只允许一次路由/答复 |
| `approval.requested` / `approval.granted` / `approval.rejected` | 协调器/审批域 | 待确认动作的主人审批产生/通过/拒绝；绑定主体、动作、参数摘要、对象版本、授权代次 | 实例/审批人；过期、改参、撤权、换号、旧代即失效 | 审批未确认保持 `awaiting_approval`，不派发；旧审批不复用；改目标/参数即新审批 |
| `auth.revoked`（聚合撤权） | `grant.changed`（owner-AI 同意）、`permission.changed`（群/拉黑/访客）、`capability.changed`（开关）、身份/成员变更的聚合 | 权限收窄/移除：停用、退群、请出、换号、删除、拉黑、授权关闭 | 受影响实例与受众；执行前重查；不单独补拉（各域源事件） | 各域执行前重查与下一拍帧；旧审批/旧代请求拒绝；迟到只校正事实，不复活旧意图；世界/群边界为弱项（G-17） |
| `client.connectivity.changed` | 客户端/视图（本机连接/前台/会话代次） | 设备离线/重连/会话失效，使视图 `asOf` 过期；不是业务事件 | 当前设备/账号；不走事件收件表 | 离线标时；已派发步骤进入待回执/待核对；重连先核授权版本、按持久水位取差量，不自动重放 |

**改期与来源修订（O11 候选）**：`commitment.updated`（改期/来源修订）在基线不存在（约定只有 `transition`，无改期路由；`companion_commitments` 无 `revision`），列为**须后补**；O11 若采用「改期=新修订/新目标、旧槽失效」的语义，必须同时给出旧来源版本与有效窗口的复核规则；基线仅能取消后重建。

---

## 3. C.3 契约差异矩阵（12 行）

> 「判定」按 C.3 口径；一行可同时含已满足子项与须后补子项。R3 未合并，**凡依赖 R3 的一律可适配/待核**。

| C.3 行 | O 消费 | 基线已有（可直接消费） | R3 计划（单元，未实现） | O1 判定 | 仍缺/须后补/待核 | 未接通降级 |
|---|---|---|---|---|---|---|
| B0、B1（Q 基线；H 迁移/长任务） | O1 目录与缺口；O2 契约样本；O6 迁移/回填；O7 长任务 | 迁移入口 `H/composition/migration_plan.dart:71`、`H/storage/migrations.dart:19-39`；`agent_runs/agent_run_events/agent_approvals`（`H/agent/agent_migrations.dart:31-74`）；`accepted_message_jobs`；`audit_log`；`owner_files` 幂等键 | B0 报告；B1 追加迁移+回填游标+读写版本+长任务记录（业务 ID/归属/执行端/输入摘要/授权版本/进度/状态/回执）、七组先行接口 | **可适配** | B0 PR #419 未合并；B1 长任务是否通用承载生活步骤/回执/撤权版本**待 H 确认**；O 自身 6 类记录**须后补**（O6/O7） | 无长任务记录：隔离试验记录，不写正式库；DB 样本/恢复点只在同机工单目录 |
| M1、M2（消息正文/序号/修订/待分发） | O4 回放；O7 消费；O8 唯一答复；O11 投递；O14 恢复 | 消息 ID/seq/revision/firstVisibleSeq/删除水位；`appendInTransaction` 幂等；sync `afterSeq/afterRevision/readState`；客户端双游标；定时/群 S1/Agent 写回/生图各自绕开或直写 | M1 事务内 `enqueueInTransaction` + `origin` 七类来源 + 按目的地回执（键＝消息 ID+操作类型+修订+目的地）；M2 双游标原子入快照、撤回早于原文、旧缺号 | **可适配**（消息身份/修订/下界**已满足**；`origin`/按目的地回执/同键异摘要冲突**须等 M1**） | 基线消息**无 `origin`**；同键异内容返回 duplicate（除生图投递）；收件确认无数据源 | 轮询 sync，标只读；缺来源按发送账号/路径区分并标未知；缺收件证据保持「已发待确认」 |
| M3、M4、N1、N2（定时/群/通知/推送） | O8 区分来源；O11 投递/展示/已读；O15 通知验收 | `scheduled_messages` + `status/cursor` 续页；Agent 首页游标；搜索 `hasMore/nextCursor`；`message_account_reads`；本地进程内通知；好友邀请只读通知 | M3 客户端待发续页/取消；M4 搜索/群 AI 回归；N1 通知意图/去重键/最大修订/点击已读；N2 通道适配+四时间点+WorkManager | **可适配**（M3/M4 宿主已满足，客户端续页待 M3；**N1/N2 须后补**） | 无统一通知意图/表/推送/四时间点；`message_acks` 是已读；`delivered` 仅入库 | 只记录「已发待确认」；无系统推送退回应用内未读；不把已读当送达 |
| A1–A4（可见引用/版本/配额/回收） | O3 来源裁决；O9 收藏/媒体；O14 映射回收；O15 越权矩阵 | `attachments` 表/分片上传/发送归属校验/消息级 404；`FavoritesService` 来源实时复验（文本收藏）；M12 估算/清理（仅 `media_assets`，未接 attachments） | A1 `resolveVisibleRef` + `refId` 九字段 + 统一裁决/回填影子比对；A2 按 refId 流式下载/128MiB/续传；A3 附件列表/撤销；A4 配额预占/结算/90 天/回收 | **可适配**（**文本收藏来源可见性已满足**；refId/统一裁决须 A1；媒体须 A2；配额回收**须后补/待核**） | 无 refId/refs 表/统一裁决/下载流/配额预占结算；90 天清理未接 `attachments`；附件删除不查引用；收藏无来源修订/失效事件 | O9 只通文本收藏；媒体/Agent 产物标待核；来源不可见即终止读取，不缓存旧正文 |
| T1（统一请求时钟与来源规则） | O3/O8 共用时刻与截止；O7 授权版本；O9「昨天」；O11 有效窗口 | 注入 `Clock`、`dayKey`；`ContextAssembler`（固定指令/人格/历史/摘要/记忆，无请求级快照）；`offset_minutes` | T1 `snapshotForRequest`：UTC/IANA/当地日/最近消息时刻/上次送达时刻/历史截止/授权版本；五路对照 | **可适配**（基线只有原料） | 无请求级快照/IANA/截止序号/授权版本合一；计划/跟进/规则硬编码 UTC+8 | 只读 `Clock`+已存 offset；缺时区标未知；不猜地点；O1 纸面样本固定 `Asia/Shanghai`/UTC 时刻 |
| T2、T3、T4（槽位/静默/费用） | O5 面试回放；O11 槽位/静默/补发/投递；O7–O9 费用；O15 用量 | 主动：两套独立发送器（`owner_model_proactive`/`owner_rule_greetings`）+ 水位+audit；费用：`usage_budget/usage_ledger`（NULL 三元组 + `source_usage_unknown` pending 阻塞，未知≠0）；B3 预算 gate | T2 槽位/尝试/回执/限额四表、租约代次、`claimDue/commitDelivery`、先登记再认领、清理未回停发/降频；T3 IANA/DST、静默 23–08、15 分钟补发窗、跳过原因；T4 账本/预留↔结算↔待核实 | **可适配**（T2/T3/T4 计划；基线「未知不填零/pending 阻塞」**已满足可复用**） | 无槽位/尝试/回执/限额四表/租约；两主动器各自计数可同日双发；`owner_noreply` 未接入；无跳过原因；无补发窗；T4 未知账单对账未验证 | O11 不另起发送器；T2 未到位只跑隔离回放，真实发送 0；费用不明走 T4 对账，不写 0 |
| W0–W3（世界资源/位置/门/可靠事件） | O3 有权快照；O4 世界事件；O10 位置/门；O15 双机证据 | 位置/拜访/邀请/布局/接待落库；`world_presence_events` 日志；每空间帧 `seq`/`epoch`；`visiblePositions`；`_enterHome` 返回 layout/positions/doors；门内存、行程内存 | W0 差异复现；W1 manifest/坐标/门轴/旧布局版本化；W2 `enterHome/subscribeHome`+快照+2–5Hz+可靠事件（命令 ID/对象版本/动作实例/锚点/中断）+撤权停帧；W3 宿主权威校正/门持久化+对象版本 | **可适配** | 无可靠事件序号/补拉/对象版本/动作实例/座位；`_enterHome` 无 epoch/snapshot-seq；门/行程内存；`reachableRooms`=全部房间；`occupants` 原始未过滤 | 只读有权快照；按显式刷新，标只读；断网冻结标时；访客退出清理需补 |
| W4–W7（寻路/预约/动作/占用/性能/资产） | O5 局部改计划；O10 目标/取消/回执；O14 W7 可见性；O15 W6 预算 | 日程/细节/寻路原料；`AiWorldDecision` 解码器（无调用点）；`WaypointGraph+A*`；`journey` 内存；VRM 资产库/备份排除；`sit` 动画 | W4 活动映射表+预约→寻路→门前等待→对齐→动作→释放状态机+有限重算；W5 灯/座/拿放/合法落点/占用释放/拜访持久化；W6 性能/画质；W7 VRM 生命周期 | **可适配**（**座位占用无人事件送达待核**） | 无对象版本/锚点/占用/动作实例/释放回执/取消 API；`AiWorldDecision` 未接线；普通私聊无世界上下文 | O10 只发目标/取消；占用不明则询问/站立/等待，不宣称已坐；无事件只读快照 |
| G0–G2、G3a、G3b、G3c（DSH 运行时/官方界面/预设/历史/模型） | O13 显式投影/绑定/独立续办；O14；O15 | **全部不存在**（自研 `flutter_agent_harness` 控制面 ≠ DSH；无 Go 嵌入/官方 UI/`jingyu-persona`/`prepareSession`） | G0 私有构建/矩阵；G1 `setEnabled`/运行代次/停服退出跟踪；G2 官方 UI/`openSession`/一键返回；G3a 本机资料/jingyu-persona/时间记忆来源；G3b Host 历史 seed/映射/换代/attach；G3c 本机模型/工具调用 | **可适配**（基线无可消费字段；**0 项已满足**） | DSH Go/官方 UI/人格注入/历史种子/五格式文档全无；G0→G7 最长链；O13 最易延期 | 无 DSH 时生活独立装配照常；独立会话停自身工作区；DSH 关闭不唤醒；**不把宿主 Agent 工具当 DSH 证据** |
| G4a、G4b、G5、G6、G7、D0–D2（Agent 工具/审批/写回/恢复/文档） | O13 工具契约/审批/写回/续办；O14 隔离/换机；O15 | 17 应用工具+内置+MCP；`agent_runs/agent_run_events/agent_approvals`；审批 `once/always/deny` 2min；私聊写回 `source:'agent'`/`final_message_id`；`owner_files` 256KiB；定时 30s；用量账本 | D0–D2 五格式引擎/`create_document`；G4a 共享工具定义 17+1/ToolAdapter/调用记录含代次与授权版本/结果未知先对账；G4b `commitTurn` 唯一键写回幂等/独立会话默认不写回；G5 本机调度/关闭不唤醒/续办确认；G6 能力矩阵；G7 隔离/换机/执行端交接 | **可适配**（基线 17 工具/审批/运行账作对照母本；`create_document`/五格式/DSH 绑定**须后补**） | 无 `create_document`/文档引擎；无 DSH 绑定写回/换代；重启运行中/待审批 fail-closed；无字段白名单声明；审批无对象版本；`read_persona` 交整卡 v2 | O13 只验证显式投影；无 DSH 时文档任务标待验；生活侧不受影响；缺失样本复用 C.3 待核清单 |
| E1、E2（导出/导入/删除水位/恢复/离开） | O6 O 表处置；O14 导入/删除/备份/接续；O15 恢复回退 | 导出四域 `chatHistory/persona/memories/attachments`；`SqliteImportSink`（persona 仅单 AI 当前卡、version=1、丢历史、旧平面 `ImportUnsupported('persona')`）；备份/KEK；删除水位；`departure_store`（离开回执/renamed） | E1 四域+非密钥配置/模型/索引/引用映射、清单版本/摘要、多 AI 逐个映射、批次幂等；E2 每日快照/age 加密落二盘/30 天轮转/离开先失效授权撤任务/删除回执与恢复演练 | **可适配**（基线骨架可用；**O 自身表明细与处置规则须后补**） | 生活/约定/记忆多数表不在导出域；persona 历史丢失/多 AI 不恢复；O 表处置规则待 O6/O14；删除/保留策略不统一；`goals/notes/commitments` 导出未核实 | 恢复完成前只读核对；未映射内容隔离；旧审批失效；临时可见对象重算；E1/E2 前不做真实恢复承诺 |
| U1、V1、V2、X1（UI/验收/制品/优化） | O12 卡面/原因/权限/可访问性；O15 独立候选版本验收；X1 仅实测触发 | 仅 B.3 的 11 个回归测试入口存在（已逐项核实）；`evidence/r3/`、V1 场景矩阵、V2 制品在基线不存在；B0 在 PR 分支；无真机 | U1 同数据同设备 Before/After/官方 UI 四图/200% 读屏；V1 七组端到端；V2 制品/追溯/回退；X1 指标触发 | **可适配**（O12/O15 先纸面/隔离，缺设备标待验） | 无真机双机、无 DSH/文档证据；B0 为 AVD、Nightly 红；O 线不得占用 R3 质量窗口 | 同机同场景对照；缺外部服务保留待验；不把 mockup 当旧实现 |

### 3.1 七组先行接口 + 三组待核接口（B1 先核对）

| 接口组 | O1 需索取（成功/撤权冲突/重复输入样本） | 基线缺口 | O 消费者 |
|---|---|---|---|
| M1 | `enqueueInTransaction` 签名、`origin` 枚举、按目的地回执键、重复输入回执、撤权/撤回后分发行为 | 无 `enqueueInTransaction`/`origin`；`accepted_message_jobs` 每消息一条、无按目的地状态；同键异内容不冲突（除生图投递） | O4/O7/O8/O11 |
| A1/A2 | `resolveVisibleRef` 输入输出、`refId` 九字段、撤权/过期/退群表现、`openContent` 版本与范围 | 无 refId/统一裁决；只有 owner/canRead/历史/撤回/kind；消息附件两条内容路由 | O3/O9/O14/O15 |
| T1/T2 | `snapshotForRequest` 字段表与五路样本；`claimDue/commitDelivery` 租约代次/回执形状/每槽一条判据 | 无请求级快照与槽位四表；只有 `Clock`、offset、观察水位 | O5/O7/O8/O11 |
| W2/W3 | `enterHome/subscribeHome` 快照/epoch/可靠事件序号/对象版本/动作实例；门持久化与重复命令回执 | `_enterHome` 只回 layout/positions/doors；无 epoch/事件序号/对象版本；门内存 | O3/O4/O10 |
| D2/G4a | `create_document` 输入/审批绑定/产物版本/回执；17+1 注册与「同调用只认领一次」证据 | 无 `create_document`/文档引擎；有 17 工具/审批表/运行账/256KiB `save_file` | O13/O15 |
| G1/G2 | `setEnabled/openOfficialUi/leaveOfficialUi` 状态流、运行代次、四态证据 | 无 DSH Go 与官方界面 | O13 |
| G3b/G4b | `prepareSession` 代次/截止/修订/映射、`commitTurn` 回执唯一键与去重/重试 | 无历史 seed/attach/绑定写回；只有自研 Agent 私聊写回 | O13 |
| **待核** 座位变化 | W5 占用/释放/对象版本/动作实例，及是否进入 W2 可靠事件；无人发言时如何唤醒 | 无座位表/占用事件；`world_presence_events` 无座位；同步以快照纠错 | O5/O10/O12 |
| **待核** 播放完成 | C 端能否持续上报开始/进度/中断/实际结束+可信断点；`reportPlayback` 是否需要 R3 预留协议位 | 无播放实例/进度/回执；`reportPlayback` grep=0 | O9/O10/O11 |
| **待核** 收件确认 | N1/N2 的设备收到/系统展示是否落宿主可查记录；O11 能否仅凭 M1/N2 判送达 | 只有 `message_acks`/账号已读；无投递证据 | O11 |

---

## 4. 实施前由团队直接核实的事项（D.2 行 332）

| 待核项 | 基线 6268097e 已显示 | 仍需与 R3 负责人核实 | 若缺的处理 |
|---|---|---|---|
| B1 长任务能否承载操作回执与撤权版本 | 长任务仅 Agent 域：`agent_runs`（含 `policy_revision`）、`agent_approvals`、`accepted_message_jobs`（`attempts/lease_until`）；无通用回执/`operationId`/`stepRevision`/`authEpoch`/`receiptId` | B1 长任务是否对非 Agent 域通用；字段与重复/迟到回执语义 | O6/O7 自建 `ai_life_goals/steps/receipts` 并申请迁移号段（计划 A.5；须后补） |
| M1/M2 收件端可核对证据 | `message_acks`=设备**已读**游标；`message_account_reads`=账号合并已读；同步返回 `accountReadSeq`；无「已投递到设备」行为 | N1/N2 设备收到/系统展示是否落宿主可查记录；O11 能否仅凭 M1/N2 判送达 | 保持「已发待确认」，不自动重发；在 O11 样本中显式标未知 |
| W2/W5 无人发言时的占用变更 | 无座位/占用表/事件；`world_presence_events` 只记动作/门/拜访；同步以每空间快照纠错 | 座位占用是否进入 W2 可靠事件（序号/对象版本/动作实例）；W5 抢座/掉线释放是否发事件；无消息时如何唤醒协调器 | O 线补领域端口或要求 R3 提前改事务——走原修订流程；未接通只读/询问/站立 |
| 播放器实际结束与可信断点 | 宿主只合成音频（`V/speak`）；客户端本机播放结束即 `_discardVoice`；`ShellVoicePlayback{messageId,phase}` 仅本地；无播放实例/进度/结束回执 | C 端能否持续上报开始/中断/实际结束+可信断点；O9 `reportPlayback` 是否需 R3 预留协议位 | O9 先建播放实例/回执实体；未接通不宣称读完，只标待核对 |

> 以上四项已写入 [总览缺口登记表](organism-o1-overview.md#4-缺口登记表) 与 §3.1；任何要求 R3 提前新增字段/改事务/改排期的，交智能助手+老板按原修订流程。

---

## 5. 消息来源 / 入口清单（M1 `origin` 与 O8 唯一答复的输入）

> 基线同一「已接受/入库消息」有多个入口，行为不一致；以下为 O1 盘点结果，M1 需给出 `origin` 与「是否触发 AI 回复/观察者」的明确矩阵。

| 入口 / 来源 | 写入路径 | 进 accepted 队列/观察者？ | 能否触发 AI 回复 | 幂等/完成证据 | 证据 |
|---|---|---|---|---|---|
| 人类 HTTP 发送 | `MessagesModule._send`→`appendIncoming` | 是（HTTP 普通消息） | owner 直聊文本：是；群：仅 @ 的 S1 | `messageId/seq`；`accepted_message_jobs` done | `H/messages/messages_module.dart:1114-1340` |
| AI 生图追加 | `appendGeneratedImage` | 是 | 否（`_load` 拒非 owner 文本） | 消息行+`duplicate` | `H/messages/messages_module.dart:1351-1416` |
| 定时消息投递 | `ScheduledMessageService.deliverDue`→发布 | **否**（明示不进 accepted/AI 回复） | 否 | 定时行+消息行 | `H/messages/messages_module.dart:154-171` |
| 群 S1 短回 | `GroupRulesModule`→`OwnerS1Dispatch`→`appendInTransaction` | **否** | 本身即一次回复（不再自触发） | `group_ai_admissions` 计数+消息行 | `H/composition/brain_modules.dart:224-277` |
| owner-AI 回复 | `OwnerAiDirectReplyObserver`→`appendInTransaction` | 否（观察者=消费者） | 本身即回复；不再触发 | `owner_reply_attempts` 终态+消息行 | `H/brain/owner_ai_direct_reply_observer.dart:898-911` |
| 独立 Agent 代发（`send_message`） | `AgentWriteTools`→append | **否** | 否（不触发观察者） | 消息行；无回执 ID | `H/composition/agent_write_tools.dart:103-117` |
| 独立 Agent 结果写回 | `AgentBroker`→append | **否** | 否（代码未见触发） | `final_message_id`+`run_completed` | `H/agent/agent_broker.dart:1471-1554` |
| 规则问候（`rg_…`） | `OwnerRuleGreeting._deliver` | 否 | 否 | 消息行+水位+audit | `H/ai/life/owner_rule_greeting.dart:306-402` |
| 模型主动（`mp_…`） | `OwnerModelProactive._deliver` | 否 | 否 | 消息行+水位+audit | `H/ai/life/owner_model_proactive.dart:1011-1087` |
| 通话摘要卡 | `CallMediaService._end`→append | 否 | 否（card 类型） | `voice_calls`+card 消息+summary 帧 | `H/voice/call_media.dart:441-505` |
| 时间胶囊投递（相邻域） | `TimeCapsuleService`→AI 身份 append（`capsule:<id>` 幂等） | 否（现状核对未逐行；不触发回复） | 否 | 消息行 | 见能力对照表 §5（相邻域；O6/O14 清单覆盖） |

**对 O8/M1 的要求**：统一入口给每条输入一个来源与一次路由决定；同一输入只产生一次答复；群/私聊/语音最终转写/定时/Agent 写回/规则问候/模型主动的来源可区分；写回/预览/推送不成为主人指令。

---

## 6. O 消费者 → 唯一写入者 → 降级（C.4 完成条件）

| O 消费者 | 主要输入事件/事实 | 唯一写入者 | 基线是否可靠可拉 | 未接通降级 |
|---|---|---|---|---|
| O2 能力四态/注册表 | 设置/权限/设备/资源；`capability.changed` 源字段 | 各设置域 owner 写；无统一注册表 | 各域可读，无统一裁决（须后补） | 只读定义样本；本地目标→暂不可用；未授权不可执行 |
| O3 实例/场景/投影 | `identity.*`、`persona.changed`、`life.activity.changed`、世界快照/座位、`grant.changed` | 账号/`SqlitePersonaService`/`LifeEngine`/`PresenceService`/同意服务 | 部分可读；无视图版本/受众裁剪 | 显式刷新快照，标只读；缺版本标未知 |
| O4 事件归一/回放 | `message.*`、`life.*`、`proactive.*`、`world.*`、`membership/permission` | 消息服务/生活域/世界/社交 | 消息/生活部分可拉；世界无可靠事件；无统一事件日志 | 可读域按快照重建；无事件域不声称自主反应 |
| O5 规则/状态机 | 上述事件 + `life.proactive.decided`、`world.action.*`、`world.seat.*` | 协调器（O 线）；领域回执 | 纸面/模拟；真实回执缺 | 固定时钟+模拟模型；真实写入 0；无回执保持待核对 |
| O6 装配/存储/迁移 | B1 迁移、E1/E2、人格/身份/开关 | H 生命周期/迁移；O6 自身表 | 基线骨架已有；O 表未建 | 隔离试验；迁移前恢复点；不写正式库 |
| O7 认领/审批/回执/对账 | M1/M2、T1/T2/T4、世界/播放/消息回执 | 消息/主动/世界/语音域 | 仅部分；三组待核 | 停在待核对；不盲重试/不重复效果 |
| O8 输入路由/上下文 | `message.accepted`、`voice.transcript.final`、`intent.accepted` | 消息服务/语音；O8 路由 | 消息可拉；最终转写无对象；来源不全 | 只接文本私聊；语音/群/定时标待核；无 `origin` 按路径推断并标未知 |
| O9 收藏/朗读/播放 | `favorite.*`、`attachment.*`、`voice.synthesis.*`、`voice.playback.*` | Favorites/Attachment/Voice/客户端播放 | 文本收藏可读；无 AI 读/播放回执 | 只通文本收藏；无播放回执不判读完；来源失效即终止 |
| O10 世界动作/局部重排 | `world.action.*`、`world.seat.*`、`world.object.version.changed`、`world.revoked` | World W4/W5（计划） | 未实现 | 只发目标/取消；无事件只读；占用不明询问/站立/等待 |
| O11 关心/投递 | `life.proactive.due/decided/sent/skipped`、`commitment.*`、`message.delivered`、`notification.*` | 主动器（T2 后）/消息/N1/N2 | 无槽位/送达/不打扰记录 | 已发待确认；不打扰留继续条件；不自动重发 |
| O12 卡面/原因/多端 | 所有视图 (`viewRev/asOf`) + 原因/等待/四态 | 协调器投影 + 各域 | 无统一视图版本/原因 | 显示未知/待核对与最后确认时刻；卡面与模型同源样本 |
| O13 Agent 边界 | `agent.*`、G3a/G3b/G4a/G4b | Agent/DSH 运行时 | 自研 Agent；无 DSH | 只验证显式投影/运行时缺席；不把自研 Agent 当 DSH |
| O14 恢复/导入/删除 | E1/E2、删除水位、O 表 | H 生命周期/迁移 | 四域骨架；persona 单 AI/无历史 | 恢复前只读核对；未映射内容隔离；旧审批失效 |
| O15 验收/制品 | 所有证据/回执/版本 | Q | 无 R3 证据；B0 在 PR 分支 | 缺设备/外部服务标待验；不冒认真机/真实 DSH |

---

## 7. 事件消费与验收检查清单（供 O4/O5/O15）

1. 同一事件重复推送（同来源/同事件 ID）→ 只推进一次；迟到旧回执只校正事实（用 `message.recalled`、`voice.playback.completed`、`world.action.arrived`、旧槽慢结果验证）。
2. 撤权/叫停优先于新指令：撤权 / 关朗读 / 改地点三种输入分别验证；旧审批/旧代次的结果被拒绝。
3. 位置帧只渲染，不触发模型调用；构造"只放位置帧"压力样本，新增模型调用数应为 0（B.3/压力样本；训练数据见 R3 T2/W6/NFR）。
4. 无事件来源时只读降级：显式刷新显示 `asOf` 与未知；不出现「自主选择/不打扰」声明。
5. 受众隔离：群/访客视图不出现私聊约定、收藏、位置、关闭原因、占用者身份；跨实例/跨账号泄漏为阻断项。
6. 来源失效：收藏来源撤回、附件删除、历史下界抬高、AI 绑定撤权后，相关读取/播放/目标及时失效；迟到回执不复活。
7. 所有「送达」断言有收件证据；没有则写「已发待确认」；推送受理/TTS 合成/界面动画均不得当完成。
8. 证据字段：提交 SHA、schema/迁移版本、设备/构建、固定时钟、输入源 ID、状态前后值、回执、失败后持久状态、限制。

> 未核实/待验项：世界快照/世界事件的受众裁剪细节、`_canWatch` 对拉黑的执行、T4 计费接线、插件 E 端扩展、`goals` 归档后恢复、`MemoryStore.transition` 生产调用、E1 对 O 新表/部分域导出细节——均在 O2/O3/O6/O14 前与负责人复核；本文不把未核实项写成事实。
