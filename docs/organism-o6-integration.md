# 有机体 O6：装配、存储、撤权与迁移

当前 rebase 基线：`main@a0a61e53`（含 #515/#516/#517）；首次续作基线 `main@a7e523f3`（V2 #511、发布 V2 跟进 #512），初始 O6 基于 `main@69420f0e`。开工口径经 GPT大人 2026-12-27 13:23 裁决批准（回复 `om_x100b7c3e45b3bcacc2944c762a35595`），第 5 点明确为「动作偏好默认不随 v2 包迁移，旧备份恢复必须重放撤权」，本单不扩展偏好导入映射；2026-12-28 续作已在开工前再次单独向 GPT大人 询问 O6 续作与 CI 处置口径。

## 1. 范围

**交付**：宿主侧 `OrganismModule` + `composeOrganism`，在 `defaultModules` 末尾追加，经 `HostServices` 登记四个服务；迁移 `1338`；复用 B1 `StorageUpgrader` 的幂等回填与游标；E1 导出域声明与 E2 离开清理/水位；两类撤权证据与恢复重放/校验。

**明确不做**：O7 的事件收件/认领/审批/派发/动作回执（不建 `ai_event_inbox`/`ai_life_goals`/`ai_life_steps`/`ai_effect_receipts`）、真实动作执行、O9–O13 场景与卡面 UI、O14 导入/备份接续演练。O2/O3/O4/O5 原型代码不改。零模型调用、零消息投递、零计费请求、零 O7 业务写入。

## 2. 表与版本语义（迁移 1338）

编号：main 已用至 `1337`（PR-4B），无在途 PR 占号；提交前再次复核。`1338` 在 `defaultMigrationPlan` 末尾追加，`SqliteDatabase.open` 按 version 排序执行，DDL 与 `schema_migrations` 行同事务提交，失败整段回滚不留半张表。

| 表 | 主键 | 说明 |
|---|---|---|
| `ai_state_heads` | `(owner_id, ai_profile_id)` | `view_rev`（视图版本）、`revision`（行级 CAS 修订）、`auth_epoch`（投影构建时的授权代次）、`persona_rev`、`catalog_rev`、`source_cursors`（JSON 来源水位）、`init_receipt_id` |
| `ai_instance_init_receipts` | `(owner_id, ai_profile_id, request_id)` | 初始化幂等回执（`receipt_id`、`auth_epoch`、`persona_rev`、`created`、`as_of`）；与首次 head 创建同事务写入 |
| `ai_action_preferences` | `(owner_id, ai_profile_id, action_id, scope_id)` | 只存 O2 新动作（`voice.listen`/`voice.read`/`favorite.read`/`world.sit`）的 `preference`（allow/ask/disabled）、`revision`（偏好修订）、`auth_epoch` |

三表均有 `owner_id` 与 `ai_profile_id REFERENCES ai_profile(id)`，不带指向其它 O 表的 FK，因此离开清理的 `_sweep` 可以从账号与 profile 两条路径独立删除，不会互相外键阻塞。既有域开关（主动、记忆、召回、回复偏好等）**不复制进新表**，仍由原域服务持有。

- **`auth_epoch`**：适配 `owner_ai_direct_grants.revision`（与既有 organism 账本一致，无授权=0）。组合根 `HostOrganismAuthorization` 用 `OwnerAiDirectConsent.resolveForAiInTx` 判定 `activeGrant`（canonical 会话、enabled=1、双方未禁用、operator 在、未拉黑）。
- **`persona_rev`**：只取 `persona_history` 中 `kind IN ('initialize','edit','revert','lock')` 的 `MAX(version)`（P0/P1 身份版本）。`selfIterate`（P2 实时态心跳）单独变化**不推进** `persona_rev`——不把 P2 心跳 bump 的 `persona_cards.version` 当身份版本。
- **`source_cursors`**：已提交来源水位（当前为 `organism_events` 的 `MAX(instance_seq)`，按 JSON 键排序编码）。
- **身份/档案映射（`OrganismInstanceService.resolveInstance`）**：只信 principal `ownerId` + profile id / AI 账号 id（都传必须一致）。必须恰好一行命中 `ai_profile`（有效）+ AI `account(kind='ai', disabled=0)` + `ai_operator` + 人类 `account(kind='human', disabled=0)`；缺失、歧义、跨 owner 一律 `notFound`。`ai_profile.account_id` 提供账号键域 ↔ `ai_profile_id` 的 1:1 映射，调用方无需按卡名/模板/客户端 resident id 猜身份。

