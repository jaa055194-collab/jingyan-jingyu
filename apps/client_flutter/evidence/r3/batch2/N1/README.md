# R3/N1 证据：设置「Agent 通知」开关（PR1）与点击定位（PR2）

本目录放 N1 两个 PR 的同场景 Before/After 截图与驱动。两个驱动都不引用 N1-only API，可在基线与本分支上原样运行；`before` 阶段断言新行为不存在、`after` 阶段断言存在，防止把旧实现截图当成 After。截图不是 mockup：都是同一驱动对真实生产 widget 的渲染结果。

## PR1：设置 → 通知「Agent 通知」开关

- 场景：设置页「通知」分组；同一合成模型（`TestShellModel`，账号 `account-a`，无真实数据）、同视口 390×844@1x、同一浅色 Material 主题、同一字体、同一滚动锚点（「隐藏通知正文」对齐视口 28% 处）。
- Before：main 快照（本地基线 commit `feb3c61`，与仓库 main 一致），通知分组只有「隐藏通知正文」。
- After：N1 PR1 分支，通知分组新增「Agent 通知」（默认开）。

复现（`apps/client_flutter` 下，Before 在基线 worktree 运行同一驱动）：

```powershell
flutter test --no-pub --update-goldens `
  evidence/r3/batch2/N1/settings_notifications_capture_test.dart `
  --dart-define=CAPTURE_STAGE=before|after `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=FLUTTER_SDK\bin\cache\artifacts\material_fonts\materialicons-regular.otf
```

| 文件 | 说明 | SHA-256 |
|---|---|---|
| `settings-notifications-before.png` | Before：通知分组只有「隐藏通知正文」 | `889AE6A282BB5B829953D1F60586975736444077A728EDE5386687AE38147002` |
| `settings-notifications-after.png` | After：通知分组新增「Agent 通知」 | `BC91524325E4DD4A33E857E374158ED5DF632A271CD0FE85F5FECE5310A891A3` |
| `settings_notifications_capture_test.dart` | 同场景驱动 | — |

## PR2：点击定位（窄屏进入聊天 + 定位并高亮被点击的消息）

- 场景：真实 `ClientRuntime` + 循环假宿主（40 条历史消息，账号 `alice`）、同视口 390×844@1x、同一浅色 Material 主题与字体、同一点击载荷（会话 `direct-ai`、messageId `direct-ai-3`、seq 3、账号 `alice`、渠道 `normal`）。真实 socket/文件操作都在 `tester.runAsync` 里跑。
- Before：N1 PR1 状态（main + PR1），点击只选中会话：窄屏 shell 停在会话列表、聊天不定位、无高亮。
- After：N1 PR2 分支，点击后 shell 进入聊天，聊天面板把被点击的旧消息滚到视口并高亮（`message-locate-direct-ai-3`）。
- 驱动在 `after` 阶段断言「聊天已打开且目标消息已高亮」，在 `before` 阶段断言两者都不存在。

复现（`apps/client_flutter` 下，Before 在 PR1 worktree 运行同一驱动）：

```powershell
flutter test --no-pub --update-goldens `
  evidence/r3/batch2/N1/tap_locate_capture_test.dart `
  --dart-define=CAPTURE_STAGE=before|after `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=FLUTTER_SDK\bin\cache\artifacts\material_fonts\materialicons-regular.otf
```

| 文件 | 说明 | SHA-256 |
|---|---|---|
| `tap-shell-before.png` | Before：点击后窄屏仍停在会话列表 | `B2B52F24F49BC2AB01F78F17A6D9698E1A89F8BEEA9B8C9725FCE491536B0D0E` |
| `tap-shell-after.png` | After：点击后进入聊天并定位到被点击的消息 | `1B11C0F2BA3813E347B7C21D0447D633513AEC13EC065D6556BFEBBAC75BE33D` |
| `tap-locate-before.png` | Before：聊天停在最新边，无定位高亮 | `D6B796592BAC5C9433D56990AB174FBB281AF3DD299BB99BBEDA25FE69BFCA5A` |
| `tap-locate-after.png` | After：被点击的旧消息滚到视口中央并高亮 | `CD3751120FEAA192470147452145EDC5AB859D2CEE4D83D27B6AB79A5888F414` |
| `tap_locate_capture_test.dart` | 同场景驱动 | — |

## 未验项（如实记录）

- 真实设备上的系统通知渠道列表（普通/主动/任务/通话/常驻五个渠道名称与重要度）未做真机/模拟器截图；本单元只交付渠道表与 JVM 单测，设备验证留给 N2/V1。
- 「Agent 通知」关闭后的任务页展示不新增界面：任务意图记录在运行时 `taskPageNotifications`（测试覆盖），任务页本身仍读宿主既有接口，渲染由 G5 承接。
- 深层历史定位手感、Doze、真机后台保活与跨端已读清除属设备验证；定位只在已加载历史内进行，目标未加载或不可达时退回最新边并如实释放已读上界。
