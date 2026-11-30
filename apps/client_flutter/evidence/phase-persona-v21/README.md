# 人格框架 v2.1（阶段五）Before / After 真实应用证据

工单 `phase-persona-v21-ab47bcd44251`（W6 verify-evidence）。

## 0. 结论摘要

- 在同一 **390×844 逻辑像素 / DPR 1 / 浅色主题 / 文本缩放 1 / 同一组合成 fixture** 下，从 main 基线 `58bf0fd` 与工单候选树分别捕获了真实 Flutter 应用界面：Settings →「AI 运行配置」、人格区/回不回/人格卡 v2/主动消息/略过消息、本机小模型页、她的生活页、世界页与 3D 街区。截图均为生产 `WhaleChatApp` + `ClientRuntime` + 生产页面渲染，**不是 mockup、手绘图或生成图**。
- Before 6 张、After 10 张（含两张 After-only 状态补充图）。三组同场景 Before/After 对比（设置入口、AI 配置人格区、世界页）使用**同一份捕获驱动**（两侧驱动 SHA-256 相同）与同一导航/滚动锚点；Before 重拍后 5 张 PNG 哈希与首拍逐字节一致。
- 街景：`Street3DScreen` 的 3D 画面本身是 Android WebView，测试引擎无法渲染，因此用**注入 surface** 承载并明确标注「非 WebView 渲染」；覆盖在画面上的「她的状态」卡是生产 UI。After 的「状态同源」证据见 `after/street3d-her-status.png` / `after/street3d-her-away.png`。
- Android：基线 debug APK 构建成功（154.7 MiB，SHA-256 见 §6）并在 AVD `Flutter_API_36` 安装、冷启动；**宿主不可达时客户端仍能启动并渲染**（聊天页，顶栏「离线」）。After APK 与 AVD 安装冒烟见 §6，直连/离线路径由既有测试回归（§7）。
- 未做真机验收，未接真实商业模型；3D WebView 内画面与 Android 通知权限之后的流程未覆盖（详见 §10）。

## 1. 版本与环境

| 项 | Before | After |
|---|---|---|
| 代码版本 | `baseline-58bf0fd` 独立 worktree，detached HEAD = `58bf0fd91121f088cbccf3dd460dcd0f3fb3e2d8`（origin/main 基线） | 工单分支工作树：`agent/phase-persona-v21-ab47bcd44251`，HEAD = `58bf0fd91121f088cbccf3dd460dcd0f3fb3e2d8` **+ 本工单未提交集成改动**（56 个已跟踪文件 +3828/−300；关键文件哈希内联于 §5/§8，完整清单可由 §9 复跑命令本地生成）。最终提交由 Lead 统一完成；提交后 After commit 以 Lead 的提交记录为准，本 README 的截图/哈希对应 2026-11-30 09:2x 的工作树。 |
| Flutter | 3.50.0（framework revision `ab2912035e`） | 同左 |
| Dart | 3.14.0 | 同左 |
| 平台 | Windows 11（Flutter test widget 引擎） | 同左 |
| 中文字体 | SimHei `C:/Windows/Fonts/simhei.ttf`，SHA-256 `9B1959DB3B3ABEB7EFDAEC26EDF7DFE871A6039DE8D614AF7248575207BE629E` | 同左 |
| 图标字体 | Flutter MaterialIcons `materialicons-regular.otf`，SHA-256 `D9865B671A09D683D13A863089D8825E0F61A37696CE5D7D448BC8023AA62453` | 同左 |
| 客户端依赖锁 | `pubspec.lock` SHA-256 `DCE07B47D3B19B718CA8A78EE3D5CD7E5F1FD339364535B2B515B0744FB18B92`（基线树离线解析） | 同左（候选工作树 `pubspec.lock` 哈希与基线一致） |
| 捕获驱动 | `persona_v21_capture_test.dart` SHA-256 `E1CE98EDBA126B709461363E47CE5A9B207F96BAA7410E29E6B46FA0CDA20DB2`（Before/After 同一文件） | 同左 |

Before/After 两侧的截图驱动只依赖基线已存在的生产组件/夹具；新面板由 After-only 驱动 `after_panels_capture_test.dart` 与 `street3d_after_capture_test.dart` 补充。

## 2. 证据方法