## 3. 幂等初始化与版本头服务

- `initializeInstance`：在**同一个 `BEGIN IMMEDIATE` 事务**里先查后插（不依赖 `ON CONFLICT` 的 `changes()`，规避 SQLite upsert 内部操作干扰 `changes()` 的已知陷阱）：
  - 同 `(owner, profile, requestId)` 重放：返回原回执（`replayed=true`、`created=false`）与当前 head，不改写状态。
  - 首次创建：插入 head（`view_rev=1, revision=1`）与回执（`created=true`）→ 两者要么都在，要么都不在（崩溃回滚不留半截回执）。
  - 实例已有 head、换 `requestId` 再初始化：插入新回执但 `created=false`，head 不重置；并发多 `requestId` 初始化最终只有一份 head。
- `OrganismStateHeadStore`：
  - `reconcile`：有效授权时比对头与当前 `auth_epoch`/`persona_rev`/`catalog_rev`/来源水位，不一致才 CAS 推进（`view_rev` 与 `revision` 递增）；撤权时返回 `revoked` 且不写；若存储头 `auth_epoch > current`（旧快照覆盖后出现的代次回退）返回 `epoch_regression` fail closed。
  - `updateHead`：要求 `expectedRevision` + `expectedAuthEpoch` 同时匹配，且在事务内重验归属、有效授权、写者门。冲突返回最新值放在 `Failure.details`，**只有当前读取权限校验通过（`activeGrant=true` 且归属为 principal）才给出**；撤权后一律只给 `notFound`，不外带任何值。

## 4. 动作偏好、撤权与 CAS

- **安全默认**：没有存储行（或行 `auth_epoch` 与当前代次不一致）时，回退 O2 `Capability.defaultPreference`（四个动作当前均为 `ask` 需确认），绝不默认 `allow`。
- **双版本校验**：`expectedRevision`（偏好修订，未设置=0）与 `expectedAuthEpoch`（直连授权代次）分开核验。写入事务内重验归属、`activeGrant`、当前修订与写者门。同 epoch 同值幂等写不递增修订。
- **撤权保留**：日常撤权/改绑/拉黑不物理删除偏好行。撤权后 `read` 返回 `unavailable(grant_required)`，旧 epoch 的行 `isStale=true`（`auth_epoch_mismatch` 回安全默认）。A→B→A（授权→撤权→重开）：重开产生更高 `revision` 即新 epoch，旧请求带旧 `expectedAuthEpoch` 必失败，旧 `allow` 不继承；新开启权限从下一轮由主人显式重新设置。
- **回退可读、撤权保留**：`writer_enabled=0`（未 cutover / 校验失败 / `rollback`）时 `read` 仍可返回结果但标 `readOnly=true`；其中旧 `allow` 不直接显示为可执行放行（显示 `confirmationRequired`、`reason='upgrade_read_only'`），而 `disabled` 撤权仍然返回 `ownerDisabled`。写路径全部拒绝。

## 5. B1 回填与升级生命周期（`OrganismStorageUpgradeService`）

复用 `StorageUpgrader`，升级名 `organism.instance_state_heads`，源表 `ai_profile`（单列主键 `id`），版本 1→2，默认批大小 64：

1. `register`（幂等）→ `run`（有界批次；每批在 B1 同一事务内 ensure head + 推进游标与计数）→ `verify` → `cutover`。
2. `apply`：逐行按规范归属 JOIN 解析唯一 owner（0 行缺失或 >1 行歧义都跳过）；只为当前有效实例建初始头与 `request_id='backfill'` 的回执（首次 head 与回执同事务）。已存在的头绝不重置。
3. `verify`：全量比对「当前唯一有效归属的实例集合」与 `ai_state_heads`：期望数与实际有效头数一致（`effectiveRows == observedRows`）、孤儿/旧归属残留头为 0（`orphanCount`）、每个头的 `init_receipt_id` 在回执表存在且无重复键（`referencesOk`）、`PRAGMA integrity_check == ok`、`EXPLAIN QUERY PLAN` 走主键索引、确定性样本摘要非空。
4. 回填期间**新增档案**（如主键排在游标之前，纯游标分页会漏）：`runAndCutover` 在首次 `verify` 不通过且尚未 cutover/回滚时，重置游标做一次有界全量幂等重扫（最多 `maxRepairPasses=2` 次），再 `verify`。因此最终 `cursor == MAX(ai_profile.id)`、修复全扫后的 `processed == COUNT(ai_profile)`。已 cutover 或已回滚的升级**不会**被修复重扫或 `runAndCutover` 覆盖（尊重运维回滚）。
5. **归属变化**：回填期间未处理档案改绑后按新归属建头（旧归属不建）；若 cutover 前已存在的头因改绑成为孤儿，`verify` 计 `orphanCount>0` 失败、不 cutover（fail closed），清理孤儿后再次 `runAndCutover` 即可通过。
6. `cutover` 幂等（B1 原行为）；`rollback` 只回退 `read_version` 到 1、`writer_enabled=0`、置 `rolled_back`，保留全部 head/回执/偏好行（含撤权 disabled 行）与游标。
7. 宿主启动自动执行上述幂等流程，升级游标、状态与事件均留在 `storage_upgrade*` 表；不写入共享管理员 `AuditLog`，避免系统启动任务污染管理员操作审计台账。

