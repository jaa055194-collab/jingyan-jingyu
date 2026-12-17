# G0 应用内链路（原生输入框 + 应用内置 WebView）试验记录

设备：AVD `jy-street3d`（API 36，x86_64），启动参数 `-accel on -gpu host -feature -Vulkan -memory 4096 -cores 4`（可见窗口）。
私有构建：DSH Go `ee03be9f` 的 x86_64 运行时 + `app-x64-debug.apk`；引擎由应用以 proot 启动（prepare 51 ms、dsh 20.9 s）。
会话：`session-a5be680e-208c-4586-8d79-8fe4f1b0b531`，工作区 `/root/workspace`，模型 `magpie / deepseek/deepseek-flash`。

| 步骤 | 结果 | 证据 |
|---|---|---|
| 应用内官方首屏 | 通过：首页切到 Web 后，应用内置 WebView 渲染官方 DSH Web 首屏 | `android/in-app-01-web-first-screen.png` |
| 带两轮历史的指定会话 | 通过：原生输入框发送两轮（ok1 / ok2），随后在应用内置 WebView 中打开同一会话，历史完整 | `android/in-app-02-native-turn1.png`、`android/in-app-05-web-session-history.png`、`data/session-events-inapp.jsonl` |
| 只读工具 | 通过：`read /root/workspace/note.txt` limit 1 → `g0-note-line-1` | `android/in-app-03-native-read-tool.png` |
| 获批写文件 | 通过：工作区外写入被沙箱拒绝 → 带 `sandbox_permissions: danger-full-access` 重试 → `approval/asked` → 人工“允许一次” → `/root/g0-out.txt` = `g0-approved-write` | `android/in-app-04-approval-card.png` |
| 返回 | 通过：从网页模式切回原生界面（设置 › 界面 › 首页 › Native） | `android/in-app-07-engine-page.png` |
| 重入 | 通过：应用重启后直接落在同一会话；切换到另一会话再切回，四轮历史完整 | `android/in-app-06-reenter.png` |
| 关闭一次 | 通过：应用引擎页“停止”并确认 → 无 node/proot 进程、设备端口 3080 拒绝连接、日志 `DSH exited with code 137` | `android/in-app-08-engine-stopped.png` |

会话统计（应用内 WebView 显示）：4 轮 7 步，约 111K tok。

说明与限制：
- 应用内置 WebView 的“发送”按钮在自动化触屏下未提交消息（见 `webview-attempts.md` 尝试 6），因此两轮会话、工具与审批由应用原生输入框完成；
  同一会话随后在应用内置 WebView 中核对历史、重入与关闭。
- 应用与引擎同 UID 运行；本应用内不存在鲸言数据，同一应用内的账号隔离仍未验证。
