# 第一期通知能力现状与缺口（历史只读审计）

> 审计基线：2026-11-21。本文只读，不改产品代码、不改共享 shell、不写新用例。
> **范围更新（2026-12-05）**：客户端仅 Android；Windows/Linux 仅作宿主。原文中已取消电脑客户端的原生通知、托盘与桌面前台提示记录均为 superseded，已移除相关实现路径和待办；这不表示重新执行了 Android 验证，也不改变下方已发生的 Android/宿主测试结果。

## 1. 基线

| 项 | 值 |
|---|---|
| 仓库 / 路线 | `jingyan-jingyu`；审计时本地分支 `agent/notify/phase-one-e06b2209e759`（隔离 worktree `wt-notify`，未合并、未推送） |
| 审计 commit | `38cd86c8f3a5c5e8b29a6d997bd02a2790400e96`（`HEAD^{tree}` = `3478ae317ae296f252ac44e7aade2aa0ca96fc93`，与集成基线 tree 相同） |
| 工具链 | Flutter 3.50.0 / Dart 3.14.0（Windows 测试环境）；Android SDK 已装，`minSdk 26` |
| 数据 | 全部使用隔离临时目录、合成邀请/合成消息与既有 fixture；未读取任何真实用户数据，未连接个人设备 |

## 2. 结论

- **已存在**：宿主 `GET /api/v1/notifications` 的「待处理好友邀请」只读元数据；客户端「收件箱」页已接线（含空/未绑定/拒绝/失败/手动刷新/接受拒绝确认）；会话列表有**拉取式**未读 Badge；设置页「隐藏通知正文」可保存/迁移，`AppLockController.notificationBody()` 有正文遮蔽纯函数；Android 原生有保活前台服务与来电/未接来电通知。
- **不存在**：任何真实的「新消息系统通知」链路——没有 Android 新消息通知渠道、消息级隐私消费或通知点击打开会话；站内收件箱没有「新消息」条目；WebSocket 客户端代码（`HostConnection.connectStream`）未被使用。**本期口径：通知未完成，不在发布说明中宣称已支持。**

## 3. 能力与证据

