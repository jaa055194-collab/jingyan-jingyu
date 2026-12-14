# 只读「记忆库」Before/After 证据（P3 摘要层接线）

## 修订与范围

- **Before**：`428e5db8dadfb452fb549cb38d43eaa442d286be`（本 PR base，含 #377 P3 与 #380 P4）。基线记忆库页的摘要层显示「未接入」。
- **After**：分支 `agent/p3-summary/memory-fix-trige-51da69e961b1`（摘要层接线）之后的头。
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
| 记忆库页 | `MemoryLibraryScreen(api: OwnerMemoryLibraryApi(只读连接), aiAccountId: 'ai-1', aiDisplayName: '小鲸')` |
| 摘要详情页 | `MemoryLibrarySummaryDetailScreen(api: OwnerMemoryLibraryApi(只读连接), aiAccountId: 'ai-1', summaryId: 's-1')` |
| 数据 | 只读连接回答 context/health/memories/summaries/summaries/{id} GET；**任何写请求直接抛错** |

## 配对与补充图

| 场景 | Before | After | 说明 |
|---|---|---|---|
| 记忆库页摘要层 | `before/memory-library-summaries-not-connected.png` | `after/memory-library.png` | 同视口/主题/数据；Before 摘要层「未接入」，After 为真实摘要列表（preview + 状态/来源条数/时间） |
| 摘要详情 | **无基线对应物** | `after/memory-library-summary-detail.png` | After-only：重鉴权后显示正文、状态与来源句柄（不含原文） |
| 「记忆与陪伴」入口页 | `before/companion-home-baseline.png` | `after/companion-home-entry.png` | 本片未改入口；保留 P3 既有配对 |
| 未授权态 | **无基线对应物** | `after/memory-library-unauthorized.png` | 保留 P3 既有 After-only 图 |

## 文件与 SHA-256

| 文件 | 字节 | SHA-256 |
|---|---:|---|
| `before/memory-library-summaries-not-connected.png` | 45974 | `2159ee71f9d38c4c43f292131a3240dd7c31a136a65875abf4eb556841ac191a` |
| `after/memory-library.png` | 49619 | `20b142f011d3bf3dbea1a7547df96ee37a33314fad110b24a22f8dd87c6d480d` |
| `after/memory-library-summary-detail.png` | 20786 | `4bbd15d2c400393ace5bf818d04b1a120f3c7ba32cc9fe51583811c565f222ec` |
| `before/companion-home-baseline.png` | 45867 | `2e875750d788df0977614e437ad3a4cd44d2d5bd4ae7d02d0460f911a4e5e750` |
| `after/companion-home-entry.png` | 44836 | `fa983d6ecc0a25e09a26a97158f746cf5566be2f9f0332900497040b13ff96b4` |
| `after/memory-library-unauthorized.png` | 19353 | `24753e8867b490b539b7d5b0aa785999a6b3933e8969203ee0181dfe4db5013b` |

## 复现

从 `apps/client_flutter` 运行（`--update-goldens` 才会落盘）：

```powershell
flutter test --no-pub --update-goldens `
  --dart-define=MEMORY_LIBRARY_CAPTURE=true `
  test/memory_library_evidence_capture_test.dart
```

Before 图由同一视口/主题/数据在基线 `428e5db8` 的临时工作树中渲染（基线的摘要层为「未接入」），产物复制到本目录 `before/`；基线工作树在取证后已删除。

## 已知限制

- 无物理设备/模拟器、无真实宿主与真实 provider；仅为 widget 渲染证据。
- 摘要详情与未授权态为 After-only，不与基线配对。
- 捕获测试默认 `skip`（需 `--dart-define=MEMORY_LIBRARY_CAPTURE=true`）。
- 摘要层只读：页面不产生写请求、不做本机缓存；摘要生成仍由 P4 的显式开关与显式生成路由负责，本片不新增任何写路径。
