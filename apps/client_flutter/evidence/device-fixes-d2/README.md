# D2「从历史位置发送后不回到最新端」Before / After 证据

本目录是实机验收遗留缺陷 **D2** 的修复证据：群聊里翻到历史后发送新消息，修复前视口仍停在历史、最新消息不可见；修复后发送即回到最新端并显示刚发出的消息。

- 缺陷记录（验收时的真机证据）：`docs/acceptance.md` §Q.3 / §Q（PR #224 分支 `agent/device-acceptance-final-284c834bcd36`）；真机 Before 截图在 `apps/client_flutter/evidence/device-acceptance-final/screens/08-d2-*.png`。
- Before 基线：`main` 提交 `d2585e5`（本 PR 的 base）。`apps/client_flutter/lib/features/chat/chat_pane.dart` SHA-256 `EAC31E05EFC2081E0A68D40C1654B2979B55166EC27DF6A40AFA2BB922CE2902`。
- After：本 PR 分支 head。`chat_pane.dart` SHA-256 `346502909D6AB508787C60F4DBB6E79F6A6EFFFA078C0A1974785F95D961D5B9`，`lib/app/runtime.dart` SHA-256 `9AEC8CF297C24285FE51E70C3C70D5A0A9DB012AB9C1A00271D4A0B1CD11A0ED`。

## 捕获方式

同一份驱动 `d2_capture_test.dart` 分别在基线工作树（`d2585e5`，未修复）与本分支（修复后）各运行一次；场景、视口、主题、字体、消息完全相同：

- 真实 Flutter 渲染：生产 `ChatPane` 由 `RepaintBoundary.toImage()` 逐像素输出 PNG；不连接宿主、不发声音、无真实用户数据；消息为合成 fixture。
- 视口 392x800 DPR1 浅色（等于验收机 HUAWEI <redacted-device> 的 1176x2400 物理像素 / 3）；字体为本机 SimHei（CJK）与 Flutter SDK MaterialIcons。
- 场景：群聊 `QA-Final-Acceptance-Group-Long-Name` 有 `Hello-final-1..30` 历史；拖到历史位置（最新端不可见）→ 截「发送前」→ 在输入框发送 `Hello-final-31`，宿主回执后正典消息行由后续历史同步合并（与真实 runtime 一致，250ms）→ 截「发送后」。

运行命令（`apps/client_flutter` 下，`CAPTURE_DIR` 指向本目录绝对路径；`CAPTURE_PHASE` 为 `before` 或 `after`）：

```powershell
flutter test --no-pub evidence/device-fixes-d2/d2_capture_test.dart `
  --dart-define="CAPTURE_DIR=<本目录绝对路径>" `
  --dart-define=CAPTURE_PHASE=before `
  --dart-define="CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf" `
  --dart-define="CAPTURE_ICON_FONT=<Flutter SDK>\bin\cache\artifacts\material_fonts\MaterialIcons-Regular.otf"
```

## Before / After 对照

| 状态 | Before（基线 `d2585e5`） | After（本 PR） |
| --- | --- | --- |
| 发送前：已翻到历史 | ![before-send-before](d2-before-1-history-before-send-392x800-light.png) | ![before-send-after](d2-after-1-history-before-send-392x800-light.png) |
| 发送 `Hello-final-31` 后 | ![after-send-before](d2-before-2-after-send-392x800-light.png) | ![after-send-after](d2-after-2-after-send-392x800-light.png) |

- 两张「发送前」截图逐字节相同（SHA-256 均为 `D037B496B2BE3207AFEC50B6C32941BC311E213667A62AD38829E8FC507F9DB2`），证明两张图的场景、视口、主题和滚动位置完全一致，差异只来自发送行为。
- Before「发送后」：视口仍停在历史（可见 `Hello-final-19..26`），`Hello-final-31` 不可见。SHA-256 `7C1C96D308DE5BADF8C244D810723502F48CF2D122C479A393E49B3E6701BB94`。
- After「发送后」：视口回到最新端，`Hello-final-31` 在底部可见。SHA-256 `220A84F2E49DB01DABAD8E315738C5B7D32C89862D27225755C38003B910C27F`。
- 「发送前」两张 PNG SHA-256：`D037B496B2BE3207AFEC50B6C32941BC311E213667A62AD38829E8FC507F9DB2`。

## 限制

- After 是 headless 的生产 widget 渲染，不是真机截图：本工单执行时没有连接 Android 设备。真机复验仍需在 HUAWEI <redacted-device>（或同逻辑视口设备）上重跑验收步骤。
- 本目录只覆盖 D2 的视口行为。缺陷 D-NEW-1（分享图文件名 `.json`）与首次设置的「形象创建接口」另见对应 Kotlin/JUnit 与 Dart 测试，没有可视截图。