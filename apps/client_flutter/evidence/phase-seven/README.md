# 阶段七：语音与通话完整化 —— Before / After 证据（headless widget render）

工单 `6817d096ad941520e10542395b5e0587`（`phase-voice-calls-6817d096ad94`）。
本目录保存 FR-31 音色工作台 / FR-32 1v1 通话 / FR-34 群语音房入口的 **Before / After 同场景对照**，
以及本切片新增页面（基线不可达）的 After-only 渲染证据。

> 诚实边界（先读）：所有截图都是 **Flutter headless widget render**（`RepaintBoundary.toImage()`），
> 运行在 Windows 的 `flutter test` widget 引擎里，**不是真机/模拟器截图**（唯一例外是
> `android/android-launch.png`，由 Lead 在 Android 16 模拟器上启动调试 APK 后截取）。驱动注入合成
> fixture 与 fake host/media/stream：不连真实宿主、不读真实账号、不启动原生麦克风/相机、不创建
> 播放器、**未播放任何声音、未点真实“试听/接通”**。

## 1. 版本与环境

| 项 | Before | After |
|---|---|---|
| 代码版本 | ticket 目录独立 worktree `baseline-main`，detached HEAD = `3232a28`（对应 GitHub `origin/main 043c5e0`；工作树逐字节对齐 main tree） | 当前工单分支 `agent/phase-voice-calls-6817d096ad94` 的工作树（实时会话骨架提交 `4da7fa0` + 本切片未提交改动；`git status` 42 项变更） |
| Flutter | 3.50.0（framework `ab2912035e`，2026-11-09） | 同左 |
| Dart | 3.14.0（stable，2026-11-04） | 同左 |
| 平台 | Windows 11 x64（Flutter test widget 引擎） | 同左 |
| 中文字体 | SimHei `C:/Windows/Fonts/simhei.ttf`，SHA-256 `9B1959DB3B3ABEB7EFDAEC26EDF7DFE871A6039DE8D614AF7248575207BE629E` | 同左 |
| 图标字体 | Flutter `materialicons-regular.otf`，SHA-256 `D9865B671A09D683D13A863089D8825E0F61A37696CE5D7D448BC8023AA62453` | 同左 |
| 视口/主题 | 390 × 844 逻辑像素、DPR 1、浅色主题（`ThemeMode.light`）、文本缩放 1 | 同左 |
| 捕获驱动 | `phase_seven_capture_test.dart`（Before/After 共用），SHA-256 `BE090C73148875500C71A2CFF7B914C2E0FBB1AA514A9FED426A200C9BC2EBDD` | 同一文件（复制到 baseline worktree `evidence/phase7-verify/` 后运行；SHA-256 相同） |

After-only 页面驱动：`phase_seven_pages_capture_test.dart`（只在本树运行），SHA-256
`62AD2DFBD24E05FAC998CB8B342ABE9591589B908AB20A64B3182CDB445B02F2`。

## 2. 证据方法

- **真实生产 UI**：共享驱动构造 `WhaleChatApp(model: ClientRuntime)` 子类（只覆盖 UI 所需状态与
  fixture 会话列表，不初始化平台/不连宿主），从会话列表点同一行进入聊天，或点底部“设置”进入设置页；
  After-only 驱动直接挂载生产页面（`VoiceWorkbenchLauncherScreen` / `VoiceWorkbenchScreen` /
  `VoiceCallScreen`）并用生产 `buildAppTheme(Brightness.light)` 包裹。
- **同一 fixture**：owner `fixture-owner`、AI `fixture-ai`/profile `fixture-profile`、1:1 会话
  `phase7-direct`、群会话 `phase7-group`；`HostConnection` 只应答显式列出的安全读模型，未知请求抛错。
- **同一导航/滚动锚点**：聊天页两侧都从会话列表点同一行；设置页两侧都滚动到同一个条目（Before
  `open-voice-profile`「语音音色」/ After `open-voice-workbench`「音色工作台」）并放进视口。
- **After-only 新增页面**：每张图断言关键控件 key 存在、fake 播放回调零调用/仅内存调用，再截图；
  通话页使用注入 fake `VoiceCallHost`/`VoiceCallSessionStream`/`VoiceCallMediaPlatform` 与只记录字节的
  播放回调，事件由驱动直接投递（不触网），无 1s 计时器用 `pump()` 而非 `pumpAndSettle`。
