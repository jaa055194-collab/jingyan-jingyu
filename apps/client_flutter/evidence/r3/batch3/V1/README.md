# R3/V1 批次 3 场景验收证据（阶段验收）

- **验证代码提交**：`3ef21dec1324d4c79fffb08c6debe726ac2e0986`（下称 V1 验证提交；基线 `f0110bdc588047baa69a165fa387309ae029922d` = #502 G7 PR2 合入后的 main）。
- **口径**：GPT大人 2026-12-26 01:22 确认按此前 V1 裁决，在 `main@f0110bdc` 以单 PR 推进七组场景矩阵 + 旧审核 P2-13、自动化回归与验收证据；真机/双机/真实模型/私有 DSH/厂商通道缺环境项跳过并显式标「未验证」；跨用户错误可见为发布阻断。矩阵与结论见 [`docs/r3/v1/README.md`](../../../../../../docs/r3/v1/README.md)。
- **环境**：Windows 11 专业版 10.0.26300 x64；Intel Core i7-8650U（4 核 8 线程，1.90 GHz）；Flutter 3.50.0 / Dart 3.14.0；JDK 21.0.13；Gradle 9.5.0；Node 22.19.0；Microsoft Edge headless（3D 浏览器检查）。
- **边界**：本目录全部为桌面/自动化/合成夹具证据；**不是真机验收**。真机、双机、真实模型、私有 DSH 集成包、厂商 ASR/推送通道未验证，V2 继续追溯。

## 1. 最终结果（实际执行）

| 范围 | 文件数 | 通过 | 跳过 | 失败 | 原始日志 |
|---|---:|---:|---:|---:|---|
| 宿主 A 双端会话 | 19 + A-04 | **163** | 0 | 0 | `A-dual-client/host-host1-A.log`、`host-v1-A04.log` |
| 宿主 B 调度中断（含复跑） | 24 | **261** | 0 | 0 | `B-scheduling/host-host1-B.log`（首轮）、`host-retry-B2.log`（隔离复跑） |
| 宿主 C 3D 双机（宿主侧） | 21 | **139** | 0 | 0 | `C-3d/host-host1-C.log` |
| 宿主 D 关闭服务器/工具审批 | 12 | **184** | 0 | 0 | `D-server-off/host-host1-D.log` |
| 宿主 E 飞行模式/零出站 | 9 | **106** | 1 | 0 | `E-airplane/host-host2-E.log` |
| 宿主 F 人格与历史（含 F-03） | 17 + F-03 | **183** | 0 | 0 | `F-persona-history/host-host2-F.log`、`host-v1-F03.log` |
| 宿主 G 迁移与恢复 | 37 | **297** | 2 | 0 | `G-migration/host-host2-G.log` |
| 宿主 H P2-13 语音（宿主侧） | 5 | **105** | 0 | 0 | `H-p2-13/host-host2-H.log` |
| 客户端 A 双端会话 | 24 | **247** | 0 | 0 | `A-dual-client/client-client1-A.log`（首轮）、`client-retry-A2.log`、`client-retry-A3.log` |
| 客户端 B 调度中断 | 18 | **163** | 0 | 0 | `B-scheduling/client-client1-B.log`（首轮）、`client-retry-B2.log`、`client-retry-B3.log` |
| 客户端 C 3D | 16 | **287** | 3 | 0 | `C-3d/client-client1-C.log` |
| 客户端 D 关闭服务器 | 39 | **625** | 1 | 0 | `D-server-off/client-client2-D.log`（首轮）、`client-retry-D.log` |
| 客户端 E 飞行模式 | 24 | **176** | 0 | 0 | `E-airplane/client-client2-E.log`（首轮）、`client-retry-E.log` |
| 客户端 F 人格与历史 | 22 | **192** | 1 | 0 | `F-persona-history/client-client2-F.log` |
| 客户端 G 迁移与恢复 | 19 | **165** | 0 | 0 | `G-migration/client-client2-G.log` |
| 客户端 H P2-13 语音（客户端侧） | 11 | **94** | 0 | 0 | `H-p2-13/client-client2-H.log` |
| Kotlin JVM `:app:testDebugUnitTest` 全量 | 20 套件 | **256** | 1 | 0 | `H-p2-13/kotlin-gradle-full-unit-final.log`（其中新增 `VoiceWaveEncoderTest` 8/8，`kotlin-gradle-voice-targeted-final2.log`） |
| 3D Node 单元测试 | — | **291** | 0 | 0 | `C-3d/node-test.log` |
| 3D 浏览器脚本 | 5 | **5 个脚本通过** | 0 | 0 | 见 §3 |