## 6. 撤权证据与恢复重放（E2）

**证据类型**（`evidence_outbox.dart` `EvidenceKind` 与 `1338` 触发器逐字一致）：

- `organism_grant_revoked`：`{owner_id, ai_profile_id, auth_epoch}`。由 1338 触发器写入：
  - 显式 UPDATE `owner_ai_direct_grants` 置 `enabled=0` 且（原 enabled≠0 或 revision 增加）；
  - 307/505 既有触发器导致的失效：在 `ai_operator`（UPDATE/DELETE）、`account`（disabled/kind UPDATE）、`ai_profile`（id/account_id UPDATE、DELETE）、`account_blocks`（INSERT、blocker/target UPDATE）源表上各设触发器（宿主未开 `recursive_triggers`，级联触发不可靠；用 `CASE WHEN r.enabled=1 THEN r.revision+1 ELSE r.revision END` 在两种触发顺序下都得到失效后的新代次）。即使两条路径重复留证，重放按 MAX 合并，天然幂等。
- `organism_action_revoked`：`{owner_id, ai_profile_id, action_id, scope_id, preference, revision, auth_epoch, updated_at}`。由 `ai_action_preferences` 触发器在以下情形写入：
  - UPDATE 变严（allow→ask/disabled、ask→disabled）；
  - INSERT 首行即 `disabled`（相对安全默认 ask 的收紧）；
  - 已启用 grant 的 `revision` 递增（含重复 open/重新启用）会使旧代次偏好失效，此时把已存在的 `allow` 行以 `ask`、新代次和 `revision+1` 记一条收紧证据。
  放宽不留证。校验器拒绝 `preference='allow'`、非法代次或修订。恢复时只收紧，旧 `allow` 不会随旧授权复活。
- **缩减 schema 兼容**：1338 开头用 `CREATE TABLE IF NOT EXISTS evidence_outbox`（与 1333 定义逐字一致）兜底，确保跳过 1333 的部分迁移测试/旧缩减库里，触发器不会让 `owner_ai_direct_grants` 更新或 `ai_profile` 删除因缺表失败；正常完整计划下该语句是 no-op。离开清理里的 O6 删除水位同样通过既有 `advanceInTx` 的缺表跳过逻辑安全降级。

以上证据由既有 `EvidenceSyncer` 从 `evidence_outbox` 同步进独立证据日志 `evidence.sqlite`（不在 dataDir、不在快照 tar 内）。

**恢复重放**（`RestoreEvidenceReplay.replay`）：

- 授权撤权重放：把恢复库 `owner_ai_direct_grants` 对应行 `enabled` 置 0、`revision` 取 `MAX(revision, 证据代次)`（行不存在本身即无授权）。只收紧、幂等，与顺序无关。
- 动作收紧重放：合并语义为 `(preference 取更严格者, revision 取 max, auth_epoch 取 max, updated_at 取较大值)` —— 这是半格合并（交换/结合/幂等），因此重复与不同先后顺序收敛到同一状态。行不存在则插入收紧后的值（不插入 allow）。
- 幂等计数：`RestoreReplayCounts.organismGrantRevocations` / `organismActionTightenings` 只计实际收紧/改写的行数，重复重放为 0。
- **离开与收紧同批证据**：离开 purge 仍先于普通证据重放执行；对 `account_departed` 覆盖的 owner，O6 授权与动作证据完成表存在性校验后跳过，不为其回插偏好（delete 时 profile 已删，retain/transfer 时也不得复活个人偏好）。最终断言同样对离开者跳过 O6 行存在性检查。

