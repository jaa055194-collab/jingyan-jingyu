# G0 · Android 私有嵌入试验（未完成）

2026-12-16；基线 `99761415b8f83a34fdbccde5973d69796b61d285`。**结论：停在构建准备阶段，没有私有 APK 和设备端通过样本，不能放行 G1。**

本次只增 `apps/client_flutter/evidence/r3/batch0/G0/` 证据文件，不改变生产代码、界面、依赖、配置或数据；回退只需撤销本目录，无需迁移。当前可复核的是构建输入与模拟器环境。未测项保持“未验证”，不以静态核对、上游发布包或模拟器 ARM 转译代替真机结果。

## G0-01 构建锁定与许可（部分核对）

[输入清单](inputs.json) 固定 Android DSH Go `ee03be9f5a72750c77372148007f22fa22af1e63`。`v2.0.0` 标签指向 `1d00824abdc13aaec5f3e96c2fbe6e873042e27c`；GitHub compare 显示从该标签到 pin 只改 `docs/changelog.md`（+66/−22 行）。发布产物由前一提交构建，与 pin 的代码/构建输入相同，但上游只发布 arm64 APK（标称 287,809,158 B）。本次下载到 6,150,389 B 后连接中断，未校验、未安装；它也不能代替鲸言私有包或包体增量。

- 以固定提交的递归 Git 树（12,800 个条目）核对 20 个关键输入的 blob 引用，再对落地字节计算 SHA-256（`verifiedInputsSha256`）。119 个 Android 补丁文件的 Git blob 引用记录在 `androidPatchesInOrder`，5 个目录的 tree 引用记录在 `treeIds`（私有清单另保留 172 个相关 blob 的引用）；这不表示已下载全部源码或已打补丁。
- 补丁：`runtime/patches/series` 共 151 项（含 OHOS 条目）；Android 构建按 `pins.json` 的 `targetSets.android` 取 119 项，顺序与集合已核对，逐项存在 `0.3.0-rc.2` 的 before/after pin。其余 32 项不得进入 Android 包。
- 工具链 pin（`runtime/build-runtime.sh`，r17）：DSH `0.3.0-rc.2`、Ubuntu 24.04.5、Node 24.22.3、pnpm 11.28.5、Python 3.12.15。`runtime/locks/dsh-0.3.0-rc.2/package-lock.json` 为 lockfileVersion 3，含根条目共 732 项；`ubuntu-noble-amd64.json` 与 `ubuntu-noble-arm64.json` 均存在。
- 许可：主仓 `LICENSE` 为 AGPL-3.0；`runtime/bridge/dsh-go-bridge` 自声明 MIT 0.4.0；`packages/dsh_client` 为纯 Dart 客户端。锁文件中 7 个上游包（dsh、dsh-agent-loop、dsh-llm、dsh-llm-pi-ai、dsh-web-app、dsh-api-session-controller、dsh-tool-skill）版本均为 `0.3.0-rc.2`、许可 MIT，并记录 integrity。七项 MIT 不能外推到整包，整体仍按 AGPL-3.0 留存与使用。SDK、示例、名称与美术分别留档。私有环境应保留对应源码、补丁序列、依赖锁、许可证与构建报告；本轮未完成全量归档。公开仓只放元数据与证据；对外分发或修改版网络交互前另按 AGPL 第 4–6、13 条核对。
- 主机为 Windows（无 WSL/Docker/Linux）。`runtime/build-runtime.sh` 要求 x86_64 Linux 主机（脚本第 2–5、99–100 行），因此本轮未产出 rootfs、JNI 库或私有 APK，也未执行 `patch-dsh`。iOS/OHOS 不在 G0 范围。

## G0-02 ABI 矩阵（均未验证）

[设备记录](device.json) 中 `null` 表示未执行或未测量。模拟器实际启动并核对：AVD `jy-street3d` 为 Android 16/API 36、x86_64，`ro.product.cpu.abilist=x86_64,arm64-v8a`、`ro.dalvik.vm.native.bridge=libndk_translation.so`、WebView 133.0.6943.137。这只说明后续可尝试安装 ARM 转译包，不是安装或运行通过。ADB 未连接实体设备。

| 目标 | 已知 | 缺口 |
|---|---|---|
| arm64-v8a 真机 | 上游有 arm64 基础环境锁；B0 普通包 arm64 含 llama 原生库 | 无实体设备；系统版本、WebView、发行版 rootfs、原生加载和本地模型均未测 |
| x86_64 模拟器 | API 36 AVD 支持 ARM 转译；上游有 amd64 环境锁；B0 普通包 x86_64 仅有 Flutter 库 | 转译不等于真机或原生运行；未构建 x86_64 私有包，私有运行时与 llama、WebView 未测 |
| 32 位 ARM | 普通包仍走既有制品检查 | 锁定组合只有 x86_64 与 arm64（脚本与锁）；私有不声明支持，单列缺口 |

## G0-03 隔离与受控文件代理（仅静态核对）

详见 [isolation-review.md](isolation-review.md)。锁定源码显示：DSH Go 以应用自身 UID 经 proot/direct/tawcroot 在应用私有 rootfs 内启动 `dsh web`，只监听 `127.0.0.1` 并以每次启动 token 认证（`DshProcess.kt:97–138,428–445,536–551`）；`dsh-go-bridge` 的路由守护检查 Host/Origin/凭据，私有路由要求 WebServer 认可的 owner（`index.js:14–16,225–295,436–475,583–592`）；`/root/workspace` 可经 SAF 共享，rootfs 维护需停引擎并阻止启动（`runtime_bridge.dart:249–251,312–317,740–748`；`RuntimeController.kt:213–216,312–317,331–362`）；完整预设挂载 bash、fs、jobs、schedule 等工具（`cordis.patch.yml:11–53,56–230`）。

