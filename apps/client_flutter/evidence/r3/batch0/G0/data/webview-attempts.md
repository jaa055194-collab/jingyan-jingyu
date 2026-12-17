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

## 尝试 6（成功）：宿主 GPU + 关闭 Vulkan

- 启动参数：`-avd jy-street3d -accel on -gpu host -feature -Vulkan -no-snapshot -memory 4096 -cores 4 -no-audio -no-boot-anim`（可见窗口）。
- 应用正常渲染；引擎由应用启动（prepare 51 ms、dsh 20.9 s）；打开菜单抽屉、供应商/模型目录均未再触发宿主崩溃。
- 通过官方深链 `dshgo://open/interface` 打开“界面”设置（避开抽屉），把首页切到 Web：应用内置 WebView 渲染官方 DSH Web 首屏，
  工作区与模型可选，会话可创建。
- 应用内置 WebView 中的“发送”按钮在自动化触屏下未提交消息（DOM 有文本、会话日志无 user/message；点按、长按、IME 回车、
  Ctrl+Enter 均无效），因此两轮会话、只读工具与获批写入改由应用原生输入框完成，再在应用内置 WebView 中打开同一会话核对历史与重入，
  最后从应用引擎页停止引擎。

## 外部咨询（GPT大人，2026-12-17 10:11）

- 建议要点：优先排查宿主图形渲染链路，其次是 Flutter 界面与引擎的资源竞争，PRoot 暂列第三；第一轮先换宿主 GPU 加速并关闭 Vulkan；
  应用侧建议先让 Flutter 宿主页完成首帧、再启动引擎、就绪后创建 WebView，并通过官方设置入口切换网页模式，避开引擎运行时打开菜单抽屉；
  Direct 暂缓；Chrome 403 属访问授权问题，不作为内置 WebView 的判据。
- 我方核对：故障桶分组与“蓝屏为历史报告”两点已自行用 Windows 事件与启动时间核实并采纳；Direct 的失败原因由应用日志证实
  （`launch method: direct-glibc` → `DSH exited with code 159` → `killed by the system's syscall filter (SIGSYS)` 后回退 proot）；
  第一条模拟器建议已采纳并生效。