- **真实应用渲染**：每张图都是生产 `WhaleChatApp(model: ClientRuntime)` 的 `RepaintBoundary.toImage()` 输出；经真实导航（shell 设置按钮、`open-ai-config-write`、AI 配置编辑页按钮）进入目标页面，或直接挂载生产页面（After-only 的 `LifeScreen`/`LocalModelSettingsScreen`/状态卡场景）并在同一主题下渲染。
- **固定视口与主题**：390×844 逻辑像素、DPR 1、`ThemeMode.light`、文本缩放 1；字体显式加载 SimHei 与 MaterialIcons（测试引擎无系统中文字体）。
- **同一合成 fixture**：owner `fixture-owner`、AI `fixture-ai`、profile `fixture-profile`；宿主传输层只应答显式列出的路由（`POST /api/v1/ai-profiles/register`、`GET /ai-profiles/fixture-profile/persona` 等），未知路由直接抛错，避免静默伪造。
- **同一导航与滚动锚点**：对比图由同一驱动按 key 滚动到同一锚点（如设置页「AI 运行配置」行、AI 配置「人格」帮助文本、世界页「3D 街区」标题），再把目标置于视口固定位置后截图。
- **Before/After 可比性**：共享驱动在基线树与候选树各跑一次；Before 图重拍哈希与首拍完全一致，证明除应用源码版本外没有任何变化。

街景专用说明：`Street3DScreen` 的 3D 画面运行在 Android WebView（`street3d_android_surface.dart`）中，widget 测试引擎无法承载。因此驱动注入一个**仅绘制占位背景并遵守真实页面协议**（hello/ready）的 fake surface，画面底部明确印有「3D 街区画面（测试注入 surface，非 WebView 渲染）」；覆盖其上的状态卡、banner、标题栏均为生产 UI。

## 3. Before / After 同场景对比

| # | 场景 | Before（`58bf0fd`） | After（工单工作树） | 观察到的差异 |
|---|---|---|---|---|
| 1 | 设置页顶部（未滚动） | ![Before settings top](before/settings-top.png) | ![After settings top](after/settings-top.png) | 无差异（新入口在更下方，见 #2） |
| 2 | 设置页「AI 运行配置」入口区域（锚点 `open-ai-config-write`） | ![Before settings AI entry](before/settings-ai-entry.png) | ![After settings AI entry](after/settings-ai-entry.png) | After 在「AI 运行配置」下方新增 **「本机小模型」** 入口（`open-local-model`），文案说明默认 flash / 可切换本机 OpenAI 兼容模型 |
| 3 | AI 配置页「人格」区域（锚点 `help-persona`） | ![Before AI config persona](before/ai-config-persona.png) | ![After AI config persona](after/ai-config-persona.png) | After 在同一人格表单下方新增 **「人格卡 v2 · fixture-profile」**：显示「已读取人格卡：v2 示例 5 段 · 爱好 1 项」与读取/导入/JSON 操作；Before 无该区域 |
| 4 | 世界页顶部 | ![Before world top](before/world-top.png) | ![After world top](after/world-top.png) | 无差异 |
| 5 | 世界页「3D 街区」入口（锚点「3D 街区」标题） | ![Before world street entry](before/world-street-entry.png) | ![After world street entry](after/world-street-entry.png) | 无差异（街景差异在进入街区页之后） |
| 6 | 3D 街区页（同一注入 surface 背景、同一 fixture） | ![Before street3d](before/street3d.png) | ![After street3d](after/street3d.png) | After 顶部新增生产 UI「她的状态」卡（`street3d-her-status`）。该共享驱动的 fixture 不含 v2.1 的 `label/status` 字段（基线 `WorldPresenceRecord` 没有这些字段），因此卡上只显示「示例 AI / 在 示例 AI」；带状态文案的证据见 #7/#8 |

### 3.1 街景「状态同源」专项（After-only，同一生产页面 + 带 label/status 的 presence）

| 状态 | 截图 | 说明 |
|---|---|---|
| 忙碌/在家看书 | ![After her status](after/street3d-her-status.png) | presence `{label: "在家看书", status: "busy"}` → 状态卡「示例 AI · 在家看书 · 在 我的别墅」；与宿主 presence 同源，客户端不编造地点 |
| 离线 | ![After her away](after/street3d-her-away.png) | presence `offline` → 显示「离开」，不编造位置 |

