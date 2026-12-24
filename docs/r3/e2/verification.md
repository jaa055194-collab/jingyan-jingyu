# R3/E2 验证记录

所有结果均为本分支实际执行；真实设备/真实第二物理盘/外部 `age`/真实远端按裁决未验证。

## 测试夹具

- 真实 SQLite 文件库（`SqliteDatabase.open`）+ 默认迁移计划（含 1333）。
- `FakeClock` 固定时间；`MarkerTestEncryptor` 标记密文（非安全加密，仅测试）；`FakeVolumeProbe` 两目录模拟不同卷；`TestVerifyPort` 真实解密标记密文、解 tar、校验库/媒体/证据；`DirectoryRemoteSink` 目录型远端。
- 离开故事使用真实 `SqliteDepartureStore`/`DepartureJob`、真实 1333 证据触发器；恢复故事使用真实 `RestoreVerifyService`/独立证据日志/`SqliteDepartureStore`。

## 阻断验收 T0–T3（`e2_restore_blocker_story_test.dart` + `e2_departure_t1_test.dart`）

- T0：2 账号 A/B、独占+共享附件、VRM、B 待投递计划槽位、真实删除水位；快照 `verified`，清单计数/摘要一致，`evidence_seq` 记录，证据日志 head == outbox max。
- T1：A 离开清理（冻结→撤销→清理→回执），B 待发消息投递一次；回执 `cleaned/pending/failed/retentionState` 正确；A 无设备/refresh token/账号行且 token 不再可认证；共享附件保留、独占删除；证据日志含删除墓碑/水位、`account_departed`、撤权与 B `delivery_receipt`；重复 depart 返回已存回执，无新证据/审计。
- T2：恢复 T0 快照——A 数据/授权零复活；B 消息零重复投递（回执/墓碑阻断）；合法媒体通过计数+摘要可读；A 的 VRM 缺失 → `missing` → 默认形象；`verified.json`、`restore_job` verified。
- T3：在解密后/完整性后/FK 后/媒体后/重放前/重放后/门禁前崩溃；重启 resume 从缺失步骤继续、恰好完成一次、二次 resume no-op；T2 全部断言复验；未验证目录始终只读。
- 额外：独立证据日志缺失/损坏 → `pending_verification` 只读，修复后 resume 通过；活库删除但证据在仍可通过；证据中间缺条/落后 → 只读并报告缺口。

## 备份/轮转/证据/离开专项

| 套件 | 覆盖 |
|---|---|
| `backup_snapshot_service_test.dart` | 每日快照一致性、媒体清单与 A4 持有竞争、tar 白名单、加密失败/缺失无明文回退、第二磁盘守卫、远端密文 SHA、证据闸门、同日幂等/重试 |
| `backup_rotation_test.dart` | 先核验最新再轮转、30 天保留、AC-15 离开到期清理、证据裁剪时机、失败中止不删除 |
| `backup_media_manifest_test.dart`、`e2_backup_tar_test.dart`、`e2_backup_remote_sink_test.dart`、`e2_backup_age_encryptor_test.dart`、`backup_migrations_test.dart` | 清单/模型字节、严格 tar 成员与路径、远端密文只写、age 参数/失败语义/真实 age opt-in、1333 表/列/触发器/约束 |
| `e2_restore_evidence_log_test.dart`、`e2_restore_verify_test.dart`、`e2_restore_migration_replay_test.dart` | 证据日志追加/连续/冲突/同步/裁剪、隔离恢复各步失败、媒体缺失策略、摘要/篡改/证据缺口/崩溃 resume、来源无关重放核心 |
| `e2_departure_job_test.dart`、`e2_departure_t1_test.dart` | 预检拒绝零副作用、冻结/撤销范围、清理、回执字段、重复/中断恢复/blob 重试、共享附件保留、T1 |
| `e2_backup_routes_test.dart` | admin/owner/匿名权限、备份运行/状态/轮转/演练、离开作业 owner/admin 路由、请求校验、每日调度时刻计算 |
| `e2_restore_guard_host_test.dart` | 未验证恢复目录启动：不打开/创建 DB、无写模块、只读状态路由、状态标记自称 verified 但缺 `verified.json` 仍拒绝 |

