# R3/E2：备份、离开清理与隔离恢复（FR-64 / NFR-11 / AC-15）

- 基线：`main@8e99eb16`（E1 PR2 #494 + 人格 PR-2A #495 合入后的最新主线）。
- 分支：`agent/r3-e2/continue-r3-9fbd3809b5ad`。
- 范围：宿主侧单 PR；每日一致性快照与 30 天轮转、离开清理（冻结 → 撤权 → 清理 → 回执）、独立证据日志、隔离恢复/重放、未验证恢复目录的只读守卫、T0–T3 阻断故事。
- 不在本片：真实设备/真实第二物理盘/外部 `age` 真实加解密/真实远端服务（按 GPT 裁决标未验证边界）；客户端 UI 无改动。

## 迁移 1333

`apps/host/lib/src/lifecycle/backup_migrations.dart` 导出 `backupMigrations`，已在 `composition/migration_plan.dart` 注册（紧接 1332；1330/1331 已被人格 PR-1 占用）：

- `backup_snapshots`（含 `rotated_at`）、`backup_rotations`、`backup_drill_runs`；
- `evidence_outbox`、`evidence_checkpoint`、`delivery_tombstones`；
- `departure_jobs`（`frozen|cleaning|done|failed`）；
- `departure_ledger` 增量列 `departed_at/rotation_due_at/state/progress_json`；
- `deletion_receipts` 增量列 `pending_cleanup_json/failed_json/retention_state`；
- 同事务证据触发器：删除墓碑/水位、seq 删除、离开、账号停用、设备/refresh 令牌撤销、成功投递回执、agent 写回回执镜像进 `evidence_outbox`。

触发器在本仓库 SQLite 版本下拆分为 `AFTER INSERT` / `AFTER UPDATE` 两个独立触发器。

## 路由（只追加）

| 方法 | 路径 | 权限 | 说明 |
|---|---|---|---|
| POST | `/lifecycle/backup/snapshots` | admin | 运行一次每日快照（同 UTC 日已 `verified` → no-op；请求体必须为空） |
| POST | `/lifecycle/backup/rotate` | admin | 轮转：先核验最新 `verified` 快照，再按 30 天/离开到期清理，案卷写 `backup_rotations` |
| POST | `/lifecycle/backup/drill` | admin | 对最新未轮转 `verified` 快照执行隔离恢复演练并写 `backup_drill_runs` |
| GET | `/lifecycle/backup/status` | 已登录 | 只读安全摘要（状态/时间/序号/数量；不含路径、摘要、正文） |
| GET/POST | `/lifecycle/departure/job` | owner（当前账号） | 查看/恢复自己的离开作业（离开撤销授权前可用）；GET 无作业返回 200 `state:'none'` |
| GET/POST | `/lifecycle/admin/departure/{accountId}/job` | admin | 运维查看/恢复指定账号的离开作业；GET 无作业返回 200 `state:'none'`（稳定可核对语义，无内容）；账号离开后 token 已失效，恢复必须走此路由 |
| GET | `/lifecycle/restore/status` | public（仅只读恢复宿主） | 未验证恢复目录启动时返回 `pendingVerification` 原因；不暴露用户内容/路径 |

离开现有 `GET /lifecycle/departure/survey`、`POST /lifecycle/departure` 保持原路径与旧回执字段；回执只增量扩展。

## 备份与轮转

