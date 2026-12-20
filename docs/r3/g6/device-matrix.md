# R3/G6 · 设备与 ABI 矩阵（四层状态分别记录）

> 口径（GPT大人 2026-12-21）：**安装成功 ≠ 界面可见 ≠ 工具注册 ≠ 端到端通过**，四层独立判断、不互相推导；状态用「通过 / 失败 / 未验证 / 不适用」，后两种必填原因；缺实测数据的指标直接写「未测」，不得用空值或推算冒充。
> 锁定基线：Android DSH Go pin `ee03be9f5a72750c77372148007f22fa22af1e63`，引擎 DSH `0.3.0-rc.2` + 119 项 Android 补丁（G0 `inputs.json`；本单 `inputs.json` 复核一致）。

## 1. 四层状态判定（本单采用）

| 层 | 通过需要什么证据 | 不算通过 |
|---|---|---|
| 安装 | 构建版本、APK/运行时摘要、设备 ABI、安装及解包结果 | 仅编译出 APK；只校验哈希未安装 |
| 界面可见 | 对应构建实际入口截图或录屏，能定位页面与控件 | 注入替身 surface；仅加载本地样例页 |
| 工具注册 | 对应会话/预设的运行时注册快照、MCP `tools/list` 或可定位的实际调用记录 | 只在 `cordis.patch.yml` 声明；自研 `flutter_agent_harness` 17+1 工具 |
| 端到端通过 | 同一构建、设备、执行路径完成操作，有真实结果或可核验副作用、审批与失败恢复证据 | 只打开官方界面；工具返回成功但无审批/回执 |

## 2. 设备/ABI 矩阵（锁定版原生 DSH Go 运行时）

| 环境 | 安装 | 界面可见 | 工具注册 | 端到端 | 证据 | 限制 / 未验证 |
|---|---|---|---|---|---|---|
| **x86_64 Android API 36 模拟器**（AVD `jy-street3d`，4 GB，WebView 133，宿主 GPU + Vulkan off） | **通过**：`adb install -r` 20.5 s，`primaryCpuAbi=x86_64`；APK 399,729,794 B sha256 `f92577fd…`；运行时 `r17-dsh0.3.0-rc.2-node24.22.3-ubuntu24.04.5-9160fccc425a`（399 MB APK / 222 MB rootfs） | **通过（仅 G0 私有试验构建）**：官方 DSH Web 首屏在宿主浏览器与应用内 WebView 渲染。**鲸言私有集成版内嵌官方页未验证**（G2 用本地样例页） | **部分通过**：G0 会话日志实际出现 `read`/`write` 工具调用与 `/permission` 命令；full 预设其余工具未逐一实测；鲸言 `jingyu-persona` 下注册未验证 | **通过（仅原生 DSH Go 自身链路，G0 私有构建）**：安装→官方首屏→两轮历史→只读工具→获批写（只读拒绝→审批一次→`allowed-once`）→返回/重入→关闭（进程结束、端口拒绝）；**鲸言入口整链未验证** | `apps/client_flutter/evidence/r3/batch0/G0/README.md`、`device.json`、`data/device-trial.json`、`data/session-transcript.md`、`data/in-app-trial.md`、`data/webview-attempts.md` | 应用内 WebView「发送」自动化触屏未提交消息（G0 `data/webview-attempts.md`）；设备浏览器打开引擎地址 403（`android/device-chrome-forbidden.png`）；打开「添加供应商」表单/模型选择器曾致 qemu 崩溃（`data/emulator-crashes.md`，改 GPU 后未复现）；G2 真实 WebView 走查页面为 `assets/testing/official_web_fixture.html` 本地样例页（画面标注非官方页） |
| **Windows x64 公开环境**（本机，无 Android 设备） | 不适用（非目标 ABI；公开层只做静态清点与宿主/客户端测试） | 不适用 | 不适用（无 DSH 运行时） | 不适用 | 本单静态清点 + `tool/audit_r3_g6.py` 复核 + G1–G5 公开层测试证据 | 不能据此声明任何真机/私有 DSH 能力；`official_runtime_host` 默认 `runtime_unavailable` |
| **arm64-v8a 真机** | **未验证**：按业主指示跳过（无 arm64 硬件，不声明 arm64 能力）；上游 arm64 APK（287,809,158 B）已校验但非鲸言私有包，不能替代真机结论 | **未验证** | **未验证** | **未验证** | G0 `device.json`（`failureStage: skipped-per-owner-instruction`）；G3c `native-build.json` | `jingyu_llama_android` ARM64 原生库仅编译/链接/符号校验（NDK 28.2、android-26、`arm64-v8a`），本机 Windows x64 无法加载，未跑真实 GGUF 推理 |
| **armeabi-v7a**（32 位 ARM） | **不适用 / 私有能力不支持**：`unsupported-runtime`，无对应锁定运行时组合 | 不适用 | 不适用 | 不适用 | G0 `device.json`（`failureStage: unsupported-runtime`） | 普通 APK 保持原制品检查，单独记录；不声明私有能力 |

## 3. 设备运行记录（缺测项如实写「未测」）

