# 阶段六：群工具 / 闪照 / 语音转写 —— Before/After 证据

本目录记录工单 `phase-group-moments-6c49debddef9` 的客户端 UI 证据。**状态（478a4ac 最终版）：Before/After headless 捕获已在 `478a4ac` 基线与第二次 rebase 分支（`7f066cc`）重摄（SHA 与更早版本一致）；最终候选 APK 已在 HEAD `7f066cc` 重建（`AA7424F7…`，163,167,843 B）并在模拟器安装/启动/登录（一次成功）/进入群聊截图；真实宿主 HTTP 冒烟在 478a4ac-rebased 宿主（phase-5/7 迁移）上 **77/77**；全量测试（Lead）：host 2103/17/0、client 2183/3/20（20 个为 main 既有失败）。设备上群工具六页/闪照打开/转写未走通（App 登录后仍为离线；群工具入口诚实显示「宿主未连接，群工具需要在线使用。」），如实见 §3/§7。**

所有 PNG 均为**真实 Flutter widget 渲染**（Windows widget harness，Android Material 平台），
390 × 844 logical、DPR 1、浅色主题、font scale 1.0，数据全部为合成数据，不连接宿主。
**不是真机截图**——见 §7 诚实限制。

## 1. 修订

| 角色 | 修订 | 说明 |
| --- | --- | --- |
| Before（基线，二次 rebase 后） | `478a4ac299b1dc82258b793b6d1d8fc7df6a7dc7` | 干净 `git worktree`（detached，只读），main @ PR #205（阶段七语音与通话）合并树；本目录 Before PNG 已在该 revision 重摄（SHA 与 `fa83b0a`/`043c5e0` 逐字节相同） |
| After（候选，二次 rebase 后） | 捕获时 HEAD `7f066cc381b40d580334e4ca4db1e190b00f642a`（478a4ac 上 7 commits + routes 集成修复）；最终 PR head `6ed0f88` 仅在其上加 docs commit（4 个 docs 文件，无代码/证据变化） | **二次 rebase 后 17 张 After + Before 全部与上一次捕获逐字节一致**（§2 注）；APK/设备/headless 证据对应 `7f066cc`，对 PR head `6ed0f88` 仍有效（docs-only 增量） |

## 2. 场景矩阵（同视口、同主题、同 fixture）

| 场景 | 界面类型 | Before | After | 说明 |
| --- | --- | --- | --- | --- |
| 群聊页 header / composer | 既有界面改动 | [before-chat-group](<before-chat-group-390x844-light.png>) | [after-chat-group](<after-chat-group-390x844-light.png>) | 同一驱动、同一合成群会话；After 顶部动作区新增「群工具」入口（`open-group-tools`） |
| 群工具 Hub（六入口底部面板） | 纯新增 | 基线不可达 | [after-group-tools-hub](<after-group-tools-hub-390x844-light.png>) | `group-tools-polls/chains/todos/album/files/calendar` 六个入口 |
| 群投票列表 | 纯新增 | 基线不可达 | [after-group-polls-list](<after-group-polls-list-390x844-light.png>) | 进行中/已关闭两张合成投票 |
| 群投票详情（结果条 + 投票人） | 纯新增 | 基线不可达 | [after-group-poll-detail](<after-group-poll-detail-390x844-light.png>) | 进度条、票数、百分比、非匿名投票人 |
| 群接龙列表 | 纯新增 | 基线不可达 | [after-group-chains-list](<after-group-chains-list-390x844-light.png>) | 进行中/已关闭 |
| 群接龙详情（按序号条目） | 纯新增 | 基线不可达 | [after-group-chain-detail](<after-group-chain-detail-390x844-light.png>) | position 1–3 合成条目 |
| 群待办列表（open 过滤） | 纯新增 | 基线不可达 | [after-group-todos-list](<after-group-todos-list-390x844-light.png>) | 指派 + 截止 |
| 群相册（网格 + 缩略图） | 纯新增 | 基线不可达 | [after-group-album](<after-group-album-390x844-light.png>) | 合成 PNG 缩略图、caption、大小/时间 |
| 群文件列表 | 纯新增 | 基线不可达 | [after-group-files](<after-group-files-390x844-light.png>) | pdf/xlsx/12 MiB zip（大文件如实显示仅列表可见） |
| 群日历（按月分组） | 纯新增 | 基线不可达 | [after-group-calendar](<after-group-calendar-390x844-light.png>) | 2026-12 / 2027-01 两个月份分组合成事件 |
| 聊天页：闪照/语音气泡 + 新增 composer 动作 | 既有界面改动（composer 新增动作）+ 新增气泡 | 基线不可达（无闪照/转写数据模型与控件） | [after-chat-group-flash-voice](<after-chat-group-flash-voice-390x844-light.png>) | 闪照占位/查看按钮/已发送、语音播放+转文字、转写结果、composer 麦克风与闪照按钮 |
| 闪照全屏查看 dialog | 纯新增 | 基线不可达 | 见 [flash-photo 证据](../flash-photo/README.md) | 5 秒倒计时/关闭；截图用 60s 窗口避免自动 pop |
| 语音录制控件 / 转写控件 | 纯新增 | 基线不可达 | 见 [voice-transcription 证据](../voice-transcription/README.md) | 空闲/录音中/空闲转写/结果/失败态 |

