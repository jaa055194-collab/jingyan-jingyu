# R3/G5 后台调度、通知与续办（Android/Flutter 侧）

> 状态：实现完成，自动化测试见 §6；真机项见 §8（未冒认真机）。
> 分支：`agent/r3-g5-client/sched-g5-c063bf674bad`；本 PR 只含 `client/`（Android/Flutter），不 push、不建 PR。

## 1. 范围与 PR 边界

G5 原始口径（《R3 技术路线与排单交接》419–423 行；《修复清单》123–130、167–179 行，G5/P1-05）：
「本机调度复用 T2 槽位规则和 `agent_scheduler.dart`、`agent_schedules.dart` 的启用、改期及代次检查；
待审批通过 N1 召回同一任务；前台服务保持用户已开启的本机服务和在跑任务，系统允许的补偿由 WorkManager 执行；
DSH 关闭时依赖它的工作记待处理或过期；默认保存进度并停止，重新开启询问续办，用户亦可立即取消；
关闭后调度/通知不得唤醒 DSH；重开是新运行代次，仅原会话且授权仍有效时从已确认边界继续。」

| 归属 | 内容 |
|---|---|
| **host PR（g5-host）** | T2 `proactive_slots` 复用；`agent_scheduler.dart` / `agent_schedules.dart` 的启用、改期（`POST /api/v1/agent-schedules/{id}/reschedule`）、`generation` 围栏与排队旧时隙不执行；宿主侧投影（本 PR 不改投影/`toJson`，client 不解析新字段）；宿主 `agent_runs` 审批/召回接口。 |
| **本 PR（client）** | ① Android 本机 DSH 持久槽位账本 `AgentLocalSlotEngine`（occurrence 窗口、revision 代次、claim 租约、三态执行资格、显式续办确认、幂等 hand-off、关闭/过期/切号）；② 真实 `androidx.work` 周期补偿 `AgentTaskRecoveryWorker`；③ N1 task 渠道审批/续办/待处理通知与点击不唤醒；④ 设置页开启/重试时显式「续办上次任务 / 开始新任务 / 取消」确认与 Before/After 证据；⑤ Dart 续办门、协调器与全部测试。 |

**两个域，不混用**：本 PR 的本机槽位只承载**本机 DSH 任务**（由私有 DSH 执行端口消费）；旧自研 host Agent 的 `agent_schedules` 是宿主侧另一个域，本 PR 未改其 UI、投影与执行语义，也没有把旧自研 Agent 当作 DSH 的证据。

## 2. 本机槽位账本（`AgentLocalSlots.kt`，纯 JVM）

T2 语义对齐：一个 occurrence 的窗口是 `dueAtMs <= now < validUntilMs`；`now >= validUntilMs` 即 `EXPIRED`，过期不补发（含已租出的 claim）。

- **代次**：`revision` 是 occurrence 代次。显式 `reschedule`、`setEnabled(false)`（需 fence 时）、`cancel` 使 revision+1；旧时隙与旧回调被 `isCurrentClaim(slotId, revision, runtimeGeneration, nowMs)` 拒绝（同时要求租约未过期）。同 `slotId` 重复 `register` 幂等：不重置 terminal/已 DISPATCHED 槽，不换代；改期/停用/取消走显式方法。
- **执行资格三态**（不是布尔 `running`）：
  - 仅 `phase == RUNNING` 且同账号、`desiredEnabled`、授权有效（`authorizationValid`）才可 hand-off；
  - `OFF/INTERRUPTED/FAILED` → `PENDING(awaiting_user_confirmation)`，需要显式续办确认；
  - `INSTALLING/STARTING/STOPPING` → `PENDING(runtime_not_ready)`，只等待、不要求续办确认；
  - 后台无法证明状态（`phase == null`，Worker）→ `PENDING(execution_unknown)`，**不 dispatch、不伪造用户确认状态**，且不改写已 CLAIMED 槽的 revision/lease/state；
  - 关闭（`desiredEnabled == false`）→ `PENDING(dsh_closed)`；过期 → `EXPIRED`；账号失配 → `PENDING(account_mismatch)`（与 dsh_closed 分开）。
