# CR-12 便利贴 —— Before / After 客户端视觉证据

本目录记录工单 `0f846251d53f72a4e3737e345e52125c` 的 CR-12 客户端 UI 证据：
记忆与陪伴首页入口、FR-56 收件箱新候选、canonical owner↔own-AI 单聊顶部
banner，以及新增「便利贴」目标板的真实组件状态。

全部 PNG 为**真实 Flutter widget/render 捕获**（`RepaintBoundary.toImage()`），
不是设计稿或手工拼图。所有场景均为 **390 × 844 logical、DPR 1、font scale 1.0**
（大字号检查一帧为 textScaler 1.3），浅色/深色使用应用真实 `buildAppTheme`
主题；数据全部合成，不连接宿主、不播放声音、不含真实用户/密钥/私有正文。
**不是真机/模拟器截图**，限制见 §8。

## 1. 结论

| 目标 | Before | After |
| --- | --- | --- |
| 记忆与陪伴首页「便利贴」入口 | 无 `open-sticky-notes`、无「便利贴」行 | 有 `open-sticky-notes`，标题「便利贴」 |
| 提议收件箱 | 仅旧三类（档案/日记/约定候选） | 旧三类不变，新增 `sticky_candidate` 卡（「便利贴候选」） |
| canonical owner↔own-AI 单聊顶部 | 无 `chat-sticky-banner` | 有 banner，正文「周五交报告」、右侧「共 1 条」 |
| 便利贴目标板 | **新增界面，基线不存在，无 Before** | 有内容/空/离线缓存+清空待同步/冲突/到期提醒/深色/大字号+减少动效 7 态 |

聊天 Before/After 使用同一会话、同两条合成消息、同一视口与主题；差异只有
顶部新增的 banner。首页与收件箱使用同一 `CaptureConnection` / `CaptureRuntime`
和相同旧数据；After 只在首页增加本工单入口、在收件箱增加第四张候选卡。

## 2. 修订与捕获时间

| 角色 | 值 |
| --- | --- |
| Before 基线 worktree | `baseline-main` detached **`e0ba51d4a63b47fc81e1b78152064b3bca2e5107`**，tree **`669bef1697cacdae6418b99751b7ffb4b55321c5`**；与已合并 main **`5e34d728c15f46c8e1112c6ee70a430afc4eac29`** 同 tree（`669bef16…`） |
| After 工作树 | 分支 `agent/phase-remaining-gaps-0f846251d53f`，HEAD 同为 **`e0ba51d4a63b47fc81e1b78152064b3bca2e5107`**，**工作树含未提交 CR-12 改动**（捕获时的完整工作树 diff blob：`625b734bd0f73d002d0cae333f48cfb5ce33118c`；视觉相关 `apps/client_flutter/lib` diff blob：`971bdeeed35523b27f584ab22aeca0885a122672`） |
| After 视觉代码指纹 | 未跟踪新文件：`offline_sticky_repository.dart` `99853615…`、`sticky_chat_banner.dart` `3C245ADA…`、`sticky_notes_screen.dart` `9ED9FE2A…`、`sticky_api.dart` `2CB48811…`（完整 SHA 见 §6） |
| 捕获时间 | 2026-12-01 02:00–02:30 +08:00（Asia/Shanghai） |
| Flutter / Dart | Flutter 3.50.0 stable / Dart 3.14.0（`flutter --version`） |

> **After 版本口径**：After PNG 对应上面记录的工作树快照（完整 diff blob
> `625b734b…`，视觉相关 `apps/client_flutter/lib` diff blob `971bdeee…`）。后续独立
> 审查产生的锁屏、目标板 limit 与离线设置修复只影响会话/同步逻辑和测试，未改变
> 本目录已展示的 widget 结构；PR 描述以实际 head commit 为准。若 product/theme
> 还有可见结构变化，必须用 §7 重摄并更新 §6。**没有**伪造 After commit SHA。

## 3. 场景矩阵（同视口、同主题、同 fixture）

Before/After 对比：