> 纯新增界面的 Before 列在基线不可达是客观事实，不是遗漏。改动到的既有界面（群聊 header）提供了同驱动、同场景的
> Before/After 一对。`after-chat-group` 使用默认能力模型（`TestShellModel`），因此 After 帧只体现 header 的
> 「群工具」入口；composer 的闪照/录音动作需要模型声明 Android 能力，在 after-only 驱动
> `after-chat-group-flash-voice` 中呈现（读 README 时请区分这两帧的模型状态）。
>
> **rebase 重摄（2026-11-30，两次）**：main 先后前进到 `043c5e0`（PR #202/#203）与 `478a4ac`（PR #205 阶段七语音与通话），
> 分支两次 rebase；Before 在 `baseline-478a4ac` worktree（`478a4ac`，此前 `baseline-043c5e0`）重摄，After 在 rebase 分支
> （当前 `7f066cc`，此前 `1c0aac8`）重摄。结果：**Before PNG 与 `fa83b0a`/`043c5e0` 逐字节相同；17 张 After PNG 两次 rebase 后
> 均与原有证据逐字节相同**（尺寸/主题/驱动/pubspec.lock 不变）。**说明**：阶段七新增的通话/语音 UI 在本证据的群聊场景与
> 工具页渲染中未出现（捕获用的 fake model 未声明通话能力；群聊 header 不展示 1v1 通话入口），因此没有视觉差异是全量截图对比的实测结果，
> 不是遗漏；阶段七界面不在本工单证据范围。

## 3. 真机 / 模拟器证据

