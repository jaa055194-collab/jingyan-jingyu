# G0 · Android 私有嵌入试验（未完成）

2026-12-16，基线 `99761415b8f83a34fdbccde5973d69796b61d285`。**停在构建准备阶段，尚不能放行 G1。** 当前可复核的是构建输入与模拟器环境。没有私有 APK、运行时隔离结论或设备端成功样本。本次只增证据；回退只需撤销该目录。普通版无需数据迁移或开关变更。

## G0-01 构建来源与许可

[输入清单](inputs.json) 固定 Android DSH Go `ee03be9f5a72750c77372148007f22fa22af1e63`。`v2.0.0` 指向 `1d00824abdc13aaec5f3e96c2fbe6e873042e27c`，比较到 pin 只改动 `docs/changelog.md`。上游独立发布的 arm64 APK 标称 287,809,158 B，下载中断，未校验、未安装；不能用作鲸言私有包或包体增量。

- 对固定提交递归 Git 树核对 20 个输入文件的 blob ID，再对下载字节计算 SHA-256。`treeIds` 是源码目录引用，`androidPatchesInOrder` 是补丁引用，不表示已下载全部源码或应用补丁。`series` 共 151 项；按 `pins.json` 的 Android 集合和顺序核对 119 项、逐项存在 0.3.0-rc.2 pin。不可把另外 32 项引入 Android。
- `runtime/build-runtime.sh` 默认 r17、Ubuntu 24.04.5、Node 24.22.3、pnpm 11.28.5。DSH npm lock v3 含根条目共 732 项。七个上游包的版本、MIT 声明与完整性来自锁文件；桥的包声明为 MIT 0.4.0。主体为 AGPL-3.0。各组件、SDK、名称与美术分别核对，不能把七项的许可扩大到整包。
- 私有环境应保存对应源码、补丁、依赖及许可证和最终构建报告；本轮全量归档未完成。分发或修改版网络交互前分别核对 AGPL 第 4–6、13 条及源码提供方式。公开证据仅含元数据。

## G0-02 设备与失败阶段

[设备记录](device.json) 的 null 表示未执行或未测量。Windows 主机缺少锁定脚本要求的 x86_64 Linux 构建环境，未产出 rootfs、JNI 库及私有应用；没有进入安装阶段。可在独立 Linux 工作区检出固定提交，核对清单后分别运行 `runtime/build-runtime.sh x86_64` 与 `runtime/build-runtime.sh arm64-v8a`（以脚本接受的 ABI 名为准），检查各自 `runtime/out` 下 manifest、ELF 报告、许可证与 rootfs 校验值，再做私有集成构建。构建输入与签名制品留在私有环境。

| 目标 | 已知 | 缺口 |
|---|---|---|
| arm64-v8a 真机 | 有 arm64 基础环境锁；B0 普通包此架构含 llama | ADB 未接真机；系统版本、WebView、原生加载和模型均待测 |
| x86_64 模拟器 | API 36 AVD，支持 ARM 转译；有 amd64 环境锁 | 转译不等于真机或原生运行。B0 的 x86_64 仅含 Flutter，私有运行时及 llama 待测 |
| 32 位 ARM | 普通包仍需保持原制品检查 | 没有对应的锁定运行时组合，私有能力不声明支持 |

## G0-03 隔离与文件代理：仅静态核对

上游 `DshProcess.kt` 选择启动方式；`runtime_bridge.dart:314–317,740–748` 区分工作区 SAF 共享与停机维护。完整预设还包含文件、命令与任务工具。SAF 共享开关只描述共享范围；独立进程、isolate、PRoot 均不能证明同一应用内的账号隔离。旧普通版执行限制保持有效。

私有试验须先证明执行端无鲸言库、凭据或其他账号的直接访问权。只给合成档案 A 的工作区，通过受控代理逐次核对账号、AI、授权代次、对象与操作；只读不产生副作用，写入须真人确认文件和内容摘要。用 B 的合成对象、未授权外部对象、取消和撤权作为对照，均应拒绝且无文件变化。核对审批回执、文件摘要及重复提交不多写。文件、命令、插件、子任务逐条取证；未证明隔离时不得接真实档案。

## G0-04 / G0-05 私有版规范差异（待验证）

- NFR-05（规格正文 v4.3，655–661）：专用官方 WebView 需连接当次本机服务，与原本机组件限定 IPC/SDK 存在冲突。候选例外仅限当前官方页面，不能扩大到 provider URL。保留普通 `jingyu_net_guard`，检查外链、跳转、取消及换代后的页面失效。严格遵循原条款时另验原生消息端口方案的请求、流、上传及重连。
- NFR-06（663–664）：本机 BYOK 与客户端不持钥的原边界不同。由本机业务服务代发，Keystore 保护手机自配项，界面与工具仅用配置标识或结果；远端凭据留在宿主。离线建档、重启、换号、撤权、日志与导出均待验。上述差异不构成放宽普通版要求的批准。

## G0-06 同档案复验顺序

逐 ABI 记录提交、包摘要和模型。安装后从关闭态启动，分别计解包、服务就绪、官方首屏；指定合成会话核对两轮首末历史和实际 ID，定位时不发送。运行只读工具，等待人工批准写入并读回摘要。返回鲸言核对草稿和阅读位置，重入同一会话，关闭后核对进程、监听、通知和页面释放。每步保存脱敏截图或录屏；记录失败阶段、回退、清理耗时、全进程峰值 PSS 和同配置普通包的增量。以上全部未跑，不能据此认定普通聊天与运行时共存通过。

## 基线回归

按主分支 Git blob 核对两端应用、packages 和 tool 范围内排除 evidence 的 2,114 个文件，零差异、零缺失。Flutter 3.50.0，双端离线依赖锁检查。宿主首轮 SQLite 本机库下载超时（exit 65，未执行用例），复用 B0 同版本原生依赖缓存后重试。下列命令在各自应用目录执行。

- `flutter test test/android_private_ai_agent_controller_test.dart test/android_private_ai_persona_v2_test.dart test/android_local_model_engine_test.dart`：21 passed
- `dart test -r expanded test/agent_event_bus_test.dart test/agent_scheduled_claim_test.dart test/agent_scheduled_delivery_test.dart test/agent_mcp_test.dart test/agent_owner_files_test.dart test/agent_read_tools_test.dart test/agent_write_policy_test.dart`：未取得通过结果，不能计入通过数
- `flutter test -r expanded test/android_private_ai_chat_controller_test.dart`：26 passed