| 场景 | Before | After | 断言与说明 |
| --- | --- | --- | --- |
| 记忆与陪伴首页（设置 → 记忆与陪伴，**两帧均固定在页首 scroll offset 0**） | [before-companion-home-390x844-light.png](<before-companion-home-390x844-light.png>) | [after-companion-home-390x844-light.png](<after-companion-home-390x844-light.png>) | Before 无 `open-sticky-notes`/「便利贴」；After 有入口和「已确认的待办、承诺、链接与想法；离线可读，清空可待同步」。两帧标题、提示、AI 选择器位置相同；After 新增行在同一页首视口底部完整可见。Before 因少一行，底部自然显示「本片已接通」footer，而不是靠滚动制造差异 |
| 提议收件箱（同一入口） | [before-inbox-390x844-light.png](<before-inbox-390x844-light.png>) | [after-inbox-390x844-light.png](<after-inbox-390x844-light.png>) | Before 仅档案/日记/约定候选 3 项；After 首卡 `inbox-item-sticky_candidate:sticky-1`，标签「便利贴候选」、标题「她提议生成便利贴：周五交报告」、类型「待办」，旧三项保留；计数新增「便利贴 1」 |
| canonical owner↔own-AI 单聊顶部 | [before-chat-canonical-390x844-light.png](<before-chat-canonical-390x844-light.png>) | [after-chat-canonical-390x844-light.png](<after-chat-canonical-390x844-light.png>) | 同一会话「小鲸」、同两条消息、同输入区；Before 无 `chat-sticky-banner`，After 有，正文「周五交报告」与右侧「共 1 条」，点击打开目标板。来源为合成 canonical 私聊，不是群聊/他人 AI |

After-only（新增界面，基线没有对应界面）：

| 状态 | PNG | 说明 |
| --- | --- | --- |
| 有内容（浅色） | [after-sticky-board-content-390x844-light.png](<after-sticky-board-content-390x844-light.png>) | 2 条已确认：待办「周五交报告」带到期、承诺「周六一起整理房间」；“目标板版本 3” |
| 空 | [after-sticky-board-empty-390x844-light.png](<after-sticky-board-empty-390x844-light.png>) | `sticky-empty`「目标板还是空的」，不伪造旧内容 |
| 离线缓存 + 清空待同步 | [after-sticky-board-offline-pending-clear-390x844-light.png](<after-sticky-board-offline-pending-clear-390x844-light.png>) | 离线 banner「只读」+ `sticky-pending-clear`「清空待同步 · 1 项操作」；缓存行仍在，未伪装成宿主已清空 |
| 清空冲突 | [after-sticky-board-conflict-390x844-light.png](<after-sticky-board-conflict-390x844-light.png>) | `sticky-conflict`「宿主已有其他设备的新内容，已拉取最新」并展示 `other-device` 行；没有「宿主已清空」假回执 |
| 到期提醒（页面位点） | [after-sticky-board-due-reminder-390x844-light.png](<after-sticky-board-due-reminder-390x844-light.png>) | `sticky-reminder-sticky-1`「到期：… · 周五交报告」+「知道了」；页面明示不是系统通知 |
| 深色有内容 | [after-sticky-board-content-390x844-dark.png](<after-sticky-board-content-390x844-dark.png>) | 应用真实 darkTheme，同数据 |
| 大字号 + 减少动效 | [after-sticky-board-large-text-reduced-motion-390x844-light.png](<after-sticky-board-large-text-reduced-motion-390x844-light.png>) | textScaler 1.3、`disableAnimations: true`；无溢出异常，卡片文本换行 |

> **新增界面无 Before**：便利贴目标板、聊天顶部 banner、首页入口和收件箱新候选
> 都是 CR-12 新增内容，基线 `e0ba51d` 没有这些组件/类型。本目录不伪造旧版
> 目标板或旧版 banner；只对真实被改动的既有页面提供同场景 Before/After。

## 4. Fixture 与断言

- 合成账号 `fixture-owner`、自有 AI `fixture-ai`（显示名「小鲸」）、canonical
  会话 `canonical-owner-ai-direct`；消息与便利贴均为合成中文。
- 首页/收件箱共用的 `CaptureConnection` 只应答 `Routes.ownAiAccounts` 与
  `/api/v1/ai-profiles/fixture-ai/proposal-inbox`；其它请求显式失败，不伪造
  网络成功。
- 收件箱 Before/After 的旧三行 JSON 逐字段相同；After 只在数组头部增加
  `sticky_candidate`，计数增加 `sticky_candidate: 1`。
- 聊天 banner 的正文「周五交报告」与目标板有内容状态的第一条相同；banner
  计数为「共 1 条」。
