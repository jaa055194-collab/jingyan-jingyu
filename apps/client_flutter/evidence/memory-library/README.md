# 只读「记忆库」Before/After 证据

## 修订与范围

- **Before**：`489478bf4512ba7f3a01dd9b6052aad3dd74b22b`（本 PR 当前 base，已含 #374/#375/#376：624、627、628、629 与 `owner_about_me_context`、`owner_history_backfill`、检索模块）。基线「记忆与陪伴」入口页没有记忆库入口，也没有记忆库页面。
- **After**：分支 `agent/p3/memory-fix-trige-51da69e961b1` rebase 到 `489478bf` 之后的头（含证据提交）。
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
| 数据 | 只读连接回答 context/health/memories/summaries GET；**任何写请求直接抛错** |

## 配对与补充图

| 场景 | Before | After | 说明 |
|---|---|---|---|
| 「记忆与陪伴」入口页 | `before/companion-home-baseline.png` | `after/companion-home-entry.png` | 同视口/主题/数据/滚动位置；After 多出「记忆库」入口卡 |
| 记忆库只读页 | **无基线对应物** | `after/memory-library.png` | After-only：字节口径用量、门槛聚合（含未接入）、长期记忆 preview、情景摘要「未接入」 |
| 未授权态 | **无基线对应物** | `after/memory-library-unauthorized.png` | After-only：403 时不显示任何条目或计数 |

## 文件与 SHA-256

| 文件 | 字节 | SHA-256 |
|---|---:|---|
| `before/companion-home-baseline.png` | 45867 | `2e875750d788df0977614e437ad3a4cd44d2d5bd4ae7d02d0460f911a4e5e750` |
| `after/companion-home-entry.png` | 44836 | `fa983d6ecc0a25e09a26a97158f746cf5566be2f9f0332900497040b13ff96b4` |
| `after/memory-library.png` | 45974 | `2159ee71f9d38c4c43f292131a3240dd7c31a136a65875abf4eb556841ac191a` |
| `after/memory-library-unauthorized.png` | 19353 | `24753e8867b490b539b7d5b0aa785999a6b3933e8969203ee0181dfe4db5013b` |

## 复现

从 `apps/client_flutter` 运行（`--update-goldens` 才会落盘）：

```powershell
flutter test --no-pub --update-goldens `
  --dart-define=MEMORY_LIBRARY_CAPTURE=true `
  test/memory_library_evidence_capture_test.dart
```

Before 图由同一视口/主题/数据在基线 `489478bf` 的临时工作树中渲染（基线只渲染入口页），产物复制到本目录 `before/`；基线工作树在取证后已删除。

## 已知限制

- 无物理设备/模拟器、无真实宿主与真实 provider；仅为 widget 渲染证据。
- 记忆库页与未授权态为 After-only，不与基线配对。
- 捕获测试默认 `skip`（需 `--dart-define=MEMORY_LIBRARY_CAPTURE=true`）。
- 上下文用量只按字节；token 计数显示未接入，页面无百分比进度条，也不暗示可达轮数。
