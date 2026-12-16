# 有机体 O1 · 能力对照表（动作目录、身份映射、四态与缺口）

> **交付物 1/4｜O1 零代码准备**。依据方案稿（《鲸言鲸语｜人格卡与 App 有机连接技术路线及 R3 排期建议》2026-12-16）A.2、A.4、B.1 O1 行、C.3、C.4 编写；代码基线 `main@6268097e6a551c011a4cb4b37730032e11eb8380`。
> **口径**：R3 的 44 个单元在基线上**尚未实现**（仅 B0 基线报告 PR #419，未合并，以 PR 分支为准）；本表把「基线已有」「R3 计划」「O 线新增」分开写。动作 ID 均为 O1 候选目录（基线没有动作注册表），供 O2 建注册表与四态裁决、O6 后落库。
> **配套**：[总览与身份映射](organism-o1-overview.md) · [三层状态图与样本](organism-o1-state-models.md) · [事件目录与契约差异](organism-o1-event-catalog.md) · [复现材料](organism-o1-repro-cases.md)
> **路径缩写**：`H/` = `apps/host/lib/src/`；`C/` = `apps/client_flutter/lib/`；`P/` = `packages/`；`ORIG/` = `apps/host/lib/`。

---

## 0. 分类与判定口径

### 0.1 四类角色

| 角色 | 定义 | 本表案例 |
|---|---|---|
| **本人行动** | AI 以自身身份/自身身体与状态产生的动作或表达；效果落在她的消息、生活、朗读、世界位置、人格自迭代上 | `chat.reply`、`life.proactive`、`voice.read`、`world.move`、`persona.selfIterate` |
| **代主人操作** | 经主人授权/审批，以主人账号与数据范围执行的写入或对外动作 | 独立 Agent 的 `send_message`、`publish_moment`、`write_memory`、`save_file`、计划中的 `create_document`；Android 私有聊天的插件工具调用 |
| **仅可解释** | 只读取权限内信息并回答/说明，不产生外部副作用（回复文本本身除外） | `memory.recall`、`favorite.read`、`attach.read`、`world.explain`、Agent 只读工具 |
| **独立 Agent** | DSH/Agent 自身的运行时、会话、任务、工具循环、审批与恢复；不归鲸言生活调度，不共享生活状态 | `agent.task`、`agent.continue`、`agent.writeback`、`agent.approve` |

**主人/宿主控制面**（不计入四类 AI 动作，另在各域「控制面」列出）：装卡/复制/导入、开关与授权、确认/拒绝约定、编辑/撤回消息、录制语音、点赞评论、安装插件、启停 DSH 等。

### 0.2 现状标签

- **已实现**：基线 6268097e 有代码路径与持久/可核对证据（可能仍是人类触发或缺少 O 线所需的动作壳）。
- **部分实现**：存在入口/表，但缺 O 线所需的动作 ID、版本、回执、取消或受众裁剪之一。
- **未实现（计划）**：基线无，R3 或 O 线计划新增；不写成已可用。
- **不适用**：不属于 AI 动作（主人/宿主操作）。

### 0.3 A.4 六项缩写

`认知` = 功能认知（稳定动作 ID、用途、角色、受众、版本）；`时机` = 使用时机（触发情境、打断优先级、是否可自主发起）；`状态` = 状态感知（事件、对象 ID、状态版本、前置条件与失效）；`执行` = 实际执行（参数规范、业务端口、授权、审批、操作 ID）；`回执` = 结果反馈（成功证据、错误、取消、超时与核对）；`联动` = 跨模块联动（视图/下一步变化、回流过滤）。

