# R3/N2（PR2）系统推送端口、四时间点回执与 Android WorkManager 离线补偿

范围：Flutter 客户端 + Android 原生（`apps/client_flutter`）。PR1（core 契约 / protocol 路由 / host）由 lead 实现，本目录只覆盖 PR2 的实现与证据。**未修改 `packages/jingyu_core`、`packages/jingyu_protocol`，未新增第三方依赖，未改任何可见 Flutter UI（无设置页/开关/截图义务）。**

## 1. 范围与能力边界（先说清）

| 能力 | 状态 |
|---|---|
| 客户端推送通道端口（可用性探测、令牌刷新、绑定登记/注销、中性载荷接收） | **接口已接入，厂商实现待接入**：`jingyu/push` 原生桥 + Dart `PushChannelAdapter` |
| 默认通道 | `UnavailablePushChannelAdapter` 与原生 `channelState/refreshToken` 均显式报告 `available: false`（`vendor_sdk_not_integrated`）；**本机没有 FCM/国内厂商 SDK，也不伪造 token、绑定或投递** |
| FCM/华为/小米/OPPO/vivo/荣耀 SDK 接入、签名、资质、隐私申报、真实投递 | **待验/未接入**：无 firebase / google-services / 厂商依赖；`jingyu/push` 的 `channelState`、`refreshToken`、`onNeutralPayload` 是真实 SDK 的接入点 |
| 中性厂商载荷 | 仅 `{"v":"1","kind":"sync","ref":"<opaque-delivery-reference>"}`；Dart 与 Kotlin 双侧严格解析，含内容字段即丢弃且不记录；FCM 侧只接受 data-only（本实现不接受/不产生 notification 块） |
| 四时间点回执（hint / received / displayed）+ 离线队列 | 已实现并有自动化覆盖；accepted 只由宿主网关判定，read 复用宿主 ack 同事务登记，客户端不另报 read receipt |
| Android WorkManager 补偿（纯原生、无网络、不起 Dart） | 已实现并有 JVM 用例覆盖；只发中性本地通知（`鲸言鲸语` / `新消息`），只补偿 Dart 已裁决的行 |
| 通道不可用时的前台事件流 + 差集 + 重连 HelloFrame 差集 | 保留原实现不变，received/displayed 仍可经 `POST /api/v1/push/receipts` 上报（无绑定即同步路径证据，`generation=0`） |
| 真机 ARM64、真实厂商通道、Doze、强停重开、系统重启、真实多设备跨端阅读 | **未验证**（见 §6 矩阵） |

## 2. 改动文件

### Dart（`apps/client_flutter/lib`）
- `net/push_api.dart`：`PUT/DELETE /api/v1/push/devices/current`、`POST /api/v1/push/receipts`（1–50 有界批量，双引用形状）、`GET /api/v1/push/deliveries/{deliveryId}`（严格时间线解析，404 → null）。全部响应严格、有界校验（未知键/类型/序号/时间范围/非法 ref 一律 `FormatException`），复用 `HostConnection` 的鉴权续签与失败分类；`HostRequestException.invalidArgument/notFound/unavailable` 语义保留。
- `app/notifications/push_channel.dart`：`PushChannelAdapter`（`initialize`/`refreshToken`/`attach`/`detach`/`hints`）、`UnavailablePushChannelAdapter`、`AndroidPushChannelAdapter`、`PushChannelState`、`PushIncomingHint`、`PushPayloadRouter`（只接受中性载荷）、`PushNativeBridge`（`jingyu/push` 的 `publish`/`clear`/`consumePending`/`onNeutralPayload`）、`PushNativePending`（严格解析 worker 回执与 hint）、`PushSnapshotCodec`（N1 行 → 中性快照）。
- `app/notifications/delivery_timeline.dart`：本地回执台账 + 离线队列 `<dataDir>/push_receipts.json`。只存 `v/accountId/receipts[{fact, accountId, attempts, nextAttemptAt?}]`，fact 只含 `kind/occurredAt/deliveryId/intentKey/revision/conversationId/messageId/seq`，**无正文、标题、发送者名、文件名、token**。批量 ≤50、重复去重（`kind|deliveryId` 或 `kind|intentKey`）、未发送的 displayed 可被更高 revision 替换、有界指数退避（`pushRetryDelay`，30s→30min 封顶）、`recorded/duplicate/rejected` 均视为已结算（rejected 不重试）、整批 400 丢批不反复毒化、整批 400/格式异常与网络失败分类不同、重启加载补送、切号/登出 `clear()` 立即删内存与文件、他账号/损坏文件拒绝加载。
- `app/runtime.dart`（精准接线，无结构改动）：
  - 初始化创建 ledger 与适配器并探测通道；登录/账号就绪后仅在 `state.available` 时登记绑定，令牌变化时重新登记（新代次）；
  - `applySyncPage` 整轮同步后按**最终有效行**逐条 `received`（不是每会话只留最新一条；只报 `sender != self`，撤回墓碑不报）；流式 `acceptMessage` 对应用后的有效行 `received`；
  - `_postNotificationIntent` 优先 `showMessageNotificationVerified`，回退旧 `showMessageNotification`（`MissingPluginException` 或非 Map/空响应）；仅 `posted`（或旧返回 `true`）记 displayed，`duplicate/denied/channel_disabled/invalid/submitted/failed` 均不记；
  - hint：收到中性 hint → `getDelivery` 200 → 记 `hint`（带 deliveryId）并触发差集；404/未知/他账号 → 忽略；hint 绝不直接产生 `received`；
  - 每次 N1 行变化/账号发布/后台化/绑定变化向原生 `publish` 中性快照（含 `generation`）；重连/在线刷新时消费原生 worker 回执 + 缓存 hint + `needsSync` 刷新 + 强制 flush 队列；`_markConversationRead` 保持现状（宿主 ack 同事务记 read）；
  - 登出与切号：旧连接上尽力 `DELETE /push/devices/current`（2s 超时，先删后关连接），清本地队列文件、`jingyu/push` `clear`（原生绑定/快照/待处理回执/hint/Worker 行）、清内存 hint/代次，停止 Worker（由原生 clear 取消唯一周期任务）；dispose 只释放监听，**不**清原生快照（供 Worker 补偿）。