| 能力 | 证据（文件/路由/测试） | 用户可见现状 | 距真实消息通知的缺口 |
|---|---|---|---|
| 宿主好友邀请通知 | `apps/host/lib/src/social/friendship_routes.dart`、`friendship_service.dart`；`GET /api/v1/notifications?limit=`；`apps/host/test/notifications_routes_test.dart` 3/3 | 当前账号只读、仅 `friendRequest`「好友邀请」元数据；已处理即消失；限 1–100、未认证 401 | 只有邀请，没有新消息事件；无推送，只有客户端主动拉取 |
| 客户端收件箱 | `apps/client_flutter/lib/features/inbox/inbox_screen.dart`、`lib/net/notification_api.dart`、`lib/app/shell_app.dart`；`test/inbox_screen_test.dart`、`test/inbox_invite_actions_test.dart`、`test/shell_inbox_invite_actions_test.dart`、`test/notification_api_test.dart` | 「收件箱」导航页：未连接时诚实提示；加载/空/拒绝/失败态；手动刷新；待确认邀请可接受/拒绝（需二次确认，结果以宿主为准，其它通知只读） | 页面只读邀请，没有新消息通知流；打开页时拉取一次 + 手动刷新，无实时更新 |
| 应用内「新消息」通知中心 | 无实现；`friendship_service.dart` 注释明确「System notices / consent prompts are intentionally absent」 | 无新消息提醒、无未读消息列表、无消除/定位 | 触发、去重、隐私、已读、点击定位全部缺失 |
| 会话未读 Badge | `lib/app/runtime.dart`（`_unreadFor`）、`lib/features/chat/chat_pane.dart`；`test/runtime_unread_test.dart` | 会话行显示未读数；自己消息不计数；打开/重选会话推进已读并发 ack；脱机/重启从快照恢复 | 拉取式：只有刷新/重新打开页面后更新；无应用级总未读或系统角标联动 |
| 隐藏通知正文（设置） | 设置开关：`lib/features/settings/settings_screen.dart`；持久化/迁移：`lib/app/runtime.dart`；遮蔽函数：`packages/jingyu_client_kit/lib/src/app_lock.dart`；单测：`packages/jingyu_client_kit/test/settings_onboarding_test.dart`；widget：`test/ui_test.dart` | 开关可保存、可跨重启迁移；应用锁启用且锁定后 `notificationBody()` 返回「新消息」 | **没有消费者**：没有真实消息通知调用该函数；开关本身不会隐藏任何真实消息通知 |
| Android 通知 | `android/.../KeepAliveService.kt`（连接保活、来电两个渠道）；`CallTimeoutReceiver.kt`（来电/未接，`hidePreview` 遮蔽）；`MainActivity.kt`（API 33+ 申请 `POST_NOTIFICATIONS`） | 仅保活通知与来电/未接来电通知；前台服务尽力保活，文案注明「系统限制下可能漏接」 | 无消息通知渠道、无未读汇总；权限变化 Dart 未消费；点击只打开 Activity，不进会话 |
| 通知点击打开会话 | 无；Android `PendingIntent` 仅启动 `MainActivity`（`KeepAliveService.kt`） | 只能打开应用 | 需要稳定 token→会话映射、锁/登出后的失效处理与权限边界 |
| 实时性/后台 | `lib/app/runtime.dart`（15 秒定时拉取、Android 保活）；`HostConnection.connectStream`（`lib/net/host_connection.dart`）无调用方 | 应用在前台时靠轮询刷新；Android 保活服务只维持进程 | 无事件推送（host 侧也不推），无后台消息通知触发 |
| 锁屏隐私 | `docs/acceptance.md` AC-30「应用锁；锁屏通知正文可隐藏」；来电通知用 `VISIBILITY_PRIVATE` + `hidePreview`；无消息通知 | 应用锁可锁界面；**消息通知锁屏正文隐藏未交付**（因为没有消息通知） | 有消息通知后，再统一验收锁屏/悬浮预览的正文策略与持久设置 |

## 4. 已运行的验证（历史审计，基线 commit 同上）

| 命令（工作目录） | 结果 |
|---|---|
| `dart test test/notifications_routes_test.dart`（`apps/host`） | 3/3 passed：owner 隔离、处理后消失、limit/参数/未认证拒绝 |
| `flutter test --no-pub test/inbox_screen_test.dart test/inbox_invite_actions_test.dart test/shell_inbox_invite_actions_test.dart test/runtime_unread_test.dart test/notification_api_test.dart test/ui_test.dart`（`apps/client_flutter`） | 84/84 passed：收件箱空/未绑定/拒绝/失败/刷新、邀请确认写入、未读计数与 ack、设置开关 |
| `dart test test/settings_onboarding_test.dart`（`packages/jingyu_client_kit`） | 3/3 passed：含 `notificationBody('secret') == '新消息'` 与重启后恢复明文 |
| `flutter test --no-pub evidence/inbox_invite_actions_capture_test.dart`（既有 driver，基线重跑） | passed；重新生成「待处理邀请/确认框/已接受」3 张 1280×960 PNG（仅本地 `.dart_tool/notify-audit/`，未入库） |
| `flutter test --no-pub evidence/inbox_manual_refresh_capture_test.dart`（既有 driver，基线重跑） | passed；重新生成「读取失败/手动重试恢复」2 张 1280×960 PNG（仅本地 `.dart_tool/notify-audit/`，未入库） |
| 静态核对 | 无 Android 消息通知方法；`notificationBody()` 无生产调用；`connectStream` 无调用方 |

既有已入库证据（可引用，非本次新增）：`apps/client_flutter/evidence/inbox-invite-actions.md`、`inbox-manual-refresh.md`、`inbox-recovery.md` 及其 PNG。

