# R3/G2 · 官方 Web 全屏、会话定位、一键返回与 AI 名展示

- 工单：`8ef03d5460e4ea15ce1debebf6c66f3b`（R3 G2；前置 G0 #421、G1 #436/#437 已合并；B1 契约已在 main）
- 基线：`main@5ae86114f091283497fe11dd637b5966e790523c`（本地基线树与 main 在 `apps/client_flutter` 范围内逐 blob 一致，仅本目录新增/改动）
- 修订：本 PR head（两个提交：G2-1 容器/契约/状态机，G2-2 入口/壳层/证据）
- 范围：公开仓库交付真实 Android WebView 容器、Flutter 全屏壳、会话定位与就绪状态机、独立「本机 Agent」入口；私有 DSH 驱动与官方客户端受信扩展经接口注入（GPT大人 2026-12-17 复核口径，trigger `c609f829`）
- 独立评审：两轮只读评审共提出 16 项问题（2 个阻断、8 个主要，其余为次要/措辞），全部在本 PR 内修复并补测。

## 1. 生产改动

### G2-1 容器、受信桥契约与会话定位状态机

| 文件 | 职责 |
|---|---|
| `android/.../official/OfficialWebRules.kt` | 纯 JVM 规则：仅回环 http(s)、精确同源、拒绝凭据/外链/自定义 scheme、redact 只留 origin、桥接来源与主框架门禁、返回探测脚本、按源 cookie 名解析与过期头、清存储结构化结果、清库脚本的括号/`catch` 配对守卫；不写死端口。 |
| `android/.../official/OfficialWebPlatformView.kt` | `jingyu/official_web_view` 平台视图 + `jingyu/official_web_view_<id>` 通道；**桥优先 `WebViewCompat.addWebMessageListener`**（load 后按允许源注册三通道，仅 `isMainFrame == true` 且 `sourceOrigin` 同源才转发；不支持时回退 `addJavascriptInterface` + 主框架同源校验，限制见注释）；同源导航阻断并回报；主框架错误/`HTTP ≥400` → `pageFailed`；renderer 丢失 → 丢弃并回报；`handleSystemBack` 先 IME 再页面 `handleBack()` 再 `unhandled`（1.2s 兜底）；**清存储只按官方源**：有同源文档时一律在页面内清 `localStorage/sessionStorage`（另 best-effort 清 Cache Storage、注销 service worker）并要求确认——`WebStorage.deleteOrigin` 只在**没有**同源文档时使用（API 33+），因为对运行中的 renderer 删除其源会杀掉 renderer；低版本清本 WebView + 按源过期 cookie；绝不调用 `deleteAllData()`/`removeAllCookies`；关键失败 `clear_storage_failed`；全程无 URL/token/页面内容日志。 |
| `lib/features/official_agent/official_web_models.dart` | `OfficialUiExpectation`/`OfficialUiObservation`（B1 `SessionReceipt` 形状的 sessionId/sessionGeneration/expectedBoundary；requestId/pageGeneration 代次；运行代次）、就绪裁决（ready/pending/mismatch/stale）、`OfficialUiUrl`（动态端口根页、去 token、redact）、桥接消息解码。 |
| `lib/features/official_agent/official_web_surface.dart` | WebView 边界与事件、返回分层结果、`clearStorage()` 的两阶段语义（`Future<bool>`：true=平台缺同源文档需文档内再清）。 |
| `lib/features/official_agent/official_web_scripts.dart` | 只读/只调用 open 钩子的脚本：页面上下文、能力探测、状态探测、`openSession(id, requestId)`、`__dshAppOpen({session})`、去 token、返回探测、只读监听；扩展返回的状态必须自带与调用时一致的 requestId/pageGeneration，缺失/错型/迟到一律丢弃；openResult 带 pageGeneration；无任何输入模拟、点击、提交、storage 写入或网络调用。 |
| `lib/features/official_agent/official_web_controller.dart` | 状态机：开→加载→定位→就绪/重试/失败/返回/重进/关闭；`openSession` 优先、仅确认不可用才走 Go 桥（一次 hop，回调绑定 attempt）；就绪后**先 refresh 运行态复核**（running + 账号 + `activeGeneration` 严格一致，activeGeneration 为 null 即视为引擎不可用）才揭遮罩；stale 回调忽略；身份/换代/停服变化**先同步发遮罩态再异步释放**（旧会话不会在拆解期间继续可见可用）；关闭等待在途拆解完成再停服，且不会被迟到的续体覆盖；清存储失败 → 不 load、停在失败页，重试先再清；平台无法预清（API<33 无同源文档或跨 surface 脏标记）→ load → 首帧同源后 clear + reload 一次 → 才定位/揭遮罩；返回只 pause 不 dispose；重进 pin 上次就绪证据且不重载；renderer 丢失无条件丢弃并重建；错误文案固定安全字符串。 |
| `lib/features/official_agent/official_web_android_view.dart` | 平台视图 Dart 侧（事件/方法映射；`clearStorage()` 返回 needsDocumentClear，PlatformException 原样抛出）。 |
| `MainActivity.kt` | 仅注册 `OfficialWebViewPlugin()`。 |