### Android（`android/app/src/main/kotlin/com/jingyu/client_flutter/`）
- `push/PushContract.kt`：纯 JVM 中性模型与严格校验（payload、binding、snapshot、行、publish 参数、显示门禁/取证结果、回执/提示的 camelCase+ISO 线形）。
- `push/PushPayloadHandler.kt`：中性载荷入口；仅在活动绑定的账号+代次下登记 pending hint，旧账号/旧代次丢弃；含内容字段不记录。
- `push/PushRecoveryPass.kt`：补偿决策（账号/代次裁决、清理、取消、中性补发、blocked 防重放、回执落库、needsSync）。
- `push/PushBindingStore.kt`、`push/PushSnapshotStore.kt`、`push/PushReceiptStore.kt`：接口（纯 JVM 可测）；`push/PushRecoveryAndroid.kt`：SharedPreferences 实现（`jingyu_push_state`，`commit()`；`publish(binding, snapshot)` 原子提交）、`AndroidPushNotifier`（只发固定中性文案）、`PushStateCleaner`（清理原生状态 + 取消消息行 + 停止 Worker）。
- `push/PushRecoveryWorker.kt`：WorkManager `Worker` + `PushRecoveryScheduler`（唯一名 `jingyu_push_recovery`，15 分钟周期，`ExistingPeriodicWorkPolicy.UPDATE`，指数退避 30s）。仅当存在兼容的非空快照（活动绑定同账号同代次，或无绑定的 `generation=0` 快照）才注册；登出/切号/无快照/空行/过期清理后取消。
- `push/PushChannel.kt`：`jingyu/push` 桥（`publish/clear/consumePending/channelState/refreshToken/onNeutralPayload`）。`channelState`/`refreshToken` 恒报不可用（厂商实现待接入）。
- `MessageNotifications.kt`：新增 `showVerified(...): PushShowResult`，`posted` 需 `NotificationManager.activeNotifications` 核实行存在，查不到保守返回 `submitted`（不记 displayed）；旧 `show(...)` 签名不变并委托新实现（`POSTED/SUBMITTED → true`），原 JVM 用例不变。
- `MainActivity.kt`：挂 `jingyu/push`；`jingyu/platform` 新增 `showMessageNotificationVerified`（同参数，返回 `{status, conversationId, intentKey, revision}`）；`clearSession` 联动 `PushStateCleaner.clear`；`onDestroy` 释放桥（持久化状态保留）。

