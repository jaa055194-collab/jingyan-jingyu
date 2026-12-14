# P6 可见性 / 健康 / Agent 定时任务 Before/After 证据

## 修订与范围

- **Before**：`1f83caeb4c9ec9378af24fe60f84b702db0ce742`（本 PR base）。基线「记忆与陪伴」入口页没有「可见性与健康」与「Agent 定时任务」入口，也没有这两个页面。
- **After**：分支 `agent/p6/memory-fix-trige-51da69e961b1`（P6 首片）之后的头。
- 真实 Flutter widget 渲染（`matchesGoldenFile` 落盘），不是 mockup；**不是 Android 模拟器/真机截图**，也不证明真实宿主端到端。

## 固定条件

| 条件 | 值 |
|---|---|
| 视口 | 390 × 844 逻辑像素 |
| 设备像素比 | 1.0 |
| 主题 | `buildAppTheme(Brightness.light)`（浅色） |
| 字体 | `msyh.ttc` 以 `Ahem`/`Roboto` 载入；捕获时把 textTheme 与 dialog 样式钉到 `Roboto` |
| 图标 | Flutter 缓存的 `MaterialIcons-Regular.otf` |
| 入口页 | `CompanionHomeScreen(api: CompanionApi(只读连接), loadOwnedAi: 小鲸)`，滚动顶部 |
| 可见性页 | `VisibilityScreen(api: OwnerVisibilityApi(只读连接), aiAccountId: 'ai-1', aiDisplayName: '小鲸')` |
| 定时任务页 | `AgentSchedulesScreen(api: AgentSchedulesApi(只读连接), aiAccountId: 'ai-1', aiDisplayName: '小鲸')` |
| 数据 | 只读连接回答 visibility / visibility/health / agent-schedules GET；**捕获时任何写请求直接抛错** |

## 配对与补充图

| 场景 | Before | After | 说明 |
|---|---|---|---|
| 「记忆与陪伴」入口页 | `before/companion-home-baseline.png` | `after/companion-home-entry.png` | 同视口/主题/数据/滚动位置；After 多出「可见性与健康」「Agent 定时任务」两张入口卡 |
| 可见性与健康页 | **无基线对应物** | `after/visibility.png` | After-only：生效授权与开关（含关闭位置）、门槛与机器可读原因、字节口径用量、token 计数未接入、未回复计数未接入 |
| Agent 定时任务页 | **无基线对应物** | `after/agent-schedules.png` | After-only：计划/下次执行/启停/最近结果，暂停与恢复按钮，定时投递不计入未回复的说明 |

## 文件与 SHA-256

| 文件 | 字节 | SHA-256 |
|---|---:|---|
| `before/companion-home-baseline.png` | 44836 | `fa983d6ecc0a25e09a26a97158f746cf5566be2f9f0332900497040b13ff96b4` |
| `after/companion-home-entry.png` | 45631 | `e3c1fa76d91bf4d41ff88869acb0e127bdc37c7475adc0f4f6207b810780f1eb` |
| `after/visibility.png` | 68302 | `3b54853465388ad861bbe8169efd156375fc19d1c021f8afbbec4c2e21dd4db2` |
| `after/agent-schedules.png` | 30917 | `9e9950c96adb3353d7e150694cc907916a356b4f27a618c131b5bf4fc5e5d6f7` |

## 复现

从 `apps/client_flutter` 运行（`--update-goldens` 才会落盘）：

```powershell
flutter test --no-pub --update-goldens `
  --dart-define=P6_CAPTURE=true `
  test/p6_evidence_capture_test.dart
```

Before 图由同一视口/主题/数据在基线 `1f83caeb` 的临时工作树中渲染（基线只渲染入口页），产物复制到本目录 `before/`；基线工作树在取证后已删除。

## 已知限制

- 无物理设备/模拟器、无真实宿主与真实 provider；仅为 widget 渲染证据。
- 可见性页与定时任务页为 After-only，不与基线配对。
- 捕获测试默认 `skip`（需 `--dart-define=P6_CAPTURE=true`）。
- 可见性页只读：页面不产生写请求、不做本机缓存；关闭开关仍走各自既有设置页。
- 定时任务页的暂停/恢复复用宿主既有 `enabled` 写接口；宿主不可用时页面保持只读并写明「暂停/恢复未接入」。
