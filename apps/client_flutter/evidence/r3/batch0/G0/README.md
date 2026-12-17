# G0 · Android 私有嵌入试验（x86_64 已跑通：宿主浏览器链路 + 应用内链路；arm64 按指示跳过）

2026-12-17，基线 `99761415b8f83a34fdbccde5973d69796b61d285`。私有 x86_64 运行时与调试 APK 已构建、安装并启动；官方 DSH Web 界面在宿主浏览器中跑通
“安装 → 官方首屏 → 两轮历史会话 → 只读工具 → 获批写入 → 返回/重入 → 关闭一次”。应用内链路也已跑通（[应用内记录](data/in-app-trial.md)）：
应用内置 WebView 渲染官方首屏并核对同一会话，两轮会话、只读工具与获批写入由应用原生输入框完成；WebView 的“发送”在自动化触屏下未提交消息，
记为限制。arm64 真机按业主指示跳过，记为明确缺口、不声明 arm64 能力；鲸言同 UID 隔离仍只有静态核对。
**业主决定（2026-12-17，trigger `9f88e85a2de1716d7227ce5f54da1fe8`）：接受以宿主浏览器链路作为 G0 的证据基础并继续下一单元 G1（前置 G0、B1）。**
应用内置 WebView 与 arm64 真机作为已记录缺口保留，不据此声明能力。本次只增证据；回退只需撤销该目录。

## G0-01 构建来源与许可

[输入清单](inputs.json) 固定 Android DSH Go `ee03be9f5a72750c77372148007f22fa22af1e63`；[私有构建记录](data/private-build.json) 记录本次产物。

- 运行时：`runtime/build-runtime.sh x86_64` 在 Windows + Git Bash 上以记录在案的宿主移植执行，产出 `rootfs-x86_64.tar.xz`
  222332804 B、sha256 `fb84b4b14e2ecb775f6ec57f656549f93adb87c99426ecfcd7185ac24831e0a7`，解包 911.6 MiB、31,464 文件、836 个 ELF 全部 x86-64、0 警告，
  版本 `r17-dsh0.3.0-rc.2-node24.22.3-ubuntu24.04.5-9160fccc425a`。
- 应用：`flutter build apk --debug --flavor x64`（Gradle wrapper 改用 9.5.0，并跳过 Flutter 的 AGP 最低版本校验），
  产出 `app-x64-debug.apk` 399729794 B、sha256 `f92577fddf12767e846eb0ffbd8bba90be1bf670d3ba856b46e860c83eb65b44`，versionCode 12170017，native-code x86_64。
- 补丁与锁：Android 补丁集合 119 项、排除 32 项，补丁输入与报告哈希见 `data/private-build.json`；DSH npm lock 732 项、pnpm 11.28.5。
  Ubuntu 额外 deb 锁在本机以 `UPDATE_DEB_LOCK=1` 重新解析一次：仍是同样 27 个包名，版本来自 noble-updates；固定锁保留在私有缓存。
- 许可：主体 AGPL-3.0，七个上游包 MIT 0.3.0-rc.2，桥 MIT 0.4.0。完整源码、补丁、依赖、许可证与构建报告留在私有环境；公开仓库只含元数据。
- 上游独立发布的 arm64 APK（287,809,158 B，sha256 `38833f7310f538d1f66153f068a3588721a00c4072f8b698a1729b462913ca2a`）已完整下载并校验，
  可在 x86_64 AVD 上以 ARM 转译安装启动；它不是鲸言私有包，也不能替代 arm64 真机结论。

## G0-02 设备与失败阶段

[设备记录](device.json) 与 [试验记录](data/device-trial.json) 给出实测值；null 表示未执行或未测量。

| 目标 | 已知 | 缺口 |
|---|---|---|
| arm64-v8a 真机 | 有 arm64 基础环境锁；上游 arm64 APK 已校验 | 按业主指示跳过：不声明 arm64 能力，缺口保留 |
| x86_64 模拟器 | API 36 AVD，4 GB 访客内存；私有 x86_64 构建安装、解包、引擎启动、宿主浏览器链路与应用内链路均已跑通 | 应用内置 WebView 的“发送”未能在自动化触屏下提交消息，见 `data/webview-attempts.md` |
| 32 位 ARM | 普通包保持原制品检查 | 没有对应锁定运行时组合，私有能力不声明支持 |