## 3. 四时间点语义（与 GPT 大人口径一致）
- `accepted`：仅宿主网关受理，客户端不参与。
- `hint`：设备收到中性唤醒提示。**先** `getDelivery` 拿到授权时间线才记 `hint`（deliveryId）；404/他账号/未知即丢弃；与 `received/displayed/read` 分开记录。
- `received`：只来自落盘的有效业务行——同步整轮 `applySyncPage` 后按最终有效行逐条、流式 `acceptMessage` 应用有效行后，且 `sender != self`。**绝不用 hint 或推送受理冒充送达。**撤回墓碑、自己发的消息不产生 received；同一消息事件流/差集重复到达只报一次（游标只让一条新行入缓存，台账按键去重，宿主幂等）。
- `displayed`：仅原生核实行存在（`showMessageNotificationVerified → posted`）或旧桥 `showMessageNotification → true`。拒权/渠道禁用/重复/无行存在证据（`submitted`）/异常均不记 displayed；Worker 也只把实际 post 成功且核实行存在的行写入 `PushReceiptStore`，下一次 Dart 会话恢复后消费上传。拒权期间记 received、无 displayed；恢复权限不重放旧提醒（N1 裁决水位 + 原生 revision 表 + worker blocked 键）。
- `read`：复用宿主 `_markConversationRead`/ack 的同事务登记，客户端不另报 read receipt；intentKey 对应关系由 `msg:<accountId>:<conversationId>:<seq>` 统一（N1 与推送回执同键）。

## 4. WorkManager 补偿能力限制（必须写清）
1. **Worker 不联网、不启动 Dart、不持有同步凭据**：Dart 会话完全停止且没有真实厂商通道时，新到的远端消息**不会**由 Worker 拉到；它们在下一次有效同步（重开 App 的刷新/HelloFrame 差集/15s 刷新/前台 1.2s 读）恢复。
2. 快照是「Dart 已经过 N1 裁决、仍有效的通知行」（中性元数据：`intentKey/revision/channel/conversationId/messageId/seq/unread/accountId/expiresAtMs`，无正文），用于补偿「已裁决但进程在通知 post 之前退出」的窗口；Worker 只发固定中性文案（`鲸言鲸语` / `新消息`），快照结构本身无文本可泄漏。
3. 快照带 24h 过期；过期/已读/撤回/被取代的行会被取消并从快照剔除（依据「最新快照中是否存在该行」+ `expiresAtMs` + blocked 键）。
4. **强停（force-stop）后 Android 不跑 Worker**，直到用户重开 App（平台事实，与 G5 一致）；重开后由差集补齐 + 回执补送。Doze/重启的调度由系统决定（WorkManager 保持周期任务，但不承诺精确时刻）。
5. 无真实厂商通道时（默认）登记不到绑定，快照按 `generation=0` 持久化，回执仍走 receipts API；这是同步路径证据，不冒充推送送达。
6. 离线退出：本地队列/快照/绑定/Worker 立即失效；在线登出/切号先在旧连接上尽力 DELETE（2s 超时）。**离线登出无法通知宿主**，同一账号下次登录的 PUT 会轮换代次；他账号绑定在宿主侧的失效需要由宿主的代次/过期规则保证（PR1 侧，见 §7 风险）。

## 5. 自动化已验证项（本机执行）

### Dart 单元/集成（真 HttpServer + HostConnection）
- `test/push_api_test.dart`：严格注册/解绑/回执/时间线解析、双引用回执体、批量上限（空/51 拒）、结果索引/状态/deliveryId/kind/state 严格校验、404→null、401 续签一次、400/503/网络失败分类。
- `test/push_channel_test.dart`：中性载荷接受/拒绝（含 title/body/accountId/conversationId、错误版本/kind/坏 ref/非字符串值）、平台可用性严格解析、`UnavailablePushChannelAdapter` 显式不可用、Android 桥 attach/detach 与严格 hint 转发、缺桥降级、快照只含中性键且无正文、`PushNativePending` 严格解析。
- `test/delivery_timeline_test.dart`：文件只含中性键；批量 50+7；失败保留并退避；到期前不主动重发、强制重发补送；指数退避封顶 30min；recorded/duplicate/rejected 结算；上传中断后重发被宿主认作 duplicate；200 但结果缺失保留重试、400 整批丢弃；重复观察去重与更高 displayed revision 替换；重启重载补送；切号/登出清队列与他账号/损坏文件拒绝。

