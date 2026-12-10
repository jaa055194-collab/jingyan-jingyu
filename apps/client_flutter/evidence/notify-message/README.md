# S1 进程存活期「后台新消息」系统通知（证据）

基线：`origin/main c52c020`（PR #323 已 rebase；S1 原开发基为 `7864d53`）。分支：`agent/notify-s1/overnight-audit-b5ecff4115d2`。
本目录只记录 S1 的实现与验证；没有 Owner 的 Live2D/VRM 模型包、真实用户数据或凭据。

## 范围

- Android 进程仍存活、App 切到后台（生命周期非 `resumed`）时，收到宿主 canonical 新消息后，通过既有 `jingyu/platform` MethodChannel 发出一条系统通知；每个会话一条并原地更新，带未读数。
- 自己发送的消息、闪照、AI 流式草稿预览不通知；同一会话同一 seq 不重复通知。重复刷新/重连不会重放通知。
- 应用锁已锁定且开启「隐藏通知正文」时，正文以「新消息」遮蔽（复用现有 `AppLockController.notificationBody` 语义）；标题仍保留会话名。Android channel 为 `jingyu_messages`，锁屏可见性 `VISIBILITY_PRIVATE`。
- 点击通知带 conversationId 进入对应会话并清除该会话通知；冷启动或锁屏未解锁时先暂存，待首次会话列表就绪/解锁后再选择。
- 接入并消费 `notificationPermissionChanged` 回调；权限明确为 false 时不发通知、不崩溃。
- 前台服务改为在认证会话后的刷新入口尽早启动（`START_NOT_STICKY` 保留，未引入 headless engine），而不是必须等完整同步成功。

**非目标/限制（必须和 QQ/微信式推送区分）**：没有 FCM/ntfy/UnifiedPush/公共推送依赖，没有外部推送投递。从最近任务划掉、force-stop、设备重启、OEM 强杀、未解锁应用锁下后台传输仍不能保证送达；这是后续推送架构选型问题。通知连接栏沿用「可能漏接」语义。应用锁开启后，既有的后台锁定策略仍阻 止同步/推送；本切片没有放宽它。

## 变更文件

- `apps/client_flutter/lib/app/message_notifications.dart`：纯策略（前台抑制、自己/闪照跳过、按 (conversationId,seq) 去重、会话标题/正文限长与占位、锁定+隐藏正文遮蔽、未读数钳制）。
- `apps/client_flutter/lib/app/runtime.dart`：后台 stream/sync 接收路径通知候选、按会话聚合/去重、点击深链与暂存、权限回调、FGS 启动位置、打开会话清除通知、登出/会话切换重置。
- `apps/client_flutter/android/app/src/main/kotlin/.../MessageNotifications.kt`：channel/通知构建/每会话稳定 id/聚合/取消/PendingIntent extra/active rows 只读诊断。
- `KeepAliveService.kt`：新增 `jingyu_messages` channel（PRIVATE）。
- `MainActivity.kt`：`showMessageNotification`、`cancelMessageNotifications`、`listActiveMessageNotifications`（设备测试诊断）、冷启动/点击深链 extra、登出清理。
- 新增测试：`test/message_notification_policy_test.dart`、`test/runtime_message_notification_test.dart`、`integration_test/notify_s1_smoke_test.dart`、`MessageNotificationWireTest.kt`。

## 验证（RED → GREEN）