- 捕获前断言关键 Key/文本（缺失的 Before Key 断言 `findsNothing`）；捕获 helper
  断言 `RepaintBoundary` 渲染为 390×844、PNG > 5000 bytes，并重新解码像素确认
  不是单色/黑帧。每张图另已人工打开确认非空、可读。
- 目标板使用真实 `StickyNotesScreen` + `OfflineStickyRepository`；网关、Actions、
  `ClientPersistence` 为内存 fake，**不访问宿主**。

## 5. 为什么 Before/After 不是同一个 Dart 文件

After 的首页构造参数（`stickyRepositoryFor`/`stickyActionsFor`）、聊天 banner
类型、目标板类型在基线不存在，无法写一个同时引用新类型且能在基线编译的驱动。
因此：

- **Before**：`sticky_entry_inbox_before_test.dart` + `sticky_chat_before_test.dart`
  只 import 基线公开 API，在 `baseline-main` 运行；
- **After**：对应的 `_after_test.dart` 使用同一 `sticky_capture_common.dart`、
  同一合成 fixture、同一视口/主题/字体/操作路径，仅接入本工单新增的 repository
  与 banner 解析；
- 这不是不同场景拼接：聊天两帧的会话/消息/主题/视口完全一致，首页/收件箱两帧
  的旧数据也完全一致；差异只来自 CR-12 入口、候选和 banner。

## 6. SHA-256

PNG（均 390×844、DPR 1；大小写仅展示形式，十六进制如下）：

| 文件 | 字节 | SHA-256 |
| --- | ---: | --- |
| before-companion-home-390x844-light.png | 49,565 | `F06DC6769E9651F0EDE94BF7B58194ABA5349E55C566AC7F19CD5093545E8E61` |
| before-inbox-390x844-light.png | 66,781 | `42D7C847105E1FC1F5559AFE1493F76BEEF444F15D816DBF78BF7AEF1D5C4818` |
| before-chat-canonical-390x844-light.png | 20,762 | `5E61446C0F7B42C219729436FF0B776B63623766D7F7395E0E97A509E5426E85` |
| after-companion-home-390x844-light.png | 47,111 | `F9B44D1074C305ECB501B57C34D33638698BF4D6B9D0EA65E7390B8DC1054CA1` |
| after-inbox-390x844-light.png | 75,760 | `59A5E1D72EECA492A8E0BCEEA842EA5DF0159456F26833EB4A18A0FAAA717470` |
| after-chat-canonical-390x844-light.png | 22,993 | `8A973D27CCD9ACA00CB0B42BA855E0F0CA25AC4BD126813711A3AF4B14F22A78` |
| after-sticky-board-content-390x844-light.png | 44,887 | `7CCE7FC3937E559BC06B9BF1286DE5D24D76C306E59D8E6AFB4B4FEF04D8D024` |
| after-sticky-board-empty-390x844-light.png | 29,978 | `4CDB888CA3E1EE47A5F3B66CF9B3E8CB25AC1025775ED0DD7247C51547012D0A` |
| after-sticky-board-offline-pending-clear-390x844-light.png | 57,267 | `B032595C7B947D51210D185D319AE7B46CDD0A048AB0A6472FC5279915D44461` |
| after-sticky-board-conflict-390x844-light.png | 38,353 | `AEB811E6D7EC55383B2F382F7CB69BA1CAE3E57BDC6EC4A916D1653A63E9CB9A` |
| after-sticky-board-due-reminder-390x844-light.png | 38,311 | `13B28A6C415E5137BDA60745098420B62BFEF444485D181CE326D7C18CF3DE7E` |
| after-sticky-board-content-390x844-dark.png | 45,225 | `F319EF9A5D1133807C63FC27A9A7045D886E308B6A0E604C9D31F56B3DE96B43` |
| after-sticky-board-large-text-reduced-motion-390x844-light.png | 56,909 | `DA9E0B5B5B1BDB550FA8285DBBB38567A496285085AB6F32939B100DD23523B1` |

驱动与固定资源：

