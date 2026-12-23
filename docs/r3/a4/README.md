# R3/A4 配额、过期与物理回收

> 依据：R3 实施排单 L136（A4，2 PR：预占与计量 / 回收任务）；R3 技术路线 §A4；
> 修复清单 R3 兼容与容量条款；GPT大人 2026-12-20 23:30 对齐意见
> （`om_x100b7d4b05f7d8a8b307cd34750b30e`）；老板 2026-12-20 18:45 变更：
> **每账号聊天配额由 20 GB 改为 1 GiB**。

本目录记录 A4 两个 PR 的设计、接口与验收证据。当前文件覆盖 **PR1（A4-1 配额预占/结算/告警/上传生产接线）**；PR2 内容随后追加。

## PR1（A4-1）交付范围

- 每账号聊天配额默认 **1 GiB**（`1073741824` 字节，可配置）。
- 计量对象：`attachments` 中 `video` / `voice` / `file`，按 `(owner, attachmentId)` 唯一计一次（多引用共享同一附件只计一次）；`image` / `text` 排除；VRM/Live2D 独立通道。
- 上传预占：在 `initiateUpload` 的同一 SQLite 写事务内按
  `effectiveUsed = usedBytes + reservedBytes` 评估并写入 `quota_reservations(owner, uploadId)`。
- 完成结算：`completeUpload` 同事务完成附件入库、`(owner, uploadId) → (owner, attachmentId)` 结算与回执；重复完成返回同一回执，不重复建对象、不重复计量。
- 中止/超时/中断恢复：`abortUpload` 释放预占；预占默认 2 小时过期，`reconcile()`（启动时执行）释放过期预占并把对应 pending 上传标记为 `aborted`；已过期预占不可结算。
- 分级限制：达到 80% 告警；达到/超过 100% 只拦截 **> 50 MiB** 的新视频/普通文件；满额后 ≤ 50 MiB 文件、语音、文字、图片仍可发送，允许的小文件如实计量（实际用量可超过默认配额）。全局磁盘剩余 **严格低于 10%** 时停止全部新上传并告警。
- 80% 告警持久化：结算后首次跨线写一条 `quota_alerts`（`warning_80` / `full_100`），回落后复位、再次跨线再记；未回落的后续结算不重复记录。
- 存量对账：用量直接由 `attachments` 聚合（无需回填对象表），已有超额账号保留原数据；`reconcile()` 同步 `quota` 缓存与阈值状态。
- 磁盘探测：生产装配使用真实存储卷探测（Windows `GetDiskFreeSpaceExW`；64 位 POSIX `statvfs`，5 秒缓存），替换原“充足”兜底与独立模拟磁盘状态。
- 旧 `lifecycleUploadPreview/Commit` 路由与真实上传共用同一账本（`compat:` 预占，15 分钟 TTL），不再另走累加账本，避免同一对象重复入账。
- 客户端：现有「配额与生命周期状态」页接入真实用量（含在途预占）、80%/磁盘告警与最近阈值事件；导出入口保持可用。

## 数据模型（迁移）

| 迁移 | 内容 |
| --- | --- |
| `messages_migrations.dart` **222** | `attachment_uploads` 追加完成回执列（`completed_attachment_id` / `completed_sha256` / `completed_extraction_status` / `completed_at`），让独立附件夹具无需加载生命周期迁移即可幂等完成 |
| `lifecycle/quota_migrations.dart` **1326** | `quota_reservations`（`(owner, upload_id)` 唯一、`reserved/settled/released`、`expires_at`、结算对象唯一索引）、`quota_direct_usage`（旧预览/记用量路由的对象计量）、`quota_alerts`、`quota_alert_state` |

迁移号与并行工单协调：A3 用 1314；A4 用 **1326（PR1）/1327（PR2）**；避开 T3 1317–1318、T4 1320、D2 1321–1322、N2 1323–1325。合入前以最新 `defaultMigrationPlan()` 复核（PR1 曾误用 1317/215 与 T3/owner_reply_attempts 撞号，已更正）。

## 关键流程