## 结果（最终数值）

| 范围 | 结果 |
|---|---|
| 备份/迁移/远端/tar/清单/age（7 文件，串行） | **84 passed / 1 skipped / 0 failed**（skip 为真实 `age` opt-in，显式标 UNVERIFIED） |
| 恢复/证据/重放/阻断（`e2_restore_*` 4 文件） | **19 passed / 0 failed**（含 T0–T3 阻断故事 5/5） |
| 离开作业 + T1（`e2_departure_*` 2 文件） | **20 passed / 0 failed** |
| 备份/离开路由 + 调度时刻（`e2_backup_routes_test`） | **7 passed / 0 failed** |
| 恢复目录只读宿主守卫（`e2_restore_guard_host_test`） | **2 passed / 0 failed** |
| 启动补跑每日快照（`e2_backup_schedule_test`） | **1 passed / 0 failed**（修正了测试对 `created` 中间态的竞态等待；断言最终 `verified` 且同日幂等） |
| E2 集成 + 受影响既有套件（`e2_backup_routes`、`e2_restore_guard_host`、`e1_import_package_migration`、`default_assembly_order`、`lifecycle_routes`、`lifecycle_module`、`lifecycle_departure_delete`） | **46 passed / 0 failed**（exit 0） |
| 迁移/装配/回归（`commitment_reschedule`、`host_models_assembly`、`b1_durable_task`） | **19 passed / 0 failed** |
| T1 离开故事（`e2_departure_t1_test`） | **1 passed / 0 failed**（含在上方离开 20 项内） |

- `dart analyze --fatal-infos`：新增/改动 lib/test 文件与集成测试 **No issues found**。
- 架构导入门禁：`0 new cross-module edges`（baseline 106, current 104）。
- 既有 `migration_delete_watermark_test.dart` 4/4；`drill_service` 行为不变。

## Linux CI 暴露并修复的问题

首次 Linux `linux-host` CI（head `2dec647`）共 14 个失败，全部为本机 Windows 无法暴露的 POSIX 行为，已修复并复验：

1. **恢复出的 KEK 权限（13 个 restore 用例）**：归档解包以普通文件复制落盘，Linux 下 `host.sqlite.kek` 继承 umask 默认权限（0644），而 `readKekFile` 以 POSIX `0600-or-stricter` 为 fail-closed 边界 → `kek_invalid`，导致恢复验证全部失败。修复：新增 `secureRestoredKekFile`（POSIX 经 libc `chmod` 降到 0600，Windows 为 no-op），在恢复解密步骤复制必需成员后调用；恢复目录中的 KEK 因此具备与活库 KEK 相同的权限边界。修复后本地 `e2_restore_verify_test` + `e2_restore_blocker_story_test` **13/13 passed**；Linux 复验由新 head CI 给出。
2. **admin 只读路由扫描（1 个回归用例）**：新增 `GET /lifecycle/admin/departure/{accountId}/job` 原先对无作业账号返回 404，而既有 `admin_no_content_test` 要求每个 admin 只读路由对已播种账号返回 200 且不含正文。修复：无作业时返回 200 `{accountId, state:'none', receipt:null}`（稳定可核对、无用户内容）；admin GET 路由扫描与跨用户回归复跑 **21 passed / 3 skipped / 0 failed**。

根因记录与修复后完整结果见 PR 描述与后续 CI。

## 未验证边界

1. 真实设备、真实第二物理盘（`DefaultBackupVolumeProbe` 仅卷标识判断；测试用假卷探针）、外部 `age` 二进制真实加解密/错误身份/篡改（测试中为 opt-in，未运行真实 age 往返）、真实远端服务（仅 `DirectoryRemoteSink`）。
2. 生产默认装配未注入操作者 `age` 身份的验证端口；未注入时快照保持 `created`、轮转拒绝（fail-closed）。真实 `age` 验证/正式部署验收待补。
3. 自动每日调度未做真实跨天长跑；验证了 `nextScheduledRun` 纯逻辑与 `runDaily` 幂等。
4. 真实设备/传输上已越过最后一次鉴权的在途会话不会被强制断开（下次检查拒绝）；真实设备未验证。
5. 生产规模快照（大库/大媒体）与真实灾备演练未验证。
