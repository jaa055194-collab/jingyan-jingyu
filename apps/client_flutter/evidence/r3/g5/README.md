# R3/G5 续办确认 UI 证据（真实 Flutter 渲染，基线独立 worktree 捕获）

场景：**中断后重新开启本机 Agent**。两张图使用同一 fixture（`EntryModel()` 账号 `owner-1`，未绑定自有 AI）、同一运行时状态（`interrupted`，generation 7，带「上次运行已停止；重新开启会使用新的运行代次」错误）、同一 390×844 视口、浅色主题、同一 `buildAppTheme(Brightness.light)`（Roboto/字体加载一致）、同一 `RepaintBoundary` 包装与设置页位置，执行**同一动作（点击「本机 Agent」开关）**，并截取**点击并 `pumpAndSettle()` 之后的同一时刻**。

| 项 | Before | After |
|---|---|---|
| 文件 | `before/official-agent-resume-before-390x844-light.png` | `after/official-agent-resume-after-390x844-light.png` |
| 代码版本 | `origin/main@ab06e9d8`（独立 worktree，detached HEAD，仅基线代码） | 本分支 G5 实现提交 `d4a56c33` 的 lib 代码（此后只改 capture/测试/文档，lib 未变） |
| worktree | `%TEMP%\dsh-g5-baseline-ab06e9d8`（`git -C client worktree add --detach <path> ab06e9d8`） | `client`（`agent/r3-g5-client/sched-g5-c063bf674bad`） |
| capture 测试 | `test/official_agent_resume_baseline_capture_test.dart`（只用基线 API，可在基线编译；非基线 revision 时自动 skip，防止覆盖本图） | `test/official_agent_resume_evidence_test.dart` |
| 命令 | `flutter test test/official_agent_resume_baseline_capture_test.dart --update-goldens --dart-define=G5_BASELINE_CAPTURE=true` | `flutter test test/official_agent_resume_evidence_test.dart --update-goldens --dart-define=G5_CAPTURE=true` |
| 点击后断言 | `setEnabledCalls` 恰 1 条且 `desired == true`、`account == owner-1`；页面上不存在「续办上次 Agent 任务？/续办上次任务/开始新任务」 | 续办提示 `official-agent-resume-dialog` 存在、三个动作齐全；`setEnabledCalls` 为空 |
| 截图内容 | 基线真实结果：开关已开启、状态「Agent 运行中」、出现 fixture 未绑定 AI 的既有提示「没有可绑定的 AI…」，**无任何续办提示** | 本分支：弹出「续办上次 Agent 任务？」（取消 / 开始新任务 / 续办上次任务），**未发送开启请求** |
| SHA-256 | `48d96117626c0cc27dfa727cd1b6a6175eb306b2431038709427e96b06496aaa` | `fcf05e3d667f20ad8aee0a644cf554f87529f104680187f5ba59a9291f4a4eee` |

- 截图方式：无头 Flutter 测试渲染器的真实 widget 渲染 + golden 截图（`--update-goldens`），非设计稿/合成图；Before 图由基线 revision 的代码真实产生，未使用任何“关闭新参数”的模拟。
- 行为断言另有 `test/official_resume_enable_test.dart`（取消不开启、「续办」后才开启、「开始新任务」放弃并开启、不可续办只给新任务、确认被拒不发开启、错误行「重试」也先询问）。
- 说明：两张图的差异就是同一动作后同一时刻的 UI 差异——基线直接开启（并如实显示该 fixture 下"没有可绑定的 AI"的既有提示），本分支先询问续办且不发送开启请求。
- 限制：以上为无头 Flutter 测试渲染器（`msyh.ttc` + MaterialIcons 字体加载，与既有证据一致），**不是真机/模拟器截图**；真机项见 `client/docs/r3/g5/README.md` §8。外观预览的方块占位是设置页既有现象，两张图一致，与本改动无关。

复现 Before（基线）：

```powershell
$base = "$env:TEMP\dsh-g5-baseline-ab06e9d8"
git -C client worktree add --detach $base ab06e9d8
Copy-Item client/apps/client_flutter/test/official_agent_resume_baseline_capture_test.dart "$base/apps/client_flutter/test/" -Force
cd "$base/apps/client_flutter"; flutter pub get
flutter test test/official_agent_resume_baseline_capture_test.dart --update-goldens --dart-define=G5_BASELINE_CAPTURE=true
# 把 <base>/apps/client_flutter/evidence/r3/g5/before/*.png 复制回本分支同名路径
git -C client worktree remove --force $base
```

复现 After（本分支）：

```powershell
cd client/apps/client_flutter
flutter test test/official_agent_resume_evidence_test.dart --update-goldens --dart-define=G5_CAPTURE=true
flutter test test/official_agent_resume_evidence_test.dart --dart-define=G5_CAPTURE=true   # 只比对，不重写
```
