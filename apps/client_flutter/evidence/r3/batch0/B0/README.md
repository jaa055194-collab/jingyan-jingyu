# R3/B0 基线报告（版本 / 设备 / 数据 / 构建）

> **范围**：本目录是 R3 批次 0 的 B0 基线报告与证据；PR 只新增本目录，不改生产代码。
> **基线提交**：`6268097e6a551c011a4cb4b37730032e11eb8380`（`main`） · **采集日**：2026-12-16（Asia/Shanghai） · **PR 分支**：`agent/r3-b0-baseline-b0-ac93b90c8ecc`
> **设备边界**：本轮没有接入实体 Android 手机；安装、启动、截图和走查视频来自 AVD `jy-street3d`，报告中均明确标为模拟器，不冒认真机。

## 0. 结论摘要

| 验收项 | 结果 | 证据 |
|---|---|---|
| R3 基线与制作分支差异 | **无差异**：远端 `main` 与 R3 基线同为 `6268097e6a551c011a4cb4b37730032e11eb8380`；工作区 4,494 个 blob 全部与基线树一致，无缺失、无内容不符 | `data/baseline-tree-verification.json` |
| 同一提交 CI 基线 | **通过**：对 `6268097e6a551c011a4cb4b37730032e11eb8380` 手工触发完整 `Dart CI`，12 个 job 全部 success；同提交 main push 的轻量运行也 success | `data/ci-baseline.json` |
| Flutter / Dart / 锁 | **一致**：CI 固定 Dart 3.14.0、Flutter 3.50.0；本机同版本；client/host `--enforce-lockfile` 均 exit 0 | `data/toolchain.json` |
| 宿主存储 / 协议 | 默认计划 **137 个 migration，schema 1309**；协议版本 **1**；HTTP/WS 前缀 `/api/v1` | 本报告第 5 节、`data/db-object-counts.json` |
| APK / ABI / WebView | 基线 debug APK `1.1.0+8` 已重建并安装；ABIs `arm64-v8a` / `armeabi-v7a` / `x86_64`；模拟器 WebView 133.0.6943.137 | 第 6 节、`android/` |
| 3D 资源摘要 | **13 个 GLB、18,004,360 B**，与 R3/W0 数字完全一致；逐文件 SHA-256 已记录 | `data/three-d-assets.json` |
| 数据库对象数量 / 恢复点 | 空库、1307→1309 升级库、1308→1309 部分迁移库与种子库均有对象数、行数、完整性和 SHA-256；迁移前恢复点已保留 | 第 7 节、`data/db-object-counts.json` |
| A / B / 重入账号 | 已通过真实宿主 HTTP 建档；C 离开时 404，重入后 `firstVisibleSeq=5` 且只读 seq 5 | 第 8 节、`data/accounts-summary.json` |
| 17 工具表 | `agent_app_tools.dart:17–33` 恰为 17 个：读取 10、写入 4、文件 3；全部有 capability 与实现；`create_document` 基线不存在 | 第 9 节、`data/tools.json` |

## 1. 范围、方法与可复现边界

- 静态事实来自完整基线树，不把旧工作树或旧 APK 当作当前代码。
- 本地检查树先从旧 checkout 只补齐与 `6268097e6a551c011a4cb4b37730032e11eb8380` 不同的 blob，再逐文件按 Git blob SHA-1 校验：**4,494/4,494 匹配**。
- 宿主数据用基线 `apps/host` 的真实 HTTP 路由和 SQLite 迁移器生成；没有直接手写业务表。
- 模拟器使用 `adb install -r -d` 覆盖已安装的 `1.2.0+11` 分支包（`-d` 仅因 versionCode 11→8 降级所需）；应用数据保留，因此本轮证明的是“基线 debug 包可在现有数据上启动”，不是普通版本升级结论。
- 本 PR 没有 UI 或生产代码改动，UI Before/After 不适用；安装走查仅是基线证据。

## 2. 基线与制作分支差异

| 项 | 值 |
|---|---|
| R3 排单代码基线 | `main@6268097e6a551c011a4cb4b37730032e11eb8380` |
| 采集时远端 `main` | `6268097e6a551c011a4cb4b37730032e11eb8380` |
| 基线→制作分支 diff | 空（同一提交） |
| 完整树校验 | `checkedFiles=4494`、`missing=[]`、`mismatches=[]` |