## 4. After 新增界面（仅 After 可拍）

| 场景 | 截图 | 关键内容 |
|---|---|---|
| 本机小模型设置页（设置 → 本机小模型，`open-local-model`） | ![local model](after/local-model-settings.png) | 当前后端 local、模型 `qwen2.5-0.6b`、脱敏端点 `127.0.0.1:11434/v1`、切换/更换/卸载入口与「未内置推理运行时」限制说明 |
| 回不回卡（AI 配置页，`reply-policy-card`，读取后） | ![reply policy](after/ai-config-reply-policy.png) | 当前策略「她自己判断 · 版本 1」、上次回复以来略过 2 条、「每句都回」开关、「连续被略过后强制回复」开关、「查看她略过的消息」按钮 |
| 她略过的消息（`SkippedMessagesScreen`） | ![skipped messages](after/skipped-messages.png) | 1 条合成略过记录：时间/来源/会话/理由/当时策略；「清除全部略过记录」 |
| 人格卡 v2 编辑区（`persona-v2-card`，已读取） | ![persona v2](after/ai-config-persona-v2.png) | 已读取 v2 摘要（示例 5 段 · 爱好 1 项）、读取/导入/查看 JSON、示例对话编辑列表 |
| 主动消息卡（`owner-model-proactive-card`，读取后） | ![proactive](after/ai-config-proactive.png) | 授权状态、B3 预算/L3、静默窗、偏移、「最近变更：她自己 · 时间 · 理由：她把间隔改成了 180 分钟」 |
| 主动消息历史/一键改回区域 | ![proactive history](after/ai-config-proactive-history.png) | 历史版本（版本/来源/时间/理由）与回滚入口 |
| 她的生活页（AI 配置页「她的生活」按钮，`open-ai-life`） | ![life now](after/ai-life-now.png) | 此刻（在线/街区/看书/心情 平静/精力 66）、今日日程、今天的小事、爱好进度、跟你有关的跟进 |
| 她的生活 — 今日日程/小事/爱好/跟进 | ![life plan](after/ai-life-plan.png) | 日程条目与「现在」标记、小事清单、爱好进度、跟进事项 |
| 街景状态卡（忙碌/在家看书） | ![street her status](after/street3d-her-status.png) | 见 3.1 |
| 街景状态卡（离线=离开） | ![street her away](after/street3d-her-away.png) | 见 3.1 |

## 5. 证据文件哈希

全部证据 PNG 的 SHA-256：