| 记录 ID | 构建 / 运行时版本 | 预设 | 模型及量化 | 网络条件 | 授权条件 | 冷启耗时 | 首字延迟 | 内存峰值 | 工具成功率 | 备注 |
|---|---|---|---|---|---|---:|---:|---:|---:|---|
| `G0-x86_64-AVD` | 私有 x86_64 构建 `r17-dsh0.3.0-rc.2-node24.22.3-ubuntu24.04.5-9160fccc425a`；APK sha256 `f92577fd…` | 原生 DSH Go 默认/`dsh-go-companion-full`（G0 验证用 full 类工具；具体激活预设名未记录） | 未测（G0 未记录模型名；使用本地回环 provider） | 联网（本地回环 `127.0.0.1:3425`） | 新档案；只读→`workspace-write` 升级审批一次 | 首帧 17,663 ms；就绪 20,350 ms | **未测** | 应用 PSS 约 585–609 MB（`device.json` 峰值 623,602 KiB）；引擎 node RSS 约 305–308 MB | **未测**（仅记录 `read`/`write` 两次调用成功，未统计总体成功率） | G0 是独立私有试验构建，不是鲸言私有集成版；应用内置 WebView 发送自动化未成功 |
| `G2-x86_64-AVD` | debug APK + 本地样例页（非官方 DSH 页面） | 不适用（壳层测试） | 不适用 | 离线/本地 | 无 | **未测** | **未测** | **未测** | **未测** | 证明壳层/真实 WebView 容器/桥接/返回/重入/关闭；4 项集成测试通过 |
| `G3c-native-build` | `jingyu_llama_android` ARM64 Release（NDK 28.2 / android-26） | 不适用 | Qwen2.5-0.5B-Instruct Q4_K_M（2048 ctx，仅构建目标，未真机加载） | 不适用 | 不适用 | **未测** | **未测** | **未测** | **未测**（公开层工具调用为确定性 fixture） | 未在设备运行 |
| `arm64-v8a` 真机 | — | — | — | — | — | **未测** | **未测** | **未测** | **未测** | 按业主指示跳过；不声明 arm64 能力 |

## 4. 能力 × 设备覆盖（重点能力在哪些目标上验证过）

| 能力 | x86_64 AVD | Windows x64 公开层 | arm64-v8a 真机 | 证据 |
|---|---|---|---|---|
| 私有运行时安装与启动 | 通过（G0） | 不适用 | 未验证 | G0 `device-trial.json` |
| 官方 DSH Web 首屏 | 通过（宿主浏览器 + 应用内 WebView，G0 私有构建） | 不适用 | 未验证 | G0 `android/official-web-01-first-screen.png` |
| 两轮历史、只读工具、获批写文件、返回/重入/关闭 | 通过（G0 宿主浏览器 + 应用原生输入框两条路径；范围见 §5） | 不适用 | 未验证 | G0 `data/session-transcript.md`、`data/in-app-trial.md` |
| 鲸言官方 Web 全屏壳（真实 Android WebView 容器、桥接、返回分层、清存储） | 通过（真实 WebView + 本地样例页；4 项集成测试） | 通过（widget/API 测试，G2 `checks.json`） | 未验证 | G2 `README.md`、`emulator/` |
| 鲸言设置「本机 Agent」入口 / 返回重入 / 关闭确认 | 通过（widget/controller 测试 + 模拟器壳层走查） | 通过（测试） | 未验证 | G2、G5 README |
| 本机模型真实 GGUF 推理 | 不适用（插件仅 arm64-v8a） | 不适用（Windows 不能加载 ARM64 库） | 未验证（仅构建/符号校验） | G3c `native-build.json` |
| PhoneGuest / 读屏 / 点按 / 系统操作 | 未验证（私有驱动未接入） | 未验证 | 未验证 | `capability-matrix.md` §E |
| 定时/通知/续办（本机槽位） | 未验证（真机 Doze/强停/锁屏项待补） | 通过（JVM/Dart 契约测试） | 未验证 | G5 README §8 |
| 飞行模式本机模型闭环（G3c/D2 待验） | 未验证 | 部分（fixture + 合成回执；禁网计数） | 未验证 | G3c `acceptance-matrix.md` 第 11 行 |
| 宿主关闭但设备联网（直连外部模型） | 未验证 | 未验证（公开构建 `runtime_unavailable`） | 未验证 | `gaps.md` §3 |

## 5. 证据复用范围（GPT核定，不得越界）

| 证据 | 可以确认的范围 | 不能确认 |
|---|---|---|
| G0 x86_64 私有构建 | 安装、解包、引擎启动 | 鲸言私有集成版构建；arm64 |
| G0 宿主浏览器 | 官方界面、两轮历史、只读工具、获批写入、返回重入与关闭 | 鲸言入口链路；应用内 WebView 自动化发送 |
| G0 应用内 WebView | 官方首屏、同会话历史展示 | 自动化触屏发送（已尝试未成功） |
| G0 应用原生输入框 | 两轮发送、读写工具与审批 | 官方 Web 页面内输入 |
| G0 WebView 自动化发送 | 已尝试、未成功提交（限制） | 任何「通过」结论 |
| G1–G5 公开层 | 各单契约/宿主集成/页面/夹具测试结果 | 真机、私有 DSH 驱动与真实外部供应商 |

## 6. 结论（如实）

1. **唯一跑通原生 DSH Go 四层链路的目标是 x86_64 AVD（G0 私有试验构建）**；G0 是独立私有构建，当前鲸言私有集成版的完整链路需独立证据。
2. **arm64-v8a 真机按业主指示跳过**，不声明 arm64 能力；32 位 ARM 不支持私有能力；ARM64 llama 原生库仅编译/符号校验。
3. **工具注册**只在 G0 x86_64 会话日志中观察到 `read`/`write`；full 预设其余工具与全部斜杠命令在公开层「未验证」。
4. **鲸言整合端到端**（鲸言入口→本机 Agent→官方 DSH 真实会话→文档产物）在公开层未跑通，列「未验证」。
5. 未测指标（首字延迟、工具成功率、G2 性能等）全部保留「未测」，不推算、不冒认。
