# 「把近期对话交给模型」开关证据（P1-1）

## 修订与范围

- **After**：分支 `agent/p1-1/memory-fix-trige-51da69e961b1`（P1-1 实现）。
- 这些是**真实 Flutter widget 渲染**（`matchesGoldenFile` 落盘），不是 mockup；**不是 Android 模拟器/真机截图**，也不证明真实宿主端到端。

## 固定条件

| 条件 | 值 |
|---|---|
| 视口 | 390 × 844 逻辑像素 |
| 设备像素比 | 1.0 |
| 主题 | `buildAppTheme(Brightness.light)`（浅色） |
| 字体 | `msyh.ttc` 以 `Ahem`/`Roboto` 载入；捕获时把 textTheme 与 dialog 标题/正文样式显式钉到 `Roboto` |
| 图标 | Flutter 缓存的 `MaterialIcons-Regular.otf` |
| 组件 | `OwnerHistoryContextSection(api: OwnerHistoryContextApi(只读连接), profile: 'profile-a', aiLabel: '小鲸')` |
| 数据 | 只读连接只回答 `GET …/owner-history-context`，**任何写请求直接抛错** |

## 配对与补充图

| 场景 | Before | After |
|---|---|---|
| 开关卡（默认开） | **无基线对应物**：基线 `835f7c7d` 没有该开关，AI 配置「高级配置」里不存在这一项 | `after/history-context-switch.png` |
| 披露弹窗 | 无基线对应物 | `after/history-context-disclosure.png` |

两张都是 **After-only 补充图**，不构成 Before/After 配对声明：基线没有可比 UI 表面。

## 文件与 SHA-256

| 文件 | 字节 | SHA-256 |
|---|---:|---|
| `after/history-context-switch.png` | 17435 | `3cba9256f1b88022d5132027f6a4fff93cb2b3882c8fe1b9a290dadc6fcc023a` |
| `after/history-context-disclosure.png` | 34012 | `e2f44c6deb05c95df6ba7edab5a7dff468387d9a87d6de3a2e9e0b6d7d8c26a2` |

## 复现

从 `apps/client_flutter` 运行（`--update-goldens` 才会落盘）：

```powershell
flutter test --no-pub --update-goldens `
  --dart-define=HISTORY_CONTEXT_CAPTURE=true `
  test/history_context_evidence_capture_test.dart
```

## 已知限制

- 无物理设备/模拟器、无真实宿主与真实 provider；仅为 widget 渲染证据。
- 捕获的是独立开关卡，不是整页 AI 配置页（该页需要完整会话与模型装配）。
- 两张图均无基线对应物，不构成配对。
- 捕获测试默认 `skip`（需 `--dart-define=HISTORY_CONTEXT_CAPTURE=true`），不影响常规测试运行。