| 项 | 值 |
| --- | --- |
| 设备 | `emulator-5554`（Android SDK emulator，`sdk_gphone64_x86_64`，`emu64xa`，transport_id 1） |
| Android 版本 | Android 16（`ro.build.version.release=16`，SDK 36） |
| 屏幕 | `Physical size: 1080x2400`，`Physical density: 420`（DPR 2.625，逻辑约 411×914） |
| 真机 `<redacted-serial>`（<redacted-device>） | Phase A/证据阶段 `adb devices -l` 均不可见（`adb kill-server/start-server` 后多次复查），见 §7 |
| 基线 APK | `baseline-main\apps\client_flutter\build\app\outputs\flutter-apk\app-debug.apk`，162,341,943 B，SHA-256 `9A7A723262B88E3AC26C943EA2741057A4F9D93EECF87B9F7F013C335C2613CB`（构建 348.9 s，`flutter build apk --debug --no-pub`） |
| 候选 APK（最终，478a4ac-rebase `7f066cc`） | `repo\apps\client_flutter\build\app\outputs\flutter-apk\app-debug.apk`，**163,167,843 B，SHA-256 `AA7424F72A8F9688F6D6EA9FBFD573F2BD14227800115BEEB5234829D376D886`**（`flutter build apk --debug --no-pub`，Gradle assembleDebug 324.8 s）；已安装到模拟器并截图。历史：`043c5e0`-rebase `1c0aac8` 为 162,918,163 B / `B581C70C…`；pre-rebase `ded2284` 为 162,679,091 B / `181AA905…`。 |
| 安装/启动命令 | `adb uninstall com.jingyu.client_flutter` → `adb install -t <apk>` → `adb shell am start -n com.jingyu.client_flutter/.MainActivity` |
| 基线模拟器截图 | [baseline-emulator-onboarding-fa83b0a.png](<baseline-emulator-onboarding-fa83b0a.png>)（1080×2400，SHA-256 `35F5254AF8E80ED72DCF668BBE05D0EC0F575D14D373F8B8F924387288FF33ED`）：**设备基线截图，于旧基线 fa83b0a 时采集**（设备首屏与树 revision 无关；rebase 后 Before widget 证据改在 `043c5e0`，见 §1/§5） |
| 基线 logcat 摘录 | [baseline-emulator-logcat-fa83b0a.txt](<baseline-emulator-logcat-fa83b0a.txt>)（无 FATAL EXCEPTION / E/flutter；debug 首帧约 50 s） |
| 候选模拟器截图（最终 APK `7f066cc`，真实模拟器，1080×2400） | [01-onboarding](<candidate-emulator-01-onboarding.png>)（`D609A6A5…`）→ [02-login-filled](<candidate-emulator-02-login-filled.png>)（`C060A1AF…`）→ [03-step1-character](<candidate-emulator-03-step1-character.png>)（`0D22F946…`）→ [04-chat-list](<candidate-emulator-04-chat-list.png>)（`A2276D70…`）→ [05-group-chat](<candidate-emulator-05-group-chat.png>)（`B322AEBB…`）→ [06-group-tools-offline](<candidate-emulator-06-group-tools-offline.png>)（`2A24EDC4…`）：安装/启动/「已有账户」登录（一次成功）/跳过世界设置/进入群聊页；群聊页可见群工具入口、**阶段七新增的「群语音房」入口**、录音与闪照动作；点群工具后诚实显示「宿主未连接，群工具需要在线使用。」 |
| 候选设备冒烟结论（诚实） | **最终 APK 安装/启动/登录/进入群聊成功（登录一次成功）；但登录后 App 仍显示「离线」，群工具六页/闪照打开/转写未能在模拟器上完成**（群工具入口显示诚实不可用文案）。群聊页可见阶段七的「群语音房」入口（本工单不验收该功能）。离线根因无法从 logcat 确证（未捕获客户端 401/超时），不猜测；详见 §7。 |

## 4. SHA-256

| 工件 | SHA-256 |
| --- | --- |
| 捕获驱动（Before/After，基线兼容） | [group_tools_capture_test.dart](<group_tools_capture_test.dart>)：`6E9A6DED94548176BC760F7ED83CA1C23FFA3F08CBC2DC7841931F410A9C6951`；基线 worktree 内副本同哈希 |
| After-only 驱动 | [group_tools_after_capture_test.dart](<group_tools_after_capture_test.dart>)：`E52806ACE24F2AE39302B9E5B86485C6C4C98216B45F7D69D612FC917A92BE10` |
| `pubspec.lock`（Before/After 同锁） | `DCE07B47D3B19B718CA8A78EE3D5CD7E5F1FD339364535B2B515B0744FB18B92` |
| SimHei `C:\Windows\Fonts\simhei.ttf` | `9B1959DB3B3ABEB7EFDAEC26EDF7DFE871A6039DE8D614AF7248575207BE629E`（9,745,792 B） |
| Flutter `materialicons-regular.otf` | `D9865B671A09D683D13A863089D8825E0F61A37696CE5D7D448BC8023AA62453`（1,645,184 B） |
| 基线 APK | `9A7A723262B88E3AC26C943EA2741057A4F9D93EECF87B9F7F013C335C2613CB`（162,341,943 B） |
| 候选 APK（最终，478a4ac-rebase `7f066cc`） | `AA7424F72A8F9688F6D6EA9FBFD573F2BD14227800115BEEB5234829D376D886`（163,167,843 B） |
| 候选 APK（043c5e0-rebase `1c0aac8`，历史） | `B581C70C6611F76A0D4F7E74A28E116EEA4086546DC47141F32F15BC907BB5DF`（162,918,163 B） |
| 候选 APK（pre-rebase `ded2284`，历史） | `181AA905AEF38B2D57D68FD8575D67D200C265D145454D7C91EB0227D3B310D1`（162,679,091 B） |

