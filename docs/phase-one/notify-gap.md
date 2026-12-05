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
