# A2 · 新手引导「创建你的房间」Before/After 证据

整合清单 A2：引导第 3 步「生成预览 / 确认并进入」在基线上必失败，本目录是修复前后的真实
Flutter 截屏对照。

## 基线与来源

| 项 | 值 |
|---|---|
| before 基线 | `f15709d`（PR #338 合并后的 main，本批修复的真实前一修订） |
| after | 当前工作树（未提交） |
| 脚本 | `apps/client_flutter/test/onboarding_room_evidence_capture_test.dart`（两棵树文件哈希一致） |
| fixture | `apps/client_flutter/test/support/onboarding_room_host.dart`（两棵树文件哈希一致） |

before 树的构造：复制 f15709d 检出的 `apps/client_flutter` 与 `packages`，其中
`lib/app/runtime.dart`、`lib/features/onboarding/onboarding_screen.dart`、
`lib/features/world/world_offline.dart` 用 `git show f15709d:<path>` 还原为基线内容，
并移除本批新增的 `lib/features/world/own_villa_layout.dart`、
`lib/features/onboarding/room_presets.dart`。仓库是 `blob:none` 部分克隆且无网络，
`git archive` 取不到完整树，所以用工作树副本 + `git show` 还原这三个文件。

## 相同的 fixture / 视口 / 主题

- 真实 `ClientRuntime` + 真实 `WhaleChatApp`（不是 view-model 替身），账号 `alice`、
  `onboarded: false`（新账号）、宿主上还没有别墅。
- 合成宿主是真实 loopback HTTP：形象登记/启用、布局 GET/PUT（PUT 强制
  `expectedVersion` CAS，账号无别墅时首存为 `0`）。
- 视口 392×844，devicePixelRatio 1，PNG 以 pixelRatio 2 输出（784×1688）。
- 应用自身浅色主题（`buildAppTheme(Brightness.light)`）；字体为
  `C:\Windows\Fonts\simhei.ttf`（注册为 Ahem / Roboto）与 MaterialIcons。
- 流程：形象页点「下一步」→ 房间页初始 → 点「生成预览」→ 点「确认并进入」。

## 图片含义

| 文件 | before（f15709d） | after（当前树） |
|---|---|---|
| `*-room-step-initial.png` | 房间页初始：尚未生成预览，「确认并进入」禁用 | 相同 |
| `*-room-step-preview.png` | 点「生成预览」后显示红色错误 `HttpException: 房间生成插件尚未安装`，没有预览 | 显示可读预览，「确认并进入」可用 |
| `*-room-step-confirm.png` | 「确认并进入」仍禁用，点击无效，错误保持，仍停在房间页 | 保存后进入聊天 shell |

脚本在两张图之间打印的运行状态（实际输出）：

```text
CAPTURE before: error=HttpException: 房间生成插件尚未安装 chatEntered=false puts=0 preview=null
CAPTURE after: error=null chatEntered=true puts=1 preview=null
```

`puts=1` 表示确认后宿主收到且只收到一次布局 PUT；`preview=null` 是确认后草稿被消费。
before 的两张图字节相同（哈希一致）：没有预览时确认按钮禁用，基线里
`confirmRoom` 的「宿主房间保存接口尚未提供」在界面上根本走不到。
`before-room-step-initial.png` 与 `after-room-step-initial.png` 也字节相同
（SHA-256 `D0C561B1…`），说明两棵树的 fixture、视口、主题和初始画面完全一致，
差异只来自本次改动。

## 复现命令

```powershell
flutter test --no-pub test/onboarding_room_evidence_capture_test.dart `
  --dart-define=CAPTURE_MODE=before|after `
  --dart-define=CAPTURE_DIR=<repo>/apps/client_flutter/evidence/onboarding-room `
  --dart-define=CAPTURE_CJK_FONT=C:/Windows/Fonts/simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=<flutter>/bin/cache/artifacts/material_fonts/materialicons-regular.otf
```

## 已知限制

- 截屏来自 `flutter_tester` 软件渲染的真实 widget 树，不是真机。
- 三个预设 Chip 的标签在本环境解析到测试 Ahem 字体，显示为方框；before/after 两棵树
  完全一致，与本次改动无关（其余文字正常）。设备上走系统字体与 CJK 回退，不受影响。
- 未覆盖真实宿主、弱网与多设备；这些由 `test/runtime_onboarding_room_test.dart` 的
  自动化与宿主契约测试之外另行验证。