| PNG（本目录，均 390×844） | SHA-256 |
| --- | --- |
| before-chat-group-390x844-light.png | `A4487ACAEB9FC699BC2372A4BB4E7681DF03606A1C5783BA2136CF9659C04E15` |
| after-chat-group-390x844-light.png | `594C0A6281827F0D8EC428C949417C5814AD7939045A6D1B525794B687283680` |
| after-chat-group-flash-voice-390x844-light.png | `7DE4A3DCA8193736BBAEAB9E62063A473D074190876DB54F6A9DD04BF94AEE46` |
| after-group-tools-hub-390x844-light.png | `BA4BB7F00837B94957EDBE7ADB1E280052742E4E6C7B26AD2C1DBE147DF01337` |
| after-group-polls-list-390x844-light.png | `1666A4CB63C14969380EEFBFDA21085C1F08B9E421EAF6346FC1FA977A855B71` |
| after-group-poll-detail-390x844-light.png | `6915963F6DF53106C5C159CDB176B910CF7DB5697CD7988FF31D32A94C7C4BFA` |
| after-group-chains-list-390x844-light.png | `DBC629C5CE6F6CCFF55211E0057FE44837897600F558FE03E5A3DD3CA74EBBB6` |
| after-group-chain-detail-390x844-light.png | `C86721ABB6D25E187BA66A8A741BA113BC5CADD3A19FAD0335CF8065AC5E2354` |
| after-group-todos-list-390x844-light.png | `91DEDDFAA29C60E4AD823CE7259A95A667BC0AAA83341703EB6E8DB64E60852B` |
| after-group-album-390x844-light.png | `F2EBFE95B18BCFA370C62C1B8DC90FE65644DF893C4D185E9E966BF7AB62B183` |
| after-group-files-390x844-light.png | `AE031C0323B0B455CC542CA7B24A997ECE53E1106AEC40B5B00A3E41BBB72E79` |
| after-group-calendar-390x844-light.png | `FB2A29E12D4CA7B04180FD06DB0EEDFB3DD5AC3C9CF95274C6FF8D527C33D46E` |
| baseline-emulator-onboarding-fa83b0a.png（1080×2400） | `35F5254AF8E80ED72DCF668BBE05D0EC0F575D14D373F8B8F924387288FF33ED` |
| candidate-emulator-01-onboarding.png（1080×2400） | `D609A6A5AB9ABA0394BC4A8048A38C8628B091A023AB75EBD4944BD633FAE7F1` |
| candidate-emulator-02-login-filled.png（1080×2400） | `C060A1AFB48534A0235B6B3BAF577872D4DB9271DC50A20C577EB985F075C6F7` |
| candidate-emulator-03-step1-character.png（1080×2400） | `0D22F9468F7F0F5174928C7C221DDDFBE9605E25898589166501507252BB6A15` |
| candidate-emulator-04-chat-list.png（1080×2400） | `A2276D7085CECCF22B9C66EFEFF3DCCDCE49AF20A50999090B78B5A39FBBD6D8` |
| candidate-emulator-05-group-chat.png（1080×2400） | `B322AEBBE6D3AF20A425A15524BE5B77EF898EE594715F539A10FF1605727015` |
| candidate-emulator-06-group-tools-offline.png（1080×2400） | `2A24EDC4343A78EF1684AFBB2BBAB9299CA9D6AF5AC77AD36A68BBD31D9C0DFC` |

## 5. 复现命令

