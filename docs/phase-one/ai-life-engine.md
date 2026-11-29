# 阶段一：持续生活引擎默认装配与 P2 情绪联动

本切片把 M06 的规则生活引擎接入**默认宿主**：60s 心跳、持久状态、离线诚实 gap、只读生活面，并把 P2（心情/能量/近期关注）以 AI 自有身份有界写入人格卡。它不调用模型、不发消息、不写日记/动态/签名，也不改客户端与安卓离线路径；生活状态只在宿主可用时更新，宿主停止时生活暂停，重启后只写一条 gap，**不会出现“离线期间她做了很多事”的叙事**（FR-45）。

## 默认装配

- `LifeModule`（name `life`，依赖 `storage`/`accounts`/`persona`）默认注册 `LifeService` 与 `LifePersonaSync`。
- 迁移：既有的 `lifeMigrations`（602：`life_state`、`activity_log`）加入默认迁移列表；新增 Migration 611（`life_persona_sync` 水位，仅 owner/AI/时间/last_activity_id，无正文）。
- 计时器：每 60s 对所有 canonical owner↔AI 对执行一次 `LifeEngine.tick`；同一 AI 60s 内重复 tick 不追加记录。存储/身份错误只跳过该对，不拖垮宿主。
- 规则选择器：`defaultLifeRuleSelector`（纯规则、注入 `Random`），按本地时间段（默认 UTC+8，暂未接逐 owner 时区）从 15 项活动库选择活动/位置/能量/情绪/presence/专注；能量/专注 0–100 有界随机游走，夜间睡觉、白天在家庭/街区/别墅间分配。**没有 LLM 调用**。
- 离线诚实：`LifeEngine` 超过 5 分钟未心跳后恢复，只写一条 `kind=gap` 记录并记录 `gap_start`，不补造任何活动；随后按 60s 节奏继续。

## 只读生活面

`GET /api/v1/ai-profiles/{aiId}/life`（无 query/body，需真实 human bearer）：

```json
{
  "aiId": "…",
  "state": {
    "activity": "reading", "activityLabel": "看书",
    "location": "home", "locationLabel": "家里",
    "energy": 72, "mood": "calm", "moodLabel": "平静",
    "presence": "available", "presenceLabel": "在线", "focus": 80
  },
  "recent": [
    {"id": "activity_…", "kind": "activity", "at": "…", "state": {…}},
    {"id": "gap_…", "kind": "gap", "at": "…", "gapStart": "…"}
  ],
  "policy": {"heartbeatSeconds": 60, "offlinePausesLife": true, "offlineWritesOneGap": true}
}
```

- 只返回**本人名下 AI** 的状态与最近最多 20 条机器记录；跨 owner `404`、匿名/失效 bearer `401`、坏 AI ID `400`。
- `state` 在首次心跳前为 `null`；gap 记录不携带任何 activity state（客户端不能把 gap 画成活动）。
- 记录字段只有枚举、数值与时间，没有散文式叙事；中文 label 是产品固定文案。

## P2 情绪联动

- 每个新的 activity 记录（gap 不算）尝试一次 P2 更新：以 **AI 账号身份**调用既有 `PersonaService.selfIterate`，diff 仅含 `当前心情`/`能量`/`近期关注话题`，reason=`生活引擎心跳`，evidenceIds=`[activity_log.id]`。
- P0/P1 不变，P2 仍按 A1 自主；人格卡未初始化时**不自动创建**，版本冲突/锁/存储错误一律静默跳过，下一心跳重试。
- 水位表 `life_persona_sync` 限制每 AI 最多每 30 分钟写一次，避免加密人格历史无界增长；相同记录重复 apply 不会新增变更。
- 这样 P2 由真实生活状态驱动，但**不**冒充模型叙事、不产生聊天消息，也不改变其他表达面（聊天在线状态/动态/日记/签名/3D 位置仍待后续切片）。

## 可复跑证据

- `apps/host/test/life_rules_test.dart`（6 项）：15 项活动全天可达、所有状态值在范围内、夜间睡觉/白天节奏、能量/情绪有界走查、确定性、表达标签覆盖全部枚举。
- `apps/host/test/brain_liveness_host_test.dart`（生活部分 3 项，真实默认 host + 真实 SQLite + FakeClock + 真实 HTTP）：
  - 迁移/模块/服务存在，生活面初始 `state=null`、`recent=[]`，跨 owner 404；
  - 一次 tick 写入 activity，生活面读取同一条；60s 内重复 tick 不追加；
  - 10 分钟后恢复只写一条 gap，`recent` 含 gap 且 `gapStart` 为上次活动时间，无 state、无补造活动；
  - 初始化人格后由心跳写 P2：人格卡 P2 出现 `当前心情`/`能量`/`近期关注话题`，人格历史新增一条 `selfIterate`（P0/P1 diff 为空、证据=真实 activity id）；30 分钟内重复 apply 不新增历史。
- 既有 `life_engine_test.dart`（13 项）、`social_level_test.dart` 等保持通过；全仓结果见 PR / 验证记录。

## 明确缺口（不把“装配了”说成 FR-42 完成）

- 无 LLM 价值节点：晨间规划、事件总结、日记、主动消息、朋友圈、串门决策、状态签名均未接；无额度耗尽退规则模式的实际接线。
- 无生活事件驱动的主动 S1 轻消息（“刚浇完花”），也未接静默窗/主动上限/社交等级/预算 B3。
- 无客户端生活面（聊天在线状态、动态、日记、签名、3D 位置联动）；Android 端没有新功能入口，离线独立运行不受影响。
- 规则选择器时区固定 UTC+8，B0/B4 预算层、跨设备一致的 presenc/位置同步、真机与真实宿主联调未做；`life_state` 的在线状态尚未被聊天页消费。
- P2 写入是规则文案（心情/能量/活动 label），不是模型生成的情绪叙事；与 FR-41 P1 自迭代流水线（复盘→小模型评估→diff）无关。