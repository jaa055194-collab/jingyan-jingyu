# 「切换字体大小 / 背景色掉帧」与「消息收发延迟」Before / After 证据

本目录是性能专项工单（切换掉帧与消息延迟）的修复证据。

- Before 基线：`main` 提交 `3c3f540`（PR #226 合并后的 main；本 PR 的 base）。
- After：本 PR 分支 head。
- 捕获方式：同一份驱动 `switch_capture_test.dart` 分别在基线工作树（修复前）与本分支（修复后）各运行一次；真实 Flutter 渲染：生产 `WhaleChatApp` + 测试用 `ShellViewModel` 替身（14 条合成消息），
  视口 392x800 DPR1（等于验收机 HUAWEI <redacted-device> 1176x2400 物理像素 / 3），字体本机 SimHei（CJK）与 Flutter SDK MaterialIcons；不连接宿主、不发声音、无真实用户数据。
- 场景：打开会话「性能验收群」→ 截浅色 100% 字体 → 切 150% 字体截 → 回 100% 后由浅色切深色并在 **+100 ms** 截 → 深色稳定态截。

运行命令（`apps/client_flutter` 下，`CAPTURE_DIR` 指向本目录绝对路径）：

```powershell
flutter test --no-pub evidence/perf-switch/switch_capture_test.dart `
  --dart-define="CAPTURE_DIR=<evidence/perf-switch/before 或 after 的绝对路径>" `
  --dart-define="CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf" `
  --dart-define="CAPTURE_ICON_FONT=<Flutter SDK>\bin\cache\artifacts\material_fonts\MaterialIcons-Regular.otf"
```

## Before / After 对照

| 场景 | Before（基线 `3c3f540`） | After（本 PR） |
| --- | --- | --- |
| 浅色、100% 字体 | ![before-light-100](before/perf-1-chat-light-100-392x800.png) | ![after-light-100](after/perf-1-chat-light-100-392x800.png) |
| 浅色、150% 字体 | ![before-light-150](before/perf-2-chat-light-150-392x800.png) | ![after-light-150](after/perf-2-chat-light-150-392x800.png) |
| 切到深色后 +100 ms | ![before-switch](before/perf-3-theme-switch-plus100ms-392x800.png) | ![after-switch](after/perf-3-theme-switch-plus100ms-392x800.png) |
| 深色稳定态 | ![before-dark](before/perf-4-chat-dark-100-392x800.png) | ![after-dark](after/perf-4-chat-dark-100-392x800.png) |

- 第 1、2、4 组截图 **逐字节相同**（SHA-256 见下），证明同一场景、视口、主题、字体与消息内容完全一致：本修复不改变任何稳定态外观。
- 第 3 组是切换行为本身：修复前是默认 200 ms 主题过渡的中段（整屏颜色仍在插值，且每个可见 widget 都在重建）；修复后同一时刻已直接是最终深色。
- 修复后的「切到深色 +100 ms」与「深色稳定态」两张 PNG **逐字节相同**（`5E3A5797…`），即深色在 +100 ms 前就已完全生效；修复前两张不同。
- PNG SHA-256（`before` / `after`）：
  - `perf-1`：`0CA0524A6B17891A41E6E60B2EBDD0A123AEB5F36C124A3C7C0F18A6D74AFAEC`（相同）
  - `perf-2`：`C714F679BADCF1F5C4E6489B1F1322F86FFC95C58541AFF1D538B955FCCF3FF3`（相同）
  - `perf-3`：before `F42D03ADD2D08329A068EC59F360C1956AB997A172AD19611A5D23C3E79EC391`，after `5E3A5797FB0AC4B77C58E2DD80B9E43096E276621B1DD584ED2D5C4C5F62E725`
  - `perf-4`：`5E3A5797FB0AC4B77C58E2DD80B9E43096E276621B1DD584ED2D5C4C5F62E725`（相同）

## 帧统计（headless debug，相对值）

`tool/perf/switch_probe_manual_test.dart` 用生产 `WhaleChatApp`、12 个会话、80 条消息，把
`debugOnRebuildDirtyWidget` 的每帧重建数记录下来（debug 构建，绝对值不作为真机帧耗时）：

```powershell
flutter test --no-pub tool/perf/switch_probe_manual_test.dart `
  --dart-define=PROBE_FONT_SEQUENCE=legacy   # Before：基线 runtime 的 busy/改值/idle 三次通知
  --dart-define=PROBE_FONT_SEQUENCE=current  # After：修复后的单次通知
```

| 操作 | Before（基线） | After（本 PR） |
| --- | --- | --- |
| 主题切换，17 帧窗口内重建总数 | 16,925 | 4,741（−72%） |
| 主题切换动画 | 4 个 `AnimatedTheme` 均 200 ms，`transientCallbackCount` 59 | 全部 0 ms，`transientCallbackCount` 0 |
| 主题切换稳定后的空帧 | 3 帧（489/429/429 重建） | 3 帧（0 重建） |
| 字体切换（1.0→1.3） | 3 帧：1152 / 1156 / 1047（busy 开始、改值、busy 结束） | 2 帧：1151 / 20（一次通知） |

修复点：`MaterialApp` 的 200 ms 主题过渡与 Material 按钮自带的 200 ms `AnimatedTheme` 都归零；外观设置不再经过 `busy` 双通知，只通知一次并异步落盘。
剩余 14 帧来自 Flutter Material 组件内部的文本样式过渡（`AnimatedDefaultTextStyle`），属于框架层行为，不在本工单可改的应用层；其每帧重建数已从 1,114 降到 274。

## 消息延迟证据

`test/runtime_latency_test.dart`（真实 `ClientRuntime` + 本地假宿主）：

- 前台打开会话时，对端消息不再等待 15 s 全量刷新：修复后经 1.2 s 的前台可选轮询在 3 s 内合并进本地列表（测试断言 `< 3 s` 且无全量刷新请求）；修复前无此轮询，测试失败。
- 轮询只在聊天界面**确实可见**时运行：切到设置/会话列表（聊天被覆盖）或被系统挂起时 0 次 sync（测试断言后台 2.6 s、被覆盖 2.6 s 内 0 次请求），前台通知横幅仍由原有全量刷新负责。
- 外观设置：单次通知生效、`busy` 不切换，并持久化到 settings；修复前为 busy 开始/结束两次通知（测试失败）。

## 限制

- 本工单执行时没有连接 Android 真机：截图是 headless 的生产 widget 渲染，帧统计是 debug 构建的相对重建数，不是真机帧耗时；真机复验仍需在 HUAWEI <redacted-device>（或同逻辑视口设备）上重跑验收步骤。
- 消息延迟修复只覆盖「当前打开且可见的会话」；其他会话仍依赖既有 15 s 全量刷新。
- Flutter Material 组件自身仍保留 200 ms 文本样式过渡（`AnimatedDefaultTextStyle`），属框架层行为；其每帧重建数已由 1,114 降到 274，稳定态与逐字节外观不受影响。
