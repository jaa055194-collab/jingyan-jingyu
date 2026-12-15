# 宿主与 Android 兼容性：旧本机服务器、状态脚本与媒体边界

核查基线：`main 21a0d23`。这里的「本机作服务器」指 Windows 上运行本仓库的 Dart `apps/host`，不是重写前的旧技术栈。

## 1. 结论

- **旧桌面启动脚本可以继续用，但它启动的宿主源码必须升级。** 脚本与浏览器状态页只负责启动、健康检查和本机指标展示；它们不是 Android 的数据平面，也不会把旧宿主自动变成新宿主。
- **同一套 Dart 宿主的旧数据目录可以沿用。** 停止旧宿主后，用当前源码和原 `JINGYU_DATA_DIR` 启动，SQLite 会按追加 migration 升级。不要重新初始化非空目录，不要把新数据库再交给旧二进制运行。数据库密钥受当前 Windows 用户/机器保护，不能把整个目录当作可随意搬到另一台电脑或另一 Windows 用户的便携包。
- **只换 Android、不升级第一期旧宿主，不等于当前完整版兼容。** 基础登录或文字聊天可能仍有共同契约，但后续群工具、朋友圈、实时语音、陪伴、便利贴等路由在旧快照中并不存在。
- **重写前的 AstrBot / SnowLuma / OneBot 等旧栈不能直接适配。** 当前 Android 需要 `/api/v1`、邀请码/账号登录、设备 token 与 Bearer 会话；旧架构兼容和旧数据导入明确不在本项目范围内。

## 2. 本次补齐的兼容性问题

1. 新增公开 `GET /api/v1/host/compatibility`，返回 `hostVersion`、`protocolVersion` 和已装配 `modules`。它只用于部署核对，不暴露 `/host` 管理详情中的服务清单或宿主机身份。
2. Android 刷新会话时，旧同协议宿主若没有 `GET /api/v1/host`，现在按 `isHostMachine=false` 继续核心聊天刷新；真正的传输错误和 5xx 仍会进入离线/失败状态。
3. `GET /api/v1/attachments/{attachmentId}` 新增可选 `includeExtractedText=false`。Android「附件元数据」页显式只取元数据，避免无意义地解密和传输正文；旧宿主若仍返回 `extractedText`，客户端只忽略该字段，不展示、不保留，其他未知字段仍严格拒绝。
4. 转写失败分类也复核过：当前 `VoiceGateway.transcribeAudio` 把厂商失败转为 degraded，路由据此返回 503；没有改变这条既有契约。

## 3. 桌面状态脚本如何升级

状态脚本配置中的三项要分开看：

- `hostLauncher`：指向**当前宿主包**的 `start-host.ps1`，这是需要更新的一项；
- `hostDataDirectory`：沿用原数据目录，不因升级而换空库；
- `hostPort` / `dashboardPort`：可保持原值，宿主与状态页端口不能相同。

升级步骤：

1. 在旧宿主窗口按 `Ctrl+C`，确认只停止宿主，不删除数据目录；为升级前的数据目录保留一份停止状态下的备份。
2. 部署当前源码/候选包，把状态脚本配置的 `hostLauncher` 改为新包的启动脚本。不要重新运行初始化脚本覆盖原库。
3. 双击原桌面脚本。它已经运行时不会重复启动宿主；若它仍打开旧功能页面，首先检查 `hostLauncher` 是否还指向旧包。
4. 在宿主电脑核对：

```powershell
Invoke-RestMethod http://127.0.0.1:8787/api/v1/health
$compatibility = Invoke-RestMethod http://127.0.0.1:8787/api/v1/host/compatibility
$compatibility.protocolVersion
$compatibility.modules
```

旧宿主没有 compatibility 路由时会得到 404，这本身就是需要升级宿主的信号。`hostVersion` 不能单独证明功能齐全，应同时核对模块。

常用模块对照：

| Android 能力 | 至少需要看到的宿主模块 |
|---|---|
| 登录、基础会话与消息 | `accounts`、`messages`、`social` |
| 群投票/接龙/待办/相册/文件/日历 | `group_tools` |
| 朋友圈 | `moments` |
| 语音朗读、转写与音色档案 | `voice`；厂商仍须另做本机配置 |
| 实时通话与群语音房 | `voice`、`voice_sessions` |
| 记忆陪伴与统一收件箱 | `companion` |
| 便利贴 | `sticky_notes` |
| 3D 世界 | `world` |

跨设备网络要求不变：宿主可以继续只监听 `127.0.0.1`，Android 通过受信 HTTPS 的 Tailscale Serve 或私有反向代理访问。Android 会拒绝 `http://<LAN 或 tailnet IP>`，不能因为旧脚本在本机可打开就跳过 HTTPS。

## 4. 语音、图片与视频压力：能和不能据此推断什么

- 浏览器状态页只请求健康状态和本机指标，**不转发 Android 的语音、图片或视频字节**。因此它不是媒体流量的代理瓶颈。
- 状态页会只读查询 SQLite，并扫描数据目录计算文件大小；扫描有文件数上限，超过后不把部分结果冒充总大小。大量媒体文件时仍可能增加本机磁盘/CPU 采样开销，这与媒体业务本身的开销要分开观察。
- 当前宿主附件上传有明确上界：单文件声明最大 128 MiB、建议分片最大 512 KiB、每账号最多 3 个 pending 上传；图片/语音预览有 8 MiB 上限。大文件完成时流式计算摘要，只有不超过 4 MiB 的附件才尝试正文抽取。
- 语音消息格式（v4.3 协议修订）：Android 录音与聊天留存为 16 kHz 单声道 16-bit PCM WAV（≤60 s、≤2 MiB，与转写输入一致）；AAC-LC `.m4a` 仅作历史/其它来源容器兼容读取与播放，不转写、不转码。契约常量与新旧端兼容矩阵见 [语音消息格式契约](voice-message-format.md)。
- 实时语音还需要当前宿主的 WebSocket 会话、模型/ASR/TTS 配置及受信 HTTPS 反代正确支持升级请求。旧状态脚本本身不提供这些能力。
- 视频作为附件有存储与配额路径，不等于完整视频消息播放、转码或流式分发已经验收。本核查没有做真实手机、公网模型、长时间通话或高并发媒体压力测试，不能据单元测试推断生产性能。

## 5. 可复查证据

同场景、同视口的修复前后 Flutter 截图和复跑命令见 [`apps/client_flutter/evidence/host-android-parity/README.md`](../apps/client_flutter/evidence/host-android-parity/README.md)。回归用例分别位于 `apps/host/test/host_test.dart`、`apps/host/test/attachments_test.dart`、`apps/client_flutter/test/chat_pins_ui_test.dart` 与 `apps/client_flutter/test/attachment_api_test.dart`。