- **PNG 尺寸断言**：每次 `toImage()` 后断言 `(pixels.width, pixels.height) == (390, 844)` 才写文件。

## 3. Before / After 同场景对照

| # | 场景 | Before（`3232a28` / main `043c5e0`） | After（本工作树） | 观察到的差异 |
|---|---|---|---|---|
| 1 | 本人 AI 私聊聊天页 header | ![Before chat direct](before/before-chat-direct.png) | ![After chat direct](after/after-chat-direct.png) | After 在「小鲸 · 已连接」header 右侧新增电话入口 `open-voice-call`（tooltip「语音通话（仅本人 AI 私聊）」）；Before 无该按钮。其余会话/消息/输入区一致 |
| 2 | 群聊 header | ![Before chat group](before/before-chat-group.png) | ![After chat group](after/after-chat-group.png) | After 在群会话 header 新增麦克风入口 `open-voice-room`（tooltip「群语音房」）；Before 无该按钮 |
| 3 | 设置页音色入口 | ![Before settings](before/before-settings-voice-entry.png) | ![After settings](after/after-settings-voice-entry.png) | Before 只有旧只读入口「语音音色」（`open-voice-profile`，说明“只读查看某 AI 的音色档案”）；After 改为「音色工作台」（`open-voice-workbench`，说明绑定已有音色/参数 revision/A-B/回滚/删除，并诚实标注厂商克隆与到期保活未接入） |

## 4. After 新增页面（基线不可达，不伪造 Before）

| 场景 | 截图 | 关键内容 |
|---|---|---|
| 音色工作台入口页 | ![launcher](after/after-workbench-launcher.png) | 按本人 AI 选择进入工作台；明确“真实厂商克隆/到期保活未接入，只按宿主实际能力显示” |
| 音色工作台（档案） | ![workbench profile](after/after-workbench-profile.png) | 档案卡（provider/model/voiceId/revision 2、待生效 revision 3）、到期未知提示、参数编辑、revision 历史/回滚、删除二次确认、同意记录、样本质检表 |
| 音色工作台（A/B） | ![workbench ab](after/after-workbench-ab.png) | current(revision 2) vs pending(revision 3) 两次 fake 预览并列摘要（mime/字节/时长/sha256）；“试听（不自动播放）”按钮需用户点击，播放回调零调用；厂商目录不可用如实 `vendor_list_unavailable` |
| 1v1 通话进行页（fake） | ![call active](after/after-call-active.png) | 状态「通话中」、音色 `doubao · revision 2`、实时字幕（用户/AI 两句 + 「AI 发言被打断：中途被打断」）、画面理解摘要与「画面理解，未经事实核验」、打断/结束按钮、字幕与视觉开关、半双工 AVD 限制说明 |

> 说明：通话页为 fake host/media/stream 下的**状态渲染**，驾驶数据为合成文本；“通话中 00:00”是冻结
> 时钟下的初值，不代表真实通话时长。页面没有建立真实 WebSocket、没有启动 Android AudioRecord/相机。

## 5. Android 独立运行（模拟器启动，非本目录驱动产物）

| 项 | 值 |
|---|---|
| 截图 | `android/android-launch.png`（1080 × 2400，138,660 B，SHA-256 `1E2C89B2003615DCA208CD4134C0C60DBFE079CD9BB671B50A6376B97BD6AA9E`） |
| 来源 | Lead 在 Android 16（API 36）模拟器安装并启动 `flutter build apk --debug` 产物后 `adb exec-out screencap` 截取（APK 162,857,095 B，构建 537 s，安装/启动成功） |
| 内容 | 停在首次设置/通知权限弹窗；**未登录、未进入通话/语音房，未点击任何发声操作** |
| 限制 | 仅证明“Android 客户端可安装并启动到首次设置”，不证明登录、通话、语音房、工作台或真机音频 |

## 6. 文件哈希（SHA-256）

