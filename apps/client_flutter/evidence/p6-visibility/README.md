# P6 可见性 / 健康 / Agent 定时任务 Before/After 证据（未回复计数接线）

## 修订与范围

- **Before**：`a4e1f0f112ad9b67e43e94114a77cd6b09125fcb`（本 PR rebase 后的 base，已含 #389 P6 召回层接线）。基线可见性页的「未回复计数」显示「未接入」。
- **After**：分支 `agent/noreply/memory-fix-trige-51da69e961b1`（未回复计数 + 按条暂停）之后的头。
- 真实 Flutter widget 渲染（`matchesGoldenFile` 落盘），不是 mockup；**不是 Android 模拟器/真机截图**，也不证明真实宿主端到端。

## 固定条件

| 条件 | 值 |
|---|---|
| 视口 | 390 × 844 逻辑像素 |
| 设备像素比 | 1.0 |
| 主题 | `buildAppTheme(Brightness.light)`（浅色） |
| 字体 | `msyh.ttc` 以 `Ahem`/`Roboto` 载入；捕获时把 textTheme 与 dialog 样式钉到 `Roboto` |
| 图标 | Flutter 缓存的 `MaterialIcons-Regular.otf` |
| 可见性页 | `VisibilityScreen(api: OwnerVisibilityApi(只读连接), aiAccountId: 'ai-1', aiDisplayName: '小鲸')` |
| 数据 | 只读连接回答 visibility / visibility/health / agent-schedules GET；**捕获时任何写请求直接抛错** |

## 配对与补充图

| 场景 | Before | After | 说明 |
|---|---|---|---|
| 可见性页「未回复计数」 | `before/visibility-unanswered-not-connected.png` | `after/visibility.png` | 同视口/主题/数据；Before 显示「未接入」，After 显示真实计数（待回应 N 条 · 已按条暂停 M 条，定时投递不计入） |
| 「记忆与陪伴」入口页 | — | `after/companion-home-entry.png` | 本片未改入口，保留 P6 既有图 |
| Agent 定时任务页 | — | `after/agent-schedules.png` | 本片未改，保留 P6 既有图 |

## 文件与 SHA-256

| 文件 | 字节 | SHA-256 |
|---|---:|---|
| `before/visibility-unanswered-not-connected.png` | 67474 | `c815d1f20fde7fd2798abeb8d6ae0ce039fc22666ea2d531e44fc70154a9fd23` |
| `after/visibility.png` | 68876 | `cca400daefc8383b1817b26d29f3d1375bf9d63a343a2cbd36df4ec20750f9ee` |
| `after/companion-home-entry.png` | 45631 | `e3c1fa76d91bf4d41ff88869acb0e127bdc37c7475adc0f4f6207b810780f1eb` |
| `after/agent-schedules.png` | 30917 | `9e9950c96adb3353d7e150694cc907916a356b4f27a618c131b5bf4fc5e5d6f7` |

## 复现

从 `apps/client_flutter` 运行（`--update-goldens` 才会落盘）：

```powershell
flutter test --no-pub --update-goldens `
  --dart-define=P6_CAPTURE=true `
  test/p6_evidence_capture_test.dart
```

Before 图由同一视口/主题/数据在基线 `a4e1f0f1` 的临时工作树中渲染（基线未回复计数为「未接入」），产物复制到本目录 `before/`；基线工作树在取证后已删除。

## 已知限制

- 无物理设备/模拟器、无真实宿主与真实 provider；仅为 widget 渲染证据。
- 捕获测试默认 `skip`（需 `--dart-define=P6_CAPTURE=true`）。
- 可见性页仍为只读：页面不产生写请求、不做本机缓存；计数与暂停由宿主显式记录/恢复入口驱动。
- 通知文案保持中性，未改动 P0-C 已定规则。

## R3/T3 修订（去「等回复」口径）

R3/T2 起未回复不再停发或降频，也不再自动暂停普通主动计划；因此 T3 把两处旧口径改为纯信息展示，并用同一驱动、同一视口、同一数据重新落盘：

- `visibility_screen.dart`：文案由「未回复计数：待回应 N 条 · 已按条暂停 M 条（定时投递不计入）。」改为「待回应计数：N 条（仅信息，不影响计划与停发）· 历史/手动暂停 M 条。」；`agent_schedules_screen.dart` 提示改为「定时投递按各自计划执行；跳过原因逐条列出。」
- `test/p6_evidence_capture_test.dart` 同步补了对应断言（`待回应计数：1 条（仅信息，不影响计划与停发）`、`历史/手动暂停 1 条`、不再出现「已按条暂停」/「未回复计数」）。
- 重新落盘后的文件与 SHA-256：

| 文件 | 字节 | SHA-256 |
|---|---:|---|
| `after/visibility.png` | 69221 | `c57365b3f4842a81f2c910754c229f1815609b0ef0f50db7da5bb0359e3825b7` |
| `after/agent-schedules.png` | 30909 | `90e6f43ec93f0689ec5ec7a3ff7435c51c7dd9156826378bc29e2f0acd413245` |

`after/companion-home-entry.png` 未改动（该页不在 T3 范围内）。T3 自身的 Before/After 证据见 `evidence/r3/batch1/T3/`。
