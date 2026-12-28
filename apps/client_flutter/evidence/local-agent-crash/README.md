# 本机 Agent 开关闪退 — 模拟器实测证据

- 基线：`a7e523f3296e69cf8deb2fedb36985f88c530fa6`（`origin/main` 当时版本）
- 修复：`8b6bf351eba4788d90990377376e04f52234ad62`（本分支实现提交，已 rebase 到 `ad1711949`）
- 设备：Android Emulator `sdk_gphone64_x86_64`，API 36，1080×2400，浅色主题
- 场景：未登录进入「本机 Agent（离线）」，点击同一个「本机 Agent」开关，等待 10 秒
- 构建：两边均为 `flutter build apk --debug --build-number=12 --build-name=1.2.0`

## 结果

| 阶段 | 画面 | 进程/崩溃缓冲 |
|---|---|---|
| Before | `before/local-agent-toggle-a7e523f32.png`：应用退出并回到桌面 | `before/crash-a7e523f32.txt`：`ForegroundServiceDidNotStartInTimeException` |
| After | `after/local-agent-toggle-after.png`：应用留在本机 Agent 页，诚实显示「本机 DSH 运行时尚未接入」 | `after/verification.txt`：应用进程存活、MainActivity 为 top resumed、crash buffer 0 行 |

SHA-256：

- Before PNG：`8ad515ada1ca1f8572cd66aa948acb85379d838824bd11dfc0fc32e0eda19017`
- After PNG：`04bc6e50bd34fe27dfc9ea9206f72299758d8e040719a51d8be6c73f0b5471c7`

## 根因与修复

基线在快速启动失败时先发出 `startForegroundService()`，随后 OFF/FAILED 状态立即调用
`stopService()`，取消仍在排队的启动；Android 仍执行前台启动时限并杀死应用。

修复后：

1. 排队中的前台启动由 `OfficialForegroundServiceLaunchGate` 计数，OFF/FAILED 不再取消它。
2. 该命令先 `startForeground()`，再在释放闸门后重读协调器状态。
3. 非活动状态用 `stopSelf(startId)` 退出，不影响更新的排队启动。
4. 普通（非前台服务）命令继续只在运行状态活跃时进入前台。

公开 debug 构建不含私有 DSH runtime，因此修复后的可验证目标是：不闪退并诚实显示运行时未接入；
包含 DSH 的私有集成构建由独立交付负责。
