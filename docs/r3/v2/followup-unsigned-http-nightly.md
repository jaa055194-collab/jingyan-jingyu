# R3 V2 收尾追记：无签名制品、阿里云 HTTP 冒烟与夜间集成复查

> 本文件是 V2（#511，merge `69420f0e`）之后的**追加收尾记录**，不改写 `README.md`、
> `acceptance-matrix.md` 与 `evidence/r3/batch3/V2/` 中的历史结果。历史失败原样保留。

## 1. 口径与裁决（本次收尾依据）

- **业主口径（2026-12-27 12:53）**：「无签名，http 用阿里云」「你再检查一下或者问 GPT 大人」。
  补充约束：不做签名（不需要 `JINGYU_RELEASE_*` 签名 secrets）、HTTP 冒烟走现有阿里云 ECS
  （`/opt/jingyu-host`，端口 8787），不要破坏生产 ECS；合并走 `dsh` 普通 merge；真机项未验证。
- **业主补充（2026-12-27 14:08）**：冒烟测试账号由我方自行制作（不要求业主提供）。
- **GPT 大人裁决（2026-12-27 14:02，主群回复 `om_x100b7c3ed06b00a8c0f09089badc04d`）**：
  1. **允许 V2 按无签名验证口径收尾**，但**正式生产发布继续阻断**。
  2. `android-nightly` 登记为**「环境阻断，WebView 失败根因待核」**，暂不列为 V2 收尾的代码缺陷阻断项。
  3. 验收矩阵**保留原始失败记录**，设备验收标**「未验证」**，**P1-07 保持待补验**。
  4. **本次最小补证**：保留两轮原始日志、JSON 结果、更正后的时间线及环境限制说明；现有证据足够归档，**不再重复消耗同一 TCG 环境**。
  5. **设备验收补验条件**：在真实 Android 设备或确认 KVM 生效的模拟器上，用同一候选代码**逐文件**复跑三个 WebView 入口，保存实际执行数、Flutter 测试结果及对应 `logcat`，并补跑此前未进入的通知冒烟；若正常环境仍可复现，则转入产品缺陷排查。
  6. HTTP 冒烟按既定阿里云方案**独立验收**。

## 2. 夜间集成（`android-nightly`）复查

### 2.1 历史与根因分层（均由日志证实）

