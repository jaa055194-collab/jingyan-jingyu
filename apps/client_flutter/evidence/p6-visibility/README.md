# P6 可见性 / 健康 / Agent 定时任务 Before/After 证据（召回层接线）

## 修订与范围

- **Before**：`f5f3d076557bd327bd87b9b5162d62c07be4218f`（本 PR base，已含 #388 召回授权与 #385 P6）。基线可见性页的召回层显示「未接入」。
- **After**：分支 `agent/p6-recall/memory-fix-trige-51da69e961b1`（召回层接线）之后的头；召回层读取 `owner_recall_authorization` 的真实状态。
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
| 可见性页召回层 | `before/visibility-recall-not-connected.png` | `after/visibility.png` | 同视口/主题/数据；Before 召回层「未接入」，After 读取真实授权状态（已生效 + 关闭位置「AI 设置 → 召回授权」） |
| 「记忆与陪伴」入口页 | — | `after/companion-home-entry.png` | 本片未改入口，保留 P6 既有图 |
| Agent 定时任务页 | — | `after/agent-schedules.png` | 本片未改，保留 P6 既有图 |

## 文件与 SHA-256

| 文件 | 字节 | SHA-256 |
|---|---:|---|
| `before/visibility-recall-not-connected.png` | 68302 | `3b54853465388ad861bbe8169efd156375fc19d1c021f8afbbec4c2e21dd4db2` |
| `after/visibility.png` | 67474 | `c815d1f20fde7fd2798abeb8d6ae0ce039fc22666ea2d531e44fc70154a9fd23` |
| `after/companion-home-entry.png` | 45631 | `e3c1fa76d91bf4d41ff88869acb0e127bdc37c7475adc0f4f6207b810780f1eb` |
| `after/agent-schedules.png` | 30917 | `9e9950c96adb3353d7e150694cc907916a356b4f27a618c131b5bf4fc5e5d6f7` |

## 复现

从 `apps/client_flutter` 运行（`--update-goldens` 才会落盘）：

```powershell
flutter test --no-pub --update-goldens `
  --dart-define=P6_CAPTURE=true `
  test/p6_evidence_capture_test.dart
```

Before 图由同一视口/主题/数据在基线 `f5f3d076` 的临时工作树中渲染（基线召回层为「未接入」），产物复制到本目录 `before/`；基线工作树在取证后已删除。

## 已知限制

- 无物理设备/模拟器、无真实宿主与真实 provider；仅为 widget 渲染证据。
- 捕获测试默认 `skip`（需 `--dart-define=P6_CAPTURE=true`）。
- 可见性页只读：页面不产生写请求、不做本机缓存；关闭开关仍走 AI 设置页的召回开关。
- 语义通道仍关闭、远程 embedding 仍受 P0-C 闸门约束；本片未改变这两点。
