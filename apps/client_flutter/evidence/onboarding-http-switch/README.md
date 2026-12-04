# 登录页 HTTP/HTTPS 开关：Before / After 证据

场景：登录页「连接你的宿主」，同一 Android 视口 390×844、DPR 1、浅色主题，填入 `http://203.0.113.10:8787`。

- **Before**：基线 main `021cc5f1`（UI v3 batch 6 之后）的登录页（无 HTTP 选择开关）。
- **After**：本 PR 的登录页，新增「使用 HTTP（明文）」开关与「仅建议自用/可信网络；HTTPS 更安全」提示；开关打开后地址自动切换为 `http://`。

截图由 `capture_test.dart` 通过 headless widget 渲染生成（`RepaintBoundary.toImage`）。
`before.png` 由临时换回基线 `onboarding_screen.dart` 后捕获；`after.png` 为本 PR 文件捕获。