这些都不是“执行端不接触鲸言数据”的隔离证明：同一应用 UID 下的独立进程、isolate、PRoot 均不足以证明文件隔离，SAF 共享也只描述工作区可见性。执行端必须只拿到授权工作区与受控工具，不直接持有鲸言库、密钥或其他账号/AI 数据；受控文件代理的权限绑定与反例见 [isolation-review.md](isolation-review.md) §2。本轮未运行验证。

## G0-04 / G0-05 私有版规范差异（未验证）

逐条追踪见 [nfr-05-06-traceability.md](nfr-05-06-traceability.md)。

- **NFR-05**（规格正文 v4.3，第 655–661 行）：R3 官方页面入口需要应用内官方 WebView 连接当次本机服务，与“本机组件不构造 `http://127.0.0.1:…`”的原条款存在差异。候选处理仅限当前受控官方页面，与用户可填 provider URL 分离；普通出站仍走 `jingyu_net_guard`；保留两项要求的追溯，并核对受控页面、外链、导航、取消、换代失效。若必须严格保留原条款，首批须另验原生消息端口代理的完整请求、流、上传与重连。当前是待评审的差异记录，不是已批准偏离。
- **NFR-06**（第 663–664 行）：手机 BYOK 由本地业务服务代发，凭据由 Android Keystore 保护；界面、日志、工具、导出只看配置标识或结果，远端宿主凭据留在宿主。DSH 运行时另有 provider/凭据配置与官方设置入口，必须限制在鲸言已授权模型，且不能把密钥暴露给界面、日志、工具或导出。离线建档、重启、换号、撤权与导出测试均未执行。

## G0-06 同档案首轮验收（未开始）

**实际失败阶段：构建准备阶段（私有构建产物缺失），尚未到安装。** 未测得冷启动、峰值内存、包体增量、清理耗时或回退耗时；上游 APK 标称大小不能代替。按排单，逐 ABI 用同一合成档案执行：安装 → 官方首屏 → 带两轮历史的指定会话 → 只读工具 → 获批写文件 → 返回/重入/关闭一次；同步记录失败阶段与兼容回退。定位会话时不发送输入；审批只等真人确认。原始脱敏截图/录屏、日志、进程/端口/通知/页面释放记录与全进程 PSS 一并留存。

普通聊天不受影响：本次只新增证据文件，无生产改动；普通版基线回归通过（下节）。但“嵌入式 DSH 运行时与普通聊天、服务开关共存”未在设备上验证。

## 基线现有测试

- 源码核对：按主分支 `99761415` 的 Git blob 逐一校验 `apps/host`、`apps/client_flutter`、`packages`、`tool` 内排除 `evidence` 的 2,114 个文件，0 差异、0 缺失。GitHub compare 显示 `6268097e` → `99761415` 仅新增 B0 证据与 O1 文档，因此被测源码与 main 的应用源码一致。
- 工具链：Flutter 3.50.0 / Dart 3.14.0；双端 `pub get --offline --enforce-lockfile` 成功。
- 宿主：`dart test -r expanded test/agent_event_bus_test.dart test/agent_scheduled_claim_test.dart test/agent_scheduled_delivery_test.dart test/agent_mcp_test.dart` → **72 passed**（exit 0）。首次运行因宿主 `sqlite3` 原生依赖 hook 下载 GitHub 发布资产超时（exit 65，未执行用例）；复用 B0 同版本已缓存 hook 产物（`sqlite3.dll`、`onnxruntime.dll`）后重跑通过。
- 客户端：`flutter test test/android_private_ai_agent_controller_test.dart test/android_private_ai_persona_v2_test.dart test/android_local_model_engine_test.dart` → **21 passed**。
- 客户端补充：`flutter test test/android_private_ai_chat_controller_test.dart` → **26 passed**。
- 以上只是普通版基线回归，不覆盖 DSH 私有运行时、官方 WebView、桥、工具调用、授权审批或 Android 安装。另尝试的 3 个宿主文件（`agent_owner_files_test`、`agent_read_tools_test`、`agent_write_policy_test`）在停止前通过 112 项但未跑完，不计入通过数。

## 结论与未完成项

- 已核对：pin 与发布标签关系、20 个输入文件 SHA-256、119 个 Android 补丁引用、依赖锁、许可元数据、模拟器环境、普通版回归（21 + 26 + 72 passed）。
- 未验证：私有构建与产物摘要、隔离与受控文件代理、ABI 安装运行、NFR-05/06 实际行为、G0-06 全部步骤、性能与内存、普通聊天与运行时共存。
- 解除阻塞所需：独立 x86_64 Linux 构建环境（生成 x86_64 与 arm64 rootfs 及私有 APK，留存构建报告与源码/许可归档）与 arm64 真机。之后按 G0-06 逐 ABI 补测，并回填 [device.json](device.json)。
- 下一单元按 R3 排单为 **G1（安装与开关状态机）**，其前置是 G0、B1；G0 未验收，G1 不得把本记录的未测项当作通过。