```text
initiateUpload (request)
  → 校验 owner/mime/kind/size、探测真实磁盘（事务外）
  → SQLite 写事务（BEGIN IMMEDIATE）:
       检查 pending 上传数 ≤ 3
       释放本账号过期预占（并中止对应 pending 上传）
       读取 usedBytes = SUM(attachments.size | video/voice/file)
            + SUM(quota_direct_usage.bytes)
            reservedBytes = SUM(quota_reservations.reserved | reserved 且未过期)
       QuotaPolicy.evaluate(effectiveUsed = used + reserved, disk)
       写入 quota_reservations(owner, uploadId, reservedBytes, expiresAt)
       写入 attachment_uploads(status=pending)
  → 返回 uploadId / chunkSize / countedBytes / quotaWarning / diskWarning

completeUpload
  → 已 completed：按回执列返回同一 id/sha/size/extractionStatus（幂等）
  → 校验 part、摘要、大小；抽取正文并加密
  → SQLite 写事务:
       复核预占仍为 reserved 且未过期
       INSERT attachments
       UPDATE attachment_uploads SET status=completed, 回执列...
       settleInTransaction：更新预占为 settled；重算 used/reserved；同步 quota 缓存；跨线写告警
  → 失败（预占过期/中止）回滚事务并删除未发布 blob

abortUpload → 标记 aborted + 释放预占 + 删除分片/part
deleteAttachment → 同事务删除 attachments + A1 标记引用 deleted + 重算用量/阈值状态
reconcile（LifecycleModule.start / 按需）→ 释放过期预占、标 aborted、同步缓存/告警状态
```

并发跨阈值示例（测试覆盖）：已用 96 MiB、配额 100 MiB，两个 52 MiB 上传并发 → 第一个预占成功使 `effectiveUsed = 148 MiB ≥ 100%`；第二个在事务内看到满额且 > 50 MiB → `budget_exhausted`（`reason=quota`）。只允许 ≤ 50 MiB 的小文件继续并如实计量。

## 接口

`GET /api/v1/lifecycle/quota`（认证后只读，按登录账号隔离）：

```json
{
  "usedBytes": 943718400,
  "quotaBytes": 1073741824,
  "reservedBytes": 16777216,
  "quotaWarning": true,
  "diskWarning": false,
  "diskFreeBytes": 107374182400,
  "diskTotalBytes": 214748364800,
  "alerts": [
    {
      "id": 1,
      "threshold": "warning_80",
      "usedBytes": 943718400,
      "reservedBytes": 16777216,
      "quotaBytes": 1073741824,
      "createdAt": "2026-12-20T10:00:00.000000Z"
    }
  ]
}
```

- 旧字段 `usedBytes` / `quotaBytes` / `diskFreeBytes` / `diskTotalBytes` 保持兼容；新增字段为追加。
- 客户端 `LifecycleQuotaStatus` 同时接受旧 4 字段（兼容旧宿主，按 4 字段推算告警）与新的 8 字段扩展；不合法/多余字段按 `FormatException` 拒绝。
- 上传响应（`POST /attachments/uploads`）追加 `countedBytes` / `quotaWarning` / `diskWarning`。
- 旧 `POST /lifecycle/uploads/preview` / `commit` 返回 `permitId` 等字段保持兼容；账本模式下预览即预占、提交即结算，超时作废。

## 验收对照

| 验收点 | 实现/测试 |
| --- | --- |
| 默认 1 GiB、80% 边界、满额分级、VRM/图片/文字排除 | `test/quota_test.dart`、`test/quota_service_test.dart` |
| 并发跨阈值（96 MiB + 2×52 MiB 只赢一个；并发小额如实入账） | `test/quota_ledger_test.dart`「并发跨阈值」 |
| 预占→结算→重复完成同一回执/不重复计量 | `test/quota_ledger_test.dart`、`test/attachments_test.dart`（重复完成更新为幂等） |
| 中止/超时/重启对账/过期预占不可结算 | `test/quota_ledger_test.dart`「超时、对账与重启」 |
| 80% 告警首次跨线一次、回落再触发、100% 另记 | `test/quota_ledger_test.dart`「阈值告警与回退」 |
| 存量超额数据保留 + 按对象重算 + 缓存同步 | `test/quota_ledger_test.dart` |
| 多引用共享同一附件只计量一次 | `test/quota_ledger_test.dart` |
| 磁盘 <10% 停全部上传（含文字/图片/VRM）；恰 10% 允许；真实卷探测 | `test/quota_ledger_test.dart`、`volume_disk_probe.dart` |
| 旧 preview/commit 共用账本、不重复入账、超时释放 | `test/quota_routes_test.dart`、`test/quota_ledger_test.dart` |
| HTTP `/lifecycle/quota` 真实用量/预占/告警/阈值事件与 owner 隔离 | `test/quota_routes_test.dart`（3 例） |
| 客户端真实用量/告警/预占/阈值事件呈现 | `test/backup_quota_screen_test.dart`、`test/lifecycle_api_test.dart` |
| 生产接线：`AttachmentService.quota = 同一 QuotaLedger`，真实卷探测 | `composition/lifecycle_modules.dart`、`jingyu_host.dart` |

## 限制与未验证项