本次基线重跑 PNG（本地 `.dart_tool/notify-audit/`，未入库）SHA-256：

- `38cd86c-inbox-pending.png` = `98CB2CE6C1E1E78716B591960D08923D1B6C18BA3AB8544791D005AC48FB542A`
- `38cd86c-inbox-confirm.png` = `C123C105F9D9C7BAC74E2A02C8CAC1D244510DE339A91453BCCED0418416DF52`
- `38cd86c-inbox-accepted.png` = `442B177C4822DA1884C0C74DE8769D207D57EFEAD99AAA1D286B233186E50164`
- `38cd86c-inbox-failure.png` = `FB3BECA49360BB28C0C5404CBA4F5FCBFFA43A7676EE3B64EAE49545E7CA1131`
- `38cd86c-inbox-refresh.png` = `98CB2CE6C1E1E78716B591960D08923D1B6C18BA3AB8544791D005AC48FB542A`（恢复后与待处理行同帧，符合既有 driver 的同一数据状态）

前三张与既有入库证据 `inbox-invite-actions.md` 列出的 After PNG 哈希逐一相同，说明基线 `38cd86c` 的收件箱渲染与既有证据一致、无视觉漂移。

## 5. 未验证与限制

- 未在 Android 真机（含 Android 12）验证通知权限、后台保活与通知点击。按任务要求，不做个人设备测试。
- 本次审计的截图是 Flutter widget harness 对生产 widget 树的渲染（合成数据、固定视口），不是 OS 通知截图；没有真实消息通知链路可供截取系统通知。
- 本审计未跑 Android APK 构建（发布构建由 release/Lead 统一执行）。
- 未验证宿主在真实 WebSocket 推送下的事件（当前客户端未接 `connectStream`；host 侧也不推送）。
- 未读取 `%LOCALAPPDATA%\Jingyu` 等真实用户目录；未写入任何真实数据。

## 6. 文档与发布口径

- `docs/acceptance.md` AC-16 只验收 Android 前台保活、原生通知、来电降级与分享；系统消息通知与点击定位仍是 Android 缺口。AC-30 的应用锁子项与通知正文隐藏分开记录。
- `docs/requirements-traceability.md` 的邀请通知与收件箱只计邀请子集，不推断系统推送或端到端通知已交付。
- `README`/发布说明只能写：收件箱（待处理好友邀请）+ 会话未读 Badge + 设置里的隐藏正文开关；不得写「系统通知/锁屏通知正文隐藏已支持」。后续若实现，只列 Android 新消息通知中心、前后台通知、点击打开会话、消息级隐私与锁屏策略。

## 7. 对照 FR-09 / FR-11 / AC-16 / AC-30（当前范围）

来源：根目录 `鲸言鲸语-需求规格-v4.2.md`、`docs/acceptance.md`、`docs/requirements-traceability.md`。下表按 2026-12-05 的 Android-only 客户端范围重述，不再引用已取消的电脑客户端条款。

| 条款 | 当前要求摘要 | 基线 `38cd86c` 的 Android 现状 | 判定与本期口径 |
|---|---|---|---|
| FR-09 Android 客户端与跨平台宿主 | Android 客户端；多 Android 设备在线与状态同步；前台服务 + WebSocket 保活、系统分享、悬浮窗/来电界面 | 保活前台服务存在；会话未读 Badge 为拉取式；无 WebSocket 客户端消费，无「设置实时同步」 | **未达完整 FR-09**：同步、原生消息通知与长连接保活链路未闭环，未执行设备验收 |
| FR-11 通知体系 | Android 前台服务 + 长连接；可选 ntfy；原生通知、通知栏快捷回复、锁屏正文可隐藏 | 仅连接保活通知与来电/未接通知；无消息通知；免打扰/静默窗未实现；隐藏正文开关无消息消费者 | **未达完整 FR-11**：消息通知触发、长连接、快捷回复、免打扰/静默窗、锁屏正文隐藏均未闭环 |
| AC-16 | Android 前台保活、原生通知、来电降级与系统分享 | 前台保活、来电降级和系统分享只有代码或合成 widget 证据；没有消息通知触发链路 | **部分且未验证**：不得判通过，也不添加其他客户端平台判据 |
| AC-30 | 应用锁生效；锁屏后通知正文可设隐藏 | 应用锁有 PIN/生物识别/生命周期测试；无消息通知；来电通知的 `hidePreview` 不是消息通知 | **部分**：应用锁子项与锁屏消息正文隐藏不能合并计通过 |