1. **RED**：先写测试。早期运行因新纯策略文件不存在、`notificationPermission` getter 未实现、Kotlin `return` 位置错误而失败/不编译（TDD 红）；开发基线上 `VrmViewerRoutesTest.kt` 的 `pending` 编译错误已由 main 修复，rebase 后不再需要本分支的临时测试修复。之后实现逐项转绿。
2. **GREEN（Dart，16 项）**：[logs/dart-tests.txt](logs/dart-tests.txt) — 最终 `01:04 +16: All tests passed!`。冷启动 tap 测试首次暴露了 `_publishSnapshot` 过早清空 pending 导航的问题，已修复后重跑通过。
3. **GREEN（定向回归，61 项）**：[logs/regression.txt](logs/regression.txt) — `message_notification_policy`、`runtime_message_notification`、`runtime_latency`、`runtime_app_lifecycle_lock`、`runtime_unread`、`latency_p0_stream`、`runtime_refresh_native_fault`、`runtime_auth`，最终 `00:39 +61: All tests passed!`。
4. **GREEN（Kotlin JVM，42 项，0 fail）**：[logs/jvm-tests.txt](logs/jvm-tests.txt) — rebase 后 `gradlew :app:testDebugUnitTest --offline` 成功；`MessageNotificationWireTest` 4 项新增通过。
5. **Analyze**：[logs/flutter-analyze.txt](logs/flutter-analyze.txt) — rebase 后最终树 `flutter analyze --no-pub` 输出 `No issues found!`（219.2s）。
6. **APK 构建（rebase 前）**：[logs/apk-build.txt](logs/apk-build.txt) — `flutter build apk --debug` 成功，含字节数与 SHA-256；rebase 后未重打包（任务只要求定向测试/analyze/JVM；main 未改 S1 源文件）。
7. **真实设备（模拟器）通知记录**：[logs/integration-first-run.txt](logs/integration-first-run.txt) — 首次 on-device run 真实 `NotificationManager.activeNotifications` 结果：后台新消息前为 `[direct-ai]`，打开后为 `[]`，测试 `All tests passed!`。证明的是通知记录存在/清除，不是截图猜测。

## 明确未做/证据边界

- **全量客户端 Dart suite 未作为本切片通过性声明**：早期在冷启动修复前启动过一次全量套件（约 30 分钟未收敛，按协调停止）；最终用上面的 16+61 项定向覆盖代替。`tool/check.ps1` 当前本就不含 client_flutter，客户端套件需单独运行。若 Lead 要求全量通过，另起时间窗跑。
- **通知栏视觉截图未交付**：一次截屏尝试误匹配到 channel 注册项而不是已发布通知记录，文件已丢弃；之后为正确截图重跑测试被共享模拟器协调停止（task-8 占用 `emulator-5554`）。不声称存在截图证据。后续模拟器释放后可用同一 `notify_s1_smoke_test.dart` 补拍。
- 没有实机、厂商 ROM、Doze/Doze+锁屏、force-stop、重启、划掉任务、应用锁后台升级报告；这些均超出 S1。没有音频播放。
- **Rebase 说明**：PR #323 已从 `7864d53` 派生 rebase 到 `origin/main c52c020`。main 已自带 `VrmViewerRoutesTest.kt` 的修复，因此本分支不再携带该临时测试修复 commit；S1 源文件（runtime/MainActivity/KeepAlive/新增测试）在 rebase 中保持语义不变。设备首跑日志为 rebase 前同一 S1 代码树（main 未改这些 S1 文件），rebase 后未再跑设备测试（模拟器被其他任务占用）；16 项通知测试、61 项定向回归、42 项 Kotlin JVM 与 analyze 均在 rebase 后的树上重跑通过。

## 复现

```powershell
cd apps/client_flutter
flutter pub get --offline
flutter test --no-pub test/message_notification_policy_test.dart test/runtime_message_notification_test.dart
flutter test --no-pub test/message_notification_policy_test.dart test/runtime_message_notification_test.dart test/runtime_latency_test.dart test/runtime_app_lifecycle_lock_test.dart test/runtime_unread_test.dart test/latency_p0_stream_test.dart test/runtime_refresh_native_fault_test.dart test/runtime_auth_test.dart
flutter analyze --no-pub
flutter build apk --debug
```

Android JVM（首次需从 Flutter SDK cache 复制 gitignore 的 `gradlew`/`gradle-wrapper.jar`，并准备 `android/local.properties`）：

```powershell
cd apps/client_flutter/android
.\gradlew.bat :app:testDebugUnitTest --offline --console=plain
```

设备验证（模拟器释放后、先授予权限）：

```powershell
adb -s emulator-5554 install -r apps/client_flutter/build/app/outputs/flutter-apk/app-debug.apk
adb -s emulator-5554 shell pm grant com.jingyu.client_flutter android.permission.POST_NOTIFICATIONS
cd apps/client_flutter
flutter test integration_test/notify_s1_smoke_test.dart -d emulator-5554 --no-pub
```
