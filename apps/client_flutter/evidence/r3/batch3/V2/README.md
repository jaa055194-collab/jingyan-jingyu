# R3/V2 原始证据索引

候选产品基线：`8d7f0747d755bd56e585345847590bc58a3185ac`（main G8 #509）。本目录保留成功与失败原始记录；零用例和未启动一律不算通过。报告正文见 [`docs/r3/v2/README.md`](../../../../../../docs/r3/v2/README.md)，62 项矩阵见 [`docs/r3/v2/acceptance-matrix.md`](../../../../../../docs/r3/v2/acceptance-matrix.md)。

## 文件

| 文件/目录 | 内容 |
|---|---|
| `source-lock.json` | 候选 SHA、工具版本、R3 排单 L156 与旧审核原文来源定位、公开 secrets 缺失核对 |
| `run-summary.json` | 候选 CI 汇总、宿主/客户端总数、发布阻断与更新场景按套件计数 |
| `release-blockers.json` | RB-01～06、RB-08 逐套件计数（RB-07 签名/完整性另见下述失败记录） |
| `unverified.md` | 逐项未验证原因、所需环境与补验步骤 |
| `ci/workflow-52029410031.json` | 候选 Dart CI run 原始元数据（12/12 success） |
| `ci/host.json` | 候选 CI `host-report` 原始 JSON 测试报告（4257 过/31 跳/0 败；另有 450 个 `loading <file>` 伪条目不计） |
| `ci/shard-0.json`～`shard-3.json` | 候选 CI 客户端四 shard 原始 JSON 报告（合计 5038 过/63 跳/0 败；不计各 shard `loading` 伪条目） |
| `ci/host-report-summary.json`、`client-report-summary.json` | 按套件汇总的计数（已排除 `loading` 伪测试条目） |
| `ci/check.log` | Windows `check` 原始日志（含 Node 137/137、Python 与 import 门禁） |
| `ci/client-web-assets.log` | 工具契约、import 门禁与插件 SDK/资产测试原始日志 |
| `ci/linux-host.log` | Linux 包检查与真实宿主冒烟原始日志 |
| `ci/android-jvm.log` | Android JVM 任务日志（无计数行，故另补本地一次带 HTML 报告的 JVM 计数） |
| `artifacts/kotlin-jvm-summary.json` 与 `kotlin-jvm.log` | 本地一次 `:app` + `:jingyu_street3d_android` 单元测试：257 用例，256 过、1 跳过、0 失败（解析自 Gradle HTML 汇总页） |
| `artifacts/apk-licenses-debug-universal.json` | 本地通用 debug APK 许可/禁用模型门禁结果 |
| `artifacts/apksigner-debug.txt` | `apksigner verify --print-certs` 原始结果（Android Debug 证书） |
| `artifacts/debug-artifact-summary.json` | debug APK 大小、SHA-256、更新暂存文件名与源/副本 SHA-256 一致证明；说明二进制未入库 |
| `artifacts/app-update/app-update-manifest.json` | 暂存工具输出的机器可读交付清单（版本来自 APK AXML） |
| `artifacts/debug-signing-gate.log` | `verifyDebugSigning` 正向门禁日志 |
| `artifacts/release-signing-gate-negative.log` | 未配置 keystore 时 `verifyReleaseSigning` **按预期失败**（fail-closed）日志 |
| `integration/integration-summary.json` | 两条集成工作流与发布工作流全部运行编号、SHA、计数、原因与日志映射 |
| `integration/workflow-*.json` | 各工作流运行原始元数据 |
| `integration/*attempt*`、`*script-run*`、`http-smoke-*.log` | 初次失败、TCG 复跑与脚本修正后的原始日志；首次失败不因后续运行而删除 |
| `integration/nightly-report-artifact/` | 最新 nightly 实际上传产物：`core.json` 与 `core.log`（脚本在 core 失败后停止，notify_s1 未执行） |

## 口径

1. 排除 Dart/Flutter JSON reporter 的 `loading <file>` 伪测试事件；`testDone` 逐事件计数，跳过项单列，零真实用例不算通过。测试报告 `.json` 文件采用 **JSON Lines（每行一个 JSON 事件）** 格式，不是单对象 JSON。
2. 本地 debug APK **不可发布**，不入库二进制；只归档清单、签名读取结果、许可报告和摘要。
3. 证据里不包含签名 keystore、密码、生产密钥或真实用户数据。外部私有 DSH 信息只记录已有的公开引用与缺口。
