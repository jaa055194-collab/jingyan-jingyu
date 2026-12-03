# v3 批次 6：设置与低频工具视觉证据

同一驱动、同一场景、同一视口、同一主题。Before 是 `0505668`（批次 4 合并后的 main）；After 是本分支提交头。图片均为 Flutter test harness 渲染的真实生产 widget，不是真机截图，不包含真实账号或主机数据。

- 设置页沿用 `evidence/ui-v3-refactor/ui_v3_refactor_capture_test.dart`，捕获 `settings`、`settings-large`（200% 字号）与 `settings-reduced`（减少动效），390×844 / 1280×960、浅/深色。
- 设备会话沿用 `evidence/device_sessions_capture_test.dart`，捕获打开确认层的 1280×960 浅色状态；确认规则、会话失效与宿主确认语义由 `test/device_sessions_screen_test.dart` 覆盖。

## Before / After

| 场景 | Before（`0505668`） | After |
| --- | --- | --- |
| 设置 · 手机 · 浅色 | ![before](before/settings-390x844-light.png) | ![after](after/settings-390x844-light.png) |
| 设置 · 手机 · 深色 | ![before](before/settings-390x844-dark.png) | ![after](after/settings-390x844-dark.png) |
| 设置 · 宽屏 · 浅色 | ![before](before/settings-1280x960-light.png) | ![after](after/settings-1280x960-light.png) |
| 设置 · 宽屏 · 深色 | ![before](before/settings-1280x960-dark.png) | ![after](after/settings-1280x960-dark.png) |
| 设置 · 200% 字号 · 手机 · 浅色 | ![before](before/settings-large-390x844-light.png) | ![after](after/settings-large-390x844-light.png) |
| 设置 · 200% 字号 · 手机 · 深色 | ![before](before/settings-large-390x844-dark.png) | ![after](after/settings-large-390x844-dark.png) |
| 设置 · 减少动效 · 手机 · 浅色 | ![before](before/settings-reduced-390x844-light.png) | ![after](after/settings-reduced-390x844-light.png) |
| 设置 · 减少动效 · 手机 · 深色 | ![before](before/settings-reduced-390x844-dark.png) | ![after](after/settings-reduced-390x844-dark.png) |
| 设备会话 · 强确认 · 宽屏 · 浅色 | ![before](before/device-sessions-1280x960-light.png) | ![after](after/device-sessions-1280x960-light.png) |

其余 200% 与减少动效的宽屏组合在同目录。