| 文件 | SHA-256 |
|---|---|
| `before/settings-top.png` | `629B5BCB6F2C8A0F5AF6979ED0DC81427A634391C0745C6D2B99A812D13A4037` |
| `before/settings-ai-entry.png` | `1207B97CC7B1BAF907452931277F119456367AC35D03078F1C38E8D4954C2545` |
| `before/ai-config-persona.png` | `73CC7C7BF52F000C7D67199E4023AF2AEDED93C05DB47493D63BF8BD6E449F27` |
| `before/world-top.png` | `CA1CE2951715A92F625146B31DD15D3DEA6506A6DCCC73ACBECE97BF95C72A4A` |
| `before/world-street-entry.png` | `1A9FDB9AEB46364B60647786BDC603CDA288B76828BFA883472CDD61BA6E5F61` |
| `before/street3d.png` | `760443E1B71FAB0252F793CD755A93D10C2661DD8EE02BA48725E58E3F8FDAC5` |
| `after/settings-top.png` | `629B5BCB6F2C8A0F5AF6979ED0DC81427A634391C0745C6D2B99A812D13A4037` |
| `after/settings-ai-entry.png` | `989638636C52F02139E69142E180AA8D2477DC4BDBA5BBCC362184D6D0CB6C78` |
| `after/ai-config-persona.png` | `F2B5C2EBCF6D8DAE93D2EE80EBDB0BE9265EF3C227D22BB9C1B9AAAA2BF7002D` |
| `after/world-top.png` | `CA1CE2951715A92F625146B31DD15D3DEA6506A6DCCC73ACBECE97BF95C72A4A` |
| `after/world-street-entry.png` | `1A9FDB9AEB46364B60647786BDC603CDA288B76828BFA883472CDD61BA6E5F61` |
| `after/street3d.png` | `0871C9A8B0939CAE85CAFBC6BE2A09DB2EA553F71EB3476295CF587E1BEFC6F4` |
| `after/street3d-her-status.png` | `5F9166656BECB20B8B6222C799198F0EF2CAC02A1C48D38A47274512579EB167` |
| `after/street3d-her-away.png` | `CA2E024608B965CAAD5A8F2BE33286E210BFF0A6CDC32CE3B53F608B0BD21A74` |
| `after/local-model-settings.png` | `CB33E9B35D4B04BA17F7A8FEF8662C951CC1D886CDCB95597A4E32A80D7CCFF9` |
| `after/ai-config-reply-policy.png` | `EBDFEC3E021B8DC29409F33E729255BA1F4A06E695847EBC171E815BE59330A2` |
| `after/skipped-messages.png` | `557FFA805AA152E7CE3423CFB2FE185EF151954FC204F792219F77DA5A7A8AD1` |
| `after/ai-config-persona-v2.png` | `E57070034FEB3EB5A7CBC01D8A8A87E54B1FFF16C8F0D0E271F18A77F3E2419C` |
| `after/ai-config-proactive.png` | `0CF5D65AA68608EBD398CB87BF8CDA32F71BE803AB3DD5697E3517FA9ACC465B` |
| `after/ai-config-proactive-history.png` | `E1C9A3A63E031842D7691FAFD7BD62FBBC4DB99681E107C4E098525951D92DD2` |
| `after/ai-life-now.png` | `58655152D436A5E1630242686391B55FAC77C3AA6F1A12644D685C22F72AE252` |
| `after/ai-life-plan.png` | `17715E6416E9D9A2B981D211183A615F3D04F7083C6C3025B698FC170462B043` |
| `android-baseline/baseline-offline-launch.png` | `9DA0EAB3F835D1CEB27F3CBF6823720EC72D1F2A9F36557631B3FA262C5001AD` |
| `android-baseline/baseline-offline-onboarding.png` | `A16E0B4B60AEE05AD1A1AC85EC706F6D045F65F9E6BD32F6AAF6262E4C4C4AFA` |
| `android-after/after-offline-launch.png` | `79D473A52405D91456A1C39262214E38E9F068AF08BE5BA0E7CC517E23CF3967` |
| 基线 APK（`baseline-58bf0fd/.../app-debug.apk`） | `FC23CC48AFB6D519B7ECAE9F63BDADF3E538628612CE4D022F33F81747BE5440` |
| After APK（`after-build/.../app-debug.apk`，本地构建、不提交） | `1B7D7B3ECC0EECAE4CDC122FEEA4A4853F9D749EE24DDC2CA8CA8A571A5B0661` |
| 捕获驱动 `persona_v21_capture_test.dart`（Before/After 共用） | `E1CE98EDBA126B709461363E47CE5A9B207F96BAA7410E29E6B46FA0CDA20DB2` |
| 捕获驱动 `street3d_capture_test.dart`（Before/After 共用） | `0B8DDEFCF0080CCA1F5D0887EEA23D36D404CEF6BF2A3B18C313F93F3CB6BD6A` |
| 捕获驱动 `after_panels_capture_test.dart`（After-only） | `EDB5C8A0170D8322F8328A03E25C034FFE14D0D90177A77DBB7D7E15011F4E88` |
| 捕获驱动 `street3d_after_capture_test.dart`（After-only） | `218CD94BFB6AFF5B883844DB5D1115F447E128417319F6558E53B93EB4734036` |
| 修复的旧 fixture `owner_reply_preferences_fixture.dart` | `{{WALLET_KEY_hip2vhan}}` |
| 修复的旧 fixture `owner_rule_greeting_fixture.dart` | `{{WALLET_KEY_gpc2sx52}}` |

## 6. Android debug APK 与安卓独立运行

### 6.1 基线（Before）APK