- **续办双次确认与持久 permit**：`PENDING`/需确认的槽只能凭 `confirmResume(...)` 写入的持久 `AgentResumeConfirmation(revision, runtimeGeneration, confirmedAtMs)` 才能 hand-off。确认绑定 `slotId + revision + account + 原始 session + runtimeGeneration`；`expectedRevision` 不符、session 不符、授权失效、未 RUNNING、窗口外一律返回 `null`。确认写入 slot store（重建 engine / 新 channel 调用仍生效），hand-off 时消费；改期/停用/取消/换代/撤权/关闭/过期均清除。服务启动、通知点击、running tick 都不是确认。
- **两阶段持久化与幂等 hand-off**：先持久化 `CLAIMED`（含租约、`claimedRuntimeGeneration`、`claimedRevision`）再调用 `AgentLocalSlotDispatcher`，受理后再持久化 `DISPATCHED`。崩溃在两者之间时，下一次在证明 RUNNING 后按**同一 revision / `occurrenceKey = slotId@revision`** 重交（租约过期重取不换代）；执行端口必须对 `occurrenceKey` 幂等，重复 hand-off 返回 `ALREADY_DISPATCHED`（不创建第二个任务）。`DISPATCHED` 只表示执行端口受理，**不是任务完成**；`REFUSED` 保留 CLAIMED 租约（`runtime_unavailable`）到期重试；`UNKNOWN` 保留 `CLAIMED(execution_unknown)` 待核实，不标完成、不伪造成功。
- **授权贯穿**：`AgentLocalRuntimeView.authorizationValid` 来自真实会话/绑定校验；`plan`/`confirmSlotResume` channel 参数缺省为 `false`（不放行）；`AgentRecoveryPass.run` 的 `authorizationValid` 缺省 `false`（Worker 永不 hand-off）。确认后撤权：下一次 tick/plan 清确认、挂起、不调用端口。
- **切号/登出**：`purgeAccount` 删除该账号槽位；Dart 侧账号切换时协调器以新 `sessionAccountId` 重算并取消旧账号 task 行。
- **默认拒绝**：`AgentLocalSlotExecutionPort.dispatcher` 默认 `UnavailableAgentLocalSlotDispatcher`（全部 `REFUSED`），私有 DSH 集成通过 `AgentLocalSlotExecutionPort.install(...)` 注入真实幂等执行端口。**私有 driver 未接入前，本机槽位只会 pending/expired，不会被伪造为已执行/已完成。**

## 3. WorkManager 补偿（`AgentTaskRecoveryWorker.kt` / `AgentTaskRecoveryScheduler.kt`）

- 真实 `androidx.work:work-runtime-ktx:2.10.0`：`PeriodicWorkRequest`（15 分钟，`ExistingPeriodicWorkPolicy.UPDATE`，指数退避）；`MainActivity.configureFlutterEngine` 与 `publishSnapshot` 负责注册/按通知开关停用；WorkManager 自身跨重启/Doze 恢复；**强停后系统不会运行 Worker，直到用户再次打开 App**（平台事实，见 §8）。
- Worker 只读：G1 开关记录 `SharedPreferencesOfficialRuntimeStore`（权威 desired/account/generation）、最近快照、task 行账本、本机槽位账本。**从不构造 `OfficialRuntimeHost`/coordinator、从不启动 `OfficialRuntimeService`**；`phase = null`、`authorizationValid = false`，因此只能做过期/待处理/取消旧行/中性提醒，不能 hand-off。关闭状态（G1 record desired=false）零通知、清旧行。
- 行级去重：`rowKey` 稳定（`task:run:<runId>` / `task:schedule:<slotId>`）；活跃行不重发；用户划掉/清除（`deleteIntent` → `AgentTaskDismissReceiver` 记录 dismissed revision）后同 revision 不重发，仅更高 revision 才再提醒。
- 长离线/锁屏期间到期的槽在 Worker 中记 `execution_unknown`（或按已关闭记 `dsh_closed`/过期），真实 hand-off 只留给能读到实时 RUNNING 的前台/服务路径（`plan` 带真实 phase 与授权证明）。

## 4. N1 通知与点击