- **每日调度**：`LifecycleModule.start()` 按 `BackupConfig.scheduleTime`（默认 03:30）安排定时任务；启动时若当天时刻已过会立即补跑（`runDaily` 同 UTC 日幂等）。备份未配置时为空操作。
- **快照步骤**：证据同步闸门（`evidence_checkpoint.synced_seq == max(evidence_outbox.seq)`）→ 独立只读连接 `VACUUM INTO` 一致性库（WAL 安全、校验 `integrity_check`、无 `-wal/-shm`）→ 同一时点媒体清单（附件 + 已上传 VRM 字节，A4 `export` 持有冻结回收）→ 严格白名单 tar（`host.sqlite`、`host.sqlite.kek`、`manifest.json`、`media/**`、`vrm/**`）→ `age` 加密（失败/缺失 → 真实失败，绝无明文回退）→ 第二物理磁盘卷守卫（同卷拒绝，操作者显式覆盖才记台账）→ 隔离验证端口（未注入 → 保持 `created`，`verification_unavailable`；不满足轮转前提）→ 可选远端只推密文并回读核验 SHA-256。
- **设备本地模型**不进入备份；服务端已上传 VRM 字节与索引纳入（含 `backup_excluded=1` 的已发布模型；`excludeVrmFlagged=true` 可显式排除；草稿不纳入并计数）。
- **台账细节**：`backup_snapshots` 额外含 `rotated_at`（已轮转出的快照保留台账审计，存活判定为 `rotated_at IS NULL`）；A4 持有使用 `holder_kind='export'`（`reclaim_holds` 的 CHECK 仅允许 upload/download/export/generation）；`pruneBefore(seq)` 语义为 `seq >= 0` 时裁剪 `entry.seq <= seq`（仍被存活快照需要的后继证据保留），`seq = -1` 表示无存活快照、全部裁剪；无验证端口或验证结果 `pendingVerification` 时快照保持 `created`（原因 `verification_unavailable`/`pending_verification`），绝不成为轮转前提；配置远端但推送/回读失败时快照置 `failed`、`remote_verified=0`、保留本地密文，后续轮转复核远端摘要失败会中止并标记最新快照失败。
- **轮转**：最新 `verified` 快照必须存在、本地密文摘要一致（启用远端时远端也一致）才允许删除；30 天保留且永不删除最新已核验快照；AC-15 对 `departure_ledger.rotation_due_at <= now` 的账号删除所有 `created_at < departed_at` 的快照（含最新），把 `deletion_receipts` / `departure_jobs` 的 `retention_state` 置 `rotated`；证据日志只裁剪所有幸存快照都不再需要的 `seq`。
- **生产验证端口边界**：`RestoreVerifyService` 的 `age` 身份只由操作者经 stdin 提供，宿主配置/备份中不含身份；因此默认装配目前只注入加密、证据同步、A4 持有、卷守卫与可选远端，**未注入验证端口**。未注入时快照保持 `created` 且轮转拒绝（fail-closed）。真实 `age` 身份验证/演练属于 GPT 批准的未验证边界，正式部署验收保持待验。

## 离开清理（FR-64 / AC-15）

`SqliteDepartureStore` + `DepartureJob`（`departure_jobs`）持久化状态机：

1. **预检**（回滚式完整删除计划）：拒绝（管理员仍有 AI、无可接管运营者、不可变历史引用等）发生在任何冻结/撤销/作业行之前，零副作用、无回执。
2. **冻结**（短事务）：`proactive_slots` 取消、待领 `proactive_attempts` revoke、`agent_schedules` 禁用并递增代次、排队/运行中/待审批 `agent_runs` 取消、待审批过期、B1 `durable_tasks` 取消并写事件。
3. **撤销**（短事务）：账号 `disabled=1`、删除 `refresh_token`、失效设备访问令牌（保留行以便清理计数）、撤销 `execution_grants`。
4. **清理**（单事务）：复用既有 `SqliteDepartureStore._execute` 的真实逐资源删除；水印/墓碑/seq 删除同事务；仍被有效 `content_refs` 引用的共享附件保留（行+blob+引用+lifecycle），独占附件删除；修复了表驱动兜底误删保留共享附件的隐患。
5. **回执**：删除 blob 后单事务写 `deletion_receipts` + `departure_ledger`（insert→update 以触发 `account_departed` 证据一次）+ `departure_jobs.done`；审计恰好一次；重复 `depart` 返回已存回执，不重复清理/审计/证据。

回执只含计数与类别，不含正文/密钥；兼容旧字段并新增 `receiptId/departedAt/cleaned/pending/failed/retentionState/retention`。`cleaned` 列出各域真实处理数量与冻结/撤销计数；`pending` 列出保留的共享附件（原因）、备份待轮转、未配置媒体目录等；`failed` 列出 blob 删除失败的真实原因。

恢复/重试：`GET /lifecycle/admin/departure/{accountId}/job` 查看；`POST` 同路径（或 owner 路由）调用 `resumeDeparture`，从缺失步骤继续，已 done 任务仅在存在失败 blob 时重试 blob，不重复清理/审计/证据。

## 独立证据日志与隔离恢复

