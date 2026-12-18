# 旧库缺号盘点与删除补标规则（R3/M2，P1-01）

实现：`lib/src/messages/legacy_seq_gap_backfill.dart`、`lib/src/messages/message_seq_gap_migrations.dart`（迁移 1313）。
验收：`test/message_legacy_gap_backfill_test.dart`、`test/message_seq_deletions_test.dart`。

## 问题

1308 之前，账号离开宿主时会在**保留群**里物理删除离开者的消息但保留 `seq`，
留下真实序号空洞；当时还没有 `message_seq_deletions`，升级后的旧库里这些空洞
没有任何删除记录。差集同步与账号导出共用同一缺口判定，会把它们当成存储损坏
而整段失败（`message sequence gap` / 坏页）。

## 旧库里可用的证据（迁移 636 起，与删除同事务写入）

| 表 | 事实 |
| --- | --- |
| `owner_delete_tombstones` | `kind='message'`、`scope_key=会话`、`owner_id=离场账号`、`item_id=被删消息 id`；每个被删消息一行 |
| `owner_delete_watermarks` | 同 scope/kind，`sequence = max(该账号在该会话被删消息 seq)`；`updated_at` 为删除时刻 |
| `message_heads` | 会话已分配的最大 seq；只增不减，序号不复用 |
| `messages` | 现存行与 seq |

消息 id 是随机值，墓碑不带 seq，**无法逐条还原**被删消息的 seq；能证明的是集合。

## 守恒证明（唯一允许补标的条件）

对会话 C，令：

- `H` = `message_heads.seq`；
- `M` = `[1..H]` 中在 `messages` 里缺失的序号集合（现存消息 seq 大于 H 或计数矛盾时
  记为 `head_mismatch`，不补标）；
- `T` = `owner_delete_tombstones` 中 `kind='message' AND scope_key=C` 的行数；
- 若 `M` 中已有 `message_seq_deletions` 标记的序号记为已证明（1308+ 的删除直接写标记）。

规则：

1. `M` 为空 → `clean`，无需动作。
2. `M` 全部已有标记 → `proven`（`already_marked`），无需动作。
3. 否则，当且仅当下列全部成立，才把 `M` 中未标记的序号**全部**写入
   `message_seq_deletions`（`INSERT OR IGNORE`，`deleted_at` 取证据里最大删除时刻），
   会话记为 `proven`（`conservation`）：
   - 没有任何墓碑 `item_id` 仍存在于 `messages`（否则证据自相矛盾）；
   - `T == |M|`；
   - 每个墓碑属主都有 `kind='message'`、`scope_key=C` 的水位，且没有多余水位；
   - 每个水位 `W` 满足 `1 <= W <= H` 且 `W ∈ M`，不同属主的水位互不相同；
   - `M` 中不存在指向现存消息或越界序号的陈旧删除标记。
4. 其他一切情况 → `unresolved`：**不写入任何新标记**，只把 `gap_count`、
   `unexplained_count`、证据计数、原因与样本序号写入 `message_seq_gap_inventory`；
   差集/导出继续 fail-closed。

**为什么 `T == |M|` 就是证明**：每个被删消息的行已删除且序号不复用，所以每个被删
seq 必在 `M` 中；不同墓碑对应不同 seq。因此被删 seq 集合是 `M` 的子集且大小恰为
`T`。`T == |M|` 时两者相等，`M` 中每个空洞都是离场删除。`T < |M|`（例如 636 之前
的离场、或修复前 AI 处置删除未留墓碑）说明至少一个空洞没有证据，绝不能用部分
证据去猜其余空洞。

已发布数据的两条不变量：会话 id 随机且不复用；`message_heads.seq` 只增不减。
因此旧会话的墓碑集合不会误伤新会话，序号也不会被另一条消息复用。

## 工程生命周期（B1 `StorageUpgrader`）

- 升级名：`message_seq_deletions.legacy_gaps`；来源表 `message_heads`（主键
  `conversation_id`）；`fromVersion=1`（仅有现行删除标记）→ `toVersion=2`
  （盘点验证完成）。
- 每批一个事务：重算盘点 → 必要时补标 → upsert 盘点行 → 推进游标/计数。批大小
  默认 64 个会话（可配 1..1000），崩溃后从已提交游标续跑；重复运行幂等。
- 验证（只读重算全部会话）：所有"按证明应全部有标记"的会话必须真的全部有标记；
  不允许指向现存消息/越界序号的陈旧标记；盘点行状态与计数必须与重算一致。
  `unresolved` 会话**不阻止** cutover（它们保持 fail-closed，盘点行就是显式结论）。
- 回滚：按 B1 约定只回退读版本/写者开关，保留已证明的删除标记与盘点数据；不复活
  消息、不删除证据，读路径不受影响。回滚后该升级状态为 `rolled_back`，不再自动
  重跑。
- 启动：`MessageSeqGapUpgradeModule` 在迁移与 `storage`/`messages`/`social` 就绪后
  执行 `runAndCutover()`，失败不阻断宿主启动；有实际补标或验证失败时写一条无正文
  审计 `message.seq_gap.backfill`。运维可随时调用 `LegacySeqGapBackfill.reconcile()`
  查看按状态汇总与 `unresolved` 会话列表（`conversationId`、`reason`、计数）。
- 修复路径：`LegacySeqGapBackfill.repair()` 把升级状态重置为 `pending`、清空盘点表
  后按同一守恒规则全量重跑（幂等）。用于恢复旧备份后盘点行可能滞后、运维修复证据
  后、或需要全量重核对时；不会复活消息，也不会把未证明的空洞标成已删除。回滚后的
  升级状态只有经此显式操作才重新盘点，日常启动不会自动调用。

## 读路径与边界

- 差集与导出继续只信显式删除标记；`unresolved` 会话的坏页行为不变。
- 差集在扫描到存储末尾（`hasMore=false`）时也会检查 `(scannedAfter, head]` 的
  尾空洞：无删除记录的尾空洞返回 `message sequence gap`（此前只有下一次消息到来
  或导出才会发现）；**已有**删除记录的尾空洞维持原语义（`deletedSeqs` 随下一次
  扫描下发）。
- 修复前 AI 处置删除（`AiDisposition.delete`）经 `_sweep` 删掉 AI 在保留群的
  消息却没有墓碑/标记：现已修复为与人类离场删除同事务写水位、墓碑与序号标记。
  旧库里由旧版本该路径产生的缺口没有证据，按 `unresolved` fail-closed。
- 636 之前离场、或来源证据被外部改写的库同样 `unresolved`，不会被猜测性补标。
