# 真机验收 D1 / D2 / D3 修复：Before / After 视觉证据

对应工单：修复真机验收发现的三项问题（D1/D2/D3）。
本目录只覆盖这三项客户端问题；不改消息数据模型，不改宿主协议。

## 1. 对照基线

| 项 | 值 |
|---|---|
| Before | GitHub `main` `1a183ad5eb603f66c10b3d6115d6dbcbad7b57b5`，树 `a018056e75bc28e9374d01e02562423831d7fb48`（即 PR #219 合并树；真机验收 APK 由该树构建） |
| After | 本分支 `agent/device-fixes-b2939ebb9cb0`（三个修复提交） |
| 渲染环境 | `flutter test` + `flutter_tester`（`--enable-software-rendering --skia-deterministic-rendering`），DPR 1，textScale 1.0，`buildAppTheme(Brightness.light)` |
| 视口 | 392 × 800 逻辑像素（真机 1176 × 2400 @480dpi 的逻辑尺寸） |
| 字体 | 中文/正文 `C:\Windows\Fonts\msyh.ttc`（同时注册为 Roboto / Ahem），图标 Flutter SDK 的 `materialicons-regular.otf` |
| 数据 | 全部为合成消息 / 空 feed，不连接宿主、不含真实账号内容 |

Before 截图由基线树（`a018056`）用同一份 `device_fixes_capture_test.dart` 渲染；After 由修复后的树渲染。两边使用同一场景、同一视口、同一主题、同一字号，只差代码版本。

## 2. 场景与差异

| 缺陷 | Before | After | 可见差异 |
|---|---|---|---|
| D1 首个会话「动态」误显未连接宿主 | `before/d1-moments-before-392x800-light.png` | `after/d1-moments-after-392x800-light.png` | Before 是「当前未连接宿主」面板（shell 因生命周期暂停清空了账号离线缓存，`loadFeed` 为 null）；After 已绑定 host loader，显示正常的「还没有动态」空态并可发布/刷新。生命周期修复本身由 `test/first_session_moments_binding_test.dart` 覆盖（pre-fix 失败、post-fix 通过）。 |
| D2 发送后列表不跟随到新消息 | `before/d2-chat-after-send-before-392x800-light.png` | `after/d2-chat-after-send-after-392x800-light.png` | 两边都先把列表翻到历史（offset > 200）再从输入框真实点击发送。Before 仍停在历史（只看到 历史消息 13–20，新消息在视口下方）；After 自动回到底部，`Third-message`（等待联网）可见。 |
| D3 窄屏群聊头部换行 | `before/d3-group-header-before-392x800-light.png` | `after/d3-group-header-after-392x800-light.png` | Before 群名被挤成 `QA-/Grou/p` 三行、「已连接」竖排，右侧 5 个图标全展开；After 标题与状态单行省略，保留「群工具」+「更多」菜单，其余低频操作收进菜单。 |

## 3. 真机基线截图（补充）

以下为真机验收（HUAWEI <redacted-device> / Android 12 / 1176×2400 @480dpi，PR #219 构建的全量安装包）上对同一批缺陷的实际设备截图，仅作为 Before 侧补充，不是 headless 渲染：

| 缺陷 | 真机截图 |
|---|---|
| D1 | `before/device-before-d1-moments.png`（新账号首会话，顶部「在线」但动态页显示「当前未连接宿主」） |
| D2 | `before/device-before-d2-third-sent.png`（发送后仍只看到旧消息） |
| D3 | `before/device-before-d3-group-header.png`（群名与「已连接」被挤成竖排） |

**按需求方 2026-12-02 12:32 的决定：先合并修复，真机复验与 After 侧真机截图延后到所有工单完成、组装完整版后统一进行。** 因此本目录只有 Before 有真机截图；After 目前是生产 widget 的真实 headless 渲染，不冒充真机截图。

## 4. 文件与 SHA-256

尺寸均为 392 × 800（PNG IHDR 校验）。

| 文件 | 字节 | SHA-256 |
|---|---|---|
| `before/d1-moments-before-392x800-light.png` | 15550 | `a8c1ed007f7a299aca8beac5fd90885febfa5732c6fddb4d394242aeb4cf9592` |
| `after/d1-moments-after-392x800-light.png` | 19672 | `8f58623ac58e2f3fd9a21e0cbb391dca21c60e9ba6c46eb91512220d4f6dee2a` |
| `before/d2-chat-after-send-before-392x800-light.png` | 32205 | `5b5a79a617bb553fc192fa86148e8eb3b4bb72e79f5f5259e581b8a7790191bf` |
| `after/d2-chat-after-send-after-392x800-light.png` | 32992 | `1d6f510150abdf2083783d15062a7c03ac9b8d54ab63a5519d8f47b89be2487e` |
| `before/d3-group-header-before-392x800-light.png` | 20920 | `feb76fa31cabd9bfae3d8c4005db27383c507393abcb720368057328677bb5a3` |
| `after/d3-group-header-after-392x800-light.png` | 20609 | `0ae4008bfef3813502363d397537c776b883696a096b3bb68996c8470407f987` |
| `before/device-before-d1-moments.png` | 142003 | `aaf86126550db6a03763e3031cab9db4d29937078b58267a9ca45a09048e705b` |
| `before/device-before-d2-third-sent.png` | 436917 | `aa83de98d993202ca253338758514d9704761148bc2723d61d5061c1c87834a1` |
| `before/device-before-d3-group-header.png` | 460339 | `9cf97ef932cb0883c9b78869062eb0b6228f1cb38ee7b779eab7cf53dcc076c4` |

## 5. 复跑方式

Before（基线树，先把本目录的 `device_fixes_capture_test.dart` 原样放到该树的 `apps/client_flutter/evidence/device-fixes/`）：

```powershell
cd <baseline-tree>\apps\client_flutter
flutter pub get --offline
flutter test --no-pub evidence/device-fixes/device_fixes_capture_test.dart `
  --dart-define=CAPTURE_PHASE=before `
  --dart-define=CAPTURE_OUT=<absolute>\evidence\device-fixes\before `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\msyh.ttc `
  --dart-define=CAPTURE_ICON_FONT=<Flutter>\bin\cache\artifacts\material_fonts\materialicons-regular.otf
```

After（修复树）：

```powershell
cd apps/client_flutter
flutter test --no-pub evidence/device-fixes/device_fixes_capture_test.dart `
  --dart-define=CAPTURE_PHASE=after `
  --dart-define=CAPTURE_OUT=<absolute>\evidence\device-fixes\after `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\msyh.ttc `
  --dart-define=CAPTURE_ICON_FONT=<Flutter>\bin\cache\artifacts\material_fonts\materialicons-regular.otf
```

未设置 `CAPTURE_OUT` 时该驱动不产出任何文件，普通 `flutter test` 不受影响。

## 6. 如实边界

- headless `flutter_tester` 渲染不是设备截图/录屏，也不代表真实 MCP / 宿主在线链路；它只证明生产 widget 在该视口与主题下的视觉状态。
- D1 的根因是运行时生命周期（应用切后台时误清空账号离线缓存），截图只能展示「未连接态 vs 正常空态」；代码级证明见 `test/first_session_moments_binding_test.dart`（基线失败、修复后通过）。
- D2 的 Before/After 使用同一「先翻到历史再发送」场景；D2 刻意不做乐观伪造消息，空态在 runtime outbox / 宿主正式行到达时才切换。
- After 侧真机复验未执行（需求方明确延后），真机完整验收以之后统一复验为准。
