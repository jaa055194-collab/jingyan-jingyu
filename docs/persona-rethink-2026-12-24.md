# 人格与拟人化重塑（2026-12-24）

> 工单 `persona-rethink-7f5ef7a2389e`。本文件记录与 GPT大人 对齐后的共同稿 v2 的**落地边界**（PR-1）与不变式。
> 唯一标准：让这个存在更像一个**持续活着的人**，而不是更像一个会扮演人的聊天程序。每引入一个机制都要回答"它改变哪个选择、最小对照是什么、无关场景是否稳定、什么条件下停用"。

## 一、真实性五条判据

| 判据 | 含义 |
|---|---|
| 连续性 | 同一个"我"跨会话、跨天、跨重启存在；状态由事实承载，不由上下文窗口承载 |
| 有限性 | 时间、注意力、精力、记忆有限 |
| 有因果 | 发生过的事改变状态，状态改变选择；承诺、越界、被晾、修复都有后果 |
| 可核对 | 关于"我是谁/我记得什么/我为什么改口"都能指回具体事件；改口必须带引用且引用能支持改口 |
| 认识有边界 | 分清亲历、听说、计划、推断、未知；宿主知道的 > 她知道的 > 当前受众可知道的；允许一段空白 |

"会拒绝"来自边界＋意愿＋有限性（拒绝由宿主承担后果）；"会变"来自经历→判断→撞反例→带可核对引用的改写→回顾；"会犯错"来自有限注意与记忆＋判断被事实推翻，不是随机出错或编造。**该变时变、不该变时稳、依据被纠正后能改回来，三项都要测。**

## 二、六条不变式

| # | 不变式 |
|---|---|
| I1 | 每项事实归对应业务域；状态由当前合法事件、版本化规则、配置与给定时钟算出；重放只读已记录且有效的观察与决定，**不调用模型、不重发消息、不执行工具、不计费** |
| I2 | 禁止任意写数值；主人可纠错、删除、暂停自动成长、撤回授权、回退文本，宿主据此重算 |
| I3 | 生成草稿不能证明发生过；正式发出的承诺证明"说过"，动作回执证明"执行结果"；拒绝必须区分临时没空/暂时做不到/明确不愿意/权限不足 |
| I4 | 身份修订、短时状态版本、事实修订、授权代次分别管理；锁定或回退后旧任务按旧版本提交应失效；时间只推进可计算的变化 |
| I5 | 主人已提交的纠正与禁令独立生效；AI 未发送文本不形成承诺；执行成功而回话失败保留执行结果，恢复后按操作 ID 对账 |
| I6 | 先按实例、受众、用途选合法依据，再派生可用状态；发起模型请求前与对外发布前复查 |

## 三、PR-1（2026-12-24）落地范围

目标：**只让一件真实发生的事改变一次选择**——已确认约定的生效、改期、取消，以及"到点可以问一次"。

1. **核心身份保护落在写入入口**（`ai/persona/persona_service.dart`）
   AI actor（`selfIterate`）无论是否锁定都只能写 P2；触及 P0/P1 或 `replaceV2` 一律 `forbidden`，混合补丁原子拒绝（不落版本、不落历史）。owner 的 `edit/editV2/revert/lock` 语义不变；`LifePersonaSync` 只写 P2，不受影响。取代原 A-1"P0/P1 可自迭代"（见 `docs/architecture/02-decisions.md` 第 1 行与 `docs/modules/M06-ai-core.md` 规则 1）。
2. **约定改期 `reschedule`**（`ai/companion/commitments.dart`，迁移 1330）
   单事务保留稳定 `rootCommitmentId`，每次改期产生新排期代次（`<root>-gN`），旧排期 `superseded`，同步 `starts_at/ends_at/utc_offset_minutes` 并按代次重建提醒；`expectedRevision` CAS + 稳定 `commandId` 幂等账本防并发覆盖与重复提交；**改期不计作主人取消或失约**。
   提醒主键含排期代次：迟到的旧代次回执返回 `acknowledged=false` + `staleSchedule=true`，不会误确认新提醒；旧客户端不带代次的回执只确认"当前有效代次且已到期"的提醒。
   HTTP 不新增路由：PATCH 同路径以 `{"action":"reschedule", …}` 承载；原 `{"status": …}` 路径不变（可带 `expectedRevision`）。
