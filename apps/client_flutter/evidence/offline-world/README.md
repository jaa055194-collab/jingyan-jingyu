# 离线 3D 世界 / 自己的别墅：Before / After 截图证据

阶段四工单（`phase-android-offline-world-312764eaa557`）「宿主离线时世界页与 3D 街区可进入、显示本机缓存的自有别墅、可离线编辑自己的别墅」的视觉证据。截图是 **headless Flutter widget render**（真实 `ClientRuntime` + `WhaleChatApp` + 合成 loopback 宿主 + `RepaintBoundary.toImage`），与 `evidence/offline-boot/README.md` 同级别证据，**不是 Android 真机或模拟器截图**。

## 场景（Before / After 完全相同）

同一合成账号（`alice`，另有本人 AI `alice-ai`，好友 `bob`）先在合成宿主在线时打开过「世界 → 3D 街区」（读入自己的、自己 AI 的别墅布局与 presence；好友布局只用于在线显示，不写缓存），随后宿主离线（合成 loopback 宿主所有路由统一返回 503），应用重启（离线启动），打开底部导航「世界」，再点「打开 3D 街区」。

- **Before**：`main 58bf0fd9`（`baseline-main\` 只读工作树，本地快照提交 `87f8dee`）。世界页没有「我的别墅」卡片；3D 街区页显示诚实失败「暂时连不上宿主 / 读不到街区里的别墅」。
- **After**：工单分支 `e71df69`（在 `d6150a1` 基础上合入 integration 真回归修复 `18daf31`；PR 发布后以 GitHub PR 页 head sha 为准）。
  - 世界页出现「我的别墅」卡片（五种风格预设 + 可选主色 + 「保存到本机（联网后同步）」）。
  - 打开过 3D 街区（缓存读入）后，卡片显示「当前布局：海边小屋」「本机加密缓存：…」。
  - 离线把风格改为「森林木屋」并保存后：显示「别墅改动待联网同步。」与保存反馈，不向宿主发请求。
  - 3D 街区页底部显示离线 banner「离线：显示本机加密缓存（上次同步 …）。居民位置已冻结，联网后恢复实时更新。」

拍摄条件（两组完全相同）：412×915、DPR 1、浅色主题、同一 CJK 字体（`simhei.ttf` 以 `Roboto`/`Ahem`/`FlutterTest` 注册）与 `MaterialIcons`；同一份 capture 驱动、同一组合成宿主数据、同一设备快照。在 headless/Windows 上，runtime 自动刷新不会读取本人 AI 目录；驱动在**在线准备阶段显式调用公开 API `runtime.loadOwnAi()`**（与用户在「我的 AI」上的按需读取一致），因此 After 的账号快照/离线缓存包含本人 + 本人 AI 的别墅；Android 真机由 runtime 自动恢复该目录。

## 证据

| 文件 | 版本 | SHA-256 | 内容 |
|---|---|---|---|
| [before-world.png](before-world.png) | main `58bf0fd9` | `19621D136AF5ADC509B5E31DF781F9D130FECE68E8AEB6527D600DFBCDFBFD05` | 世界页：无「我的别墅」卡片 |
| [before-street3d.png](before-street3d.png) | main `58bf0fd9` | `577A720AAC7E17A8BD177BEC6BF146CE78E34D5B76737213743D574AB3AE2774` | 3D 街区页：诚实失败「暂时连不上宿主」 |
| [after-world.png](after-world.png) | 工单分支 `d6150a1` | `2305A7ADE84C150E28406336ADDC3FBBA99EF193EBCB8415B60BC45634275F5F` | 世界页首次进入：「我的别墅」卡片出现 |
| [after-world-warm.png](after-world-warm.png) | 工单分支 `d6150a1` | `E1A572C041BECD381718DC387FF86C8D19F6A9CACA4E78F8EB792DB0FAF2D3E7` | 读取过街区缓存后：当前布局 + 本机加密缓存时间 |
| [after-world-villa-pending.png](after-world-villa-pending.png) | 工单分支 `d6150a1` | `0DBAB9DEC045CA84825A29F704D384172EC17A4A0A7126FCF0C7E299C44811F3` | 离线改成「森林木屋」并保存：「别墅改动待联网同步」 |
| [after-street3d.png](after-street3d.png) | 工单分支 `d6150a1` | `D87DE13DF0C52C514B3DDEA875F1A1E402E6EFB2B097A10E4CFD276A567A67D9` | 3D 街区页：离线 banner + 位置冻结说明 |
| [capture-notes-before-world.json](capture-notes-before-world.json) | — | — | 截图前探测状态、快照标记、文件大小/哈希 |
| [capture-notes-after-world.json](capture-notes-after-world.json) | — | — | 同上（After）；含 own-AI / 好友数据不落盘标记与离线编辑状态 |

关键探测值（来自 notes JSON，由驱动在截图前实测）：

- Before：`street3dProblem=true`；账号快照无 `world.cache.v1` 段；`worldVillaCard=false`。
- After：`worldVillaCard=true`；`street3d.banner=true`、`street3d.problem=false`；账号快照 `world.cache.v1` 含本人别墅与本人 AI 别墅（`hasOwnAiSpace=true`），**不含**好友布局（`hasFriendSpace=false`）；`offlineOwnAiCount=1`；离线编辑后 `pendingText=true`、`savedFeedback=true`。

## 复现

capture 驱动与本目录同仓库：`evidence/offline_moments_world_capture_test.dart`（SHA-256 `FEF51138DFD94B065D4DB3914C6885D037765031E7E81425D6AB3CA43887D771`（最终提交版本；仅删除一个未使用 import，截图内容未变）），Before/After 使用同一份文件。

After（在工单分支 `apps/client_flutter` 下）：

```powershell
flutter test --no-pub evidence/offline_moments_world_capture_test.dart `
  --dart-define=CAPTURE_MODE=after `
  --dart-define=CAPTURE_DIR=<输出目录> `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=<Flutter>\bin\cache\artifacts\material_fonts\materialicons-regular.otf `
  --reporter expanded