| 文件 | SHA-256 |
|---|---|
| `before/before-chat-direct.png` | `DF65026B644DD42862336223BF178881766B61887FC92F77B3BBF863EA143E38` |
| `before/before-chat-group.png` | `D141C00A45572450D7D07A2F8FB9014B93F406744538B6D36EDFA5F1A2E05EAD` |
| `before/before-settings-voice-entry.png` | `4B63A1C4BF319F3D7DC6CC123130A6521763F8B0D644DAFE08313EE5DE917889` |
| `after/after-chat-direct.png` | `C5291D27A26F44C568BB847E3AE3AECD7F5FF28EF62321CCC5CF3D909CC750B3` |
| `after/after-chat-group.png` | `C883B1355BBD85C3454436AFB34FD8EA930A03FCD7353D98A0B114CA9982F86E` |
| `after/after-settings-voice-entry.png` | `0140933D851E76350EDA3B58CDC6C99D6178A35DC31F1ED09ADD0B988CAC0C61` |
| `after/after-workbench-launcher.png` | `D83AABAF0499BDEB83850CF2A502ED58436C93C5D4033AC4916CDB5EFFE69106` |
| `after/after-workbench-profile.png` | `FD9F0F7EA85215F2CEABE4ACC9BCA396358BD945E62E1B41F4A0F43DD2AF65E0` |
| `after/after-workbench-ab.png` | `18BDF4C2A86924FC39E229F045968B5471A6A8BCB2BC303B6BD77E96E5BF4A2C` |
| `after/after-call-active.png` | `EDF583A11770D5FB2A924AD59629FC5141759C8F06F897FA742485B26CE4ED68` |
| `android/android-launch.png` | `1E2C89B2003615DCA208CD4134C0C60DBFE079CD9BB671B50A6376B97BD6AA9E` |
| 驱动 `phase_seven_capture_test.dart`（Before/After 共用） | `BE090C73148875500C71A2CFF7B914C2E0FBB1AA514A9FED426A200C9BC2EBDD` |
| 驱动 `phase_seven_pages_capture_test.dart`（After-only） | `62AD2DFBD24E05FAC998CB8B342ABE9591589B908AB20A64B3182CDB445B02F2` |

## 7. 复跑命令

共享驱动（After；若在 baseline worktree 则用 `CAPTURE_MODE=before` 并把驱动复制到该 worktree 的
`apps/client_flutter/evidence/phase7-verify/`）：

```powershell
cd apps\client_flutter
flutter test --no-pub evidence/phase-seven/phase_seven_capture_test.dart `
  --dart-define=CAPTURE_MODE=after --dart-define=CAPTURE_STAGE=direct `
  --dart-define=CAPTURE_DIR=<绝对路径>\evidence\phase-seven\after `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=<Flutter SDK>\bin\cache\artifacts\material_fonts\materialicons-regular.otf
# CAPTURE_STAGE 依次为 direct / group / settings；Before 用 --dart-define=CAPTURE_MODE=before
# 并把 CAPTURE_DIR 指向 ...\evidence\phase-seven\before
```

After-only 页面：

```powershell
flutter test --no-pub evidence/phase-seven/phase_seven_pages_capture_test.dart `
  --dart-define=CAPTURE_STAGE=workbench --dart-define=CAPTURE_DIR=...\after (...)
# CAPTURE_STAGE 依次为 workbench / call / launcher
```

## 8. 限制（诚实边界）

1. 全部为 headless Flutter widget render（Windows widget 引擎），不是真机/模拟器界面；唯一模拟器证据是
   `android/android-launch.png`（仅启动到首次设置）。
2. Before 由 ticket 目录 `baseline-main` worktree（detached `3232a28` = GitHub main `043c5e0`）产生；
   After 为当前未提交工作树。两侧共享同一驱动、fixture、视口、主题、字体与导航/滚动锚点；但 After 是
   未提交内容，PR 提交后如需严格复现应在 PR head 上重拍。
3. After-only 页面（工作台/通话）在基线上不存在对应界面，明确标注「新增页面 / 基线不可达」，没有
   Before 图，也没有用旧只读页冒充。
4. fake 数据为合成文本/字节；通话页“通话中 00:00”是冻结时钟初值；页面未接真实 WebSocket、未启动
   Android 麦克风/相机、未播放声音。
5. Android 音频输出、AEC/回声、Tailscale 真机端到端、真实视觉模型、厂商音色克隆/目录/到期保活均未在
   本证据中覆盖（见 `docs/acceptance.md` §L 与 `docs/modules/M08-voice.md`）。