| 工件 | 字节 | SHA-256 |
| --- | ---: | --- |
| `sticky_capture_common.dart` | 14,557 | `D6B0F5B27D6CF7CD2BA284529BD74F041D52B85D2CB82E2C84A1A17B7FC1C85B` |
| `sticky_entry_inbox_before_test.dart` | 4,016 | `34C889A2EBAB0B09871CB93D16E4DFA2C4DD44FE96F08BB603F374210C8DA312` |
| `sticky_chat_before_test.dart` | 1,994 | `0D8EE8CD20C478E8F5A26CBBC563F58EADACA5AFF1240F856F98366B728E6231` |
| `sticky_entry_inbox_after_test.dart` | 5,871 | `A7DD316B1B262960C8B6B96D9857724D43DFFE8321C873DC04438C12A65BB5E9` |
| `sticky_chat_after_test.dart` | 3,539 | `456825C8FB71D676317C8584AA94A5304D190BC52C9D477D30139F2D32E547BC` |
| `sticky_board_after_test.dart` | 12,702 | `58037FD0819A0518AF59E87FFA036FCD6099E302D95B35DA8567533E5FDBF171` |
| `pubspec.lock`（Before/After 同锁） | — | `DCE07B47D3B19B718CA8A78EE3D5CD7E5F1FD339364535B2B515B0744FB18B92` |
| SimHei `C:\Windows\Fonts\simhei.ttf` | 9,745,792 | `9B1959DB3B3ABEB7EFDAEC26EDF7DFE871A6039DE8D614AF7248575207BE629E` |
| Flutter `materialicons-regular.otf` | 1,645,184 | `D9865B671A09D683D13A863089D8825E0F61A37696CE5D7D448BC8023AA62453` |

> `after-sticky-board-offline-pending-clear…png` 含本次运行的真实缓存时间戳
> （截图中的「离线缓存 …」），因此跨次重跑该 PNG 不保证逐字节相同；其余状态
> 使用固定合成时间，字体/主题/driver 不变时可复现。

## 7. 复现命令

环境：Flutter 3.50.0 / Dart 3.14.0，Windows widget harness；字体
`C:\Windows\Fonts\simhei.ttf`、Flutter 自带 `materialicons-regular.otf`。
`$EVID` = 本目录绝对路径，`$FLUTTER` = Flutter SDK 根目录。

### 7.1 Before（干净 baseline worktree）

```powershell
$ticket = 'C:\Users\hu888\Documents\deepseek-harness\default-workspace\superagent-state\work\phase-remaining-gaps-0f846251d53f'
$EVID = "$ticket\repo\apps\client_flutter\evidence\sticky-phase-nine"
cmd /c "subst X: ""$ticket\baseline-main"""
$dst = 'X:\apps\client_flutter\evidence\sticky-phase-nine'
New-Item -ItemType Directory -Force $dst | Out-Null
Copy-Item "$EVID\sticky_capture_common.dart","$EVID\sticky_entry_inbox_before_test.dart","$EVID\sticky_chat_before_test.dart" $dst

# 基线 tree 与 After HEAD 相同、pubspec.lock 相同；临时复制同一 package_config，
# 避免第二个 worktree 再拉依赖（也可改为 flutter pub get --offline）。
Copy-Item "$ticket\repo\apps\client_flutter\.dart_tool" 'X:\apps\client_flutter\.dart_tool' -Recurse -Force
Set-Location X:\apps\client_flutter

flutter test --no-pub --timeout=180s evidence/sticky-phase-nine/sticky_entry_inbox_before_test.dart `
  --dart-define=CAPTURE_DIR=$EVID `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT="$FLUTTER\bin\cache\artifacts\material_fonts\materialicons-regular.otf" `
  --reporter expanded

flutter test --no-pub --timeout=180s evidence/sticky-phase-nine/sticky_chat_before_test.dart `
  --dart-define=CAPTURE_DIR=$EVID `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT="$FLUTTER\bin\cache\artifacts\material_fonts\materialicons-regular.otf" `
  --reporter expanded

# 清理基线临时驱动、package_config、build，并移除 subst
Set-Location $ticket
Remove-Item 'X:\apps\client_flutter\evidence\sticky-phase-nine' -Recurse -Force
Remove-Item 'X:\apps\client_flutter\.dart_tool' -Recurse -Force
Remove-Item 'X:\apps\client_flutter\build' -Recurse -Force
cmd /c "subst X: /d"
```

### 7.2 After（当前含未提交 CR-12 改动的工作树）

```powershell
Set-Location "$ticket\repo\apps\client_flutter"
$icon = "$FLUTTER\bin\cache\artifacts\material_fonts\materialicons-regular.otf"

flutter test --no-pub --timeout=180s evidence/sticky-phase-nine/sticky_entry_inbox_after_test.dart `
  --dart-define=CAPTURE_DIR=$EVID --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=$icon --reporter expanded