3. **事件账本与追问投影**（`ai/organism/`，迁移 1331）
   - `organism_events` append-only：`(owner, ai, source_domain, stable_source_id, source_revision)` 唯一，重复写入幂等、同键异内容冲突不覆盖、迟到旧版本不覆盖新状态；`instance_seq` 实例内单调提交序号；**不提供任何设值/重置接口**。
   - `commitment_followup_projection.dart` 纯函数投影：仅 `confirmed`；锚点 = 事情具备结果的时间（有 `ends_at` 用 `ends_at` 已过，否则 `starts_at` 已过）；每条 `rootCommitmentId` 最多成功追问一次，**改期不重新发放次数**；取消/完成/撤权/删除水位立即退出；未来事项绝不进候选。
   - `organism_commitment_followups` 唯一占位以 root 为主键，与可见消息、投递回执、配额结算在**同一事务**写入（修复"先提交消息、后写追问标记"的崩溃重复追问问题）；生成仍在事务外，生成期间取消/改期则提交阶段丢弃旧正文、释放预占，已产生的模型用量照实结算。
4. **既有缺陷回归修复**
   `proactive_life_context.dart`：当前分钟不在任何计划项内时，过去项写"今天早些时候"、未来首项写"接下来"或省略，**不再把未来计划写成正在发生**；旧 `life_followups` 候选去掉"提前 12 小时"，只取已到期条目。
5. **开关**（默认关）
   `JINGYU_ORGANISM_COMMITMENT_PROJECTION` ∈ `off`（缺省/缺失/非法/实例不匹配）｜`shadow`（记录事件并算投影，零模型调用/零投递/零配额）｜`pilot:<ownerId>:<aiProfileId>`（仅完全匹配的实例由投影驱动生成与投递，其余按 `off`）。关闭时废弃试点遗留待发正文；撤权/取消/删除效果继续生效。逐 AI 设置留待 PR-2。

## 三.1 PR-2A（2026-12-24）客户端提醒回执携带排期代次

只改客户端，不改宿主写入口与协议（宿主侧裁决 PR-1 已完成）。GPT大人 开工裁决：旧宿主缺少 `scheduleGeneration` 时客户端可按第 1 代展示，但必须保留「字段缺失」这一信息，回执沿用空对象 `{}`；宿主明确下发正整数时才原样回传（含显式的 `1`）；字段存在但非法按协议错误处理。

1. **解析**（`client_flutter/lib/net/companion_api.dart`）
   `DueReminder` 与约定详情里的 `CommitmentReminder` 同步解析 `scheduleGeneration`：正整数照收，缺字段保持 `null`（=字段缺失），存在但非正整数抛 `FormatException`。
2. **回执**（`acknowledgeReminder`）
   返回 `ReminderAckResult`（`acknowledged` / `staleSchedule` / `scheduleGenerationRequired` / `currentScheduleGeneration`），旧宿主只返回布尔时两标志为 false。请求体仅在宿主显式下发代次时带 `scheduleGeneration`，否则空对象 `{}`。重试绑定用户当时看到的账号、AI、约定、提醒类型与代次，**不用响应里的 `currentScheduleGeneration` 自动补发**。
3. **页面**（`features/companion/schedule_screen.dart`）
   过期回执（旧代次、改期后缺代次）与幂等拒绝都不做本地确认，一律重新加载提醒列表，等用户对当前提醒再次确认；切号后的迟到响应丢弃（不重载、不写回已清除的页面）。无新增视觉元素。
4. **回归**
   契约层：缺字段/显式 1/非法值；旧代次与缺代次的两个标志；重试不改填代次。页面层：A→B→A、第三代已到期、第一代请求超时后重试仍带第一代、第三代仍可见、点击第三代才确认；切号后迟到响应丢弃。

## 三.2 PR-2B（2026-12-24）生活事实入账、短期投影与只读人格同步

目标：短期动态状态（当前心情 / 能量 / 近期关注话题 / 当前所在）不再写进人格卡，而是由生活事实事件重放出的投影按需注入提示；旧卡残留动态键一律不进提示。GPT大人 裁决：生活事实写入同一 `organism_events` 账本（`source_domain='life'`），逐 AI 开关默认关、独立于约定域，旧卡结构化读取与原始 JSON 回退共用一套动态键过滤规则；无需新表/迁移。

1. **生活事实入账**（`ai/organism/life_fact_events.dart`，`LifeEngine.tick` 内同事务调用）
   每条 `activity_log` 行（`life.activity`）与离线 `gap` 行（`life.gap`）在生活事实事务内登记一条事件：`stable_source_id` = 活动行 id（insert-only，`source_revision=1`）、`evidence_level='host_decision'`、`audience='owner_private'`、`auth_epoch` = 当前有效直连授权 revision。写入前复验实例归属、`owner_private` 用途与有效直连授权（与约定域共用 `OwnerAiDirectConsent` 探针）；`off`/无授权/已撤权零事件，生活业务行本身不受影响。载荷只含结构化标签（活动 / 心情 / 能量整数），不含叙事文本或位置名。同键异内容 → 回滚整个生活事务。