```

Before：把同一文件原样复制到 `baseline-main\apps\client_flutter\evidence\`，用 `--dart-define=CAPTURE_MODE=before` 与另一输出目录执行同一条命令，跑完删除临时副本。Before 在 baseline 工作树 `+2: All tests passed!`（`verify/logs/capture-before-*.log`），After 在工单分支 `+2: All tests passed!`（`verify/logs/capture-after-*.log`）。

## 限制（诚实说明）

- 这是组件/运行时级 headless 渲染，不是真机/模拟器截图；真机字体、状态栏、手势与真机性能（骁龙 888 30–60fps 等）未覆盖。
- **3D 场景本体由真实 Android WebView 渲染，headless 证据里它是平台视图占位（mock `flutter/platform_views` + 模拟页面 hello/ready）。截图只覆盖 Flutter 页面状态与「缓存布局/位置已注入 WebView 的 layout/presence 消息」，场景渲染未在真机验证。** After 街区页的空白区域即该占位。
- 「我的别墅」卡片的五种**风格 chip 标签**在 headless 测试字体下渲染为方框：这些 `ChoiceChip` 的 `labelStyle` 来自未经主题合并的 `labelLarge`（`fontFamily` 为空），测试环境默认字体不含 CJK；真机使用系统字体正常。这是**证据渲染限制**，不是产品缺陷；世界页关键状态文字（当前布局/本机加密缓存/待联网同步）渲染正常。
- 宿主是合成 loopback 服务，「离线」由统一 503 模拟；账号、别墅、AI、好友与时间全部为合成数据，不含私有内容。
- Windows/headless 测试适配器把账号快照写到既有 `FilePersistence` 文件；Android 真机走既有 Keystore vault。本工单没有新增明文落盘文件（隐私探针另行断言）。
- 测试与截图流程全程静音：驱动不触碰播放/系统提示音；独立静音探针统计 `jingyu/platform` 的播放类方法调用为 0。