[项目交付路线图](../superpowers/plans/2026-11-18-project-delivery.md)中的旧电脑客户端工作已取消，不再执行。本次复核不据此升级任何验收状态。

---

## 8. 2026-12-15 当前状态（P3-02 对账）

> 对账基线：main `a6e51ef70a2ba227f57ce96fbaaf3915f4ce3903`（合并 #408 后）。**上文 §1–§7 是 2026-11-21 基线 `38cd86c` / 2026-12-05 范围更新的历史只读审计，保留原文，不再代表当前实现**；本节只追加当前实现状态、证据与未验证项，不改写历史结论，不把未验证项写成已验收。规格文件 `鲸言鲸语-需求规格-v4.2.md` 内含 v4.3 增量；`docs/acceptance.md` 的 AC-16/AC-30 与 `docs/requirements-traceability.md` 的 REQ-P1-04 行仍是 2026-12-02/更早快照，尚未包含本节 S1 通知实现，须由验收对账单独更新，本节不升级 AC。
>
> 行号说明：审核报告 P3-02 引用 `runtime.dart:5731/5975` 为提交 `0a70798` 的行号；当前基线中 `_startEventStream` 在 `runtime.dart:5904`、`_maybeNotifyMessage` 在 `runtime.dart:6196`，`message.event` 分发在 `:6015-6016`。

### 8.1 按场景的当前状态