### G2-2 入口、全屏壳、一键返回与证据

| 文件 | 职责 |
|---|---|
| `lib/features/official_agent/official_web_entry.dart` | 独立「本机 Agent」入口宿主：开关/自动覆盖（只响应本次主动开启，且只认 `phase == running`+账号+`activeGeneration`）、返回后运行中/任务计数/进入/关闭、关闭确认（未完成任务数量，默认保存进度并停止，可取消任务）、停止超时如实显示并可重试、失败/中断且开关为关时「重试」会真正重新开启（新代次），其余只重读状态；错误文本脱敏（去 URL/token/Bearer/长 hex 与 Base64 串，不足成句回落固定文案）；绑定占位（账号/当前选中 AI，`authGeneration=0`，留 G3a 注入点）。 |
| `lib/features/official_agent/official_web_screen.dart` | 全屏壳：始终可见顶栏（固定一键「返回鲸言」+ 绑定 AI 名 + **按引擎状态显示「Agent 运行中」/「Agent 未运行」**）、遮罩（阶段文案）、重试页、失败页（区分引擎是否运行）、横竖屏/键盘/减少动效。 |
| `lib/features/settings/settings_screen.dart` | 新增独立「本机 Agent」分区（不改既有插件「Agent 能力」；仅在接入入口宿主时渲染）。 |
| `lib/app/shell_app.dart` | 覆盖层为壳层根 Stack 顶层（返回后 Offstage 保留 WebView 与草稿，重进显示，关闭移除）；系统返回优先交覆盖层。 |
| `assets/testing/official_web_fixture.html` + `pubspec.yaml` | 仅供真实 WebView 集成/证据使用的本地测试样例页（明确标注不是官方 DSH 页面；每条事件记录当前 location 是否仍带 token 与 path）。 |
| `integration_test/official_web_webview_test.dart`、`official_web_evidence_test.dart` | 真实 Android WebView 集成测试与设备证据走查。 |

## 2. 验收对照

| 验收项 | 实现 | 验证 |
|---|---|---|
| baseUrl 根页、不写死端口、认证后干净根页 | `OfficialUiUrl.launchUri`（动态端口、`path='/'`、只带当次 token）；落地后 `cleanUrlScript` 去掉 token | models 单测；集成测试：`tokenSeen=true`、`htmlLoads=1`，且定位后的每条页面事件 `tokenNow=false`、`path=/` |
| 同源主框架、外链/凭据/自定义 scheme 阻断、认证材料不进日志/通知/外链 | `OfficialWebRules` + `shouldOverrideUrlLoading`；代码中无 URL/token 日志 | JVM `OfficialWebRulesTest` 21 项 |
| 桥只在主框架/允许源生效 | 首选 `WebMessageListener`（`isMainFrame` + `sourceOrigin`）；回退路径限制见第 5 节 | JVM 门禁用例；集成：扩展路径 `goBridgeOpens=0` |
| `openSession(id)` 优先、Go 桥兜底、同一请求只走一条路径 | 能力探测后二选一；主扩展已执行但超时 → 重试页，不双路径 | controller 单测；集成：扩展路径 `goBridgeOpens=0`，Go 桥用例 `trustedExtensionOpens=0` |
| 就绪校验后揭遮罩（目标 ID/工作区/首屏历史/历史边界 + 运行态新鲜复核） | `evaluateOfficialUiReadiness` + controller `refresh` 后再复核 running/账号/activeGeneration | models/controller 单测；集成：遮罩持续到延迟就绪后才揭 |
| 过期回调不误用 | state/capabilities 必须精确携带当前 requestId+pageGeneration；openResult 必须带当前 requestId（带 pageGeneration 时须匹配）；Go 桥回调绑定 attempt；扩展返回的状态缺失/迟到 ID 一律丢弃 | controller/scripts 单测（缺 ID、错型、旧 ID、迟到 Promise、跨重试迟到 Go 回调） |
| 定位不发输入、不触发模型 | 脚本只读/只调 open 钩子 | scripts 单测；集成：样例页 `input/keydown/submit` 全程为 0 |
| 目标缺失/过期/超时 → 可重试、可返回 | 重试页（原因文案、重试、返回鲸言） | controller 单测；集成：wrong/missing/boundary/hang 四场景 + 重试恢复 |
| 一键返回 + 系统返回分层；返回≠关闭 | 顶栏固定「返回鲸言」；`handleSystemBack`：IME → 页面模态 → 返回 | screen/controller 单测；集成：页面内弹层先被关闭，再次返回才回鲸言，`leaveCalls` 与 `phase=running` 保持 |
| 重进回到原会话、保留草稿；无旧会话残影 | 返回只 pause；重进 pin 上次就绪证据且不重载；换代/换账号/换 AI/renderer 丢失**先遮罩再释放**并先清存储；清存储失败或无法预清时两阶段清理后才定位 | controller/entry 单测；集成：`htmlLoads` 不变且草稿标记在重进后仍可见 |
| 关闭移除覆盖层并停服 | `close` 立即隐藏 → 等待在途释放 → `setEnabled(false, …, saveProgress)`，迟到的续体不得再开页 | controller/entry 单测（含 gate 期间 close）；集成：关闭后覆盖层消失、`setEnabledCalls=1` |
| AI 名由绑定展示 | 顶栏 `expectation.displayAiName` | screen 单测；截图 |
| 加载失败区分引擎已运行/未运行；不可用不得看起来在运行 | 失败页两种标题与动作；顶栏徽标按 `engineRunning` 显示 | screen 单测（断言未运行时无「Agent 运行中」）；截图 |
| 草稿/键盘/横竖屏 | Offstage 保留 WebView；`resizeToAvoidBottomInset`；390×844 / 844×390 不溢出 | screen 单测；截图（竖/横） |
| 停止中不自动开页；返回后重复 running 事件不重开 | 入口只认本次开启意图 + `phase == running` + 代次 | entry 单测 |

