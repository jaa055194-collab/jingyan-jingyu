# G0 应用内置 WebView 链路：本机尝试记录（2026-12-17）

结论：在本机模拟器（AVD `jy-street3d`，API 36 x86_64，WHPX）上，应用与引擎同时运行时原生界面无法稳定渲染或宿主进程崩溃，
应用内置 WebView（`LocalWebScreen` / 网页模式）路径未能验证。宿主浏览器链路是当前唯一可复核的完整链路。

| 序号 | 尝试 | 结果 |
|---|---|---|
| 1 | 引擎由应用以 proot 启动后，点开菜单抽屉 | 模拟器宿主 `qemu-system-x86_64-headless.exe` 崩溃（`0xc0000005`），第 5 次 |
| 2 | 写 `directEngine=true`（运行时 manifest `directEngine.schema=2`）改用 Direct 引擎 | 应用黑屏、引擎未启动；偏好已还原 |
| 3 | 写 `flutter.ui.mode=web` 让应用直接进入网页模式 | 应用黑屏、无焦点窗口、引擎未启动；偏好已还原 |
| 4 | 关闭硬件加速（`-accel off`） | 宿主机出现蓝屏事件，放弃 |
| 5 | 设备 Chrome 打开引擎地址（带启动 token） | 引擎返回 403，token 交换未完成；且不是应用自身 WebView |

补充：

- 08:42–08:49 期间应用原生首页可正常显示（引擎由应用启动，startup prepare 847 ms、dsh 41.3 s），说明应用与私有运行时本身可用；
  崩溃点在应用向运行中的引擎请求供应商/模型目录或打开菜单时。
- 宿主崩溃明细见 `emulator-crashes.md`（含前 4 次）。
- 截图：`android/app-black-screen.png`（应用黑屏）、`android/device-chrome-forbidden.png`（设备浏览器 403）。

未做：应用内 WebView 的官方首屏、会话、工具、审批，以及应用内的返回/重入/关闭。
