# R3/T3 PR1 证据：IANA/DST、15 分钟补发窗、切区不重发与设置读投影

- 工作区：`repo-host`（分支 `agent/r3-t3-host/timezone-t3-b5b19fd8ca56`，PR1；PR2 为客户端设置页 UI）。
- 基线：`origin/main` @ `1bb7b3fa`（T1 #432、T2 #456/#457 已合并）；本分支另含 lead 合入的 4 笔前置提交（tzdb 许可/白名单文档、客户端先行白名单 21+5 键与 `zone_changed`、契约测试）。
- 环境：Windows x64；Dart 3.14；真实 SQLite 文件（`sqlite3` + WAL）；`FakeClock`；确定性模型端口（无真实 provider/网络/真机）。
- 数据：签入 `packages/jingyu_core/lib/src/time/iana_tz_data.dart`（IANA tzdata **2026e**，public domain；由 `tool/generate_iana_tz_data.dart` 在开发期从 `timezone` 0.11.2（BSD-3-Clause，dev_dependency）的 `latest_all.tzf` 生成；运行时零依赖、不读文件、不用 `dart:io`、不联网）。

## 交付

### 1) core：`ScheduleTimeResolver` + pinned tzdb（`packages/jingyu_core`）
- `lib/src/time/iana_time_zone.dart`：自包含 IANA 解析器（598 区/30369 跳变；覆盖 `1970-01-01T00:00:00Z .. 2038-01-01T00:00:00Z`；窗口外/未知 id 一律 `null`/未知，绝不猜测、绝不回退宿主自身时区）。
- `lib/src/time/schedule_time_resolver.dart`：
  - `ScheduleTimeResolver.resolve({timeZoneId, offsetMinutes})`：IANA 权威 > 旧固定偏移 > unknown；未知 IANA id 不会静默降级为 offset。
  - `LocalTimeResolution` 口径：
    - **缺口（gap）**：顺移到“缺口后首个合法时刻”（纽约 2026-03-08 02:30 → 03:00 EDT = 07:00Z；Lord Howe 2026-10-04 02:15 → 02:30 +11:00 = 15:30Z 前一日；Adelaide 02:30 → 03:00 ACDT = 16:30Z）。
    - **回拨（fold）**：取第一次 occurrence（纽约 2026-11-01 01:30 → 05:30Z EDT；Lord Howe 2026-04-05 01:45 → 前一日 14:45Z +11:00）；第二次 occurrence 只作为 `secondInstant` 报告，永不选中；逻辑槽身份仍是“原计划当地日 + 计划分钟”，故同一逻辑槽只可能有一条可见消息。
    - 半时区/刻钟区：Kathmandu +05:45、Adelaide +09:30/+10:30。
    - 闰日：2028-02-29 在 EST(-300) 下解析为 14:00Z。
  - 计划点：`planPoint`（nominal=请求墙钟解析后的合法瞬时；due=静默顺延后的合法瞬时；validUntil=due+15min）、`planPoints(from, through)`（`validUntil = min(due+15min, 下一不同计划点 due)`，并对 `validUntil ≥ due` 做钳制）、`nextPlanPoint`、`nextLocalWall`。
  - `QuietWindow`（默认 23:00–08:00，跨夜；08:00 为端点、不含；静默结束墙钟本身也走 DST 解析，如 02:30→03:00）。