**只读待核与最终断言**（`RestoreVerifyService`）：

- 恢复目录通过既有 `RestoreDataDirGuard` 与 `RestoreReadOnlyModule` 保持只读屏障（不打开 DB、不启动写模块，只暴露恢复状态路由）；只有全部步骤与 `_postReplayAssertions` 通过才写 `verified.json`。
- 证据门禁：既有的 `verifyEvidenceForRestore`（连续性、覆盖快照证据序号、防裁剪）+ 本单新增两处显式检查：`replay` 要求 `events.last.seq == evidenceHeadSeq`（防尾部缺事件），`_postReplayAssertions` 逐条检查 `event.seq` 严格升序连续且末条等于 `head`。
- O6 断言：
  - 若出现 O6 撤权证据但恢复库缺 `ai_action_preferences`（或 `owner_ai_direct_grants`）→ 重放抛 `organism_tables_missing`，最终断言报 `organism_tables_missing`，不写 `verified.json`（只读待核）。旧快照没有 O6 表且没有 O6 证据 → 正常恢复（O6 表由后续启动迁移 1338 创建，实例状态按实例重建）。
  - 每条 `organism_grant_revoked`：恢复库授权行不存在（无授权）或 `enabled=0 && revision >= 证据代次`（`organism_grant_not_revoked`）。
  - 每条 `organism_action_revoked`：对应行存在，偏好严格度不低于证据严格度且 `revision >= 证据修订`（`organism_preference_widened`）。

## 7. E1/E2 处置规则汇总

| 对象 | E1 v2 导出/导入包 | 恢复旧备份（E2） | 离开清理（E2） |
|---|---|---|---|
| `ai_state_heads` / `source_cursors` / `ai_instance_init_receipts` | 不随包迁移；`exportDomainCapabilitiesV2` 新增 `organismInstanceState`（不支持，v2 预检 `state='unsupported'`） | 快照保留既有 head/回执；授权撤权仍由 grant 证据重放为失效，但旧 `auth_epoch`/`persona_rev`/来源游标当前不在此重放中改写。需在 O7 首次消费前 reconcile/重建；此归属正在向 GPT大人确认，本 PR 不宣称已完成（见 §8） | 三张表均清理；同事务推进 `owner_delete_watermarks`（`scope_key` 为 `organism:state`、`organism:preferences` 及 `organism:state:<profileId>` 等，`kind='owner'`），只留防复活最小凭证 |
| `ai_action_preferences` | 不随包迁移；`organismActionPreferences` 显式不支持并说明重新授权要求；新实例按安全默认（ask）初始化、主人重新设置与授权 | 快照中的行会被重放的撤权证据收紧（绝不恢复旧 allow）；头与游标按实例重建 | 同上 |

v1 导出能力表未改动（保持老包与老预检语义）。导入侧无需新增解析：v2 包中这两个域 `state='unsupported'`（不携带文件），`import_package._evaluate` 只对 `included/partial` 的非支持域报 `domainUnsupported`；伪造携带 O6 文件的包会按 `domainUnsupported` fail-closed 拒绝。

## 8. 验证与限制

- 本地验证：host `dart analyze --fatal-infos`、改动文件 `dart format --set-exit-if-changed`、架构门禁 `check_imports.py --fail-on-new`（0 new edges）、O6 新增测试与 B1/E1/E2/授权/人格相关回归（结果见 PR 描述）。
- **未验证 / 不在本单**：真实设备与真机升级/回滚、真实模型/语音/世界外部调用、O7 的认领派发与业务写入原子性、O14 的多档案导入冲突报告与恢复后接续、O15 的六主线真机签收。E1 换机导入后的实例头重建与偏好重新授权属于目标端流程，本单定义表/域规则与测试直接覆盖存储与恢复侧，不做导入包演练（O14）。
- **恢复后状态头限制**：恢复库保留快照中的 `ai_state_heads`（含旧 `auth_epoch`/`persona_rev`/`source_cursors`）与初始化回执，已 `verified` 的 B1 升级不会自动重扫重写；恢复重放已保证旧授权被撤权、旧 `allow` 被收紧，且当前无 O7 消费者。O7 首次消费前必须按当前授权代次与归属 reconcile/失效这些头；是否在本 PR 立即重建已单独询问 GPT大人，未获答复前不改写该语义。
