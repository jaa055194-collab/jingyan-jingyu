# v3 插件与动效收尾：Before / After

Before = `174c92f31ac02a492903629a96ed72963235aeb4`（PR #237 合并后的 main）。
After = 本收尾分支头提交。两侧使用同一个 `capture_test.dart`、同一真实生产 widget、
同一 390×844 视口、device pixel ratio 1、浅/深色主题与同一状态驱动方式。
图片为 Flutter test harness 渲染，不是真机截图；插件状态来自真实内存
PluginManager / PluginController，不包含真实账号、宿主或私有数据。

## 场景

| 场景 | 状态 | Before | After |
|---|---|---|---|
| `config-saving-reduced` | 配置保存被真实存储边界挂起，且系统减少动效开启 | 按钮内原始转圈仍在运动 | 按钮内 `JyBusyIndicator` 静态沙漏，保留「正在保存」文字 |
| `remote-expanding` | 点击「展开远程索引」后 120ms | 内容瞬间完整出现 | `JyExpand` 正在展开，内容按统一时长/曲线过渡 |

每个场景各含 light / dark，共 4 张 Before、4 张 After。

## 复现

在 `apps/client_flutter` 下：

```powershell
$env:CAPTURE_OUT='<absolute output dir>'
flutter test --no-pub evidence/ui-v3-motion-finish/capture_test.dart
```

Before 侧在 `174c92f` 的独立 worktree 中运行同一 capture 文件；After 侧在本分支运行。
字体使用 Windows 微软雅黑替换测试默认字体，Material Icons 使用 Flutter 自带图标字体。

## 限制

- harness 渲染，不是真机截图；真机触控、滚动、输入法、TalkBack 与性能按用户要求留到次日统一验收。
- 截图只证明对应状态与帧的视觉结果；进行中的按压/入场/切换是否即时停止由 `jy_interaction_test.dart` 与 `chat_v3_visual_test.dart` 的回归断言证明。
