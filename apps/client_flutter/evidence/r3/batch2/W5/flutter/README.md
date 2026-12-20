# R3/W5 (2/2) Flutter Before / After UI 证据（交互物接待与拜访恢复）

## 0. 结论摘要

- 在同一 **390×844 逻辑像素 / DPR 2（PNG 780×1688）/ 浅色主题 / 同一组合成 source / 同一注入 surface** 下，
  从基线 `87142df4` 与 PR2 工作树分别捕获生产 `Street3DScreen` / `OfflineHomeScreen` 的真实 widget 渲染
  （`RenderRepaintBoundary.toImage()`），覆盖：受邀内景标题与接待 banner、进入拒绝原因、断线冻结 + 交互提示、
  离线只读、座位拒绝原因。
- 这些是 **Flutter widget 证据，不是 Android 真机，也不是 WebView 3D 画面**：3D 画布本身运行在 Android WebView，
  widget 测试引擎无法渲染，因此注入一个只遵守页面协议（hello/ready/enter-home/interact）的 fake surface。
  页面（three.js）侧的截图与 JSON 属于 `../web/`，与本目录分开。
- **证据不完整项（见 §5）**：捕获进程在本机写完 PNG 后不会自行退出，因此每个场景用独立 flutter 进程并在
  外层 60 秒强停；PNG 是强停前已写出的真实渲染结果，但该测试尾部不会报告「All tests passed」。
  跨端/真机、双机抢座、真实断线与宿主重启**未验证**。

## 1. 修订标识

| 项 | Before | After |
|---|---|---|
| 代码 | `87142df4`（`Merge pull request #474`，PR2 起点 main HEAD），独立 worktree `superagent-state/work/interact-w5-e814b2e8368b/baseline-w5-87142df4`（detached，未改动） | 分支 `agent/interact-w5-pr2-e814b2e8368b`；Flutter 实现 `88c29874` + 座椅 held/slotId 口径 `62cb1597`（PR1 协议包 `7b4b18f9` 已由 `da7b82d0` 合入） |
| Flutter | 3.50.0（Dart 3.14.0），Windows，widget 测试引擎 | 同左 |
| 主题 | `buildAppTheme(Brightness.light)` | 同左 |
| 字体 | SimHei `C:/Windows/Fonts/simhei.ttf` + Flutter `materialicons-regular.otf`（测试引擎无系统中文字体） | 同左 |
| 视口 | 390×844 逻辑、DPR 2 → 780×1688 PNG | 同左 |

After 截图在上述两个实现 commit 的工作树上采集；本 README、捕获驱动与截图随后在同一分支的证据 commit 提交
（该 commit 另含两处与 W5 无关的 analyze 收尾：`test/world_offline_test.dart` 与
`evidence/r3/batch0/W0/flutter/w0_screen_repro_test.dart` 的接口签名同步）。

## 2. 捕获驱动

- `scripts/w5_capture_test.dart`：**Before/After 共用驱动**，只使用基线已存在的 API（`Street3DDataSource` /
  `Street3DDoorSource` / `Street3DHomeSyncSource` / `OfflineHomeScreen`），因此同一文件能在两棵树各跑一次。
- `scripts/w5_after_capture_test.dart`：**After-only 驱动**，覆盖基线没有对应 UI 的固定动作拒绝原因
  （`seat-occupied`、`place-no-landing`）。Before 的 `seat-occupied` 由共用驱动截同一场景（基线忽略页面的
  `interact` 请求）。
- 两个文件在没有 `CAPTURE_*` dart-define 时只注册一个 `skip` 测试，不影响常规 `flutter test`。

## 3. 场景与差异