2. **短期投影**（`ai/organism/life_short_term_projection.dart`，纯函数无 IO）
   按 `instance_seq` 重放 `life` 域事件；只取有效期（初始 30 分钟，待标定）内**最新一条活动事实**投影为当前心情 / 能量 / 近期关注话题；`gap` 不改变状态也不遮蔽更早的新鲜事实；超窗或缺失一律省略（未知不编造）。重放零模型调用、零外发、零工具、零计费。
3. **`LifePersonaSync` 只读**（`ai/life/life_persona_sync.dart`）
   删除 `selfIterate` 写路径与水位写入；心跳不再产生任何人格修订。`projectedShortTerm(ownerId, aiProfileId)` 仅在 `pilot` 匹配实例、存在有效直连授权且最新事件 `authEpoch` 等于当前授权 revision 时返回投影；「当前所在」来自世界快照端口，未知省略。
4. **开关**（`JINGYU_ORGANISM_LIFE_PROJECTION`，默认关，独立于 `JINGYU_ORGANISM_COMMITMENT_PROJECTION`）
   `off` 不采集不注入；`shadow` 只登记事件、可重放，不改变提示；`pilot:<ownerId>:<aiProfileId>` 才注入提示；缺失 / 非法 / 实例不匹配一律按 off。约定试点授权不会自动扩展到生活域。
5. **旧卡动态键统一过滤**（`packages/jingyu_core/lib/src/persona_dynamic_p2.dart`）
   `personaDynamicP2Keys`（当前心情 / 能量 / 近期关注话题 / 当前所在）、`filterStoredDynamicP2`、`applyShortTermP2`。结构化层组装（`brain/owner_ai_direct_reply_observer.dart`）与 raw-JSON 回退（`models/stateless_owner_chat.dart`）共用同一条规则：存储层动态键永不进提示，短期投影是唯一动态来源，其它个人偏好照常保留；投影缺失/失败退化为全部未知。
6. **回归**（`test/life_organism_projection_test.dart` 等）
   每条活动行恰一条事件、幂等与 `instance_seq` 单调；off / pilot 未匹配 / 无授权 / 已撤权零事件；连续心跳零人格修订；投影新鲜度（新鲜 / 超窗 / 只有 gap）；shadow 只登记不注入、pilot 才注入；raw-JSON 与结构化两条提示路径都滤除旧卡动态键并注入投影值、保留个人偏好；撤权后存量事件不复活。

已知限制：30 分钟有效期与「只有新鲜活动才带当前所在」为初始口径，待真实节奏标定；真机、真实模型与长周期效果未验证。

## 四、验收（PR-1 合入前必须全绿）

- 模型生成期间取消约定 → 最终可见消息 0、主动配额消耗 0。
- 改期后旧提醒 ACK 迟到 → 新提醒仍正常待展示。
- 两个槽位同时选中同一约定 → 最终只有一条追问；宿主重启后仍只有一条。
- 未来首项计划不被说成正在发生；未来追问不提前进入模型提示。
- 重放零外部动作（fake 模型调用 0、消息 0、配额 0）；重复事件幂等；乱序/迟到不覆盖新状态；崩溃重启、切号、撤权、删源、旧备份恢复（删除水位）逐项验证。

## 五、明确不在 PR-1

- 情绪维度、身体参数、输出完整性（终止类型/截断重生成）、4096 字节装配策略、主动由头选型、规则问候处置 → PR-2/PR-4。
- 记忆三载体、经历写入、整理 L0/L1、显著性/固化/掉档、承诺候选的对话提取、边界与意愿账 → PR-3。
- 人格偏好增量（P1 可撤销）、月度探针、真实模型消融与长期试验 → PR-4。
- 客户端与世界动作第二来源回放 → PR-2。

## 六、已知限制与未验证

- 旧客户端（不回传代次的版本）在"新提醒已到点"时仍会确认当前有效排期；自 PR-2A 起客户端回执携带排期代次（宿主已下发字段），该窗口只对旧客户端版本存在。
- `group_calendar` 的 `source_commitment_id` 只校验 `status='confirmed'`，改期后群日历事件不会自动跟随新时间（未联动，另立任务）。
- 真实模型双盲、真机、自然长周期效果未验证；所有时间/预算阈值为初值，需按真实节奏标定。
- 完整共同稿 v2 与参考精读笔记保存在工单工作目录与共享 artifacts 中，不随仓库发布。