- **自动化用例合计**：宿主 **1438 passed / 3 skipped / 0 failed**；客户端 **1949 passed / 5 skipped / 0 failed**；Node **291 passed**；Kotlin **256 passed / 1 skipped**（含新增 8 个 P2-13 编码器用例）。合计 **3934 passed / 9 skipped / 0 failed**（同一测试文件按组只计一次；Kotlin 定向 8/8 为全量 256 的子集，不重复计数；Dart 语音 29/29 为客户端 H 组 `94` 的子集，不重复计数）。
- **跳过说明**：宿主 E 1 项、宿主 G 2 项（备份/恢复测试中的真实 `age` opt-in 或外部条件跳过）、客户端 C 3 项、客户端 D 1 项、客户端 F 1 项、Kotlin 1 项（既有 `Live2DViewerRoutesTest` skip）；跳过项不计通过，均保留在日志中。
- **已执行失败**：最终 0 failed。首轮并行执行曾因资源争用出现超时/临时目录清理连锁错误，原始失败日志保留不删，隔离串行复跑后全绿，见 §2。

### 静态门禁

- pps/host: dart analyze --fatal-infos → **No issues found**（复跑，host-analyze.log）。
- pps/client_flutter: lutter analyze --no-pub → **No issues found**（client-analyze.log）。
- 架构导入门禁：check_imports.py --fail-on-new → **0 new cross-module edges; baseline 106, current 104**（rchitecture.log）；python -m unittest discover -s tool/architecture 10 tests OK（rchitecture-tests.log）。

## 2. 首轮失败与隔离复跑（保留失败状态）

首轮为了缩短墙钟时间并行运行了 4 个测试进程（宿主 A–D、宿主 E–H、客户端 A–C、客户端 D–H）。在 4 核 8 线程机器上并发负载导致部分带默认 30 s / 2 min 超时的用例失败，并因测试未完成而连锁触发 Windows 临时目录 `PathAccessException`。所有失败均保留原日志；释放并发后按文件隔离复跑全部通过：

| 首轮失败（保留） | 原日志 | 复跑日志 | 复跑结果 |
|---|---|---|---|
| 宿主 `owner_rule_greeting_host_test.dart`、`timezone_t3_test.dart`（16 项超时 + 临时目录清理连锁） | `B-scheduling/host-host1-B.log` | `host-retry-B2.log` | **34 passed / 0 failed**（无并发） |
| 客户端 `content_download_test.dart`（128 MiB 全量摘要 2 min 超时） | `A-dual-client/client-client1-A.log` | `client-retry-A3.log` | **14 passed / 0 failed**（19 s） |
| 客户端 `content_ref_download_card_test.dart`（下载等待超时） | `A-dual-client/client-client1-A.log` | `client-retry-A2.log` | **10 passed / 0 failed**（19 s） |
| 客户端 `scheduled_messages_t3_ui_test.dart`（8 s 等待内未出现 compose） | `B-scheduling/client-client1-B.log` | `client-retry-B3.log` | **1 passed / 0 failed**（5 s） |
| 客户端 `scheduled_messages_ui_test.dart`（同因时序失败） | `B-scheduling/client-client1-B.log` | `client-retry-B2.log` | **13 passed / 0 failed** |
| 客户端 `shell_agent_approval_test.dart`（等待异步文本出现失败） | `D-server-off/client-client2-D.log` | `client-retry-D.log` | **4 passed / 0 failed**（17 s） |
| 客户端 `local_model_http_test.dart`（慢速响应绝对截止时间时序失败） | `E-airplane/client-client2-E.log` | `client-retry-E.log` | **4 passed / 0 failed**（<1 s） |