- **独立证据日志**默认 `<backupRoot>/evidence/evidence.sqlite`，位于 `dataDir` 之外、任何 tar 之外；`evidence_outbox` 由同事务触发器填充；同步器在快照步骤 0 / 离开后把事件追加到独立日志（连续 seq，无空洞；同 seq 冲突 fail-closed）。条目不因 30 天快照保留期删除，只在安全时裁剪。
- **隔离恢复**（`RestoreVerifyService`）：隔离工作目录（非活数据目录、非符号链接、空目录/0700）→ 归档摘要 → 解密（生产 `AgeRestoreDecryptor` 从 stdin 读身份；请求/环境/日志均不含身份）→ 严格 tar 白名单 → SQLite `integrity_check` + KEK 解 DEK → `foreign_key_check` → 媒体计数/SHA-256 → 独立证据门禁（日志存在、结构有效、`[base..head]` 连续、`head >= snapshot.evidence_seq`、`base <= evidence_seq+1`；否则 `pending_verification`，工作目录保持未验证/只读）→ 单事务重放（删除水位/墓碑/seq 删除、离开与撤权、成功投递回执/写回凭据，槽位不存在写 `delivery_tombstones`；`account_departed` 幂等）→ 对齐证据外发箱/检查点 → 最终断言 → 写 `verified.json` 并把 `restore_state.json` 翻为 verified。
- **崩溃恢复**：`restore_job.json` 记录步骤与状态；从任一步骤边界中断后 `resume(workDir)` 从缺失步骤继续，已验证任务二次 resume 为 no-op；未验证目录不会写 `verified.json`。演练工作目录位于 `<backupRoot>/drills/<drillId>/restore`（保留 `verified.json` 供人工核查，不在活数据目录内）。
- **宿主守卫**：`buildHost` 启动前调用 `RestoreDataDirGuard.inspect(dataDir)`。带恢复标记但未验证（缺/坏 `verified.json`、标记不一致、`host.sqlite` 缺失等）时不打开数据库、不启动任何模块与调度/代理/投递，只挂载公开只读 `GET /lifecycle/restore/status` 返回 `pendingVerification` 与原因码；没有任何写路由。未带恢复标记的普通目录/已验证目录正常启动。
- **缺失模型**：离开者 VRM 字节在重放中被清除并如实列入 `mediaMissing`，恢复后按默认形象回退；合法共享附件与 B 的内容可通过计数+摘要校验并读取。
- **真实 age/第二磁盘/远端**：仅以测试标记密文、假卷探针、目录型远端模拟；真实 `age` 二进制往返与真实第二物理盘/远端服务未验证。

## 验证（实际执行）

完整结果见 `docs/r3/e2/verification.md`；核心数字：

- 备份/迁移/清单/tar/age/远端 7 文件：**84 passed / 1 skipped / 0 failed**（skip = 真实 `age` opt-in，显式标 UNVERIFIED）。
- 恢复/证据/重放/阻断 `e2_restore_*` 4 文件：**19 passed / 0 failed**，含 T0–T3 阻断故事 **5/5**（T3 覆盖 7 个崩溃边界）。
- 离开作业 + T1：**20 passed / 0 failed**（T1 1 项含在内）。
- E2 路由（7）、只读恢复宿主守卫（2）、启动补跑调度（1）：**10 passed / 0 failed**。
- E2 集成 + 受影响既有生命周期/迁移/装配套件：**46 passed / 0 failed**；迁移/装配回归 **19 passed / 0 failed**。
- `dart analyze --fatal-infos` 全部新增/改动文件：**No issues found**。
- 架构导入门禁：**0 new cross-module edges**（baseline 106, current 104）。
- 既有 `migration_delete_watermark_test.dart` 4/4；`drill_service` 行为不变。

## 已知限制

1. 真实设备、真实第二物理盘、外部 `age` 真实往返、真实远端服务未验证；按 GPT 裁决保留未验证状态。
2. 生产默认装配未注入基于操作者 `age` 身份的验证端口；无验证端口时快照保持 `created` 且轮转拒绝（fail-closed）。真实 `age` 验证/演练待补。
3. 自动每日快照调度未在真实时间跨天/长时运行中验证；仅验证纯调度时间计算与快照幂等。
4. 离开作业的进行中传输/语音媒体会话若已越过最后一次鉴权，不会被强制断开，将在下一次鉴权/租约/执行检查被拒；真实设备/传输未验证。
5. 备份不包含设备本地模型；服务端已上传模型字节纳入备份，缺失模型按未验证/缺失处理。
6. 既有 v1 `export/import` 与人格/有机体不在本片；迁移号 1333 在合并前已核对当时 main 与在途 PR。