身份（账号/AI/授权）与运行代次由鲸言侧对照运行态与绑定复核，页面本身不回传身份。

## 3. 证据

### 3.1 Before / After（真实 Flutter 渲染，390×844、DPR 1、浅色；同场景同视口同主题）

- `before/settings-390x844-light.png`：基线 `main@5ae86114` 的设置页（按 `settings_before_capture_test.dart` 文件头临时还原基线文件后渲染，渲染后立即恢复并核对新版），无「本机 Agent」分区。
- `after/settings-390x844-light.png`：新实现同一设置页，新增独立「本机 Agent」分区（未开启）。
- `after/settings-returned-390x844-light.png`：开启 → 自动覆盖 → 就绪 → 返回鲸言后的入口（Agent 运行中、任务计数、进入官方界面、关闭 Agent）。
- `after/overlay-mask-390x844-light.png`：遮罩（定位并校验就绪）。
- `after/overlay-ready-390x844-light.png` / `after/overlay-ready-844x390-light.png`：就绪揭遮罩（竖屏 / 横屏），顶栏 AI 名 + 固定「返回鲸言」。
- `after/overlay-retry-390x844-light.png`：目标缺失/超时重试页。
- `after/overlay-failed-390x844-light.png`：引擎未运行的失败页（顶栏显示「Agent 未运行」）。
- 说明：壳层截图中的页面区域由注入的替身 surface 渲染并在画面上明确标注「官方 DSH 界面（注入占位）/ 测试替身：不代表真实官方页面」；不是官方页面截图，也不是 mockup 冒充旧实现。

复现（`apps/client_flutter` 下；`before` 需先按 `settings_before_capture_test.dart` 文件头把基线文件还原后运行、随后恢复并核对新版文件）：

```powershell
flutter test --no-pub evidence/r3/batch1/G2/settings_before_capture_test.dart `
  --dart-define=CAPTURE_MODE=settings-before `
  --dart-define=CAPTURE_DIR=evidence/r3/batch1/G2 `
  --dart-define=CAPTURE_CJK_FONT=C:/Windows/Fonts/simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=<flutter>/bin/cache/artifacts/material_fonts/materialicons-regular.otf

flutter test --no-pub evidence/r3/batch1/G2/official_web_capture_test.dart `
  --dart-define=CAPTURE_MODE=<settings-after|settings-returned|overlay-ready|overlay-landscape|overlay-mask|overlay-retry|overlay-failed> `
  --dart-define=CAPTURE_DIR=evidence/r3/batch1/G2 `
  --dart-define=CAPTURE_CJK_FONT=C:/Windows/Fonts/simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=<flutter>/bin/cache/artifacts/material_fonts/materialicons-regular.otf
```

两个 capture test 无 define 时自动 skip，不进入普通测试套件。