| 项 | 值 |
|---|---|
| 命令 | `flutter pub get --offline`，随后 `flutter build apk --debug --no-pub`（`GRADLE_OPTS=-Dorg.gradle.daemon=false`） |
| 工作树 | `baseline-58bf0fd\apps\client_flutter` |
| 产物 | `baseline-58bf0fd\apps\client_flutter\build\app\outputs\flutter-apk\app-debug.apk` |
| SHA-256 | `FC23CC48AFB6D519B7ECAE9F63BDADF3E538628612CE4D022F33F81747BE5440` |
| 大小 | 162,244,663 字节（约 154.7 MiB） |
| applicationId | `com.jingyu.client_flutter` |
| 构建耗时 | 884.9 s（首次构建，Gradle 依赖全部命中本地缓存，无外网下载） |

注：首次尝试不带 `--no-pub` 的 `flutter build apk --debug` 在隐式的联网 `pub get` 阶段长时间无输出，已改为先离线 `pub get` 再 `--no-pub` 构建。基线调试构建**成功**。

### 6.2 After APK

| 项 | 值 |
|---|---|
| 构建方式 | 将工作树（不含 `.git`/`build`/`.dart_tool`）复制到 `<工单目录>/after-build`，先 `flutter pub get --offline`，再 `flutter build apk --debug --no-pub`。复制后逐文件比对：client lib 166 个 `.dart`、packages 100 个 `.dart` 与 repo 当前工作树 **全部一致（0 差异）**，产物可代表候选树。 |
| 产物 | `after-build\apps\client_flutter\build\app\outputs\flutter-apk\app-debug.apk` |
| SHA-256 | `1B7D7B3ECC0EECAE4CDC122FEEA4A4853F9D749EE24DDC2CA8CA8A571A5B0661` |
| 大小 | 162,458,551 字节（约 154.9 MiB） |
| 构建耗时 | 1129.3 s，exit 0 |
| applicationId | `com.jingyu.client_flutter` |

> 产物位于工单目录的本地构建快照 `after-build/`（不在 `repo/` 内、不提交）；可用 §9 的命令从同一工作树重建。

### 6.3 AVD 安装与离线启动冒烟

- 设备：Android Emulator `Flutter_API_36`，Android 16 / API 36（`sdk_gphone64_x86_64`），1080×2400 物理像素 / 420 dpi（逻辑 411×914）。
- **After APK**：`adb install -r app-debug.apk` → `Success`；`adb shell pm clear` 后冷启动，应用进程存活、窗口聚焦。截图 [after-offline-launch.png](android-after/after-offline-launch.png)（1080×2400，SHA-256 `79D473A52405D91456A1C39262214E38E9F068AF08BE5BA0E7CC517E23CF3967`）显示 **「初次设置 · 1/3 连接你的宿主」**：宿主不可达、无本机会话时客户端仍可启动并正常渲染接入页。对应 logcat 已在本地采集（不提交）。
- **Before APK（同条件对照）**：同样 `pm clear` 后冷启动，截图 [baseline-offline-onboarding.png](android-baseline/baseline-offline-onboarding.png)（SHA-256 `A16E0B4B60AEE05AD1A1AC85EC706F6D045F65F9E6BD32F6AAF6262E4C4C4AFA`），同样显示「初次设置 · 1/3 连接你的宿主」。基线另一张 [baseline-offline-launch.png](android-baseline/baseline-offline-launch.png)（SHA-256 `9DA0EAB3F835D1CEB27F3CBF6823720EC72D1F2A9F36557631B3FA262C5001AD`）是该 AVD 已有本机快照时的离线启动：聊天页顶栏显示「离线」，底部导航可用。两份 logcat 已在本地采集（不提交）。
- **结论：宿主不可达时 Android 客户端（Before/After）均可启动并正常渲染，不依赖宿主在线。**
- 限制（如实记录）：该 AVD 在 `-no-window` + swiftshader 软件渲染下非常慢，debug APK 首帧约 60–90 s，期间出现过 System UI / Pixel Launcher 的 ANR 弹窗（与应用无关，应用进程本身正常）；首次启动会弹出系统通知权限对话框，已点允许后截图。未做真机验收。

### 6.4 直连 AI 私聊 / 离线缓存路径回归（既有测试）

以下既有用例在本次检查中运行并通过（均为客户端离线/直连契约相关）：