| # | 场景 | Before（`87142df4`） | After（PR2 head） | 观察到的差异 |
|---|---|---|---|---|
| 1 | `friend-interior`：页面请求进入好友家 `bob`（宿主已授权） | `before/friend-interior.png`：仍在街区，仅提示「已进入好友室内授权范围；好友内景渲染将在后续接入。」 | `after/friend-interior.png`：真实进入好友内景；标题「阿青的家」，接待 banner「受邀进入 阿青 的家：可以开关门、灯和坐座椅，不能拿放物件。」，房间条「在 阿青 的家 · 客厅」+「受邀访客 · 可开关门、灯和坐座椅」 | 基线无访客内景；After 为经授权访客 `home` 载荷（viewerId/hostSpaceId/allowedInteractions） |
| 2 | `visit-denied`：宿主以 `reason=host_absent` 拒绝进入 | `before/visit-denied.png`：通用文案「当前不能进入室内（需要主人或有效室内邀请）。」 | `after/visit-denied.png`：统一文案表「主人不在，稍后再试」 | 拒绝原因按统一文案表展示，不伪造内景 |
| 3 | `frozen-disconnect`：宿主冻结内景 + 页面仍发一次 `interact` | `before/frozen-disconnect.png`：冻结 banner，无交互提示（基线无交互通道） | `after/frozen-disconnect.png`：冻结 banner + 轻量提示「连接中断，位置已冻结；30 秒内可重连」（位于房间条上方，非底部大面板） | 断线立即清本地座位/持物预测并冻结 |
| 4 | `offline-readonly`：仅本机缓存的 `OfflineHomeScreen` | `before/offline-readonly.png`：无只读说明 | `after/offline-readonly.png`：常驻「离线只读：物件互动已停用，联网进入自己的家后可操作。」；`hello-ack.config.interactions=false` | 离线只读、不本地假装占用 |
| 5 | `seat-occupied`：页面请求 `seat.sit` 被宿主以 `seat_occupied` 拒绝 | `before/seat-occupied.png`：同一内景、无提示（**基线无此交互**） | `after/seat-occupied.png`：轻量提示「这个座位刚有人坐下」；`interact-state` 为 `rejected` | 座位仅宿主确认后落座；拒绝原因走统一文案表 |
| 6 | `place-no-landing`：页面请求 `item.place` 被宿主以 `out_of_room` 拒绝 | —（基线无此交互，After-only） | `after/place-no-landing.png`：轻量提示「这里放不下」 | 落点类原因文案 |

## 4. 命令（两棵树各自执行，`apps/client_flutter` 目录内）

```powershell
# 基线（独立 worktree，detached 87142df4）
flutter pub get --offline
flutter test --no-pub --timeout 25s evidence/r3/batch2/W5/flutter/scripts/w5_capture_test.dart `
  --dart-define=CAPTURE_MODE=before `
  --dart-define=CAPTURE_SCENARIO=<friend-interior|visit-denied|frozen-disconnect|offline-readonly|seat-occupied> `
  --dart-define=CAPTURE_DIR=evidence/r3/batch2/W5/flutter `
  --dart-define=CAPTURE_CJK_FONT=C:/Windows/Fonts/simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=<flutter>/bin/cache/artifacts/material_fonts/materialicons-regular.otf

# After（PR2 工作树）
#   共用驱动：CAPTURE_MODE=after，场景同上（seat-occupied 由 after-only 驱动采）
#   After-only：flutter test --no-pub --timeout 25s evidence/r3/batch2/W5/flutter/scripts/w5_after_capture_test.dart `
#     --dart-define=CAPTURE_SCENARIO=seat-occupied|place-no-landing ...
```

（`CAPTURE_SCENARIO` 支持逗号分隔列表；本次为规避 §5 的进程不退出问题，逐场景单独起进程。）

## 5. 局限与未验证（如实记录）

1. **非 Android 真机 / 非 WebView 渲染**：本目录没有任何真机或模拟器证据；3D 画面、门/灯/座位的 three.js
   呈现、页面 hint 与动作姿态不在本证据内（见 `../web/`）。真机 30fps、WebView 首帧、双机抢座、
   掉线释放、宿主重启恢复的**端到端验收未做**。
2. **合成 source**：宿主回执（对象/claim/landing/拒绝原因/恢复快照）由测试内 fake 给出，不代表 PR1 宿主真实行为；
   PR1 宿主改动未合入本分支。
3. **捕获进程不退出**：本机 `flutter test` 在写完 PNG 后进程不自行结束（未定位到根因），
   因此每个场景用独立进程 + 外层 60 秒强停（脚本内 `--timeout 25s`）。PNG 为强停前 `toImage()` 已写出的结果；
   该运行不会以「All tests passed」结束，**不能当作通过的功能测试**。
4. **Before 覆盖**：基线没有交互/访客内景/拒绝原因 UI，Before 只能截同场景并在此标注「基线无此交互」；
   `place-no-landing` 为 After-only。
5. **跨端口径待办**：宿主对可搬座椅会输出 `kind=seat, state=held`（`item.pick`）/ `state=available`（`item.place`）；
   Flutter 已按该口径解析并回执，但页面侧 `packages/jingyu_street3d_web/web/src/objects.js` 的
   `OBJECT_STATES.seat` 仍只允许 `available|occupied`，收到 held 座椅会整帧拒绝——需 web 侧同步（不在本 PR2 Flutter 范围）。
6. `slotId`：宿主对象快照/进入回执可能带 `slotId`，Flutter 已解析并转发；PR1 当前交互请求体白名单不含 `slotId`，
   故 `WorldApi.interact` 默认不发送（`sendSlotId: true` 可开启），待宿主路由接受后打开。
