# R3/T3 · 时区迁移与 DST / 计划设置（客户端 PR2）— Before/After 证据

- 工单：R3 排单 T3「时区迁移与 DST / 计划设置」PR2（客户端设置 UI）；PR1（宿主 IANA/DST、计划语义与读投影）先行合并。
- **Before**：`main@1bb7b3fa1192aeebb8780f547fe01eb6640649c3`（纯基线：把本分支改动整体移开后在基线文件上渲染）。
- **After**：本分支（stacked on PR1）。
- 真实 Flutter widget 渲染 + `matchesGoldenFile` 落盘；**不是 Android 模拟器/真机截图**，也不证明真实宿主端到端。

## 固定条件（两个阶段完全一致）

| 条件 | 值 |
|---|---|
| 视口 | 390 × 844 逻辑像素 |
| 设备像素比 | 1.0 |
| 文本缩放 | 1.0 |
| 主题 | `buildAppTheme(Brightness.light)`（浅色），正文与 Chip 标签字体钉到 `Roboto` |
| 字体 | `C:\Windows\Fonts\simhei.ttf` 以 `Roboto`/`Ahem`/`FlutterTest` 载入；图标用 Flutter 缓存的 `MaterialIcons-Regular.otf` |
| 驱动 | `evidence/r3/batch1/T3/t3_settings_capture_test.dart`（`CAPTURE_STAGE=before|after`） |
| 数据 | 同一份固定夹具：已授权 AI（预算可用、L3）、每日 07:30、Asia/Shanghai、显式偏移 +08:00、静默 23:00–08:00、间隔 1440；Agent 定时任务两条（s-1 已启用 / s-2 已停用） |

## 同数据说明（重要）

- 设置读写路由的**旧字段在两个阶段逐字节一致**；T3 计划投影字段（`timeZoneId`/`next*`/`pendingState`/`lastSkip*`/`asOf` …）**只在 AFTER 阶段**由假宿主返回——基线客户端的 `StrictJsonObject` 会把未声明键判为 malformed，基线上无法渲染带投影的响应。
- 其余夹具（可见性健康、Agent 定时任务行、时区、静默窗、时刻）在两个阶段完全一致；基线客户端只是不读它不认识的定时任务可选字段。

## 场景与对照

| 场景 | Before | After | 说明 |
|---|---|---|---|
| 模型主动设置（读取后卡顶） | `before/model-settings.png` | `after/model-settings.png` | Before 只有「UTC 偏移/计划」「静默窗」「错过不补发」；After 显示当前生效时区（IANA + tzdb + 当前偏移）、本地名义时刻 + 对应 UTC、静默顺延到 08:00、15 分钟补发截止、待处理状态、上次尝试、上次跳过（原因 + 宿主明细）、判定时刻 |
| 模型主动 · 时区编辑 | `before/model-timezone.png` | `after/model-timezone.png` | Before 是「固定 UTC 偏移（必填）」；After 是 IANA 选择器（常用时区一键选择 + 手动输入 + 宿主列表入口），显式偏移保留为回退并说明二者至少填一项 |
| 跨夏令时冷却 | `before/model-cooldown.png` | `after/model-cooldown.png` | 纽约相邻两日 08:00 只隔 23 小时：After 显示 `quota_ai_cooldown` 的中文解释（含「这是预期行为」）与 `lastSkipDetail` |
| 规则问候设置 | `before/rule-settings.png` | `after/rule-settings.png` | 同模型主动：时区 + 下次计划 + 静默顺延 + 补发截止 + 待处理状态 |
| 规则问候 · 时区编辑 | `before/rule-timezone.png` | `after/rule-timezone.png` | 同上 |
| 可见性与健康 | `before/visibility.png` | `after/visibility.png` | 「未回复计数：待回应 1 条 · 已按条暂停 1 条（定时投递不计入）」→「待回应计数：1 条（仅信息，不影响计划与停发）· 历史/手动暂停 1 条。」 |
| Agent 定时任务 | `before/agent-schedules.png` | `after/agent-schedules.png` | 逐 scheduleId 展示各自的下次计划（本地 + UTC）、待处理状态与跳过原因；宿主没给的不显示推断值 |