- `test/runtime_offline_boot_test.dart`（离线启动与缓存会话列表）
- `test/android_private_ai_adapters_test.dart`（直连 provider 出口、端点/密钥校验、超时/取消）
- `test/android_private_ai_chat_controller_test.dart`（本机记录、待同步、5 轮历史、离线/在线切换）
- `test/android_private_ai_screen_test.dart`（离线直接发送、待同步状态、同步 opt-in、密钥遮蔽）
- `test/android_private_chat_sync_api_test.dart`（同步上行/下行契约）
- `test/android_private_ai_persona_v2_test.dart`（本次新增：直连 v2 人格段与旧版逐字节兼容）
- `test/owner_ai_readiness_api_test.dart`、`test/persona_v2_readiness_history_test.dart`（人格读取/历史，含 v2）
- `test/street3d_life_test.dart`（街景 presence 生活字段与「离开」语义）

（以上均为首轮 client `flutter test` 全量中的用例；最终结果与失败项见 §7.2。）

## 7. 全局检查（`tool/run_phase_checks.ps1`）

主运行：2026-11-30 09:20 起（本地日志目录 `apps/client_flutter/evidence/phase-persona-v21/checks/run-20261130-092028/`）；修复后定向/全量复跑本地日志在 `checks/rerun-after-fixes/`。**原始检查日志由本机生成、不随证据提交**；复跑命令见 §9。

| 步骤 | 结果 |
|---|---|
| packages/jingyu_core：pub get / `dart analyze --fatal-infos` / `dart test` | PASS / PASS / PASS |
| packages/jingyu_protocol：同上 | PASS / PASS / PASS |
| packages/jingyu_host_kit：同上 | PASS / PASS / PASS |
| packages/jingyu_client_kit：同上 | PASS / PASS / PASS |
| packages/jingyu_plugin_runtime：同上 | PASS / PASS / PASS |
| apps/host：pub get / `dart analyze --fatal-infos` / `dart test` | PASS / PASS / **首轮 FAIL（2 失败 / 1936 通过、17 跳过）→ 两项修复后定向 17/17 通过 → 全量最终重跑 1922 通过 / 17 跳过 / 0 失败（14:43，exit 0）**，见 §7.1 |
| apps/client_flutter：`flutter pub get --offline` / `flutter analyze` / `flutter test` | PASS / PASS（191.5s，No issues found） / **首轮 FAIL（16 失败 / 1192+ 通过、1 跳过，1492.5s）**，见 §7.2 |

### 7.1 apps/host 失败项（首轮）与修复复核

1. `test/social_level_test.dart:262` pre-603 升级用例：`Expected: <602> Actual: <613>`。原因：该用例把 `personaMigrations` 全量拼入“pre-603”迁移列表，本阶段新增的 Migration 613 也被应用；生产迁移仍按 id 顺序（603 先于 613），属**测试期望过时**。已由 Lead 修最小断言（过滤 migration id < 603）。
2. `test/phase_one_memory_proactive_e2e_test.dart:405`：`expect(await proactive.poll(), 1, reason: 'one proactive message sent')` → Actual 0（真实回归：无计划/无跟进时应回退基础提示继续发）。已由 W3 修复。
3. **W6 独立复核**：`dart test test/phase_one_memory_proactive_e2e_test.dart test/social_level_test.dart` → **17/17 通过**（`AFFECTED_EXIT=0`，e2e 输出 `proactive=sent1,deduped,quietDeferred,stopped,noRevive`）。
4. **`apps/host` 全量最终重跑（W6 独立执行，单独运行避免资源竞争）**：`dart test` → **1922 通过 / 17 跳过 / 0 失败，`HOST_FULL_FINAL_EXIT=0`，14:43**（日志本地 `checks/rerun-after-fixes/apps-host-full-final.log`）。**apps/host 全量判定通过。**

### 7.2 apps/client_flutter 失败项（首轮）与处理

首轮 `flutter test`：1192+ 通过、1 跳过、**16 失败**（1492.5s）。分类：