- `iana_tz_data.dart` 的 **Rothera 修正**：上游 `timezone` 0.11.2 的 `latest_all.tzf` 丢掉 `Antarctica/Rothera` 1976-12-01 跳变并把初始 `-00:00` 误作 `-03:00`；生成器 `_zoneCorrections` 按 IANA 规则 `0 - -00 1976 Dec 1 0:00 -03` 恢复（1970–1976-11-30T23:59:59Z 偏移 0；1976-12-01T00:00:00Z 起 -10800）。已用 Python `zoneinfo`/tzdata 2026e 交叉核验 86,049 项（598 区瞬时偏移、2026–2027 全部 gap/fold/unique 墙钟解析、窗口边界）全一致。
- `request_time_snapshot.dart`（T1 接入）：仅有 IANA 无偏移时用 pinned tzdb 解析出 `utcOffsetMinutes`/`localDate`/`localTime`，**evidence 仍为 `ianaOnly`**（表示偏移由规则派生而非客户端上报）；显式上报偏移仍优先（向后兼容）；未知 IANA 或窗口外保持本地时间未知；`fromJson` 对 `ianaOnly` 重算派生、不把派生偏移误升为 `explicitIana`；无快照调用路径字节级不变。`request_context_assembler.dart` 对 `ianaOnly` 的渲染改为 `时区：Asia/Shanghai（IANA，UTC+08:00，按 tzdb 规则解析）`；未知 IANA 渲染 `未知（IANA 时区规则未覆盖，不推断）`。

### 2) 迁移（`proactive_timezone_migrations.dart`，追加在 `migration_plan.dart` 末尾）
- **1317** `owner_ai_time_zones`：每个 `(owner, AI)` 一行共享时区（`time_zone_id`、`zone_revision`、`offset_minutes`、`switched_at`、`updated_at`）；规则问候与模型主动共用。
- **1318**：
  - `proactive_receipts` 追加 `nominal_at`、`sent_at`、`time_zone_id`、`zone_revision` 并回填既有行 + 部分索引；持久保留已发送/已跳过 occurrence 的原计划点、稳定来源身份（`slot_id`/`client_msg_id`/`message_id`）、真实发送 UTC、当时权威时区与修订；配额 `last_sent_at` 仍为冷却回执。
  - `proactive_slots.defer_reason`：待处理原因（`quiet`/`quota_*_cooldown`/`model_failed`），规则问候无 attempts 也能解释为何等待。
  - `owner_model_proactive.offset_reported` / `owner_rule_greetings.offset_reported`：旧 CHECK 约束要求启用态 `offset_minutes IS NOT NULL`；当 IANA 权威且客户端上报 `offsetMinutes: null` 时，库内保存派生当前偏移以满足 CHECK，但 `offset_reported=0` 使读写响应回显上报值 `null`（不破坏客户端回执比对）。
- 既有列/键/旧契约形状全部保留；既有迁移 1315/1316 不动。

### 3) 槽位引擎（`proactive_slots.dart`）
- 15 分钟补发窗：计划点 `valid_until = min(due + 15min, 下一不同计划点 due)`；`claimDueSlots` 仍要求 `valid_until > now`，即 `due ≤ now < validUntil` 可投递；`08:14:59` 可投递、`08:15:00` 过期（`expired` 终态，`reason=validity_elapsed`）。
- 慢模型跨入静默：commit 门返回 `ProactiveGateDefer(quietEnd, 'quiet')` 时，`_deferInTx` 把静默顺延后的到期时刻作为新 due，并把 `valid_until` 延到 `quietEnd + 15min`（静默顺延后的到期时刻 + 15 分钟）；保留 T2 的加密正文复用与 `followup_ref`，不二次调用模型。其它顺延（冷却、失败重试、租约接管）绝不刷新有效窗。
- `defer_reason` 写入/清除；`ProactiveAppendResult` 追加可选 `sentAt/timeZoneId/zoneRevision` 写入 occurrence 列。
- 撤销原因细化：`global_stop` / `level` / `grant_revoked` / `plan_changed` / `zone_changed`（全部映射终态 `revoked` 回执、作废租约；旧 `revoked` 仍兼容）；`zone_unknown` 终态可解释。
- 过期/接管/重启不刷新有效窗（`retryLater` 仍要求落在 `validUntil` 内，否则 `*:beyond_validity` 终态）。

