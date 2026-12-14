# 梗库（理解/接住/主动发起 + 频控）Before/After 证据

## 修订与范围

- **Before**：`a4e1f0f112ad9b67e43e94114a77cd6b09125fcb`（本 PR base）。基线「记忆与陪伴」入口页没有梗库入口，也没有梗库页。
- **After**：分支 `agent/meme/memory-fix-trige-51da69e961b1`（梗库首片）之后的头。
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
| 梗库页 | `OwnerMemeScreen(api: OwnerMemeApi(只读连接), aiAccountId: 'ai-1', aiDisplayName: '小鲸')` |
| 数据 | 只读连接回答 `GET .../meme`；**捕获时任何写请求直接抛错** |

## 配对与补充图

| 场景 | Before | After | 说明 |
|---|---|---|---|
| 「记忆与陪伴」入口页 | `before/companion-home-baseline.png` | `after/companion-home-entry.png` | 同视口/主题/数据/滚动位置；After 多出「梗库」入口卡 |
| 梗库页 | **无基线对应物** | `after/owner-meme.png` | After-only：触发词、回应模板、启用状态、下次可发起时间与原因；披露「仅本机处理，远程服务默认关闭」 |

## 文件与 SHA-256

| 文件 | 字节 | SHA-256 |
|---|---:|---|
| `before/companion-home-baseline.png` | 45631 | `e3c1fa76d91bf4d41ff88869acb0e127bdc37c7475adc0f4f6207b810780f1eb` |
| `after/companion-home-entry.png` | 47475 | `fa4527c50a2a1f5cf8eb28472e0022057b13b6677494867f0a97cff8e0bc23ec` |
| `after/owner-meme.png` | 26196 | `426421ce2e25c306c0ef5f98c5c6285b3323bdc8cf058a8b9fdaca4202d264be` |

## 复现

从 `apps/client_flutter` 运行（`--update-goldens` 才会落盘）：

```powershell
flutter test --no-pub --update-goldens `
  --dart-define=MEME_CAPTURE=true `
  test/meme_evidence_capture_test.dart
```

Before 图由同一视口/主题/数据在基线 `a4e1f0f1` 的临时工作树中渲染（基线只渲染入口页），产物复制到本目录 `before/`；基线工作树在取证后已删除。

## 已知限制

- 无物理设备/模拟器、无真实宿主与真实 provider；仅为 widget 渲染证据。
- 梗库页为 After-only，不与基线配对。
- 捕获测试默认 `skip`（需 `--dart-define=MEME_CAPTURE=true`）。
- **回复链注入未接入**：本片不做 S2 注入，梗只在显式候选端点与显式记录入口中可用。
- 页面不做本机缓存，切换 AI、账号或锁屏即清空；开启需二次确认。