1. **15 条为新功能导致的旧 fixture 期望过时（已按 Lead 授权修复）**：`owner_rule_greeting_ui_test.dart`（13 条）与 `owner_reply_preferences_ui_test.dart`（2 条）的 fake connection 断言“打开 AI 配置页只发生 `POST /register`”，但本阶段人格卡 v2 卡在页面打开时自动 `GET /api/v1/ai-profiles/<profile>/persona`，实际调用为 `[POST register, GET persona]`。修复方式：仅在这两个 support fixture 中把该共享读取归入 `sharedReads` 允许列表（返回旧版 p0/p1/p2 假人格卡），**未改任何断言语义/断言对象**。修复后两文件定向重跑 **26/26 通过**（`checks/rerun-after-fixes/client-fixture-fix.log`）。
2. **1 条为基线既存失败，非本工单引入**：`message_favorite_action_test.dart "same-frame departure to Settings prevents a stale write"`（`Expected: empty, Actual: [(a,msg)]`）。在**基线树 `58bf0fd`** 上单跑该文件同样失败（9 通过/1 失败，同名用例），候选树稳定复现（W4 侧同用例 3/3 稳定失败，均非负载 flake）→ 判定为既有 shell 行为缺陷/既有失败，与本次集成无关；未在本工单修复、如实记录，不计为通过。只读定位（W4 提供）：Settings 是 shell 内布尔切换而非 Navigator 路由，`ChatPane` 仅被 `Offstage` 包住仍 active，切换设置时 `_favoriteViewRevision` 未递增，使同帧离开后 `favoriteViewIsCurrent()` 仍为 true；最小修复涉及 `chat_pane`/`shell_app` 的 revision 递增，属 shell 范围（已报 Lead 决定 owner）。
3. 其余 1192+ 通过项（含 §6.4 的离线/直连/同步契约用例）保留首轮结论；未再重跑 client 全量（按 Lead 要求避免与 host 全量并发，时间不足时以定向复跑为准）。

### 7.3 结论

- 各 package 的 `dart analyze --fatal-infos` 与 `dart test`：**全部 PASS**；`apps/host` 全量最终重跑 **1922 通过 / 17 跳过 / 0 失败**。
- 客户端：`flutter analyze` **No issues**；首轮 `flutter test` 1192+ 通过、16 失败 = **15 条新功能导致的旧 fixture 期望维护（已修，定向 26/26 通过）** + **1 条基线 `58bf0fd` 上同样稳定失败的既存问题（未在本工单修复）**。
- **不把本轮全仓检查表述为“全绿”**：client 全量仍有 1 条基线既存失败（非本工单引入）；且按 Lead 要求未与 host 全量并发，client 全量未在修复后再跑一遍（15 条修复项已定向复跑通过，其余 1192+ 通过项保留首轮结论）。

```powershell
pwsh -File tool/run_phase_checks.ps1 -RepoDir <仓库绝对路径>
```

日志与汇总在 `apps/client_flutter/evidence/phase-persona-v21/checks/run-<时间戳>/`。

## 8. Android 直连人格 v2 接入（W6 可选改动）

- 目标：Android 直连私聊的 system 人格段在人格卡含 `v2.voice` 时使用共享 `PersonaPromptAssembler` 拼装（示例对话/说话习惯/绝不要说的话），不含 v2 时与旧版逐字节一致；直连保持「每句都回」，不接预判，不改离线/待同步/5 轮历史语义。
- 改动文件：`apps/client_flutter/lib/app/android_private_ai_route.dart`（`_loadProfile` + 新公开的 `privateAiPersonaPrompt(layers, v2)`）；新增测试 `apps/client_flutter/test/android_private_ai_persona_v2_test.dart`。未改 `owner_ai_readiness_api.dart`（W4 负责的共享解析器，提供 `OwnerPersonaCard.v2`）、未改 controller/持久化/离线语义。
- 行为：`card.v2?.voice == null` → 原三行文本（P0/P1/P2）逐字节不变；`voice != null` → 中性 engineRules + p0/p1/p2 + habits/avoid + 示例对话，`reply` 固定 `always`，不携带 life/proactive。
- 测试：新增 4 个用例通过；回归 `android_private_ai_adapters_test`、`android_private_ai_chat_controller_test`、`android_private_ai_screen_test`、`owner_ai_readiness_api_test`、`persona_v2_readiness_history_test` 通过；定向 `flutter analyze` 无问题。
- 文件 SHA-256：`lib/app/android_private_ai_route.dart` = `07FF77BD53CECBFC8C4F3FE609AA7E117D8E1DEF1ED2D6E95E2FC90EDC1B4D07`；`test/android_private_ai_persona_v2_test.dart` = `16E6836554E429B0256EBAB390D4ECA5053C23B52F6FEC9C9446A43BCC02FDE0`。

## 9. 复现命令