### Dart 运行时（`test/runtime_push_receipts_test.dart`，fake host + `jingyu/platform`/`jingyu/push` mock）
- 离线→重连差集多页（`afterSeq 0→2→4`，双游标收敛）**逐条 received 且只一次**；自己消息与撤回行不报；每会话只弹一条有效提醒；随后刷新无重复。
- 通道不可用：不登记绑定，received/displayed 仍上传；快照 `generation=0`、`binding=null`、只有中性键且无正文；优先用 `showMessageNotificationVerified`。
- 通道可用：PUT 体（provider/token/platform/appVersion）与授权头正确、原生发布同代次；令牌轮换产生新代次并重新发布。
- denied/submitted/duplicate 不记 displayed；恢复后旧提醒不重放、新消息才 displayed；旧 bool 桥回退（true 才 displayed）。
- hint → 拉时间线 → `hint` 回执 + 触发差集；同步未成功时没有 received（hint ≠ 送达）；未知/他账号 hint 忽略且只查一次。
- 原生 worker `displayed` 回执与 hint 在 Dart 重启后被消费并上传，`needsSync` 触发刷新，旧 pending 清空。
- 离线回执队列在重启后补送且仅一次，随后不再重复。
- 登出：旧连接 DELETE、原生 clear、本地队列文件删除；换账号后旧账号 worker 回执/hint 被丢弃、迟到 hint 404 忽略、回执只带新账号 intentKey。
- 运行时 A→B 切号：旧连接 DELETE、原生/本地清理、新账号登记与回执隔离，迟到旧 hint 忽略。

### Android JVM（`android/app/src/test/kotlin/com/jingyu/client_flutter/push/PushRecoveryTest.kt`）
- 中性载荷严格接受/拒绝（内容字段、错误版本/kind/坏 ref/非字符串值）；hint 只登记活动绑定账号+代次、无绑定不记。
- 快照/publish 严格校验：行含 `title/body/text/preview/senderName/fileName` 等任一键即整体拒绝；根键、绑定键、intentKey/账号/代次/重复行键均校验；无绑定只接受 `generation=0`。
- Worker 只发固定中性文案（`鲸言鲸语` / `新消息`），快照模型无文本字段；实际 post 成功才写 `displayed` 回执（含 camelCase+ISO 线形、无 accountId 泄漏到 fact）。
- 重复执行不重复发、不重复记回执（native revision 去重 + 行状态）；needsSync 由 pending 回执/hint/未决行驱动。
- 已读/撤回（行从新快照消失）取消原生行且不再发；过期行取消并剪除。
- 拒权不记 displayed、blocked 防重放（恢复权限不重放旧提醒）；`submitted`（无行存在证据）不记 displayed；渠道禁用终态；拒权前已 post 的行会被取消并遗忘。
- 旧账号/旧代次快照清理（取消行、丢 hint/回执）；只有匹配账号+代次的 hint/回执保留；无绑定仅 `generation=0` 可补偿；unregistered 绑定清空。
- `gateOutcome` 区分 invalid/denied/channel_disabled/duplicate/可发；`verifiedOutcome` 行存在才 `posted`。

### 回归
- N1 相关既有用例（`runtime_notification_intents_test.dart`、`runtime_message_notification_test.dart`、`notification_intents_test.dart`、`runtime_notification_tap_test.dart`、`notification_tap_test.dart`、`message_notification_policy_test.dart`、`shell_notification_open_test.dart`、`settings_agent_notifications_test.dart`、`runtime_revision_before_row_test.dart`）保持通过；旧 bool 桥 mock 返回 null 时自动回退，既有断言不受影响。
- `flutter analyze --no-pub` 全仓 0 issue。

复现命令见 §8。

## 6. 未验证项矩阵（待验）

| 项 | 状态 | 原因/需要什么 |
|---|---|---|
| 真实 FCM 通道（data-only）与真实投递 | **未验证** | 未引入 Firebase/ google-services，无 FCM 账号/证书；`jingyu/push` 已留接口，需真实 SDK + 账号 + 真机 |
| 国内厂商（华为/小米/OPPO/vivo/荣耀）SDK、签名、资质、隐私申报 | **未验证/待接入** | 依赖未引入；需各厂商资质与申报 |
| 真机 ARM64 行为（通知行、权限弹窗、点击定位） | **未验证** | 本机无真机；`showMessageNotificationVerified` 的 activeNotifications 取证仅在 Android API 实现中，未做设备/模拟器验证 |
| Doze/省电限制下的 Worker 时机与补偿 | **未验证** | 需真机 Doze 场景；Worker 不联网、只补中性行 |
| 强停重开 | **未验证（平台事实）** | 强停后 Android 不跑 Worker，直到用户重开；重开后差集 + 回执补送 |
| 系统重启后的 Worker 恢复与回执补送 | **未验证** | WorkManager 周期任务声明已注册，真机重启行为未跑 |
| 真实多设备跨端已读/撤回联动（宿主 ack 记 read、客户端行清除） | **部分自动验证** | N1/宿主已测的部分未回归；跨端 read 回执由宿主同事务登记，真机多端未跑 |
| 真实厂商 token 轮换/失效（invalid token → 宿主代次失效） | **未验证** | 客户端按新 token 重新登记并换代次；厂商侧失效由 PR1 网关处理，真机未跑 |
| 原生 SharedPreferences 持久化/WorkManager 调度（真机） | **未验证** | JVM 覆盖的是纯逻辑与接口；`PushRecoveryWorker` 本体无设备级测试 |