> **总体判读**：基线**没有**任何 AI 面向的动作目录/四态/统一授权记录；可执行能力多以"人类操作/HTTP 路由/自动触发器"存在。`chat.reply` 的 owner 直聊唯一认领（`owner_reply_attempts`）是少数已成立的幂等点；收藏、附件、语音播放、生图、朋友圈、插件、世界动作都缺"步骤/操作 ID/执行代次/回执"层。关键缺口编号（G-xx）见 [总览的缺口登记表](organism-o1-overview.md#4-缺口登记表)。

---

## 1. 总览矩阵

| 域 | 动作 ID | 名称 | 角色 | 基线现状 | R3 / O 落点 | 主要缺口 |
|---|---|---|---|---|---|---|
| 人格与实例 | `persona.selfIterate` | 按人格规则自迭代（基线仅 P2） | 本人行动 | 已实现（P2，≥30min 心跳同步；P0/P1 提议/自迭代缺失） | O3/O12 投影；P0/P1 治理待补 | G-02、G-03、G-18 |
| 人格与实例 | `persona.initialize/copy/import` | 装新卡/复制/导入/恢复 | 控制面（主人/宿主操作；不计入四类 AI 动作） | 部分实现（三步非原子、不幂等；复制无 host 路径；E1 仅单 AI 当前卡/丢历史） | O3/O6/O14 | G-02、G-03、G-23 |
| 人格与实例 | `persona.explain` | 说明自身设定/边界/初次认识 | 仅可解释 | 部分实现 | O3/O12 | G-01、G-18 |
| 生活 | `life.activity` | 自主日常活动/心情/精力 | 本人行动 | 已实现（60s 规则心跳） | O4/O6/O11 | G-04、G-18 |
| 生活 | `life.plan` | 每日生活计划 | 本人行动 | 已实现（模型+规则回退） | O11/T1/T2 | G-04、G-18 |
| 生活 | `life.detail` | 活动细节（按需） | 本人行动 | 已实现（一次生成不重写） | O12 | G-18 |
| 生活 | `life.proactive` | 主动联系/关心 | 本人行动 | 部分实现（两套独立主动器直接写消息；无槽位/送达/不打扰记录） | O11（T2/T3/T4/M1/N1/N2） | G-04、G-05、G-18、G-21、G-25 |
| 生活 | `life.followup` | 跟进/牵挂（候选来源） | 本人行动 | 部分实现（表与读取存在；**无生产调用者**，无状态/取消；`asked_at` 为发送后标记） | O8/O11（来源→目标关联待补） | G-21 |
| 生活 | `life.explain` | 解释当前活动/为何主动或不打扰 | 仅可解释 | 部分实现 | O11/O12 | G-01、G-18 |
| 记忆 | `memory.recall` | 召回/阅读获准记忆 | 仅可解释 | 已实现（默认关；recall 授权 + live grant；日志仅元数据） | O3/O11 | G-18、G-21 |
| 记忆 | `memory.remember` | 从对话形成/写入候选记忆 | 本人行动 | 已实现（自动记忆默认关 + 规则；T0/T1 候选；无事件/修订） | O8/O11 | G-21 |
| 记忆 | `memory.explain` | 说明为何记得/来源 | 仅可解释 | 部分实现 | O12 | G-18、G-21 |
| 约定 | `commit.propose` | 从对话提取约定候选 | 本人行动 | 部分实现（候选/证据/过期/去重已有；**自动对话提取无生产者**） | O8/O11（自动提取待补） | G-21 |
| 约定 | `commit.remind` | 约定提醒/牵挂 | 本人行动 | 部分实现（提醒位点/客户端拉取 ack；无服务端投递/送达） | O11（T2/T3/M1/N1/N2） | G-21、G-05 |
| 约定 | `commit.explain` | 说明约定状态/改期 | 仅可解释 | 部分实现 | O11/O12 | G-21 |
| 聊天 | `chat.reply` | 回复主人私聊 | 本人行动 | 已实现（唯一认领/合并批/可判不回） | O8（M1 统一路由） | G-04、G-06 |
| 聊天 | `chat.group.reply` | 群聊回应 | 本人行动 | 部分实现（仅简单 @ 的 S1 规则；无通用模型群回复） | O8/M4 | G-17 |
| 聊天 | `chat.explain` | 解释/回顾对话与边界 | 仅可解释 | 部分实现（无世界/目标历史上下文） | O8/O12 | G-12、G-18 |
| 消息 | `message.send` | 以 AI 身份提交消息（回复/主动） | 本人行动 | 已实现（消息行/序号/幂等键；无送达回执） | O7/O11（M1/T2） | G-05、G-06 |
| 消息 | `message.schedule` | 定时消息（Agent 代发） | 代主人操作 | 已实现（人类/Agent 工具；独立 ID，不进 AI 回复） | M1/M3/O11 | G-04、G-05 |
| 消息 | `message.read` | 读取会话/消息/搜索（解释用） | 仅可解释 | 已实现（人/AI 读消息；Agent 只读工具默认关） | O8/O13 | G-01、G-12 |
| 收藏 | `favorite.read` | 读取/检索本人获准收藏 | 仅可解释 | 部分实现（人可读；Agent `list_favorites` 默认关；普通 AI 不可读；无 `resolveFavorite`） | O9（A1 裁决） | G-07 |
| 附件/文件 | `attach.read` | 读取附件/抽取正文/预览 | 仅可解释 | 部分实现（成员/历史/撤回判定；正文仅 owner） | O9（A1/A2） | G-10 |
| 附件/文件 | `file.save` / `file.list` / `file.read` | 主人文件保存/列出/读取（Agent 工具） | 代主人操作（save）/仅可解释（list/read） | 已实现（`owner_files` 256 KiB 文本） | D2/G4a 计划 | G-22 |
| 语音 | `voice.listen` | 语音输入/最终转写 | 本人行动 | 部分实现（按需转写仅内存；通话 final 帧不落库） | O8（T1/M1） | G-09 |
| 语音 | `voice.read` | 朗读收藏/文本（合成+播放） | 本人行动 | 部分实现（仅人点 AI 文本消息朗读；无收藏朗读/开关/播放回执/服务端停止） | O9（`resolveFavorite`/`reportPlayback`） | G-08、G-07 |
| 语音 | `voice.call` | 语音通话中的回应 | 本人行动 | 部分实现（人类发起/接听；AI 回应；麦/扬声器未接线；无最终转写对象） | O8/O9 | G-08、G-09 |
| 图像 | `image.produce` | 自主产出图片并按场景交付/送审 | 本人行动 | 已实现（60s 生产者/场景开关/日限/幂等/审批；无事件与动作壳） | 后续域（G6/D.2） | G-16 |
| 图像 | `image.generate` | 按主人请求生成图片 | 本人行动（仅主人触发） | 部分实现（仅工作台 HTTP；AI 无对话工具；无审批/取消/事件） | 后续域（G6/D.2） | G-16 |
| 朋友圈 | `moment.publish` | 以主人身份发布动态（Agent 工具） | 代主人操作 | 已实现（每次审批；不与 AI 身份混用）；AI 自主发布未实现 | 后续域（D.2/G6） | G-16 |
| 朋友圈 | `moment.read` | 浏览朋友圈（解释用） | 仅可解释 | 已实现（人可读；Agent `list_moments` 默认关） | 后续域 | G-16 |
| 3D 世界 | `world.move` | 移动/改地点 | 本人行动 | 部分实现（仅生活心跳按活动亲和自动移动；无模型目标/取消/持久回执） | O10（W4/W5/W2） | G-11、G-20、G-25 |
| 3D 世界 | `world.stroll` | 街区散步 | 本人行动 | 部分实现（生活地点为街区时固定路线） | O10（W4） | G-11 |
| 3D 世界 | `world.sit` / `world.stand` | 落座/起身（按座位对象） | 本人行动 | 部分实现（仅客户端 `sit/stand` 动画；无座位实体/占用；AI 无入口） | O10（W4/W5） | G-11、G-20、G-25 |
| 3D 世界 | `world.follow` / `world.interact` | 跟随/交互物（灯、拿放） | 本人行动 | 未实现（W4/W5 计划） | O10 | G-11 |
| 3D 世界 | `world.explain` | 解释位置/动作/为何改变 | 仅可解释 | 部分实现（世界上下文仅进生活计划/主动/标签；普通私聊未接；无动作历史） | O10/O12 | G-11、G-12、G-18 |
| 插件 | `plugin.invoke` | 模型调用已激活插件工具 | 代主人操作 | 部分实现（仅 Android 私有聊天直连模型循环；每次确认；无宿主审计/回执） | O13 边界 | G-15 |
| 独立 Agent | `agent.task` | 独立 Agent 任务/会话 | 独立 Agent | 已实现（App 内自研 Agent；非 DSH；无人格/历史注入/跨 run 会话） | O13（G 系列前置） | G-14、G-22 |
| 独立 Agent | `agent.approve` | 审批工具调用 | 独立 Agent（审批门） | 已实现（once/always/deny，2min TTL；绑定较弱） | O13（G4a） | G-14 |
| 独立 Agent | `agent.writeback` | 结果写回绑定私聊 | 独立 Agent | 部分实现（仅本人私聊写回；DSH 绑定/对外/独立任务分享未实现） | O13（G4b） | G-14 |
| 独立 Agent | `agent.continue` | 续办/恢复自身任务 | 独立 Agent | 部分实现（仅 `queued` run 恢复；运行中/待审批即失败；无跨 run 会话） | O13（G5/G7） | G-14 |
| 独立 Agent | `agent.schedule` | 定时任务 | 独立 Agent | 部分实现（30s 扫描、只读工具、默认关；无系统后台唤醒） | O13（G5/N1/N2） | G-13、G-14 |
| 通知 | `notify.send` / `notify.read` | 通知意图/投递/展示/阅读 | 宿主/系统（非 AI 动作） | 部分实现（仅好友邀请只读通知；Android 进程内本地消息通知；消息 ACK/已读） | O11/N1/N2；O15 | G-05、G-13 |

**独立 Agent 的 17 个应用工具（基线 `H/agent/agent_app_tools.dart:17-33`，B0 已核）**

| 工具 | 角色 | 能力键 | 基线事实 / 缺口 |
|---|---|---|---|
| `list_conversations`、`read_messages`、`list_groups`、`get_own_profile`、`search_messages`、`list_favorites`、`list_scheduled_messages`、`list_moments`、`read_memory`、`read_persona` | 仅可解释（10 个只读） | `appRead*`/`memoryRead`（默认关） | 读也走审批门（`grantFor=ask`）；工具输出发给模型提供方；有 `agent.app_tool.call` 审计（无正文）；`list_favorites` 对 message 收藏二次校验来源（`H/composition/agent_read_tools.dart:671-692`） |
| `send_message`、`create_scheduled_message`、`write_memory`、`publish_moment` | 代主人操作（4 个写入） | `appWrite*`/`memoryWrite`（默认关） | 以主人身份执行，每次 `ApprovalTier.write` 审批；`send_message` 直接 append，不经 accepted 队列、不触发回复观察者；无动作 ID/回执 ID；`publish_moment` 绝不冒充 AI 身份（`H/composition/agent_write_tools.dart:244-295`） |
| `save_file`、`list_files`、`read_file` | 代主人操作（save）/仅可解释（list/read） | `appWriteOwnerFiles`（默认关） | `owner_files` 幂等键；文本上限 256 KiB；不是文档引擎（`H/agent/agent_owner_files.dart:51-52`） |
| `create_document`（计划 17+1） | 代主人操作 | 待 G4a/D2 | **基线不存在**；需 D0–D2 五格式引擎与 `packages/jingyu_documents`（B0 报告 §10） |

---

## 2. 逐域对照

### 2.1 人格与实例（persona）

**基线事实**

- 卡与历史：`persona_cards(ai_profile_id PK, owner_id, version, locked, encrypted_card)`，`persona_history` 不可变（`H/ai/persona/persona_migrations.dart:6-49`）；`kind` 含 `initialize/selfIterate/edit/revert/lock`。
- 服务：`PersonaService` 提供 `initialize`、`selfIterate`、`edit`、`editV2`、`lock`、`revert`，版本 CAS（`H/ai/persona/persona_service.dart:133-183,508-835`）。**AI 自迭代在生产只有 P2**：`LifePersonaSync` 每 AI ≥30 分钟把当前心情/能量/近期话题/所在写回卡，证据为 `activity_log.id`（`H/ai/life/life_persona_sync.dart:61-136`）；锁定时改 P0/P1 被拒（`:663-665`）。**P0/P1 提议、离线复盘/幅度/频率治理与生产自迭代不存在**：`ProposalInboxService` 只有 about_me/diary_share/commitment_candidate/sticky_candidate/image_approval（`H/ai/companion/proposal_inbox.dart:162-173`），`PersonaModule` 明示无 model/self-iteration 路由（`persona_module.dart:22`）；服务注释允许未锁 P0/P1 自迭代但只有测试调用。
- **创建/复制/恢复**：新建 AI 是三步非原子（建账号 `POST /accounts/me/ai` → 注册 profile `POST /ai-profiles/register` → 初始化卡 `POST persona/initialize`）；`initialize` 不幂等（重复 conflict），不建空目标/生活/世界锚点；**无 host 复制接口**（客户端仅把 JSON 卡解析成表单再保存，`C/features/ai_config/ai_config_editor.dart:1014-1082`）；E1 恢复只支持单 AI 当前卡且目标 owner 无卡、`version` 重置为 1、历史丢失（`H/lifecycle/sqlite_import_sink.dart:241-328`）。
- 归属：`persona_cards` 按 `(owner_id, ai_profile_id)`，但 `ai_profile` 本身不含 owner，归属由 `ai_operator` 解析（见 §4）。
- 路由/卡面：`PersonaModule` 暴露卡与历史（`H/ai/persona/persona_module.dart:119-145`）；客户端卡面 `C/features/ai_config/persona_v2_card.dart`（B.3 测试入口 `persona_v2_card_test.dart`）。
- 复制/导入：**没有** `copy`/`import` 服务（B.1 O1 的"复制卡只带角色设定和偏好"是 O3 目标）；`initialize` 是一次性建档（`persona_cards` PK 冲突即拒绝），没有"新建实例 + 空目标账本 + 授权快照"的一体初始化（`initializeInstance` 不存在）。

| 动作 ID | 角色 | 基线入口与现状 | 时机 / 授权·前置 | 执行 · 单写者 | 完成证据 | 取消·中断·撤权 | 跨模块联动与缺口 |
|---|---|---|---|---|---|---|---|
| `persona.selfIterate` | 本人行动 | 已实现**仅 P2**：`LifePersonaSync` 每 AI ≥30min 把 P2 当前心情/能量/近期话题/所在写回卡（`H/ai/life/life_persona_sync.dart:61-136`）；P0/P1 自迭代无生产调用者 | 规则驱动：P2 自主；P0/P1 需未锁（生产未接）；`evidenceIds` 必填（`activity_log.id`）；卡锁拦 P0/P1 | `LifePersonaSync` 触发；`SqlitePersonaService._write` 唯一写者（actor=AI 账号） | 新 `version` + `selfIterate` 历史 + `activity_log.id` 证据；无事件 | 无中途取消；失败/版本冲突跳过；锁定阻止后续 P0/P1；`revert` 追加新版本 | 人格版本变化应使旧视图/缓存过期；基线无向世界/记忆/协调器广播；P2 频繁 bump 不能直接当实例 personaRev（G-18） |
| `persona.explain` | 仅可解释 | 部分实现：人格层注入回复上下文/卡面；无"按当前版本说明能力/边界/初次认识"的统一投影 | 当前实例与受众；卡版本 | 只读 | 回复/卡面文本；非事实回执 | 随视图版本失效 | 需 `personaRev`/`viewRev` 同源与受众裁剪；否则卡面/模型/群聊可能不一致 → G-01、G-18 |

**控制面**：`initialize`（一次性建卡）、`edit`/`editV2`、`lock`、`revert` 由主人触发；装新卡/复制卡/导入恢复需 O3 新建实例流程（空记忆、空目标、独立授权）。**缺口**：无 `resolveInstance(principal, profileId)`、无 `initializeInstance`、无复制/导入隔离路径（G-02）；人格版本未贯通其他域（G-18）。

### 2.2 生活、心情与时间（life）

**基线事实**

- 心跳：`LifeModule` 每 60s 调 `LifeService.tickAll()`（`H/ai/life/life_service.dart:72-119`）；`LifeEngine` 纯规则选择 12 种活动与心情/精力/专注/存在感（`H/ai/life/life_engine.dart:71-121`；状态枚举 `H/ai/life/life_migrations.dart:7-38`）；写 `life_state`、`activity_log`（activity/gap）。
- 计划：`LifeScheduler.ensurePlanForTick` 在唤醒时间后按天生成一次计划（模型+规则回退），存 `scheduler_state`（加密 `plan_json`、`revision`）；模型不可用/预算不足/输出非法回退纯规则、不编造（`H/ai/life/life_scheduler.dart:150-169`；`H/ai/life/life_scheduler_migration.dart:14-50`）。
- 主动：
  - `OwnerModelProactive`：每 owner+AI 一行（`revision/quiet_start/quiet_end/nominal_at/due_at/observed_through`、`daily_limit`、静默默认 23:00–08:00、默认本地 09:00、默认间隔 1440 分；`H/ai/life/owner_model_proactive.dart:126-134`；表 `H/ai/life/owner_model_proactive_migration.dart:7-38`）；10s 轮询、先持久推进游标再调模型再投递；错过/失败槽不重放；发送水位 `owner_model_proactive_delivery.last_at`；失败/关闭不补发；有全局停与设置历史/回滚（`owner_model_proactive_history`）。
  - `OwnerRuleGreeting`：规则问候，同构游标/静默/发送水位（`H/ai/life/owner_rule_greeting.dart`；表 `owner_rule_greeting_migration.dart`）。
  - 跟进入口：`life_followups(owner_id, ai_profile_id, what, due_at, asked_at)`（`H/ai/life/life_small_things_migration.dart:24-34`）；`LifeScheduler.addFollowup` 存在但**无生产调用者**（迁移注释明示"由后续记忆提取切片创建"，只有测试调用；`H/ai/life/life_scheduler.dart:252-299`）；无状态/取消/改期/revision；主动上下文 `LifeProactiveContext` 取一条到期跟进（`H/ai/life/proactive_life_context.dart:78-116`）；发送后 try/catch 补标 `asked_at`（仅"已尝试写入消息"的标记，**非送达**）。
  - **两套独立主动器**：`OwnerRuleGreeting`（规则固定文案，默认关，日一次）与 `OwnerModelProactive`（模型主动，默认关）各自设置/水位/全局停/audit，可同日各发一条；规则问候不计入模型主动的日限/未回统计；`owner_noreply` 未接入任一发送路径；模型主动**不读人格卡**（`v2.proactive.closeness/remember_when` 在 host 无消费者）；`observed_through` 提前推进，跳过无原因记录；无 T2 槽位/尝试/回执/限额，无 T3 补发窗/IANA（G-18、G-21、G-25）。
- 世界上下文：`LifeScheduler.worldContextFor` 经 `WorldSnapshotPort` 读取快照压成 ≤1024 字提示（`H/ai/life/life_scheduler.dart:122-148`），用于计划/主动/详情；普通私聊未接（G-12）。
- 时间：只有注入式 `Clock` 与 `dayKey`；生活规则/计划/跟进硬编码 UTC+8（`H/ai/life/life_scheduler.dart:88,155-169`）；主动/约定时区仅 `offset_minutes` 存储（`packages/jingyu_core/lib/src/clock.dart:1-64`；`owner_model_proactive_migration.dart:13-31`）；无 IANA/DST/请求级快照（T1/T3 计划；G-19）。

| 动作 ID | 角色 | 基线入口与现状 | 时机 / 授权·前置 | 执行 · 单写者 | 完成证据 | 取消·中断·撤权 | 跨模块联动与缺口 |
|---|---|---|---|---|---|---|---|
| `life.activity` | 本人行动 | 已实现：`LifeService.tickAll`→`LifeEngine.tick`；`activity_log`（`H/ai/life/life_service.dart:72-119`） | 每 60s；模型运行时不可用仍跑规则；睡眠/离线空档记 `gap` | `LifeEngine` + `LifePresenceBridge`（写 `life_state/activity_log/life_presence`） | `activity`/`gap` 记录 + `last_activity_at`；无动作 ID/回执 | 随下一拍切换；无单步取消 | 镜像到 presence（当活动在行进中不覆盖位置）；世界/卡面/模型读投影；无 `viewRev` → G-18 |
| `life.plan` | 本人行动 | 已实现：`ensurePlanForTick` 生成当日计划（一次/天，`revision`）（`H/ai/life/life_scheduler.dart:150-169`） | 唤醒时间后、当日无计划；模型可用且预算允许；失败回退规则 | `LifeScheduler`（`scheduler_state` 唯一写者） | `scheduler_state` 行 + `revision` + `generated_at`；模型请求用量走 T4 前身 | 当日已生成不覆盖；调度器失败不阻断心跳 | 供 `life.activity`/主动/详情；模型自述不是事实；无来源/受众版本 → G-18 |
| `life.detail` | 本人行动 | 已实现：按需活动细节一次生成、永不重写（`H/ai/life/life_scheduler_migration.dart:23-31`） | 客户端显式请求且模型/预算可用 | `LifeScheduler`（`life_activity_details`） | 加密 detail 行 | 无取消；生成失败回退无细节 | 卡面展示；无事件/回执 |
| `life.proactive` | 本人行动 | 部分实现：`OwnerModelProactive.poll` 与 `OwnerRuleGreeting` 两套独立主动器直接写消息；有设置/静默/日限/间隔/全局停/历史回滚；**无槽位、无送达确认、无"不打扰"决策记录**；模型主动不读人格卡 | 有效槽到期 + 开关/L3-L4/静默/间隔/日限/预算/模型可用；不另起发送器（O11 消费 T2） | `OwnerModelProactive`/`OwnerRuleGreeting`→`MessageTxAppender`（消息单写者） | `messages` 行 + 发送水位；`life_followups.asked_at`；**无收件确认** | 关开关/全局停/改静默/改期使旧槽不发送；已提交消息不可撤回；失败槽不重放 | 与约定/跟进/记忆/世界上下文耦合；缺 T2/M1 回执/N1/N2 收件确认；双主动器同日双发（G-25）；缺 O11 决策记录（G-18、G-21） |
| `life.followup` | 本人行动 | 部分实现：表与读取存在；`addFollowup` **无生产调用者**（只有测试）；`markFollowupAsked` 在消息入库后 try/catch 补标 | 创建无入口；随主动槽选到期跟进；未确认/无来源记录 | `LifeScheduler`（表唯一写者） | `asked_at` 标记；**不是送达证据** | 无取消/改期；过期只在读取过滤 | 与约定/记忆候选关联待补（O11）；无事件；G-21 |
| `life.explain` | 仅可解释 | 部分实现：生活快照/计划只读；卡面可显示当前活动；无"为什么此刻主动/不打扰/为什么换座"的历史引用 | 当前实例 + 受众；只读 | `LifeService.snapshot`/视图 | 文本；非事实回执 | 随视图失效 | 需与事件/决策记录同源；缺 `viewRev`/原因码 → G-18 |

**控制面**：主动开关/本地时间/静默窗/间隔/日限/全局停/历史回滚（`OwnerModelProactive` 路由，`H/ai/life/owner_model_proactive_module.dart:116-242`）；规则问候设置；主人禁用/启用 AI。**缺口**：基线的主动设置以 `offset_minutes` 存时区；无 IANA/DST（T3）；无每日"关心"目标与真实送达闭环（O11/T2/M1/N1/N2）。

### 2.3 记忆（memory）

**基线事实**（代码树：`H/ai/memory/`）

- 表：`encrypted_memory`（`owning_operator_id`、`ai_profile_id`、`source_account_id`、`about_account_id`、`scope_key`、`tier∈t0/t1/t2`、`status`、`evidence`、`capture_key`、`created_at`，无 revision/updated_at）、`memory_source_messages`、`memory_embeddings`、`memory_recall_log`（仅元数据）、`owner_memory_notes`、`owner_auto_memory_*`、`owner_recall_authorization`、`owner_semantic_memory_settings` 等（`H/ai/memory/*migration*.dart`）。
- 召回：`MemoryRecallService` + 授权/闸门 + `memory_recall_plan`；**默认关**（`owner_recall_authorization.enabled DEFAULT 0`，preset `safe`）；普通 S2 owner 私聊经 `MemoryRecallPort` 注入召回段（`H/brain/memory_recall_port.dart`、`H/composition/memory_recall_adapter.dart`）；Agent `read_memory` 同样需要该授权 + live grant；只作用于当轮，hydrate 再过滤撤回/编辑/越权（`H/ai/memory/memory_recall_service.dart:105-146,385-404`）。
- 写入：`OwnerAutoMemory` 作为 `AcceptedMessageObserver`（默认关）从 owner 私聊按规则捕获记忆（T0/T1 启发式、≤512B、总 active+pending ≤50；来源戳/target token；`H/ai/memory/owner_auto_memory.dart:470-644`）；owner 在记忆管理页确认/拒绝/删除/转 T2（`memory.transition` 审计）；Agent `write_memory` 只产 `modelClaim` 待确认（`H/composition/agent_write_tools.dart:190-241`）。**无事件/回执；来源事后撤回/编辑不自动失效已有记忆。**
- 来源：`memory_source_messages` 关联来源消息（无修订）；FR-49/FR-53：需确认的事实与正式约定确认前不进入后续模型上下文或主动计划。

| 动作 ID | 角色 | 基线入口与现状 | 时机 / 授权·前置 | 执行 · 单写者 | 完成证据 | 取消·中断·撤权 | 跨模块联动与缺口 |
|---|---|---|---|---|---|---|---|
| `memory.recall` | 仅可解释 | 已实现但默认关：recall 授权 + live grant + needRecall；S2 owner 私聊或 Agent `read_memory`；来源 hydrate 复核 | 当前实例/受众；`owner_recall_authorization.enabled=1` + grant；来源仍可见 | 只读（`memory_recall_log` 元数据） | 召回结果 + 来源句柄 + 日志；非外部回执 | 授权关闭/换绑 → skipped/blockedStale；源撤回/编辑丢弃 | 群/访客裁剪未证明；无"为何记得"解释；无超时事件 → G-18、G-21 |
| `memory.remember` | 本人行动 | 已实现但默认关：`OwnerAutoMemory` 从 owner 私聊按 T0/T1 规则捕获；来源戳 + target token；T0 可 active、其余 pending 待 owner 确认 | 获准会话 + 自动记忆开启；≤512B/≤50 条；来源未撤回未编辑；opt-out 优先 | `MemoryStore.capture`（唯一写者；`capture_key` 幂等） | `encrypted_memory` 行（status/tier/evidence/capture_key）+ `memory_source_messages`；无事件 | 关闭/换绑清授权；owner 删除/清空/转 T2；来源撤回不自动删除 | T0/T1 启发式；来源无修订；自动失效待补；候选确认/来源→O11 → G-21 |
| `memory.explain` | 仅可解释 | 部分实现：可引用召回内容/来源；无统一"为何记得/不知道"解释与版本 | 当前实例/受众 | 只读 | 文本 | 随来源失效 | 需 `asOf`/来源引用/拒绝码 → G-18 |

**控制面**：自动记忆开关/范围、记忆库查看/编辑/删除（owner）、召回授权预设、导入导出（E1 记忆域）。**缺口**：记忆事实按实例隔离的键与 `(owner, ai_profile)` 统一（G-02）；来源修订/撤回的派生失效与候选确认与 O11 的关联（G-21）。

### 2.4 约定（commitments）

**基线事实**

- 表：`companion_commitments(id, ai_account_id, owner_account_id, title, detail, starts_at, ends_at, utc_offset_minutes, status∈candidate/confirmed/cancelled/completed, evidence_level∈user_stated/model_claim, source∈owner_manual/chat_rule/model_extract, confidence, quote, source_message_ids, dedupe_key, reminder_offsets_minutes, created_at, updated_at, decided_at, completed_at, candidate_expires_at)`，唯一 `(ai_account_id, owner_account_id, dedupe_key)`；`companion_commitment_reminders(commitment_id, reminder_kind∈three_days_before/same_day, due_at, delivered_at)`（`H/ai/companion/companion_migrations.dart:88-125`）。
- 服务：`CompanionCommitments`（`H/ai/companion/commitments.dart`）：`createCandidate`（`:204-264`，默认 dedupe = `aiAccountId|startsAt|title` 哈希，`candidate_expires_at = now + TTL`）、`transition`（`:310-385`，candidate/confirmed → confirm/cancel/complete；confirmed 时创建提醒位点 `_createRemindersInTx`）、`confirmCandidateInTransaction`（`:388-...`；过期候选转 cancelled）；`list` 窗口近 7 天/未来 30 天；有审计 `commitment.*`。
- 提取来源：注释称"规则/模型从对话提取的候选"（`:200-203`），但基线**没有自动模型/规则对话提取生产者**：候选只能 owner 显式 `POST commitments/candidates`（`H/ai/companion/companion_module.dart:408-471`）或 owner 把带 dueAt 的便利贴升级（`H/creative/sticky/sticky_service.dart:633-…`）；`model_extract` 只是枚举/校验值。`source_message_ids` 仅做 ID 格式校验，不核消息可见性/修订（A1 前风险）。
- 提醒投递：`companion_commitment_reminders` 只是位点表；`dueReminders` 由客户端轮询拉取，`acknowledgeReminder` 只写 `delivered_at`（"已展示"），**无后台推送/无服务端投递执行器**；静默窗顺延到 08:00；约定取消后 JOIN 过滤不再返回（`H/ai/companion/commitments.dart:497-585,773-816`）。`delivered_at` 不是送达/已读。`life_followups` 与约定/提醒**无关联**（O11 需补）；`goals` 是 CR-06 owner 每日习惯/共同目标（AI 无读写路由），**不是** A.5 的 `ai_life_goals`。

| 动作 ID | 角色 | 基线入口与现状 | 时机 / 授权·前置 | 执行 · 单写者 | 完成证据 | 取消·中断·撤权 | 跨模块联动与缺口 |
|---|---|---|---|---|---|---|---|
| `commit.propose` | 本人行动 | 部分实现：候选表/服务/去重/过期已实现，但**无自动对话提取生产者**（仅 owner HTTP/便利贴升级） | 设计：在获准会话出现时间/约定线索；实际：owner 提交或便利贴升级；`candidate_expires_at=now+7d`；`dedupe_key` 稳定 | `CompanionCommitments`（候选单写者） | `companion_commitments` 行（candidate/evidence/source_message_ids/dedupe_key） | 过期/拒绝/取消；同键幂等；无消息修订 | 未确认不得进入模型上下文/主动计划；自动提取与来源修订由 O8/O11 补（G-21） |
| `commit.remind` | 本人行动 | 部分实现：确认时创建提醒位点；客户端轮询 `dueReminders`；`acknowledgeReminder` 只写 `delivered_at`（展示 ack）；**无服务端投递/送达** | 到期且约定 confirmed、来源有效、主动权限/静默/限额；走 T2 槽位（O11） | 位点由 `CompanionCommitments` 写；投递由 T2/M1（O11 计划） | 计划：消息 ID + 投递/送达回执；基线只有 `delivered_at`（已展示） | 改期/取消/撤回使旧位点与旧主动目标失效；静默延后；过期结束 | 与 `life.proactive`/消息/通知联动；缺来源修订/投递 → G-21、G-05 |
| `commit.explain` | 仅可解释 | 部分实现：`list`/`transition` 返回约定视图；无"为什么改期/为何提醒/为何不提醒"的解释 | 当前实例；只读 | 只读 | 文本/视图 | 随来源失效 | 原因码/事件引用/卡面同源 → G-18、G-21 |

**控制面**：手动创建约定（`owner_manual`）、收件箱确认/拒绝、取消/完成（`transition` 由 owner 调用；`confirmCandidateInTransaction` 由收件箱事务调用）、设置主动/静默。**缺口**：`companion_commitments` 以 `(ai_account_id, owner_account_id)` 为键，与实例键 `(owner_id, ai_profile_id)` 需经 `ai_profile.account_id` 关联（1:1，可行但未统一）；`source_message_ids` 无修订；提醒投递与 `life_followups` 的关系未接（G-21）。

### 2.5 聊天与对话入口（chat）

**基线事实**

- 发送：`POST /conversations/{conversationId}/messages` → `MessagesModule._send`（`H/messages/messages_module.dart:1114-1340`）：成员校验 → 附件校验 → `dispatch.prepare` → `appendIncoming`（owner 直聊经 `OwnerAiDirectIncoming.append` 同事务复核 grant 并盖来源戳）→ 发布 + `dispatch.commit`。
- 派发：`accepted_message_jobs`（`pending→ready→done`，租约、5 次重试、退避、启动清租约/恢复；`H/messages/messages_migrations.dart:159-178`；`H/messages/accepted_message_dispatcher.dart:13-31,119-202,239-346`）；观察者扇出 `AcceptedMessageFanout([rules, ownerReplies, autoMemory, stickyObserver])`（`H/composition/brain_modules.dart:289-296`）：**同一条已接受消息会进多个观察者**。
- 唯一回复权（owner 直聊）：`OwnerAiDirectReplyObserver` 仅处理 canonical owner↔本人 AI 直聊、源消息未撤回未编辑、非群；`(sourceMessageId, aiProfileId)` 经 `owner_reply_attempts` 主键唯一认领；请求 ID/回复 `clientMsgId = od_<sha256前缀>`；连续消息合并批由 leader 回一次；可判"不回"并留记录（`H/brain/owner_ai_direct_reply_observer.dart:231-242,243-294,306-327,898-911,1033-1080`；`H/brain/owner_reply_attempts.dart:54-110`）。认领后崩溃留 `pending`，代码明示不重领/不重试。
- 群：`GroupRulesModule` 只做简单 @（恰 1 个 mention）的 S1 规则固定短回；`GroupAiPolicy` 管静音/日限/每轮/最小间隔/自主插话/主持；生产群 AI 通用模型回复链未装配（`H/brain/group_rules_module.dart:50-73`；`H/social/group_ai_policy.dart:6-25,302-435`；`H/creative/hosting/hosting_service.dart:1-9`）。
- 入口多样性（对 O8 单一答复入口至关重要）：owner 私聊文本、群消息、语音（聊天语音消息不自动转写；通话 final 帧不落库）、定时消息（不触发 AI 回复）、Agent 写回（直接 append 不触发观察者）、群 S1（直接 append 不走 accepted 队列）、生图交付、时间胶囊（AI 身份 append）、通话摘要卡。

| 动作 ID | 角色 | 基线入口与现状 | 时机 / 授权·前置 | 执行 · 单写者 | 完成证据 | 取消·中断·撤权 | 跨模块联动与缺口 |
|---|---|---|---|---|---|---|---|
| `chat.reply` | 本人行动 | 已实现：owner 直聊文本经观察者；`owner_reply_attempts` 唯一认领；可判不回；合并批 | canonical 直聊 grant 有效（enabled+revision）+ 来源戳 + 未撤回/未编辑 + 非群；模型/预算可用 | `OwnerAiDirectReplyObserver`（回复认领/追加；`MessageStore.appendInTransaction` 单写） | `owner_reply_attempts.status=completed/reply_id` + 回复消息行 + WS 预览/消息帧 | 无用户取消；失败/丢弃记 `failed/discarded`；认领后崩溃留 pending 不重领；撤回后不再回复（若未认领） | 记忆候选、召回、历史轮次、未读、预览；无统一输入→路由决定记录；定时/Agent/群 S1 绕开 → G-04、G-06 |
| `chat.group.reply` | 本人行动 | 部分实现：仅 S1 规则短回（简单 @）；无通用群模型回复/自主插话执行器 | 群消息文本、恰 1 mention、S1 命中；`GroupAiSettings` 存在、AI 在群活跃、未静音、日限/每轮/间隔；与消息同事务消费名额 | `GroupRulesModule`→`OwnerS1Dispatch`→消息 append（`GroupAiPolicy`） | 群消息行；无 AI 发言回执/投递记录 | 静音/日限/间隔即时在闸门；无撤回自身回复路径 | 无成员变更事件；群/访客私人事项裁剪未实现 → G-17、G-12 |
| `chat.explain` | 仅可解释 | 部分实现：模型可解释对话；普通私聊未注入世界上下文；无动作/目标历史 | 当前实例/受众；只读 | 模型/视图 | 文本；非事实回执 | 随视图失效 | 需 `viewRev`/`asOf`/事件引用；群聊/访客隐藏私人线索 → G-12、G-18 |

**控制面**：owner↔AI 直聊同意 `open/revoke`（`owner_ai_direct_grants`，`expectedRevision` 防覆盖；触发器在改绑/禁用/拉黑时自动置 disabled 并 +revision，`H/social/owner_ai_direct_consent.dart:9-28,61-128,156-284`；`H/social/owner_ai_direct_migration.dart:19-70`）；群 AI 设置（群主）；AI 喊话级别/回复策略（`H/ai/persona/reply_policy.dart`）；`ReplyPolicyView`。**缺口**：M1 来源分发、按目的地回执、统一输入路由；同键异内容冲突语义（G-04、G-06）。

### 2.6 消息、收藏、附件与文件（messages / favorites / attachments）

**消息基线事实**

- 表：`messages(message_id PK, conversation_id, seq, sender_id, client_msg_id, kind, body, sent_at, revision, recalled_at)`，唯一 `(conversation_id, seq)` 与 `(conversation_id, sender_id, client_msg_id)`；`message_heads`；`message_acks`；`conversation_revisions`；`message_edits`；`scheduled_messages`（`H/messages/messages_migrations.dart:5-31,43-55,90-115,117-157,159-198,202-227`）。
- 撤回/编辑：发送者 24h 内可撤回（正文替换占位、保留 seq、分配新修订）；发送者可编辑未撤回消息（旧正文入 `message_edits`）；均发 `MessageRevisionFrame`（`H/messages/message_store.dart:114-129,264-361`；`H/messages/sqlite_message_store.dart:451-579`）。
- 已读：设备游标 `message_acks` + 账号合并 `message_account_reads`（只进不退）；`POST /ack`；`message.read` 帧（`H/messages/messages_module.dart:1602-1665`；`H/messages/messages_migrations.dart:217-227`）。**这是已读，不是送达**。
- 实时：`MessageEventPublisher/MessageRevisionPublisher/MessageReadPublisher` 经 `StreamHub` 发帧；契约明示"不携带授权与持久化保证"，未装配时靠拉取（`apps/host/lib/message_event_publisher.dart:1-66`）。
- 定时：`ScheduledMessageService` 30s 投递，`scheduled:<id>` 幂等；投递后**不进** AI 回复观察者；`delivered` 仅指已 append（`H/messages/scheduled.dart:202-235,360-498`；`H/messages/messages_module.dart:154-171`）。
- 没有用户删除单条消息路由；删除只出现在离开/移出留下的 `message_seq_deletions` 空洞与 flash/清理。
- **无 `enqueueInTransaction`（grep=0）、无 `origin` 来源列、无按目的地回执、无送达/收件证据。**

**收藏基线事实**

- `favorites(id, owner_account_id, kind∈text/message/link/file, message_id, conversation_id, title, content, created_at, tags, note)`；message 收藏只存引用、其它存加密正文；`favorite_search_tokens` 盲索引（`H/messages/messages_migrations.dart:90-115,155-157`）。
- `FavoritesService`：add 校验来源 `firstVisibleSeq` 与未撤回（`:54-168`）；remove/updateMeta 仅 owner（`:175-257`）；list/search 经 `_render` 实时复验源（`:297-357,406-451`）；源撤回/历史下界变化后下次读静默跳过（行保留，无级联、无事件、无通知）。
- **普通聊天 AI 不能读收藏**；唯一 AI 入口是独立 Agent 只读工具 `list_favorites`（`appReadFavorites` 默认关、`privateChat`、policy enabled；`H/composition/agent_read_tools.dart:144-221,603-615,671-692`）。**`resolveFavorite` 不存在（grep=0）**；没有"她的收藏"（FR-16 后半）实现。

**附件基线事实**

- 表：`attachments(id, owner_account_id, conversation_id, kind, mime, size, sha256, rel_path, width, height, duration_ms, extracted_text, extraction_status, created_at)`；分片上传 `attachment_uploads`/`attachment_upload_chunks`（`H/messages/messages_migrations.dart:117-153`）。
- 发送校验：消息 body 的 `attachmentId` 必须为发送者本人且上传时绑定同会话（`H/messages/attachments.dart:1146-1196`）；读取：owner 或会话可读 + 历史下界 + 消息未撤回 + kind 匹配，否则 404 no-store（`H/messages/attachments.dart:576-635`；`H/messages/messages_module.dart:401-472`）；抽取正文仅 owner 可读。
- 删除附件仅 owner，直接删行+尽力删 blob，**不检查消息引用**（`:1112-1140`）；`CleanupService` 的 90 天清理只操作 `media_assets`，**未接 `attachments`**（`H/lifecycle/cleanup.dart:171-283`）；无 `refId` 引用索引/统一裁决/下载流/配额预占结算（A1–A4 计划）。
- Agent 文件工具：`owner_files` 元数据 + `save_file/list_files/read_file`（文本上限 256 KiB；`H/agent/agent_owner_files.dart:51-52`），不是文档引擎。

| 动作 ID | 角色 | 基线入口与现状 | 时机 / 授权·前置 | 执行 · 单写者 | 完成证据 | 取消·中断·撤权 | 跨模块联动与缺口 |
|---|---|---|---|---|---|---|---|
| `message.send` | 本人行动（AI 身份；回复/主动的提交载体） | 已实现：AI 回复经观察者、主动经 `MessageTxAppender` 写消息行；消息/序号/幂等键；无送达回执 | 所属动作已获准（`chat.reply`/`life.proactive`）；成员可发；来源/回复认领 | `SqliteMessageStore`（消息唯一写者） | `AppendResult{messageId,seq,duplicate}` + 消息行；**非送达** | 已提交不可撤回（仅发送者可 24h recall）；失败按观察者终态记录 | 盲索引、观察者扇出、WS 帧、未读；无 `origin`/按目的地回执/送达 → G-04、G-05、G-06 |
| `message.schedule` | 代主人操作（Agent 工具）/主人自己操作 | 已实现：REST 定时消息；Agent `create_scheduled_message`（`H/composition/agent_write_tools.dart:125-188`）；独立 `scheduledId`；不进 AI 回复 | 会话可发；Agent 需 `appWriteSchedule` + 写审批；未来时间 | `ScheduledMessageService`（定时单写者） | `scheduledId/status/deliverAt`；到点消息行 | pending 可取消；过期/取消不投递；Agent 撤销策略则失败 | M1/M3 计划补来源/回执/取消索引；通知未接 → G-05 |
| `message.read` | 仅可解释 | 已实现：同步分页/差集、搜索；Agent `read_messages`/`list_conversations`/`search_messages` | 成员 + 历史下界；Agent 需能力键 + policy | `MessageStore`/搜索只读 | 行（seq/revision/body） | 无 | 无统一读投影/来源修订给 O；群/访客裁剪缺 → G-01、G-12 |
| `favorite.read` | 仅可解释 | 部分实现：人可 list/search；Agent `list_favorites`；普通聊天 AI 不可读；无 `resolveFavorite` | owner 私有；message 收藏需源可读；Agent 需 `appReadFavorites` + privateChat | `FavoritesService._render`（实时复验） | 列表项（title/content/tags/note，content 来自当前源）；无来源修订绑定 | 源撤回/历史下界 → 下次读跳过（无事件/无播放联动） | O9 需 `resolveFavorite`/AI 读权限/来源修订/失效信号；群/访客不可见 → G-07 |
| `attach.read` | 仅可解释 | 部分实现：消息附件字节路由（图片/语音等）、元数据；抽取正文仅 owner | 成员 + 历史下界 + 未撤回 + kind；owner 或 canRead | `AttachmentService` 读 blob | 字节 + mime/sha256（no-store）；无引用版本 | 撤回消息/删附件 → 404；无事件 | 无 `resolveVisibleRef`/refs 索引/A2 流式；生图/朋友圈/群文件未统一；O9 媒体需 A2 → G-10 |
| `file.save` / `file.list` / `file.read` | 代主人操作（save）/仅可解释（list/read） | 已实现：Agent 文件工具 → `owner_files`；文本上限 256 KiB | Agent 策略 + `appWriteOwnerFiles` + 审批 | `AgentOwnerFiles`（幂等键） | `owner_files` 行 + 工具结果；无文档版本/回执 | 取消 run/策略撤销；无独立撤回 | D2/G4a 计划文档产物与 `create_document`；非文档引擎 → G-22 |

**控制面**：发送/编辑/撤回（人类、24h）、`/ack` 已读、`/favorites` 增删改、附件上传/删除、定时消息取消、收藏来源可见性。**缺口**：消息 `origin`/按目的地回执/收件确认（G-04/G-05/G-06）；收藏 AI 读/`resolveFavorite`/失效事件（G-07）；附件 refs/统一裁决/配额回收（G-10）。

### 2.7 语音（voice）

**基线事实**

- 输入：聊天语音消息=录音（≤60s WAV/m4a）作为附件上传发送，**不自动转写**；只有用户点"转文字"时 `POST /voice/transcription` 调 `VoiceGateway.transcribeAudio`（不按 AI 绑定），返回 `{text,confidence}` **仅客户端内存**（`C/features/chat/voice_transcription_control.dart:36-99`；`C/app/runtime.dart:2057-2115`；`H/voice/voice_module.dart:540-587`）。
- 通话：人类创建/接听/结束/打断；WS `CallMediaService` 把用户音频 → 按 AI ASR 绑定转写 → `CallBrain`（人格+chat 短句，不读写历史/记忆）→ `speak(ai:)` 下发；`final:true` 转写帧仅 WS 帧，不落库；结束时在 owner 直聊追加 `kind=card`、`type=call` 摘要消息（`H/voice/call_media.dart:441-505,589-753,893-910`；`H/voice/call_brain.dart:19-128`）；打断 `playbackStopped` 只是宿主运行时标志，不证明客户端已停播（`H/voice/calls.dart:326-345`）。
- 合成/朗读：`VoiceGateway.speak(ai, text)` 解析 TTS 绑定 + 每 AI 固定音色档案（`voice_profiles`），失败降级 `textOnly` 不换音色（`H/voice/voice_gateway.dart:381-414,439-487`）；`POST /conversations/{id}/ai-voice` 仅 canonical owner 直聊，返回音频字节，不落盘（`H/voice/voice_module.dart:471-534`）；客户端 `AssistantReadAloudControl` 只在 owner 私聊、本人 AI、未撤回、非 flash 的文本消息上显示；本机单播放槽，开始成功仅表示原生播放器接受，结束本机丢弃（`C/features/chat/voice_message_playback.dart:58-106`；`C/app/runtime.dart:2522-2533,2734-2906`）。
- **无 `reportPlayback`（grep=0）、无播放实例/进度/开始/中断/完成回执、无 TTS 缓存**；**无"朗读"总开关、无收藏朗读、无 AI 自主发起朗读、无服务端停止**；麦克风/扬声器切换**未接线**（`C/features/voice/voice_call_screen.dart:1254,1261-1297`），无持久 mic/speaker 偏好键；聊天语音为点按录音非持续采音。

| 动作 ID | 角色 | 基线入口与现状 | 时机 / 授权·前置 | 执行 · 单写者 | 完成证据 | 取消·中断·撤权 | 跨模块联动与缺口 |
|---|---|---|---|---|---|---|---|
| `voice.listen` | 本人行动 | 部分实现：聊天语音按需转写（内存）；通话 final 帧（不落库）；无最终转写对象/ID/受理记录 | 用户点转写或通话中；ASR 可用；聊天转写不按 AI 绑定 | `VoiceGateway`（ASR 适配器） | 文本（内存/WS 帧）；无受理/持久证据 | 页面失效丢弃；通话结束不保留 | 无法"按发言 ID 受理一次"；O8 输入源无法关联消息/目标 → G-09 |
| `voice.read` | 本人行动 | 部分实现：人点 AI 文本消息"朗读"→宿主合成→本机播放；无 AI 发起/收藏朗读/朗读开关/播放回执/停止回执 | 人显式点击；canonical 直聊；`supportsAssistantVoice`（播放通道+TTS+默认音色）；在线、非忙、无并发 | `VoiceGateway.speak` 合成（宿主）；客户端原生播放器（播放本机） | 合成 HTTP 200 + 字节/`sha256`/`durationMs`；**无播放完成证据** | 客户端停止→本机停播（宿主不知）；无服务端取消；关闭朗读/撤权联动不存在 | O9 需 `resolveFavorite`、播放实例/进度/回执、朗读开关、AI 发起与取消、真实停止 → G-07、G-08 |
| `voice.call` | 本人行动 | 部分实现：人类发起/接听；AI 用 `CallBrain` 回应；30s 未接转 missed；结束时摘要卡；麦/扬声器未接线；AI 不能主动来电 | 人类发起；owner 拥有 AI；ASR/TTS/模型绑定可用；`voice` 模块装配 | `CallService`（通话状态单写）+ `CallMediaService`（回合） | `voice_calls.state`、WS 帧、摘要消息；打断 `playbackStopped` 非真实停播证明 | 打断/挂断；30s 超时；无 AI 发起/接听授权模型 | 无最终转写对象、无通话回执、无麦/扬声器状态给 O8/O9 → G-08、G-09 |

**控制面**：音色档案/工作台（owner，`voice_profiles` 与修订/同意）；通话发起/接听/结束；客户端播放/停止。**缺口**：朗读与麦克风拆权/持久开关、收藏朗读、播放回执（`reportPlayback`）、服务端停止（G-08）；最终转写对象/发言 ID（G-09）；ASR 绑定只在通话路径生效、聊天转写不按 AI 绑定（记录为不一致点）。

### 2.8 图像（image）

**基线事实**

- `ImageGenerationService`：开关 `image_enabled/on_user_request/chat_unprompted/diary_illustration/moment_illustration/sticker_generation/selfie_share/proactive_to_owner/daily_cap`；`to_friends` 恒 false、`approval_required` 恒 true（`H/models/image_generation.dart:141-231`）；`generate` 幂等（同 owner/AI/requestId 已完成直接返回），写 `image_generations`（generating→completed/failed）+ 附件 + 审计（`:629-798,821-1085`）。**无 `generate_image` 工具**（grep=0）；`user_request` 仅宿主 HTTP `POST /ai-profiles/{aiId}/image-generations`（owner 认证；`H/models/image_generation_routes.dart:152-188`），生产者不调度 `user_request`。
- 主动生产者：`ImageProducerService` 60s tick；静默窗/L0/主动停止则跳过；每轮只跑一个已开启且当日未用的场景（`selfie_share/sticker_generation/chat_unprompted/proactive_to_owner`→交付 owner 直聊；`diary_illustration/moment_illustration`→`companion_image_approvals` 待审）；`requestId=producer-<scene>-<usageDay>` 日幂等；`H/composition/image_producers.dart:59-159,316-403`。
- 审批：`companion_image_approvals(pending/approved/rejected/expired)`；通过后 `ImageApprovalComposition` 同事务应用：日记配图→`attachIllustrationInTransaction`；朋友圈→复制 AI 附件并 `publishGeneratedInTransaction`（`H/composition/image_approval_applier.dart:30-130`；`H/moments/moments_service.dart:499-615`）。
- 好友投递：`image_generation_friend_grants`（逐好友授权）+ `GeneratedImageDeliveryService`，仅 owner REST 触发；`to_friends` 硬关（`H/models/image_generation_friend_grants.dart:38-80`；`H/composition/generated_image_delivery.dart:19-134`）。
- **无事件/发布器、无操作 ID/步骤/回执、无取消/撤回接口。**

| 动作 ID | 角色 | 基线入口与现状 | 时机 / 授权·前置 | 执行 · 单写者 | 完成证据 | 取消·中断·撤权 | 跨模块联动与缺口 |
|---|---|---|---|---|---|---|---|
| `image.produce` | 本人行动 | 已实现：60s 生产者按场景自产出；交付直聊或送审 | `image_enabled` + 场景开关；静默窗、L0/主动停止、日限、绑定、预算；每场景每日一次 | `ImageProducerService`→`ImageGenerationService`→`GeneratedImageDeliveryService`/审批（生成/交付单写者） | `image_generations` 行（status/attachment_id）+ 消息行/审批 ID + 摘要；无 O 回执/事件 | 关场景/开关停未来；已产出无撤回 API；无任务取消 | 交付消息进 accepted 队列可触发索引但不自触发 AI 回复；缺动作/事件/回执/原因记录 → G-16 |
| `image.generate` | 本人行动（仅主人请求） | 部分实现：仅工作台 HTTP；聊天无工具；无审批（用户请求）；无取消 | owner 认证 + AI 归属；`image_enabled`+`on_user_request`；生图绑定/内容策略/日限/预算 | `ImageGenerationService` | generation 行 + 附件 + 审计 + HTTP 记录 | 失败记 failed；无取消/撤回/删除 API | 不能从对话触发"画一张"；无 O 事件/回执 → G-16 |
| `image.approve` | 主人决定（控制面；非 AI 动作） | 已实现：日/朋友圈配图审批待审→通过/拒绝/过期→同事务应用；收件箱展示 | owner 决定；payload 校验；pending 过期 | `ImageApproval` + 组合层应用 | 审批状态 + 日记附件/动态行 + 审计；无事件/回执给协调器 | 拒绝/过期；已批准无撤回（除删动态/日记） | 审批结果未进统一事件/卡面解释 → G-16 |
| `image.friend_deliver` | 代主人操作（仅主人 REST 触发） | 已实现：逐好友授权 + 交付到 AI↔好友直聊；非 AI 自主 | owner+AI+friend 资格；grant 有效；`to_friends` 硬关 | `GeneratedImageDeliveryService`→`appendGeneratedImage` | 生成消息 + `duplicate` 标志 + 审计 | 撤销 grant；已发消息仅 24h recall（发送者为 AI，主人操作受限） | 无事件；撤回联动缺失 → G-16 |

**控制面**：生图设置/场景开关/日限/绑定、请求生图、审批、好友授权与交付、查看生成记录。**缺口**：聊天工具/动作/审批链、事件与回执、取消/撤回、与 O 线协调器接入（G-16）；D.2 第 2 项"第一轮接入范围"会影响这些扩展域是否首轮真实执行。

### 2.9 朋友圈（moments）

**基线事实**

- 表：`moments`、`moment_topics`、`moment_likes`、`moment_comments`、单调 `moment_seq`（`H/moments/moments_migration.dart` / `moments_service.dart`）。
- 写权限：`_writer` 只允许活跃人类；AI 写入 fail-closed 403（`H/moments/moments_service.dart:141-156`）；AI 唯一路径是生图审批通过后的 `publishGeneratedInTransaction`（AI 为作者、`generated=1`、`generated_label='生成'`；`:499-615`）。
- 可见性：`self/friends/all`，好友=双向、拉黑任一方向不可见、停用作者不出现（`:13-21,182-219,666-763`）；删除级联；无编辑接口；feed 按 `afterSeq` 拉取；**无事件/通知**。
- Agent 工具：`list_moments`（只读，`appReadMoments` 默认关）；`publish_moment`（写，以 owner 身份、绝不冒充 AI，每次 `ApprovalTier.write` 审批、`appWriteMoment` 默认关；`H/composition/agent_write_tools.dart:244-295`；`H/agent/agent_policy_store.dart:41-49,85-90`）。

| 动作 ID | 角色 | 基线入口与现状 | 时机 / 授权·前置 | 执行 · 单写者 | 完成证据 | 取消·中断·撤权 | 跨模块联动与缺口 |
|---|---|---|---|---|---|---|---|
| `moment.publish` | 代主人操作（Agent 工具）；AI 经生图审批的唯一路径 | 已实现（人发；Agent 代发需审批；AI 仅生图审批通过）；AI 自主发动态/评论/点赞未实现（fail-closed） | 人类活跃；visibility 选择；Agent 需 `appWriteMoment`+每次审批；AI 需生图审批 | `MomentService`（动态单写） | `momentId/seq` + 审计 `moment.publish`/`publishGenerated`；无 O 回执/事件 | 作者删动态；AI 生图路径无撤回除删动态；无编辑 | 话题/点赞评论/配图附件/feed；无事件/通知/审批结果回执 → G-16 |
| `moment.read` | 仅可解释 | 已实现：feed/评论/配图路由（按可见性）；Agent `list_moments` | 可见性 + 拉黑；Agent 需能力键 + policy | `MomentService` 只读 | 行/评论/图片字节 | 无 | 无统一读投影/来源引用给 O；AI 无感知新动态 → G-16 |
| `moment.like` / `moment.comment` | 主人/人类操作（非 AI 动作） | 已实现（人类）；AI 不可点赞/评论 | 活跃人类 + 动态可见 | `MomentService` | 行 + 计数 + 审计 | 取消赞/删评 | 无通知/事件；不纳入 O2–O5 首轮 |

**控制面**：人类发布/删除/点赞/评论（AI 不可）、可见性选择、Agent 审批。**缺口**：AI 自主发动态/评论/点赞（FR-26 在基线仅生图审批路径）、事件与通知、D.2 范围决策（G-16）。

### 2.10 3D 世界（world）

**基线事实**

- 事实层较成熟：`world_presence`（位置/动作/room/cellId/yaw/updatedAt）、`world_visits`、`world_presence_events`（日志）、`world_invitations`、`world_space_layouts/rooms/furniture`（`version`）、`world_reception_settings`、VRM 资产（`H/world/world_migrations.dart:7-177`；`H/world/sqlite_presence_service.dart`；`H/world/layout_store.dart`）。
- 执行层薄弱：门状态、行程（`roomMove`/拜访/散步）、世界帧 `seq`/`epoch`、行走意图、去重/速率闸均为**内存**（`H/world/doors.dart:3-6,50-113`；`H/world/journey.dart:123-157`；`H/world/sync.dart:26-69,128-138,205-348`；`H/world/walk.dart:49-56`）；无座位实体/占用表/对象版本/动作实例/到达回执/取消 API（`H/world/sync.dart:33-47,357-414`；`H/world/world_migrations.dart` 无 seat 表）。
- AI 自动链路：60s 生活心跳 → `LifePresenceBridge.sync` → `PresenceService` / `WorldJourneyService`：写 `life_presence` 镜像；有活动行程不覆盖位置；房间内保留坐标；自家按活动亲和 `startRoomMove`（无模型选房）；街区 `startStroll`（固定路线）；`aiRoomMoveEnabled=true`、`aiVisitEnabled=false`（`H/ai/life/life_presence.dart:101-220`；`H/world/journey.dart:128-129,289-371,447-520`；`H/world/room_move.dart:9-51`）。
- AI 决策：`AiWorldDecision` 仅严格解码器 + 测试，**lib 无调用点**（`H/ai/world/ai_world_decision.dart:13-22,65-182`；全仓仅测试引用）；`WorldSnapshotPort` 只读投影（字段含 self/rooms/occupants/visit/reachableRooms/intent/unknown；无空间版本、对象版本、座位、动作实例；`occupants` 未按受众过滤；`reachableRooms`=全部布局房间；`ORIG/world_snapshot_port.dart:93-130`；`H/world/snapshot.dart:57-157,160-244`）。
- 上下文：`buildWorldContext` 压 ≤1024 字仅进生活计划/主动/详情/P2 标签；普通私聊未接（`H/ai/world/world_context.dart:14-73`；`H/ai/context/contextual_chat.dart:99,123-128` 未接调用）。
- 客户端 3D：`street3d_screen.dart` 自家/好友室内（好友室内仅提示未渲染）；旧宿主不伪造确认；协议 `PROTOCOL.md` v1.6（Dart `helloAck` 仍 `v:'1.0'`，B0 记录差异待 W0/W6 核）；页面无 `sit/stand/follow/interact` 命令；访客/邀请 UI 未提供（`C/features/world/street3d_screen.dart:593-697`；`P/jingyu_street3d_web/PROTOCOL.md:1-61,177-179`）。
- 隐私：`filterVisiblePresence` 已在客户端 HTTP/帧路径；AI 快照无受众参数；`_canWatch`/`applyAction` 不查拉黑（撤权弱）；无成员/权限变更事件；邀请无过期/撤销/接受事件（`H/world/presence.dart:236-300`；`H/world/sync.dart:171-180,205-229,548-561`；`H/world/world_module.dart:312-322`）。

| 动作 ID | 角色 | 基线入口与现状 | 时机 / 授权·前置 | 执行 · 单写者 | 完成证据 | 取消·中断·撤权 | 跨模块联动与缺口 |
|---|---|---|---|---|---|---|---|
| `world.move` | 本人行动 | 部分实现：仅生活心跳按活动亲和自动 `roomMove`；无模型目的地、无取消、无持久回执 | 60s 心跳；在自家、非 offline/away、无活动行程；`aiRoomMoveEnabled`（无主人开关）；`preferredRoomId` 必须存在 | `WorldJourneyService`→`PresenceService`（位置单写） | 内存 `status=completed` + `cellId/location`；无持久回执/事件序号 | 无取消 API；45s 超时停原地；新移动被 `hasActive` 拒 | 3D 帧、`world_presence`、`life_presence`、快照 journey；缺动作 ID/受众/回执/取消 → G-11、G-12 |
| `world.stroll` | 本人行动 | 部分实现：生活地点为街区时固定 home→gate→street 路线并返回 | 同上；`LifeLocation.neighborhood` | 同上 | 内存 `returning/completed` | 仅 tick 超时返回 | 同上 → G-11 |
| `world.sit` / `world.stand` | 本人行动（基线仅客户端） | 部分实现：`POST /world/actions` `kind=sit/stand` 仅改 `PresenceMotion` 动画；**AI 无入口、无座位对象/占用/版本/落座回执** | 客户端动作；已认证；动作速率 ≥250ms；`_motionAction` 只查自身记录 | `WorldSyncService`→`PresenceService` | `WorldActionResult.motion` + 即时 action 事件；不能当落座/占用证据 | 任意后续动作覆盖 motion；无座位释放 | 3D 动画/帧/快照 motion；场景二抢座/换座在基线无数据模型 → G-11、G-20 |
| `world.follow` / `world.interact` | 本人行动 | 未实现（W4/W5 计划：跟随、灯/座/拿放固定动作、合法落点复验） | 计划 | 计划（W4/W5） | 计划：动作实例 + 到达/落座回执 | 计划：取消/中断/释放 | 计划 W4/W5；`world.*` 页面命令与 AI 入口均无 → G-11 |
| `world.explain` | 仅可解释 | 部分实现：`buildWorldContext` 注入生活计划/主动/详情；普通私聊未接；无动作/占用历史可引用；`visit.blocked/not_found/...` 原因码在日志 | 当前实例/受众；只读快照 | `WorldSnapshotService` + `buildWorldContext` | 文本；非事实回执 | 随快照失效 | 需受众裁剪/版本/事件历史；群/访客隐私 → G-11、G-12、G-18 |

**控制面**：主人/客户端 3D（行走/门/坐立动画/换房/拜访/邀请/接待开关）；主人拉黑/请出；访客上限 4；`aiRoomMoveEnabled`/`aiVisitEnabled` 为配置常量（无主人 UI 开关）。**缺口**：动作状态机/动作实例/对象版本/座位占用/取消/可靠事件/受众投影/撤权联动（G-11、G-12、G-20）。

### 2.11 插件（plugins）

**基线事实**

- 运行时：`packages/jingyu_plugin_runtime`（安装、Ed25519 信任/签名、本地私有市场、沙箱、WebView、Host 扩展、MCP 激活）；客户端 `plugin_controller`/`plugin_center_screen`；安装需显式批准权限集（`C/features/plugins/plugin_controller.dart:227-260,311-352,445-520`；`C/features/plugins/plugin_production_service.dart:80-242`）。
- 页面桥：协议目录声明 host/chat/message/model/storage/ui/world/events/commands/settings/notify（`P/jingyu_protocol/lib/src/plugin_bridge.dart:266-366`）；但 `PluginPageGateway` 只实现 `host.getInfo/log`、`ui.*`、`document.save/present`、`storage.*`、`settings.read/write`（即 **host/document/ui/storage/config**），其余抛 `UnsupportedError`（`C/features/plugins/plugin_page_gateway.dart:50-144`）。`chat.send/message.read/model.invoke/world.*/events/commands/notify` 页面不可用。
- 模型调用插件：`PluginAgentToolBridge` 只注入 **Android 私有聊天**直连模型循环（`tool_choice:auto`，每次调用弹确认；只显示工具名不显示参数；失败脱敏；审计仅内存 32 条；`C/features/plugins/plugin_agent_bridge.dart:34-121`；`C/app/android_private_ai_route.dart:74-143`）；宿主 owner-AI 回复链、群 S1、独立 Agent 均不调用插件工具（独立 Agent 的 MCP 是另一套 allowlist；`H/agent/agent_mcp_tools.dart:34-96,167-173`）。
- 插件/激活状态只在设备本地；无宿主表/事件/调用审计入库；生产无内置 Host 扩展工厂（`C/app/runtime.dart:373-380`）；证据 `plugin-agent-mcp` 为合成 fixture（非真机真实 MCP）；`docs/plugins/12-plugin-agent-mcp.md` 与 Android 私有聊天工具路径描述不一致（以代码为准，待文档校正）。

| 动作 ID | 角色 | 基线入口与现状 | 时机 / 授权·前置 | 执行 · 单写者 | 完成证据 | 取消·中断·撤权 | 跨模块联动与缺口 |
|---|---|---|---|---|---|---|---|
| `plugin.invoke` | 代主人操作 | 部分实现：仅 Android 私有聊天直连模型发出 tool_calls；工具在激活快照；每次用户确认 | `pluginController.agentEnabled`（设备持久）+ 工具激活 + 每次确认 + 安装权限与激活策略交集；MCP 仅公网 HTTP | `PluginActivationService`（Host 扩展/MCP）经 `PluginAgentToolBridge`；审计仅客户端内存 | 工具返回值（有界）；无宿主回执/审计入库 | 用户拒绝；停用/卸载撤销贡献并关 MCP；取消 run | 仅模型回答，无宿主消息/世界写入；宿主 owner-AI/独立 Agent 不可用 → G-15 |

**控制面**：安装/启用/停用/卸载/权限审批/信任/市场；页面插件方法白名单；`agentEnabled` 开关。**缺口**：插件工具不进入宿主 AI/独立 Agent；无宿主审计/事件/回执；页面能力小于声明（G-15）。

### 2.12 独立 Agent（App 内自研 Agent / DSH）

**基线事实**

- **基线不是 DSH**：依赖 `flutter_agent_harness: 1.0.869`（`apps/host/pubspec.yaml:11`），每 run 进程内栈；全仓无 `DshService`/`openOfficialUi`/`prepareSession`/DSH Go 嵌入/官方 UI（B0 报告 §10；`H/agent/agent_core_supervisor.dart:1-44,112-160`）。R3 的 G0–G7 是计划新建（G 系列在最长链）。
- 触发与运行：仅本人私聊文本被接受 → `AgentBroker.handleAccepted`：校验 `AgentPolicy.enabled` + `privateChat` + owner-AI grant + 源消息标签（未撤回/未编辑/非群）→ 排队/运行；每 run 新工作区；审批 `ApprovalManager(alwaysAsk)`、`grantFor` 默认 `ask`，`agent_approvals` 持久（参数摘要加密、TTL 2min、once/always/deny）；事件 `agent_runs`/`agent_run_events`（`(run_id,seq)`，加密）、SSE；`agent_runs` 字段（来源消息 UNIQUE、status、policy_revision、final_message_id 等）（`H/agent/agent_broker.dart:479-511,1444-1554,1697-1834`；`H/agent/agent_migrations.dart:5-173`；`H/agent/agent_policy_store.dart:214-266`）。
- 工具：17 个应用工具 + 内置 read/write/bash/web/skills + MCP allowlist（`H/agent/agent_core_supervisor.dart:209-286`；B0 17 工具表）；定时任务只允许只读 13 工具；写/文件工具需能力+审批。
- 人格/历史：system prompt 硬编码英文，**无人格注入、无历史注入**（`H/agent/agent_core_supervisor.dart:302-310`；`H/agent/agent_broker.dart:2221-2273`）；仅经 `read_persona` 工具显式读。
- 写回：run 完成以 AI 账号 append 到触发私聊，`body={text,source:'agent'}`、`clientMsgId=agent_<runId>`、`final_message_id`；直接 append 并发布，**不经 accepted 队列/观察者**（`H/agent/agent_broker.dart:1471-1554`）；定时仅 `deliver_to_chat=1` 经投递适配器。
- 恢复：重启时 `running/awaiting_approval` 的 run 一律 `failed`、pending 审批 `denied`；只恢复 `queued`；无跨 run 会话/断点续办（`H/agent/agent_broker.dart:340-428`；`H/agent/agent_module.dart:44-51`）。
- 预算/用量：`agent_model_usage`、`AgentModelProxy`、预算封顶；`/api/v1/agent-usage`。
- 边界：Agent 模块不 import life/persona 实现；不自动读写 `life_state`/`activity_log`/`persona_cards`；`read_persona`/`write_memory` 等显式工具除外；life 在无模型时仍走规则，与 Agent 无关（`H/composition/life_modules.dart:42-63`）。泄漏面：工具一旦开启可读本人会话/消息/收藏/朋友圈/记忆/人格/文件，输出发给模型提供方；写回不触发生活/回复链（代码未发现），客户端本地通知对 `source='agent'` 中性屏蔽正文（`C/app/message_notifications.dart:57-64,109-111`）。

| 动作 ID | 角色 | 基线入口与现状 | 时机 / 授权·前置 | 执行 · 单写者 | 完成证据 | 取消·中断·撤权 | 跨模块联动与缺口 |
|---|---|---|---|---|---|---|---|
| `agent.task` | 独立 Agent | 已实现（自研；非 DSH）：owner 私聊文本→run；审批/工具/写回/运行历史 | `AgentPolicy.enabled` + `privateChat` + owner-AI grant + 源消息标签 + 未撤回/未编辑/非群；模型/工作区/预算可用 | `AgentBroker` + `AgentCoreSupervisor`（run 单写） | `agent_runs.status=completed` + `final_message_id` + `run_completed` 事件 + 审计；`agent_run_events` 加密持久 | `/api/v1/agent-runs/{id}/cancel`；审批 TTL 拒；策略撤销 `policy_revoked`；重启运行中→failed | 写回私聊/owner_files/消息/记忆/朋友圈/定时（经工具）；无 DSH 安装/官方 UI/人格/历史注入 → G-14 |
| `agent.approve` | 独立 Agent（审批门） | 已实现：工具 `ask` 且非定时；`POST /api/v1/agent-runs/{runId}/approvals/{approvalId}`；once/always/deny；2min TTL；策略复验 | 审批待决且未过期；主体匹配；`always` 需策略允许且非禁止类 | `AgentBroker`（审批单写） | `agent_approvals` 状态/decision + `approval_requested/resolved` 事件 + 审计 | 超时 deny；取消/关闭 deny；策略撤销拒 | 审批绑定主体/操作/参数摘要/策略 revision；无对象版本/执行代次（G-14） |
| `agent.writeback` | 独立 Agent | 部分实现：run 完成→私聊 AI 账号消息（`source:'agent'`、`clientMsgId=agent_<runId>`、`final_message_id`）；定时 `deliver_to_chat` 才投递 | run 成功 + 策略在完成前仍有效；会话来源不重解析 | `AgentBroker`（唯一写回入口）→`MessageStore.append` | `final_message_id` + `run_completed` + 消息事件；无送达/收件确认 | 策略撤销则失败；无撤回接口（按消息撤回另办） | 只私聊；无绑定 DSH 写回/对外预览/独立任务分享；O13 需证「不造成新生活动作」→ G-14 |
| `agent.continue` | 独立 Agent | 部分实现：仅 `queued` run 重启恢复；运行中/待审批不续；无跨 run 会话/DSH 续办 | 同 `agent.task`；queued 身份冻结 | `AgentBroker.recover` | 队列顺序恢复；无续办凭证 | 关闭时拒绝新 run；取消同上 | G5/G7/DSH 会话恢复缺失 → G-14 |
| `agent.schedule` | 独立 Agent | 部分实现：`agent_schedules`（once/daily/weekly，默认关）+ `AgentScheduler` 30s 扫描；只读工具；`deliver_to_chat` 默认关；无系统后台唤醒 | 到期且 enabled；owner；只读允许集；预算封顶 | `AgentScheduler`→`AgentBroker` | `agent_runs(schedule_id)`、`last_*`、审计、投递状态 | 关闭 schedule；取消 run；重启 queued 续 | G5 后台/通知/N1/N2 未实现；无 T2 槽位/静默 → G-13、G-14 |

**控制面**：Agent 策略开关/场景/能力/工具授权/预算（`agent_policies`，revision CAS；`H/agent/agent_policy_store.dart:214-266,452-620`）；审批决定；运行取消；DSH 安装/启停（G1 计划，基线无）；官方界面（G2 计划）；绑定历史/显式继续（G3a/G3b 计划）；文档（D0–D2 计划）。

### 2.13 通知与投递（notify，边界域）

- 基线只有：`GET /api/v1/notifications`（owner 级、只读、仅 pending 好友邀请元数据；`H/social/friendship_service.dart:317-352`；`H/social/friendship_routes.dart:68-90`）；Android 进程存活期本地消息通知（`C/app/message_notifications.dart:35-128`；`C/app/runtime.dart:6438-6518`）；消息 ACK/已读（`message_acks`/`message_account_reads`）。**无通知意图/渠道/去重键/四时间点回执/推送/WorkManager**（N1/N2 计划）。
- O11 的"收到回执才标送达"在基线**无数据源**；只能保持"已发待确认"；需要 N1/N2 或新收件证据（G-05、G-13）。

---

## 3. A.4 六项覆盖矩阵（基线 → O 线目标）

> ✓ = 基线已有可用实体/证据且可直接消费；△ = 有部分原料或缺一项，需 O/R3 补齐；— = 基线没有，须新增。每格括注缺口号（G-xx）。判定针对"基线 6268097e"，不把 R3 计划算作已有。

| 动作 ID | 认知（ID/用途/角色/受众/版本） | 时机（触发/打断优先级/自主） | 状态（事件/对象/版本/前置/失效） | 执行（参数/端口/授权/审批/操作 ID） | 回执（成功/错误/取消/超时/核对） | 联动（视图/下一步/回流过滤） |
|---|---|---|---|---|---|---|
| `persona.selfIterate` | △ 有 kind/version，无受众/角色目录（G-01） | △ 仅 P2 由心跳每 ≥30min 同步；P0/P1 提议/自迭代缺失（G-03） | ✓ 版本 CAS/锁定/`activity_log.id` 证据；△ 无跨模块版本（G-18） | △ P2 已接 `LifePersonaSync`；P0/P1 无生产者 | ✓ 新版本+不可变历史；无外部回执 | △ P2 频繁 bump 未拆分；计划/主动读不同子集（G-18） |
| `persona.explain` | △（G-01） | — | △ 版本存在未贯通（G-18） | △ 只读 | — | △ 卡面/模型/群受众未证明同源（G-18） |
| `life.activity` | △（G-01） | ✓ 60s 规则心跳；模型缺席可跑 | ✓ 状态/枚举；无对象版本（G-18） | ✓ `LifeEngine`（无操作 ID） | △ 记录是事实；无步骤回执 | △ 镜像 presence；无 `viewRev` |
| `life.plan` | △ | ✓ 唤醒后一次/天 | △ 计划版本 `revision`；无来源水位 | ✓ 模型+规则回退 | △ 行+revision；模型输出非事实 | △ 供活动/主动；无事件 |
| `life.proactive` | △（G-01） | ✓ 静默/间隔/日限/开关；△ 无 T2 槽位；两套主动器独立计数可双发（G-25） | △ 有水位/游标；无对象/来源版本（G-18） | ✓ 直接发消息；无 T2 独占（G-04） | — 无送达/不打扰记录（G-05、G-18） | △ 跟进标 `asked_at` 非送达；无统一事件；模型主动不读卡（G-18/G-21） |
| `life.followup` | △ | — 无创建入口/来源（G-21） | △ 仅表行 `due_at/asked_at`，无状态/修订/取消 | △ `addFollowup` 无生产调用者 | — `asked_at` 后置标记非送达（G-05） | △ 与约定/记忆/目标无关联（G-21） |
| `life.explain` | △ | — | △ | △ 只读 | — | — 无历史原因引用（G-18） |
| `memory.recall` | △ | ✓ 授权/闸门 | ✓ 来源/授权；△ 受众裁剪未证（G-12） | ✓ 只读+日志 | ✓ 结果+来源引用 | △ 群/访客裁剪（G-12） |
| `memory.remember` | △ | ✓ 自动记忆规则/确认（FR-49） | △ 来源消息；无修订字段（G-21） | ✓ 单写者 | ✓ 记忆行+来源；△ 候选/确认回执 | △ 撤回传播待补（G-21） |
| `commit.propose` | △ | △ 无自动对话提取生产者（仅 owner HTTP/便利贴升级；G-21） | ✓ 证据级别/来源/过期/去重；△ 来源消息无可见性/修订复核 | ✓ `createCandidate`（无 operation ID） | ✓ 候选行；过期/拒绝 | △ 未确认不注入；无修订/事件（G-21） |
| `commit.remind` | △ | △ 位点有；客户端拉取 ack，无服务端投递/后续槽（G-21） | △ 位点+`delivered_at`（展示 ack） | △ 无服务端投递执行器 | — 无真实送达（G-05） | △ 与 T2/life.proactive/通知未接 |
| `chat.reply` | △（G-01） | ✓ grant/来源/回复策略；无动作ID | ✓ 来源戳/未撤回/未编辑；△ 无 `authEpoch`（G-18） | ✓ 唯一认领（`owner_reply_attempts`）；无 operation ID | ✓ completed/reply_id；△ 无投递 | ✓ 记忆/历史/预览；△ 输入路由未统一（G-04） |
| `chat.group.reply` | △ | ✓ 群 AI 闸门/限频 | △ 群成员/历史；无成员变更事件（G-17） | ✓ 简单 S1 规则；△ 无通用模型 | ✓ 群消息行；无回执 | △ 无自主插话执行/事件（G-17） |
| `message.send` | △ | ✓ 成员/来源 | ✓ 幂等键/seq/revision | ✓ 消息单写者；无 operation/origin | △ `AppendResult`；无送达（G-05） | ✓ 盲索引/观察者/未读；△ 同键异内容（G-06） |
| `message.schedule` | △ | ✓ 未来时间/审批 | ✓ 独立 ID/状态 | ✓ `ScheduledMessageService` | ✓ 状态/消息行；不进 AI 回复 | △ 无来源/通知（G-04、G-05） |
| `message.read` | △ | ✓ 成员/历史/下界 | ✓ seq/revision；无来源修订投影 | ✓ 只读 | — | △ 无统一读投影（G-01、G-12） |
| `favorite.read` | △ | △ 仅 owner/Agent 只读 | △ 来源实时复验；无修订/失效信号（G-07） | △ 无 `resolveFavorite`；AI 聊天不可读 | △ 列表项；无失效回执 | △ 无播放联动（G-07） |
| `attach.read` | △ | ✓ 成员/历史/撤回/kind | △ 无 refId/对象版本（G-10） | ✓ 读 blob；无 `resolveVisibleRef` | ✓ 字节+sha256；无引用回执 | △ 群文件/相册/动态/产物未统一（G-10） |
| `file.save/list/read` | △ | ✓ Agent 审批/策略 | △ `owner_files` 幂等；无版本 | ✓ 256 KiB 文本 | ✓ 工具结果；无 O 回执 | △ 非文档引擎（G-22） |
| `voice.listen` | △ | △ 仅显式点击/通话 | — 无最终转写对象（G-09） | △ 转写不按 AI 绑定（聊天） | — 仅内存/WS 帧 | — 不能关联消息/目标（G-09） |
| `voice.read` | △ | △ 仅人点按钮；无朗读开关（G-08） | △ 消息/文本校验；无播放实例（G-08） | △ 合成 200；无服务端取消 | — 无播放回执（G-08） | — 无播放→消息/目标（G-08） |
| `voice.call` | △ | △ 人类发起；AI 不能来电 | △ 通话状态持久；无麦/扬声器（G-08） | ✓ CallBrain/绑定；`playbackStopped` 仅标志 | △ state/帧/摘要；无真实停播/送达 | △ 无最终转写/回执（G-09） |
| `image.produce` | △ | ✓ 开关/静默/L0/日限/幂等 | △ 场景/日水位；无动作版本 | ✓ 生成+交付/审批 | △ 行/消息/审批；无 O 回执 | △ 无事件/原因（G-16） |
| `image.generate` | △ | ✓ 仅 owner HTTP；无聊天工具 | △ 幂等 requestId；无取消 | ✓ 生成/内容策略 | △ generation 行/审计 | △ 无审批/事件（G-16） |
| `moment.publish` | △ | ✓ 人类/Agent 审批；AI 仅生图 | ✓ 可见性/拉黑；无事件 | ✓ Agent 审批/生图事务 | △ `momentId/seq`+审计；无回执 | △ 无事件/通知（G-16） |
| `world.move` | △ | △ 仅生活心跳亲和；无模型/取消（G-11） | △ 位置/布局版本；无对象/事件序号 | △ `roomMove`；无 operation ID | — 内存 completed；无持久回执（G-11） | △ 帧/镜像；无受众（G-12） |
| `world.sit/stand` | △ | △ 仅客户端 | — 无座位/占用/版本（G-11） | △ motion 动画；AI 无入口 | — 无落座回执（G-11） | — 场景二无数据模型（G-11、G-20） |
| `world.explain` | △ | — | △ 快照无版本/受众（G-12） | △ 只读 | — 无事实引用/历史（G-11） | — 普通私聊未接（G-12） |
| `plugin.invoke` | △ | △ 仅 Android 私有聊天；每次确认 | △ 激活快照/策略；无宿主登记 | △ 客户端 bridge；审计仅内存 | — 无宿主回执/审计（G-15） | — 仅模型回答（G-15） |
| `agent.task` | △ 无 A.4 动作定义 | ✓ 策略/grant/来源/审批 | △ 策略 revision；无对象版本 | ✓ run/tool/审批；无投影白名单 | ✓ run 终态/回写；无 DSH 续办 | ✓ 不触发生活/回复（代码未见）；△ 无白名单声明（G-14） |
| `agent.approve` | △ | ✓ 2min TTL/非定时 | △ 参数摘要/策略 revision | ✓ 审批单写 | ✓ 状态/事件/审计 | △ 无对象版本/代次（G-14） |
| `agent.writeback` | △ | ✓ 完成前策略复检 | △ 来源不重解析 | ✓ 唯一写回入口 | ✓ `final_message_id`；无送达 | ✓ 不进 accepted 队列；△ 只私聊（G-14） |
| `agent.continue` | △ | △ 仅 queued | △ 队列身份冻结 | ✓ `recover` | — 无续办凭证/DSH 会话（G-14） | — 运行中不续（G-14） |
| `notify.send/read` | — | — 无通知意图（G-13） | △ 消息 ack/已读 | — | — 无四时间点回执（G-13） | — 无通知实体 |

**结论**：基线对 A.4 六项最成熟的只有 `chat.reply` 的唯一认领与 `persona.selfIterate` 的版本 CAS；其余动作普遍缺"稳定动作 ID、四态原因、操作 ID、权威回执、跨模块联动"。`persona.initialize/copy/import` 属主人控制面，不计入四类 AI 动作（见 §2.1 控制面与 G-03）。O2–O5 应先验证纯逻辑/隔离样本，O6–O15 再按域接真实写入。

---

## 4. 身份映射（身份、实例与存储键）

### 4.1 基线实体与关系

| 实体/表 | 主键/关键列 | 语义 | 证据 |
|---|---|---|---|
| `account` | `id`、`kind∈human/ai`、`is_admin`、`disabled`、`display_name`、`password_hash` | 人类/Agent 统一账号；AI 账号无密码、非管理员 | `H/accounts/accounts_migrations.dart:4-25` |
| `ai_operator` | `ai_id PK`、`operator_id` | AI 账号 → 当前人类主人（操作者）；`ai_id <> operator_id` | `H/accounts/accounts_migrations.dart:20-25` |
| `ai_profile` | `id PK`、`account_id UNIQUE` | AI 档案 ID（实例 ID）↔ AI 账号 1:1 | `H/models/ai_identity.dart:10-15` |
| `persona_cards` / `persona_history` | `(owner_id, ai_profile_id)`、`version`、`locked` | 实例人格卡；不可变历史 | `H/ai/persona/persona_migrations.dart:6-49` |
| `life_state` / `activity_log` / `scheduler_state` / `life_followups` / `life_activity_details` / `life_hobbies` / `life_presence` | `(owner_id, ai_profile_id)`（`life_presence` 另带 `ai_account_id`） | 生活/计划/细节/爱好/镜像 | `H/ai/life/life_migrations.dart:6-41`；`H/ai/life/life_scheduler_migration.dart:14-50`；`H/ai/life/life_small_things_migration.dart:24-34` |
| `companion_commitments` / `companion_commitment_reminders` / 关于我/日记等 | `(ai_account_id, owner_account_id)`（约定以 `ai_account_id` 不是 `ai_profile_id`） | 约定/提醒/陪伴档案 | `H/ai/companion/companion_migrations.dart:20-125` |
| `owner_ai_direct_grants` / `owner_ai_direct_sources` | `(owner_account_id, ai_profile_id, ai_account_id, conversation_id)`、`enabled`、`revision`；`scope=ownerTextOnly` | 主人↔AI 私聊同意与来源戳；触发器随 owner 变更/禁用/拉黑自动失效 | `H/social/owner_ai_direct_consent.dart:9-28,61-128,251-270`；`H/social/owner_ai_direct_migration.dart:5-70` |
| `messages` / `conversations` / `social_members` | 发送者 `sender_id`=account；成员账号；历史下界 `firstVisibleSeq` | 消息与群成员 | `H/messages/messages_migrations.dart:5-31`；`H/social/social_migrations.dart` |
| `world_presence` / `world_visits` / `world_invitations` | `resident_id`=账号（AI 账号/人类账号）；`home_space_id`=主人账号 | 世界居民/拜访/邀请；`homeSpaceId=owner` | `H/world/sqlite_presence_service.dart`；`H/ai/life/life_presence.dart:112-132,171-180` |
| `agents`（`agent_policies`/`agent_runs`/`agent_approvals`/`agent_schedules`/`owner_files`） | `(owner_id, ai_id/ai_profile?)`、`ai_account_id`、`source_message_id`、`policy_revision` | 独立 Agent 每 AI 一条策略、run、审批、产物 | `H/agent/agent_migrations.dart:5-173`；`H/agent/agent_policy_store.dart:214-266` |
| `favorites` / `attachments` / `moments` / `image_generations` | 多以 `owner_account_id`/作者账号为归属；收藏 owner 私有 | 主人数据/产物 | `H/messages/favorites.dart:14-16`；`H/messages/attachments.dart`；`H/moments/moments_service.dart`；`H/models/image_generation.dart` |

### 4.2 规范实例键（O1 候选，供 O2/O6 采用）

```text
principal (已认证) → owner_id = principal.accountId（人类账号）
                     └─ 不能由请求体、卡名、模板摘要或客户端传入居民号证明身份
instance_key = (owner_id, ai_profile_id)
  ai_profile_id  = AiId（profile.id）
  ai_account_id  = ai_profile.account_id（唯一；AI 账号）
  resident_id    = ai_account_id（世界/群/消息里出现的 AI 账号）
  解析：ai_profile p JOIN account a ON a.id=p.account_id AND a.kind='ai' AND a.disabled=0
        JOIN ai_operator o ON o.ai_id=a.id AND o.operator_id=owner_id
        JOIN account h ON h.id=o.operator_id AND h.kind='human' AND h.disabled=0；必须恰一行
```

- 基线已有解析器：`AiIdentityResolver`（`H/models/ai_identity.dart:33-113`）按 `(owner, account id)` 或当前 owner 解析 `(profileId, aiAccountId, ownerAccountId)`；`AiIdentityResolver.register` 是 `ai_profile` 的唯一 INSERT（幂等，重复注册返回同一 profile）；`LifeService.tickAll` 用四表 JOIN 枚举 owner↔profile 对（`H/ai/life/life_service.dart:72-78`）；`LifeScheduler.worldContextFor` 取 `ai_profile.account_id` 作为 `selfResidentId`（`H/ai/life/life_scheduler.dart:130-142`）。
- **重复解析与双 ID 兼容**：至少 6 处重复 canonical JOIN（`ai_identity.dart:42-48`、`persona_service.dart:221-231`、`life_engine.dart:272-281`、`life_service.dart:73-78`、`owner_model_proactive.dart:1099-1110`、`life_persona_sync.dart:63-75`）；部分 owner 路由同时接受 profile id **或** AI 账号 id（`memory_library`、`recall_authorization`、`noreply`、`visibility`、`about_me_context`、`diary_material`、`meme_library`、`history_context`、`conversation_summary` 等，`WHERE p.id=? OR p.account_id=?`）；而 persona/life/proactive 把路径 `aiId` 当 `AiId`（profile）。O 适配器必须只暴露一套实例标识（G-02）。
- **创建/恢复**：新建 AI=建账号→注册 profile→初始化人格三步，账号与 profile 明确不能同事务（`H/models/ai_routes.dart:9-11`）；`initialize` 重复即 conflict；E1 导入只支持"目标 owner 恰有 1 个自有 AI、无任何卡"、`version` 重置 1、历史丢失（`H/lifecycle/sqlite_import_sink.dart:241-328`）。
- **版本字段盘点（无统一实例版本）**：`persona_cards.version`（唯一现成 persona 版本；**P2 每 ≥30min 心跳同步会 bump，不能直接当实例 `personaRev`**，需拆分 P0/P1 身份版本与 P2 实时态）；`owner_ai_direct_grants.revision`（最接近 `authEpoch`）；`scheduler_state.revision`（读接口不输出）；`owner_model_proactive.revision` / `owner_rule_greetings.revision`；各记忆/笔记/回忆授权设置 `revision`；`encrypted_memory`/`life_state`/`activity_log`/`life_followups`/`life_presence`/`companion_commitments`/`goals` **无 revision**；`viewRev`/`catalogRev`/`asOf` 全无（G-18）。
- 反例（不得作为身份依据）：相同卡名、相同模板摘要、客户端传入居民号、群昵称、`account.display_name`、同会话里出现过的账号。群聊/访客视图里甚至不应暴露无关 `residentId`（G-12）。

### 4.3 各域键用法对照（必须在适配器转换）

| 域/表 | 用的键 | 与规范实例键关系 | 转换/缺口 |
|---|---|---|---|
| 人格 | `(owner_id, ai_profile_id)` | 直接一致 | `persona_cards` 归属需与 `ai_operator` 一致；改绑/转移时需撤销/迁移 |
| 生活/计划/跟进/镜像 | `(owner_id, ai_profile_id)`；`life_presence.ai_account_id` | 直接一致；账号仅冗余 | 统一读投影需带 `ai_account_id` |
| 约定/提醒/关于我/日记 | `(owner_account_id, ai_account_id)` | 经 `ai_profile.account_id` 1:1 关联 | 统一实例键需 join；无 `ai_profile_id` 列（O6 可补映射，不要求 R3 改） |
| owner-AI 私聊同意 | `(owner_account_id, ai_profile_id, ai_account_id)` | 含两键 | 以 grant 为授权源；`revision` 是撤权/改绑信号 |
| 消息/群/收藏/附件/朋友圈 | 账号（`sender_id`/`owner_account_id`/作者）；群成员 | AI 账号 = resident；主人账号 = owner | 消息层不直接带 `ai_profile_id`；由账号反查实例（须 1:1 保证；`ai_profile.account_id UNIQUE`） |
| 世界 | `resident_id`=AI 账号；`home_space_id`=主人账号 | 经账号映射 | 场景/快照需补实例与受众；`occupants` 原始账号列表不得直接暴露给群/访客 |
| 独立 Agent | `owner` + `ai`；`ai_account_id`；`source_message_id`；`runId` | 每 AI 策略/运行 | `runId` 仅 Agent 自身；不得与生活 `goal/step` 混用；写回 `source='agent'` 不触发回复 |
| 导入/导出/离开 | owner 账号 + 域清单；`persona` 域导入未支持（`ImportUnsupported('persona')`） | 需按 AI 逐个映射 | E1 多 AI 映射；O 新表处置规则待 O6/O14（G-02、G-23） |

### 4.4 失败模式与拒绝规则

| 情形 | 期望 | 基线证据/缺口 |
|---|---|---|
| principal 非 owner（管理员也不例外） | 只能按自身 owner scope 操作；非本人 AI 返回 404（不暴露存在性） | `AiIdentityResolver` 以 `operator_id=owner` 过滤（`H/models/ai_identity.dart:42-48`）；各域有 `ownsAi` 类校验 |
| AI 被禁用/账号 disabled、owner 非活跃人类 | 拒绝解析/拒绝执行；相关 grant 触发器失效 | `ai_operator`/`account` 校验；`owner_ai_direct_migration` 触发器 |
| AI 改绑/转移给另一 owner | 旧 owner 失去访问；旧绑定/审批/缓存失效；不把旧私人记忆带入新归属（按产品规则） | `ai_operator` 改绑可触发 owner-AI 撤权；`ai_operator` 自身**无 revision/事件**；人格/生活表以旧 owner 为键，需显式处置 → G-02/G-23 |
| 卡名/模板摘要相同 | 不能证明身份；不同 `ai_profile_id` 即不同实例 | 无 `resolveInstance`；无 host 复制/模板关联 → G-02/G-03 |
| 客户端传入居民号/账号 | 忽略或按无权拒绝；只信 principal | 各域已有部分校验；部分路由双 ID 兼容需收口 → G-01/G-02 |
| 来源消息已撤回/编辑/历史下界变化 | 收藏/引用/记忆/候选按来源失效；播前复验 | `FavoritesService._render` 惰性；`resolveFavorite` 缺失；承诺无消息修订 → G-07、G-21 |
| 复制卡/导入/恢复旧备份 | 新实例空目标/空记忆；旧备份不复活已删内容/已完成动作；敏感操作重新获准 | 无 copy/import 实例路径；E1 仅单 AI/当前卡/`version=1`/丢历史；生活/约定/记忆多数表不在导出域；O 新表处置规则待 O6/O14 → G-02/G-03/G-23 |

### 4.5 样本映射（合成夹具，详见 [复现材料](organism-o1-repro-cases.md)）

| 逻辑身份 | 夹具 | 说明 |
|---|---|---|
| 主人账号 | `ACC-A`（`owner_id`） | 人类账号；名下 `AI-A1`、`AI-A2` |
| 第二账号/访客 | `ACC-B` | 人类账号；`GRP-G` 成员；无 A 的私聊/收藏/约定访问权 |
| AI 实例 1 | `AI-A1` = `(ACC-A, prof-a1)`，`ai-a1`，居民 `ai-a1` | 卡 `CARD-P1`；`GRP-G` 成员；读收藏/落座/主动关心允许 |
| AI 实例 2 | `AI-A2` = `(ACC-A, prof-a2)`，`ai-a2`，居民 `ai-a2` | 同模板副本 `CARD-P2`；权限与 A1 相反；不在 `GRP-G` |
| 主人↔A1 私聊 | `DM-A-A1` + `owner_ai_direct_grants` r? | canonical 直聊；来源戳；场景一/二/三默认入口 |
| 受限群 | `GRP-G` | 成员 `ACC-A`、`ACC-B`、`AI-A1`；`historyVisibility=joined`（或受限下界） |
| 世界居民/主人空间 | `home_space_id=ACC-A`；居民 `ai-a1`、`ai-a2`、`ACC-A`、`ACC-B`（访客） | 位置在 `world_presence`；座位夹具 `SEAT-S1/S2/S3` |
| 独立 Agent | `AGENT-DSH`（R3 G 系列后）/ 基线自研 Agent（17 工具） | 与 `AI-A1` 生活状态隔离；`agent_runs` 属于 Agent 自身 |

> 具体 ID 由真实创建流程生成（`validateId` 形状），写入每次运行的 manifest；不得手写业务表。B0 的 A/B/C 账号是另一组样本（见 [复现材料 §0.1](organism-o1-repro-cases.md)），不复用为 O1 夹具的 ID。

---

## 5. 未纳入 O2–O5 首轮真实执行的相邻/后续能力

| 能力 | 基线状态 | 处理 |
|---|---|---|
| AI 自主发朋友圈/评论/点赞（FR-26） | fail-closed；仅生图审批后的带图动态 | D.2 第 2 项决定首轮范围；O1 只登记缺口，不纳入三场景 |
| 对话内按主人请求生图（`generate_image` 工具/动作） | 不存在（仅 HTTP `user_request`） | 后续域；同一 A.4 六项验收 |
| 插件工具进入宿主 AI / 独立 Agent | 不存在（仅 Android 私有聊天直连模型循环） | O13 边界记录；不纳入 O2–O5 |
| AI 自主发起语音通话/接听电话 | 未实现（人类发起/接听） | 不纳入首轮；O8 语音入口仅消费最终转写 |
| 群 AI 通用模型回复/自主插话执行 | 未实现（仅 S1 规则短回） | M4/O8 计划；O1 只登记 |
| 时间胶囊等到期 AI 身份消息、通话摘要卡、生图交付消息 | 已存在（AI 身份消息来源） | 作为 M1 `origin`/O8 入口清单的输入，纳入 [事件目录](organism-o1-event-catalog.md)「消息来源」 |
| Android 私有聊天（本机 BYOK/llama 直连） | 另一条运行线，非 DSH/非宿主 Agent | 只作边界背景；不纳入 O 线生活协调 |
| 游戏/创造域（目标 CR-06、胶囊、礼物、博物馆等） | 多为人类/展示工具；目标仅人类管理本人/名下 AI | 不纳入 O2–O5；O12 卡面可后续复用 |
| 朋友圈通知/搜索/导出、附件列表/回收等 | R3 后续单元（A3/A4/M4/N1/N2/D.2） | 消费其交付，不另起 |

---

## 6. 结论与给 O2–O5 的输入

1. **能力对照表的核心事实**：基线只有 `chat.reply`（唯一认领）与 `persona.selfIterate`（版本 CAS）较完整；生活/主动/约定/记忆有较多现成事实与表，但缺动作/回执/受众/版本；收藏朗读、世界动作、座位、播放回执、最终转写、群通用回复、DSH 均需新建（O2–O15 范围）。
2. **O2 最小注册表输入**：本表 §1 的动作 ID/角色/四态原因（§3 矩阵缺口）→ 建纯 Dart 定义注册表；同一模板绑定两 AI 权限相反（`CARD-P1`/`CARD-P2`）作验收夹具。
3. **O3/O6 身份输入**：§4 规范实例键 + 域键对照 + 失败模式；`resolveInstance`/`initializeInstance`、受众裁剪与 `viewRev` 版本键由 O3/O6 落。
4. **首轮范围决策（D.2 第 2 项）**：本表已盘点全部面向 AI 的能力；建议按方案默认——首轮三场景用到的感知与执行真实接通，朋友圈/生图/插件等按同一六项规范逐域验收（不在 O2–O5 声称已真实执行）。
