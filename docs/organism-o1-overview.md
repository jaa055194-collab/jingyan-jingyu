# 有机体 O1 · 零代码准备总览（O1 交付索引与缺口登记）

> **文档集**：有机体架构 O1 零代码准备（2026-12-16）。依据 GPT大人《鲸言鲸语｜人格卡与 App 有机连接技术路线及 R3 并行排期建议》（下称方案稿，2026-12-16）的 B.1 O1 行、C.4 四项准备与 D.2；R3 排单为《鲸言鲸语 R3 · 实施排单（工单拆分、顺序、依赖与验收）》（2026-12-16，44 单元）。
> **范围与边界**：**只交文档/证据，不改生产代码**；O1 期间 R3 仍处于 B0 阶段，R3 单元在基线上**均未实现**。O1 不做真实设备/真实写入验收；真实回执、卡面截图与真机证据由 O2–O15 产生。
> **基线**：`main@6268097e6a551c011a4cb4b37730032e11eb8380`（与 R3 排单代码基线一致）。B0 基线报告为 **PR #419**（OPEN、未合并；head `a07ba8ddf3a531cc0e8874d3786cea87dc3635a4`，分支 `agent/r3-b0/baseline-b0-ac93b90c8ecc`；证据在 PR 分支 `apps/client_flutter/evidence/r3/batch0/B0/`）。引用 B0 一律写「B0 报告 PR #419，待合并/以 PR 分支为准」。
> **文档状态**：O1 四项交付物齐备，供审阅；**PR 合并、CI 权限与发布动作找 dsh/智能助手**（沿用 R3 约定）。O2–O4 另需 D.2 拍板（独立 Dart 工时、首轮范围），见 §5。

---

## 0. 一页结论

1. **四项交付物已完成**：能力对照表（含动作目录与身份映射）、三层状态图与六类样本/三条时序、事件目录与契约差异、复现材料（夹具 + 15 个用例 + 六主线覆盖矩阵）。另加本总览（交付索引、缺口登记、决策输入、O2–O4 启动条件）。
2. **基线盘点结论**：R3 计划的能力在 6268097e 大多尚不存在或只有半成品；基线最成熟的只是：`chat.reply` 的 owner 直聊唯一认领（`owner_reply_attempts`）、`persona.selfIterate` 的 P2 版本 CAS 与不可变历史、消息 ID/seq/revision/已读游标、生活 60s 规则心跳与两套主动发送器、约定表/确认状态机（手工/便利贴候选）、自动记忆/回忆授权、自研应用内 Agent（17 工具 + 审批 + 写回，**不是 DSH**）。
3. **三个手工问题的答案**（详见 [三层状态图 §4](organism-o1-state-models.md)）：
   - **改地点是否重读？** 否。改地点只替换/中断移动分支；朗读分支保留原 operation ID、播放会话与已确认进度；仅明确"再读一遍"才新建操作。
   - **只关闭朗读后陪伴是否继续？** 继续。关麦只停采音/转写；关朗读只影响朗读输出（停止后续合成/在播，保留真实进度），移动/陪伴分支保留；"只取消朗读"不动陪伴；"都算了"才取消整个目标；"关麦"与"关朗读"是两个独立开关，基线均未接线，由 O2/O9 新建。
   - **设备失联怎样显示？** 最后确认事实 + `asOf`/离线标记；已派发缺回执的步骤停在待核对（只冻结相关分支）；目标不判达成、保留检查办法；主动消息保持"已发待确认"；卡面与模型读同一份带版本视图；重连先对授权版本与回执，不自动重放。
4. **最大缺口**（完整 26 条见 §4）：
   - 无统一动作目录/四态/授权裁决（G-01）、无 `resolveInstance/initializeInstance` 与实例视图版本载体（G-02/G-03/G-18）。
   - 无可靠事件/收件/来源 `origin`/按目的地回执（G-04/G-06）；无送达/收件确认（G-05）；通知推送全缺（G-13）。
   - 朗读无动作/开关/收藏朗读/播放实例与回执（G-07/G-08）；最终转写无对象（G-09）；附件无统一引用裁决（G-10）。
   - 世界无动作状态机/动作实例/对象版本/座位占用/取消（G-11）；AI 快照与受众裁剪缺失（G-12）。
   - 独立 Agent 基线是自研 `flutter_agent_harness`，**DSH Go/官方 UI/人格与历史注入/绑定写回/续办全无**（G-14）；`create_document`/文档引擎全无（G-22）。
   - 两套主动发送器独立计数可同日双发（G-25）；约定自动提取与生活跟进的生产者缺失（G-21）。
5. **R3 接口核对**：C.3 十二行逐行比对，整体均为「可适配」（R3 未合并）；其中消息身份/修订/下界/删除水位、文本收藏来源复验、未知用量≠0、M3/M4 宿主游标、17 工具/审批/运行账/`owner_files` 幂等为基线**已满足**可复用；**三组关键接口**（座位占用变化送达、播放完成/可信断点、收件确认）无 R3 单元承诺，列为**待核**，须按原修订流程或由 O 线自补（G-20）。
6. **O2–O4 启动**：O1 之后的下一步不是直接写码——先需 D.2 第 1 项（独立 Dart 工时）与 B1 契约样本稳定；O2 可立即用本包的动作目录/四态/两 AI 权限相反夹具做纯 Dart 注册与裁决原型；O3/O4 分别在 T1/A1/W1 与 M1/M2/W2 样本可用后展开。若当期只有 R3 原班人手，按方案稿默认：并行范围限 O1，V2 交接后从 O2 顺排。