### 4) 两套主动器（`owner_model_proactive.dart` / `owner_rule_greeting.dart`）与共享助手 `proactive_schedule_time.dart`
- 共享解析：扫描与门控/提交/追加全部改用 `OwnerAiTimeZones.resolverFor`（IANA 权威；否则旧 `offset_minutes`；两者皆缺 → 显式 `zone_unknown`/跳过，不按宿主时区排程）。静默判定用 core `QuietWindow`，顺延目标用 `resolver.instantFor`。`appendInTx` 的审计 day 用解析后的本地墙钟。模型请求快照：IANA 时区只传 `ianaZone` 由 tzdb 解析，旧偏移传 `utcOffsetMinutes`。
- 设置写（PUT，两路由均只新增可选 `timeZoneId`；旧 8/9 键 body 原样接受）：
  - 缺省：不变（旧客户端不丢已存 IANA）；
  - 字符串：校验为 pinned tzdb 已知 id（`UTC` 允许），非法/未知 → 400；与当前不同即“切区”；
  - `null`：清除 IANA，回退 `offsetMinutes`（或共享行/行内旧偏移）；
  - `enabled=true` 但无任何可用时区/偏移 → 400；
  - 切区在同一事务内：`zone_revision+1`、记录 `switched_at`、对**两个通道** `revokePlanInTx(reason: 'zone_changed')` 废止未决槽与旧租约、将切区 UTC 写为扫描水位并推进 `observed_through`（按新时区重算两通道 `nominal_at/due_at`，另一通道 `revision+1`）、审计 `owner_ai_time_zone.changed`；模型主动历史记录 before/after（含 `timeZoneId`，`actor` 为 owner/self）。
  - 旧 `offset_minutes` 兼容：请求值原样落库/回显（无 IANA 时继续固定偏移、无 DST）；已确认 IANA 时按 IANA 计划，`offset_minutes` 不影响计划。
- 读投影（两 `GET` 响应仅追加可选字段，旧字段值语义不变）：`proactiveScheduleStatusInTx` 计算并输出：
  `timeZoneId, zoneRevision, timeZoneSource(iana|legacy_offset|unknown), effectiveOffsetMinutes, zoneDataVersion, catchUpMinutes=15, nextPlanLocalDay, nextPlanSlot, nextNominalLocal(请求墙钟), nextDueLocal(静默顺延后墙钟), nextNominalAtUtc(DST 解析后合法瞬时), nextDueUtc, nextCatchUpUntilUtc, nextDeferredByQuiet, pendingState(disabled|blocked|scheduled|deferred|claimed|due), pendingReason, lastAttemptAt, lastSkipReason, lastSkipDetail, lastSkipAt, asOf`。
  - “下次计划”优先取仍在有效期内的待处理槽（含 `deferred/claimed/due`）；否则取下一个未来计划点；若该逻辑槽已有 `sent` 回执（例如切区后同一当地日/分钟已发过）则前进到再下一个计划点，**不重发、也不把它展示为下次发送**；若是被废止的终态槽（如 `zone_changed`）则显示该计划点并标 `blocked` + 原因。
  - `lastSkip*` 取该通道最近一条非 `sent` 回执；`lastSkipReason` 闭集：`quiet|expired|quota|budget|grant_revoked|level|global_stop|zone_changed|zone_unknown|model_unavailable|failed|cancelled|superseded`（`plan_changed` 映射 `superseded`，原始原因留在 `lastSkipDetail`；`plan_disabled` 只作为 `pendingReason`，不会出现在 `lastSkipReason`）。`lastSkipDetail` 为原始机器码（如 `validity_elapsed`、`quota_ai_cooldown:beyond_validity`、`catch_up_elapsed`、`zone_changed`）。
  - 读投影对历史脏行钳制 `nextDueUtc≥nextNominalAtUtc`、`nextCatchUpUntilUtc≥nextDueUtc`，满足客户端跨字段不变量。
  - 任何响应/回执原因均无“等回复/等待回复/waiting/await/unanswered”语义（测试断言）。

