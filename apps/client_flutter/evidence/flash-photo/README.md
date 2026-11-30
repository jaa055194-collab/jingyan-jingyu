# 阶段六：闪照（FR-20 / 决策 C-6）—— 证据

**状态：After 捕获已完成（headless widget render）。** 闪照是纯新增界面（聊天 composer 的「闪照」动作、
全屏查看 dialog、已焚毁占位），基线（rebase 后 PR 基底 `043c5e0`；旧基线 `fa83b0a` 同样）无此入口，
无法提供 Before 对照；README 如实说明「基线不可达」。

## 场景

| 场景 | 界面类型 | Before | After | 说明 |
| --- | --- | --- | --- | --- |
| 闪照打开 dialog（合成图 + 倒计时 + 关闭） | 纯新增 | 基线不可达 | [after-flash-photo-dialog-390x844-light.png](<after-flash-photo-dialog-390x844-light.png>) | `flash-photo-dialog` / `flash-photo-viewer` / `flash-photo-image` / `flash-photo-close` / `flash-photo-countdown` |
| 聊天页闪照占位/查看/已发送 + composer 闪照动作 | 既有界面改动（composer 动作）+ 新增气泡 | 基线不可达 | 见 [群工具证据 after-chat-group-flash-voice](../group-tools/README.md) | `flash-hint-<id>` / `open-flash-<id>` / `flash-sent-<id>` / `send-flash-photo` |

## 证据约定

- 视口 **390 × 844 logical，DPR 1，浅色**；字体 SimHei + Flutter Material Icons；fixture 为合成图片
  （`ui.PictureRecorder` 现场绘制的 320×320 蓝色 PNG），不读取本机图片。
- 驱动：`evidence/group-tools/group_tools_after_capture_test.dart`（after-only），
  `CAPTURE_OUT=<dir>`；该驱动同一次运行还产出群工具/语音转写证据。
- 截图使用 `expiresInMs=60000` 的**捕获专用长窗口**避免 dialog 在截图前自动 pop；真实宿主窗口是 **5000 ms**
  （生产倒计时文案为「闪照将在 5 秒后销毁」）。
- 复现命令与字体/依赖 SHA-256 见 [群工具证据 README](../group-tools/README.md) §4/§5。

| 工件 | 值 |
| --- | --- |
| PNG | [after-flash-photo-dialog-390x844-light.png](<after-flash-photo-dialog-390x844-light.png>) |
| 尺寸 / 大小 | 390 × 844 / 11,686 B |
| SHA-256 | `3F1FC4D5C50FC70246C15E5282BEC2DBA6D567FE8285E94B86B4EB305939F4CC` |
| 驱动 SHA-256 | `E52806ACE24F2AE39302B9E5B86485C6C4C98216B45F7D69D612FC917A92BE10`（after-only 驱动） |

## 诚实限制

1. **Headless widget 渲染，不是真机截图**。5 秒焚毁只验证客户端状态机与倒计时显示；真实设备上的
   字节清除、内存/磁盘残留、截屏检测不在本切片（Android 无可靠截屏检测 API，契约 §8.5）。
2. `expiresInMs=60000` 仅为截图窗口；生产值为 5000，不能拿截图里的「60 秒」当产品行为。
3. 闪照字节只在显式打开时由宿主下发（`POST .../flash`），本证据未连接真实宿主，未验证网络/授权/一次性状态。
4. 真机（<redacted-device>）在证据捕获期间未连接；候选 APK 在模拟器上的冒烟只到「登录并进入群聊」
   （最终 APK `AA7424F7…` 重装后登录一次成功，但 App 仍为「离线」；群工具入口诚实显示
   「宿主未连接，群工具需要在线使用。」），闪照打开/焚毁未在设备上走通（详见
   [群工具 README](../group-tools/README.md) §3/§7 与 `<ticket>/verify/PHASE-B-record.md`）；不声明设备验收。

> **二次 rebase 说明（2026-11-30）**：main 前进到 `478a4ac`（PR #205 阶段七语音与通话）后本目录 PNG 在
> `baseline-478a4ac` 与 rebase 分支（`7f066cc`）重摄；**全部 PNG 与上一次证据逐字节一致**。
> 最终候选 APK 为 `478a4ac`-rebase HEAD `7f066cc` 构建：`AA7424F7…` / 163,167,843 B（模拟器安装/启动/登录一次成功、仍离线，闪照未在设备上走通）；全量测试（Lead）client 2183/3/20（20 个为 main `478a4ac` 既有失败）、host 2103/17/0；host_smoke 二次 rebase 后 77/77。