---

## 1. 交付物索引与阅读路径

| # | 交付物（方案稿 C.4 / B.1） | 文件 | 内容 | 主要读者 |
|---|---|---|---|---|
| 0 | 总览、身份映射与缺口登记 | [organism-o1-overview.md](organism-o1-overview.md)（本文） | 基线校准、计划 vs 实际、身份映射、26 条缺口、D.2 决策输入、O2–O4 启动条件、验证记录 | 智能助手/老板/O2–O6 |
| 1 | 能力对照表（动作与事件目录、身份映射、缺口） | [organism-o1-capability-map.md](organism-o1-capability-map.md) | 四类角色、逐域基线事实、动作目录（AI 面动作 + 主人控制面 + Agent 17 工具）、A.4 六项覆盖矩阵、四态、身份键与失败模式、未纳入首轮域 | O2/O3/O6/O12 |
| 2 | 三层状态图（动作/目标/主动决策） | [organism-o1-state-models.md](organism-o1-state-models.md) | 状态集合、转移与不变量、等待条件、目标重算、主动决策、事件→三层推进矩阵；同一动作六类案例（朗读/移动/落座/主动关心/约定候选）；三条纸面时序；三个手工问题 | O5/O7/O8/O9/O10/O11/O12 |
| 3 | 事件目录与契约差异 | [organism-o1-event-catalog.md](organism-o1-event-catalog.md) | 候选事件信封、唯一写入者总表、逐域事件目录（约 70 行，含写入者/来源 ID/修订/受众/补拉/失效/R3/消费者/降级）、C.3 十二行矩阵、七组接口+三组待核、四项实施前核实、消息来源清单、O 消费者降级矩阵 | O4/O7/O8/O10/O11/O13/O14 |
| 4 | 复现材料 | [organism-o1-repro-cases.md](organism-o1-repro-cases.md) | 固定时钟与合成夹具（账号、两张性格卡、同模板副本、受限群、收藏、三份面试约定、座位、DSH）、CASE-01–15（时间/操作者/输入/预期/禁止/证据位置）、B.3 六主线覆盖矩阵、证据目录与隐私约定、待补实测项 | O5/O9/O10/O11/O12/O13/O15 |

**推荐读法**：先读本文 §0–§2 → 能力对照表 §1/§3 看现状与四态 → 状态图 §1/§4 看语义与三问 → 事件目录 §2–§4 看契约与降级 → 复现材料 §1/§2 看夹具与用例。

---

## 2. 基线校准：计划口径 vs 6268097e 实际

> 逐项已由代码核实（`path:line` 见各交付物）；下表只列会直接影响 O2–O15 设计或验收口径的偏差。**R3 计划均未实现**，不写成现状。