失败阶段：首次启动引擎时模拟器宿主崩溃（qemu 异常 `0xc0000005`），并在应用打开“添加供应商”表单或模型选择器时再崩三次；
详见 [崩溃记录](data/emulator-crashes.md) 与 [WebView 尝试记录](data/webview-attempts.md)。中断的首次启动留下空的 profile 覆盖文件，DSH 以
`overlay /root/.dsh/profiles/web/cordis.patch.yml must be a top-level YAML array` 拒绝启动，删除 profile 目录后恢复。

## G0-03 隔离与文件代理

[静态核对](isolation-review.md) 仍有效。本轮运行观察（私有 x86_64 构建，guest 内 proot）：

- 引擎与应用同 UID 运行；工作区为 rootfs 内 `/root/workspace`，工具调用记录在会话日志中（`read`、`write`）。
- 访问模式切到“仅可查看”后，写入被拒绝：`[sandbox: file access denied under read-only mode]`；带
  `sandbox_permissions: workspace-write` 与理由重试时产生 `approval/asked`，人工选择“允许一次”后写入成功（`approval/decided: allowed-once`）。
- 本应用内不存在鲸言数据库、凭据或其他账号数据；**同一应用内对鲸言数据的隔离仍未验证**，受控文件代理与反例（跨账号、未授权对象、撤权、重复提交）均未实跑。

## G0-04 / G0-05 私有版规范差异

[追踪表](nfr-05-06-traceability.md) 记录差异与待验证项。本轮新增观察：

- NFR-05：引擎接受写在 profile 用户层里的回环 provider `baseURL`（`http://127.0.0.1:3425/v1`）并按其发起请求；
  应用内表单是否拒绝回环/私网地址未取得结论（表单打开期间模拟器崩溃）。官方页面与用户可填 provider URL 的边界仍未实现。
- NFR-06：本次 provider 密钥由 guest 内 `$DSH_HOME/.env` 明文解析，DSH 托管凭据同样以明文文件存放在应用私有数据中；
  与“手机自配项由 Keystore 保护、客户端不持钥”的原边界不同，未做离线、重启、换号、撤权与导出验证。

## G0-06 同档案复验顺序（本轮结果）

| 步骤 | 结果 | 证据 |
|---|---|---|
| 安装 | 通过（20.5 s，x86_64） | `data/device-trial.json` |
| 官方首屏 | 通过（宿主浏览器渲染私有运行时的官方 DSH Web） | `android/official-web-01-first-screen.png` |
| 带两轮历史的指定会话 | 通过（收到一 / 收到二） | `android/official-web-06-turn1-done.png`、`android/official-web-07-turn2-done.png` |
| 只读工具 | 通过（`note.txt` 第一行） | `android/official-web-08-read-tool.png`、`data/session-transcript.md` |
| 获批写文件 | 通过（只读拒绝 → 审批一次 → `g0-out.txt`） | `android/official-web-09-write-request.png`、`android/official-web-10-write-approved.png` |
| 返回 / 重入 | 通过（离开后重入，四轮历史完整） | `android/official-web-11-reenter-list.png` |
| 关闭一次 | 通过（进程结束、端口拒绝连接） | `data/device-trial.json` |
| 应用内链路（原生输入框 + 应用内置 WebView） | 通过（WebView 发送按钮自动化限制见记录） | `data/in-app-trial.md`、`data/webview-attempts.md` |
| 普通聊天不受影响 | 未验证（本次未改普通版代码） | 基线回归 |

指标：应用冷启动首帧 17,663 ms、就绪 20,350 ms；运行时安装 154 s（校验 6.5 s、解包 147.7 s）；引擎启动 prepare 812 ms、dsh 33.3 s；
应用 PSS 约 585–609 MB，引擎 node RSS 约 305–308 MB；APK 399,729,794 B，rootfs 222,332,804 B（解包 911.6 MiB），设备上 `files/runtime` 约 1.1 GB。
与同配置普通包的增量未测。

## 基线回归

按主分支 Git blob 核对两端应用、packages 和 tool 范围内排除 evidence 的 2,114 个文件，零差异、零缺失。Flutter 3.50.0，双端离线依赖锁检查。
宿主首轮 SQLite 本机库下载超时（exit 65，未执行用例），复用 B0 同版本原生依赖缓存后重试。下列命令在各自应用目录执行。

- `flutter test test/android_private_ai_agent_controller_test.dart test/android_private_ai_persona_v2_test.dart test/android_local_model_engine_test.dart`：21 passed
- `flutter test test/android_private_ai_chat_controller_test.dart`：26 passed
- `dart test -r expanded test/agent_event_bus_test.dart test/agent_scheduled_claim_test.dart test/agent_scheduled_delivery_test.dart test/agent_mcp_test.dart`：72 passed
