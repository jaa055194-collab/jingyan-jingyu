# R3/V2 最终发布验证（候选 `8d7f0747`）

> **后续收尾（2026-12-27）**：业主口径改为「无签名，http 用阿里云」，GPT 大人裁决「允许 V2 无签名验证收尾、正式生产发布继续阻断」。无签名制品通道、阿里云 HTTP 冒烟实测结果、夜间复查的更正时间线与原始日志见
> [`followup-unsigned-http-nightly.md`](followup-unsigned-http-nightly.md)。本文其余段落为历史原始结论，未改写。


- **候选产品基线**：`main@8d7f0747d755bd56e585345847590bc58a3185ac`（G8 #509 合入）。完整检出：本地仓库 `git rev-parse --is-shallow-repository = false`。
- **任务来源**：R3 排单 L156（`鲸言鲸语-R3-实施排单-2026-12-16.md`，非仓库内文件）：「完整检出跑 CI/架构门禁/Android 单测与两条集成工作流；AAB/通用 APK/分 ABI/更新暂存与许可；追溯表/帮助/私有决策更新。验收：制品签名/版本/资源/运行时摘要、旧版升级/中断恢复/摘要错误/回退、实际用例数非零、§19 AC 全量状态。」
- **开工口径**：2026-12-27 GPT 大人重新独立裁决（此前裁决仅作背景）：单 PR、锁候选完整 SHA、保留旧 AC 快照并新建 62 项（AC-01～38、NFR-01～12、CR-01～12）矩阵；核销旧审核 P1-07、P2-12、P3-01～03；补签名/版本/ABI/资源/许可/运行时摘要/SHA-256；验证升级、中断恢复、摘要错误拒绝、未完成文件清理与回滚；缺环境项标未验证，已执行失败保留失败；按老板 09:37 指示减少重复跑、以一次完整 CI 为主（不降低验收标准）。
- **规格版本**：`鲸言鲸语-需求规格-v4.2.md` 第 7 行明确文件名保持 v4.2、正文为 **v4.3**。§18 NFR-01～12、§19 AC-01～38、§14 CR-01～12。
- **原始证据**：[`apps/client_flutter/evidence/r3/batch3/V2/`](../../../apps/client_flutter/evidence/r3/batch3/V2/README.md)。
- **新矩阵**：[`acceptance-matrix.md`](acceptance-matrix.md)。旧快照（`docs/acceptance.md` §B/§C/§D、§P～§T）与旧 REQ 行均未改写。

## 结论（先读）

**R3/V2 验证已实际执行并归档，但当前候选不满足正式生产发布放行条件。** 结论不是“代码都坏了”，而是**放行证据不完整且存在已执行失败项**：