因此 B0 不存在“R3 基线落后于制作分支”的差异；后续 B1/W0/D0/G0 可直接以该提交为共同起点。

## 3. CI 基线（同一提交）

| 运行 | 事件 / head | 结果 | 说明 |
|---|---|---|---|
| [`49733116297`](https://github.com/jaa055194-collab/jingyan-jingyu/actions/runs/49733116297) | `workflow_dispatch` / `6268097e6a551c011a4cb4b37730032e11eb8380` | **success** | 完整套件；12 个 job 全部 success |
| [`49513684754`](https://github.com/jaa055194-collab/jingyan-jingyu/actions/runs/49513684754) | `push` / `6268097e6a551c011a4cb4b37730032e11eb8380` | **success** | main push 按设计只跑轻量 job；success=linux-host, client-android-web-assets, client-analyze, client-plugins (jingyu_street3d_android), client-plugins (jingyu_llama_android)；skipped=check, host-report, client-test, android-jvm |
| [`49556322514`](https://github.com/jaa055194-collab/jingyan-jingyu/actions/runs/49556322514) | `schedule` / `6268097e6a551c011a4cb4b37730032e11eb8380` | **failure** | Android Nightly；失败步骤为 `Run credential-free Android integration tests`，日志终点是 emulator boot timeout，不是断言失败 |

完整 dispatch 的 job：`android-jvm`, `client-test (3)`, `client-plugins (jingyu_street3d_android)`, `client-analyze`, `client-plugins (jingyu_llama_android)`, `client-test (1)`, `host-report`, `linux-host`, `client-android-web-assets`, `check`, `client-test (0)`, `client-test (2)`。

- `ci.yml` 的 main push、PR、dispatch 门禁不同；同提交完整基线以 dispatch 为准。
- Nightly 红色项作为基线缺口保留，不能被本报告改写成绿色：本地尾部日志为 `Timeout waiting for emulator to boot`，需由 W0/G0 在稳定设备上复跑。

## 4. 工具链与依赖锁

| 项 | CI 固定 | 本机实测 |
|---|---|---|
| Dart | 3.14.0 | 3.14.0 |
| Flutter | 3.50.0 stable | 3.50.0 stable（framework `ab2912035e`） |
| Java（android-jvm） | 17 | 本机 21；Android JVM job 仍按 CI 17 |
| Node | 22 | 22.19.0 |
| Gradle / AGP / Kotlin | workflow 使用仓库配置 | 9.5.0 / 9.3.1 / 2.4.20 |

- `flutter pub get --enforce-lockfile`：`exit 0`。
- `dart pub get --enforce-lockfile`：`exit 0`。
- 锁与清单 SHA-256、关键锁定版本见 `data/toolchain.json`（含 `flutter_agent_harness 1.0.869`、`sqlite3 3.9.3`）。

## 5. 宿主存储与协议

### 5.1 存储基线

- `defaultMigrationPlan()` 展开为 **137 个 migration / 137 个唯一版本**，范围 `1..1309`；最高为 `1309 account merged read positions`。
- 版本域：`1`；`100–102`；`200,205–220`；`300–307,310–313,320–323,330–331`；`500–509`；`600–630,632–639`；`700–703,710,720–721`；`800–813`；`900–910`；`1200–1206`；`1300–1309`。
- `SqliteDatabase.open` 逐 migration 使用 `BEGIN IMMEDIATE`，同一事务写 SQL 与 `schema_migrations`；失败回滚；启动设置 `busy_timeout=5000`、`journal_mode=WAL`、`foreign_keys=ON`。
- 数据文件为 `<JINGYU_DATA_DIR>/host.sqlite`；Windows KEK 为 `host.sqlite.kek` 的当前用户 DPAPI 保护，主 DEK 存 `key_store`。
- `storage/migrations.dart:1–11` 的范围注释已过时（只写到 907 / 1302），实际计划到 910 / 1309；B1 需先校正文档，不应改已发布版本号。

### 5.2 协议与旧端兼容

- 宿主线协议 `protocolVersion=1`；每个 frame 信封带 `v`。`ai.reply.delta`、world、revision、read 等均为仅追加 frame，旧客户端按未知 frame 忽略。
- HTTP/WS 前缀 `/api/v1`；公开 `GET /api/v1/host/compatibility` 返回 `hostVersion`、`protocolVersion`、已装配 modules。
- HTTP JSON 兼容策略不是“忽略一切”：宿主只增可选字段；已知可选字段缺失可降级，未知键仍拒绝；新增字段需客户端白名单、默认值和契约测试先行。
- 未发现硬编码最小客户端版本或版本请求头；兼容由协议版本、可选字段和功能级 query（如 `readState=1`）表达。
- 旧数据目录可在停服后由当前源码追加迁移；重写前的 AstrBot/SnowLuma/OneBot 栈不在兼容范围。
- 3D WebView 独立协议为 `1.6`，不与宿主协议混用。

## 6. Android / APK / WebView / 3D

### 6.1 包与 ABI

| 包 | 用途 | version | size | SHA-256 | ABI / 签名 |
|---|---|---|---|---|---|
| 基线 debug（本次重建） | B0 安装基线 | `1.1.0+8` | 221,422,586 | `0948e17b95055ebc1f3f21c52dd8300f9a55867e6240ef1b2868b0132d71c536` | arm64-v8a / armeabi-v7a / x86_64；Android debug signer，v2 |
| 分支候选 +11 | 仅比较，不在 main | `1.2.0+11` | 221,422,546 | `eb6a5bb0307e99ed177d53a933712ccd5fd2a2c404769281c9c1324f73a125b3` | 三 ABI；Android debug signer（不可发布） |
| 分支候选 +10 | 仅比较，不在 main | `1.2.0+10` | 221,333,178 | `800a910786a0cb3db3e19baec30602dc836e842c29e7a8d39499726b474ff4a5` | 三 ABI；Android debug signer（不可发布） |
| 旧 installed base | 旧设备包 | `1.0.2` | 88,278,543 | `395ac87be8851ab9aa8006d933861c1e12b12985b5358c8f43aecaafd99a1858` | arm64-v8a |
| 旧 test 包 | 旧设备包 | `1.0.3` | 88,293,987 | `6d793f8c0139bf6f89afea577408e4bfe0380a5576143875dfe2a033ec913657` | arm64-v8a |

- 主工程 `minSdk=26`，基线 APK 实测 `sdkVersion=26`、`targetSdkVersion=36`；applicationId `com.jingyu.client_flutter`。
- release 流程显式构建 android-arm / android-arm64 / android-x64 的 AAB、通用 APK 和 split APK；本轮没有保护 keystore，故只构建 debug，不冒称 release。
- 模拟器安装前为 `1.2.0+11`，安装后为基线 `1.1.0+8`，`firstInstallTime` 保持、应用数据可见；这是 versionCode 降级的覆盖安装，不作为正常升级验收。

### 6.2 模拟器与 WebView

- AVD：`jy-street3d`，Android 16 / API 36，x86_64，Google APIs，1080×2400 @ 420dpi，2 GiB RAM，软件渲染；**不是实体手机**。
- WebView：`com.google.android.webview 133.0.6943.137`，versionCode 694313738，targetSdk 34。
- 证据：`android/device-info.txt`、`android/README.md`、三张实际启动截图、`android/baseline-launch-walkthrough.mp4`（18 个实际 `screencap` 帧编码，约 9 秒）。
- `am start -W` 返回 `Status: timeout`（15.6 秒），但 activity 成为 `topResumedActivity`、进程持续存活；crash buffer 为空，未发现 `FATAL EXCEPTION`、ANR 或 `E/flutter`。该项记为“已启动、等待命令超时”，不记作无异常启动等待。
- manifest 权限：INTERNET、POST_NOTIFICATIONS、RECORD_AUDIO（源码重复声明一次）、FOREGROUND_SERVICE、FOREGROUND_SERVICE_REMOTE_MESSAGING、USE_BIOMETRIC、CAMERA、REQUEST_INSTALL_PACKAGES；另有构建注入的动态 receiver 权限。
- `KeepAliveService` 为非导出 `remoteMessaging` 前台服务；`allowBackup=false`；`usesCleartextTraffic=true` 且配 `network_security_config`。

### 6.3 3D 资源摘要

| 文件 | Bytes | SHA-256 |
|---|---:|---|
| `bed2.glb` | 2,867,544 | `83878f37b0f12a053b5f359a8b5d3b85596ae890b9073436bc266667c7f75b29` |
| `closet.glb` | 99,028 | `f5fa135473746ca8c669caf4e2b12782fa0227b01cddf5ff7c771e1e9436596b` |
| `corridor.glb` | 335,568 | `403f65ba2df3ba678f0780c3ba6f247c9e41a94ca32d2eb400458fb288e118c6` |
| `foyer.glb` | 1,572,552 | `c13f41b8e48469b3aed9d6853f4053155bff1b6138dc65bfb87f397a60748e55` |
| `gallery.glb` | 1,618,248 | `87cf9bfa1943c540268b91c778de18cf5ea6562dc0f7508d867312e07a57defd` |
| `guestbath.glb` | 1,149,600 | `cf502037dc3184443a60766e167b9451933dd4ceb0a75271c781f14c1cff8338` |
| `laundry.glb` | 161,272 | `48a0c56eeaba1590002db50492596168cf0facffe4ee8e6c25e6f281ca600f8e` |
| `ldk.glb` | 1,972,732 | `8dbda4d8da8b0e6ba5e6a3ec639d6f301bacf80037aad2223c12f071ac9a18af` |
| `master.glb` | 3,190,684 | `efd621f90b4f21e92ccec54e375b8dd59c108f8b4d2eba4be664a84d659c6c8d` |
| `masterbath.glb` | 1,149,544 | `3e954fda259da9c97c80401b328459b169eb0b597ce02e7b2f13c11de19022d0` |
| `shell.glb` | 1,596,916 | `41c49d0847a78bdada8ec5dca3f10df9e8444690b64371e88848fd3c9d03ce5d` |
| `study.glb` | 1,221,572 | `09bf4a13d74035ed2ef2147e4cd0fb55d8210dc63c8179376d2c785070efcd35` |
| `tea.glb` | 1,069,100 | `e58548664c934e5d40b7557a1120470409861cd40a4359fd0fa5e15e9f99f908` |

- 合计 **13 / 18,004,360 B**，与 R3/W0 基线完全一致。
- interior manifest 版本 2；12 个 room、13 个 passage，其中 9 个为铰链门、4 个为常开拱洞。manifest 本身没有 checksum 字段，当前摘要以实际文件和 `CREDITS.md` 交叉核对。
- `web/assets/vrm/default.glb`：10,917,800 B，`624d0d554bc205bbdc33e22a68a2c3c20edebb3e573011ead8878a65e5329b23`。

## 7. 数据库样本与迁移前恢复点

### 7.1 对象数量

| 样本 | 阶段 | schema max | migrations | table / index / trigger | integrity / FK violations | Bytes | SHA-256 |
|---|---|---:|---:|---|---|---:|---|
| 空库 | — | 1309 | 137 | 200 / 145 / 75 | ok / 0 | 2,547,712 | `3e5e2db6dbe63193579f42bf45bc6b02504db74d8ae7b80ec75150884478257a` |
| 升级库 | 迁移前 | 1307 | 135 | 197 / 144 / 75 | ok / 0 | 2,551,808 | `67aefda4bc5d342d4d89b4b0a5a37f44a5d182ff697997a8dfde01575b815213` |
| 升级库 | 迁移后 | 1309 | 137 | 200 / 145 / 75 | ok / 0 | 2,580,480 | `86e3d6c5a4231de7e5136be2bcfb625dbf793082bedbf900bdd99112e943f2b8` |
| 部分迁移库 | 迁移前 | 1308 | 136 | 199 / 145 / 75 | ok / 0 | 2,572,288 | `990d1685cb4647d7a4a6b05e92a0ad1cc61ea44fd36aa0bd8002948f73c9e03b` |
| 部分迁移库 | 迁移后 | 1309 | 137 | 200 / 145 / 75 | ok / 0 | 2,580,480 | `8d62dc61ecdbfb1bd85ac7ba60eebdd973933a7c120f219a5fc7775d46b54efe` |
| 种子库（恢复点） | — | 1309 | 137 | 200 / 145 / 75 | ok / 0 | 2,580,480 | `c73a3c84043000932f5b50883ff350ed1c71b678f7ba4af95e67a2390a4c0357` |

- 种子库关键行：`account=4`（管理员+A+B+C）、`device=5`、`social_conversations=1`、`social_members=3`、`messages=5`、`schema_migrations=137`。
- 1307→1309 增加 2 个 migration、3 个 table、1 个 index；业务行 `account/device/invite/conversation/member/message` 保持不变。
- 1308→1309 增加 1 个 migration、1 个 table；其余业务行保持不变。
- 所有样本 `PRAGMA integrity_check=ok`、外键违规为 0。

### 7.2 恢复点

| 恢复点 | 本地目录（未入库） | schema | DB SHA-256 |
|---|---|---:|---|
| 种子库 | `evidence/db/restore-points/seed-1309/` | 1309 | `c73a3c84043000932f5b50883ff350ed1c71b678f7ba4af95e67a2390a4c0357` |
| 升级前 | `evidence/db/samples/upgraded/pre-upgrade-1307/` | 1307 | `67aefda4bc5d342d4d89b4b0a5a37f44a5d182ff697997a8dfde01575b815213` |
| 部分迁移前 | `evidence/db/samples/partial-migration/pre-upgrade-1308/` | 1308 | `990d1685cb4647d7a4a6b05e92a0ad1cc61ea44fd36aa0bd8002948f73c9e03b` |

恢复动作：停宿主 → 将对应目录的 `host.sqlite` 与 `host.sqlite.kek` 一并复制回数据目录。KEK 受当前 Windows 用户 DPAPI 保护，数据库二进制和 KEK **不提交到公开仓库**；仓库提交对象数量、路径、完整性和 SHA-256 清单。

### 7.3 样本构造限制

- “升级前/部分迁移前”不是旧二进制的自然产物，而是：先用基线宿主建库并写入真实账号/群/消息，再只移除 1308/1309 新增的 schema 对象和 `schema_migrations` 行，再用基线 `SqliteDatabase/defaultMigrationPlan` 重放迁移。
- 该方法适合 B0 固定样本与恢复点；B1 仍需用真实旧宿主二进制或历史发布包再做一次自然升级。

## 8. A 主人 / B 访客 / 重入账号

| 角色 | accountId | 显示名 | 设备名 |
|---|---|---|---|
| `A_owner` | `wEDODwAgbXkz_-NkU0I1xQ` | B0-A Owner | `b0-device-A` |
| `B_guest` | `Bo8fGEdDaK69E4SULYW5hA` | B0-B Guest | `b0-device-B` |
| `C_reentry` | `kKAH4wap-oyMKr96VkdhXA` | B0-C Reentry | `b0-device-C` |

- 群：`DJ63eOOzYwtXZ3hjFfCo_tOP`，`R3-B0 基线复验群`，owner=A，`historyVisibility=joined`。
- 可见性实测：A=[1, 2, 3, 4, 5]；B=[1, 2, 3, 4, 5]；C 初次入群=[1, 2]；C 被移出时 HTTP 404；C 重入后=[5]，响应 `firstVisibleSeq=5`。
- 结论：C 重入后只看到重入后的 seq 5，看不到离开期间的 seq 3/4；这正是后续 A1/A3/G3b 的历史下界样本。
- 密码和 token 仅在工单本地交接文件保存，不进入仓库；账号全部为合成、可撤销测试数据。本轮未在实体双机登录 A/B/C。

## 9. 17 工具表（`agent_app_tools.dart:17–33`）

| 分组 | 工具 | capability | 声明行 | 常量 |
|---|---|---|---|---|
| 读取 | `list_conversations` | `appReadConversations` | `agent_app_tools.dart:17` | `listConversationsTool` |
| 读取 | `read_messages` | `appReadMessages` | `agent_app_tools.dart:18` | `readMessagesTool` |
| 读取 | `list_groups` | `appReadGroups` | `agent_app_tools.dart:19` | `listGroupsTool` |
| 读取 | `get_own_profile` | `appReadProfile` | `agent_app_tools.dart:20` | `getOwnProfileTool` |
| 读取 | `search_messages` | `appReadSearch` | `agent_app_tools.dart:21` | `searchMessagesTool` |
| 读取 | `list_favorites` | `appReadFavorites` | `agent_app_tools.dart:22` | `listFavoritesTool` |
| 读取 | `list_scheduled_messages` | `appReadSchedule` | `agent_app_tools.dart:23` | `listScheduledMessagesTool` |
| 读取 | `list_moments` | `appReadMoments` | `agent_app_tools.dart:24` | `listMomentsTool` |
| 读取 | `read_memory` | `memoryRead` | `agent_app_tools.dart:25` | `readMemoryTool` |
| 读取 | `read_persona` | `appReadPersona` | `agent_app_tools.dart:26` | `readPersonaTool` |
| 写入 | `send_message` | `appWriteMessage` | `agent_app_tools.dart:27` | `sendMessageTool` |
| 写入 | `create_scheduled_message` | `appWriteSchedule` | `agent_app_tools.dart:28` | `createScheduledMessageTool` |
| 写入 | `write_memory` | `memoryWrite` | `agent_app_tools.dart:29` | `writeMemoryTool` |
| 写入 | `publish_moment` | `appWriteMoment` | `agent_app_tools.dart:30` | `publishMomentTool` |
| 文件 | `save_file` | `appWriteOwnerFiles` | `agent_app_tools.dart:31` | `saveFileTool` |
| 文件 | `list_files` | `appWriteOwnerFiles` | `agent_app_tools.dart:32` | `listFilesTool` |
| 文件 | `read_file` | `appWriteOwnerFiles` | `agent_app_tools.dart:33` | `readFileTool` |

- 计数：读取 **10**、写入 **4**、文件 **3**，合计 **17**；capability 映射覆盖全部 17（`agent_app_tools.dart:39–58`）。
- 实际实现由 `AgentAppTools` 4 个、`AgentReadTools` 8 个、`AgentWriteTools` 5 个组成，生产 composition root 合计 17。
- 工具不是无条件全暴露：按实时 policy、`_toolEnabled` 和 tool budget 过滤；无人值守计划另有 13-ID 只读 tier，排除 `read_memory`、4 个写工具和 `save_file`。
- **`create_document` 不在基线**：17 个常量、三处 factory、MCP、schedule、测试均无注册；基线文档指导仍是 `save_file` + RTF。R3 的“17+1”属于 G4a/D2 新增。

## 10. R3 入口状态（已实现 / 待回归 / 需新增）

| 区域 | 基线状态 | 关键证据 |
|---|---|---|
| 17 app tools | 已实现 | `agent_app_tools.dart:17–33`；三个实现列表 4+8+5 |
| `create_document` / 17+1 | 需新增 | 无 app/MCP/schedule/test 注册；仅 sample bundle 文本命中 |
| 附件当前 owner/conversation 权限 | 待回归 | `messages/attachments.dart:572–624,1146–1194` |
| A1 source ref + 统一可见性/回填 | 需新增 | 无 `attachment_refs/sourceSeq/scopeId` |
| scheduled host cursor/status | 已实现 | `messages/scheduled.dart:202–297`；HTTP 接受 `status/limit/cursor` |
| M3 client/agent 续页 | 需新增 | client `ScheduleLoaded` 无 `nextCursor`；agent 列表无 continuation |
| P2-03 search continuation | 已实现 | host `search.dart:65–245`；client parse + “继续搜索” |
| P2-01 account merged read | 已实现 | migration 1309、`message.read`、`readState=1` |
| door protocol/routes | 已实现（持久化待验） | Web `enter-home/door-interact/door-state`；host routes；door registry 仍进程内 |
| interior GLB / manifest | 已实现 | 13 GLB / 18,004,360 B；manifest v2 |
| online self-home / friend interior | 待回归 | host 可进；client 好友家仅提示，不是好友内景 |
| DSH Go embedding / lifecycle | 需新增 | 无 `go.mod`、DshService、GoMobile 或嵌入源码 |
| `jingyu-persona` 注入 | 需新增 | 无预设/注入桥 |
| Host history seed / attach | 需新增 | 无 `session_api/createFromData/attachSession` |
| 五格式文档引擎 | 需新增 | 无 `packages/jingyu_documents`；work-modes 仅为既有 sample |

`docs/implementation-status.md` 的“跨端已读未实现”已是历史快照；基线代码已有 migration 1309、`message_account_reads`、`message.read` 和 `readState=1`。

## 11. 缺口、风险与后续工单输入

1. **实体设备缺失**：本轮只能证明模拟器可安装/启动；W0/G0/V1 必须补 arm64 真机、双机和真实 WebView/性能数据。
2. **Nightly 基线为红**：同提交 Android Nightly 因 emulator boot timeout 失败；不是测试断言失败，但需稳定复跑。
3. **release 包未重建**：无保护 keystore，只交付 baseline debug；分支 `1.2.0+10/+11` 不在 main，不能当基线。
4. **版本降级覆盖**：模拟器从 +11 覆盖到 +8 仅用于保留数据启动，不能当作正常升级通过。
5. **DB 样本为合成旧版本**：B1 需用真实旧宿主/发布包再验证自然升级、断电和重复迁移。
6. **DB/KEK 不入公开仓库**：恢复点只在同机工单目录可用；仓库提供哈希和对象计数。
7. **3D manifest 无 checksum**：W0 应把本报告逐文件摘要纳入版本化校验。
8. **DSH 与文档能力均为新增**：G0/G3/G4/D0/D2 不存在可回归的基线实现。
9. **文档漂移**：`storage/migrations.dart` 范围注释与 `docs/implementation-status.md` 已过时，B1/文档工单应校正。

### 给后续工单的直接输入

- **B1**：schema 1309 / 137 migrations；空库、1307、1308 三个恢复点；真实迁移语义与 KEK 约束。
- **W0**：AVD/API 36/WebView 133；13 GLB 摘要；9 门是 13 passage 的铰链子集；manifest 无 checksum；实体机仍缺。
- **D0**：基线无 `jingyu_documents` / `create_document`；work-modes 只是 browser sample。
- **G0**：基线无 DSH Go / persona / Host history bridge；debug 包三 ABI；release 需保护 keystore；实体 arm64/x86_64 矩阵待补。

## 12. 仓库内证据

- `data/ci-baseline.json`：同提交三次 CI 运行。
- `data/toolchain.json`：版本、锁与文件摘要。
- `data/baseline-tree-verification.json`：4,494 blob 校验。
- `data/tools.json`：17 工具与 capability。
- `data/three-d-assets.json`：13 GLB + default VRM。
- `data/db-object-counts.json`：四组数据库计数与恢复点。
- `data/accounts-summary.json`：账号、群、消息与重入可见性。
- `android/device-info.txt`：模拟器与 WebView。
- `android/README.md`：完整构建、安装、启动、录屏与限制记录。
- `android/baseline-launch-01.png`、`android/baseline-launch-02-favorites.png`、`android/baseline-launch-03-final-chat.png`：实际启动画面。
- `android/baseline-launch-walkthrough.mp4`：实际 `screencap` 帧编码的安装后走查。
- `android/install-version-change.txt`：安装前后版本/ABI/时间。

## 13. 复现要点

```text
git checkout 6268097e6a551c011a4cb4b37730032e11eb8380
flutter --version                 # 3.50.0 / Dart 3.14.0
(cd apps/client_flutter && flutter pub get --enforce-lockfile)
(cd apps/host && dart pub get --enforce-lockfile)
flutter build apk --debug
adb install -r <baseline-debug.apk>   # 本 AVD 需额外 -d 才能从 +11 降级到 +8
adb shell am start -n com.jingyu.client_flutter/.MainActivity
```

数据库样本需要同一 Windows 用户的 DPAPI KEK；仓库内的计数与 SHA-256 用于核对，不宣称可跨机器直接恢复。