### 5) 个人定时逐 ID（不聚合、不改旧项形状）
- `GET /api/v1/conversations/{conversationId}/scheduled-messages`（含 `scheduledId=` 单条）：
  - 每项旧 4 键（`id,conversationId,deliverAt,status`）不变，追加可选 `nextDueLocal`（需 query `timeZoneId` 或忽略→null）、`catchUpUntilUtc`（pending 时 `deliverAt+24h`，沿用既有 `_maxDelay=24h` 过期语义，**不新造口径**）、`pendingState ∈ {scheduled,due,delivered,cancelled,expired}`、`lastSkipReason ∈ {expired,cancelled,null}`、`lastSkipDetail ∈ {catch_up_elapsed,null}`；
  - 顶层追加 `asOf`、`timeZoneId`、`timeZoneSource`；query 新增可选 `timeZoneId`（仅展示建议值；未知/非法→400；不传则本地时间不伪造）；
  - 取消回执仍仅 `{"cancelled": true}`。
- `GET /api/v1/agent-schedules`：每项旧键不变，追加 `nextDueUtc`（启用时=dueAt，停用 null）、`nextDueLocal`（优先该 owner+AI 已存共享 IANA 时区，否则 query `timeZoneId`，否则 null）、`pendingState ∈ {scheduled,disabled}`、`lastSkipReason ∈ {plan_disabled,null}`；query 新增可选 `timeZoneId`。
- `GET /api/v1/time-zones`：`{dataVersion, ids}`（pinned tzdb 目录，供客户端时区选择；设备列表亦可）。

## 验收对照（摘要，逐条见 `traceability.md`）
- 纽约春 02:30→03:00 EDT=07:00Z、静默→08:00 EDT=12:00Z，两主动路径分别断言“DST 解析结果”“静默顺延结果”“实际发送瞬时”。
- 纽约秋 01:30→首次 01:30 EDT=05:30Z，扫描覆盖第二遍 01:30（06:30Z）仍只有 1 槽/1 条消息；两主动路径均验证。
- 15 分钟窗：09:14:59 发、09:15:00 过期（`expired/validity_elapsed`）；静默 23:30 计划 08:14:59 发、08:15:00 过期；无刷新。
- 切区不重发：纽约 09:00 已发后切 Honolulu（同一当地日 09:00 仍在前方）→ 不重发且下次计划前进到次日；上海 09:00 已发后切 Honolulu（当地日回退）→ 不追发不回填；慢模型在途切区 → 旧租约作废、迟到提交不发、`lastSkipReason=zone_changed`；切区后重启/时钟回拨由既有 `observed_through` 水位与 `valid_until` 保证（见既有测试 + 新测试）。
- 24h AI 冷却不改：纽约 08:00 EST→次日 08:00 EDT 仅 23h，被既有 24h 冷却挡住 → 回执 `quota_ai_cooldown:beyond_validity`、`lastSkipReason=quota`、`lastSkipDetail=quota_ai_cooldown:beyond_validity`；第 3 天发送。两通道均验证。
- 设置页读投影：默认未知→`disabled/plan_disabled`；IANA 授权（`offsetMinutes:null` 接受且回显 null）；旧客户端写不丢时区；清 IANA 回退偏移；`global_stop/level/grant_revoked/budget` 原因；闭集枚举与无“等回复”文案。
- 个人定时逐 ID：定时消息（含 24h 补发窗投影、取消/送达/过期）与 Agent 定时（暂停/启用、共享时区/回退 query、未知 id 400）。