1. **CI 全绿、非零用例数明确**：候选 CI run [`52029410031`](https://github.com/jaa055194-collab/jingyan-jingyu/actions/runs/52029410031) 12/12 全绿；宿主 **4257 通过 / 31 跳过 / 0 失败**，客户端 **5038 通过 / 63 跳过 / 0 失败**（均已剔除 Flutter JSON reporter 的 `loading <file>` 伪测试条目）；Node **137/137**；Android JVM 本地 HTML 汇总 **256 通过 / 1 跳过 / 0 失败**（外加 street3d **1/1**，合计 **257** 用例）；架构 **0 new edges**。
2. **夜间集成工作流最终实测失败**：修复模拟器启动与脚本执行方式后，工作流真的跑起了集成测试；但核心批次非加载项 **7 执行 / 1 通过 / 6 失败 / 0 跳过**（其中 3 个 WebView 功能用例在 180s 超时未完成，另 3 个为关联 `tearDownAll`），后续通知 `notify_s1_smoke_test` **0 执行**。日志含模拟器 `color buffer` 错误与宿主重连 `SocketException`；未把环境/产品责任未判明的失败改写为通过，也未再做重复重跑。
3. **HTTP 冒烟工作流失败、0 用例执行**：脚本修复后模拟器已启动（TCG 约 11.5 分钟），脚本以 bash 正常进入并 fail-closed 报 `required repository secret is missing or empty: JINGYU_SMOKE_HOST`；`JINGYU_SMOKE_ACCOUNT`、`JINGYU_SMOKE_PASSWORD` 同样未配置。**执行 0 / 通过 0 / 失败 0 / 跳过 0，工作流结论 failure**。缺的是真实宿主与测试账号配置，不是产品测试已通过。
4. **正式签名发布包未产出**：`android-release.yml` 在 `production` 环境物化 keystore 阶段 fail-closed 失败，四个 `JINGYU_RELEASE_*` secrets 缺失；尚未产出受验签名的 AAB、universal release APK、per-ABI release APK，也未生成正式发布 `SHA256SUMS` 集合。
5. **62 项矩阵没有完整 `验证通过` 项**：分布为 `已实现未验证` **31**、`受阻` **29**、`待实现` **2**（AC-24 卡通化身主路径、CR-08 生产群主持链）。这是证据状态结论，不表示所有功能都未实现，但明确**不能以现有证据放行生产**。
6. **大量真实环境项未验证**：两台 ARM64 真机/双机性能、真实模型与双盲、私有 DSH 集成包/官方页/真实执行端口、厂商 ASR/TTS/视觉/推送、真实外部 age/第二盘/远端、低磁盘、真机升级/回滚等，均逐项写明原因、所需环境与补验步骤（见 [`unverified.md`](../../../apps/client_flutter/evidence/r3/batch3/V2/unverified.md)）。

**交付建议**：本单交付“验证证据 + 基础设施修复 + 62 项诚实矩阵”的独立 PR，供审阅与补环境决策；**本 PR 合入不等于产品发布放行**。在夜间实测失败、HTTP 缺 secrets、正式签名包缺失未解决前，不打 `v*` 正式标签、不部署生产，也不建议按“阻断验收已通过”直接请 dsh 合并发布结论。最终 PR 自身 CI 仍须全绿后才可供审阅合入证据记录。

---

## 1. 执行口径与候选锁定

- 原始 `android-nightly` 与 `android-http-smoke` 在候选 `8d7f0747` 上各跑了 2 次（第 2 次为重跑失败 job）；均因模拟器 `-accel off` 在托管 runner 无 KVM 下被拒绝，0 用例启动。两次失败日志原样归档。
- 随后在分支加 `ANDROID_I_WANT_MY_TCG=yes`（`849e5c78`）后，模拟器真实启动（389878 ms / 395392 ms），但暴露了 `reactivecircus/android-emulator-runner` 逐行 `/usr/bin/sh -c` 执行多行 `script` 的问题：`cd` 不跨行保持导致 `No pubspec.yaml`，`for ... do` 跨行被拆开导致 `Syntax error ... expecting "done"`。
- 随后（`8ac6c869`）把两条工作流脚本移入 `tool/android_nightly_integration.sh` 与 `tool/android_http_smoke.sh`（bash `set -euo pipefail`），工作流只执行单行 `bash "$GITHUB_WORKSPACE/tool/..."`，并上传 JSON 报告；新增 `tool/summarize_flutter_test_json.py` 排除 `loading` 伪条目、要求 `executed > 0` 且 `failed == 0`，配 4 项 Python 单测。
- 按老板“不要重复跑、加快”的指示：停止了本地重复的全量 `check.ps1`、重复 Android JVM 与耗时过长的 split/AAB debug 二次构建；以**一次完整候选 GitHub CI** + 本地一次必需的 JVM 计数/签名校验为准。夜间/HTTP 脚本修正后只各跑了一次有效执行，失败后未继续重试。
- 产品代码锁定核对：分支 `8d7f0747 → 849e5c78 → 8ac6c869` 的改动只涉及 `.github/workflows/`、`tool/` 与验收文档/证据，不改产品 Dart/Kotlin 源码。因此：
  - 产品行为/CI 全量证据绑定原始候选 `8d7f0747`；
  - 工作流脚本修复后的实测发生在 `8ac6c869`（产品代码与 `8d7f0747` 相同），两者同时标明，避免把分支 head 混称为原始候选 SHA。
- 本次本地额外改动只有工具脚本 `summarize_flutter_test_json.py` 的统计修正（排除 `loading` 伪条目、按队列关联被复用的 test ID 而非错误全局去重）与文档/证据，不触碰产品运行逻辑；4 项单测覆盖非零计数、失败/零用例拒绝、`loading` 排除与重复 ID 场景。

## 2. 自动化与门禁汇总

| 范围 | 环境 / 来源 | 执行/通过 | 跳过 | 失败 | 结论与证据 |
|---|---|---:|---:|---:|---|
| 候选完整 CI | GitHub run `52029410031`，head = `8d7f0747…` | 12 个 job 全部成功 | — | 0 job 失败 | [run](https://github.com/jaa055194-collab/jingyan-jingyu/actions/runs/52029410031)、`ci/workflow-52029410031.json` |
| 宿主 Dart 全量（带覆盖率） | CI `host-report`（ubuntu，Dart 3.14） | **4257 通过**（4288 含跳过总条目） | **31** | **0** | `ci/host.json`、`ci/host-report-summary.json`（排除 `loading` 450 个伪条目） |
| 客户端 Flutter 全量（4 shard，带覆盖率） | CI `client-test (0..3)` | **5038 通过**（5101 含跳过总条目） | **63** | **0** | `ci/shard-*.json`、`ci/client-report-summary.json`（排除每 shard 533/534 个 `loading` 伪条目） |
| 包分析/测试 `tool/check.ps1` | CI `check`（windows-latest） | 全部 11 个 Dart 包 analyze/test 通过；Node **137/137**；Python 契约测试见下 | 见日志 | 0 | `ci/check.log` 尾部 `ALL CHECKS PASSED` |
| 架构门禁 | CI 本地 Python | **0 new cross-module edges**（baseline 106，current 92；14 条移除记录保留） | — | **0** | `check.log` / `client-web-assets.log`；本地另跑同命令 exit 0 |
| 发布/工具契约 | CI `check` 与 `client-android-web-assets` | 许可 **11/11**；发布流水线 **7/7**；更新暂存 **25/25**；性能工具 **16/16**（Windows 环境另按当前结果记录，见下） | perf 2（CI web-assets） | **0**（CI） | `client-web-assets.log`、`check.log` |
| 本地 Python 工具与架构复核 | Windows + Python 3.12 | 许可 11/11、pipeline 7/7、staging 25/25、架构 10/10、新增 summary 4/4 | — | 0 | 本地实际执行 |
| Android JVM 单元测试 | 本地 `gradlew :app:testDebugUnitTest :jingyu_street3d_android:testDebugUnitTest --no-daemon --offline`（JDK 21）；CI `android-jvm` 亦绿（Temurin 17） | **256 + 1 = 257**（含跳过） | **1** | **0** | `artifacts/kotlin-jvm-summary.json`（取自 Gradle HTML 汇总）；`ci/android-jvm.log` 显示 BUILD SUCCESSFUL 但不打印计数，故补本地计数 |

**本机环境差异说明（不隐去）**：
- 本地运行宿主 `dart test` 时，本机 `onnxruntime_binaries` build hook 下载 Windows x64 运行时压缩包被网络中断，**测试尚未启动（0 执行）**，不能作为通过或产品失败依据；宿主结果采用同一候选的 Linux CI 全量原始报告。
- 本地 Python `tool/perf` 16 项中 2 项因嵌套 `powershell.exe` 捕获子进程超时失败（其余 14 通过）；同一测试在 CI `check`（16/16）与 `client-android-web-assets`（16 项、2 skipped、0 fail）均通过，记为本地环境差异。
- 本地客户端定向重跑 `app_update_*` 时，`app_update_controller_test.dart` 的进度断言（固定等待 12 ms）在高负载下出现一次 `downloadedBytes=0` 时序失败（27/28 通过）；该套件在候选 CI shard 中为 **11/11** 通过（本表按 CI 原始 JSON 记录），首跑失败事实已在本报告保留。

## 3. 两条集成工作流（逐次留痕，零用例不判通过）

完整映射见 `integration/integration-summary.json` 与 `integration/workflow-*.json`。

### `android-nightly.yml`（无凭据夜间集成）

| 运行 / attempt | head SHA | 工作流结论 | 实际用例计数（非 `loading`） | 通过 | 失败 | 跳过 | 原因 / 原始证据 |
|---|---|---|---:|---:|---:|---:|---|
| [`52029414420`](https://github.com/jaa055194-collab/jingyan-jingyu/actions/runs/52029414420) attempt 1 | `8d7f0747…` | failure | **0** | 0 | 0 | 0 | 模拟器报错 `Software CPU emulation (-accel off) is not supported`，随后 `Timeout waiting for emulator to boot`；`nightly-attempt1-failure.log` |
| 同上 attempt 2 | `8d7f0747…` | failure | **0** | 0 | 0 | 0 | 重跑失败 job，同一根因，0 用例启动；`nightly-attempt2-full.log` |
| [`52036867543`](https://github.com/jaa055194-collab/jingyan-jingyu/actions/runs/52036867543) attempt 1 | `849e5c78…`（仅工作流 TCG 改动） | failure | **0** | 0 | 0 | 0 | TCG 后模拟器启动（389878 ms），逐行 sh 执行导致工作目录丢失，`Error: No pubspec.yaml file found`；`nightly-attempt3-tcg-full.log` |
| [`52042429700`](https://github.com/jaa055194-collab/jingyan-jingyu/actions/runs/52042429700) attempt 1 | `8ac6c869…`（产品代码同候选） | **failure** | **7 非加载条目**（另 3 个 `loading` 已剔除） | **1** | **6** | **0** | 真实测试启动：Keystore 用例通过；3 个 WebView 用例 180s 未完成，加 3 个 `tearDownAll` 失败。按纯功能用例口径为 **4 执行 / 1 过 / 3 失败**，3 个 teardown 另列；notify_s1 因 `set -e` **0 执行** |

最新 nightly 细节：
- 原始上传 `core.json`/`core.log` 已归档（`integration/nightly-report-artifact/`）；因测试命令返回非 0，`set -e` 在汇总脚本执行前终止，故 `core-summary.json` 未生成，本报告使用修正后的 `summarize_flutter_test_json.py` 对该原始 `core.json` 重新统计（结果 7/1/0/6，exit 2）。
- 通过的功能用例：`native Keystore restores chat and explicit voice config without a host`。
- 未完成（did not complete）的 3 个用例：
  - `offline_daily_native_test.dart: native WebView renders the local default own home without a host`
  - `plugin_b2_android_test.dart: Android WebView registers and cleans up a host slot`
  - `plugin_page_android_test.dart: Android WebView page runs and applies a bridge title`
- 环境信号：模拟器日志出现 `ERROR | bad color buffer handle`、`Failed to find ColorBuffer`、`Failed to bind to texture`，同时有 `Client refresh failed: SocketException`（宿主刷新失败日志）。**未判定为纯环境或纯产品缺陷**；补验需在支持 KVM 的 runner（避免 TCG 软件图形）或真实 Android 设备上重跑同一入口，观察是否复现 WebView 超时。按老板加速要求本次不再盲目重试。

### `android-http-smoke.yml`（secret-gated HTTP 冒烟）

| 运行 / attempt | head SHA | 工作流结论 | 实际用例计数 | 通过 | 失败 | 跳过 | 原因 / 原始证据 |
|---|---|---|---:|---:|---:|---:|---|
| [`52029420691`](https://github.com/jaa055194-collab/jingyan-jingyu/actions/runs/52029420691) attempt 1 / 2 | `8d7f0747…` | failure | **0** | 0 | 0 | 0 | 与夜间相同的 emulator `-accel off` 启动失败，0 用例 |
| [`52036882738`](https://github.com/jaa055194-collab/jingyan-jingyu/actions/runs/52036882738) attempt 1 | `849e5c78…` | failure | **0** | 0 | 0 | 0 | TCG 启动成功（395392 ms），多行 `for` 被逐行 sh 拆开报 `Syntax error ... expecting "done"` |
| [`52042483732`](https://github.com/jaa055194-collab/jingyan-jingyu/actions/runs/52042483732) attempt 1 | `8ac6c869…`（产品代码同候选） | **failure** | **0** | 0 | 0 | 0 | TCG 启动成功（689709 ms）；脚本经 bash 正常运行并 fail-closed 报 `required repository secret is missing or empty: JINGYU_SMOKE_HOST`（三个 secret 均空） |

- 查询 GitHub 仓库与 `production` environment secrets（仅名称）均为空，确认不是 base_url 拼接错误。
- `android-http-smoke` 脚本本身的行式 sh 缺陷已修复并有失败日志证明脚本进入了预期 secret 检查；但在配置真实可达宿主和一次性测试账号前，**HTTP 冒烟仍为受阻/未验证，P1-07 不能关闭**。

### 正式签名包与 `android-release.yml`

- [`52029425661`](https://github.com/jaa055194-collab/jingyan-jingyu/actions/runs/52029425661) 在候选 `8d7f0747` 上手动 dispatch（非 tag）：**failure**，失败步骤 `Materialize protected keystore`，首条错误为 `JINGYU_RELEASE_KEYSTORE_PASSWORD` 为空（其余三个生产签名 secret 亦空）。
- **未产出 AAB 或 release APK，未产出 APK/AAB provenance，未生成正式发布 `SHA256SUMS`**；未打 tag、未创建 GitHub Release、未部署宿主。这是保护机制正确 fail-closed，但不能当成签名制品验证通过。
- 本地另做反向校验：清空 `JINGYU_RELEASE_*` 后运行 `:app:verifyReleaseSigning`，**exit 1** 且报 `Release signing is not configured (audit A-05)`，确认缺 keystore 时构建在产包前拒绝（`artifacts/release-signing-gate-negative.log`）。

## 4. 本地制品、签名、许可、暂存与运行时摘要证据

正式签名包缺失不等于完全没有制品事实。为避免数小时重复构建，本地保留已完成的一次候选通用 debug 构建结果，并明确其不可发布属性：

| 项 | 实际结果 | 证据 |
|---|---|---|
| 本地通用 debug APK | `app-debug.apk`，**224,657,211 B**，SHA-256 `6dfa689c211bcb87b27fbad9b6fb0b67006756c32b168f3393c2f7793ae5b0c4`，构建退出 0（`assembleDebug` 用时 3417.4 s） | `artifacts/debug-artifact-summary.json` |
| 签名读取 | `apksigner verify --print-certs` 退出 0，证书 `CN=Android Debug`、证书 SHA-256 `5cefef894411a93c866ad8c5a15f67a5ffecc79a65928d97e704552eb641fdc9`；`:app:verifyDebugSigning` 通过 | `artifacts/apksigner-debug.txt`、`debug-signing-gate.log`；注意 jarsigner 适用于 AAB/JAR，APK v2 签名以 apksigner 为准 |
| 资源完整性 / 许可门禁 | `check_release_apk_licenses.py` 对该 APK 退出 0：`forbidden=[]`、`missingRequired=[]`，必需许可文本齐全（模型/Cubism Core 禁打包检查通过） | `artifacts/apk-licenses-debug-universal.json` |
| 版本与包名 | 暂存工具从 APK AXML 读取 `versionCode=8`、`versionName=1.1.0`，与 `pubspec.yaml` 一致，`packageName=com.jingyu.client_flutter` | `artifacts/app-update/app-update-manifest.json` |
| update staging | 生成 `jingyu-1.1.0+8.apk` 与机器清单；暂存副本 SHA-256 与源包完全相同（`True`） | `artifacts/debug-artifact-summary.json`；暂存副本 224 MB 且为 debug 包，**已从证据目录移除，不入库** |
| AAB / per-ABI release / 正式发布 `SHA256SUMS` | **未验证/未产出**。本地 per-ABI split 调试构建在长时间运行后按加速要求停止，不能当作通过；正式 release 构建在 keystore 阶段失败 | `integration-summary.json`、发布失败日志 |
| 私有 DSH 运行时摘要 | 公开仓构建不含私有 DSH rootfs/引擎；G0 私有试验构建的 dsh-Go `ee03be9f…` 与 patch 摘要仍是历史私有证据 pin，本次**未重新推导**私有运行包哈希 | `docs/r3/g6/README.md`、G0 既有证据；V2 矩阵 `NFR-12` |

### 应用内更新五个场景的实际结果

宿主/客户端更新相关 7 个测试文件在候选 CI 合计 **52 通过 / 0 跳过 / 0 失败**（宿主 23、客户端 29）；另有 Python `stage_app_update_release.py` 契约 **25/25**。

| 场景 | 候选实际证据 | 结论与边界 |
|---|---|---|
| 旧版升级（与禁止降级） | `app_update_controller_test` 11/11（较新版本可下载、相同或较旧版本为 `upToDate`）；宿主 `app_update_release_staging_test` 4/4、`app_update_store_test` 7/7（最大 versionCode、错名/`.part`/<1KB 忽略） | 自动化子集通过；真机同签名覆盖安装未验证 |
| 下载中断恢复 | `app_update_api_test` 9/9 中取消删除 `.part`，`app_update_controller_test` 取消/dispose 返回可下载状态 | **不做断点续传**（`docs/app-update.md` 明确）；恢复语义为清理后整包重下。真实弱网中断未验证 |
| 摘要错误拒绝 | 哈希不符、声明大小不符、正文截断均抛异常且不留下可安装文件或 `.part`（上述 9/9 覆盖） | 自动化通过；篡改后系统安装器拒绝属另一道防线 |
| 未完成文件清理 | 客户端 finally 清理 `.part`；暂存工具失败清理 `.part`、拒绝截断/损坏 ZIP（25/25） | 自动化通过 |
| 回滚 | 客户端版本门控永不提供降级；staging 同版本原子替换；宿主目录保留旧版本便于人工回滚 | **真机回滚未验证**；系统安装器一般拒绝降级，回滚需人工装旧包/重新部署，可能涉及卸载数据风险 |

此外注意：没有专门的 `AppUpdateInstaller.kt` Kotlin 单测（需 Activity 的系统安装器交互），也没有配对真实宿主 `app_update` 模块与客户端 `AppUpdateApi` 的单一端到端线协议测试；现分别有 host 模块 HTTP 测试与客户端 loopback HTTP 测试。列为已知覆盖缺口，真机升级仍是必补项。

## 5. 发布阻断项复核（当前候选）

原始逐套件计数见 `release-blockers.json`。这些只覆盖**可执行自动化阻断面**；需要真机/真实外部环境的对应面未验证。

| 阻断面 | 候选自动化结果（通过/执行；跳过另列） | 结论 |
|---|---|---|
| 跨用户错误可见 | RB-01：**67 过 / 3 跳 / 0 败**（`cross_user`、`admin_no_content`、五面一致、F-03、可见性/搜索/成员边界） | 自动化通过；真机多账号面未验证 |
| 撤权失效 | RB-02：**34 过 / 0 跳 / 0 败**（撤权 token、迟到回执 evidence-only、lease/routes/fence） | 自动化通过；私有 DSH 外部端口未验 |
| 删除数据复活 | RB-03：**48 过 / 0 跳 / 0 败**（删除水位、E1 冲突、E2 恢复阻断/重放/校验、导入/清理） | 自动化通过；真实外部 age 备份恢复未验 |
| 旧 Agent 执行链复活 | RB-04：**8 过 / 0 跳 / 0 败**（`agent_retirement`、`agent_history_module` 410、`g8_writeback_fence`） | 自动化通过；已删除的旧套件不再被引用 |
| 重复执行/重复扣费 | RB-05：**68 过 / 0 跳 / 0 败**（operations、写回幂等、usage 计量、51 条分页取消） | 自动化通过；真实供应商账单/operationKey 查询未验 |
| G7 交接失效 | RB-06：**92 过 / 0 跳 / 0 败**（宿主 lease/operations/routes + 客户端 lease/handover/migration 套件） | 自动化通过；真实双机在线切换与私有执行端未验 |
| 制品签名或完整性异常 | 更新摘要/大小拒绝测试通过，release fail-closed 门禁负向通过；但**正式 release 工作流失败、签名包未产出**，本地仅 debug 包 | **发布证据未满足（阻断）**：缺正式签名包验证，不按自动化子集放行 |
| 升级造成数据丢失 | RB-08：**57 过 / 0 跳 / 0 败**（G8 重复启动/旧备份、迁移、导入、导出、E2 恢复） | 自动化通过；真机旧库升级与安装器覆盖升级未验证 |

## 6. 旧审核核销（P1-07、P2-12、P3-01～03）

来源：`gpt-audit-handover-b18fa9c854e0/audit-report.md`（审核基线 `0a70798`，行号见括号）。

| 编号 | 原文问题与验收方式 | 本次核查与候选证据 | 核销状态 |
|---|---|---|---|
| **P1-07**（L128–138） | 两条 Android 集成测试传了未注册的 `--use-application-binary`；验收要求隔离模拟器/合成服务实际执行两条工作流并核对非零用例与断言，零用例判失败 | 该参数在当前两个脚本中均已不存在，脚本直接运行 integration_test 文件。V2 第一次证明原脚本会在新模拟器版本因 `-accel off` 零用例失败，第二次证明行式 `/bin/sh` 执行多行脚本失败；已修 TCG 与脚本文件并加非零计数工具。最新夜间实际启动测试但 3 个 WebView 用例超时失败、notify_s1 0 执行；HTTP 因缺三个 secrets 0 执行失败 | **未关闭 / 验证未通过**：参数问题已消除且脚本能真正进入测试或正确 secret 门，但“两条工作流非零用例且断言通过”的验收未达成 |
| **P2-12**（L274–285） | 至少一个 ABI 即过、license 脚本只查 `*.apk` 漏 AAB 与 AAB 资源；验收要求缺 ABI/AAB 缺声明被拒、完整集合全入报告和摘要 | 现代码 `check_release_apk_licenses.py` 同时查 `.apk`/`.aab` 和 AAB `base/`，`verify_android_release_artifacts.py` 从 target platforms 派生完整 5 件集合。CI 测试许可 11/11、pipeline 7/7（含缺 ABI/AAB 缺资源/完整集合负例）、本地对通用 APK 门禁通过 | **代码与离线契约已核销**；正式签名包端到端仍未验证（缺 production secrets） |
| **P3-01**（L312–322） | REQ-134/135 最新状态仍沿用旧提交“未合并”结论；验收要求追到宿主入口、客户端入口、自动化测试与尚缺证据 | 候选确有 world 帧与 VRM 资产代码；新 `acceptance-matrix.md` 的 AC-22/23/36/37 与 `requirements-traceability.md` 新追记给出当前入口与 CI 套件计数（如宿主 `vrm_asset_test` 16/16、`world_sync_test` 12/12、客户端 `world_sync_test` 19/19），并保留双机缺口 | **文档追溯已核销（候选追记）**；双机可见/性能仍 `受阻` |
| **P3-02**（L324–334） | 通知与群 AI 历史描述易误用为当前状态；验收要求模拟器/真机/未执行各有明确状态 | `implementation-status.md` 新段与本报告区分：活进程 S1 本机通知已实现（非远程推送）、群快速回复非自主主持；跨设备未读与自动主持缺口保留；夜间集成尝试与失败、HTTP 缺 secrets 均单列 | **文档区分已核销（候选追记）**；模拟器/真机通知实测仍失败/未验证 |
| **P3-03**（L336–346） | 发布包与更新目录靠手工改名；验收离线验证上一版+新包、错名、版本不符、同版本和未完成文件 | `stage_app_update_release.py` 从 AXML 读版本并核对 pubspec、原子生成 `jingyu-1.1.0+8.apk` 与 JSON；工具 25/25，本地真实 APK 暂存 SHA-256 相等；host store 测试验证错名/`.part`/最高版本选择 | **自动化与离线验收已核销**；真机部署/升级/回滚未验证 |

## 7. 追溯、帮助文档与私有集成决策更新

- **新矩阵**：`docs/r3/v2/acceptance-matrix.md`（62 行固定 ID：AC-01～38、NFR-01～12、CR-01～12）。
- **保留旧快照**：`docs/acceptance.md` 只追加 §U 新入口；`requirements-traceability.md` 只追加候选 REQ-134～140 与新审核核销表；`implementation-status.md` 追加 2026-12-27 当前状态段。历史 AC-12 在 §D 与较新行不一致、§B 旧措辞与 v4.3 分发差异均显式保留说明。
- **帮助文档**：`docs/README.md` 把 35 条验收更正为 v4.3 的 38 条并链接新矩阵；根 `README.md` 更新过时“仅框架/参考内核”描述并指向状态/V2；`docs/新手使用指南.md` 更正已接通的形象/房间保存与 ZIP/RAR 导入口径、RAR 安全约束（不预检授权）、私有 DSH 密钥边界未验证警示（保留已核实的“当前宿主导入仍为内存参考实现”提示）。
- **签名运行手册**：`apps/client_flutter/android/RELEASE_SIGNING.md` 更新实际 dispatch 结果与补验条件，去掉“首次真实执行待做但未说明已失败”的模糊表述。
- **私有集成决策**：`docs/r3/g6/README.md` 与 `docs/r3/g7/README.md` 追加 V2 追记：公开证据不替代私有 DSH 集成包、官方 UI、runtime 哈希与真实 session/turn 执行端口；保持 G5 默认 REFUSED 与 `dsh-session-auto-resume=off`、G7 唯一执行权/隔离、G8 退役边界。候选 G7 宿主套件计数已记录。

## 8. 距离正式生产放行还差什么（补验顺序）

1. **补齐环境配置（需管理员操作）**：在 GitHub `production` 环境配置 4 个 `JINGYU_RELEASE_*` 签名 secrets（并配置审核保护）；配置真实可达宿主与一次性测试账号的 `JINGYU_SMOKE_HOST`、`JINGYU_SMOKE_ACCOUNT`、`JINGYU_SMOKE_PASSWORD`。
2. **复验集成失败而非盲跑**：
   - HTTP：在上述 secrets 配好后手动 dispatch `android-http-smoke.yml`，确认非零用例（目标 `selfhost HTTP connects, refreshes and restores on Android`）且 `core/http-smoke.json` 计数通过。
   - 夜间：优先在具备 KVM 的托管/自托管 runner 或真实 Android 设备上跑 `android-nightly.yml`（KVM 下无需 TCG 软件图形），观察 3 个 WebView 超时与 color buffer 问题是否消失；若仍失败，按产品问题定位修复后再复验。验收口径为两组真实用例均非零、0 失败且通知出现/打开清除与 HTTP 断言真实执行。
3. **跑正式签名制品管线**：在目标候选运行 `android-release.yml`（非 tag 也不会自动发布），下载 `android-release-<sha>` 全部产物，核对 AAB JAR 签名、APK v2 签名证书 SHA-256 与 keystore 一致、三 ABI + universal + AAB 齐套、`apk-licenses.json`、`SHA256SUMS` 和 `app-update-manifest.json`。
4. **真机升级/回滚与剩余环境项**：按 `unverified.md` 在 2 台 ARM64 真机完成旧版覆盖升级、中断重下、摘要错误拒绝、人工回滚与升级后数据/摘要对账，并逐项补真机性能、私有 DSH、真实模型、厂商通道与外部备份证据。
5. **实现缺口处理**：AC-24 卡通化身主路径、CR-08 生产群主持链、跨设备未读一致等仍是实现/接线缺口，不能用“未验证”包装成通过。若产品决定本轮发布范围不包含它们，须由业主正式修订验收基线并留下批准记录，而不是悄悄放宽本矩阵。
6. **重新出 62 项矩阵与最终放行裁决**：所有必要证据齐备、阻断验收全绿后，再请 GPT 大人依据最终实测做正式生产发布裁决；放行前不推 `v*` 标签、不部署生产。

## 9. 复跑入口（与本次实际一致）

```powershell
# 完整检出与非浅仓校验
git rev-parse --is-shallow-repository   # 应为 false
# 候选 CI（分支 head 无改动时手动 dispatch；本 V2 在候选分支原 SHA 上跑过）
gh workflow run ci.yml --ref <ref>
gh run download <run-id> --name host-report --dir artifacts/host
gh run download <run-id> --name client-shard-0-report --dir artifacts/c0

# 本地架构/工具契约（快速，无真机）
python tool/architecture/check_imports.py --repo-root . --policy tool/architecture/import_policy.json --baseline tool/architecture/import_baseline.json --fail-on-new
python -m unittest discover -s tool -p 'test_summarize_flutter_test_json.py'
python -m unittest discover -s tool -p 'test_check_release_apk_licenses.py'
python -m unittest discover -s tool -p 'test_android_release_pipeline.py'
python -m unittest discover -s tool -p 'test_stage_app_update_release.py'
python -m unittest discover -s tool/architecture -p 'test_*.py'

# 工作流（手动 dispatch；正式签名需要 production secrets）
gh workflow run android-nightly.yml --ref <ref>
gh workflow run android-http-smoke.yml --ref <ref>
gh workflow run android-release.yml --ref <ref>
```
