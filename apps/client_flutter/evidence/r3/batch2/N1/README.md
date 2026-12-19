# R3/N1 证据：设置 → 通知「Agent 通知」开关（PR1）

本目录只放 N1 第一 PR 的同场景 Before/After 截图与驱动。PR2（点击定位、真实已读、撤回/已读联动）的截图在合并 PR1 后按同一目录约定补齐。

## 场景与口径

- 场景：设置页 → 「通知」分组，同一合成模型（`TestShellModel`，账号 `account-a`，无真实数据）、同视口 390×844@1x、同一浅色 Material 主题、同一字体（SimHei + Flutter Material Icons）、同一滚动锚点（「隐藏通知正文」对齐视口 28% 处）。
- Before：main 快照（本地 `main` 基线 commit `feb3c61`，与仓库 main 一致），通知分组只有「隐藏通知正文」。
- After：本 PR 分支，通知分组新增「Agent 通知」开关（默认开）。
- 截图不是 mockup：两者都是同一驱动对真实生产 widget（`SettingsScreen`）的渲染结果。

## 复现

在 `apps/client_flutter` 下运行（Before 需要在基线 worktree 中运行同一驱动）：

```powershell
flutter test --no-pub --update-goldens `
  evidence/r3/batch2/N1/settings_notifications_capture_test.dart `
  --dart-define=CAPTURE_STAGE=before|after `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=<Flutter SDK>\bin\cache\artifacts\material_fonts\materialicons-regular.otf
```

驱动会在 `after` 阶段断言新开关存在、在 `before` 阶段断言不存在，防止把旧实现截图当成 After。

## 证据文件

| 文件 | 说明 | SHA-256 |
|---|---|---|
| `settings-notifications-before.png` | Before：通知分组只有「隐藏通知正文」 | `889AE6A282BB5B829953D1F60586975736444077A728EDE5386687AE38147002` |
| `settings-notifications-after.png` | After：通知分组新增「Agent 通知」（默认开，副标题说明关闭后只在任务页显示） | `BC91524325E4DD4A33E857E374158ED5DF632A271CD0FE85F5FECE5310A891A3` |
| `settings_notifications_capture_test.dart` | 同场景驱动 | — |

## 未验项（如实记录）

- 真实设备上的系统通知渠道列表（普通/主动/任务/通话/常驻五个渠道名称与重要度）未做真机/模拟器截图；本 PR 只交付渠道表与 JVM 单测，设备验证留给 N2/V1。
- 「Agent 通知」关闭后的任务页展示本 PR 不新增界面：任务意图记录在运行时 `taskPageNotifications`（测试覆盖），任务页本身仍读宿主既有接口，渲染由 G5 承接。