## 运行

从 `apps/client_flutter` 运行（`--update-goldens` 才会落盘）：

```powershell
flutter test --no-pub --update-goldens `
  evidence/r3/batch1/T3/t3_settings_capture_test.dart `
  --dart-define=CAPTURE_STAGE=after `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=<Flutter SDK>\bin\cache\artifacts\material_fonts\materialicons-regular.otf
```

Before 用同一命令把 `CAPTURE_STAGE` 换成 `before`，并在基线文件上渲染（本分支改动整体 stash + 相关文件 `git checkout 1bb7b3fa -- …`）。

## 文件与 SHA-256

| 文件 | 字节 | SHA-256 |
|---|---:|---|
| `before/model-settings.png` | 56899 | `189ac9da1e24ecd4acf752327a105fc0ffca476c83b1cd3bcca1ccc8a3fd692b` |
| `after/model-settings.png` | 61182 | `0ef7bf1a466a7b0bbaedf9f4e8b9a198ea1155ce4a3b278cb8c8f62c19516bbc` |
| `before/model-timezone.png` | 60895 | `743a59254a5e652be6d4ce36a00d8dd82f9742176700d6759f46bfcbdbdbd81b` |
| `after/model-timezone.png` | 63596 | `45969e87a6e2259d032f8e05c4a5dbafc79496ec1f51c4c0ce97492e3e960433` |
| `before/model-cooldown.png` | 56864 | `ba8c01302a85d4f481ffb8b8d529a022cc35979bb33d08ab8a0918f39ca4419e` |
| `after/model-cooldown.png` | 67964 | `1ef79455b96f1fc96ba4809e31f0a9599d3a5b028025a7e338c73de99d48a826` |
| `before/rule-settings.png` | 41545 | `52e2917c6b4f0408a86f6dbbda7e097e0ea20c653855018275bb44432cb168fb` |
| `after/rule-settings.png` | 63569 | `1a4744ba25428ddb2154b960f89ca8fcde8867d4ac9555f15da9dc5c79a1bddc` |
| `before/rule-timezone.png` | 41545 | `52e2917c6b4f0408a86f6dbbda7e097e0ea20c653855018275bb44432cb168fb` |
| `after/rule-timezone.png` | 63596 | `45969e87a6e2259d032f8e05c4a5dbafc79496ec1f51c4c0ce97492e3e960433` |
| `before/visibility.png` | 39559 | `5a158b664c162551da43fcf88f6314313fcebdb734dcd0cd45a71899d92505c2` |
| `after/visibility.png` | 39908 | `f9924dff059a6e398a3643964c0d3f1130418bf0d2a7203d683da248c00a2983` |
| `before/agent-schedules.png` | 30075 | `df5ac164b2dabf7ab2297e689c8c9683cf6fb01751c124f843d7bd94275c9d88` |
| `after/agent-schedules.png` | 37770 | `de0dcf1dbd5ffb9a96262a1de6cf88f7c47622b0e3425b20d5f77cc6ee699d59` |

说明：`before/rule-settings.png` 与 `before/rule-timezone.png` 相同，是因为基线规则问候卡在 844 高度内整体可见，滚动到偏移字段不产生位移；`after/rule-timezone.png` 与 `after/model-timezone.png` 相同，是因为两张卡的时区编辑区组件与顺序一致。

## 已知限制

- 无物理设备/模拟器、无真实宿主与真实模型提供方；宿主为合成夹具，不产生真实发送。
- AFTER 的宿主投影字段只在 after 阶段提供（见「同数据说明」）；旧宿主整体缺失时客户端显示显式降级文案，不伪造下次计划。
- 群聊定时消息页（个人定时逐 ID）的逐条展示由 `test/scheduled_messages_t3_ui_test.dart` 用真实运行时 + 回环宿主验证（未单独出图）；Agent 定时任务页的逐 ID 展示见上表。
- 客户端不解析 tzdb、不自行换算 DST：本地名义时刻、UTC 与偏移全部来自宿主；设备时区只作建议值。