环境：Flutter 3.50.0 / Dart 3.14.0（`flutter --version`），Windows widget harness；字体
`C:\Windows\Fonts\simhei.ttf` 与 Flutter 自带的 `materialicons-regular.otf`。

```powershell
# Before：干净基线 worktree（detached 478a4ac，二次 rebase 后的 main），把同一驱动复制进基线后运行
git -C <repo> worktree add --detach <ticket>\baseline-478a4ac 478a4ac
# 基线 worktree 长路径在 Windows 上超限时，用 subst 映射短路径（本次用 B:）
subst B: <ticket>\baseline-478a4ac
cd B:\apps\client_flutter
flutter pub get --offline
New-Item -ItemType Directory -Force B:\apps\client_flutter\evidence\group-tools | Out-Null
Copy-Item <repo>\apps\client_flutter\evidence\group-tools\group_tools_capture_test.dart `
  B:\apps\client_flutter\evidence\group-tools\
flutter test --no-pub evidence/group-tools/group_tools_capture_test.dart `
  --dart-define=CAPTURE_MODE=before `
  --dart-define=CAPTURE_DIR=<ticket>\verify\shots\before-478a4ac `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=<Flutter>\bin\cache\artifacts\material_fonts\materialicons-regular.otf

# After：候选工作树（apps/client_flutter 下）
flutter test --no-pub evidence/group-tools/group_tools_capture_test.dart `
  --dart-define=CAPTURE_MODE=after --dart-define=CAPTURE_DIR=<输出目录> `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=<Flutter>\bin\cache\artifacts\material_fonts\materialicons-regular.otf

# After：纯新增界面 / 闪照 / 语音（after-only 驱动，16 张）
flutter test --no-pub evidence/group-tools/group_tools_after_capture_test.dart `
  --dart-define=CAPTURE_OUT=<输出目录> `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=<Flutter>\bin\cache\artifacts\material_fonts\materialicons-regular.otf
```

最近一次（478a4ac）实测：Before 驱动 `+1: All tests passed!`（9 s，重摄）；After 共享驱动 `+1: All tests passed!`（20 s）；
after-only 驱动 `+1: All tests passed!`（41 s，16 张 PNG）。

## 6. 捕获驱动与合成 fixture

- [group_tools_capture_test.dart](<group_tools_capture_test.dart>)：真实 `WhaleChatApp` + `TestShellModel`
  （`test/ui_test.dart`，只 import 基线已存在的公开 API），合成群会话「阶段六冒烟群」+ 一条直接会话；
  从会话列表进入群聊截图。断言 Before 无 `open-group-tools`、After 有。
- [group_tools_after_capture_test.dart](<group_tools_after_capture_test.dart>)：六个工具页注入 fake loader
  （纯内存合成 `PollSummary/PollDetail/ChainSummary/ChainDetail/GroupTodo/GroupAlbumItem/GroupFileItem/GroupCalendarEvent`），
  Hub / 闪照 dialog / 语音录制 / 转写控件 / 能力化聊天页（`_AfterChatModel` 覆写 `supportsFlashPhoto`、
  `supportsVoiceRecording`、`supportsVoicePlayback`，气泡数据为合成 `ShellMessage`）。
  合成图片用 `ui.PictureRecorder` 现场绘制（蓝/橙两张 320×320 PNG），不读取本机图片。
- 未改 `lib/**` 或 `test/**` 产品源码；只新增 `evidence/**` 文件。

## 7. 诚实限制

1. **Headless widget 渲染，不是真机/模拟器截图**。本目录的 390×844 PNG 全部来自 Flutter widget harness；
   不能当作真机验收，也不代表真实 Android 渲染逐像素一致（字体/合成器差异）。
2. 真机 `<redacted-serial>`（<redacted-device>）在 Phase A 与证据捕获期间**未连接**（仅 `emulator-5554`）；
   真机证据缺失，只有模拟器基线截图。若之后重连会补真机安装/启动截图。