## 限制与后续
- **冷却策略未改**：按 GPT 口径保留 AI 级 24h 冷却；跨春季 DST 的相邻本地日 08:00 只隔 23h 会被冷却挡住并明确解释（`quota` + `quota_ai_cooldown:beyond_validity`），不静默；秋季 25h 不受影响。
- **tzdb 覆盖窗口**：pinned 数据覆盖 1970-01-01..2038-01-01；窗口外一律 `null`/未知（不推测远期 DST 规则）。升级 tzdb 需在开发期更新 `timezone` dev_dependency 版本并重跑生成器（生成器可复现；数据与版本签入）。
- **亚分钟历史偏移**：`offsetSecondsAt`/`localWall`/跳变判断按秒精确；`offsetMinutes`/`offsetMinutesAt` 对 1972 年前少数含 30 秒偏移的历史区按分钟截断（仅展示/兼容值，不参与本地墙钟计算）。
- **旧数据/旧客户端**：未确认 IANA 的既有行继续按原固定偏移（无 DST）直到客户端带 `timeZoneId` 重新保存；历史回滚只回滚设置值，不回卷共享时区（时区有独立 `zone_revision`）。
- **个人定时消息**沿用既有 24h 过期语义（`catchUpUntilUtc = deliverAt+24h`），T3 只做逐 ID 投影，不改其投递规则；Agent 定时按既有“错过整槽跳过”语义，仅投影 `plan_disabled`/下次到期。
- 无真实设备/真实 provider/多进程压测；`FakeClock` + 真实 SQLite 文件 + 默认宿主装配 + HTTP 路由 + 确定性模型端口；M1 分发器真实运行。
- UI（时区选择、显示下次计划/跳过原因、清理“等回复”、把“错过不补发”文案改为 15 分钟规则）在 PR2（t3-client）。
- 生活日程/约定提醒等其它固定 +08:00 调用点未纳入本 PR（按 GPT 口径优先 core 解析器 + T1 + 两主动器；后续可复用 `ScheduleTimeResolver` 迁移）。

## 验证记录（真实命令与结果）
- `packages/jingyu_core`：`dart test --timeout 120s -r compact` → **401 项通过**（含 `time_zone_test.dart` 17 项；`official_final_request_test.dart` 的 IANA-only 渲染更新为按 tzdb 解析并新增未知 IANA 用例）。
- `packages/jingyu_core`：`dart analyze --fatal-infos` → `No issues found!`。
- `apps/host` 新增：`dart test test/timezone_t3_test.dart --timeout 180s -r compact` → **16 项通过**（纽约春/秋 × 模型/规则 4 项、15 分钟窗 4 项、切区不重发 3 项、24h 冷却跨 DST 2 项、设置读投影与共享切区历史 2 项、Agent 定时逐 ID 1 项）。
- `apps/host` 相关既有批次（最新代码）：`dart test test/proactive_slots_test.dart test/owner_model_proactive_test.dart test/owner_model_proactive_v2_test.dart test/owner_rule_greeting_host_test.dart test/request_time_t1_test.dart test/request_time_paths_test.dart test/message_scheduled_test.dart test/agent_schedule_routes_test.dart --timeout 180s -j 4 -r compact` → **127 项通过**。
- `apps/host` 迁移/装配/升级回归批次：`dart test test/default_assembly_order_test.dart test/host_models_assembly_test.dart test/storage_extra_migrations_test.dart test/b1_durable_task_test.dart test/lifecycle_migrations_test.dart test/migration_delete_watermark_test.dart test/b1_upgrade_test.dart test/request_time_paths_test.dart test/phase_one_memory_proactive_e2e_test.dart --timeout 180s -j 4 -r compact` → **40 项通过**。
- `apps/host`：`dart analyze --fatal-infos` → `No issues found!`。
- 架构门禁：`python tool/architecture/check_imports.py --repo-root . --policy tool/architecture/import_policy.json --baseline tool/architecture/import_baseline.json --fail-on-new` → `0 new cross-module edges; baseline 106, current 104`（减少 2 条：两主动器不再 import `creative/creative_time.dart`，改用 core；baseline 未改）。
- 独立核验（lead，Python `zoneinfo`/tzdata 2026e，86,049 项：598 区瞬时偏移 + 2026–2027 全部 gap/fold/unique 墙钟 + 窗口边界）→ **0 不一致**。
- 证据环境：Windows x64 / Dart 3.14 / 真实 SQLite 文件 + `FakeClock` + 真实默认宿主装配/HTTP 路由/M1 分发器 + 确定性模型端口；无真机、无真实 provider、无网络。

> 备注：本机单测较慢（单用例可达 60–80s），相关测试均使用 `--timeout 180s`；不带该参数时默认 30s 超时会把最慢的重启用例误报为失败（基线即如此，非缺陷）。