flutter test --no-pub --timeout=180s evidence/sticky-phase-nine/sticky_chat_after_test.dart `
  --dart-define=CAPTURE_DIR=$EVID --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=$icon --reporter expanded

flutter test --no-pub --timeout=120s evidence/sticky-phase-nine/sticky_board_after_test.dart `
  --name "content state|empty state|offline cache with pending clear" `
  --dart-define=CAPTURE_DIR=$EVID --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=$icon --reporter expanded

flutter test --no-pub --timeout=120s evidence/sticky-phase-nine/sticky_board_after_test.dart `
  --plain-name "clear conflict pulls latest host board" `
  --dart-define=CAPTURE_DIR=$EVID --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=$icon --reporter expanded

flutter test --no-pub --timeout=120s evidence/sticky-phase-nine/sticky_board_after_test.dart `
  --name "due reminder page site|dark theme content|large text and reduced motion" `
  --dart-define=CAPTURE_DIR=$EVID --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=$icon --reporter expanded
```

## 8. 实际测试结果

| # | 命令（简写） | exit | 结果 | PNG |
| ---: | --- | ---: | --- | ---: |
| 1 | Before `sticky_entry_inbox_before_test.dart` | 0 | `+1: All tests passed!`（14 s） | 2 |
| 2 | Before `sticky_chat_before_test.dart` | 0 | `+1: All tests passed!`（24 s） | 1 |
| 3 | After `sticky_entry_inbox_after_test.dart` | 0 | `+1: All tests passed!`（10 s） | 2 |
| 4 | After `sticky_chat_after_test.dart` | 0 | `+1: All tests passed!`（34 s） | 1 |
| 5 | Board `content\|empty\|offline pending clear` | 0 | `+3: All tests passed!`（24 s） | 3 |
| 6 | Board `clear conflict` | 0 | `+1: All tests passed!`（26 s） | 1 |
| 7 | Board `due reminder\|dark\|large text` | 0 | `+3: All tests passed!`（30 s） | 3 |
|  | **合计** | **0** | **11 passed / 0 failed** | **13** |

说明：这是定向 capture 测试，不是全量套件；未跑 `flutter test` 全量，未改动
`lib/**`、`test/**`、`docs/**`，未 commit/push。Before/After 截图均在本次
捕获窗口内生成；After 运行期间工作树中的产品代码未再被本 worker 修改。

## 9. 诚实限制

1. **Headless Windows widget harness，不是真机/模拟器截图**。Flutter widget
   test 使用软件渲染和 simhei/MaterialIcons 字体；真实 Android 的字体栅格化、
   GPU 合成和系统栏可能带来像素差异，不能作为设备验收。
2. 仅覆盖 390×844 DPR1；深色只覆盖目标板内容，浅色/深色均未覆盖横屏、宽屏、
   375dp 小屏；大字号仅一帧 1.3x。未做 TalkBack/真机无障碍树检查。
3. 数据全部合成，**不连接真实宿主**；目标板的离线缓存/待同步/冲突均通过内存
   fake 网关与 `ClientPersistence` 驱动。不能作为真实网络、Keystore、系统通知、
   后台重试或 Android 生命周期的验收。
4. 到期提醒只是页面位点 + 明确 ack；截图没有、也不会暗示系统通知。
5. Before/After 因新类型无法同文件编译而使用两份驱动（见 §5）；已共享同一
   fixture/视口/主题/操作路径，但仍不是“同一二进制同一文件”的严格像素对照。
6. After 来自含未提交改动的工作树；Lead 提交后 SHA 需按 §2 更新。若产品代码
   或主题变化，须重摄并更新 §6。
7. 首页两帧均固定在页首 `scroll offset 0`（同一标题/AI 选择器锚点）；After 多
   一行入口，因此同一视口底部看到的是新增行，Before 看到的是「本片已接通」
   footer。这是新增内容造成的自然差异，不是不同滚动状态；After 入口行在页首
   视口内完整可见。收件箱 After 把新候选放在数组首位以便在首屏可见，旧三行
   数据相同。
8. `after-sticky-board-offline-pending-clear…png` 含运行时刻缓存时间戳，跨次
   重跑不保证逐字节一致；不同 Flutter 版本/字体也不保证字节一致。