3. **候选 APK 模拟器冒烟只完成到「登录并进入群聊」**（rebase 后重跑同样如此）：登录后 App 显示「离线」
   （同步消息为空），群工具入口可点但诚实显示「宿主未连接，群工具需要在线使用。」；群工具六页/闪照打开/转写
   未能在设备上走通。rebase 后（最终 APK `7f066cc`）本次登录一次成功；群聊页可见阶段七「群语音房」入口（本工单不验收该功能）；pre-rebase 尝试曾遇 15 s auth 超时 vs JIT 宿主 PBKDF2 11.7–19.1 s、及无窗口模拟器崩溃一次。离线根因无法从 logcat 确证（未捕获客户端 401/超时日志），不猜测；
   这些界面仅有 headless 证据（见 §2），不声明设备/真机验收。
4. `before-chat-group` / `after-chat-group` 使用默认 `TestShellModel`（声明不支持新能力），因此
   composer 的闪照/录音按钮只在 after-only 驱动的 `after-chat-group-flash-voice` 中出现；
   两帧的模型状态不同，README 已区分，不能把它们当成同一模型的严格像素对照。
5. 闪照 dialog 截图使用 `expiresInMs=60000` 的**捕获专用长窗口**避免自动 pop；真实宿主窗口是 5000 ms
   （截图里的倒计时文案为 60 秒，生产为 5 秒）。
6. 群相册缩略图是 `Image.memory` 真实异步解码的合成图；截图前用 `precacheImage` 预热，避免空白占位。
7. 语音/转写证据使用 fake 回调与 fake platform 能力，只验证 UI 状态与命令顺序，**不是音频质量、WAV 兼容性或 ASR 准确率证据**。
8. 未接实时 WebSocket：所有工具页靠显式刷新/操作回执更新，截图为静态帧。
9. **全量测试（478a4ac rebase 后，Lead 执行）**：客户端 `flutter test --no-pub --timeout=180s` = **2183 passed / 3 skipped / 20 failed**；20 个失败是 **main `478a4ac` 上已有失败**（10 个 `settings_chat_model_picker_test` + 10 个 `settings_persona_history_route_test`；Lead 在干净 `baseline-478a4ac` worktree 上确认同一批失败），rebased 分支失败文件/测试名与 main 一致 → 无新回归。宿主 rebase 后全量 = **2103 passed / 17 skipped / 0 failed**（green）。最终数字以 Lead 的 PR 描述为准。
10. **最终重建/重摄（478a4ac）**：Before/After 全部 headless PNG 在 `baseline-478a4ac` 与 rebase 分支（`7f066cc`）重摄，SHA-256 与更早证据完全一致；最终候选 APK 在 HEAD `7f066cc` 重建（`AA7424F7…`，163,167,843 B）并重装模拟器、重拍 6 张设备截图（哈希见 §4）；真实宿主 HTTP 冒烟在 478a4ac-rebased 宿主（phase-5/7 迁移，全新库）上 **77/77 通过**（run `run-20261130T113042Z`），随后停止宿主。

## 8. 关联验证（工单目录，不随仓库提交）

- **宿主 HTTP 端到端冒烟**：`<ticket>\verify\host_smoke.py` 在一次性数据目录 + 端口 18188 上启动真实宿主，
  创建合成账号/群后跑 10 个 section、**77/77 项通过、0 失败**（含投票/接龙/待办/相册/文件/日历/闪照一次性/
  焚毁/sync 过滤/ASR 诚实 503/审计无正文）。二次 rebase 后在**含 phase-5/7 迁移的全新数据目录**上复跑仍 **77/77**
  （最终 run `run-20261130T113042Z`；此前 rebase run `run-20261130T101400Z` 亦 77/77）；结果与逐请求证据见
  `<ticket>\verify\host-smoke\README.md`、`evidence/latest-results.md`、`evidence/latest-results.json`。
- **模拟器/真机 E2E 步骤**（候选 APK 安装、`adb reverse`、应用内登录、六个工具页/闪照/转写路径）：
  `<ticket>\verify\emulator-e2e.md`。
- **证据清单 JSON**（全部 PNG 尺寸/SHA-256、驱动/字体/基线 APK 哈希）：`<ticket>\verify\shots\manifest.json`。