### 3.2 设备证据（真实 Android WebView，模拟器 x86_64 AVD `jy-street3d`、API 36、debug APK）

- `emulator/01-open-mask.png` … `emulator/08-closed.png`：开（遮罩）→ 就绪 → 返回鲸言 → 重进 → 页面内弹层（系统返回分层）→ 系统返回回到鲸言 → 错误目标重试页 → 关闭；`emulator/walkthrough.log` 为走查状态时间线。
- 页面内容为本地测试样例页（`assets/testing/official_web_fixture.html`，画面内标注「仅用于 G2 真实 Android WebView 验证，不是官方 DSH 页面」）；证据证明的是壳层、真实 WebView 容器、桥接、遮罩/重试/返回/重进/关闭与零输入，不是官方 DSH 会话内容。
- 系统返回分层是通过真实 WebView 平台视图调用 `handleSystemBack()` 取得，**不是** Android 系统返回键、也**不是**真实软键盘场景。
- 复现：`flutter test --no-pub integration_test/official_web_webview_test.dart -d <device>`（4 项）与 `integration_test/official_web_evidence_test.dart`（走查，宿主侧 `adb exec-out screencap` 取帧）。

## 4. 实际执行的检查

见 PR 描述与 `checks.json`（本目录）；摘要：

- `flutter test --no-pub test/official_web_models_test.dart test/official_web_scripts_test.dart test/official_web_controller_test.dart test/official_web_screen_test.dart test/official_web_entry_test.dart` → 180 项全过（26 + 32 + 94 + 11 + 17）。
- `flutter test --no-pub integration_test/official_web_webview_test.dart -d <emulator>` → 4 项全过。
- `./gradlew :app:testDebugUnitTest --no-daemon --offline` → 110 tests，0 failures，0 errors，1 skipped（既有 Live2D 假设）；新增 `OfficialWebRulesTest` 22 项。
- `flutter analyze --no-pub`（客户端整包）与集成测试 `dart analyze`：无问题。
- 既有 settings/shell 回归：结果见 `checks.json`。

## 5. 边界、待验与回退

- 待验（不在本 PR 声明能力）：真实私有 DSH 运行时/驱动、官方 DSH 页面与受信客户端扩展、真实会话定位与历史边界、真实发送/接收与审批、授权绑定（G3a）、历史种子（G3b）、arm64 真机、真实软键盘/IME 分层的真机行为。公开构建缺少私有驱动时沿用 G1 的 `runtime_unavailable`，不假装运行。
- 已知取舍与限制：
  - 错误会话/错误会话代次在遮罩下等到定位超时才进重试页（避免把在途旧文档状态误判为定位失败）；扩展不回传 requestId/pageGeneration 时一律丢弃，只会在超时后进重试页（fail-closed）。
  - 桥回退路径（WebView 不支持 `WEB_MESSAGE_LISTENER`）仍是 `addJavascriptInterface`：跨源 iframe 读不到主框架的 requestId/pageGeneration，消息会被 controller 的严格 ID 校验丢弃；同源 srcdoc iframe 等同页面被攻破，不做缓解。
  - API<33 无法按源删除存储：依赖“同源文档内 JS 清 localStorage/sessionStorage（另 best-effort 清 Cache Storage、注销 service worker）+ 两阶段 clear+reload”；IndexedDB 无法枚举，且 `WebStorage.deleteOrigin` 只在没有同源文档时使用（有同源文档时使用会杀掉 renderer），所以有活文档时 IndexedDB 不会被清；按源 cookie 只覆盖 root path、非 root path cookie 不覆盖；`clearCache(true)` 按 Android 文档为应用级 HTTP 缓存（不影响其它 WebView 的 localStorage/cookie）。
  - 注入脚本与原生清库脚本都在单测里做了括号平衡与 `catch` 配对校验（曾出现一次缺右括号导致页面内 SyntaxError、清库被静默跳过，已修并加守卫）；`WebStorage.deleteOrigin` 只在没有同源文档时使用（有同源文档时对运行中的 renderer 删除其源会杀掉 renderer，emulator 上表现为 Chromium 记录 `Renderer process crash detected`）。
  - emulator 上销毁仍存活的官方 WebView（关闭/换代重建）时 Chromium 会记录 `Renderer process crash detected (code -1)`；没有页面事件回到壳层，状态机与页面状态保持一致。
  - 页面观察不含身份字段；身份由鲸言侧对照运行态与绑定复核。
- 回退：撤销本目录与 `official_web_*` 文件、`MainActivity` 注册、`pubspec.yaml` 的测试资源声明即可；无迁移、无数据改写，`jingyu/official_runtime`（G1）行为不变。