补充：`host-retry-B.log` 是仍有并发竞争时的一次失败复跑（10 项超时），`client-retry-A.log` / `client-retry-B.log` 是仍有并发时的失败复跑；均保留为失败历史。最终结论只采用无并发隔离复跑（`host-retry-B2.log`、`client-retry-A2/A3.log`、`client-retry-B2/B3.log`、`client-retry-D.log`、`client-retry-E.log`）。**这些失败不涉及产品断言差异**：隔离复跑后同一提交全部通过。

## 3. 3D 场景（C 组）

- `interior-check.mjs`（`--cell=ldk`，Headless Edge + SwiftShader）：**exit 0**；真实室内 GLB 进入成功、开门、穿门切到 `ldk`/corridor；`initialLeaves=9`，`doorAxis=true`，`consoleErrors=0`、`exceptions=0`。原始：`C-3d/interior/v1-interior.json`、`v1-interior-*.png`、`C-3d/interior-check.log`。
- `verify-interior-assets.mjs`：**exit 0**，`errors=[]`；清单 12 空间、9 门、4 洞与资产/活动映射校验通过。原始：`C-3d/3d-verify-interior-assets.mjs.log`。
- `w3-controls-check.mjs --requireControls=1`（不传 `--w3=1`；`--w3=1` 的 demo 会在入室时预置一扇已开门，与「新开门」断言冲突，故按 batch1 W3 证据同参数运行）：**exit 0**；`hint` 显示「开门 · 客厅—走廊门」，`doorOpened=true`、`cellChanged=true`、`finalCell=corridor`、`blurStickCleared=true`、`blurPointerCleared=true`、`consoleErrors=0`。原始：`C-3d/w3/v1-controls.json`、`v1-controls-*.png`、`C-3d/w3-controls.log`。
- `w5-actions-check.mjs --requireInteractions=1`：**exit 0**；`actionsOk=true`、`reloadClearsActions=true`、`restartResetsObjects=true`、`restartClearsActions=true`、`restartKeepsSafePoint=true`、`noConsoleErrors=true`、`noExceptions=true`。原始：`C-3d/w5/v1-w5-actions.json`、`v1-*.png`、`C-3d/w5-actions.log`。
- `vrm-check.mjs`：**exit 0**；`consoleErrors=0`、`exceptions=0`、`unplaced=1`（按脚本既有合成场景口径）。原始：`C-3d/3d-vrm-check.mjs.log`。
- `node --test packages/jingyu_street3d_web/test_node/`：**291 passed / 0 failed**。原始：`C-3d/node-test.log`。
- **C-06 真机双机录屏 + 动作 P95 + 30 fps/冷进房真机性能：未验证**（无两台 ARM64 真机；桌面 W6 证据见 `apps/client_flutter/evidence/r3/batch2/W6/`，不能替代真机）。

## 4. P2-13 语音回归（H 组）

- `VoiceRecorder.kt` 抽出纯 Kotlin `VoiceWaveEncoder`（44 字节 RIFF/WAVE 头、16 kHz 单声道 16-bit PCM、960000 样本/60 s 截断、空输入不产出头）；`VoiceRecorder.stop()` 改用同一编码器，采集线程/空结果语义不变。
- Kotlin JVM：新增 `VoiceWaveEncoderTest.kt` **8 passed / 0 failed**（300 ms 与 60 s 头字段、总长 1,920,044 B、超 60 s 截断、奇数尾字节、空输入、时长、常量守卫）；`:app:testDebugUnitTest` 全量 **256 passed / 1 skipped / 0 failed**。RED→GREEN 日志：`H-p2-13/kotlin-gradle-voice-red.log`（先失败于未解析引用）→ `kotlin-gradle-voice-targeted-final2.log`。
- Dart 语音回归：`H-p2-13/client-client2-H.log` 94 passed（含 `message_voice_wav_test` 的 16 kHz/60 s 头契约与 legacy MP4 `audio/mp4` 容器接受、`voice_format_contract_test`、`voice_transcription_api_test`、`voice_message_recording_test`、`voice_message_playback_test`、`voice_message_api_test`、`runtime_voice_playback_test`、`runtime_voice_transcription_test` 等）；`H-p2-13/kotlin-dart-voice.log` 为指定 5 文件 29/29 通过；宿主 `voice_test`/`voice_routes_test`/`voice_vendor_adapter_test`/`doubao_asr_adapter_test`/`message_voice_attachment_test` 105 passed。
- **H-03 转写真机/厂商通道：未验证**（无真机录音与厂商凭据）；自动化路由/适配器/失败状态通过，真实录音上传与转写结果未验证。真实 `AudioRecord` 采集线程/麦克风亦未验证。