| # | 方案稿/排单/规格表述 | 基线实际（6268097e） | 对 O1–O15 的影响 |
|---|---|---|---|
| 1 | "已有入口保留唯一回复权；同一输入只产生一次路由决定"（A.2） | 只有 owner 直聊回复的 `owner_reply_attempts` 唯一认领；一条已接受消息仍扇出到 rules/ownerReplies/autoMemory/sticky 四观察者；定时/Agent 写回/群 S1/生图/通话摘要各自绕开 accepted 队列 | O8 必须建统一输入路由与单一答复入口；M1 `origin` 枚举见事件目录 §5（G-04） |
| 2 | M1 事务内 `enqueueInTransaction` + 按来源分发 + 按目的地回执；同 ID 异摘要冲突 | 无 `enqueueInTransaction`/`origin`/按目的地状态；`accepted_message_jobs` 仅 HTTP+生图，单 `state`；同键异内容默认返回 duplicate（只有生图投递冲突）；同键异内容/收件确认须 M1 坐实 | O4/O7/O8/O11 的可靠派发与去重降级；列为 B1/M1 待核（G-04/G-06） |
| 3 | 可达/主动模型：`LifeScheduler` 可取世界快照；跟进/约定均有入口（附录） | 世界快照只进生活计划/主动/详情/P2 标签，普通私聊未注入；`LifeScheduler.addFollowup` **无生产调用者**；约定候选只能 owner HTTP 或便利贴升级，**无自动模型/规则提取生产者**；`markFollowupAsked` 是消息入库后 try/catch 标记，非送达 | O11 面试场景在基线不可复现；需 O8/O11 补「对话→候选/跟进」生产者与来源修订；G-21 |
| 4 | 主动关心按 T2 槽位/静默/限额/送达闭环 | 基线有两套独立主动器（规则问候 + 模型主动），各自设置/水位/全局停/audit；可同日各发一条；`owner_noreply` 未接入发送路径；模型主动**不读人格卡**（`v2.proactive` 悬空）；`observed_through` 提前推进，跳过无原因；无 T2 槽位/尝试/回执/限额，无 15 分钟补发窗 | O5/O11/O12 以 T2/T3/T4 为唯一投递语义；基线只作纸面对照；G-18/G-21/G-25 |
| 5 | AI 可读收藏、`resolveFavorite` 读取/播前复验、关麦仍可文字请求朗读、关朗读停播、合成/播放分开取证 | 普通聊天 AI **不能读收藏**（唯一入口是独立 Agent 只读 `list_favorites`，默认关）；`resolveFavorite`/`reportPlayback` grep=0；朗读只能人在 owner 私聊点 AI 文本消息按钮，本机播放，无播放实例/进度/中断/结束回执；无收藏朗读、无 AI 发起朗读、无"朗读"总开关、无服务端停止；无持久的麦克风/扬声器开关（通话屏明示未接线）；聊天转写仅内存、通话 final 帧不落库 | O9 首条实链所需实体全部要新建/接入：`resolveFavorite`、播放实例、`reportPlayback`、朗读与麦克风独立开关、AI 发起与取消；G-07/G-08/G-09 |
| 6 | 世界：W5 提交座位占用事件、W4 动作实例/到达回执、W2 可靠事件序号、对象版本 | 位置/拜访/邀请/布局/接待持久化较实；门/行程/seq/去重/行走意图全在内存；**无座位实体/占用/对象版本/动作实例/到达回执/取消 API**；`AiWorldDecision` 仅解码器无调用点；AI 自动进世界唯一链是 60s 心跳→`LifePresenceBridge`→presence/`startRoomMove`（按活动名亲和，非模型）；`reachableRooms` 实为全部房间；普通私聊无世界快照；快照 `occupants` 未按受众过滤 | `world.move/sit/stand/interact` 基线只能标部分/未实现；O10 必须由 W4/W5 提供动作/占用/回执；**占用事件是否进 W2 可靠事件待核**；G-11/G-12/G-20 |
| 7 | 心跳只刷新兼容状态、世界服务唯一写位置 | 基线 `LifePresenceBridge.sync` 同时写 `life_presence` 并直接调 `PresenceService`/`startRoomMove`/`startStroll`，靠 `hasActive`/`inRoom` 读后避让（非原子）；世界位置存在心跳与 `WorldJourneyService` 两个入口的竞争面 | O10/W4 需收敛移动与位置单写；心跳只给意向；G-11/G-25 |
| 8 | 独立 Agent / DSH：G3a/G3b/G4a/G4b 等 | 基线无任何 DSH 组件；有进程内 `flutter_agent_harness 1.0.869` 自研 Agent：17 应用工具、审批（2min TTL）、运行/事件、写回、定时（默认关、只读）、独立账本；**无人格/历史注入、无 DSH 会话/续办、无 `create_document`/五格式引擎**；重启运行中/待审批即失败；`read_persona` 返回整卡 v2（含 life/proactive）给 Agent | O13 只能先验证"自研 Agent ↔ 生活"边界；DSH 对照须等 G0–G7；G-14/G-22；`read_persona` 泄漏面需 G3a/白名单收口 |
| 9 | 插件/生图/朋友圈 | 页面插件仅开放 host/document/ui/storage/config（chat/model/world/events/notify 抛 UnsupportedError）；插件/MCP 工具只在 Android 私有聊天直连模型循环生效，宿主 owner-AI/独立 Agent 不调用；无宿主审计；生图有主动生产者/HTTP 请求/审批，但无 `generate_image` 聊天工具/取消/事件；朋友圈 AI 仅经生图审批发带图动态，AI 自主/评论/点赞 fail-closed | 能力表中如实标部分/未实现；D.2 第 2 项决定首轮范围；G-15/G-16 |
| 10 | 人格卡：新建/复制/恢复三条明确路径；`personaRev` | 新建=建账号→注册 profile→初始化卡三步非原子，`initialize` 不幂等（冲突）；无 host 复制接口（客户端解析 JSON 填表）；E1 恢复仅单 AI 当前卡、version 重置 1、历史丢失；`persona.selfIterate` 仅 P2 由心跳每 ≥30min 触发，P0/P1 提议/自迭代缺失；无 `personaRev/viewRev/authEpoch`，卡面/模型/计划/主动各自读不同子集 | O3/O6/O12/O14 以本包身份映射与缺口为准；不要把卡版本直接当实例视图版本（P2 频繁 bump）；G-02/G-03/G-18/G-23 |
| 11 | 文档/协议口径 | `docs/implementation-status.md` 与 `storage/migrations.dart` 范围注释已过时（B0 记录）；3D 协议文档/页侧 v1.6，Dart `helloAck` 仍 `v:'1.0'`；插件文档与 Android 私有聊天工具路径有出入；计划文字把 `resolveFavorite`/`reportPlayback`/`enqueueInTransaction` 等写作已有入口 | 交付物只引用已核代码；O2 前校正口径；G-24 |

