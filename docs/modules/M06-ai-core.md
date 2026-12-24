# M06 · ai_core：人格、记忆、档案、日记、约定、生活引擎、社交等级

> 依据：v4.2 FR-41～45、FR-49～56、AC-04～09/28；口径 A-1、A-6、A-7、A-10、B-2、B-3、B-4、C-3。依赖：messages、social、models。
> 本模块较大，可拆成多个 PR，每个 PR 一个子目录。

## 子目录

```text
apps/host/lib/src/ai/
  persona/    人格卡、三层自迭代、锁定、变更历史与撤回
  memory/     采集闸门、分类、状态机、检索、跨用户来源
  profile/    关于我档案、重要日子
  diary/      日记生成
  commitments/ 约定与日程候选
  life/       60s 心跳、活动库、gap 记录
  social_level/ L0–L4
  inbox/      AI 提议收件箱
```

## 关键接口

```dart
abstract class PersonaService {
  Future<Result<PersonaCard>> current(AiId ai);
  /// 自迭代：AI actor 只能写 P2；触及 P0/P1 或 replaceV2 一律拒绝（2026-12-24 修订）。
  Future<Result<PersonaChange>> selfIterate(AiId ai, PersonaDiff diff, {required String reason, required List<String> evidenceIds});
  Future<Result<void>> lock(AccountId operator, AiId ai, {required bool locked});
  Future<List<PersonaChange>> history(AiId ai);
  Future<Result<void>> revert(AccountId operator, String changeId);
  Future<Result<PersonaChange>> edit(AccountId operator, String changeId, PersonaDiff replacement);
}

abstract class MemoryService {
  /// 先 MemoryPolicy.collectionDecision；deny 时返回 Ok(null)，什么都不写。
  Future<Result<MemoryItem?>> capture(MemoryCandidate candidate);
  Future<Result<void>> transition(String memoryId, MemoryStatus to, {required AccountId actor});
  /// 检索：只返回 MemoryPolicy.mayInject 为 true 的条目。
  Future<List<MemoryItem>> retrieve(AiId ai, {required AccountId talkingWith, required String query, int topK = 8});
}
```

## 规则

1. 人格（**2026-12-24 人格重塑修订，取代原 A-1 的"P0/P1 可自迭代"**）：P2 完全自主；P0/P1 与 `replaceV2` 整块替换只有 owner 能写，AI actor（`selfIterate`）无论是否锁定都只能写 P2，触及 P0/P1/replaceV2 一律 `forbidden`，混合补丁原子拒绝（不落版本、不落历史）。核心身份保护落在写入入口，独立于任何投影/功能开关。每次变更写 `persona_history`：diff、原因、证据 id、时间。人格页可看每次改了什么，可撤回、可修改。P0 新含义只能 AI 提议、宿主校验、主人逐项确认。见 [人格与拟人化重塑](../persona-rethink-2026-12-24.md)。
2. 记忆采集：先跑 `MemoryPolicy.collectionDecision`，"别记/别外传"命中则不落库（口径 A-7）。再 `resolveTier`、`initialStatus`。已实现于 `jingyu_core/memory.dart`，**直接调用，不要重写**。
3. 跨用户（口径 A-6、B-2）：`retrieve` 时，除当前用户的私聊与群 scope，还检索其他人私聊中 `about_account_id == talkingWith` 的 active 条目，注入时加前缀"某某跟我说过"。T2 永不跨用户，T1 确认前不跨用户。
4. 日记（口径 C-3）："仅自己可见"指 AI 自己；主人查看要 AI 同意（走收件箱）；其他用户不得申请。跨用户内容生成的日记、档案摘要、`query_about_me` 只对 AI 和主人可见；敏感内容不送模型，脱敏后可送。
5. 生活引擎：60s 规则心跳，不调 LLM；LLM 只在 v4.2 FR-42 列出的节点调用，且记入 B0 层。每条活动写 `activity_log`，**M07 的 S1 要靠它判断能不能说"刚浇完花"**（B-1 第 5 条）。
6. 离线：宿主恢复后只写一条 gap 记录（FR-45），错过的定时项按 B-4。
7. 目标验收（口径 A-10）：每周向主人推送一次"她最近能接住话题吗/有没有变笨"，结果存 `quality_feedback`。
8. 社交等级：改 L0 时取消该 AI 所有排队中的主动任务，1 分钟内生效（口径 C-5）。

## 阶段一装配状态（生活引擎 + P2）

`LifeModule`（name `life`）已默认装配：每 60s 对全部 canonical owner↔AI 对执行 `LifeEngine.tick`，`lifeMigrations`(602) 进默认迁移列表；`defaultLifeRuleSelector` 为纯规则（注入 Random，默认本地 UTC+8），15 项活动库维护活动/位置/能量/情绪/presence/专注。离线恢复仍只写一条 gap，不造离线活动。新增 Migration 611 水位表与 `LifePersonaSync`：用 AI 账号身份经既有 `PersonaService.selfIterate` 只写 P2（`当前心情`/`能量`/`近期关注话题`，证据=activity id），每 AI 最多 30 分钟一次；P0/P1 不变，人格未初始化时不自动创建。只读 `GET /api/v1/ai-profiles/{aiId}/life` 返回本人 AI 的 state 与最近 ≤20 条 activity/gap（gap 无 state），跨 owner 404。仍缺 LLM 价值节点、主动消息/静默窗/B0 记账、客户端生活面与逐 owner 时区；AC-09 仍为部分。详见 [阶段一说明](../phase-one/ai-life-engine.md)。

## 验收

- [ ] A-1（2026-12-24 修订）AI actor 写入 P0/P1 或 `replaceV2` 一律返回 forbidden（未锁同样拒绝，混合补丁不留版本/历史）；AI 写 P2 仍可；owner 编辑/锁定/回退/替换 v2 正常；撤回恢复上一版。
- [ ] AC-05 "别记"的内容在库里、检索日志里、导出里都找不到。
- [ ] AC-05 拿不准的进 T1 pending；pending 不出现在 `retrieve` 结果里。
- [ ] AC-05 T2 不出现在别人的上下文、导出、朋友圈。
- [ ] B-2 A 对 B 的 AI 说的关于 B 的事，B 与该 AI 对话时可被检索到，且带来源前缀。
- [ ] AC-04 改 L0 后 1 分钟内不再有任何主动行为。
- [ ] AC-07 无素材当天跳过日记并记 `skipped_reason`。
- [ ] AC-09 心跳运转；额度用尽退回规则模式；离线恢复只记 gap。
- [ ] AC-28 提议收件箱汇总全部待决事项；未批准不生效；过期失效留审计。

## AC-12 生图审批与日记配图（2026-12-07）

- Migration 620 为日记增加 `attachment_id`/`generation_id`；批准后日记投影恒含
  `attachmentId`、`generationId`、`generated`、`generatedLabel`（`生成`）。
- Migration 621 建立 `companion_image_approvals`：生产者登记的日记/朋友圈配图先
  pending，标题/详情/载荷全部 AES-GCM 加密；同一 generation 最多一条 pending。
- 收件箱新增 `image_approval` 类型（`image_approval:<id>`）：approve 在同一事务内
  调用组合层 applier 写日记配图或发布 AI 生成朋友圈，reject/expire 不落任何产物；
  朋友圈的 AI 附件复制在事务外准备，失败保持 pending 可重试。
- 日记正文/配图仍默认私密，只有 owner 获同意后可见；原图字节经 M05 生图附件路由。