## 7. 与契约的对齐说明 / 风险
- `displayed` 只在 `posted`（核实行存在）或旧桥 `true` 时记；`submitted` 是保守的「已提交但查不到行」状态，不记 displayed，且在原生 revision 表登记同 revision 以避免重复提醒。这是有意的保守选择。
- `hint` 回执仅在 `getDelivery` 200 后记录；404/403 忽略（迟到旧账号推送）；401/5xx/网络错误保留 hint 等有网时再处理（有界缓存，重启后通过原生 pending hint 继续）。
- `received` 的 revision 取消息有效 revision；`displayed` 取 N1 intent revision（同一消息 revision）。`occurredAt` 为设备 UTC 时钟，宿主可再按自身时间与 skew 规则收敛。
- Worker 只补偿「Dart 已裁决」的行，不联网同步新消息；这是有意的能力边界（见 §4）。
- 离线登出无法通知宿主解绑：本地立即清理；同账号下次登录 PUT 换代次。宿主侧（PR1）按代次/失效规则停止旧绑定投递：**同一厂商 token 在另一账号或设备重新登记时，旧的活动绑定被标记 `invalidated(token_reassigned)` 并取消未投递行**；旧 token 失效回调与网关 `invalid_token` 也只作用于对应代次，不影响新绑定。
- `clear` 除清 push 状态外会取消本应用全部消息通知行（与既有 `cancelMessageNotifications`/`clearSession` 语义一致），并取消唯一周期 Worker；dispose 不清快照。

## 8. 复现命令

```powershell
cd repo-pr2/apps/client_flutter
flutter pub get --enforce-lockfile

# PR2 Dart 单测
flutter test --no-pub test/push_api_test.dart
flutter test --no-pub test/push_channel_test.dart
flutter test --no-pub test/delivery_timeline_test.dart

# PR2 运行时
flutter test --no-pub test/runtime_push_receipts_test.dart

# N1 回归
flutter test --no-pub test/runtime_notification_intents_test.dart test/runtime_message_notification_test.dart test/notification_intents_test.dart test/runtime_notification_tap_test.dart test/notification_tap_test.dart test/message_notification_policy_test.dart test/shell_notification_open_test.dart test/settings_agent_notifications_test.dart test/runtime_revision_before_row_test.dart

# 静态检查
flutter analyze --no-pub

# Android JVM（本机无 gradlew 启动脚本，使用已安装的 Gradle 发行版）
cd android
& "C:\Users\hu888\.gradle\wrapper\dists\gradle-9.5.0-all\1rsjz3joo2ioxecfvvnmxyd43\gradle-9.5.0\bin\gradle.bat" :app:testDebugUnitTest --no-daemon
# 仅本 PR 新增 JVM 用例
& "C:\Users\hu888\.gradle\wrapper\dists\gradle-9.5.0-all\1rsjz3joo2ioxecfvvnmxyd43\gradle-9.5.0\bin\gradle.bat" :app:testDebugUnitTest --no-daemon --tests "com.jingyu.client_flutter.push.*"
```

### 本次执行记录（2026-12-21，本机 Windows，真实运行结果）
| 命令 | 结果 |
|---|---|
| `flutter test --no-pub test/push_api_test.dart` | 8 passed / 0 failed |
| `flutter test --no-pub test/push_channel_test.dart` | 13 passed / 0 failed |
| `flutter test --no-pub test/delivery_timeline_test.dart` | 9 passed / 0 failed |
| `flutter test --no-pub test/runtime_push_receipts_test.dart` | 10 passed / 0 failed |
| 上述 4 个 PR2 文件 + 9 个 N1 回归文件一次性执行 | **116 passed / 0 failed**（PR2 40 + N1 76） |
| `flutter analyze --no-pub` | **No issues found!** |
| Gradle `:app:testDebugUnitTest --no-daemon`（全量 JVM） | **228 tests, 0 failures, 1 skipped**（16 个 suite；其中 `PushRecoveryTest` 16/16；1 个既有 skipped 非本 PR 新增） |

说明：JVM 首次构建约 4 分钟（含 Flutter/Android 依赖配置），之后 ~2 分钟；本机 `android/` 目录没有 `gradlew.bat`（wrapper 脚本未入库），使用已安装的 Gradle 9.5.0 发行版执行。真机/厂商/Doze/强停/重启项未执行，见 §6。