- 复用 N1（`notification_intent.dart` / `notification_ledger.dart` / `notification_center.dart`）渠道 `task`（Android `jingyu_tasks`）、最大修订与去重键：
  - 审批引用来源：G1 原生 `OfficialRuntimeSnapshot`/`OfficialRuntimeStatus` 与 Dart `OfficialRuntimeStatus` 新增**可选** `pendingApprovalRefs`（真实 `runId`、原 `sessionId`、该审批对象最大 `revision`；旧 driver 缺省空列表，未知仍不伪造）；`ClientRuntime` 把 `status.pendingApprovalRefs` 注入协调器 `approvals`，快照与 `plan` 带上授权证明。
  - 审批：只有真实 `AgentApprovalRef(runId, sessionId, revision>=1)` 才产生 `taskRun` 行（`rowKey=task:run:<runId>`，`intentKey=task:<account>:run:<runId>`，`revision`=该审批对象最大 revision）。`revision=0`/缺失不通知、不编造；只有计数时只进任务页投影 `unidentifiedApprovalCount`。审批清零 → 取消该 run 行（`cancelTaskRows` + 原生取消）。
  - 续办：只对真实 `slotId` 产生 `taskSchedule` 行（`rowKey=task:schedule:<slotId>`，`intentKey=task:<account>:schedule:<slotId>`），带原 `sessionId`；**不伪造 `runId="resume-…"`**；只有 session 没有 slot 时留在 App 内询问，不发系统行。
  - 待处理槽：`taskSchedule` 行，仅在 RUNNING 且已启用时提醒"尚未被 DSH 执行端口受理；不会自动重跑"。
- 渠道策略：前台/当前会话/权限/账号/「Agent 通知」开关由 N1 中心判定（`offer`）；关闭通知或前台不弹系统行；原生 `showTaskNotification` 失败不会留下幽灵行。原生 `showNotification`/`cancelNotification` 与 Worker 共用同一行 id 与账本。
- 点击：原生 `MainActivity.readNotificationTarget` 消费 task extras（`targetKind/runId/scheduleId/sessionId/accountId/rowKey/intentKey/revision`），Dart `NotificationTapTarget` 识别 task 目标（空 `conversationId` 不再被丢弃），**不 selectConversation、不 setEnabled、不启动 DSH**。运行中→仅打开既有官方页面；关闭/中断→只记录"已看过通知"，不构成续办确认（续办仍需设置页显式二次确认）。

## 5. 重新开启询问续办（UI）

- 设置页「本机 Agent」开关 → `OfficialAgentController.requestEnable(context)`；错误行「重试」→ `requestRetry(context)`。无 offer 时保持既有行为直接开启；有 offer（`OfficialResumeGate` 仅在 interrupted 且仍 desired，或已关闭保存进度 + 原生真实待续办槽且同账号同代次时产生）时弹出 `official-agent-resume-dialog`：
  - 「续办上次任务」（仅原会话存在且授权有效）→ 记录第二次显式确认，产生一次性 `OfficialResumePermit`；随后才 `setEnabled(true)` 开新代次；
  - 「开始新任务」→ 放弃续办并**调用原生 `cancelSlotResume` 取消旧 pending 槽**（不再提醒/执行），再开新代次；
  - 「取消」→ 不发送开启请求、不产生 permit；
  - 授权失效/原会话不可用 → 只提供「开始新任务」并如实说明无法续办。
- 完整链路：确认只产生 permit 并记为 pending → `setEnabled(true)` → 收到**新代次 RUNNING**（`activeGeneration != permit.fromGeneration`、同账号、授权仍有效）时协调器调用 `confirmSlotResume(slotId, sessionId, phase=running, authorizationValid, expectedRevision)` 把确认持久化到新 runtimeGeneration → 随后 `plan` 才可能 hand-off。旧代次仍 running、账号切换、授权撤销、revision 变化都会丢弃 permit，不调用原生确认、不续办。`ClientRuntime.resumePermit` 保留授予的 permit 供私有 DSH 会话层续跑原会话（私有层未接入，不伪造续跑结果）。
- 关闭：沿用 G1 既有 `requestClose` 对话框（默认「保存进度并停止」，可「取消任务并停止」），关闭不唤醒。
- UI 变更证据：`apps/client_flutter/evidence/r3/g5/`。Before 由**基线 revision `origin/main@ab06e9d8` 的独立 worktree** 真实捕获（`test/official_agent_resume_baseline_capture_test.dart`，只用基线 API，非基线 revision 自动 skip），After 由本分支 `test/official_agent_resume_evidence_test.dart` 捕获；两者同 fixture、390×844、浅色、同状态、执行同一「点击本机 Agent 开关」动作并截取点击后的同一时刻（基线：真实发出开启请求且无续办提示；本分支：弹出续办提示且 `setEnabledCalls` 为空）。命令、worktree 与 SHA 见该目录 `README.md`。