- 按老板指示跳过真机验证：本轮为 Windows 桌面自动化行为测试 + 真实 SQLite；Android 真机上传/低磁盘场景未在实体设备复验（留待集成/真机复验）。
- 下载/导出/生成中的持有、90 天到期与物理回收、注销/退群差异属 PR2（A4-2）。
- 旧 `lifecycleUploadPreview/Commit` 路由保留兼容但当前客户端不再使用；真实上传走 `/attachments/uploads`。
- 客户端 UI 的 Before/After 截图见 `apps/client_flutter/evidence/r3/batch2/A4/`。

## PR2（A4-2）交付范围

- 视频/语音按对象创建时间 **90 天到期**；到期立即停止普通读取（A1 读取闸门按对象年龄即时判定，不依赖每日任务是否已跑），仍可见的消息保留「媒体已过期清理（可重新上传）」占位。
- **提前 7 天提醒**（只发一次）并提供导出；清理预览新增即将到期/已到期条目。
- **导出保护**：导出开始时为当前未到期对象登记有界持有（默认 1 小时），到期前取得持有的导出可在有界期限内完成（交付前复查其他访问权限）；到期后关闭新导出申请。
- **持有**：`reclaim_holds`（upload/download/export/generation）；下载分块读取登记 2 分钟持有、流结束释放；生成持有提供公开 API（当前生成路径只产新对象，回收不会触及未提交对象；上传中的对象由 `quota_reservations` 表达）。
- **回收权**：`active → expired/pending_reclaim → deleting → deleted`；worker 在同一 SQLite 写事务内复查有效引用与持有并领取回收权（唯一凭据+代次+租约）；A1 新增/替换 active 引用与领取互斥（`AttachmentNotBindable`）。
- **真实删除**：文件删除在事务外执行；成功后同事务写回执（`reclaim_receipts`，按对象唯一）、更新状态、把引用标 `deleted`、删除 `attachments` 行并扣减配额。
- **中断恢复**：重启/再次运行发现 `deleting` 且租约过期可接管；文件仍在则续删，已消失则补记回执；重复执行只记一次回执、只扣一次配额。
- **注销/退群**：退群只改成员授权（引用仍在 → 对象保留）；注销（离开）只清理独占对象，仍被群文件/群相册/动态等合法来源 active 引用的共享对象保留，其余对象同事务把引用标 `deleted` 后删除行与 blob；离开后重算该账号配额缓存。
- 每日 03:30 单队列复用 `CleanupService.run()`，补启动漏跑检查（当天 03:30 已过且未运行则立即补跑）。

### 数据模型（迁移 1327，`lifecycle/reclaim_migrations.dart`）

`attachment_lifecycle(attachment_id, owner, kind, state, expires_at, reminded_at, reason)`、
`reclaim_holds(attachment_id, holder_kind, holder_id, expires_at)`、
`reclaim_claims(attachment_id, claim_token, generation, status, lease_expires_at)`、
`reclaim_receipts(attachment_id UNIQUE, owner, kind, bytes, reason, claim_token, file_deleted)`。
到期/回收状态不写入 `content_refs.state`（不改 1312 的 CHECK），A1 通过 `ContentReferenceService.lifecycleGate` 端口读取。

### A1 / A2 钩子

- `ContentReferenceService._evaluateRef`：附件行存在后先问闸门；`expired`（除带有效导出持有的 `purpose=export`）、`deleting`、`content_missing` 一律拒绝（统一 `notFound` + 私有 reason code）。
- `ContentReferenceService.putRefInTransaction`：仅当写入会**新绑定或替换** active 引用时校验可绑定；撤回/替换/幂等重索引不受影响。
- `ContentDownloadService`：解析通过后登记下载持有，流结束释放。

### 验收对照（PR2）

| 验收点 | 测试 |
| --- | --- |
| 到期停止读取、回收删除 blob/行/引用、写回执与占位、扣减配额 | `test/attachment_reclaim_test.dart`「到期与提醒」 |
| 7 天提醒只一次、预览条目 | 同上 |
| 刚到期导出（已取得持有可完成、到期后新导出不可读）、持有阻止回收 | 「持有与导出保护」 |
| 最后引用撤回遇新引用（恢复可用 / 领取后绑定被拒）、到期对象不可绑定 | 「回收权与新引用互斥」 |
| 删除中断、租约接管、回执与配额只记一次 | 「删除中断恢复」 |
| 退群只改授权（引用仍在不回收）、未引用上传不回收 | 「退群与引用保留」 |
| 旧清理/预览/生命周期路由与 A1/A2 回归 | `cleanup_*`、`lifecycle_*`、`content_references_test`、`content_download_http_test` 等 |
| 客户端即将到期/已到期条目与导出提示 | `test/backup_quota_actions_test.dart` |

