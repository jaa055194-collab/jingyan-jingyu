# 「把近期对话交给模型」开关证据（P1-1）

## 修订与范围

- **Before**：基线 `835f7c7deb21f881ad7ddde787af391e51f1c2df`（无该开关）。
- **After**：分支 `agent/p1-1/memory-fix-trige-51da69e961b1`（P1-1 实现）。
- 这些是**真实 Flutter widget 渲染**（`matchesGoldenFile` 落盘），不是 mockup；**不是 Android 模拟器/真机截图**，也不证明真实宿主端到端。

## 固定条件

| 条件 | 值 |
|---|---|
| 视口 | 390 × 844 逻辑像素 |
| 设备像素比 | 1.0 |
| 主题 | `buildAppTheme(Brightness.light)`（浅色） |
| 字体 | `msyh.ttc` 以 `Ahem`/`Roboto` 载入；捕获时把 textTheme 显式钉到 `Roboto` |
| 图标 | Flutter 缓存的 `MaterialIcons-Regular.otf` |
| 表面 | AI 配置「高级配置」组容器（`ExpansionTile('高级配置', subtitle: 'Provider、聊天绑定、预算与记忆')`，`initiallyExpanded: true`） |
| 数据 | 只读连接只回答 `GET …/owner-history-context`；**任何写请求直接抛错** |

## 配对与补充图

| 场景 | Before | After |
|---|---|---|
| 「高级配置」组容器（同一表面/视口/主题/fixture） | `before/advanced-config-group.png`（组内无该卡片） | `after/advanced-config-group.png`（组内含开关卡） |
| 独立开关卡 | 无基线对应物 | `after/history-context-switch.png`（After-only） |
| 披露弹窗 | 无基线对应物（基线无该开关，不存在该弹窗） | `after/history-context-disclosure.png`（After-only） |

Before 由同一份捕获测试在基线 `835f7c7d` 的临时工作树渲染（取证后已移除），产物复制到本目录 `before/`。

## 文件与 SHA-256

| 文件 | 字节 | SHA-256 |
|---|---:|---|
| `before/advanced-config-group.png` | 6707 | `e254004097603bc71a1f6accf62baabcd11e37f2ee672969abd6319c06e5b9e` |
| `after/advanced-config-group.png` | 19818 | `dedab298c33b0f47c1b9ea8ceb4870250f708b4596b410e2ddbe0cbae1d28bc9` |
| `after/history-context-switch.png` | 17435 | `3cba9256f1b88022d5132027f6a4fff93cb2b3882c8fe1b9a290dadc6fcc023a` |
| `after/history-context-disclosure.png` | 34012 | `e2f44c6deb05c95df6ba7edab5a7dff468387d9a87d6de3a2e9e0b6d7d8c26a2` |

## 复现

从 `apps/client_flutter` 运行（`--update-goldens` 才会落盘）：

```powershell
flutter test --no-pub --update-goldens `
  --dart-define=HISTORY_CONTEXT_CAPTURE=true `
  test/history_context_group_evidence_capture_test.dart `
  test/history_context_evidence_capture_test.dart
```

## 已知限制

- **组件级渲染**：截的是「高级配置」组容器本身，不是整页 AI 配置页（整页需要完整会话与模型装配）；也不是模拟器/真机。
- 组内只渲染本 PR 新增的开关卡，基线版本对应位置为空，因此 Before 图中该组展开后无卡片。
- 独立开关卡与披露弹窗为 After-only，基线无对应物。
- 无真实宿主与真实 provider；仅为 widget 渲染证据。
- 捕获测试默认 `skip`（需 `--dart-define=HISTORY_CONTEXT_CAPTURE=true`），不影响常规测试运行。