## 6. 自动化测试

| 测试 | 覆盖 |
|---|---|
| `android/app/src/test/.../official/AgentLocalSlotEngineTest.kt`（28 项） | register 校验/幂等；关闭→dsh_closed；中断→待确认；INSTALLING/STARTING/STOPPING 只等待；UNKNOWN 不 dispatch 不改确认；未确认 running tick 不执行；显式确认只执行一次；确认持久化跨 engine 重建；换代/撤权/改期/取消/切号使确认失效；`expectedRevision` 失配拒绝；两阶段持久化顺序；受理后崩溃→同 occurrenceKey 幂等重交；UNKNOWN/REFUSED 结果不标完成；窗口 `due<=now<validUntil` 边界；lease 过期回调拒绝；CLAIMED+UNKNOWN/not-ready 不改写；显式中断 fence；账号失配原因；purge 隔离；存储往返。 |
| `.../AgentTaskRecoveryTest.kt`（15 项） | 关闭/缺记录/通知关/切号零通知并清行；审批真实 runId+session+自身 revision 召回；低 revision/同 revision 不重复；revision=0 不通知且计入未识别计数；审批处理清行；中断仅提醒真实 slot（不伪造 runId）；session-only 不发系统行；INSTALLING/STARTING/STOPPING/FAILED 不通知；活跃行/划掉行去重；待处理槽仅 RUNNING 提醒。 |
| `.../AgentRecoveryPassTest.kt`（11 项） | Worker 形状 pass：关闭只 park+清行不通知；UNKNOWN 不 hand-off；Worker 不改 CLAIMED 身份/租约；无显式授权证明不 hand-off；确认后撤权不 hand-off；有授权证明+确认才 hand-off 一次；审批只发一次；处理/划掉/更高 revision；通知关/无引用静默；live pass 返回 Dart 不原生直发；待处理槽用真实 scheduleId。 |
| `.../OfficialApprovalRefsTest.kt`（3 项） | 原生 snapshot 的真实 `pendingApprovalRefs` 经 coordinator status 与 `toMap()` 投影到桥；旧 driver 只有计数时投影空列表、不编造 id；planner 只召回 revision>=1 的真实引用、计数归入 unidentified。 |
| `test/official_task_recovery_test.dart`（42 项） | 续办门双次确认/通知点击不算确认/原会话显式绑定/授权失效/换代/切号/decline；task tap 解析；协调器审批 taskRun 召回、前台抑制、通知关→任务页、原生拒绝不成幽灵行、处理清行、关闭清行且不唤醒、关闭点击不打开不确认、运行中点击仅开页面、错账号丢弃、保存引用跨代次拒绝、未识别审批仅计数；真实 `pendingApprovalRefs` 贯通 snapshot/行/点击/清零取消，计数状态不发布引用；登出清 task 行并写无账号快照；通知关且无状态时清 Worker 快照；撤权贯穿 snapshot/plan；permit 仅在新代次 RUNNING 确认一次且 confirm 先于 plan；撤权/切号/decline 丢弃 permit 并取消原生槽；N1 `cancelTaskRows` 与同修订去重；`OfficialRuntimeStatus.fromMap` 解析可选引用并失败关闭。 |
| `test/official_resume_enable_test.dart`（8 项） | 无 offer 直接开启（回归）；offer 本身不弹窗不开启；取消不开启不确认；「续办」为第二次确认后开启；「开始新任务」放弃并开启；不可续办仅提供新任务；确认被拒不发开启并诚实报错；错误行「重试」也先询问。 |
| `test/official_agent_resume_evidence_test.dart` / `test/official_agent_resume_baseline_capture_test.dart` | After/Before 真实 Flutter 截图：After 在本分支（`G5_CAPTURE`），Before 只在基线 `ab06e9d8` 的独立 worktree 运行（`G5_BASELINE_CAPTURE` 且 HEAD 为基线，否则 skip）；两者均默认 skip，详见 `apps/client_flutter/evidence/r3/g5/README.md`。 |