## 5. 未验证清单（V1 阶段交付 V2 追溯）

| 项 | 原因 | 所需环境 | 复验步骤 |
|---|---|---|---|
| A-01/A-02 真实双端附件上传/下载/离群重入 | 无两台真机/真实网络 | 2 台 ARM64 + 真实宿主 | 两机登录→上传/下载→离群重入→比对 SHA256 与列表 |
| C-06 双机录屏、动作 P95 ≤1 s、30 fps、冷进房 ≤1.5 s | 无两台 ARM64 真机 | 2 台 ARM64 + `tool/perf/android_capture.ps1` | 书房→LDK 全流程录屏；3 轮×120 s；`parse_android_perf.py` |
| D-01/D-02/D-04 真机建档、官方 WebView 四态截图与重入、真机续办 | 无私有 DSH 集成包/真机 | ARM64 + 集成包 | 开→覆盖→返回→重进→关闭四图 + 重入录屏 |
| E-01 真机飞行模式本地模型推理 | 无 ARM64 真机与模型包 | ARM64 + 模型包 | 飞行模式导入→推理→记录首字/内存/成功率 |
| F 组真实模型双盲 | 无真实模型/BYOK 凭据 | 真实模型或本机模型 | 同输入快照对照五路；保留真实模型不伪造 |
| G-04 真实磁盘 <10% 上传拦截 | 无真实低盘环境 | 真机或限盘容器 | 盘 <10% 上传拦截与回执 |
| G-07 真实外部 `age` 加解密 | 无外部 age 身份/二进制（测试为 opt-in 跳过） | 真实 age 身份 | 备份→加密→恢复→`PRAGMA integrity_check` |
| G-08 真实换机/双设备在线时序 | 无两台真机/真实远程宿主 | 2 台 ARM64 + 真实宿主 | 旧机导出→新机导入→双端同时在线→旧端迟到结果 |
| H-03 真机录音转写与厂商 ASR | 无真机/厂商凭据 | 真机 + 厂商凭据 | 录 60 s→上传→核对转写文本与失败状态 |
| B-06 厂商推送通道 | 无 FCM/厂商账号 | FCM/厂商账号 | 强停/重启/Doze 四时间点通知 |

## 6. 复跑入口

1. 完整检出并切到 V1 验证提交 `3ef21dec1324d4c79fffb08c6debe726ac2e0986`（或 PR head）。
2. `apps/host`：`dart pub get --offline`；native hooks 缓存需包含 `sqlite3.dll` 与 onnxruntime（本机已从既有工作树缓存复制，禁止联网下载失败时直接跑测试）。按 `run-summary.json` 的 `files` 逐组执行 `dart test -r expanded test/<file>...`。
3. `apps/client_flutter`：`flutter pub get --enforce-lockfile`；按 `run-summary.json` 逐组执行 `flutter test --no-pub test/<file>...`。**建议单组串行执行**；并发 4 组会触发超时（见 §2）。
4. Kotlin：`flutter build apk --debug --config-only` 生成 gitignored wrapper；`cd android; .\gradlew.bat :app:testDebugUnitTest --no-daemon`（需要 Android SDK 与 Gradle 缓存）。
5. 3D：`node --test packages/jingyu_street3d_web/test_node/`；浏览器脚本按 `docs/r3/v1/README.md` 的命令运行（Headless Edge；运行后清理/不提交 `edge-profile-*`）。
6. 精确文件清单、命令与结果见 `run-summary.json` 与 `docs/r3/v1/README.md`。
