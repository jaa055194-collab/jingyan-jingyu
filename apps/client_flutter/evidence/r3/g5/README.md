# R3/G5 续办确认 UI 证据（真实 Flutter 渲染）

场景：**关闭/中断后重新开启本机 Agent**。同一 fixture、同一运行时状态（`interrupted`，账号 `owner-1`，generation 7，有可续办的原始 session/slot）、同一 390×844 视口、浅色主题、同一 `buildAppTheme(Brightness.light)`、同一设置页位置。

| 文件 | 说明 |
|---|---|
| `before/official-agent-resume-before-390x844-light.png` | 基线（G5 前）设置页「本机 Agent」：状态「Agent 已中断」+ 错误条「上次运行已停止；重新开启会使用新的运行代次」+「重试」。点开关/重试会直接 `setEnabled(true)`，没有续办提示。 |
| `after/official-agent-resume-after-390x844-light.png` | 本 PR 同一状态：点开关后先弹出「续办上次 Agent 任务？」提示（取消 / 开始新任务 / 续办上次任务），提示打开期间 `setEnabledCalls` 为空；只有点「续办上次任务」（第二次显式确认）或「开始新任务」后才发送开启请求。 |

- 截图方式：真实 Flutter widget 渲染 + golden 截图（`test/official_agent_resume_evidence_test.dart`，`--update-goldens --dart-define=G5_CAPTURE=true`），非设计稿/合成图。
- 校验：`after` 用例在截图前断言提示存在、三个动作齐全、`setEnabledCalls` 为空、无未捕获异常。`test/official_resume_enable_test.dart` 进一步覆盖取消不开启、「续办」后才开启、「开始新任务」放弃并开启、不可续办只给新任务、确认被拒不发开启、错误行重试也先询问。
- 说明：Before 是基线代码在同一状态下的设置页（基线没有提示可弹）；After 是新增提示后的同一状态页 + 提示。两者同 viewport / 主题 / 状态 / 页位置。
- SHA-256：
  - before：`86b3595374386792180a0ab62f11e2cd86a3acf103ed8f410e24ef9accd8a149`
  - after：`fcf05e3d667f20ad8aee0a644cf554f87529f104680187f5ba59a9291f4a4eee`

复现：

```powershell
cd client/apps/client_flutter
flutter test test/official_agent_resume_evidence_test.dart --update-goldens --dart-define=G5_CAPTURE=true
flutter test test/official_agent_resume_evidence_test.dart --dart-define=G5_CAPTURE=true   # 只比对，不重写
```

限制：以上为无头 Flutter 测试渲染器（`msyh.ttc` + MaterialIcons 字体加载，与既有证据一致），不是真机/模拟器截图；真机项见 `client/docs/r3/g5/README.md` §8。Before 图中外观预览的方块占位是设置页既有现象，两张图一致，与本改动无关。
