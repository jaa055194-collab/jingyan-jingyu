# 「一次性历史回填授权」Before/After 证据

## 修订与范围

- **Before**：`835f7c7deb21f881ad7ddde787af391e51f1c2df`（P1-2 分支的 base，2026-12-13 23:35 +08）。基线「记忆与陪伴」入口页没有历史回填入口。
- **After**：分支 `agent/p1-2/memory-fix-trige-51da69e961b1`（P1-2 实现）。
- 这些是**真实 Flutter widget 渲染**（`matchesGoldenFile` 落盘），不是 mockup；**不是 Android 模拟器/真机截图**，也不证明真实宿主端到端。

## 固定条件

| 条件 | 值 |
|---|---|
| 视口 | 390 × 844 逻辑像素 |
| 设备像素比 | 1.0 |
| 主题 | `buildAppTheme(Brightness.light)`（浅色） |
| 字体 | `msyh.ttc` 以 `Ahem`/`Roboto` 载入；捕获时把 textTheme 与 dialog 标题/正文样式显式钉到 `Roboto` |
| 图标 | Flutter 缓存的 `MaterialIcons-Regular.otf` |
| 入口页 | `CompanionHomeScreen(api: CompanionApi(只读连接), loadOwnedAi: 小鲸)`，滚动顶部 |
| 授权页 | `HistoryBackfillScreen(api: OwnerHistoryBackfillApi(只读连接), aiAccountId: 'ai-1', aiDisplayName: '小鲸')` |
| 数据 | 未授权回执 + 固定估算（12 条 / 3072 字节 / small）；连接只回答 GET 与 estimate，**任何写请求直接抛错** |

## 配对与补充图

| 场景 | Before | After | 说明 |
|---|---|---|---|
| 「记忆与陪伴」入口页 | `before/companion-home-baseline.png` | `after/companion-home-entry.png` | 同视口/主题/数据/滚动位置；After 多出「历史回填」入口卡 |
| 授权表单（未授权） | **无基线对应物**（基线没有该页面） | `after/backfill-form.png` | **After-only 补充图**，不构成配对声明 |
| 全部历史二次确认 | **无基线对应物** | `after/backfill-all-confirm.png` | **After-only 补充图** |
| 已用（一次性）状态 | **无基线对应物** | `after/backfill-consumed.png` | **After-only 补充图** |

## 文件与 SHA-256

| 文件 | 字节 | SHA-256 |
|---|---:|---|
| `before/companion-home-baseline.png` | 51676 | `1f4e870e7c49162b7c5e20a2e8e929178e5234c1ceaf2777c6a30b61a3fcafb6` |
| `after/companion-home-entry.png` | 45867 | `2e875750d788df0977614e437ad3a4cd44d2d5bd4ae7d02d0460f911a4e5e750` |
| `after/backfill-form.png` | 29212 | `e6db000b707e32fabdbdbaacfa2b63ea23c250535ead8f739e972f0b6bb16f1e` |
| `after/backfill-all-confirm.png` | 40878 | `33e26bfacafe9dd4249d6f7d0100028f2f1803cfe91423ff3397ac0e1aba5a12` |
| `after/backfill-consumed.png` | 22175 | `db28b724450d8eaf846f5f081c6459475970a3edc8b4c50687b1793e11b926ee` |

## 复现

从 `apps/client_flutter` 运行（`--update-goldens` 才会落盘）：

```powershell
flutter test --no-pub --update-goldens `
  --dart-define=HISTORY_BACKFILL_CAPTURE=true `
  test/history_backfill_evidence_capture_test.dart
```

Before 图由同一视口/主题/数据在**基线 `835f7c7d` 的临时工作树**中渲染（基线只渲染入口页、不含历史回填入口与授权页用例），产物复制到本目录 `before/`。基线工作树在取证后已移除，未改动主工作树。

## 已知限制

- 无物理设备/模拟器、无真实宿主与真实 provider；仅为 widget 渲染证据。
- 授权页与其状态图均为 After-only，不与基线配对。
- 捕获测试默认 `skip`（需 `--dart-define=HISTORY_BACKFILL_CAPTURE=true`），不影响常规测试运行。
- 本片只登记授权与披露；**历史加载尚未接线**，页面「执行」只消费一次性授权，不加载任何历史。