| 阶段 | 代表 run | 现象 | 实际用例数 |
|---|---|---|---|
| A：`#511` 之前（约 12-07 至 12-26） | 52013437562 等 | `-accel off` 在托管 runner（无 KVM）被拒绝，模拟器不启动 | 0 |
| B：`#511` 首个提交 `849e5c78` | 52036867543 | TCG 启动成功（约 390s），但 inline 多行脚本被 `sh` 逐行执行导致 cwd 丢失（`No pubspec.yaml`） | 0 |
| C：`#511` 脚本落盘后 `8ac6c869` | 52042429700 | 测试首次真正执行：Keystore 通过，3 个 WebView 用例失败 | 7 非加载条目（1 过 / 6 失败，含 3 个 `tearDownAll`） |
| D：本单在 `main@69420f0e` 重跑 | [52062061965](https://github.com/jaa055194-collab/jingyan-jingyu/actions/runs/52062061965) | 模拟器启动 710s 后**框架 package 服务异常**：首个 APK 安装 `Failure calling service package: Broken pipe (32)`，随后 `cmd: Can't find service: package`，3 个测试文件 load 失败（`Unable to start the app on the device`） | **0 用例执行**（3 个 loading 失败） |

近 24 次 `android-nightly` 全部为 `failure`（12-07 起，含 21 次定时与 3 次手动），无一次成功基线。
`#511` 没有造成回归：它只是让脚本第一次真正执行到测试阶段。

### 2.2 时间线更正（对 `core.json` 逐事件核对）

此前汇报称「3 个 WebView 用例在 180s 超时未完成」，**该表述不准确**。`core.json`（文件
`apps/client_flutter/evidence/r3/batch3/V2/integration/nightly-report-artifact/core.json`）事件时间：

| testID | 用例 | 开始→结束（相对时间） | 用时 | 结果 |
|---|---|---|---|---|
| 3 | native Keystore restores chat and explicit voice config without a host | 553877 → 655291 ms | **101.414 s** | success |
| 4 | native WebView renders the local default own home without a host | 655292 → 780216 ms | **124.924 s** | error |
| 5 | (tearDownAll，suite 0) | 780223 → 780224 ms | 0.001 s | error（在用例 4 结束后 **8 ms** 内） |
| 9 | Android WebView registers and cleans up a host slot | 862727 → 919311 ms | **56.584 s** | error |
| 10 | (tearDownAll，suite 6) | 919319 → 919320 ms | 0.001 s | error（在用例 9 结束后 **9 ms** 内） |
| 14 | Android WebView page runs and applies a bridge title | 1000378 → 1054072 ms | **53.694 s** | error |
| 15 | (tearDownAll，suite 11) | 1054079 → 1054080 ms | 0.001 s | error（在用例 14 结束后 **8 ms** 内） |

要点：
- 三个 WebView 用例**并非各自 180s 超时**：用时为 53.7–124.9s，`core.json` 中 `result` 为 `error`；全文检索 `job.log`/`core.log` 均无 `timed out`/`TimeoutException`。
- 各用例与**各自**的 `tearDownAll` 相隔 8–9ms；控制台行在 `08:20`（`02:35:17.013–014`）**集中打印**失败摘要，因此控制台视觉上像「同一时刻全部失败」，但事件时间并不相同（GPT 大人据此更正了我的初判）。
- `bad color buffer handle 132`、`Failed to find ColorBuffer: 141`、`Failed to bind to texture: invalid color buffer` 是托管 runner 无 KVM、以 TCG/SwiftShader 软件图形运行时的典型报错；`Client refresh failed: SocketException` 来自离线用例有意指向 `http://127.0.0.1:9`（无宿主场景的预期失败）。
- 同一脚本（`android_nightly_integration.sh` 在 `8ac6c869` 与 `69420f0e` 字节级一致）在 D 阶段表现完全不同（app 根本装不上、0 用例），进一步说明环境高度不稳定，**不能用阶段 C 判定产品缺陷，也不能宣称环境已洗清**。
- 另注：阶段 C 入库的 `core.json`（9931 B）与实际上传报告 zip（3483 B）均为部分/压缩内容，本单补充归档 D 阶段完整原始 job 日志与汇总 JSON（见 §2.4）。

### 2.3 本次对夜间/冒烟脚本的加固（不改变放行判定标准）

文件：`tool/android_emulator_readiness.sh`、`tool/android_nightly_integration.sh`、
`tool/android_http_smoke.sh`、`tool/summarize_flutter_test_json.py`。

1. **框架就绪门禁** `wait_for_android_framework`：在 `sys.boot_completed=1` 之外，必须同时满足
   `adb shell pm path android` 成功（package 服务可用），默认最多等 300s。超时未就绪则**直接判为环境失败退出 1、
   不启动任何 app 测试**，并写出 `frameworkReady:false` 与 `executed:0` 的汇总，避免把「框架已死导致 app 装不上」
   混同为产品用例失败（正是 D 阶段的混淆）。
2. **批次解耦**：core（Keystore + 3 个 WebView 入口）与 `notify_s1` 不再被 `set -e` 串死。core 失败时 `notify_s1`
   仍会执行并独立统计（此前 0 执行）；两批各自的 JSON 报告与 summary 都会落盘并汇总到 `nightly-summary.json`。
   **判定标准不变（fail-closed）**：只有框架就绪、两批退出码均为 0、两批 `executed>0` 且 `failed==0` 才 exit 0；
   任一批失败或 0 用例 → exit 1。
3. `summarize_flutter_test_json.py` 新增 `--summary-only`（只输出计数、不执行门禁，返回 0）供脚本汇总；默认行为与退出码完全不变。
4. 离线测试 `tool/test_android_integration_scripts.py` 用真实 bash + 模拟 `adb`/`flutter` 覆盖：框架不 ready 不跑用例、
   core 失败仍跑 notify 且整体失败、全通过 exit 0、HTTP 冒烟非零用例与缺 secrets 拒绝，已接入 `ci.yml` 与 `tool/check.ps1`。

本脚本加固的目的与边界：**提升以后在具备 KVM/真机环境复验时的证据质量，不代表夜间已通过**。
按 GPT 大人裁决，本单**不再为同一 TCG 环境追加重复跑次**。

### 2.4 归档证据（followup/）

位于 `apps/client_flutter/evidence/r3/batch3/V2/followup/`：

- `nightly-52062061965-main-job.log`：D 阶段 `main@69420f0e` 完整 job 原始日志（去 ANSI 转义，其余原样）。
- `nightly-recheck-summary.json`：两轮 run 的事实汇总与逐用例精确时间线（含各 `tearDownAll` 间隔）、环境报错摘录与 GPT 大人裁决要点。
- `http-smoke-local-android.json` / `http-smoke-local-android.log`：本机真实 Android 设备跑通阿里云 HTTP 冒烟的 JSON 报告与日志（不含口令）。
- `http-smoke-summary.json`：冒烟账号开通方式、两次运行的实际计数/失败原因与断言覆盖清单。
- 阶段 C 的 `core.json`/`core.log` 沿用仓库已入库原件，未改动。

## 3. 阿里云 HTTP 冒烟（`http_smoke_test.dart`）独立验收

### 3.1 冒烟环境准备（已完成，未影响生产 ECS）

- 目标宿主：阿里云 ECS 生产宿主 `http://<aliyun>:8787`（`/opt/jingyu-host`，`jingyu-host.service`，监听 `0.0.0.0:8787`）。健康检查 `/api/v1/health` 返回 200 `{"status":"ok"}`，`hostVersion 0.1.0`。宿主进程无 ufw/firewalld 拦截（均 inactive/ACCEPT）；客户端通过显式 `allowInsecureHttp: true` 开关允许非环回明文 HTTP（与现行「阿里云 IP 直连 + 显式 opt-in HTTP」拓扑一致）。
- **一次性非管理员测试账号**：通过宿主真实管理接口 `POST /api/v1/admin/accounts` 创建（账号 `fH497kYFJl0bIwhpfQ5N1A`，`kind=human` 非管理员）。创建过程**未改 ILLEG 管理员密码或管理员归属、未直接写数据库、未重启宿主**；自检产生的临时设备与管理员会话均已通过接口注销。历史「Root」账号因已不是管理员（创建账号接口 403）未被使用。
- 已配置 GitHub 仓库 secrets：`JINGYU_SMOKE_HOST`（阿里云 `http` 地址）、`JINGYU_SMOKE_ACCOUNT`、`JINGYU_SMOKE_PASSWORD`。

### 3.2 实测结果

| 环境 / 运行 | 结果 | 实际计数与原因 |
|---|---|---|
| GitHub 托管 runner（run [52071442830](https://github.com/jaa055194-collab/jingyan-jingyu/actions/runs/52071442830)，head `8d3afbc8`） | **failure** | 框架就绪门禁通过（`android framework ready`），应用安装成功并**真正执行 1 个功能用例**，约 8s 后在 `AccountAuthenticator.connect` 抛 `Host authentication unavailable`（`IOException`/`SocketException` 层） |
| 本机真实 Android 设备（本地 Android 36 AVD，WHPX 硬件加速，连接同一生产阿里云宿主） | **pass（exit 0）** | `selfhost HTTP connects, refreshes and restores on Android` **通过**（`result:"success"`），`All tests passed!`；`summarize_flutter_test_json.py` 计数 `executed=2, passed=2, failed=0`（1 个功能用例 + 其 `tearDownAll`），退出码 **0** |

本机通过用例实际验证了全部断言：① 非环回 HTTP 未显式授权时拒绝（`FormatException`，Test-Net-1 不触网）；② 显式 `allowInsecureHttp: true` 连接阿里云成功且 `allowInsecureHttp == true`；③ token `refresh` 后 `deviceId` 不变；④ `ClientRuntime` 开启 HTTP 开关后 `connectHost` 认证成功、`hostBase.scheme == 'http'`、无错误；⑤ 重新 `initialize()` 的第二个 `ClientRuntime` 恢复认证状态与 HTTP 开关。

**GitHub 托管 runner 失败归因（环境/网络 ACL，非产品或凭据问题）**：
- 失败发生在 **TCP/IO 连接阶段**（`AccountAuthenticator` 把 `IOException` 统一映射为 `Host authentication unavailable`），不是密码错误——同账号同密码在本机模拟器上通过。
- ECS 上 `ss -lntp` 显示监听 `0.0.0.0:8787`、无本机防火墙拦截；同一地址在本机可达（200 OK）但在 GitHub runner 不可达 → 限制来自 **阿里云安全组入方向规则**（本机出口 IP 在放行范围内，GitHub 托管 runner 出口 IP 不在）。未修改安全组（避免把明文 HTTP 端口对全网开放）。

### 3.3 本次为 HTTP 冒烟做的脚本修正

`tool/android_http_smoke.sh`：
1. 接入 `wait_for_android_framework` 框架就绪门禁（与夜间一致，且 `adb` 重定向 `< /dev/null` 避免非交互 shell 下吃 stdin）；
2. 开跑前 `adb shell pm clear com.jingyu.client_flutter` 清理持久化状态——测试断言初始 `allowInsecureHttp == false` 但结束时把它设为 `true` 且不还原，因此同一设备重复跑会假失败（本机首轮真实复现：第 72 行 `Expected: false Actual: true` 失败，清理状态后通过）。

结论：**阿里云 HTTP 冒烟的非零、断言全过证据已在真实 Android 设备上取得并通过**。P1-07 中「HTTP 冒烟在 GitHub runner 非零全绿」仍受阿里云安全组网络可达性限制——若要 CI 自动跑通，需给 runner 放行宿主 8787 或改用可达的自托管 runner（本单未改安全组，遵循不破坏生产口径）。

## 4. 无签名制品（无签名口径交付与验证）

### 4.1 新增通道（与受保护签名通道并存）

- **默认 A-05 不变**：`android-release.yml`（受保护 keystore、4 个 `JINGYU_RELEASE_*` secrets）与 `verifyReleaseSigning` 仍然 fail-closed，未经改动。无签名模式**不改变**默认行为（已实测：不设 flag 时 `verifyUnsignedRelease` 退出码 1）。
- **显式 opt-in**：设置 `JINGYU_UNSIGNED_RELEASE=true` 时，Gradle `release` 强制 `signingConfig = null`（绝不使用 debug key），`preReleaseBuild` 不挂 `verifyReleaseSigning`，并可用 `:app:verifyUnsignedRelease` 验证「flag 开启 + 非 debuggable + 无任何 signingConfig」。
- **新工作流 `.github/workflows/android-release-unsigned.yml`**：手动 dispatch（不支持 `v*` tag、不用 `production` 环境、不读签名 secrets、不发布 Release、不写更新目录），构建 AAB + universal APK + 3 ABI APK，用 `apksigner`/`jarsigner` 与 `tool/verify_unsigned_release.py` 双重验证**全部无签名**，并跑通许可/禁模型门禁、ABI 覆盖、`SHA256SUMS` 与 `UNSIGNED-RELEASE-PROVENANCE.json`（标明 `distributable:false` / `installable:false`）。

### 4.2 实测结果

（待本单最终制品运行完成后填写具体 run/哈希与结果，见本节更新与 PR 正文。）
