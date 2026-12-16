# G0 · 隔离与受控文件代理：静态核对（未运行验证）

状态：**仅静态核对，未在设备或运行时验证，不能作为隔离结论。** 依据 Android DSH Go 固定提交 `ee03be9f5a72750c77372148007f22fa22af1e63` 的源码。所引 4 个文件的 Git blob 已与固定提交树逐项比对一致：`DshProcess.kt`、`runtime_bridge.dart`、`dsh-go-bridge/lib/index.js`、`dsh-go-bridge/cordis.patch.yml`。文中行号以该提交为准。

## 1. 锁定源码中的事实、含义与边界

| 项目 | 源码事实 | 对鲸言嵌入的含义 / 边界 |
|---|---|---|
| 本机服务入口 | `DshProcess.kt:117,128,428–445,536–551`：端口从 3080–3100 或临时端口选取并绑定 `127.0.0.1`；从进程输出识别带 token 的 URL 后，确认端口可连才上报就绪，基址为 `http://127.0.0.1:<port>` | 每次启动有 token 和随机端口；这是本机 HTTP 鉴权，不是账号/授权边界。日志、通知、可分享链接与 WebView 地址须持续脱敏，并由 G2 验证换代/重放/未认证访问 |
| 启动方式 | `DshProcess.kt:88,93–111,134,219`：tawcroot 优先于 Direct，失败回退 proot，安全模式保持 proot；支持调用方传入额外 `-b host:guest` 绑定 | 三种方式都运行在应用自身 UID 下，不构成对同应用数据的 OS 级隔离；额外绑定列表需在完整源码/构建清单中逐项核对，本轮切片看不到完整列表 |
| 路由与桥 | `dsh-go-bridge/lib/index.js:14–16,225–295,436–475,583–592`：私有桥路由要求 WebServer 认可的 owner；旧宿主用 Host/Origin 与凭据校验兜底，并带 canary 自检；`/v1/usage/collect` 只接受环回来源 | 约束的是本机 Web 入口的访问者，不限制已授权 agent 的文件/命令工具；bridge 的 `dshGo` 能力还需 G4/G6 逐项核对 |
| 工作区与 SAF | `runtime_bridge.dart:249–251,312–317,740–748`；`RuntimeController.kt:60,213–216,312–317,331–362`：工作区在 rootfs 的 `/root/workspace`；可经 SAF DocumentsProvider 共享；rootfs 维护需停引擎且期间阻止启动 | SAF 只决定用户/系统看到的工作区；不证明 agent 的文件工具被限制在工作区。外部文件经何种路径进入执行端须实测 |
| 完整预设工具 | `cordis.patch.yml:11–53,56–230`：`dsh-go-companion` 无人设外工具；`dsh-go-companion-full` 挂载 bash、fs、fs-search、jobs、schedule、skill、goal、plan-mode、压缩、子任务、workflow、ask-user、todo、web、present、插件管理等 | 完整能力下 agent 可执行命令并读写 rootfs；鲸言必须使用独立预设（`jingyu-persona`）并隐藏/停用 DSH 伙伴预设；手机工具等按 G6 另核 |
| 凭据与日志 | `DshProcess.kt:413,530–534` 在输出泵中脱敏 key/token/secret/password 行；`dsh-credentials-local.diff` 属 Android 补丁集 | 说明有输出脱敏，不等于凭据不在 rootfs/日志/导出中泄漏；NFR-06 须单独验证 |

## 2. 鲸言必须补上的控制与反例（G1/G3/G4 验证项）

R3 要求“执行环境只获得授权工作区和工具，不直接持有鲸言数据库访问能力”，并明确独立进程、isolate 或 PRoot 单独使用均不足以证明文件隔离。静态核对没有发现 DSH Go 自身能提供该保证；以下控制与反例必须逐项实测：

1. **边界选择**：执行端与鲸言业务数据分离（独立 UID/应用或等价隔离），或只通过受控文件代理暴露合成工作区；鲸言数据库、Keystore 凭据、其他账号/AI 文件不进入 rootfs、绑定或 bridge 可达范围。桥/工具接口只接受对象 ID 与授权参数，不返回真实宿主路径。
2. **能力绑定**：每次文件/命令/工具调用核验账号、AI、授权代次、对象、操作与过期时间；只读工具不产生副作用；有副作用的调用绑定目标文件、内容和摘要并等待真人批准；取消、过期、撤权后不得执行。
3. **反例集**（合成 A/B 档案）：执行端读鲸言库或凭据路径失败；读 B 的会话/文件失败；未授权外部路径、`..`/符号链接/挂载点与 `/proc` 探测失败；未批准写、改内容后重放、重复提交均不产生未授权写入；撤权后旧任务/旧页面/旧会话不可继续；日志、通知、导出不含凭据或正文。
4. **证据**：每项记录提交、设备/ABI、前置状态、原始输出或脱敏截图、文件摘要前后对照与审批回执；仅凭“能打开官方界面”或“工具返回成功”不算通过。

## 3. 本轮未验证清单

- 未安装或运行私有构建；上述控制、反例、SAF 共享、额外绑定、路由守护、脱敏、工具预设隔离全部未运行验证。
- 未审计完整 `app/android` 与 `runtime/lib/rtbuild.py`（本轮只核对了已列文件的 blob 引用）；完整源码审计与 grep/清单核对留给 G1 起的实现工单。

## 4. 本轮运行观察（私有 x86_64 构建，2026-12-17）

- 引擎由应用在同一 UID 下以 proot 启动（本次私有构建不含 tawcroot），工作区为 rootfs 内 `/root/workspace`。
- 会话日志记录了工具调用与结果：`read`（只读）与 `write`（写入）；访问模式“仅可查看”下写入被拒并提示可升级，
  带 `sandbox_permissions: workspace-write` 与理由重试时产生 `approval/asked`，人工“允许一次”后写入成功（`approval/decided: allowed-once`）。
- 写入结果在 guest 内读回：`/root/workspace/g0-out.txt` = `g0-approved-write`（17 B）。
- 本应用内不存在鲸言数据库、凭据或其他账号数据，因此**不能**据此声称同一应用内的账号隔离成立；
  受控文件代理的账号/AI/授权代次/对象绑定与全部反例仍未实跑。
- 引擎由宿主脚本驱动、官方界面在宿主浏览器中打开；应用自身 WebView 的请求、流、上传与重连未验证。