命令（工作目录 `client/apps/client_flutter`）：

```powershell
flutter test test/official_task_recovery_test.dart test/official_resume_enable_test.dart
flutter test test/official_agent_resume_evidence_test.dart --update-goldens --dart-define=G5_CAPTURE=true
# Before 只能在基线 worktree（ab06e9d8）运行：
#   flutter test test/official_agent_resume_baseline_capture_test.dart --update-goldens --dart-define=G5_BASELINE_CAPTURE=true
cd android; .\gradlew.bat :app:testDebugUnitTest --tests "com.jingyu.client_flutter.official.AgentLocalSlotEngineTest" --tests "com.jingyu.client_flutter.official.AgentTaskRecoveryTest" --tests "com.jingyu.client_flutter.official.AgentRecoveryPassTest"
```

回归：`official_web_entry_test`、`official_web_controller_test`、`settings_agent_notifications_test`、`notification_intents_test`、`notification_api_test`、`notification_tap_test` 与 Android JVM 既有 `official/*`、`MessageNotificationWireTest`、`NotificationChannelWireTest`（见提交说明与最终汇报的实际通过数）。

## 7. 回退

- 本 PR 不改 host 投影/旧自研 Agent；client 侧可独立回退：回退本提交即恢复 G1/G2/N1 既有行为（无续办提示、无 task 行、无 Worker）。
- Android 依赖仅新增 `androidx.work:work-runtime-ktx:2.10.0`；`AgentTaskRecoveryScheduler.sync(false)` 可随时停用补偿；`AgentLocalSlotExecutionPort` 默认拒绝，移除注入即停止任何本机 hand-off。
- 数据库/存储：新增 3 个私有 SharedPreferences（`jingyu_agent_local_slots`、`jingyu_agent_task_recovery`、`jingyu_agent_task_rows`），不迁移既有数据；无 schema 变更。

## 8. 剩余限制与待真机项

1. **私有 DSH 运行时 driver 未接入**：`UnavailableOfficialRuntimeDriver` 仍如实失败；执行端口默认 `REFUSED`。因此本 PR 不产生"任务已执行/续跑成功"的证据；槽位只会 pending/expired/refused，续办只到 permit 与 UI 确认层。真实续跑需私有 DSH 会话层消费 `ClientRuntime.resumePermit` 并注入幂等 `AgentLocalSlotDispatcher`（key=`occurrenceKey`，重复返回 `ALREADY_DISPATCHED`）。
2. **审批/续办引用来源**：`pendingApprovalRefs` 是可选追加字段，真实 runId/sessionId/revision 仍需私有 DSH 端口在 native snapshot 中上报；未上报时仅保留中性计数，不编造。续办引用只能来自本机槽位账本（`savedResumeReference`）。
3. **授权校验粒度**：`ClientRuntime._agentAuthorizationValid` 当前为会话级证明（控制器就绪、已认证、未锁、未拒绝、有账号）；更细的 G3a 绑定/授权代次校验需由私有会话层收紧该回调。
4. **待真机**（未冒认）：锁屏/Doze 下 15 分钟周期实际触发时刻、厂商后台限制、强停后 WorkManager 不运行（系统行为，重开 App 才恢复）、重启后通知保留与划掉、真机通知点击冷启动/热启动与 `singleTop` 行为、长离线跨多窗口、切号时系统通知栏实际清理、关闭后点击不出现 DSH 进程/端口/前台服务/通知。自动化只覆盖状态机、持久化、channel 参数与 UI；上述真机项须在 G6/验收阶段补设备证据。
5. **宿主定时任务改期 UI**：host 提供 `POST /api/v1/agent-schedules/{id}/reschedule`，本 PR 未在 client 该页接线（按 host 结论，可选后续）；client 的"排队中改期"由本机槽位 `reschedule` 与测试覆盖（旧时隙不执行、确认作废）。
6. **session-auto-resume 默认关**：本 PR 在 client 侧通过"自动续办不存在任何代码路径 + 双重确认 + permit 绑定新代次"保证；上游 `dsh-session-auto-resume` 的关闭需在私有集成构建的 DSH 配置中保持默认关（私有构建不在本仓库）。
