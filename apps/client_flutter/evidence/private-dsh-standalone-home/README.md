# standaloneHome 官方 DSH 首页入口 — 设备证据

- 基线：main `8eaf901f` + PR #517 修复（`deliver/x86_64-icufix`）：DSH 引擎在 app 内运行为 `Agent 运行中`，但点击「打开官方界面」无反应，页面显示「本机会话暂不可用，请稍后重试。」，WebView 从未挂载。
- After：本分支（standaloneHome 入口，保留已验证的直接可见 overlay 路径）。
- 设备：Android Emulator `sdk_gphone64_x86_64`（API 36，x86_64，1080×2400，SELinux Enforcing）。

## 证据文件

- `before-entry-unavailable.png`：基线 agent 页显示「本机会话暂不可用」。
- `after-official-home-visible.png`：入口生效后 app 内显示官方 DSH 首页（Add API Key / Sign in）。
- `after-local-session-created.png`：在官方首页创建本地会话后可见会话标题、工作区与输入框。
- `wrong-token-http-rejection.txt`：错误 token 与缺失 token 均返回 HTTP 401。

## 已知限制

- 从「返回鲸言」再次进入官方界面会加载超时，需要关闭并重新开启本机 Agent 后再打开；保留 returned-overlay 的修复在本轮设备验证中导致首次打开超时，已在本分支回退。
- ARM64 真机未验证；本证据为 API 36 x86_64 模拟器。
- 插件安装跨引擎重启不持久为独立问题，不在本分支范围。