```powershell
# 字体（两侧相同）
$cjk = 'C:/Windows/Fonts/simhei.ttf'
$icons = '<flutter-sdk>/bin/cache/artifacts/material_fonts/materialicons-regular.otf'

# Before（基线树；驱动与候选树同一文件，SHA-256 见 §1/§5）
pwsh -File tool/capture_persona_v21.ps1 `
  -AppDir <工单目录>/baseline-58bf0fd/apps/client_flutter `
  -Phase before -OutDir <工单目录>/repo/apps/client_flutter/evidence/phase-persona-v21

# After（候选树；同一命令换 AppDir/Phase）
pwsh -File tool/capture_persona_v21.ps1 `
  -AppDir <工单目录>/repo/apps/client_flutter `
  -Phase after -OutDir <工单目录>/repo/apps/client_flutter/evidence/phase-persona-v21

# 街景 Before/After（同一共享驱动）
flutter test --no-pub evidence/phase-persona-v21/street3d_capture_test.dart `
  --dart-define=CAPTURE_DIR=<绝对输出目录> --dart-define=CAPTURE_PHASE=before `
  --dart-define=CAPTURE_CJK_FONT=$cjk --dart-define=CAPTURE_ICON_FONT=$icons

# After 新面板（仅 After 树）
flutter test --no-pub evidence/phase-persona-v21/after_panels_capture_test.dart `
  --dart-define=CAPTURE_DIR=<绝对输出目录> `
  --dart-define=CAPTURE_CJK_FONT=$cjk --dart-define=CAPTURE_ICON_FONT=$icons

# After 街景状态补充
flutter test --no-pub evidence/phase-persona-v21/street3d_after_capture_test.dart `
  --dart-define=CAPTURE_DIR=<绝对输出目录> `
  --dart-define=CAPTURE_CJK_FONT=$cjk --dart-define=CAPTURE_ICON_FONT=$icons

# Android debug APK（Before/After 同法，先离线 pub get 再 --no-pub）
flutter pub get --offline
flutter build apk --debug --no-pub

# 全局检查
pwsh -File tool/run_phase_checks.ps1 -RepoDir <仓库绝对路径>

# 修复后定向复跑（W6 独立复核；原始日志本地生成、不提交）
cd apps/host
dart test test/phase_one_memory_proactive_e2e_test.dart test/social_level_test.dart
dart test                                  # 全量最终判定
cd ../client_flutter
flutter test --no-pub test/owner_reply_preferences_ui_test.dart test/owner_rule_greeting_ui_test.dart

# 基线既存失败复现（Before/After 均失败，非本工单引入）
flutter test --no-pub test/message_favorite_action_test.dart `
  --plain-name "same-frame departure to Settings prevents a stale write"
```

## 10. 未覆盖项与限制（如实）

1. **不是真机验收**：所有 After UI 图来自 Windows 上的 Flutter widget harness（真实应用组件 + 生产导航）；AVD 冒烟只覆盖基线 debug APK 的安装/冷启动/离线启动，未做真机、不同厂商 ROM、状态栏/系统手势适配验收。
2. **3D 画面非真实 WebView 渲染**：街景对比图与状态卡的 3D 背景是测试注入 surface 的占位背景（明确标注），3D 场景内容、帧率、真机 WebView/WebGL 兼容性未在本证据中验收。
3. **未接真实商业模型**：fixture transport 只返回合成数据；未调用真实模型、未验证真实回复质量、预算/用量与真实宿主行为。
4. **AVD 性能限制**：headless + swiftshader 下系统 UI 偶发 ANR、debug 首帧 60–90 s；已如实保留离线启动截图与 logcat，但未覆盖通知权限之后的流程。
5. **After 版本标识**：After 证据对应 Lead 统一提交前的工作树（HEAD `58bf0fd` + 未提交集成改动）；提交后请以 Lead 的 commit 为准。
6. 图片仅为界面事实记录；未做人工像素级 diff 评分或可访问性/对比度评估。
7. **基线既存失败**：`message_favorite_action_test.dart "same-frame departure to Settings prevents a stale write"` 在基线 `58bf0fd` 同样稳定失败（见 §7.2），属既有 shell 行为问题，**未在本工单修复**；因此不把 client 全量表述为全绿。

（文档生成日期：2026-11-30；W6 verify-evidence。）