**B0 校准事实（引用时照录）**：基线 `6268097e` 与采集时远端 main 一致；137 migrations / schema 1309；宿主协议 `protocolVersion=1`、`/api/v1`；17 应用工具（读 10 / 写 4 / 文件 3，`H/agent/agent_app_tools.dart:17-33`），无 `create_document`；13 个内景 GLB、18,004,360 B；空库/升级 1307→1309/部分迁移 1308→1309/种子库样本及恢复点（DB/KEK 不入库）；A/B/C 账号与可见性样本；同提交完整 Dart CI 12 job 成功，Android Nightly 因模拟器启动超时失败；设备只有 AVD `jy-street3d`（非真机）；基线 debug APK `1.1.0+8`，release 未重建。限制照录：无实体手机、Nightly 红、旧库升级样本为合成、DB/KEK 不入公开仓库、DSH/人格注入/历史 seed/五格式文档均无基线实现、部分文档过时。

---

## 3. 身份映射（B.1 O1 独立交付项）

> 完整表、SQL 与失败模式见 [能力对照表 §4](organism-o1-capability-map.md#4-身份映射身份实例与存储键)；此处给 O2/O3/O6 直接使用的结论。

### 3.1 规范实例键

```text
principal（已认证） → owner_id = principal.accountId（人类账号）
instance = (owner_id, ai_profile_id)        # ai_profile_id 即所有业务路由的 AiId
  ai_account_id = ai_profile.account_id     # 1:1（UNIQUE）；消息 sender、世界 resident、群成员
  resident_id   = ai_account_id             # 世界/位置/动作里出现的「居民」
```

- **解析 SQL（必须恰一行；基线重复出现在 6 处）**：`ai_profile p JOIN account a ON a.id=p.account_id AND a.kind='ai' AND a.disabled=0 JOIN ai_operator o ON o.ai_id=a.id AND o.operator_id=? JOIN account h ON h.id=o.operator_id AND h.kind='human' AND h.disabled=0 WHERE p.id=?`（`H/models/ai_identity.dart:42-48`；同类 `H/ai/persona/persona_service.dart:221-231`、`H/ai/life/life_engine.dart:272-281`、`H/ai/life/life_service.dart:72-78`、`H/ai/life/owner_model_proactive.dart:1099-1110`、`H/ai/life/life_persona_sync.dart:61-75`）。
- **不得作为身份依据**：同卡名、同模板摘要、客户端传入居民号/账号、`display_name`、同会话出现过的账号。群聊/访客视图不得暴露无关 `residentId`。
- **`authEpoch` 候选**：`owner_ai_direct_grants.revision`（随开/关/换绑/停用/拉黑/改 operator 递增；按 `(owner_account_id, ai_profile_id, ai_account_id)`）；其他设置表各有独立 `revision`，未统一。

### 3.2 域键对照（O 适配器必须转换）

| 键族 | 使用域/表 | 与规范键关系 |
|---|---|---|
| `(owner_id, ai_profile_id)` | `persona_cards/persona_history`、`life_state`、`activity_log`、`scheduler_state`、`life_followups`、`life_presence`、`owner_model_proactive*`、`owner_rule_greetings*`、`ai_social_levels`、`encrypted_memory`、自动记忆/笔记/回忆授权等 | 直接一致；`ai_account_id` 冗余或经 join |
| `(owner_account_id, ai_account_id)` | `companion_commitments`、`companion_commitment_reminders`、关于我/日记、`owner_model_proactive_delivery` | 经 `ai_profile.account_id` 1:1 关联；无 `ai_profile_id` 列 |
| 账号/会话/群体 | 消息 `sender_id`、收藏 `owner_account_id`、附件 `owner_account_id/conversation_id`、动态作者/可见性、群成员、世界 `resident_id`/`home_space_id` | AI 账号=resident；owner 账号=owner；需按 `ai_profile.account_id` 反查实例；群/访客投影不能直接用世界 `occupants` 原始列表 |
| 独立 Agent | `agent_policies`、`agent_runs`、`agent_approvals`、`agent_schedules`、`owner_files`（`source_message_id`/`policy_revision`/`final_message_id`） | 每 AI 策略/运行；`runId` 只属于 Agent，不得与生活 `goal/step` 混用；写回 `source='agent'` 不触发回复/生活动作 |
| 生命周期/恢复 | E1 四域 `chatHistory/persona/memories/attachments`；`SqliteImportSink`（persona 仅单 AI 当前卡、version=1、旧平面拒绝） | 多 AI 逐档案映射、O 新表处置规则待 E1/E2 + O6/O14（G-03/G-23） |

### 3.3 样本映射（合成，详见复现材料）

| 逻辑身份 | 夹具 | 值/说明 |
|---|---|---|
| 主人 | `ACC-A` | 人类账号（owner） |
| 第二账号/访客 | `ACC-B` | 人类账号；受限群成员；无 A 的私聊/收藏/约定权 |
| 实例 1 | `AI-A1` = `(ACC-A, prof-a1)`，AI 账号 `ai-a1`，居民 `ai-a1` | 卡 `CARD-P1`（克制谨慎）；读收藏/落座/主动允许；`GRP-G` 成员 |
| 实例 2 | `AI-A2` = `(ACC-A, prof-a2)`，AI 账号 `ai-a2`，居民 `ai-a2` | 同模板副本 `CARD-P2`（外放直接）；权限与 A1 相反；不在 `GRP-G` |
| 受限群 | `GRP-G` | 成员 A、B、AI-A1；`historyVisibility=joined` |
| 主人↔A1 私聊 | `DM-A-A1` | `owner_ai_direct_grants` canonical 直聊 + `owner_ai_direct_sources` 来源戳 |

### 3.4 身份失败模式与要求

| 情形 | 期望（O2/O3/O6 落） | 基线 |
|---|---|---|
| 非 owner principal（含管理员） | 仅按自身 owner scope；非本人 AI 返回 404 | `AiIdentityResolver` 以 operator 过滤；各域 404 策略 |
| AI/owner 被禁用、改绑、删除 | 拒绝解析/执行；grant/主动/记忆触发器失效；旧绑定/审批作废 | `ai_operator`、`account.disabled`、`removed_ai_accounts`；grant 触发器；`ai_operator` 改绑无 revision/事件（G-02） |
| 新卡/复制/导入/恢复 | 新实例空记忆/空目标/独立授权；复制不带旧经历；旧备份不复活已删内容/已完成动作 | 无 host 复制接口；`initialize` 不幂等；E1 仅单 AI/丢历史（G-03） |
| 同模板两 AI 权限相反 | 同一 `(owner, profile)` 键下独立授权/主动/3D；同一空间公共占用事实一致 | 权限分散在 6+ 处且无统一目录（G-01/G-18）；本包提供 `CARD-P1`/`CARD-P2` 夹具 |
| 来源撤回/历史下界 | 收藏/附件/记忆/候选/朗读按来源失效；播前复验 | 收藏/附件惰性复验；无 `resolveFavorite`/失效事件；记忆/约定来源无修订（G-07/G-21） |
| 客户端伪造 ID | 忽略/拒绝；只信 principal | 部分路由同时接受 profile id 或 AI 账号 id（`memory_library` 等），O 线必须统一（G-02） |

---

## 4. 缺口登记表

> 每条：现象（基线证据见交付物）→ 影响 → R3 依赖/时序 → O1 给出的降级或处理。**G-xx 为 O1 缺口编号，供 O2–O15 工单引用与关闭。**

| ID | 缺口 | 影响/消费者 | R3 依赖/时序 | 降级/处理 |
|---|---|---|---|---|
| G-01 | 无统一动作注册表、四态判定、`describe/authorize`、原因码 | O2/O12；所有动作 | 无 R3 单元；O2 新建 | O2 从能力表 §1 建纯 Dart 注册表与四态；未接通域标只读/未知 |
| G-02 | 身份解析分散（6 处 JOIN）、无 `resolveInstance`；部分路由兼任 profile/AI 账号；无实例头 | O3/O6/O13/O14 | O3/O6 新建；E1/G 线依赖 | 能力表 §4 规范键与失败模式；统一适配器；不信任传入 ID |
| G-03 | 初始化三步非原子且不幂等；无 host 复制接口；E1 恢复仅单 AI/当前卡/version=1/丢历史 | O3/O6/O14 | E1（多 AI 映射）；O6/O14 自补 | O3 夹具只在隔离环境建实例；恢复只读核对；不宣称回滚恢复 |
| G-04 | 无可靠事件/收件箱/来源 `origin`/跨域游标；WS 帧可选瞬态；定时/Agent 写回/群 S1/生图绕开 accepted 队列 | O4/O7/O8/O11 | M1/M2（批次 1）；N1/N2 | 无事件只显式刷新快照、标只读；O8 只接文本私聊；禁止声称自主反应已验 |
| G-05 | 无送达/收件确认；`message_acks`/`message_account_reads` 是已读；推送受理≠送达 | O11/O15 | T2/M1/N1/N2；待核 | 保持「已发待确认」；不自动重发；完成判据不满足；三组待核之一 |
| G-06 | 同键异内容基线返回 duplicate（除生图投递）；无按目的地回执/独立重试 | O4/O7/O8 | M1/M2（批次 1） | 纸面以「同 ID 同内容返回原回执、异内容冲突」为目标；回放标预期冲突，M1 前不依赖 |
| G-07 | 无 `resolveFavorite`/AI 读收藏权限/来源修订/失效事件；普通聊天 AI 不能读收藏；仅 Agent `list_favorites` 默认关；撤回仅惰性过滤 | O9/O12 | A1（统一裁决）；O9 自补 | 只通文本收藏；播前/读前复验；来源不可见即终止；不在群/访客泄露 |
| G-08 | 无 AI 发起/收藏朗读、朗读开关、播放实例/进度/中断/结束回执、服务端停止；麦/扬声器未接线 | O9/O10/O11/O12 | 播放回执/断点待核；O9 新建 `reportPlayback` | 无播放回执不判读完；关麦与关朗读独立逻辑写入目标；停播以播放设备回执为准 |
| G-09 | 最终转写无对象/ID/持久化/受理一次；聊天转写仅内存；通话 final 帧不落库；聊天转写不按 AI 绑定 | O8/O9 | T1/M1；O8 新建最终转写 | 语音入口先按显式文本；语音/通话样本标待核；中间转写只显示/打断 |
| G-10 | 附件无 `refId`/统一裁决/下载流/配额预占结算；90 天清理未接 `attachments`；删附件不查引用；群文件/相册/动态图/Agent 产物未统一 | O9/O14/O15 | A1–A4（批次 1–2） | 只通文本收藏；媒体读需 A2；过期/引用不可见撤销读取，标未知 |
| G-11 | 世界无动作状态机/动作实例/回执/对象版本/座位占用/取消；`AiWorldDecision` 未接线；门/行程/seq 内存；`reachableRooms`=全部房间；普通私聊无世界快照 | O5/O10/O12/O15 | W1–W5（批次 1–2）；W4/W5 动作/占用 | `world.move/stroll` 部分、`sit/stand` 仅动画；无回执不称到达/坐下；占用不明先询问/站立/等待 |
| G-12 | 无受众裁剪投影；快照 `occupants` 未过滤、AI 快照无受众参数；群/访客隐藏私聊牵挂/收藏/关闭原因未实现 | O3/O4/O8/O10/O12 | W2/W5/T1；O3/O8 自建投影 | 群/访客只显示获准公共信息；世界/私人线索在视图与模型上下文前裁剪 |
| G-13 | 无通知意图/渠道/去重键/四时间点/推送/WorkManager/离线补偿；本地通知仅进程存活期；无通知实体 | O11/O15 | N1/N2（批次 2）；待核 | 不标送达；只读应用内消息；四时间点证据待 N2 |
| G-14 | 独立 Agent 基线是自研 `flutter_agent_harness`（非 DSH）；无 DSH Go/官方 UI/人格注入/历史 seed/绑定写回/续办；重启运行中/待审批 fail-closed；无显式投影白名单；审批无对象版本；`read_persona` 给整卡 v2 | O13/O14/O15 | G0–G7（最长链）；G4a/G4b/D2 | 只验证显式投影与「无 DSH 时生活照常」；不把自研 Agent 当 DSH；缺样本标待验 |
| G-15 | 插件页面仅 host/document/ui/storage/config；插件/MCP 工具只进 Android 私有聊天直连模型循环；无宿主审计/事件/回执 | O13 边界；后续域 | 无 R3 单元；O13 记录 | 不把插件工具描述为宿主 AI 可调用；不纳入 O2–O5 首轮 |
| G-16 | 生图无聊天工具/取消/事件/回执（`user_request` 仅 HTTP）；朋友圈 AI 自主/评论/点赞 fail-closed（仅生图审批路径）；无事件/通知 | 后续域；D.2 第 2 项；O15 | 无 O 专属单元；D0–D2/G6 仅文档/能力线 | 如实标未实现；按 A.4 六项逐域验收；不纳入首轮真实执行 |
| G-17 | 群 AI 仅简单 @ 的 S1 规则；无生产通用群回复/自主插话执行；成员/权限变更无统一事件；world `_canWatch`/门动作不查拉黑（未核实）；邀请无过期/撤销/接受事件 | O4/O8/O10/O13 | M4；W2/W5；O 线自补或走原修订 | 撤权靠执行前重查 + 下一拍帧；群/访客样本只验证已实现边界；缺口待负责人核 |
| G-18 | 无 `viewRev/authEpoch/personaRev/catalogRev/asOf` 合一投影；卡面/模型/计划/主动读人格不一致（主动不读卡、`v2.proactive` 悬空）；P2 每 30min bump；无原因码/跳过原因/决策记录 | O2/O3/O5/O11/O12 | T1/T3；O6/O12 新建 | 统一视图对象作为 O3/O12 目标；P2 实时态与 P0/P1 身份版本分开；未接通显示最后确认+asOf |
| G-19 | 时间/时区：生活规则/计划/跟进硬编码 UTC+8；仅 `offset_minutes`，无 IANA/DST/请求级快照 | O3/O5/O8/O11 | T1/T3（批次 1–2） | 纸面样本固定 `Asia/Shanghai` 与虚拟时钟；缺时区标未知；不猜地点 |
| G-20 | 三组关键接口无 R3 承诺（座位占用送达、播放完成/断点、收件确认）；B1 长任务通用性未证实 | O7/O9/O10/O11 | 待 H/W/C/D 确认；涉 R3 走原修订 | 缺事件则补领域端口；缺确认保留待核对；O 线不假设已存在 |
| G-21 | 生活/约定/跟进/记忆的生产者与来源缺口：`addFollowup` 无生产者、无状态/取消；约定自动提取无生产者、无 revision/来源复验；记忆来源撤回不自动失效；`asked_at`/`delivered_at` 非送达；两主动器独立可双发；`owner_noreply` 未接发送 | O4/O5/O8/O11/O14 | M1/M2/A1/T2/T3/N1/N2；O11 | O11 补「对话→候选/跟进」与来源修订；双发以 T2 槽位统一；不把标记当送达 |
| G-22 | 无 `create_document`、五格式文档引擎、`packages/jingyu_documents`；`save_file` 仅文本 256 KiB 非文档引擎 | O13/O15；D0–D2 | D0–D2（批次 0/2）；G4a | O13 文档任务标待验；复用 R3 工具契约时不借 Agent 代写身份 |
| G-23 | 恢复/导出缺口：E1 四域不含生活/约定/目标等；persona 单 AI/丢历史；O 六类记录处置规则未定；删除/保留策略不统一 | O6/O14 | E1/E2（批次 2）；D.2 第 4 项 | O6/O14 补自身表处置与账目；恢复前只读核对/未映射隔离/旧审批失效 |
| G-24 | 计划/文档漂移：`implementation-status.md`、migration 注释、3D 协议 v1.6 vs Dart `v1.0`、插件文档 vs 代码；计划把 `resolveFavorite`/`reportPlayback`/`enqueueInTransaction` 写作现状 | 全部 | B1/W0/W6/D2 文档校正 | 本包只引已核代码；O2 前校正口径；不在 O1 改生产文档/代码 |
| G-25 | 重复主动与双写竞争：规则问候/模型主动各自设置/水位/审计可同日双发；`LifePresenceBridge` 心跳直写 presence/启程与世界端口非原子避让 | O10/O11/O15 | T2（清理未回/降频）；W4/W5 | 主动统一走 T2；世界移动/位置以世界服务为准，心跳只给意向；不覆盖刚到达位置 |
| G-26 | 复现/验证材料缺口：无真机双机、无真实推送/DSH/文档证据；B0 只用 AVD 且 Nightly 红；`evidence/r3/`、V1/V2 未产生 | O9–O15 | W0/W6/G0/G7/N2/V1/V2 | 纸面/隔离样本先行；缺设备/服务一律标待验；不把模拟器/模拟模型当真实结果 |

---

## 5. D.2 需老板拍板的四项（O1 已提供的输入）

> 决策原文建议/最迟时点见方案稿 D.2；O1 不替老板决定，只列影响与可用输入。

| 决策 | 建议默认（方案稿） | 最迟决定点 | O1 已提供的输入 | 对 O2–O4 的影响 |
|---|---|---|---|---|
| 1. 能否拨出独立 Dart 开发工时 | 有一位可独立工作的 Dart 开发就提前做 O2–O5；人手紧先做 O1 | B1 样本稳定时 | 本包完整动作/状态/事件/夹具规格，O2 可独立开工；O2–O4 依赖：O2←B1 契约样本；O3←T1/A1/W1；O4←M1/M2/W2 | 有独立人力→O2–O4 随 B1/批次 1 样本启动；无→按方案稿等 V2 后从 O2 顺排（O1 不浪费） |
| 2. 第一轮接入范围 | 盘点所有 AI 面能力，先交三场景用到的感知与执行；朋友圈、生图、插件等其余扩展按同一 A.4 六项规范逐域验收 | **O1 结束前** | 能力对照表已盘点全部域与现状；首轮建议范围：`life.*`、`persona`（读/自迭代）、`chat.reply`、`message.*`、`favorite.read`、`voice.listen`/`voice.read`/`voice.call`、`world.move`/`world.sit`/`world.stand`/`world.explain`、`commit.*`、`memory.*`（三场景涉及）；明确不首轮真实执行：AI 自主动态、对话内自主生图、插件工具进宿主、AI 发起通话、群通用模型回复 | 决定 O2 注册表覆盖与 O6/O7 范围；若要求所有域首轮真实执行，按 G-16/G-15 缺口另估人力与用例 |
| 3. 角色在座位变化时的主动幅度 | 同一获准房间中允许就近换座或站立；改变房间、听众、私密内容传播范围时先询问；人格可在边界内选择等待 | O5 定行为样本、O10 验证 | 状态图 2.3 六例（含主人直接 3D 入座与抢占）、CASE-06、`CARD-P1`（先询问）vs `CARD-P2`（直接换邻座/站立）夹具、A.4/四态逻辑 | 决定 O5 的期望输出；O2 以此写「允许/需确认」四态；不改变主人开关与逐次审批 |
| 4. 历程保留和换机范围 | 卡面先展示进行中事项、最近结果与可解释来源；换机只恢复允许迁移的目标及已确认进度；临时环境重新获取；敏感操作重新获准 | O6 前 | 事件目录/状态图已区分：可迁移（约定、确认目标/完成证据、记忆候选、人格版本）；只重建（世界位置/行程、播放进度、临时预约、待核对步骤、群成员视图）；G-03/G-23 | 决定 E1/E2 适配与 O14 演练；O6 前需定保留期、可导出范围、清除入口 |

**建议的默认范围理解（供决策参考，不代替拍板）**：第 2 项若按方案稿默认，本包的能力表已将"首轮三场景感知与执行"和"按六项规范后续逐域验收"分开标注；无需在 O1 追加功能域。

---

## 6. O2–O4 启动条件与交接

### 6.1 O2（能力注册与四态裁决，纯 Dart 原型）

- **前置**：D.2 第 1 项独立 Dart 工时；B1 契约样本（至少长任务/回执/撤权版本口径）；本包。
- **直接输入**：能力对照表 §1/§3（动作 ID、角色、四态、A.4 缺口）；身份映射 §4；复现材料 `CARD-P1`/`CARD-P2`/`AI-A1`/`AI-A2` 两 AI 权限相反夹具；事件目录 §3.1 七组接口（B1 核对结果）。
- **建议验收切片**：同一模板绑定两 AI 权限相反；新增动作旧卡可发现；默认策略生效；关麦仍允许文字朗读（四态原因码区分"主人已关闭"与"暂不可用"）；四态输出含原因码/受众/版本/有效期；未知动作版本拒绝执行。
- **不阻塞但待核**：B1 长任务是否可承载 O 回执（G-20）；B0 未合并（G-26）。

### 6.2 O3（实例初始化与只读场景）

- **前置**：O2；B1 样本；T1（时间快照）；A1（可见引用）；W1（空间清单/坐标/门轴）。
- **直接输入**：身份映射（§3 + 能力表 §4）；`initializeInstance`/`resolveInstance` 字段候选（`ownerId, aiProfileId, aiAccountId, authEpoch(persona/catalog), viewRev, personaRev, asOf, source cursors`）；状态图 §1.1/§2.3 场景三；夹具与 CASE-09/10/13。
- **建议验收切片**：新卡无旧经历、已有档案可识别；身份映射失败拒绝；同视图同事实（群/访客看不到私密事项）；初始场景/能力四态/授权快照/空目标账本；`personaRev` 拆分 P0/P1 身份版本与 P2 实时状态（见 G-18）。
- **依赖**：T1/A1/W1 未到位时，实例/场景样本用合成值并标待核。

### 6.3 O4（事件归一与有序回放）

- **前置**：O2；B1；M1/M2；W2。
- **直接输入**：事件目录 §2/§6；状态图 §1.2/1.5 与六例未知/迟到样本；复现材料 CASE-02/03/08/13。
- **建议验收切片**：重复、乱序、撤回先到、离线缺口、换权限代次后可收敛；位置帧不触发模型（新增模型调用 0）；同事件重复只推进一次；迟到只校正；缺来源/版本标未知。
- **依赖与降级**：M1 的 `origin`/按目的地回执、W2 可靠事件未到位时，回放用来源适配器与合成事件，明确标待核；不得以 WS 帧/位置帧冒充可靠事件。

### 6.4 若人手不足以启动 O2–O4

按方案稿 C.4：并行范围限 O1；本包交付即完成；B1 样本稳定时再评估；V2 交接后从 O2 顺排，O1 文档与夹具直接复用。**O1 的完成不依赖 O2–O4 开工。**

---

## 7. 自检、验证与未核实项

### 7.1 已做检查

- **文档/证据范围**：本 PR 只新增 `docs/organism-o1-*.md` 5 个文件；无生产代码、无迁移、无 UI、无协议变更；不修改 R3 排单/制品。
- **代码引用**：各交付物中的基线结论均带 `path:line`；由 4 路独立研究（身份/生活/记忆、消息/语音/媒体、世界/Agent/通知、R3 契约）在只读工作树核对，再经本总览交叉抽查。文件/行号以 `main@6268097e` 为准。
- **一致性**：动作 ID 在状态图/复现材料/能力表间一致；事件 ID 在状态图/事件目录间一致；G-xx 引用均落在 §4 登记表。
- **未运行**：O1 为零代码文档阶段，**未跑**主机/客户端测试，未做真实设备/DSH/推送/文档实测；B0 的测试与设备证据是基线证据，不是 O1 新增验证。CI 对 `**/*.md` 路径忽略（`.github/workflows/ci.yml:12-19`），文档 PR 不触发 Dart CI；本 PR 不做「CI 通过」声明。
- **合并**：PR 合并、权限/CI/发布事项按约定找 dsh/智能助手；未启用 auto-merge、未合并。

### 7.2 未核实/待负责人确认（不在 O1 结论中当事实）

1. 世界：`_canWatch`/`applyAction` 是否在拉黑后仍接受动作；座位占用/释放是否进入 W2 可靠事件；客户端布局上传的房间/家具校验细节；`street3d_web` JS 逐文件行为；world/agent 数据在 E1/E2 导出/离开清理中的覆盖。
2. 语音/图像：T4 用量账本对语音/生图的实际计费接线；`usage_meter` 是否覆盖所有调用；AI 生图与语音在真实设备上的播放/审批证据（仅有基线代码与旧截图）。
3. 记忆/约定：`MemoryStore.transition` 的生产调用者；`goals` 归档后恢复；`owner_data_export_source` 对 T2/记忆/notes/commitments 过滤细节；群日历/便利贴与约定的双向联动。
4. Agent/DSH：`read_persona` 整卡 v2 交 Agent 的字段裁剪（G3a/白名单）；`agent.app_tool.call` 审计读取路由；`agent_write_tools` 写记忆/动态的完整路径；G 线全部交付后才可实测。
5. 插件：生产是否有内置 Host 扩展工厂（当前无）；页面桥 `document.save` 宿主适配是否接入；插件协议目录与实际实现的最终差距。
6. 复现：具体房间 `roomId`/座位 `SEAT-S*` 以 W1 manifest/布局为准（夹具用逻辑名）；真机双机、真实 MCP/DSH/推送待后续。

### 7.3 交接

- O1 文档包已完成并自审；下一步 **O2–O4** 需按 §6 的前置与 D.2 决策启动；O1 的源触发器（"按照新的进行推进"）在 O1 交付后可交回由编排方触发 O2–O4 的评估/派工。
- **合并找 dsh/智能助手**；本包不创建 O2+ 工单、不调整 R3 排单。
