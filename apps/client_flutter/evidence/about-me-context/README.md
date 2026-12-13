# 「在对话中使用关于我」开关 Before/After 证据

## 修订与范围

- **Before**：`835f7c7deb21f881ad7ddde787af391e51f1c2df`（P0-A 分支的 base，2026-12-13 23:35 +08）。基线页面没有该开关卡。
- **After**：分支 `agent/p0-a/memory-fix-trige-51da69e961b1`（P0-A 实现）。
- 这些是**真实 Flutter widget 渲染**（`matchesGoldenFile` 落盘），不是 mockup；**不是 Android 模拟器/真机截图**，也不证明真实宿主端到端。

## 固定条件

| 条件 | 值 |
|---|---|
| 视口 | 390 × 844 逻辑像素 |
| 设备像素比 | 1.0 |
| 主题 | `buildAppTheme(Brightness.light)`（浅色） |
| 字体 | `msyh.ttc` 以 `Ahem`/`Roboto` 载入；捕获时把 textTheme 与 dialog 标题/正文样式显式钉到 `Roboto`，保证无头渲染下弹窗文字与页面一致 |
| 图标 | Flutter 缓存的 `MaterialIcons-Regular.otf` |
| 页面 | `AboutMeScreen(api: CompanionApi(只读连接), aiAccountId: 'ai-1', aiDisplayName: '小鲸')` |
| 数据 | 同一份档案 fixture（修订 1、称呼/生日/喜好/禁忌/作息）；连接只回答 GET，**任何写请求直接抛错** |
| 滚动 | 两张页面图都在滚动顶部（未滚动），同一场景 |

## 配对与补充图

| 场景 | Before | After | 说明 |
|---|---|---|---|
| 「关于我」页顶部 | `before/about-me-baseline.png` | `after/about-me-switch-card.png` | 同视口/主题/数据/滚动位置；After 多出「在对话中使用关于我」开关卡与默认开启披露说明，其余卡片与文案不变 |
| 披露弹窗 | **无基线对应物**（基线没有该开关，不存在该弹窗） | `after/about-me-disclosure.png` | **After-only 补充图**，不构成配对声明 |

## 文件与 SHA-256

| 文件 | 字节 | SHA-256 |
|---|---:|---|
| `before/about-me-baseline.png` | 41585 | `838a3500c7d70ef4994248084d2d0ec021d116d658aeb235157a6e3ed5d3e59e` |
| `after/about-me-switch-card.png` | 46319 | `0ef8ce026f2b8cbb76a4b450c9081b9a508aab5897e06ab55ef49b3560ece0a4` |
| `after/about-me-disclosure.png` | 51547 | `99304734f3495c7518bf1f300230a981ad4e9d14acc3a4845ab9b33bf2376480` |

## 复现

从 `apps/client_flutter` 运行（`--update-goldens` 才会落盘）：

```powershell
flutter test --no-pub --update-goldens `
  --dart-define=ABOUT_ME_CAPTURE=true `
  test/about_me_context_evidence_capture_test.dart
```

Before 图由同一份捕获测试在**基线 `835f7c7d` 的临时工作树**中渲染（基线版本只渲染页面、不含开关卡与弹窗用例），产物复制到本目录 `before/`。基线工作树在取证后已移除，未改动 `review-main`。

## 已知限制

- 无物理设备/模拟器、无真实宿主与真实 provider；仅为 widget 渲染证据。
- 披露弹窗为 After-only，不与基线配对。
- 捕获测试默认 `skip`（需 `--dart-define=ABOUT_ME_CAPTURE=true`），不影响常规测试运行。