| 场景 | 当前状态（2026-12-15） | 可定位实现 | 验收证据（仓库相对链接） | 缺口/未验证 |
|---|---|---|---|---|
| 前台（应用可见、未锁屏） | **已实现（代码+自动化子集）**：宿主把已接受消息经事件流推送；客户端流帧合并进 shell；前台不弹系统通知（仍推进去重水位）。旧宿主/断流回退 1.2s 前台读与 15s 刷新。 | 宿主：[messages_module.dart:156-168](../../apps/host/lib/src/messages/messages_module.dart#L156-L168) `_publishAccepted` → `MessageEventPublisher`（[message_event_publisher.dart:17-20](../../apps/host/lib/message_event_publisher.dart#L17-L20)）→ `StreamHub.publishMessageEvent`（[stream_hub.dart:255](../../apps/host/lib/src/stream/stream_hub.dart#L255)）只扇出给可见账号。客户端：`_startEventStream`（[runtime.dart:5904](../../apps/client_flutter/lib/app/runtime.dart#L5904)）、`_onStreamFrame`（[:5987](../../apps/client_flutter/lib/app/runtime.dart#L5987)）、`message.event`/`message.revision`（[:6015-6018](../../apps/client_flutter/lib/app/runtime.dart#L6015-L6018)）、`_applyStreamMessage`（[:6072](../../apps/client_flutter/lib/app/runtime.dart#L6072)）、`_applyStreamRevision`（[:6120](../../apps/client_flutter/lib/app/runtime.dart#L6120)）、断线退避重连（[:6038-6049](../../apps/client_flutter/lib/app/runtime.dart#L6038-L6049)）；通知门禁前台抑制（[message_notifications.dart:86](../../apps/client_flutter/lib/app/message_notifications.dart#L86)，runtime 传 `_voiceFlutterResumed`，[:6205](../../apps/client_flutter/lib/app/runtime.dart#L6205)）。 | 宿主 [stream_hub_test.dart](../../apps/host/test/stream_hub_test.dart)（25 项用例定义：仅可见账号收到事件、`StoredMessage.toPayload` 形状、顺序、修订与 AI 增量、握手/坏帧/关闭）；客户端 [latency_p0_stream_test.dart](../../apps/client_flutter/test/latency_p0_stream_test.dart)（9 项：握手/心跳/推送行、未知会话留给刷新、AI 预览、断流退避重连与轮询兜底）；[runtime_message_notification_test.dart](../../apps/client_flutter/test/runtime_message_notification_test.dart)（前台刷新不通知）；[message_notification_policy_test.dart](../../apps/client_flutter/test/message_notification_policy_test.dart)（前台行被抑制但仍推进水位）。 | 未做真实设备前台聊天与真实宿主/网络 E2E；真实弱网/后台切前台/切号过程中的流重连未做设备验证；不据此声称完整 FR-09 同步验收。 |
| 保活后台（进程存活、Android 前台服务） | **已实现 S1 本地通知（代码+自动化子集；仅活进程）**：前台服务维持进程/连接；后台同步或推送接受的消息经门禁生成“每会话一条、原地更新”的系统通知；点击打开会话并清除；锁屏+“隐藏通知正文”时正文替换为“新消息”。 | 客户端：`_ensureForegroundService`（[runtime.dart:6161](../../apps/client_flutter/lib/app/runtime.dart#L6161)，登录后 [:4195](../../apps/client_flutter/lib/app/runtime.dart#L4195)）→ `setForegroundService`（[MainActivity.kt:222-229](../../apps/client_flutter/android/app/src/main/kotlin/com/jingyu/client_flutter/MainActivity.kt#L222-L229)）→ [KeepAliveService.kt:47-54](../../apps/client_flutter/android/app/src/main/kotlin/com/jingyu/client_flutter/KeepAliveService.kt#L47-L54)；同步候选 `_recordSyncNotificationCandidate`/`_flushSyncNotificationCandidates`（[runtime.dart:6178-6194](../../apps/client_flutter/lib/app/runtime.dart#L6178-L6194)）与推送行 `_applyStreamMessage` 都会调 `_maybeNotifyMessage`（[:6196](../../apps/client_flutter/lib/app/runtime.dart#L6196)）→ 门禁 `MessageNotificationGate.consider`（[message_notifications.dart:48-100](../../apps/client_flutter/lib/app/message_notifications.dart#L48-L100)）→ `_postMessageNotification`（[runtime.dart:6213-6228](../../apps/client_flutter/lib/app/runtime.dart#L6213-L6228)）→ `showMessageNotification` 桥（[MainActivity.kt:230-250](../../apps/client_flutter/android/app/src/main/kotlin/com/jingyu/client_flutter/MainActivity.kt#L230-L250)）→ `MessageNotifications.show`（[MessageNotifications.kt:65-107](../../apps/client_flutter/android/app/src/main/kotlin/com/jingyu/client_flutter/MessageNotifications.kt#L65-L107)）；渠道 `jingyu_messages` 为 `IMPORTANCE_DEFAULT` + `VISIBILITY_PRIVATE`（[KeepAliveService.kt:30-34](../../apps/client_flutter/android/app/src/main/kotlin/com/jingyu/client_flutter/KeepAliveService.kt#L30-L34)）；点击/冷启动选择会话（[MainActivity.kt:644](../../apps/client_flutter/android/app/src/main/kotlin/com/jingyu/client_flutter/MainActivity.kt#L644)、[runtime.dart:1168-1182](../../apps/client_flutter/lib/app/runtime.dart#L1168-L1182)、[:6248](../../apps/client_flutter/lib/app/runtime.dart#L6248)），选中会话时清除通知（[:5643](../../apps/client_flutter/lib/app/runtime.dart#L5643)、[:6230](../../apps/client_flutter/lib/app/runtime.dart#L6230)）。 | 客户端 [runtime_message_notification_test.dart](../../apps/client_flutter/test/runtime_message_notification_test.dart)（6 项：后台刷新单次通知去重、前台/自己/闪照不通知、权限撤销抑制与恢复、点击选中并清除、冷启动点击、认证后启动前台服务）；[message_notification_policy_test.dart](../../apps/client_flutter/test/message_notification_policy_test.dart)（12 项：前台/自己/闪照抑制并推进水位、锁+隐藏正文遮罩、标题正文限长、每会话独立水位、未读数 1–9999、AI 未请求主动消息不预览）；Android JVM [MessageNotificationWireTest.kt](../../apps/client_flutter/android/app/src/test/kotlin/com/jingyu/client_flutter/MessageNotificationWireTest.kt)（4 项：会话 id 校验/通知 id 稳定/文本裁剪/未读钳制；CI `android-jvm` job 执行 `:app:testDebugUnitTest`）；模拟器集成测试定义见 [notify_s1_smoke_test.dart](../../apps/client_flutter/integration_test/notify_s1_smoke_test.dart) 与 [android-nightly.yml:34-68](../../.github/workflows/android-nightly.yml#L34-L68)（见 8.2：无执行记录）。 | **未执行模拟器/真机验收**：真实 Android 后台保活时长、厂商省电/Doze 行为、通知权限授予/撤销、锁屏与悬浮预览实际遮罩、点击/冷启动/多通知行为；`setForegroundService` 与 `KeepAliveService` 无设备级自动化证据；仅覆盖“进程存活且 socket/刷新可达”的 S1 范围。 |
| 进程退出（划掉/强杀/重启） | **未实现/未交付**：仅活进程可发通知；划掉、强杀、重启后没有系统消息通知，也无后台推送/ntfy 兜底；重开应用后靠同步/刷新补齐。 | [MessageNotifications.kt:45-52](../../apps/client_flutter/android/app/src/main/kotlin/com/jingyu/client_flutter/MessageNotifications.kt#L45-L52) 明确 S1 范围“only a live process can post these…swipe-away/force-stop/reboot remains uncovered”；[KeepAliveService.kt:46-53](../../apps/client_flutter/android/app/src/main/kotlin/com/jingyu/client_flutter/KeepAliveService.kt#L46-L53) 前台服务 `START_NOT_STICKY`，连接通知文案“保持消息连接；系统限制下可能漏接”；[runtime.dart:5901-5903](../../apps/client_flutter/lib/app/runtime.dart#L5901-L5903) 流仅在前台/登录会话打开。 | 无设备/自动化证据可证明进程退出后的通知（本就不存在）；不以连接保活通知或来电通知替代消息通知。 | 进程退出/重启后的消息提醒、点击定位、免打扰/静默窗、可选 ntfy 推送均未交付；不得在发布说明中宣称系统通知已完整支持。 |
| 多人群主持（自动主持） | **未接入 / 需单独核实、待测**：宿主只有群主持设置（GET/PUT）与纯行为闸门/意图记录服务；默认关闭；**未装配生产群 AI 触发链**，意图记录→真实 admission/消息发送的事务串联仍是明确缺口。 | [hosting_service.dart:1-10](../../apps/host/lib/src/creative/hosting/hosting_service.dart#L1-L10)（只评估/记录意图，不生成文案、不写消息；生产触发链未装配）、[:41-44](../../apps/host/lib/src/creative/hosting/hosting_service.dart#L41-L44)（默认不开主持、日限 3、最小间隔 30s）；[hosting_module.dart:32-42](../../apps/host/lib/src/creative/hosting/hosting_module.dart#L32-L42) 仅 settings/records 路由；`GroupRulesModule` 只处理“被单个 AI 提及的简单文本”单轮回复（见下），无多 AI/多轮主持调度。 | 宿主 [hosting_service_test.dart](../../apps/host/test/hosting_service_test.dart)（13 项用例定义：设置/纯闸门/意图记录/关闭即时生效/审计回滚）与 [hosting_routes_test.dart](../../apps/host/test/hosting_routes_test.dart)（5 项）仅覆盖配置与纯闸门；[group_rules_host_test.dart](../../apps/host/test/group_rules_host_test.dart) 仅覆盖单轮 S1。 | **自动主持（多人群主持）与多 AI 多轮发言未实现/待测**，不因设置页/路由存在而记为已实现；群聊 S2、模型生成文案、主持间隔与真人对话联动均未接；需单独核实/排期与设备验证。 |
| 单轮回复（群内被 @ 的 S1 快速回复） | **已实现（宿主自动化子集）**：群内文本且恰好提及一个 AI、命中内置规则且分类为 simple 时，宿主以该 AI 身份回一条 S1 文本；同一消息幂等（确定性 clientMsgId），走群 AI 策略限额（被提及）、预算与准入复核，落库后发布实时事件并建索引。复杂/未命中/多提及/未提及均沉默。 | [group_rules_module.dart:50-73](../../apps/host/lib/src/brain/group_rules_module.dart#L50-L73)（单提及+简单文本+规则命中→dispatch）；装配 [brain_modules.dart:204-261](../../apps/host/lib/src/composition/brain_modules.dart#L204-L261)（`OwnerS1Dispatch` + `GroupAiPolicy.tryConsumePost(mentioned: true)` + append 后发布）与 [:270-279](../../apps/host/lib/src/composition/brain_modules.dart#L270-L279)（dispatch 回调）；调度顺序/幂等/索引见 [owner_s1_dispatch.dart:70-105](../../apps/host/lib/src/brain/owner_s1_dispatch.dart#L70-L105)。 | 宿主 [group_rules_module_test.dart](../../apps/host/test/group_rules_module_test.dart)（1 项）、[group_rules_composition_test.dart](../../apps/host/test/group_rules_composition_test.dart)（3 项：默认注册/组合扇出/失败不阻塞）、[group_rules_host_test.dart](../../apps/host/test/group_rules_host_test.dart)（12 项用例定义：默认 HTTP 落一条 canonical S1 且重复不重发、L0/缺失静默、复杂/未知/短句沉默、未提及/外部目标沉默、实时策略拒绝、来源重核、群主转移、ID 歧义、未知 provider fail-closed）、[owner_s1_dispatch_test.dart](../../apps/host/test/owner_s1_dispatch_test.dart)（4 项：幂等追加与索引、append 失败、索引失败不回滚、准入间来源变化停止）。 | 仅 S1 内置规则单轮：无群聊 S2/模型生成、无多轮、无自动主持、无跨群/好友群联动；真实群聊多设备/真机未验证；群聊 S1 计费/预算观不在本切片证据内。 |
| ACK 回执与设备读位点（跨设备未读补充） | **设备级 ACK 已实现；跨设备未读一致未实现/需单独核实、待测**：宿主按（会话, 设备）记录已读游标，POST ack 经认证、成员与入群历史校验、单调不回退并裁剪到 head；客户端推进本地已读并发一次尽力而为的回执。**宿主未提供读取/同步设备读位点的路由**，客户端未读数按本机缓存与本地 `readSeqFor` 计算，另一台设备打开会话不会同步清掉本机未读。 | 宿主：[messages_module.dart:205](../../apps/host/lib/src/messages/messages_module.dart#L205)（路由）与 [:1518-1568](../../apps/host/lib/src/messages/messages_module.dart#L1518-L1568)（重认证/成员/历史边界/校验/存储）；表 [messages_migrations.dart:22](../../apps/host/lib/src/messages/messages_migrations.dart#L22) `message_acks(conversation_id, device_id, seq)`；[sqlite_message_store.dart:336-352](../../apps/host/lib/src/messages/sqlite_message_store.dart#L336-L352) upsert `MAX(seq)` 与读回。客户端：`_markConversationRead`（[runtime.dart:5654](../../apps/client_flutter/lib/app/runtime.dart#L5654)）、`_sendReadReceipt`（[:5698-5726](../../apps/client_flutter/lib/app/runtime.dart#L5698-L5726)，每次成功推进只发一次）、未读计算 `_unreadFor`（[:1381-1389](../../apps/client_flutter/lib/app/runtime.dart#L1381-L1389)，本机 `shell.readSeqFor`）。 | 宿主 [message_ack_boundary_test.dart](../../apps/host/test/message_ack_boundary_test.dart)（4 项：失效/轮换凭据与缓存 principal 不匹配、缺失策略/畸形/多余字段 fail-closed、非成员/未知/歧义会话拒绝、双设备独立单调并裁剪到 head 且重启保留）；客户端 [runtime_unread_test.dart](../../apps/client_flutter/test/runtime_unread_test.dart)（未读计数、打开会话单次 ack、重开清未读、自己消息不计、空会话不造 ack、ack 失败静默不重试、锁屏竞态）。 | **跨设备未读一致未实现**：无读位点读取/同步路由与跨端融合，单设备已读不会清除另一设备未读；需单独核实/待测，不据此声明 FR-09/AC-18 的跨设备未读通过。 |

### 8.2 模拟器 / 真机 / 未执行项（分开列）

- **模拟器结果**：仓库内**没有** S1 消息通知功能的模拟器执行结果记录。现有仅是设备集成测试定义 [notify_s1_smoke_test.dart](../../apps/client_flutter/integration_test/notify_s1_smoke_test.dart)（`S1 background notification appears and clears on open`：后台追加一条 canonical 行→断言 `listActiveMessageNotifications` 出现真实通知行→打开会话后清除）和 [android-nightly.yml:34-68](../../.github/workflows/android-nightly.yml#L34-L68) 的 API 36 emulator 脚本（含授予 `POST_NOTIFICATIONS` 与日志断言）；[requirements-traceability.md:543-544](../requirements-traceability.md#L543-L544) 的 A8 记录明确当时“夜间设备与 HTTP workflow 尚未在 GitHub/真实宿主执行”。工作流/脚本存在不等于已执行；本项 P3-02 也未运行模拟器或该集成测试。
- **真机结果**：没有 S1 消息通知/点击打开/锁屏遮罩/后台保活的真机执行记录。`docs/acceptance.md` §Q 的真机验收（2026-12-02）早于 S1 通知实现，其 AC-16/AC-30 行仍是“无消息通知消费者”的历史快照；不能用其中应用锁 S12 等子项替代消息通知验收。
- **非设备自动化用例（本项为文档对账，未重跑；结果以各 PR/CI 记录为准）**：宿主 `stream_hub_test.dart`、`group_rules_module_test.dart`、`group_rules_composition_test.dart`、`group_rules_host_test.dart`、`owner_s1_dispatch_test.dart`、`message_ack_boundary_test.dart`；客户端 `message_notification_policy_test.dart`、`runtime_message_notification_test.dart`、`latency_p0_stream_test.dart`、`runtime_unread_test.dart`；Android JVM `MessageNotificationWireTest.kt`。
- **未执行项**：模拟器与真机上的通知权限授予/撤销、保活后台时长、Doze/厂商省电、锁屏与悬浮预览、通知点击/冷启动、多会话通知；多人群主持、群聊 S2、跨设备未读一致、多设备同步、免打扰/静默窗、ntfy 兜底、通知栏快捷回复。

### 8.3 与历史文档/验收的关系

- 本文 §1–§7 与 `docs/implementation-status.md` 的「明确未完成」段（历史快照）继续保留；当前状态以本节与 `docs/implementation-status.md` 的 2026-12-15 小节为准。
- `docs/acceptance.md` 的 AC-16/AC-30、`docs/requirements-traceability.md` 的 REQ-P1-04 仍按各自日期快照记录，本项没有改写它们，也不因本节而升级任何 AC/REQ；后续验收对账需把“S1 本地通知已实现（仅活进程）+ 自动主持/跨设备未读/进程退出未实现或待测”分开登记。
