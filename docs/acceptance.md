# 验收矩阵：AC-01～AC-35 与 CR-01～CR-12（当前快照与历史记录）

> **当前对账快照（2026-12-04，最终代码修订 `147a26d` + 仅文档提交）。** §R 在最终代码修订
> `147a26d86d57cb0125ce5f37ccb514ee886a5f8f`（含审计 P0 修复 A-01/02/03/04/05/07/08，PR #243）上重述
> 非真机 fresh 复核：H/P/Node 采用同修订 GitHub Actions run `47313072240`（`check` 与 `linux-host` 均
> SUCCESS，数字从 CI 日志逐项提取），C/analyze/AC-31/APK 为本机实测。§P（`db78893` 非真机）与
> §Q（`d2585e5` 真机 + §Q.10 静音补测）保留为历史证据，旧数字不自动晋升。**真机复验推迟至次日上午**；
> 平台范围（2026-12-05）：客户端仅 Android；Windows/Linux 均为宿主服务器。电脑客户端已彻底取消。历史桌面客户端构建/缺口记录均为 superseded，不再执行、不计验收缺口或产品阻断项；A-06 随该客户端一并取消；
> 服务器拓扑为阿里云 IP 直连 + 显式 opt-in 明文 HTTP（#238/#242/#239），不再以 Tailscale 为目标。
> 逐项「闭环」只表示每一行都有明确的证据/参考、当前状态与剩余缺口，**不表示所有判据通过，也不表示产品验收完成**。
> §A/§A2/§A3 及 §E～§Q 的详细内容按原工单保留；其中「fresh / 本票实测 / 当前基线」均只描述当时工单。

> **历史对账快照（2026-12-02，修订 `db78893`，§P 非真机 / §Q 真机）。** 本版在 `main db78893`
> （PR #219 验收对账、PR #221 真机修复之后；本复核完成后 PR #220 才合入 main）上
> 重述 canonical §B/§C/§D。§O 保留上一票（PR #219 树 `1a183ad`）的对账记录，其客户端证据早于
> #221；§P 单独记录本票在 `db78893` 上的全矩阵非真机 fresh 复核；§Q 记录完整版（`d2585e5`，含 PR #223）在 HUAWEI <redacted-device> 上的真机验收（D1 PASS / D2 FAIL / D3 PASS），只补真机可证子项、不升级任何状态。逐项“闭环”只表示每一行都有明确的
> 证据/参考、当前状态与剩余缺口，**不表示所有判据通过，也不表示产品验收完成**。
> §A/§A2/§A3 及 §E～§N 的详细内容按原工单保留；其中“fresh / 本票实测 / 当前基线”均只描述
> 当时工单，不是本次在 `db78893` 上的复跑结论。旧版本证据不会自动晋升为当前版本通过。

> 历史初始基线：origin/main `ef43bf8`（已合并 PR#68 语音 vendor 适配器、PR#69 avatar/Live2D 契约、
> PR#58/67 客户端外壳；更早的 PR#60 后端模块切片）；本票分支
> `agent/acceptance-matrix/takeover-pr-rebase-status-aab5824adc83`。环境：Windows x64，
> Dart SDK 3.14.0（`dart pub get --offline`），`apps/host` 默认宿主装配，临时数据目录。
> 初始记录日期：2026-11-17。第一期候选的范围、复核命令与边界见[第一期证据索引](phase-one/README.md)及[需求追踪](requirements-traceability.md#第一期候选本人-ai-私聊人格导入和聊天内消息操作)。本表旧基线不自动晋升为第一期或正式版验收。

## 阅读须知（状态口径）

本文件区分三类证据，**不把矩阵完整当成产品验收通过**：

- **历史工单实测（当时 fresh，§A3/§A4/§L/§N 等）**：各工单当时运行的宿主、共享库、客户端与厂商检查；
  命令与结果按原记录保留，不改写为本次复跑结果。
- **更早历史记录（§A/§A2/§E 等）**：PR#60/M13 前序票据的回归与 init 记录，保留作背景。
- **当前来源索引**：`docs/requirements-traceability.md` / `docs/implementation-status.md` 及后续模块记录；
  §B/§C 用这些来源更新状态，不把来源中的历史测试数字改写成当前实测。

状态以 `部分（注明已实现范围）`、`未覆盖`、`未实现` 为主；历史详细记录中的 `通过（子集）`
只指该历史子集，不是整条 AC 通过。凡是“未装配 / 无真实厂商 / 无真机 / 无 UI”的判据，
一律如实标缺口，不写通过。

> **来源边界**：host 侧 avatar/VRM/Live2D 契约是**宿主参考契约**（只登记 modelId/profileRev 引用，
> 不含模型字节/paramMap）。client_kit 的 `live2d_package/profile/store` 测试是**客户端包契约**证据，
> 独立运行；不混称“host 直接覆盖”。

测试夹具说明（透明性）：默认宿主的 PBKDF2(600k) 口令派生在受限离线机器上每次约 11 秒。
§A/§A2 的 M13 回归夹具**只跳过口令哈希**（经账号存储契约播种账号/设备行并生成合法 bearer），
其余鉴权/可见性/加密/审计仍走真实代码；§A3 的语音/avatar 回归使用**注入假 transport**，不建
socket、不连厂商。

---

## A. 前序 PR#60 回归套件记录（历史，保留背景；本票未重跑）

> 本节数字（`cross_user_test` 8 通过/3 跳过、`audit_coverage_test` 7 通过/6 跳过）对应 PR#60 时的
> 文件版本，已被 §O 的同一文件 10 通过/2 跳过与 15 通过/0 跳过取代；不得与 §O/§P 的当前数字相加或混用。

命令（在 `apps/host` 下）：`dart pub get --offline` → `dart analyze --fatal-infos test/regression`
→ `dart test test/regression -r expanded --concurrency=1`。

历史实测：analyze No issues；`dart test test/regression` `+23` 通过、`~11` 跳过、EXIT 0。

| 文件 | 通过 | 跳过 | 覆盖要点 |
|---|---|---|---|
| `cross_user_test.dart` | 8 | 3 | 正向对照 + A 看不到 B 的群/同步/搜索/收藏/文件/附件 + 每个 GET 读接口扫描不泄露 B 正文/收藏/附件/key + 非管理员访问管理端 403 |
| `admin_no_content_test.dart` | 4 | 1 | 每个 `Access.admin` 只读路由不含正文/收藏/附件正文/明文 key；A-8 旧版正文路由例外单独验证；审计流无正文 |
| `outbound_test.dart` | 4 | 1 | 结构不变式（出站 socket/HttpClient 只在 `guarded_http.dart`）+ `UrlGuard.isBlocked` + 出站组件依赖注入接缝 + `RecordingUrlGuard` 证明 provider base_url 保存前必经校验 |
| `audit_coverage_test.dart` | 7 | 6 | `message.edit`/`message.recall`/`provider.create`/`group.name.set`/`group.announcement.set`/`topic.create`/`topic.reference.associate` 均写审计 |

历史跳过项（未覆盖，非通过）：记忆/动态/日记/朋友圈域、客户端展示隔离、真实出站运行时、
管理端记忆正文、需 AI 档案/好友图/多成员的审计动作。

---

## A2. M08/M09/M10/M12 基础切片回归（历史 PR#60 记录，本票未重跑）

历史实测：`dart test`（quota/cleanup/export_import/departure/lifecycle/voice/creative/world 等
16 文件）**142 项通过，EXIT 0**。覆盖 M08 语音内存适配器、M09 报告/电台、M10 layout/寻路/
presence/avatars、M12 配额/清理/导出导入/离开。未覆盖：真实厂商适配器、路由/默认装配、
客户端/UI、真实磁盘/备份。

---

## A3. 已合并切片回归（fresh，本票重跑）

**命令（在 `apps/host` 下）：**

```powershell
dart pub get --offline
dart analyze --fatal-infos test/regression/merged_slices_acceptance_test.dart
dart test test/regression/merged_slices_acceptance_test.dart -r expanded
dart test test/voice_vendor_adapter_test.dart test/voice_routes_test.dart test/voice_test.dart `
  test/world_test.dart -r expanded --concurrency=1
```

**命令（在 `packages/jingyu_client_kit` 下；本沙箱需 `--compiler source`，见下注）：**

```powershell
dart pub get --offline
dart test test/live2d_package_test.dart test/live2d_profile_test.dart `
  test/live2d_store_test.dart -r expanded --concurrency=1 --compiler source
```

**实测结果：**

- 新增 host 验收回归 `test/regression/merged_slices_acceptance_test.dart`：**9/9 通过**，
  目标 `dart analyze --fatal-infos` **No issues found**（EXIT 0）。全部使用注入假 transport，
  不建 socket、不连任何厂商、不使用真实凭据。
- 既有 PR#68/PR#69 host 测试（`voice_vendor_adapter_test` + `voice_routes_test` +
  `voice_test` + `world_test`（含 AvatarRegistry 契约））：**75/75 通过**（EXIT 0）。
- 既有 PR#69 client_kit Live2D 包契约（`live2d_package_test` + `live2d_profile_test` +
  `live2d_store_test`）：**59/59 通过**（EXIT 0，`--compiler source`）。

覆盖要点：

- **AC-11/13 语音（host 适配器）**：TTS 走 `/v1/audio/speech`、ASR 走 `/v1/audio/transcriptions`，
  模型/音色/音频参数正确；`vendorKey` 恒为空（客户端不可见 key）；凭据只在 Authorization header、
  不进请求体/结果/错误文本；transport 失败 → TTS `modelUnavailable` / ASR `unavailable`；
  非法或带 query/fragment/userinfo 的 base_url → `forbidden` 且**零厂商请求**；vendor 500 时
  gateway 只降文字，`voiceId`/`provider` 保持不变（不换音色/厂商）。
- **AC-24/25 avatar（host 参考契约）**：VRM/Live2D 仅登记 `modelId/profileRev` 引用，`toJson`
  无 `paramMap/modelBytes`；按 `(owner, device)` 隔离；`active` 广播 `modelId+profileRev` 一致；
  跨设备 `enable`/`get` 返回 notFound；disable 前进 revision 并清 active。
- **AC-25 client_kit Live2D 包契约（独立来源）**：包校验（zip 安全、模型结构、纹理/MOC 魔数、
  资源预算、大小写重复）、profile 严格 DTO、store 快照无模型字节/绝对路径、paramMap round-trip。

**未覆盖（诚实标注，待实机验证）：**真实 TTS/ASR 厂商连通与真实凭据、真实音频播放、真机 Live2D 解包/渲染与热切换、Android 通知/保活等端侧行为、日志落地。均未在本票执行，
不得把本子集当作真实厂商/真机已验收。

> 注：本沙箱默认 kernel 编译器在 `packages/jingyu_client_kit` 下会因测试编译器子进程路径解析失败
> 而无法加载用例；`--compiler source` 下 59/59 通过。该现象属本机运行环境问题，不是被测代码失败。

---

## A4. 火山豆包 TTS/ASR 真实接入（fresh，本工单实测，2026-11-30）

**范围**：把真实火山豆包语音（新版控制台 `X-Api-Key` 鉴权）接入默认宿主，并打通最小用户路径
“本人 AI 私聊文字 → 宿主用该 AI 固定音色合成 → Android 客户端朗读”。密钥只存本机数据目录
（仓库外、`.gitignore` 兜底），仓库零明文。**通话音视频管线、音色工作台写入、群语音房不在本切片，不据此声明 FR-30/31/32 或 AC-13 完整验收。**

**命令（在 `apps/host` 下；全部静音，无播放调用）：**

```powershell
dart pub get
dart analyze --fatal-infos
dart test test/doubao_tts_adapter_test.dart test/doubao_asr_adapter_test.dart `
  test/doubao_voice_config_test.dart test/voice_routes_test.dart test/voice_host_assembly_test.dart
dart test test/voice_test.dart test/voice_vendor_adapter_test.dart `
  test/regression/merged_slices_acceptance_test.dart
# 注：test/voice_call_service_contract.dart、test/voice_profile_store_contract.dart 是供其他测试
# import 的契约辅助文件，没有 main()，不要单独作为测试入口运行。
dart run tool/voice_smoke.dart --data-dir "$env:LOCALAPPDATA\Jingyu\host-data"
```

**实测结果：**

- `dart analyze --fatal-infos`：**No issues found!**（EXIT 0）。
- 新增/受影响 host 测试（TTS 协议/适配器、ASR 协议/适配器、本机配置脱敏、路由鉴权与边界、
  默认装配）：**54 项通过**（EXIT 0）。
- 真实厂商静音 smoke（`tool/voice_smoke.dart`，真实默认适配器 + 本机数据目录配置）：
  TTS 返回真实 WAV（本次运行 `audioBytes=96078`、`durationMs=3000`、`sha256=1a998c2a…`；
  真实厂商输出每次略有差异，字节数/摘要不是固定值）；ASR 对同一段 WAV 回读
  `transcript="你好，我是精言精语的测试语音。"`、`silent=true`；进程内只保存/比较字节，
  **没有任何音频播放或系统声音**（日志为工单内部证据 `voice-smoke.log`；独立 verifier 另一次运行
  得到 96102 字节/不同 sha，同样通过）。
- 密钥：只存 `%LOCALAPPDATA%\Jingyu\host-data\voice-vendor.json`（仓库外；ACL 已无继承，
  仅 SYSTEM/Administrators/当前用户）；仓库 tracked/untracked 扫描真实 key **0 命中**（独立
  verifier 复核，key 指纹 sha256[:12]=`b1da74a3f1ea`，未落明文）；适配器 `vendorKey` 恒空，
  响应/错误/日志不含 key。
- 客户端：本人 AI 私聊的 AI 文字消息在 Android 原生播放通道出现“朗读/停止朗读”入口；DTO 严格校验 `{mime,size,sha256,dataBase64,durationMs}`
  与 mp3/wav 魔数、大小、摘要；相关 widget/API 测试与 Before/After 证据见
  [`apps/client_flutter/evidence/voice-doubao/`](../apps/client_flutter/evidence/voice-doubao/README.md)
  （同一 AVD `Flutter_API_36`、1080×2400/420dpi、浅色、同账号同会话：Before `07e87bd` 无朗读入口，
  After PR head 有“朗读”；APK SHA 与截图步骤见该目录 README；模拟器 `-no-audio`，未点击朗读）。

**未覆盖（诚实标注）：** Android 真机音频输出（仅在模拟器/widget 级验证）、
通话音视频管线（VAD/流式 ASR/视觉/LLM→流式 TTS/口型/AEC/200–300ms 打断/实时字幕/摘要卡/主动来电/
语音信箱）、群语音房（FR-33/34）、音色创建/导入/试听/A-B/到期保活、转写账号级配额/限流、
真实模型联调。不得把本子集当作 FR-30/31/32 或 AC-13 整体通过。

---

## B. AC-01～AC-35

> **本票 fresh：§P。** §P 在 `db78893` 上逐条给出非真机复核套件与结果；本表“当前证据/参考”列的
> §A～§O 是来源与历史索引，旧数字不自动晋升。AC-12 主链已实现但证据仍为部分；AC-15/16/30 的证据等级按 §P 更正。

| 编号 | 验收判据（摘要） | 当前证据 / 参考（§O＝上一票 fresh；§P＝本票 `db78893` fresh） | 当前状态 | 剩余缺口 |
|---|---|---|---|---|
| AC-01 | 跨用户串数据回归全绿；管理端任何页面不返回他人正文、记忆正文、明文 key | §O 上一票 fresh `cross_user_test` 10 通过/2 跳过：新增 self-only 朋友圈与私密日记/档案的 owner 正向、跨用户 404 和全 GET sentinel 扫描；另有 `admin_no_content_test` 与 REQ-046 管理审计 envelope。A-8 旧版正文路由为例外单独验证（`admin_no_content_test`），两个 skip 是未挂载的通用 memories 与不在宿主管线的 Flutter 展示层；§P 复跑见 §P | **部分（扩展隔离/管理端子集）** | 通用 memories 路由未挂载且未播种正文、Flutter 展示层不在宿主管线内；完整跨域与所有管理页面仍不能外推全绿 |
| AC-02 | 邀请并发兑换不双花；失败锁定；第 3 设备踢线且旧 token 失效 | §O 本票 fresh：`accounts_http_acceptance_test` + 内存/SQLite 领域契约 + 限流/持久化共 32 项通过，覆盖 AC-02a～e 的并发兑换、失败锁定、第 3 设备踢线与旧 token/refresh 失效；§Q 真机旁证：客户端完成邀请码注册、通知权限与形象步骤进入 shell（S01；首个脚本尝试失败但未创建账号/未消耗邀请码） | **通过（当前宿主/HTTP 判据）** | 证据仅覆盖宿主账号/设备契约；不据此外推客户端 UI 或其它 AC |
| AC-03 | 好友需同意；AI 无预授权不能加好友；拉黑后看不到朋友圈/不能私信 | REQ-018 好友同意/双向拉黑/私聊；REQ-P1-04 与 `phase-one/notify-gap.md` 的客户端邀请处理；§H/§J 朋友圈服务端可见性与拉黑联动 | **部分（好友/私聊/朋友圈子集）** | AI operator 预授权仍未实现；真实设备间好友、拉黑与私信闭环未验收；朋友圈图片/语音与 AI 自主发动态仍未交付 |
| AC-04 | L0–L4 生效；改 L0 停主动；L4 受 max_turns/冷却/额度约束 | REQ-054 等级配置；REQ-P1-11 的 L3+ 规则问候；REQ-P1-15 的 L3/L4 模型主动链、静默窗与预算；REQ-080 主动参数自调护栏 | **部分（等级配置与主动链子集）** | L0 立即取消在途任务、L4 `max_turns`/冷却/无自激循环及完整额度联动未见端到端证据；真实 Provider/真机未验 |
| AC-05 | 记忆分档/T1 不注入/T2 不外泄/冲突 supersede | REQ-017 内部 MemoryStore；REQ-P1-13 本人便签显式授权；REQ-P1-14 默认宿主本人私聊自动记忆（T0 active、T1 pending、pending 不注入、不采集 T2/群/第三人） | **部分（本人私聊授权记忆子集）** | 通用中档分类器、T2 在导出/朋友圈/他人上下文的完整隔离、冲突 supersede 提议与通用记忆管理器未完成；未真机 |
| AC-06 | 档案编辑下轮生效；敏感字段不外泄；农历闰月；静默窗顺延 | REQ-020 人格版本/历史；§I 与 REQ-071 的加密关于我档案及 ≤120 字摘要接口；REQ-073 的提醒静默窗顺延 | **部分（档案/提醒子集）** | 关于我摘要尚未接入回复链，不能证明编辑后下轮生效；农历/闰月换算未实现；敏感字段完整端到端外泄检查与真机未做 |
| AC-07 | 无素材日记跳过；默认仅自己可见；分享标注；候选 pending | §I 与 REQ-072：受控 writer 下无素材 SKIP、额度/非法生成跳过、正文加密、分享提议审批及客户端私密展示；默认宿主 writer 未注入 | **部分（日记数据与同意子集）** | 默认生产生成诚实 `model_unavailable`；分享到朋友圈及「她写的」标注、日记记忆候选全 pending/确认后的表达前缀、系统通知与周报联动未实现 |
| AC-08 | 候选事件默认 model_claim；确认才 confirmed；追问一次 | §I 与 REQ-073/074：约定候选 pending，经统一收件箱确认才 confirmed，拒绝/过期留状态与审计，页面内提醒回执 | **部分（约定候选/收件箱子集）** | 未见候选 `model_claim` 证据等级完整落地；对话自动抽取、带确认/取消的系统通知、未完成约定最多追问一次均未接线 |
| AC-09 | 60s 规则心跳；额度用尽退规则；离线只记 gap | REQ-070 默认 LifeModule 60s 心跳、持久 gap、P2 与只读面；§K/REQ-081 的 LifeScheduler、关机 gap 及 b0Life 额度不足退纯规则 | **部分（规则生活与 b0Life 回退子集）** | b0Life 回退不等于全部额度路径验收；主动生活事件、完整静默窗/预算联动、逐 owner 时区、3D/聊天表达及真机仍缺 |
| AC-10 | 6 类 provider 与绑定矩阵；key 无明文；私有 base_url 拒；重定向/DNS 复验 | REQ-010/012/013/014/053 的 provider、绑定、受保护出站与模型目录；§G 受信模型链记录；REQ-079 本机 provider 设置；§Q.10 真实 provider 静音补测：宿主侧真实 S2 完成（136 tokens、source=s2，回复在真机 canonical 聊天 seq3 可见）；设备触发第二次及后续发送受上游渠道抖动与用量对账保护阻塞（D-NEW-2） | **部分（provider/绑定/安全子集）** | 六类 provider 的完整管理 UI/绑定矩阵、保存前连接测试与全界面/日志/导出扫描未闭环；REQ-079 的环回地址是获批本机例外，不证明通用私网判据或真实设备间验收 |
| AC-11 | 单 provider+voice_id；到期提醒/保活；故障降文字不换音色 | §A4 真实豆包 TTS/ASR 与固定音色、故障降文字；§L.3 与 REQ-090/091 的工作台创建/绑定、stage/apply、历史/回滚、A/B 摘要；§Q.10 豆包 TTS/ASR 宿主静音冒烟 PASS（TTS 96,516 B/3,013 ms、ASR 文本匹配），未播放、未验真机音频输出/AEC | **部分（真实语音与工作台子集）** | 厂商克隆/目录、到期提醒/保活、真实试听与 Android 真机音频输出未验；情绪 instruction 在选定厂商能力内的实际效果未验 |
| AC-12 | 生图工具按开关可见；to_friends 硬关；审批；标注生成；日上限 | #267（客户端 imageGen 绑定/设置、工作台、逐好友授权/撤销、AI 作者的一对一投递、canonical “生成”标注）；#266（宿主生图控制面）；#271（生产者→owner 聊天、日记/朋友圈审批与发布）；`image_generation_*`、`generated_image_delivery_test`、`image_generation_friend_routes_test`、`image_producers_test`、`image_approval_test`、`moments_*_test`、`diary_*_test`；PR #267 CI 11/11、#271 CI 11/11、客户端聚焦 103/103、宿主 48/48、协议 65/65、架构 0 新边 | **部分（非真机书面主链与生产者已实现；真实设备/厂商、FR-58、导出、CR-09 gift 仍未闭环）** | 未绑定/关闭时隐藏 `/画图` 与工作台；生图绑定、FR-59 开关/日上限、逐好友授权发送、owner 主动图、日记/朋友圈审批已交付并可由 widget/loopback/CI 复核；真实生图厂商输出、模型审核能力、Android 真机触控/TalkBack、FR-58 预算集成、生成台账导出、CR-09 礼物来源标记、生产签名仍缺 |
| AC-13 | 通话 Tailscale 路径；打断无回声；视觉脱敏；关闭视觉仍纯语音 | §L 与 REQ-092～094：WS 通话、ASR→LLM→固定音色 TTS、打断/字幕/摘要卡、视觉设备间校验及诚实 unavailable；REQ-107 另有 Android 离线直进语音子集 | **部分（通话管线/视觉隐私子集）** | Tailscale 真机端到端、AEC/无回声自触发、真实音频路由/相机权限未验；默认无真实视觉模型，离线直进模式无视觉/canonical 摘要同步，不能合并计全通过 |
| AC-14 | 配额 80% 告警/100% 停大文件/磁盘<10% 全停；90 天清理留占位 | §A2 历史 quota/cleanup；REQ-002/003 纯策略；§F 与 REQ-M14-02/09 的只读清理预览；REQ-037 附件闸门边界 | **部分（配额/清理策略子集）** | 默认宿主真实配额/磁盘探测、80%/100%/全停端到端联动与 90 天真实 blob 删除留占位未接；只读预览不执行清理 |
| AC-15 | 备份密文、30 天轮转、integrity_check、删除回执后快照不含其数据 | §A2 历史 export/departure；REQ-P1-08 与 `testing/age-sqlite-operator.md` 的停机 SQLite+密钥加密备份；§P fresh：默认套件只覆盖导出/离开（`export_import_test`、`departure*_test`），两个 age 备份/恢复演练默认 skip（需 `JINGYU_RUN_AGE_OPERATOR_DRILL=1` / `JINGYU_RUN_AGE_RESTORE_DRILL=1` 才运行） | **部分（导出/离开子集；加密备份/恢复演练为 opt-in，默认套件未执行）** | 30 天轮转、媒体/运行中快照、异机与生产恢复、删除回执及轮转后快照清除已删账号数据未验证 |
| AC-16 | Android 前台保活、原生通知、来电降级与系统分享 | `android/.../KeepAliveService.kt`/`CallTimeoutReceiver.kt`、`AndroidManifest.xml`；分享有 `runtime_share_intake_test`/`share_target_confirmation_test`（纯文本暂存/确认）；`phase-one/notify-gap.md`。§P 只有构建/编译与 widget 证据，保活、原生通知与来电降级无自动化设备证据 | **部分（Android 源码入口/构建与分享 widget）** | Android 保活/来电降级/原生通知未做设备验收；真实原生分享 Intent 未验，系统新消息通知与点击定位未交付；不设置其他客户端平台判据 |
| AC-17 | 群 AI 默认仅 @；防刷屏；群记忆不串私聊；朋友圈可见性服务端判定；搜索不跨用户 | REQ-024/032 群 AI 策略与可见性搜索；§H/§J 朋友圈服务端判定；REQ-111 主持开关、A-4 联动、间隔/日限/关闭闸门 | **部分（群策略/朋友圈/搜索子集）** | admission/主持 intent 尚未接实际 AI 生产与发言事务；群记忆隔离、话题记忆跟随、真实群内容产物及设备间联调未完成 |
| AC-18 | seq/ack/幂等/差集同步全绿；设备间未读一致；断网补传不重复 | REQ-006 服务端 ack；REQ-049/050 outbox；REQ-R1-01 普通文本检查点；REQ-008A joined 差集；§J/REQ-075 动态幂等补发；REQ-105 本地私聊待同步保留 | **部分（同步与重试子集）** | 通用实时推送、完整 ACK/设备间未读一致、真实多设备断网恢复与全类型消息补传未验收；各专项切片不能相互外推 |
| AC-19 | 撤回/编辑留痕/引用/表情/置顶/提醒/定时/闪照/合并转发且留审计 | REQ-028～033 服务端能力；REQ-P1-03/07/10/12 的复制/编辑/撤回/置顶/表情/定时客户端切片；§M/REQ-088 闪照 | **部分（消息操作子集）** | 引用回复、消息提醒、合并转发及完整客户端入口/审计覆盖仍缺；闪照为 Android-only 且无截屏检测，未做真实设备间验收 |
| AC-20 | 收藏/浮窗/全局搜索按可见范围过滤；聊天文件夹设备间同步 | REQ-032/034/035/036/039/040 收藏、盲索引、消息/文件搜索；§F.3 附件列表与客户端查看记录 | **部分（收藏/搜索/附件子集）** | 浮窗、聊天文件夹设备间同步与完整客户端搜索体验未做；收藏/附件/动态等全类型统一搜索、真实设备联调未闭环 |
| AC-21 | 群语音房可进出、AI 旁听转候选、点名受约束、音频不录存 | §L.3 与 REQ-095/096：presence、内存 relay、pending 密文候选、10s 点名限流、无音视频落盘及 Android fake/widget 页面 | **部分（语音房子集）** | 半双工推送式，无服务端混音/AEC/断线重连；候选确认不自动注入群记忆，默认缺群聊 S2，真机音频与完整房间路径未验 |
| AC-22 | 3D 街区寻路、位置权威在宿主、2–5Hz、门锁/超时日志 | §A2 历史 pathfinding/world；§J/REQ-076 离线街区与自有别墅；REQ-106 本机 three.js 自宅内景及 Android WebView 集成；§Q 真机：3D 街区 WebView 首帧可加载/可返回（<redacted-device>，S11），gfxinfo 原始值见 §Q.6 | **部分（寻路/离线世界/自宅子集）** | 实体机 WebView 首帧已验证，但 30fps 预算、宿主权威移动、2–5Hz 同步/插值、门锁/超时日志仍未验；好友小院/拜访主链未实现；别墅本机保存未完成 |
| AC-23 | 拜访小院/室内邀请/访客上限 4/主人不在 AI 接待可关 | §A2 历史 world/presence 基础；REQ-106 明确离线仅可进入 self 自宅并拒绝 own_ai/friend/other | **部分（世界基础；拜访主链未交付）** | 好友小院、室内邀请、第 5 位访客拒绝、拉黑拜访、主人不在时 AI 接待开关与完整联机拜访均未实现 |
| AC-24 | 卡通化身可换装/肤色/发型并同步；不做真人相似 | §A3 与 REQ-062 的 host AvatarRegistry reference-only 契约；Live2D 记录属于另一形象路径 | **部分（仅形象引用契约）** | 人类卡通化身的换装、肤色、发型、渲染与同步 UI/资产未交付；无真人相似上传链的存在不等于卡通主路径完成 |
| AC-25 | Android 设备本地导入/param_map；模型与映射只存本设备、不跨设备同步 | §A3 早期包/profile/store；设备本地形象段 REQ-063～072：Android 安全暂存、本机保存/映射向导、启用、聊天卡渲染、热切换与 VRM 失败占位 | **部分（Android 本地导入/渲染子集）** | 缺包/缺映射的完整 VRM 回退、启动重核、真机画质/显存/帧率与资产安全仍未验，VRM 当前为合成占位 |
| AC-26 | 同账号多台 Android 设备可各用不同模型互不影响；缺资源回退 VRM；不分发模型/Cubism 资产 | REQ-058（设备本地形象段）与 §A3 的按设备隔离；REQ-071/072 的 Android 热切换协调器及 VRM 失败占位 | **部分（设备隔离/热切换契约）** | 多台 Android 设备各用不同真实模型的对照未做；句边界门控、切换不中断音频、WebGL 恢复与真机回退未验，安装包/附件/共享备份的资产分发合规未形成完整证据 |
| AC-27 | CR-01～CR-12 主路径全部通过、边界生效 | §H 的 CR-02/06，§A2/REQ-055/056 的 CR-03/07 基础，§N 的 CR-12，REQ-108～114 的 CR-01/04/05/08/09/10/11 宿主切片 | **部分（12 项 CR 均有切片，非全验收）** | 仅 CR-02/06/12 有宿主+客户端纵向首片，其余为宿主基础或只读/授权能力；设备间主路径、全部边界、真实生成/播放/投递与真机仍未全通过 |
| AC-28 | AI 提议收件箱汇总待决；未批准不生效；过期失效留审计 | §I/REQ-074 的关于我、日记分享、约定候选三类；§N/REQ-099/100 增加 `sticky_candidate` 并接 Android 收件箱 | **部分（四类提议收件箱子集）** | 人格 P0、pending 记忆、朋友圈/生图、胶囊 AI 时机、主动预检等未全部汇总；REQ-108～114 新审批/提议也未见统一收件箱证据，且无服务端批量接口/真机 |
| AC-29 | 隐私仪表盘；导出完整可导入；删除回执 | §A2 历史 export/departure；REQ-R2-03/05 的 chat-only 导出与明文 JSON 保存；REQ-P1-08 的停机数据库备份/隔离恢复；§Q 真机：`ACTION_CREATE_DOCUMENT` 保存 PNG 成功（与备份保存共用的原生保存桥；文件校验见 §Q.4.2；保存文件名缺陷 D-NEW-1 见 §Q.4.2） | **部分（chat-only 导出/备份子集）** | 隐私数据流仪表盘未实现；完整账号导出/持久导入仍缺人格、记忆、附件等内容，删除回执与轮转清除未闭环；备份 JSON 保存路径未验；PNG 保存子项成立但文件名缺陷未修复 |
| AC-30 | 应用锁；锁屏通知正文可隐藏 | `phase-one/notify-gap.md`：PIN/生物识别/生命周期应用锁有自动化（`runtime_app_lifecycle_lock_test`）；隐藏正文只有偏好读回与设置开关测试（`runtime_auth_test`、`ui_test`），**无消息通知消费者**；REQ-P1-04 仅邀请/未读子集；§Q 真机：PIN 应用锁启用/退后台必上锁/PIN 解锁/关闭（<redacted-device>，S12） | **部分（应用锁有自动化；通知正文隐藏仅偏好/开关，无消费者/无测试）** | 隐藏正文偏好没有真实消息通知消费者，系统消息通知尚不存在，故锁屏正文隐藏未交付；来电 `hidePreview` 不能替代消息通知验收；生物识别与系统通知点击定位未验 |
| AC-31 | 从零部署无旧依赖；一键初始化脚本可搭建宿主 | §O 本票 fresh：`tool/init_host.ps1` 在全新空目录完成建库、唯一管理员、首个邀请码、健康检查与配置写入，EXIT 0，临时监听已停止；§E 为历史记录；§Q 真机旁证：宿主由 `init_host.ps1` 从零初始化、客户端经 `adb reverse` 回环连上（非 tailnet，S01） | **通过（从零宿主初始化子集）** | 本次使用 `127.0.0.1`；真实 tailnet、生产 worker/模型/客户端组合及全系统部署不在此子集 |
| AC-32 | 图片/文件给 AI 上下文提示；草稿持久化；群主可转让；通话字幕开关不落历史 | REQ-023 群主转让；REQ-R1-01 草稿/发送检查点；REQ-R2-02 附件选择/上传切片；§L/REQ-092/093 字幕内存下行与开关 | **部分（草稿/附件/群主/字幕子集）** | 图片/文件进入 AI 上下文的设置与提示链未接；原生选择器/真机、跨端草稿与完整通话联调未验，各子集不能拼成整条通过 |
| AC-33 | S1/S2 路由；S1 秒回不写记忆/事实；衬垫/拟人延迟可关；不确定升级 S2 | REQ-059/069 的本人私聊 simple/complex/unsure 路由、S1 直答与可关衬垫/延迟；REQ-078 增加 always/judge、略过记录与连发合并；§Q.10 真实 provider 下 S2 回复 136 tokens、source=s2（宿主侧；设备触发受 D-NEW-2 阻塞） | **部分（本人私聊快慢脑子集）** | 群聊 S2、S1 token 计费、完整降级/预算观、liveness 客户端开关及真实 Provider/真机未验；合成 worker 不能替代生产模型路由验收 |
| AC-34 | 梗库三层命中失效；新梗入收件箱；领域卡组 ≤500 字不落历史；领域外说不熟 | REQ-069 的内置通用梗与单轮领域卡组；§K/REQ-077 明确旧聊天检索/梗释义未注入 | **部分（通用梗/领域卡子集）** | 用户/圈内/个人三层持久化、共享与失效，AI 新梗提议入收件箱、embedding 检索、operator 卡组/RSS 维护及 unfamiliar 生产路径未完成 |
| AC-35 | token 五层降级；缓存复用；预算观面板；闲聊消耗较基线下降可量化 | REQ-015/044/045/051 的预算、真实用量、日/滚动趋势与管理员汇总；REQ-059/069 的规则优先与 S1/S2 子集；§Q.10 真实 provider 用量记录 136 tokens（b2DeepChat）；另有 source_usage_unknown 行触发 D-NEW-2（未修复） | **部分（预算/用量内部链）** | 五层各自降级路径未全验；结果缓存复用、预算观 UI、真实 Provider 下同场景 -50% 量化与跨端证据未完成 |

---

## C. CR-01～CR-12

> **本票 fresh：§P。** §P 在 `db78893` 上逐条复核 CR 的非真机子集（宿主服务层/客户端/包级）；
> “部分”不因套件通过而升级为全通过。CR-03/CR-07 的服务层按期/预生成测试已在 §P 补入。

| 编号 | 功能 | 当前证据 / 参考（§O＝上一票 fresh；§P＝本票 `db78893` fresh） | 当前状态 | 剩余缺口 |
|---|---|---|---|---|
| CR-01 | 灵魂画布（实时共创画布） | REQ-108 与 `docs/modules/M09-creative.md` 阶段十一：canvas 宿主会话、seq/afterSeq、笔画幂等、AI participation 默认关、导出 manifest 共创标注 | **部分（宿主/SQLite/HTTP）** | 无 WebSocket 实时同屏、AI 作画端口/自动调度、PNG 渲染与朋友圈分享、客户端及设备间/实机验收；群会话绑定未实现 |
| CR-02 | 时间胶囊 | §H 与 REQ-068：加密文字胶囊、未到期不解密、到期幂等投递、取消及 Flutter 列表/创建/查看 | **部分（文字胶囊宿主+客户端首片）** | 照片/语音/记忆胶囊、AI 自选时机及静默窗/主动上限、投递推送未做；依赖既有已同意私聊，列表无分页，未做真机/真实宿主完整联调 |
| CR-03 | 关系周报与年度报告 | §A2 历史 ReportsService；REQ-055/057 的授权存储、范围过滤与活动 writer；§F 只读创作页；`creative_reports_test` 覆盖服务层周日 21:30 按期生成/授权范围/分享图水印/年报（fake clock、固定时区）；默认宿主生成 timer/入口关闭；§Q 真机：报告详情→生成分享图→系统保存器落盘带水印 PNG（fixture 行，明确披露；保存文件名缺陷 D-NEW-1 未修复，S13） | **部分（服务层按期/预生成有自动化；默认宿主生成关闭）** | 获批活动生产者、逐用户时区/真实预算、按期生成、生成后授权复核未接；分享图只在 fixture 下真机验证 |
| CR-04 | 情绪天气 | REQ-109 与 `docs/modules/M09-creative.md` 阶段十一：双方今日天气、显式 offset、推断/关怀开关、连续低气压+日限+静默窗闸门；§Q 真机：Android canonical 1:1 头部天气卡片读取、手选天气、三开关，宿主 `mood_settings`/`mood_entries` 持久化并经重启读回（S04/S05） | **部分（宿主/SQLite/HTTP）** | 无聊天/生活情绪推断器与 AI 天气、关怀生产触发/文案/真实发消息；跨设备同步未验 |
| CR-05 | 双人小剧场（角色扮演） | REQ-110 与 `docs/modules/M09-creative.md` 阶段十一：剧本/世界书、加密回合、存档分支续玩、集锦标注、预设审查、正式记忆隔离 | **部分（宿主/SQLite/HTTP）** | 默认无真实 Narrator，未配置时 503；客户端、分享图渲染与真实生成侧同级内容审核未完成，未真机 |
| CR-06 | 共同目标（习惯打卡） | §H 与 REQ-067：本人/名下 AI 每日目标、服务端 check_day、同日幂等、current/best streak、7 天窗口、归档及 Flutter 目标页 | **部分（每日目标宿主+客户端首片）** | AI 教练提醒、模型周复盘、目标拆日程、通知与更多目标周期未做；UTC offset 创建时固定，未真机 |
| CR-07 | 深夜电台 | §A2 历史 RadioService；REQ-056 的 default-off 授权与目标过滤；§F 只读创作页；`creative_radio_test` 覆盖 23:00 前预生成/音色一致/静默窗/预算（fake TTS + FakeClock + 固定时区）；默认 radio timer 关闭且未接真实 TTS/播放 | **部分（服务层预生成有自动化；默认宿主生成关闭、无真实 TTS/播放）** | 23:00 逐用户时区生产配置、真实预算、与档案一致的真实音色、可播放音频、本地缓存离线收听及完整客户端未验收 |
| CR-08 | AI 群主持人 | REQ-111 与 `docs/modules/M09-creative.md` 阶段十一：主持开关联动自主插话、≥30s/日限/静音/@ 约束、关闭立即阻断、M04 策略回归 | **部分（宿主策略与 intent 记录）** | 五类行为仅 `intent_recorded`；无群 AI 生产触发/文案生成、真实投票与群精华产物、真实发言及客户端主路径 |
| CR-09 | 生成式礼物 | REQ-112 与 `docs/modules/M09-creative.md` 阶段十一：固定审批、approved 后才可转赠、接收方 accept、四类 payloadRef 校验与 generated 标注 | **部分（宿主审批/转赠状态机）** | 实际不生图，`generationVerified=false`、`deliveryVerified=false`；生成前审核/配额/媒体解析、送达/通知、客户端与实机未接 |
| CR-10 | 记忆博物馆 | REQ-113 与 `docs/modules/M09-creative.md` 阶段十一：AI proposed、owner approve 才上墙、ownerOnly/both 过滤、撤下与密文 | **部分（宿主审批/墙面状态机）** | 生产记忆/相册授权源未接，`sourceAuthorizationVerified=false`；AI 查看仅服务视角无 HTTP，时间轴客户端与真机未交付 |
| CR-11 | 语音信箱 | REQ-114 与 `docs/modules/M09-creative.md` 阶段十一：双向留言、转写 pending/failed 降级、可播放附件联表、首次 listenedAt、AI 日限/静默窗及默认装配 | **部分（宿主/SQLite/HTTP）** | 默认无真实转写/摘要厂商；系统通知、未接来电一键入口、音频上传/转码本体与客户端/实机主路径未接 |
| CR-12 | 便利贴（她的备忘） | §N 与 REQ-099/100：显式规则候选、统一收件箱确认、聊天 banner/目标板、due/ack、一键清空、升级 FR-53 candidate 与 Android 加密离线子集 | **部分（规则型宿主+Android 纵向首片）** | 无模型自然语言抽取、系统通知/后台调度；升级受标题/时间范围限制且未做崩溃注入，`stickyDirectMembers` best-effort，Android 真机未验 |

---

## D. 汇总（最终代码修订 `147a26d` 当前对账：§R 非真机复核；§P/§Q 为历史）

- **2026-12-04 §R 非真机复核结论（最终代码修订 `147a26d`，含审计 P0 修复）**：同修订 CI run `47313072240` 两 job SUCCESS——`check`（windows-latest）：H **2343 passed / 19 skipped / 0 failed**、7 包 analyze No issues、core 31、protocol 65、host_kit 10、client_kit 501、live2d Dart 4、plugin_runtime 487/1 skip、live2d Node **137/137**；`linux-host`：host **2335 passed / 27 skipped / 0 failed** + Linux smoke PASSED。本机 Phase 2：客户端 analyze No issues；C 全量 **2651 passed / 64 failed / 3 skipped**，单文件复跑后 23 项恢复（负载 flake）、41 项仍失败，经基线 `99b3781` 独立 worktree 逐文件逐数一致复现判定为**主干既有失败（非本 PR P0 引入；37 项 owner 簇根因为主干 #241 产品 UI 变更令 `档案：` 标签重复而夹具断言唯一）**，本票不修产品 UI、C 保留非全绿；A-04 原生 `:app:compileDebugKotlin --offline` BUILD SUCCESSFUL；AC-31 init 第 1 次环境失败 EXIT 1、第 2 次全新目录 **EXIT 0**；Android debug APK 见 §R.3。审计 **A-01/02/03/04/05/07/08 已落地**（PR #243，证据见 §R.6），**A-06 随电脑客户端范围彻底取消，不构成 AC-30 缺口**；服务器拓扑改为阿里云 IP 直连 + opt-in HTTP（#238/#242/#239），Tailscale 不再是目标拓扑。**AC 状态不变**：通过（限定）仍 2 条（AC-02、AC-31），部分 32 条，未实现 1 条（AC-12）；§C 12 条全部「部分」；真机/真实厂商判据留待次日上午复验，不因套件通过而升级。

- **证据口径**：§A～§N 的命令、数字、CI 与“fresh”结论均保留为各自历史修订的证据，不能写成 `db78893` 本次复跑通过。§O 记录 PR#219 树（`1a183ad`）上的对账（其客户端证据早于 #221）；§P 记录本票在 `db78893` 上的全矩阵非真机复核命令、环境、修订和结果。
- **2026-12-02 §P 非真机复核结论**：H `apps/host` **2240 passed / 1 failed / 10 skipped**（唯一失败为并行负载下 3 分钟超时，单文件复跑通过）、C Flutter **2445 passed / 1 failed / 3 skipped**（唯一失败为负载下 15s UI 等待超时，单文件复跑 7/7 通过）、各包与 Node 套件通过（core 31、protocol 65、host_kit 10、client_kit 501、live2d Dart 4、plugin_runtime 426/1 skip、Node 134+101）、AC-31 init 全新目录 **EXIT 0**、Android debug APK **构建成功（176,438,419 B）**。旧桌面构建记录已 superseded，不计当前通过或失败。据此 AC-02/AC-31 仍为“通过（限定）”，其余保持“部分/未实现”，**不因套件通过而升级**。
- **矩阵完整性不等于通过率**：canonical §B 覆盖 AC-01～AC-35，§C 覆盖 CR-01～CR-12；每行均列出证据/参考、部分或未实现状态和具体缺口。这里的逐项“闭环”是信息闭环，不是验收判据关闭，不计算或暗示全产品通过数。
- **主要状态纠正**：AC-07 已有日记数据/隐私同意切片但默认生产生成不可用；AC-08 已有约定候选状态机但 `model_claim`、系统通知与一次追问未闭环；AC-21 已有语音房宿主/Android 子集；AC-28 已有四类提议收件箱而非“未交付”；AC-30 已有应用锁，但锁屏消息正文隐藏仍无消费者。AC-11/13/15/19/22/25/26/27/29/32 也分别补入后续语音、备份、消息操作、3D、自宅/Live2D、CR、导出与附件/字幕证据，均只按实际子集记“部分”。**AC-15/16/30 的证据等级已按 §P 更正**：加密备份/恢复演练为 opt-in 默认不跑；Android 保活/原生通知/分享无完整自动化设备证据；通知正文隐藏只有偏好/开关测试、无消费者。
- **CR 分层**：CR-02/06/12 是宿主+客户端纵向首片；CR-01/04/05/08/09/10/11 是阶段十一宿主/SQLite/HTTP 切片；CR-03/07 的服务层已有按期/预生成测试（fake clock/TTS），但默认宿主生成/播放关闭、无真实 TTS/播放与完整客户端。12 项都有实现证据不等于 12 项主路径通过，AC-27 保持部分。
- **产品级阻断项**：真实 Android 多设备矩阵与端到端验收未做；聊天实时推送、跨设备未读/全类型补传、群 AI 实际生产发言与群/话题记忆、完整生图主链、联机拜访/宿主权威移动、完整隐私导出导入/删除与通知隐私仍未闭环。真实厂商证据只覆盖各自记录范围，不能外推到视觉、电台、剧场 Narrator、语音信箱转写或全模型链。§Q 为单设备（HUAWEI <redacted-device>/Android 12）真机证据，不等于多设备/真实厂商/生产网络验收；S08 D2 在最终版“翻历史后发送”场景仍复现、D-NEW-1 分享图文件名缺陷（`.json` 后缀）均未修复；CR-03 报告行为 fixture 数据（§Q.4.2 披露），按期生成仍未验。
- **2026-12-02 §Q 完整版真机验收**：D1 PASS / D2 FAIL（复现，未修复）/ D3 PASS 见 §Q.3；CR-04 PASS、CR-03 PASS（fixture，含未修复缺陷 D-NEW-1）、CR-12 SKIPPED 见 §Q.4；AC-22/AC-29/AC-30 与 AC-02/AC-31 旁证见 §Q.7；状态不变——通过（限定）仍 2 条（AC-02、AC-31），其余部分/未实现不关闭，AC-27 保持部分。
- **2026-12-02 19:20–19:55 §Q.10 真实文字/语音 API 静音补测**：宿主侧真实文字 S2 PASS（completed、136 tokens，回复在真机 canonical 聊天 seq3 可见）；设备触发 S2 2/2 失败，记录 D-NEW-2（用量对账缺省无 reconcile 路由 + 上游渠道抖动）与上游 `No available channel` 报错；豆包 TTS/ASR 宿主静音冒烟 PASS（96,516 B/3,013 ms、ASR 匹配）。**状态不变**：AC-10/11/33/35 仍「部分」，AC-13 不变。
- **明确未实现/未通过不隐藏**：AC-12 生图主链已实现但证据仍为部分；其他标为“部分”的 AC/CR 也都保留其剩余主路径、平台、真实 Provider、授权边界或设备缺口。宿主单测、loopback、widget、headless 截图、模拟器与真实静音厂商 smoke 是不同层级证据，任何单一层级都不等于完整产品验收。

---

## E. AC-31 一键初始化实测（历史 PR#60 记录）

脚本：`tool/init_host.ps1`。命令（空目录、本机回退地址；口令为合成测试值）：

```powershell
pwsh -File tool/init_host.ps1 -DataDir <全新空目录> -AdminName Root `
  -AdminPassword '<>=12位合成口令>' -BindAddress 127.0.0.1 -Port 8799
```

历史实测结果（Windows 10.0 / PowerShell 5.1，2026-11-16）：**EXIT 0，耗时约 40s**，输出：

- 管理员账号：`c6iG5aXoYvAzUVM1ZWHVRg`（新库生成）
- 首个邀请码：`bDLppufl3Cr8oqcGEcsFJQ`（管理员登录后经 `POST /api/v1/admin/invites` 生成）
- 监听地址：`127.0.0.1:8799`（写入 `host.env`）
- 数据目录产物：`host.sqlite`（约 516 KB，含全部迁移）、`host.sqlite.kek`、`host.env`、
  `init-server.out/err.log`。全新目录、无任何旧库/旧配置/旧路径。

结论：**AC-31 通过（子集）**——从零建库、唯一管理员、首个邀请码、监听配置写入均已实测。
限制：本次用 `127.0.0.1` 回退（沙箱无 tailscale），脚本的 tailnet 地址自动探测逻辑未实测；
管理端仍是 HTTP 后端，无 UI。

---

## F. M14 增量验收：新增路由与客户端页（2026-11-18）

> 基线：`origin/main 8dafa17`。本票只更新文档与测试（新增
> `apps/host/test/regression/m14_read_route_surfaces_test.dart`），**未改产品代码**。
> 状态口径：`已验证（单测/loopback）` = 有可复现自动化检查；`待确认` = 依赖尚未合并的
> 能力；`待真机` = 需真实设备/真实厂商/真实后端数据才能验收。

### F.1 Host 只读路由

| 项 | 实现位置 | 证据 | 状态 |
|---|---|---|---|
| `GET /api/v1/friends`（owner-scoped 好友列表） | `Routes.friends`；`FriendshipService.listContacts()`；`friendship_routes.dart`；默认宿主经 `SocialModule` 装配 | `apps/host/test/friends_list_route_test.dart`（真实 SQLite：空列表/owner 隔离/状态映射/schema 安全）；`m14_read_route_surfaces_test.dart` 断言默认装配已挂载且为 `[authenticated]` | **已验证（host 单测/真 SQLite）** |
| `GET /api/v1/lifecycle/cleanup/preview`（只读保留期清理预览） | `Routes.lifecycleCleanupPreview`；`lifecycle_module.dart::_cleanupPreview`（owner-scoped、拒绝 query/body、异常 safe 500、绝不执行清理） | `apps/host/test/lifecycle_cleanup_preview_route_test.dart`；`m14_read_route_surfaces_test.dart` 断言默认装配挂载且为 `[authenticated]` | **已验证（host 单测）**；真实清理未执行（只读预览） |
| `GET /api/v1/attachments`（附件**列表**） | 已由 m12 实现为 **PR#107**（commit `39723f0`：`AttachmentService.listOwn` + `router.get(Routes.attachments, _list)`，owner-scoped、不含 extractedText）；M14 基线 `8dafa17` 尚未包含该路由 | `m14_read_route_surfaces_test.dart` 的历史跳过不计通过；合并后证据见 §F.3 | **已实现；合并状态与复跑见 §F.3** |

### F.2 客户端页面

| 项 | 实现位置 | 证据 | 状态 |
|---|---|---|---|
| 联系人（真实好友） | `features/contacts/contacts_screen.dart` + `net/friends_api.dart` | `contacts_screen_test.dart`、`friends_api_test.dart` | **已验证（widget/loopback）**；真机待 |
| 创作运行时 | `features/creative/creative_screen.dart` + `net/creative_api.dart` | `creative_screen_test.dart`、`creative_api_test.dart` | **已验证（widget/loopback）**；真实宿主数据/真机待 |
| 语音 polish/gap | `features/voice/voice_screen.dart` + `net/voice_api.dart` | `voice_screen_test.dart`、`voice_api_test.dart` | **已验证（widget/loopback）**；真实厂商音频/真机待 |
| 附件诚实查看 | `features/attachments/attachments_screen.dart` | `attachments_screen_test.dart` | **部分已验证（查看器 widget）**；列表及入口的合并后状态与待验范围见 §F.3 |
| Settings 分组 | `features/settings/settings_screen.dart`（开发者区分组） | `settings_developer_groups_test.dart` | **已验证（widget）** |
| 清理预览（客户端） | `net/lifecycle_api.dart::readCleanupPreview` + `features/lifecycle/backup_quota_screen.dart` | `lifecycle_cleanup_preview_api_test.dart`、`backup_quota_actions_test.dart` | **已验证（API/loopback + widget）**；真实清理执行未做 |

### F.3 汇总与限制

- Host 路由：`friends`、`lifecycle/cleanup/preview` **已验证**（单测/真 SQLite + 默认装配断言）；
  附件列表在 M14 原基线尚未合并；以 M15 基线复核，PR #107 已合并，宿主 `attachments_list_test` 4/4 通过，默认宿主已验证挂载需认证的集合 GET。客户端列表及入口已随 #110、#113 合并，本次未复跑其客户端测试，真机联调待确认。
- 客户端：以上页面均以 **widget/loopback** 证据判为已实现/已验证；**全部未在真机运行**，
  真实厂商、真实后端数据、Android 通知/自启动等端侧行为仍属**待真机验证**。

---

## G. M15 增量验收：通话、通知、好友动作与受信链回归（2026-11-18）

> 产品代码基线：`origin/main 0c23edd`；本次只更新文档和默认装配回归测试。下表区分已合并、自动化实测和待联调，
> 通过定向测试不代表整套产品验收通过。

| 项 | 实现/PR | 本次验证 | 状态与缺口 |
|---|---|---|---|
| 宿主通话列表 | #118（`a59fdef`）：`GET /api/v1/voice/calls`，仅当前账号可见的通话元数据 | `voice_routes_test` 13/13（含列表 3 项：隔离、排序分页、拒绝无效请求） | **已合并，路由测试通过**；客户端接真实宿主及真机待验，不计音频通话验收 |
| 客户端通话状态及列表 | #115（`600f2a1`）按 ID 读取；#121 / task-97（`981fbea`）列表 API、列表页及 Settings 入口 | 状态 8/8、列表与入口 13/13（API loopback、widget） | **已合并，自动化通过**；未做真实宿主联调或真机验证 |
| 宿主好友邀请通知 | #114（`ddab908`）：`GET /api/v1/notifications`，仅本人待处理好友邀请元数据 | `notifications_routes_test` 3/3（隔离、处理后消失、输入限制和鉴权） | **已合并，路由测试通过**；不计系统推送或客户端收件箱联调 |
| 客户端收件箱接线 | #116（`d73ddc6`）拟消费宿主通知，当前 OPEN、有合并冲突 | 未在此基线验证接线 | **待解决冲突并合并**；合并后重跑 API/widget 并联调 |
| 客户端好友接受/拒绝 | task-95，仅本地草稿，未进入 main | 未验，无已交付客户端证据 | **未交付**；待 PR、验证及联调 |
| 受信模型路径结构回归 | #120（`a428757`）：gzip 默认关闭及 opt-in、适配器、`auto` 绑定、canonical `s2` 回存与用量结算 | `trusted_real_model_path_test` 3/3（loopback 与假传输，含预算差） | **已合并，离线回归通过**；未验证实时模型路由或生产端到端 |
| live 测试辅助统一 | #117（`f95547d`）：共享环境门控、迁移及 owner 配置；补人格装配覆盖 | `provider_trusted_chain_test` 5/5（假传输）；两个 live 测试按环境门控跳过 | **已合并，离线用例通过**；跳过不计 live 验收 |
| 诊断面板状态说明 | #122 / task-98（`0c23edd`）：解释探针状态与诊断边界 | `module_test_panel_test` 7/7（单测及 widget） | **已合并，自动化通过**；不代表模型可用、真机性能或真实宿主联调 |

### G.1 复跑方式与结果

Windows 本地，分别在宿主与 Flutter 客户端包目录执行（产品代码为 `0c23edd`）：

```powershell
# apps/host（未提供 live 配置）
dart test test/voice_routes_test.dart test/notifications_routes_test.dart test/attachments_list_test.dart test/regression/trusted_real_model_path_test.dart test/provider_trusted_chain_test.dart test/provider_live_probe_test.dart test/worker_e2e_live_assembly_test.dart -r expanded --concurrency=1
# apps/client_flutter
flutter test test/voice_call_api_test.dart test/voice_call_screen_test.dart test/module_test_panel_test.dart -r expanded --concurrency=1
flutter test test/voice_call_list_api_test.dart test/voice_call_list_screen_test.dart test/settings_voice_call_list_test.dart -r expanded --concurrency=1
```

宿主上述基线复跑 **28 通过、2 跳过、0 失败**（含 §F.3 附件列表 4 项）；客户端 **28 通过、0 失败**。
启用旧附件 skip 后另跑 `dart test test/regression/m14_read_route_surfaces_test.dart test/attachments_list_test.dart test/notifications_routes_test.dart -r expanded --concurrency=1`：**9 通过、0 跳过**（部分用例与上述基线复跑重复，不相加）。新增断言的格式检查与定向 `dart analyze --fatal-infos` 均通过。
本次未运行全仓套件、实时模型调用、客户端与真实宿主联调或真机验收。

**历史实测（不计入本次复跑）**：在 #102 的 `63f4c2e` 修订上，本地显式启用进程内 `GuardedHttpTransport(autoUncompress: true)`，运行 `worker_e2e_live_assembly_test`；真实 `auto` 回复非空，canonical `s2` 回复持久化到 SQLite，重开可读，预算差与结算用量一致。
该集成测试不走默认启动链路。M15 复跑基线 `0c23edd` 的模型子进程未显式启用 gzip；#126 仅在 `ModelRuntime.withProcess` 的模型出站装配中经 `ProcessHttpTransport` 向 `bin/http_worker.dart` 显式传入 gzip opt-in，其他调用方默认行为不变。

**仓库 worker 实测（2026-11-18，主干基线 `8e77c9d` 加本次测试与子进程环境隔离改动）**：在 Windows 的 `apps/host` 目录，仅在测试进程设置 `JINGYU_LIVE_BASE_URL`、`JINGYU_LIVE_API_KEY` 和 `JINGYU_LIVE_MODEL=auto`，运行 `dart test --compiler source -r expanded test/worker_e2e_live_assembly_test.dart`。通过 `ModelRuntime.withProcess` 启动仓库的 HTTP worker，真实单轮测试 1 项通过。响应非空，SQLite 中的 canonical `s2` 回复在重开后可读，回复尝试指向该消息；用量为 99 输入 + 67 输出 = 166，与预算用量增量一致。子进程不继承父进程环境，仅在 Windows 保留启动所需的 `SystemRoot`。该检查使用临时测试数据库和真实供应商，不启动默认宿主可执行程序、HTTP/WebSocket 监听或客户端；**默认宿主启动后的用户会话端到端仍未验证**。

---

## H. 完整交付增量：朋友圈 / 共同目标 / 时间胶囊（2026-11-29，本票）

> 产品代码基线 `origin/main 1008f05`（PR #193/#194 合并后）；本票在独立 worktree 分三片实现后由 Lead 集成。
> 下表区分「已实现并自动化验证」与「仍缺真机/真实宿主联调/生产厂商」。通过定向测试不代表整套产品验收通过。

| 项 | 规格 | 实现（合并后） | 本次验证 | 状态与缺口 |
|---|---|---|---|---|
| 朋友圈在线首片 | FR-26/FR-27；AC-01/03/17 局部 | Migration 310（moments/moment_topics/moment_likes/moment_comments/moment_seq）；`MomentService`（服务端 self/friends/all 可见性、双向拉黑、seq 单调、AES-GCM 正文与话题/评论加密、feed 评论计数与可见列表同口径、审计无正文、非人类作者 fail-closed）；6 组认证路由；客户端 `MomentsScreen` 接主导航「动态」，发布的 sheet 在锁定/切换账号时随会话关闭 | `moments_service_test` + `moments_routes_test` 23/23（真实 SQLite+AES、认证 HTTP，含停用评论作者口径回归）；`host_test` 28/28（含模块表更新）；客户端 moments API/页面/装配相关测试通过；Before/After 渲染证据见 `apps/client_flutter/evidence/moments.md` | **已实现并自动化验证（在线文字切片）**；无图片/语音/生成图动态、无 AI 自主发动态与 operator 审批、无实时增量推送、无 FR-28/29；未真机 |
| 共同目标首片 | CR-06；AC-27 局部 | Migration 811（goals/goal_checks）；`GoalService`（本人/名下 AI 归属、显式 UTC offset、服务端 check_day、同日幂等、current/best streak、7 天窗口、归档）；认证路由 5 条；客户端 `GoalsScreen`（设置「创作与陪伴」入口） | 宿主 23/23（12 service + 9 routes + 2 装配/迁移）；客户端 goals API/页面 + 相关既有设置回归 68/68；Before/After 见 `apps/client_flutter/evidence/goals.md` | **已实现并自动化验证（每日目标首片）**；无 AI 教练提醒/模型周复盘/日程拆解/通知；UTC offset 创建时固定；`goal_checks.note` 预留未接 |
| 时间胶囊首片 | CR-02；AC-27 局部 | Migration 810（time_capsules）；`TimeCapsuleService`（AES-GCM 正文 AAD 绑定 id+owner、未到期不解密、取消仅 sealed 未到期、30s 到期投递、`capsule:<id>` 幂等、无私聊保持 sealed 重试）；认证路由 4 条；客户端 `TimeCapsulesScreen`（设置「创作与陪伴」入口），正文/创建 sheet 在锁定或切换账号时随会话关闭 | 宿主 13/13（service 7 + routes 6，FakeClock+真实 SQLite/AES）；客户端 17/17（页面 10 + API 7）+ 通用会话关闭组件 3/3（含嵌套对话框）；证据见 `apps/client_flutter/evidence/capsules.md` | **已实现并自动化验证（文字胶囊首片）**；无照片/语音胶囊、AI 自选时机、投递推送通知；管理端无正文读取；投递依赖既有已同意私聊；列表上限 100 条无分页（超出被截断，文档记录） |
| 导航/设置调整 | FR-26 与 CR-03/CR-07 入口 | 主导航「动态」由只读创作页改为朋友圈；CR-03/CR-07 只读页移入设置新增「创作与陪伴」分区（与共同目标、时间胶囊同组） | `shell_moments_wiring_test`、`shell_creative_wiring_test`（20 项，含 4 种 session 失效与迟到响应）、`settings_own_ai_test` 等回归通过 | **已实现并自动化验证**；截图 Before/After 见本票证据 |

**本票未做/未验证**：真机与真实宿主端到端（所有证据为 Flutter widget/headless 渲染 + 回环/真实 SQLite 宿主测试）；图片、语音、生成图；AI 自主发动态与 operator 审批；实时推送；朋友圈 FR-28/FR-29；CR-02 照片/语音胶囊、AI 自选时机、推送；CR-06 教练/周复盘/日程/通知；以上缺口不因本表而关闭。

## I. 阶段二增量：记忆与陪伴（2026-11-29，ticket phase-memory-companion-b584b98a09f3）

> 产品代码基线 `origin/main 9772fc83`（本票在 07e87bd 上开发后 rebase 到该基线；阶段一占用 Migration 610/611，本票改用 612）。本票交付 FR-51/52/53/56 的纵向首片：默认宿主装配 + 客户端入口 + 真实数据链路 + 可复跑证据；未真机、未接真实模型 Provider。
> 通过定向测试不代表整套产品验收通过；缺口不因本表关闭。

| 项 | 规格 | 实现（合并后） | 本次验证 | 状态与缺口 |
|---|---|---|---|---|
| 关于我档案首片 | FR-51；AC-05 局部 | Migration 612（companion_about_me / history / profile_proposals / diary / commitments / reminders）；`AboutMeService`（owner 整体保存 + 乐观并发、全量加密快照历史、按修订回滚、AI 提议 pending、≤120 字摘要）；3 路由 + 提议登记 | 宿主 `companion_routes_test` 关于我/历史/回滚/提议/过期/越权/加密落盘用例；客户端 `about_me_screen` 相关测试；Before/After 证据见 `apps/client_flutter/evidence/companion.md` | **已实现并自动化验证（档案切片）**；摘要未接回复链（并行工单持有回复链）；`query_about_me` 工具、农历/公历提醒换算未实现；未真机 |
| AI 日记首片 | FR-52；AC-07 | Migration 612（diary entries / share offers）；`DiaryService`（23:30 后生成、开机最多补 1 天、幂等、SKIP/额度/非法生成跳过并记原因、正文加密、默认私密、分享提议进收件箱）；60s tick 仅在注入 writer 时启用 | 宿主 `companion_diary_test` 6/6（FakeClock 跨日 tick、补 1 天、跳过原因、额度不足、加密落盘、分享审判）+ 路由 503/列表用例；客户端 API/页面测试覆盖私密正文不外泄 | **已实现并自动化验证（数据与隐私同意切片）**；默认宿主无日记生成调用（B0 预算层未在 ModelGateway 开放，按要求不改并行工单持有的模型链）；分享到朋友圈、系统通知、周报联动未实现；未真机 |
| 约定日程提醒首片 | FR-53；AC-28 局部 | Migration 612（commitments / commitment_reminders）；`CommitmentService`（服务端状态机、显式 UTC offset、候选经收件箱确认、默认当天 09:00 + 提前 3 天并静默窗顺延、到期提醒 + 幂等回执、过期候选自动失效留审计）；4 路由 + 候选登记 | 宿主 `companion_routes_test` 约定创建/状态机/提醒位点/回执/候选确认/过期用例；客户端 `companion_api_test`/`companion_screen_test` 提醒回执与候选确认 | **已实现并自动化验证（约定与提醒位点切片）**；对话自动抽取未接线（候选接口已就绪）；无系统通知、未完成追问、群日历/目标联动；提醒仅页面内展示；未真机 |
| 统一提议收件箱首片 | FR-56；AC-28 局部；口径 C-3 | Migration 612；`ProposalInboxService`（聚合关于我提议/日记分享/约定候选，逐条同意/拒绝，过期惰性失效并审计，跨 owner 404）；3 路由；客户端 `ProposalInboxScreen`（计数/类型/显式裁决） | 宿主 `companion_routes_test` 提议/候选/过期/越权/坏输入 8/8；客户端 `companion_api_test`（9）+ `companion_screen_test`（9）；Android 只读缓存复用 Keystore `ClientPersistence` 并测试离线回退 | **已实现并自动化验证（三类事项切片）**；人格 P0、pending 记忆、朋友圈/生图审批、便利贴、胶囊 AI 时机、主动消息预检未登记；无服务端批量接口；未真机 |
| Android 离线可读 | 最新需求：安卓尽可能独立运行 | `CompanionCache` 复用 #197 Keystore `ClientPersistence`：GET 成功写本机加密缓存、宿主不可达时回退并标注「离线缓存」；写操作只在连接可用时发起 | `companion_api_test` 离线回退用例；写操作在 `_fromCache` 时 UI 禁用 | **已实现并自动化验证（读缓存）**；离线写队列/双向同步未接入（由 Android 本地优先工单持有）；未真机 |


**本表未做/未验证**：真机与真实宿主端到端；真实模型生成日记；真实模型/规则抽取约定；系统通知推送；人格 P0 与 pending 记忆进收件箱；朋友圈分享与 AI 作者审批；农历提醒换算；离线写队列与同步合并。

## J. 阶段四增量：安卓 3D 世界与朋友圈离线化（2026-11-30，ticket phase-android-offline-world-312764eaa557）

> 产品代码基线 `origin/main 58bf0fd9`（PR #200 语音合并后；客户端树已含 PR #197 Keystore 加密、PR #196 朋友圈、PR #189 3D 街区）。
> 本票把安卓端「动态」与「3D 街区」离线化：不连本机宿主时用本机加密缓存进入，只查看/编辑自己与自己 AI 的内容，联网后幂等同步；开发与测试全程静音。
> 证据为运行时/组件级 headless 渲染（真实 `ClientRuntime` + 合成 loopback 宿主），不是真机截图；3D WebView 场景本体未截图（见限制）。通过定向测试不代表整套产品验收通过；缺口不因本表关闭。

| 项 | 规格 | 实现（合并后） | 本次验证 | 状态与缺口 |
|---|---|---|---|---|
| 离线朋友圈首片 | FR-26/27；NFR-03；用户 2026-11-29 阶段四 | 宿主 Migration 311 + `POST /moments` 可选 `clientMomentId` 幂等（部分唯一索引 + 并发回查）；客户端 `OfflineMomentsRepository`（`moments.offline.v1` Keystore 加密缓存仅本人行≤200 + 发布/删除队列≤100 + 幂等 flush/瞬态停/404 视为成功/永久 failed 保留提示）+ `MomentsApi.create` 可选 key + `MomentsScreen` 离线 banner/待同步/失败计数/离线发布；runtime `_performRefresh` 后 flush | 宿主 `moments_idempotency_test` 10 + `moments_service_test`/`moments_routes_test` 幂等/非法 key 用例 34/34；客户端 `moments_offline_test` 20 + `moments_screen_test` +6 + `moments_api_test` +2 = 49/49；集成 `runtime_offline_moments_test`；证据 `apps/client_flutter/evidence/offline-moments/` | **已实现并自动化验证（离线读+本人文字动态发布/删除+幂等重放）**；不编辑已发布动态、无图片/语音、AI 自主发动态/评论仍 403、无结构化 @、离线点赞/评论不排队、无实时增量；旧宿主 400 需同版本升级；未真机 |
| 离线 3D 街区首片 | FR-35/36；NFR-03/04；用户 2026-11-29「3D 世界可编辑」 | 客户端 `OfflineWorldDataSource`（`world.cache.v1` Keystore 加密缓存仅 self/ownAis + `SerialOperations` + 离线 presence 冻结/合成 self+ownAI + 五风格 `saveOwnVilla` + CAS flush 409 内容比对重试）+ `WorldApi.saveLayout` + `street3d_source/screen/protocol` 离线 banner/停轮询/displayVersion + `world_screen` 我的别墅卡片；runtime/shell_app 接线与 refresh flush；own AI 目录每会话写入账号快照 `ownAiAccounts` | 客户端 `world_offline_test` 19 + `world_api_save_test` 6 + `street3d_screen_test` +5 + `world_screen_test` +2 全绿；集成 `runtime_offline_world_test`；证据 `apps/client_flutter/evidence/offline-world/` | **已实现并自动化验证（缓存出街+自有别墅离线编辑+幂等 CAS 同步）**；页面 v1 不绘制 rooms/furniture（可见变化为风格/主色/房间数）；好友离线隐藏、地块不跨用户同步、自己的 AI 在其他用户街景中的显示未实现；3D 场景截图未覆盖；未真机 |
| 客户端接线/会话 | M11 规则 8 | runtime 按会话创建离线 repository/source（账号级加密 persistence、动态 api/isOnline 闭包、切换/登出/锁屏 epoch 重建）；`_performRefresh` 在 `_online=true` 且 shell.flush 后按序 flush 两类队列（瞬态不打回离线；replay 在逐会话 canonical sync 之后，修复与既有聊天收敛时序的窄竞态）；`shell_app` 动态/3D 入口改为认证+缓存可用（不再要求 connection），session 失效清空；`saveOwnVilla` | 集成 `runtime_offline_moments_test`/`runtime_offline_world_test`（离线重启→缓存可见→离线写→恢复在线幂等补发；重复 refresh 不重复）；壳层相关测试更新。Lead 最终树独占全量 `flutter test --no-pub --timeout=180s`：**1827 passed / 3 skipped / 3 failed（16:49）**；3 个失败均为 `main 58bf0fd9` 基线同样失败的既有环境问题（`message_favorite_action_test:169`、`runtime_voice_playback_test:413`、`voice_message_playback_test:164`；baseline 独立复跑 `+39/-3` 对照），本工单引入的 `runtime_group_test` replay 竞态已由 `18daf31` 修复并在最终树通过；`flutter analyze --no-pub` → No issues found | **已实现并自动化验证（运行时级）**；own-AI 目录自动刷新仅在 Android（账号快照 `ownAiAccounts` 持久化/恢复）；未真机。其他客户端平台已取消，不再保留其本地明文存储缺口 |
| 隐私与静音 | 用户要求：数据加密、只涉及自己/自己 AI；开发与测试静音 | 离线缓存/队列只写账号级 Android Keystore `ClientPersistence`（未新增原生接口/明文文件）；仅缓存 self/ownAI 行/布局/位置，好友/他人不落盘；测试断言持久化 JSON 不含好友 id/正文/位置；全程无音频/系统提示音调用 | 独立隐私探针 1/1（`verify/logs/probe-offline_privacy_probe_test-20261130-102017.log`）：账号快照仅 accounts 索引 + 该账号 json，无新增明文缓存文件；moments/world section 含本人行/房间/ownAI 房间，`leaksFriendMoment/leaksFriendRoom/leaksFriendId=false`；独立静音探针 1/1（`verify/logs/probe-offline_silent_probe_test-20261130-100938.log`）：`audioCalls: []`，离线动态 tab→世界页→3D 街区流程只调用 `initialize/getDataDirectory/readSession`；集成测试 mock `playVoiceMessage`/`playAssistantVoice` 计数 0 | **已验证（组件/运行时级）**；非 Android 平台仍为既有明文 `FilePersistence`（与聊天一致），「加密」仅限 Android；fake vault 证明无明文落盘路径，不重新证明 AES-GCM 本身（由既有 Keystore 实现与既有测试保证） |
| Before/After 证据 | 交付要求：UI 改动需同场景对比 | headless 截图（412×915、DPR1、浅色、simhei+MaterialIcons，真实 `ClientRuntime` + 合成 loopback 宿主；在线同步过一次→503 离线重启） | `apps/client_flutter/evidence/offline-moments/README.md`、`offline-world/README.md` 与 PNG（SHA-256 记录） | **已提供**（组件级渲染，非真机/模拟器；3D WebView 场景本体为占位） |

**本表未做/未验证**：真机与真实宿主端到端（所有证据为 headless Flutter 渲染 + 回环/真实 SQLite 宿主测试）；3D 场景截图；编辑已发布动态；图片/语音/生成图动态；AI 自主发动态与 operator 审批；结构化 `@自己的 AI`；朋友圈实时增量与删除墓碑；离线点赞/评论队列；好友/他人内容的离线缓存；街区地块跨用户同步；自己的 AI 在其他用户街景可见；旧版宿主兼容（需同版本升级）；全量客户端套件不在 CI（`tool/check.ps1` 不含 client_flutter），本票自行运行并记录。以上缺口不因本表而关闭。

## K. 阶段五增量：人格框架 v2.1（2026-11-30，ticket phase-persona-v21-ab47bcd44251）

> 产品代码基线 `origin/main 58bf0fd`（阶段三语音合并后；本分支已 rebase 到阶段四合并后的 main `fa83b0a`）。本票按 v2.1 四项决定交付纵向首片：默认宿主装配 + 客户端入口 + 自动化测试 + Before/After 证据；不包含最近对话/旧聊天检索/梗注入、日记夜间整理、本地小模型评测集与内置推理运行时，也未真机。
> 通过定向测试不代表整套产品验收通过；缺口不因本表关闭。

| 项 | 规格 | 实现（合并后） | 本次验证 | 状态与缺口 |
|---|---|---|---|---|
| 人格卡 v2 + 模型插座 | v2.1 §1；v2 §2.2/2.3 | 共享 `jingyu_core` 的 `PersonaCardV2`/`PersonaPromptAssembler`；宿主加密卡 `layers.v2`（旧卡兼容、CAS/历史/回滚）、`persona_module` 读写；绑定参数表与适配器（temperature/思考开关/JSON/max_tokens/超时）；客户端人格卡 v2 编辑/导入与设置页 | jingyu_core 11/11；host persona v2 服务/HTTP 测试；适配器参数测试；client persona v2 API/卡测试；Before/After 见 `apps/client_flutter/evidence/phase-persona-v21/` | **已实现并自动化验证（v2 卡与参数子集）**；宿主直回无“最近对话”块；旧聊天检索/梗释义未注入；主聊天后备链未做 |
| 预判 + 回不回开关 + 略过记录 | v2.1 §1/§4 | `ChatFastReplyPrediction`（b1FastBrain、JSON、1.5s、fail-open）；`OwnerReplyDecisionService`（always/judge、连续 3 条强制回、1.5s/3s 连发合并）；Migration 613 `ai_skipped_messages`；PersonaModule 4 条路由；客户端「回不回」卡与「她略过的消息」页 | 预判解析/超时测试；judge/always/连续略过/合并测试；HTTP 路由/迁移测试；client API/UI 测试；证据同上 | **已实现并自动化验证**；`wait_more` 由 3s 总上限统一约束；合并等待使发送响应最多多等 3s；未真机 |
| 本机小模型供应商 | v2.1 §1；NFR-05 例外 | Provider `kind=local` + `local_model_configs`（615/616）；`LocalModelService` status/setup/switch/uninstall；`UrlGuard.checkLocalEndpoint` 与 in-process 本机 transport（默认空 allow-list）；客户端本机小模型设置页 | 本地供应商 24/24（负例/切换/卸载/owner 隔离）；url_guard 例外测试；client API/页面测试 | **已实现并自动化验证**；不内置推理运行时/权重下载，需本机运行 OpenAI 兼容服务；状态不主动探活；本地路由操作最早注册 AI；模型目录发现仍走云 worker |
| 主动消息可调/自改/可见 | v2.1 §2 | Migration 619 历史表 + 当前行 actor/changedAt/dailyLimit；`OwnerModelProactive` 自改护栏、确定性自动触发（两天无回应降频、有回应回升）、history/revert；客户端主动消息卡（来源/历史/一键改回） | 自改/护栏/回滚/可见字段测试；courtesy 上限/未回不发测试；legacy proactive 29 项不回归；client API/UI 测试 | **已实现并自动化验证**；自动自调为确定性规则（非模型自由决策）；未真机 |
| 她的日常 + 街景 | v2.1 §3；v2 §4.2 | Migration 617（scheduler_state/详情/爱好/presence）+618（小事/跟进）；`LifeScheduler`（每早模型排日程、失败退规则、过午重排、关机 gap）、`LifePresenceBridge`；客户端生活页与街景「她的状态」卡 | 日程/回退/重排/gap/细节幂等/爱好/跟进测试；presence 映射/离线测试；client life API/页面/street3d 测试 | **已实现并自动化验证**；v1 3D 协议无公共街道空间（街区/朋友家/别墅为符号 spaceId，3D 不绘制、卡片如实说明）；b0Life 额度不足退纯规则；未真机 |
| Android 独立运行 | 用户明确要求保持 | 新增客户端 UI 在未连接宿主时进入明确不可用/离线态；直连路径改用共享人格 v2 拼装（旧卡逐字节不变），离线/待同步/5 轮历史语义未改 | 直连人格 v2 测试 4/4 + 既有 android_private_ai 回归；基线/候选 debug APK 构建与 AVD 离线启动冒烟见证据 README | **已实现并自动化/模拟器验证**；未真机，未在真机验证音频/性能 |

**本票未做/未验证**：真机、真实模型 Provider 的预判/生活/主动消息端到端；最近对话块与旧聊天检索/梗注入；日记夜间整理；本地小模型评测集；内置推理运行时/权重下载；主聊天模型后备链；3D 公共街道空间协议；以上缺口不因本表而关闭。

## L. 阶段七：语音与通话完整化（fresh，本工单实测，2026-11-30）

> 工单：`6817d096ad941520e10542395b5e0587`（`phase-voice-calls-6817d096ad94`）；分支
> `agent/phase-voice-calls-6817d096ad94`；基线 = GitHub `origin/main 043c5e0`（本地快照 commit
> `3232a28`，实时会话骨架提交 `4da7fa0`）。本节由独立 verifier 在**当前工作树**重新运行，不引用
> worker 汇报数字。范围：FR-31 音色工作台、FR-32 1v1 通话、FR-33 视觉隐私、FR-34 群语音房。
> 环境：Windows 11、Dart 3.14.0 / Flutter 3.50.0；宿主临时数据目录；**全程静音**（没有调用任何真实
> 播放/试听/接通；证据为 headless widget render + fake 适配器）。与阶段六并行：共享文件只在末尾追加。
> 本节结论为「部分（子集）」，**不是** AC-11/13/21 整体验收通过。

### L.1 实测命令与结果

| # | 目录 | 命令 | 结果 | EXIT |
|---|---|---|---|---|
| 1 | `apps/host` | `dart analyze --fatal-infos` | No issues found! | 0 |
| 2 | `apps/host` | `dart test -r expanded --concurrency=1` | **2025 passed / 17 skipped / 2 failed（修复前快照）**（74:09；2 项失败均为本切片新增默认装配后**断言清单未同步**——Lead 已在发布前更新这两处测试并复跑通过；发布后 **PR CI 全量全绿，见 L.2 首条**） | 1（修复前）／PR CI 0 |
| 3 | `apps/host` | `dart test test/call_media_test.dart test/vision_guard_test.dart test/call_brain_test.dart test/voice_room_test.dart test/voice_workbench_routes_test.dart test/voice_stream_test.dart -r expanded --concurrency=1` | **94 项通过**（`+94 All tests passed!`，45s；含 WS 401/404、视觉二次校验、打断/摘要卡、语音房密文候选与限流、工作台严格校验） | 0 |
| 4 | `packages/jingyu_protocol` | `dart analyze --fatal-infos` | No issues found! | 0 |
| 5 | `packages/jingyu_protocol` | `dart test` | **65 项通过**（`+65 All tests passed!`，含 `voice_session_test` 严格帧/上限/白名单） | 0 |
| 6 | `apps/client_flutter` | `flutter analyze --no-pub` | **No issues found!**（20.8s；证据驱动脚本的 5 个问题已在本票内修正） | 0 |
| 7 | `apps/client_flutter` | `flutter test --no-pub --timeout=180s` | **2008 passed / 3 skipped / 24 failed**（27:49；失败分类见 L.2：其中 20 项在同一基线 worktree 复跑同样失败，属本机既有环境问题；3 项为本票设置入口替换后的旧测试待更新；1 项为并发争抢 flake，隔离复跑通过） | 1 |
| 8 | `apps/client_flutter` | `flutter test --no-pub --timeout=180s test/message_favorite_action_test.dart test/runtime_voice_playback_test.dart test/voice_message_playback_test.dart`（当前树；基线对照见 L.2） | **31 项通过**（历史三处“既有环境失败”在本机当前树不复现） | 0 |

日志（工单内部，不随仓库分发）：`verify/host-analyze.log`、`verify/host-test.log`、`verify/protocol-analyze.log`、
`verify/protocol-test.log`、`verify/client-analyze.log`、`verify/client-test.log`。

### L.2 回归与既有失败对照

- **PR CI（发布后，权威全量）**：PR #205 的 Dart CI `check`（`tool/check.ps1`：7 个包
  `dart pub get → analyze --fatal-infos → dart test` + 8 个 Node 套件）**全绿，10m47s**
  （run `46390130301` / job `141750216140`，2026-11-30）。即上表 #2 修复后的宿主全量在 CI 通过；
  CI 不含 `apps/client_flutter`（仓库既有策略），客户端全量以本机数字与既有失败对照为准。
- **宿主全量（L.1 #2，修复前快照）2025 passed / 17 skipped / 2 failed**。两项失败不是运行时缺陷，而是本切片
  新增默认装配后的**既有断言清单未同步**：`host_models_assembly_test.dart:58` 的 expected 迁移列表缺
  `720, 721`；`host_test.dart`（约 `:209`）的 expected 模块清单缺 `voice_sessions`。**Lead 已在发布前更新
  这两处测试**（Verifier 已独立复核根因并给出修复点）；修复后两文件复跑 30/30 通过，PR CI 全量亦通过。
- **客户端全量（L.1 #7）2008 passed / 3 skipped / 24 failed**。同基线对照：在 `baseline-main`（`3232a28`）
  对同 5 个失败文件复跑 **37 passed / 20 failed**，其中 **20 项与当前树逐名一致**
  （`settings_chat_model_picker_test` 11 + `settings_persona_history_route_test` 9）→ 属本机既有环境
  失败，不是本票回归。当前树多出的 4 项：
  - `voice_screen_test` 2 项、`settings_developer_groups_test` 1 项：均为**旧「语音音色」只读入口
    （`open-voice-profile`）被本切片替换为「音色工作台」后**未同步的旧测试（`scrollUntilVisible` 找不到
    旧 key → `Bad state: No element`）。**Lead 已更新这些测试**（改用 `open-voice-workbench` /
    `VoiceWorkbenchLauncherScreen` 空态），由 Lead 复跑确认。
  - `chat_pins_ui_test` 1 项（explicit pin/unpin）：并发争抢下的 flake；verifier 隔离复跑该文件**通过**。
- 客户端本切片新增/相关定向测试：worker/Lead 汇报 **126 项通过**（verifier 未单独复计数；这些用例包含在
  本票全量 2008 passed 的覆盖范围内，新增的 voice_call/room/workbench 测试文件在全量中均通过）。
- 本票基线为 `043c5e0`（本地快照 `3232a28`），阶段四/五文档里记录的三个失败属于更早的基线
  （`58bf0fd`）；本机对 `message_favorite_action_test` / `runtime_voice_playback_test` /
  `voice_message_playback_test` 在当前树单独复跑 **31/31 通过**（见 L.1 #8），不再复现。
- 客户端全量尽快以干净环境/PR 后续单独复跑为准；本机数字受同批宿主全量与截图任务并发争抢影响，
  不作为本票功能回归结论，也不掩盖上述已由 Lead 修复的旧测试项。

### L.3 AC-11 / AC-13 / AC-21（部分（子集））

| 编号 | 本票实测证据 | 结果 | 未覆盖（不因本表关闭） |
|---|---|---|---|
| AC-11 | 宿主工作台写路由（创建/绑定已有 voice_id、参数 stage/apply、历史/回滚、删除保留同意、样本元数据、current/pending A/B 预览、账户音色目录、认证/归属/严格校验、厂商目录与到期诚实标注）由真实 SQLite+AES+真实认证 HTTP 测试覆盖；客户端工作台页/入口与 A-B 摘要由 fake API widget 测试与 headless 截图覆盖（`docs/modules/M08-voice.md`、`evidence/phase-seven/`）。数字见 L.1/L.2 | **部分（子集）**：工作台写入与 UI 子集已验证；**不是**完整 AC-11 | 厂商“上传录音→克隆音色”接口、厂商音色目录、到期提醒/保活策略（未知，只展示诚实标签）；真实试听播放（真机音频）；未真机 |
| AC-13 | 宿主通话管线（WS Bearer/归属、ringing→active、30s 未接、ASR→LLM→固定音色 TTS、打断三项清理与 `中途被打断` 标记、字幕不落历史、`kind=card` 摘要卡与幂等、原音视频不落盘）由 `call_media_test` 等覆盖；视觉帧设备间校验、临时上下文、未配置诚实降级由 `vision_guard_test`/`call_media_test` 视觉用例覆盖；客户端通话页状态机/字幕开关/视觉开关由 fake stream/media widget 测试与 headless 截图覆盖 | **部分（子集）**：语音管线/打断/字幕/摘要卡/视觉隐私子集已验证；**不是**完整 AC-13 | 真实 Tailscale 真机通话、AEC/回声消除、真机音频输出与音频路由、相机权限全场景；真实视觉模型未配置（默认 `unavailable`）；未真机 |
| AC-21 | 群语音房宿主（成员鉴权/进离广播/断线 leave/重复 join 幂等、WAV 内存转发不落盘不写消息、旁听候选 pending+AES-GCM 密文、点名 10s 限流与 `model_unavailable` 诚实降级、无人 5 分钟挂起、非成员 404）由 `voice_room_test` 覆盖；客户端房间页/入口由 fake widget 测试与 headless 截图（群会话 header 入口）覆盖 | **部分（子集）**：房间 presence/转发/候选/限流子集已验证；**不是**完整 AC-21 | 半双工推送式（无服务端混音/AEC）、无断线重连；候选确认不自动注入群记忆；默认宿主缺群聊 S2 模型链（点名可能 `model_unavailable`）；未真机 |

### L.4 Before / After 证据

- 目录：`apps/client_flutter/evidence/phase-seven/`（README.md + `before/` + `after/`）。视口与主题：
  **390 × 844 逻辑像素、DPR 1、浅色主题**；字体 SimHei + MaterialIcons；同一合成 fixture。
- Before：ticket 目录独立 worktree `baseline-main`（detached HEAD `3232a28`，对应 GitHub main
  `043c5e0`），把共享驱动复制到 `baseline-main/apps/client_flutter/evidence/phase7-verify/` 后运行
  `CAPTURE_MODE=before`；After：当前工作树运行 `CAPTURE_MODE=after`。驱动 SHA-256、PNG 尺寸断言与
  SHA-256、fake 数据说明、未点任何发声操作的声明见该目录 README。
- 覆盖场景：①聊天页 1:1 会话 header 通话入口（Before 无 / After 有 `open-voice-call`）；
  ②群聊 header 群语音房入口（Before 无 / After 有 `open-voice-room`）；③设置页音色工作台入口
  （Before 只有只读「语音音色」`open-voice-profile` / After「音色工作台」`open-voice-workbench`）；
  ④After-only 新增页面：音色工作台（档案/A-B 预览）、工作台入口页、通话音视频进行页（fake host/media/stream，
  显示 active/字幕/打断标记/视觉开关）。After-only 场景在基线上无对应界面，README 如实标注「新增页面 /
  基线不可达」，不伪造 Before 图。
- 限制：headless Flutter widget render（`RepaintBoundary.toImage()`），**不是真机/模拟器截图**；
  After-only 通话页为 fake 依赖下的状态渲染，不建立真实 WebSocket、不启动 Android 麦克风/相机、
  未播放任何声音。

### L.5 独立复核点（verifier 自查，非仅采信 worker 报告）

1. **原始音视频不落盘**：宿主/客户端新增语音代码静态扫描无 `File(`/`writeAsBytes`/`openWrite`
   （仅厂商配置读取 `File(path)`）；`call_media_test`/`voice_room_test` 断言数据目录无 wav/mp3/jpg/png，
   `voice_room_candidates.transcript` 原始列以 `v1:` 密文保存且不含明文（`SELECT transcript` 断言），
   经本票重新执行（L.1 #3）。
2. **隐私/密钥**：`git grep` 扫描 `sk-`/`gho_`/`ghp_` 真实 key 0 命中；tracked 文件中出现的
   `user:...@` 邮箱均为 `example.test`/`example.invalid` 合成测试值；真实手机号规则仅命中
   `quota_test.dart` 的字节常量（非手机号）；`voice-vendor.json` 不在仓库；工单新增文件/截图不含
   飞书私密内容（仅产品需求描述与合成 fixture）。详细清单见工单报告。
3. **鉴权边界**：`voice_stream_test` 断言 WS 无 Bearer → 401 不升级、错误路径/非语音 upgrade → 404；
   `call_media_test` 断言非 owner/不存在/坏 id 的 `authorize=false`（→404），`voiceCallTarget` 仅解析
   owner↔本人 AI 的 canonical 私聊（人类↔人类、群、他人 AI 404），由本票重新执行。
4. **未知/未配置诚实**：视觉默认 `UnavailableVisionUnderstanding` → `vision{evidence:'unavailable'}`；
   LLM 未配置 → `modelUnavailable`；群 AI 点名无 brain/TTS → `model_unavailable`；厂商目录不可用 →
   `vendor_list_unavailable`；到期未知 → `vendorExpiryHint:'unknown'`。测试断言不出现伪造成功/伪造音频。
5. **迁移**：`voiceMigrations` 编号静态扫描 = 700、701、702、703、710、720、721（无重复）；默认宿主
   `jingyu_host.dart` 注入 `voiceMigrations` 与 `VoiceSessionsModule`，全量测试覆盖启动迁移（L.1 #2）。

### L.6 限制与未覆盖（不当作已验收）

- 视觉理解默认不可用（未配置视觉模型出站链路）；画面理解只以注入 Fake 验证管线与隐私边界。
- 厂商音色克隆/目录/到期保活未知；真实试听播放与音频输出未在真机验证。
- 通话是 VAD 分句整句上传，非全双工流式 ASR；无 AEC 真机数据、无 Tailscale 真机端到端。
- 群语音房无服务端混音/AEC、无断线重连；默认宿主缺群聊 S2 模型链。
- 客户端全量套件不在 CI（`tool/check.ps1` 不含 client_flutter），本票自行运行并记录。客户端范围仅 Android。
- 客户端全量套件不在 CI（`tool/check.ps1` 不含 client_flutter），本票自行运行并记录。


## M. 阶段六增量：群聊协作工具、闪照与语音消息转写（2026-11-30，ticket phase-group-moments-6c49debddef9）

> 产品代码基线 `origin/main 478a4ac`（PR #205 合并后的 main，含阶段五人格框架 v2.1 与阶段七语音通话）。本票交付 8 项群聊/媒体能力：群投票、群接龙、群待办、群相册、群文件、群日历（联动 FR-53 约定引用）、闪照（FR-20/C-6）、语音消息 + 转写（FR-19 子集）；客户端保持 Android 独立运行；开发与测试静音。
> 证据为 headless widget 渲染（Before/After）+ 模拟器/真机（真机缺失则如实记录）+ 真实宿主 HTTP 冒烟；通过定向测试不代表整套产品验收通过，缺口不因本表关闭。
>
> **全量数字（本票最终树，rebase 到 main `478a4ac` 后）**：宿主 `cd apps/host; dart test -r compact` = **2103 passed / 17 skipped / 0 failed**（全绿）；客户端 `flutter test --no-pub --timeout=180s` = **2183 passed / 3 skipped / 20 failed**，20 个失败**全部是当前 main `478a4ac` 既存失败**（`settings_chat_model_picker_test.dart` 10 项 + `settings_persona_history_route_test.dart` 10 项；在干净 `baseline-478a4ac` worktree 逐文件复跑得到完全相同的 20 项失败），本票未新增失败；本票新增客户端定向测试 171 项全绿、宿主新增定向 76 项全绿（13+12+10+10+6+8+17）；`flutter analyze --no-pub` 与 `dart analyze --fatal-infos` 均 **No issues found**。真实宿主 HTTP 冒烟 77/77（rebase 后复跑）。Android：候选 debug APK 在 rebase 后重建（尺寸/SHA-256 见证据 README），模拟器安装/启动/登录/进入群聊成功，群聊页可见群工具/闪照/录音入口；工具页/闪照打开/转写未在设备上走通（模拟器离线态 + 崩溃重启，原因与截图证据见 `apps/client_flutter/evidence/group-tools/README.md` §3），真机全程未连接。Before/After 证据在 rebase 后用新基线 `478a4ac`/本分支重摄，画面与哈希与旧基线逐字节一致。

| 项 | 规格 | 实现（合并后） | 本次验证 | 状态与缺口 |
|---|---|---|---|---|
| 群投票 | FR-24；AC-17；用户 2026-11-30 阶段六计划 | Migration 320；`GroupPollService`（AES-GCM question/options/vote，成员+历史边界同事务，一票可改/撤销，截止惰性只读，匿名不返回投票人）；`mountGroupCollabRoutes`；客户端 `GroupPollsScreen` + `GroupPollApi`（严格解析） | 宿主 `group_poll_test` 13/13（真实 SQLite+Router/Pipeline+真认证）；客户端 `group_collab_api_test`/`group_polls_ui_test`；`verify/host_smoke.py` 真实 HTTP 77/77 含投票 建/投/改/撤/关/关后 409 | **已实现并自动化验证（组件/宿主级 + 真实宿主 HTTP）**；无实时推送、列表 limit 20 无分页；百分比为宿主 counts 派生；未真机 |
| 群接龙 | FR-24；AC-17 | Migration 321；`GroupChainService`（标题/说明/截止、宿主 position max+1、一人一条改不换位、创建者/群主关闭删除、加密+审计）；客户端 `GroupChainsScreen` + `GroupChainApi` | 宿主 `group_chain_test` 12/12；客户端 `group_chains_ui_test`；host_smoke 接龙 position/替换/关闭 409 | **已实现并自动化验证**；无分页/实时；未真机 |
| 群待办 | FR-24 | Migration 322；`GroupTodoService`（指派须本群 active 成员、任何成员完成/重开幂等、creator/群主编辑删除、加密+审计）；客户端 `GroupTodosScreen` + `GroupTodoApi` | 宿主 `group_todo_test` 10/10；客户端 `group_todos_ui_test`；host_smoke 完成/重开/权限 | **已实现并自动化验证**；指派需账号 ID（无成员目录）；编辑按钮仅 creator 显示（宿主群主兜底）；未真机 |
| 群相册 | FR-24 / FR-29 群维度 | Migration 330；`GroupAlbumService`+`GroupMediaStorage`（登记本人图片附件 ≤8MiB/光栅 mime、sha256 校验下发、删除连附件、历史边界、加密说明+审计）；客户端 `GroupAlbumScreen` + `GroupAlbumApi`（分片上传+全屏查看） | 宿主 `group_album_test` 6/6；客户端 `group_album_ui_test`/`group_media_api_test`；host_smoke 字节一致/非成员 404/删除 | **已实现并自动化验证**；显式登记（无自动聚合开关）、说明登记后不可编辑、无缩略图、附件本体明文磁盘；未真机 |
| 群文件 | FR-24 | Migration 331；`GroupFilesService`+storage（登记本人文件附件 ≤128MiB、内容下载 ≤8MiB/更大 413、删除连附件、历史边界、加密文件名+审计）；客户端 `GroupFilesScreen` + `GroupFilesApi`（分片上传/下载预览/文本预览） | 宿主 `group_files_test` 8/8；客户端 `group_files_ui_test`；host_smoke sha+字节一致/非成员 404/删除 | **已实现并自动化验证**；无流式/断点下载、无缩略图/分享面板；未真机 |
| 群日历 | FR-24 + FR-53 | Migration 323；`GroupCalendarService`（显式 UTC offset、窗口 ±30/+90 默认 ≤400 天、可选 `sourceCommitmentId` 仅本人 AI 已确认约定、create/list/delete、加密+审计）；客户端 `GroupCalendarScreen` + `GroupCalendarApi`（本地时区 offset、从我的约定导入） | 宿主 `group_calendar_test` 10/10；客户端 `group_calendar_ui_test`/`group_calendar_api_test`；host_smoke 窗口/范围/伪造 sourceCommitment 400 | **已实现并自动化验证**；无编辑、无系统通知/推送、客户端仅 UTC 展示；未真机 |
| 闪照 | FR-20；C-6、C-2；AC-19 闪照子项 | Migration 217；`FlashPhotoService`（发送校验、打开一次返回 5 秒窗口字节、consume 幂等、按查看者焚毁、7 天 TTL/全员焚毁惰性清附件、差集过滤含"全隐页"边界、盲索引跳过、C-2 入口 fail-closed）；客户端 `FlashPhotoApi`/`FlashPhotoView`/runtime/ShellMessage（倒计时+本地销毁、不落盘、前台通知 fail-closed） | 宿主 `flash_photo_test` 17/17（FakeClock 两查看者/5 秒/差分页/清理/搜索隔离）；客户端 `flash_photo_*` 19/19；host_smoke 闪照一次性/重复打开 404/sync 焚毁过滤/C-2 搜索 | **已实现并自动化验证**；无截屏/录屏检测（Android 无可靠 API）；保留消息墓碑行；Android-only；未真机 |
| 语音消息 + 转写 | FR-19 子集（v4.3 修订）；NFR-06 | Android `VoiceRecorder.kt`（AudioRecord 16kHz 单声道 16-bit PCM+WAV 头 ≤60s、RECORD_AUDIO 运行时权限）；发送/播放复用既有附件上传与播放通道；`VoiceTranscriptionApi` 复用宿主 `/voice/transcription`（16kHz WAV ≤2MiB/≤60s，不落盘）；宿主语音附件 mime 增加 audio/wav | 客户端 `voice_message_recording_test`/`message_voice_wav_test`/`voice_transcription_api_test`/`voice_transcription_ui_test`/`runtime_voice_transcription_test` 28/28 + `voice_format_contract_test`（规格/文档/常量一致）；宿主既有语音回归 80/80；host_smoke ASR 诚实 503（未配置厂商） | **已实现并自动化验证（假原生通道/组件级）**；格式为 WAV PCM——2026-12-15 业主确认 2B 保留 WAV 并修订 FR-19（v4.3 协议修订），契约与兼容矩阵见 `docs/voice-message-format.md`；波形/变速/续播记忆未做；转写仅 WAV 行、仅内存展示、不进模型上下文；真机录音未验 |
| 群工具 Hub/接线 | M11 规则 8；用户硬约束 Android 独立运行 | 群会话聊天页 `open-group-tools` → Hub 六入口；所有新页仅认证+在线+未锁屏可用，每次 await 复核会话；离线/锁屏诚实不可用；不新增离线队列、不本地伪造权威结果 | 客户端 `group_tools_hub_test` 8/8、全量套件对照；`flutter analyze --no-pub` No issues；模拟器安装启动截图 | **已实现并自动化验证（组件/运行时级 + 模拟器）**；无实时推送；未真机 |
| 真实宿主 HTTP 冒烟 | 交付要求：真实数据链路 | `verify/host_smoke.py`（setup/test/stop/status，一次性数据目录+端口 18188，70+ 检查：权限 404、关闭 409、闪照焚毁、ASR 诚实 503、审计无正文） | **77/77 通过（真实宿主进程 + 真实 HTTP，修订 d90a15e）**；证据 `verify/host-smoke/` | **已验证（宿主 HTTP 级）**；非客户端 UI E2E；客户端模拟器对宿主冒烟另见 emulator 记录 |
| Before/After 证据 | 交付要求：UI 改动同场景对比 | headless 390×844/DPR1/浅色、真实 widget + 合成数据；Before = `fa83b0a` 基线 worktree 同驱动；After = 本分支 | `apps/client_flutter/evidence/group-tools/`（Before/After 聊天页、Hub、六页、闪照、语音控件 18+ 张 PNG + README SHA-256）、`evidence/flash-photo/`、`evidence/voice-transcription/`；模拟器基线/候选截图与 logcat | **已提供**（headless + 模拟器；真机缺失，如实记录） |

**本表未做/未验证**：真机（HUAWEI <redacted-device> 测试机开发期间从 adb 消失，最终未连接）；真实客户端 UI 对真实宿主的完整端到端（仅宿主 HTTP 冒烟 + 模拟器启动/部分截图）；朋友圈图片/语音动态、AI 自主发动态审批、FR-28 分享链路、FR-29「那年今天」；群精华/群管理员/群话题扩展；实时 WebSocket/推送；语音 AAC-LC 格式与波形/变速；闪照截屏检测；客户端全量套件不在 CI（`tool/check.ps1` 不含 client_flutter），本票自行运行并记录。以上缺口不因本表而关闭。

## N. 阶段九增量：CR-12 便利贴（2026-12-01，ticket phase-remaining-gaps-0f846251d53f）

> 基线 `origin/main 5e34d72`（PR #206 合并后的 main；本分支从 e0ba51d 起步、同 tree）。本切片交付 CR-12 宿主 + Android 纵向主路径：规则候选→FR-56 收件箱确认→聊天顶部/目标板、到期页面位点、一键清空 CAS、升级 FR-53 candidate；Android 账号分区加密离线缓存、离线清空待同步、写后缓存、离线 canonical 证明、锁屏 route dismiss。开发/测试静音，无模型调用、付费服务、真实用户数据或密钥。
>
> 证据：宿主真实 SQLite+AES+认证 HTTP；Android widget/runtime fake（含真实路由级锁屏测试）；Before/After 为 headless Flutter render（不是真机）。缺口不因本表关闭。

| 项 | 规格 | 实现 | 本次验证 | 状态与缺口 |
|---|---|---|---|---|
| 宿主 CR-12 | v4.2 CR-12；FR-53/56；NFR-07/08 | Migration 812；StickyNoteService/Observer/Module；六个认证路由；审计无正文；StickyInboxPort；默认装配；grant stamp 复核、问句分类拒绝、upgrade 二阶段 state/content/expiry 校验 + 同事务重读 candidate | `sticky_service_test` 16、`sticky_routes_test`（含 MessagesModule owner-DM 端到端）、`sticky_inbox_port_test`；宿主定向（含 host_models_assembly/host_test）**74 passed**；`dart analyze --fatal-infos` No issues | **已实现并自动化验证（宿主/SQLite/HTTP）**；仅显式规则、无模型抽取/系统通知；upgrade 受 FR-53 标题/时间范围限制；两阶段未做真实崩溃注入 |
| Android API/仓储/UI | v4.2 CR-12；NFR-03/07/09；Android 独立运行硬要求 | StickyApi 严格解析/limit 100；宿主达到 100 后第 101 条确认 conflict、不静默生效；OfflineStickyRepository account+AI Keystore 分区、clear 队列、CAS/operation 幂等、损坏 fail-closed、applyNote；目标板/收件箱/聊天 banner；离线 own-AI 目录；canonical 成员对持久化；`JySessionDismiss` + sessionActive 锁屏 route dismiss | 新增/受影响客户端定向 **67 passed**（含 100 条边界、真实 Settings 离线路径、banner/目标板路由锁屏、既有 companion）；`flutter analyze --no-pub` No issues；修复前全量 **2255 passed / 3 skipped / 0 failed**（32:54），修复后局部改动由 67 项定向覆盖、未再跑 33 分钟全量 | **已实现并自动化验证（组件/运行时级）**；未真机；`stickyDirectMembers` best-effort；离线仅清空入队，批准/修改/升级在线 |
| Before/After | 交付要求：同场景/viewport/theme | Before = e0ba51d（与 main 5e34d72 同 tree）worktree；After = 本 PR 产品 UI（worktree snapshot blob 625b734b…） | 7 组 capture 命令 **11 passed / 0 failed**，13 PNG；390×844/DPR1/浅色主对比 + 目标板 7 态/深色/大字号；哈希/复跑/限制见 `apps/client_flutter/evidence/sticky-phase-nine/README.md` | **已提供（headless widget render，非真机）**；新增目标板/banner/generic 基线不存在，未伪造 Before；首页两帧均页首同锚点 |
| 全量门禁 | 仓库 CI | `tool/check.ps1` + Flutter 全量 | 安卓修复前全量 2255/3/0；本次修复定向 67。宿主本机全量曾暴露 2 项新增模块/迁移期望清单失败，已修复并单跑 `host_models_assembly 17 + host_test 28 + sticky/companion 46` 全过；本机在线 `tool/check.ps1` 因无网络卡在 `pub get`，长尾全量以 PR CI 最终结果为准 | 以 PR CI 最终结果为准；不把本机定向或离线等价检查当作 CI 通过 |
| Android 构建 | 可安装产物 | debug APK | `flutter build apk --debug --no-pub` 成功 446.9s，**163,264,191 B**，SHA-256 `BADBBDE7D2326D268E0BDB5BE02CF4F4E78481F0F02765C285BE37A4C33D78C5` | **构建通过**；无设备连接，未做安装/真机交互 |

**明确未做/未验证**：真机/模拟器对真实宿主的完整 E2E；系统通知/后台调度；模型自然语言抽取；FR-53 范围外的便利贴升级（400 保留 note）；upgrade 真实进程崩溃注入；`stickyDirectMembers` 写失败场景的离线 banner；CR-04/10、FR-25 群话题。AC-27 仍为部分，不能据此声明完整 CR-12 或全产品验收。

---

## O. 阶段十二：验收对账与创意细节闭环（fresh，2026-12-02）

> 工作起点 `e966002`；执行期间 PR #217 合入，分支在验证前已 rebase 到 `main 78a1d77`，本票最终以 PR#219 的 `1a183ad` 合入。AC-02/AC-31 fresh 在 rebase 前执行，但 #217 未改 host 账号或初始化路径；rebase 后已复跑宿主回归与创意套件，Before/After 也按 `78a1d77` 重摄。**本节客户端数字与 Before/After 早于 PR #221；`db78893` 上的非真机复核见 §P，不以本节旧客户端数字代替。** 环境：Windows 11、Dart 3.14.0、Flutter 3.50.0。
> 下列均为本票实际执行结果；测试只用合成账号/正文，不调用真实模型，不播放音频，不做实体机验收。
> “闭环”仍指每项有当前证据、状态与缺口；§B/§C 的部分或未实现项不因本节而变为通过。

### O.1 宿主与账号 fresh 检查

- **AC-02**（在 `apps/host`）：

  ```powershell
  dart test test/accounts_http_acceptance_test.dart test/accounts_test.dart test/accounts_rate_limit_test.dart test/accounts_persistence_test.dart -r compact --concurrency=1
  ```

  **32 passed / 0 failed / EXIT 0**。其中明确执行 AC-02a～e：20 路并发兑换不超过 maxUses、无效/撤销/耗尽邀请拒绝、连续五次坏口令锁定、第三设备逐出、旧 access/refresh 与已持有 scope 失效；内存和 SQLite 两种领域实现均覆盖。

- **AC-01 与审计回归**（在 `apps/host`）：

  ```powershell
  dart analyze --fatal-infos test/regression/audit_coverage_test.dart test/regression/cross_user_test.dart
  dart test test/regression/audit_coverage_test.dart test/regression/cross_user_test.dart -r compact --concurrency=1
  ```

  分析 **No issues found**；测试 **25 passed / 2 skipped / 0 failed / EXIT 0**。审计文件由原 7 passed / 6 skipped 变为 **15 passed / 0 skipped**，新增预算、绑定、私聊、好友、社交等级和群管理动作的 actor/target/meta 落库断言。跨用户文件由原 8 passed / 3 skipped 变为 **10 passed / 2 skipped**，新增 self-only 动态、AI 档案与私密日记的正向/跨用户检查及全 GET sentinel 扫描。两个保留 skip 分别是未挂载且未播种的通用 memories 域、需要 Flutter 套件的展示层隔离；不计通过。

- **AC-27 创意宿主组合**：在 `apps/host` 以 `--concurrency=1` 运行 canvas/mood/theater/hosting/gifts/museum/voicemail、reports/radio、goals/time_capsules、sticky 与 `creative_default_assembly_test` 共 24 个测试文件，**181 passed / 0 failed / EXIT 0**。这些是 SQLite/HTTP/服务层结果，不是 12 项 CR 的客户端或端到端全通过；准确文件名见各 REQ-055/056/067/068/099/108～114 记录。

- **AC-31**（在仓库根目录）：

  ```powershell
  pwsh -File tool/init_host.ps1 -DataDir <本票全新空目录> -AdminName Root -AdminPassword '<合成测试口令>' -BindAddress 127.0.0.1 -Port 18973
  ```

  空目录初始化 **EXIT 0**：完成全部迁移、唯一管理员、临时宿主健康检查、管理员登录与首个邀请码，写出 `host.sqlite`/密钥文件/`host.env`；随后确认 18973 无监听，临时宿主已停止。这里只证明本机回环的从零宿主初始化；未测 tailnet、生产 worker、模型或客户端组合。

### O.2 创意页细节与视觉证据

创作页本次只补既有规范内的确定性细节，不新增页面、播放链或生成链：手动重试补 `JyPressable`，未连接/读取中时刷新外层按压同步禁用；报告详情各节按既有规范 `JyEntrance` 错开；减少动效时 `ExpansionTile` 使用零时长；年报补 `commonTopics` 最大项「最高频话题」；电台行明确区分宿主离线标记与本端不提供音频下载/缓存/播放。

fresh 检查：创意页受影响 Flutter 套件 **63 passed / 0 failed / EXIT 0**；目标 `flutter analyze --no-pub` **No issues found**；缩放入场/禁用态/大字号/窄宽视口均有 widget 回归。匹配 Before/After 为真实 production `CreativeScreen` headless Flutter 渲染（不是 mockup），统一 **390×844、DPR1、浅色**；基线 `78a1d77`、最终源码哈希与每张 PNG SHA-256 见 [`apps/client_flutter/evidence/creative-closeout/README.md`](../apps/client_flutter/evidence/creative-closeout/README.md)。列表 before/after 证明电台诚实文案变化，年报 before/after 证明新增最高频话题；失败态帧前后相同是如实记录。真实音频下载、缓存、播放仍未接入，不以宿主引用或 fake 渲染冒称离线可听；证据为无头渲染，不是 Android/实体机或真实宿主联调。

---

## P. 全矩阵非真机复核（fresh，2026-12-02，ticket `ac-closeout-174c53fdcfd3`）

> 基线：`origin/main db78893`（PR #219 的 `1a183ad` 验收对账、PR #221 真机修复之后；本复核完成后
> PR #220 才合入 main 到 `d7fb89e`，其插件 Agent/MCP 改动**不在本次复核范围**）。授权：原线程「把验收矩阵中未闭环的 AC 逐条查实补齐；不做
> 真机复验（等完整版齐了）」。本节只记录当前修订上的**非真机自动化复核**：不连接实体机/模拟器、
> 不接真实付费模型/TTS/ASR/视觉/生图/转写/Narrator、不播放音频；`apps/client_flutter/integration_test/`
> 与 opt-in 的 age 备份/恢复演练不在本节范围内（见 P.5）。「闭环」仍指每行有当前证据、状态与缺口，
> 不表示 AC 判据通过，也不把套件通过数换算成需求通过数。

### P.1 环境与修订

| 项 | 值 |
|---|---|
| 修订 | `db7889307026aeecc543e75a5b886140d4ff77b3`（`db78893`，Merge PR #221） |
| 分支 | `agent/ac-closeout-174c53fdcfd3` |
| 系统 | Windows 11 10.0.26200 |
| Dart | 3.14.0（stable，windows_x64），`dart pub get --offline` |
| Flutter | 3.50.0（stable） |
| Node | v22.19.0 |
| 日期 | 2026-12-02（Asia/Shanghai） |

### P.2 fresh 套件结果

命令口径：**H**＝`apps/host` 下 `dart test`（全量）；**C**＝`apps/client_flutter` 下 `flutter test`（全量，
不含 `integration_test/`）；**P**＝对应 package 的 `dart test` / `node --test`；analyze 均为
`dart analyze --fatal-infos`（客户端为 `flutter analyze --no-pub`）。

| 套件 | fresh 结果（`db78893`） | 退出码 |
|---|---|---|
| `packages/jingyu_core` | analyze No issues；**31 passed / 0 failed / 0 skipped** | 0 |
| `packages/jingyu_protocol` | analyze No issues；**65 passed / 0 failed / 0 skipped** | 0 |
| `packages/jingyu_host_kit` | analyze No issues；**10 passed / 0 failed / 0 skipped** | 0 |
| `packages/jingyu_client_kit` | analyze No issues；**501 passed / 0 failed / 0 skipped** | 0 |
| `packages/jingyu_live2d_web`（Dart） | analyze No issues；**4 passed / 0 failed / 0 skipped** | 0 |
| `packages/jingyu_plugin_runtime` | analyze No issues；**426 passed / 0 failed / 1 skipped** | 0 |
| `apps/host`（H） | analyze No issues；**2240 passed / 1 failed / 10 skipped**（唯一失败为并行负载超时，见 P.2.4；该文件单独复跑通过） | 1 |
| `jingyu_live2d_web` Node 8 套件 | **134 passed / 0 failed / 0 skipped** | 0 |
| `jingyu_street3d_web` `node --test test_node/` | **101 passed / 0 failed / 0 skipped** | 0 |
| `jingyu_street3d_android` / `jingyu_llama_android` | `dart test` exit 65（包未声明 `test` dev_dependency，不适用）；改用 `flutter test`：**6 passed / 13 passed，均 0 failed** | 0 |
| `apps/client_flutter` analyze | **No issues found!（56.0s）** | 0 |
| `apps/client_flutter`（C） | **2445 passed / 1 failed / 3 skipped**（唯一失败为并行负载超时，见 P.2.4；该文件单独复跑 7/7 通过；耗时 40:20） | 1 |
| AC-31 `tool/init_host.ps1` | 全新空目录、`127.0.0.1:18973`：**EXIT 0**，写出 `host.sqlite`/`host.env`/密钥等，停止后端口无监听（首次 18793 被外部旧进程占用，见 P.2.4） | 0 |
| Android debug 构建 | `flutter build apk --debug --no-pub`：**EXIT 0**，`app-debug.apk` **176,438,419 B**（1556s） | 0 |
| 已取消的桌面构建（历史） | — | **superseded**：不执行，不计通过、失败、缺口或产品阻断项 | — |

#### P.2.4 唯一失败、环境限制与复跑

- **H 唯一失败**：`test/default_host_chat_export_test.dart`（default host exports only the authenticated
  account's visible history）在 H 全量与 C 全量并行、机器满载时 **3 分钟超时**；该文件单独复跑
  `dart test test/default_host_chat_export_test.dart -r expanded` → **1 passed / 0 failed，EXIT 0（54s）**。
- **C 唯一失败**：`test/plugin_install_flow_test.dart` 的「选择包 → 预览权限 → 确认安装成功并落盘」在
  并行负载下出现 `Bad state: UI operation did not complete in 15s`；该文件单独复跑
  `flutter test test/plugin_install_flow_test.dart` → **7 passed / 0 failed，EXIT 0**。
- **AC-31 首次 init 失败**：`127.0.0.1:18793` 被本票之外的旧 Node 进程（PID 7160，2026-11-30 启动）
  占用，precheck 的 PowerShell 引号转义失效未检出；换用空闲端口 **18973** 的全新空目录重跑即 **EXIT 0**。
  这是环境残留，不是 `init_host.ps1` 的产品回归。
- **平台插件包的 `dart test`**：`jingyu_street3d_android`/`jingyu_llama_android` 的 `dart test` exit 65 是
  结构性不适用（dev_dependency 为 `flutter_test`）；改用 `flutter test` 复核：street3d_android **6 passed**、
  llama_android **13 passed**，均 EXIT 0。
- **已取消的桌面客户端历史构建**：旧记录为 superseded；命令与产物明细已移除，不再执行，也不计通过/失败或产品缺口。
- **10 个 skip** 与 **3 个 skip**：H 的 10 个 skip 来自 opt-in/live/环境门控（`cross_user_test` 2、
  `admin_no_content_test` 1、`outbound_test` 1、live model/provider/worker 各 1、`host_live_listener` 1、
  age 备份/恢复演练 2）；C 的 3 个 skip 来自 `chat_first_evidence_test`（capture 关闭）与两个
  `JINGYU_RUN_*_INTEGRATION` opt-in 真实宿主测试。均不计通过。

### P.3 逐条 AC 非真机复核（AC-01～AC-35）

> 结论口径：**V**＝该行已实现子集在本轮 H/C/P/init 中有当前修订自动化证据且通过；**P**＝部分实现但
> 关键非真机判据无自动化证据；**U**＝未实现。V 不等于整条 AC 通过，状态列仍按 §B 缺口的实际范围记「部分」。

| 编号 | 非真机复核点（已实现子集） | fresh 证据（本轮实际通过/未执行） | 本票结论 | 仍缺（真机/产品） |
|---|---|---|---|---|
| AC-01 | 宿主跨用户隔离、管理端无正文、审计 envelope | H 覆盖 `test/regression/{cross_user,admin_no_content,audit_coverage}_test.dart`；cross_user 的 2 个 skip 为未挂载通用 memories 与 Flutter 展示层 | **V（宿主子集）** | 通用 memories 路由未挂载、展示层隔离无自动化；A-8 旧版正文路由为例外 |
| AC-02 | 邀请并发、失败锁定、第 3 设备踢线、旧 token 失效 | H 覆盖 `accounts_http_acceptance_test`、`accounts_test`、`accounts_rate_limit_test`、`accounts_persistence_test`、`admin_invites_http_test`；C 覆盖 `device_sessions_api_test`、`device_sessions_screen_test`、`account_auth_test` | **V；保持通过（限定）** | 不外推客户端 UI/多设备真机体验 |
| AC-03 | 好友同意、双向拉黑、私聊只读、朋友圈服务端可见性 | H 覆盖 `friendship_test`、`friendship_routes_test`、`private_conversations_test`、`moments_*`；C 覆盖 `contacts_*`、`friends_api*`、`inbox_*`、`shell_friend_actions_test` | **V（人类好友子集）** | AI operator 预授权未实现；朋友圈图片/语音与 AI 自主发动态未交付 |
| AC-04 | L0–L4 配置、规则问候、主动消息护栏 | H 覆盖 `social_level_test`、`social_level_routes_test`、`owner_rule_greeting_host_test`、`owner_model_proactive*`；C 覆盖 `owner_social_level_android_test`、`owner_rule_greeting_*`、`owner_model_proactive_*` | **V（等级/问候/护栏子集）** | L0 在途取消、L4 `max_turns`/冷却/无自激循环端到端、真实 Provider |
| AC-05 | 本人私聊授权记忆、T1 pending 不注入 | H 覆盖 `memory_store_test`、`owner_auto_memory_test`、`owner_memory_notes_host_test`、`companion_routes_test`；C 覆盖 `owner_auto_memory_*`、`owner_memory_notes_*` | **V（本人私聊记忆子集）** | 通用中档分类器、T2 全隔离、冲突 supersede、通用记忆管理器 |
| AC-06 | 档案加密/历史/回滚、提醒静默窗 | H 覆盖 `companion_routes_test`、`persona*_test`；C 覆盖 `companion_*`、`persona_v2_*`、`persona_card_v2_test` | **V（档案/提醒子集）** | 关于我摘要未接回复链、农历/闰月未实现、敏感字段全链路检查 |
| AC-07 | 日记数据、隐私同意、候选 pending | H 覆盖 `companion_diary_test`、`companion_routes_test`；C 覆盖 `companion_api_test`、`companion_screen_test` | **V（数据/隐私子集）** | 默认生产 writer 未注入（诚实 `model_unavailable`）；朋友圈分享/标注/通知/周报联动 |
| AC-08 | 约定候选→确认状态机、页面内提醒回执 | H 覆盖 `companion_routes_test`；C 覆盖 `companion_api_test`、`companion_screen_test` | **V（候选状态机子集）** | `model_claim` 等级、自动抽取、系统通知、未完成约定追问一次 |
| AC-09 | 60s 规则心跳、gap、P2 只读面、b0Life 退规则 | H 覆盖 `life_engine_test`、`life_rules_test`、`life_scheduler_test`、`life_presence_test`、`life_routes_test`、`brain_liveness_host_test`；C 覆盖 `life_api_test`、`life_screen_test` | **V（规则生活子集）** | LLM 生活节点、主动生活事件、完整静默窗/预算、逐 owner 时区、3D/聊天表达 |
| AC-10 | provider/绑定/受保护出站/模型目录 | H 覆盖 `provider_registry_test`、`binding_matrix_test`、`model_config_routes_test`、`guarded_http_test`、`process_http_test`、`provider_model_discovery*`、`regression/outbound_test`（outbound 内 1 skip：默认宿主无真实出站调用）；C 覆盖 `ai_config_*`、`settings_chat_model_picker_test`、`model_diagnostics_*` | **V（离线 provider/安全子集）** | 真实公网 provider（`JINGYU_LIVE_*` opt-in，本轮 skip）；六类管理 UI/绑定矩阵、保存前连接测试 |
| AC-11 | 豆包适配器协议、固定音色、故障降文字、工作台写路由 | H 覆盖 `doubao_tts_adapter_test`、`doubao_asr_adapter_test`、`doubao_voice_config_test`、`voice_*_test`、`voice_workbench_routes_test`、`regression/merged_slices_acceptance_test`；C 覆盖 `voice_*`、`direct_doubao_voice_api_test` | **V（适配器/工作台子集）** | 厂商克隆/目录/到期保活、真实试听/Android 真机音频、情绪 instruction 实际效果 |
| AC-12 | 生图主链（工具可见性/细开关/审批/标注/日上限） | `image_generation_test.dart`、`image_generation_routes_test.dart`、`generated_image_delivery_test.dart`、`image_generation_friend_routes_test.dart`、`image_producers_test.dart`、`image_approval_test.dart`、`moments_*_test.dart`、`diary_*_test.dart`、`chat_image_generation_ui_test.dart`、`image_generation_api_test.dart`、`image_friend_grants_sheet_test.dart`、`android_ai_config_editor_test.dart`、`runtime_image_preview_test.dart`；`docs/ac12-image-generation-first-slice.md` | **P（非真机书面主链与生产者已实现；真实设备/厂商、FR-58、导出、CR-09 gift 仍未闭环）** | 生图绑定、FR-59 开关/日上限、逐好友授权发送、canonical 标注、owner 主动图与日记/朋友圈审批已实现；真实厂商输出与审核、真机、FR-58 预算、生成台账导出、CR-09 gift 仍缺 |
| AC-13 | 通话 WS 管线、打断、字幕、摘要卡、视觉二次校验 | H 覆盖 `call_media_test`、`call_brain_test`、`vision_guard_test`、`voice_stream_test`、`voice_routes_test`；P 覆盖 protocol `voice_session_test`；C 覆盖 `voice_call_*`、`offline_voice_call*`、`direct_voice_api_test` | **V（通话管线子集）** | Tailscale 真机、AEC/无回声、音频路由/相机权限、默认无真实视觉模型 |
| AC-14 | 配额/清理纯策略、owner 预览、附件闸门 | H 覆盖 `quota_*`、`cleanup_*`、`lifecycle_cleanup_preview_route_test`、`attachments_test`；C 覆盖 `backup_quota_*`、`lifecycle_cleanup_preview_api_test` | **V（配额/清理策略子集）** | 默认宿主真实配额/磁盘探测、80%/100%/全停联动、90 天真实 blob 删除 |
| AC-15 | 导出/离开存储、聊天历史导出 | H 覆盖 `export_import_test`、`departure*_test`、`chat_history_export_source_test`、`default_host_chat_export_test`（全量超时、单跑通过）；age 备份/恢复演练默认 skip | **P（仅导出/离开子集；加密备份演练未执行）** | 30 天轮转、媒体/运行中快照、异机恢复、删除回执/轮转清除；加密备份仅 opt-in 手工 |
| AC-16 | Android 客户端外壳、纯文本分享 widget、APK 构建产物 | C 覆盖 `runtime_share_intake_test`、`share_target_confirmation_test`；APK 构建通过；保活/原生通知/分享的系统级行为**无完整自动化** | **P（Android 源码/构建/分享 widget）** | Android 保活/来电降级、原生分享 Intent、系统通知点击定位与设备验收 |
| AC-17 | 群 AI 策略、朋友圈服务端判定、搜索隔离 | H 覆盖 `group_ai_policy_test`、`group_ai_routes_test`、`moments_*`、`message_search_test`、`message_membership_boundary_test`；C 覆盖 `group_chat_ui_test`、`mention_message_ui_test`、`group_tools_hub_test`、`moments_screen_test`、`search_*` | **V（群策略/朋友圈/搜索子集）** | admission/主持接真实 AI 生产、群记忆隔离、话题记忆跟随、真实群内容产物 |
| AC-18 | seq/ack/幂等/差集、outbox、本地缓存、断网子集 | H 覆盖 `message_ack_boundary_test`、`sqlite_message_store_test`、`moments_idempotency_test`；P 覆盖 `outbox_*`、`local_message_cache_test`；C 覆盖 `runtime_*send/sync/unread/offline*` | **V（同步/重试子集）** | 实时 WebSocket 推送、设备间未读一致、真实多设备断网恢复、全类型补传 |
| AC-19 | 撤回/编辑/表情/置顶/定时/闪照/审计 | H 覆盖 `message_recall_test`、`message_edit_test`、`message_reactions_test`、`message_pins_test`、`message_scheduled_test`、`flash_photo_test`、`regression/{audit_coverage,message_reactions_boundary}_test`；C 覆盖 `message_actions_ui_test`、`chat_pins_*`、`chat_reactions_ui_test`、`scheduled_messages_*`、`flash_photo_*` | **V（消息操作子集）** | 引用回复、消息提醒、合并转发、完整客户端入口；闪照 Android-only、无截屏检测 |
| AC-20 | 收藏/盲索引/消息与文件搜索/附件列表 | H 覆盖 `favorites_test`、`favorite_tags_test`、`favorite_blind_index_test`、`blind_index_test`、`message_search_test`、`attachment*_test`；C 覆盖 `favorites_*`、`search_*`、`attachment_list_*` | **V（收藏/搜索/附件子集）** | 浮窗、聊天文件夹设备间同步、全类型统一搜索、真实设备联调 |
| AC-21 | 语音房 presence/内存 relay/密文候选/限流 | H 覆盖 `voice_room_test`；C 覆盖 `voice_room_api_test`、`voice_room_stream_test`、`voice_room_screen_test` | **V（语音房子集）** | 服务端混音/AEC/断线重连、候选注入群记忆、群聊 S2、真机音频 |
| AC-22 | A* 寻路、离线世界、自宅内景、3D 协议 | H 覆盖 `world_pathfinding_test`、`world_presence_service_contract`、`world_layout_store_contract`、`world_*_test`；C 覆盖 `street3d_*`、`world_*`、`offline_home*`；P 的 `street3d_web` Node **101 passed** | **V（寻路/离线/自宅子集）** | 宿主权威移动、2–5Hz 同步与插值、门锁/超时日志、实体机 WebView/30fps |
| AC-23 | 拜访访问基础策略 | H 覆盖 `world_visit_access_policy_test`、`world_presence_service_contract`、`world_routes_test`（测试名显示 `aiReceivesWhileAbsent` 默认 true，未见持久化开关）；C 仅离线 world/自宅 | **P（仅基础策略）** | 好友小院、室内邀请、第 5 位访客拒绝、拉黑拜访、AI 接待开关、完整联机拜访 |
| AC-24 | 形象引用契约（非卡通换装） | H 覆盖 `world_avatar_registry_contract`、`world_test`、`world_routes_test`（仅 kind/modelId/profileRev 引用）；**无换装/肤色/发型/同步测试** | **P（仅引用契约）** | 人类卡通化身换装/肤色/发型/渲染/同步 UI 与资产均未交付 |
| AC-25 | Live2D 包校验/本机保存/映射/预览/热切换、VRM 占位 | P 覆盖 client_kit `live2d_*` 与 live2d_web Dart 4 + Node 134；C 覆盖 `live2d_*`；APK 构建通过 | **V（Android 本机形象子集）** | Android 缺包回退/启动重核、真机画质/显存/帧率、VRM 为合成占位 |
| AC-26 | 按设备隔离、热切换协调器、失败占位 | H 覆盖 `world_avatar_registry_contract`（各 Android 设备独立启用、跨设备 notFound）；P 覆盖 `live2d_switch_coordinator_test`、`live2d_store_test`；Node 覆盖 `hot_scene.test.cjs`、`switcher.test.cjs`；C 覆盖 `live2d_avatar_*` | **V（设备隔离/切换契约）** | 多台 Android 设备的真实模型对照、句边界门控、切换不中断音频、WebGL 恢复、资产分发合规 |
| AC-27 | CR-01～CR-12 宿主/客户端切片 | H 覆盖 §O 所列 24 个 creative 测试文件（本轮全量通过）；C 覆盖 `goals_*`、`time_capsules_*`、`sticky_*`、`creative_*` | **P（12 项 CR 均有切片，非主路径全通过）** | 设备间主路径、全部边界、真实生成/播放/投递与真机；见 §C 与 P.4 |
| AC-28 | 四类提议收件箱、未批准不生效、过期审计 | H 覆盖 `companion_routes_test`、`sticky_inbox_port_test`、`sticky_routes_test`；C 覆盖 `companion_*`、`companion_sticky_*` | **V（四类收件箱子集）** | 人格 P0/pending 记忆/朋友圈生图/胶囊时机/主动预检未汇总；无服务端批量接口 |
| AC-29 | chat-only 导出、离开存储、原生保存桥 | H 覆盖 `export_import_test`、`default_host_chat_export_test`（全量超时、单跑通过）、`departure*_test`、`chat_history_export_source_test`；C 覆盖 `lifecycle_*`、`backup_quota_*`、`native_platform_save_test` | **P（导出/离开子集；仪表盘与完整导入缺）** | 隐私仪表盘未实现；完整账号导出/持久导入缺人格/记忆/附件；删除回执与轮转清除未闭环 |
| AC-30 | 应用锁、隐藏正文偏好/设置开关 | C 覆盖 `runtime_app_lifecycle_lock_test`、`ui_test`（设置开关）、`runtime_auth_test`（偏好读回）、`jy_session_dismiss_test`；**无真实通知消费者/遮蔽用例** | **P（应用锁有自动化；通知隐私无消费者）** | 系统消息通知与点击定位未交付，锁屏正文隐藏无法验收；Android 真机未验 |
| AC-31 | 从零宿主初始化 | 全新空目录 `init_host.ps1` **EXIT 0**（127.0.0.1:18973，建库/管理员/邀请码/健康检查/配置/write，停止后无监听）；H 默认宿主装配回归 | **V；保持通过（限定）** | 真实 tailnet、生产 worker/模型/客户端组合、全系统部署不在本子集 |
| AC-32 | 草稿持久化、附件发送、群主转让、字幕开关不落历史 | H 覆盖 `group_management_routes_test`、`attachments_test`、`attachment_message_test`、`context_assembler_test`；P 覆盖 `draft_store_test`、`shell_controller_test`；C 覆盖 `shell_v2_draft_race_test`、`runtime_*attachment*`、`voice_call_*` | **V（草稿/附件/群主/字幕子集）** | 图片/文件进 AI 上下文未接；原生选择器/真机、跨端草稿、完整通话联调 |
| AC-33 | S1 直答、衬垫/拟人延迟、S2 领域卡、回不回策略 | H 覆盖 `brain_router_test`、`brain_s1_responder_test`、`brain_s2_responder_test`、`brain_liveness_host_test`、`brain_pacing_test`、`rules_s1_responder_test`、`demo_s1_test`、`brain_meme_domain_test`、`brain_budget_admission_test`、`owner_reply_decision_observer_test`、`reply_prediction_test`；C 覆盖 `reply_policy_*`、`owner_reply_preferences_*` | **V（本人私聊快慢脑子集）** | 群聊 S2、S1 token 计费、完整降级/预算观、客户端 liveness 开关、真实 Provider |
| AC-34 | 内置通用梗、单轮领域卡 ≤500 字不落历史 | H 覆盖 `brain_meme_domain_test`、`brain_meme_s1_responder_test`、`brain_owner_liveness_test`；无客户端/包级梗库检查 | **V（通用梗/领域卡子集）** | 三层梗库持久化/共享/失效、AI 新梗提议入收件箱、embedding 检索、operator 维护、unfamiliar 生产路径 |
| AC-35 | 预算/真实用量/趋势/管理员汇总/降级子集 | H 覆盖 `budget_configuration_test`、`usage_meter_test`、`model_gateway_test`、`model_runtime_test`、`usage_summary_test`、`usage_trend_test`、`admin_usage_test`、`brain_budget_admission_test`、`stateless_owner_chat_test`；C 覆盖 `model_diagnostics_*` | **V（预算/用量内部链子集）** | 五层各自降级路径全验、结果缓存复用、预算观 UI、真实 Provider 下 -50% 量化 |

### P.4 逐条 CR 非真机复核（CR-01～CR-12）

| 编号 | 非真机复核点（已实现子集） | fresh 证据（本轮 H/C/P） | 本票结论 | 仍缺（真机/产品） |
|---|---|---|---|---|
| CR-01 | 画布会话、seq/afterSeq、笔画幂等、participation 开关、导出共创标注 | H 覆盖 `canvas_service_test`、`canvas_routes_test`（全量通过）；无客户端测试 | **V（宿主同步/导出子集）** | WebSocket 实时同屏、AI 作画调度、PNG 渲染/分享、客户端；群会话绑定 |
| CR-02 | 文字胶囊加密、到期投递、取消、列表/创建/查看 | H 覆盖 `time_capsules_test`、`time_capsules_routes_test`；C 覆盖 `time_capsules_api_test`、`time_capsules_screen_test`、`jy_session_dismiss_test` | **V（文字胶囊纵向首片）** | 照片/语音/记忆胶囊、AI 时机/静默窗/主动上限、投递推送、分页 |
| CR-03 | 服务层按期生成、授权范围、分享图水印、年报 | H 覆盖 `creative_reports_test`、`creative_authorization_*`、`creative_activity_writer_test`、`creative_adapters_test`；C 覆盖 `creative_screen_test`、`creative_api_test`、`creative_closeout_interaction_test` | **V（服务层；默认宿主生成关闭）** | 默认宿主 timer/入口关闭；获批活动生产者、逐用户时区/真实预算、生成后授权复核、完整 UI |
| CR-04 | 天气持久化、手动/推断开关、关怀日限/静默窗 | H 覆盖 `mood_service_test`、`mood_routes_test` | **V（宿主闸门子集）** | 聊天/生活情绪推断器、关怀生产触发、设备间常驻卡片、真机 |
| CR-05 | 剧本/世界书、加密回合、存档续玩、记忆隔离、预设审查 | H 覆盖 `theater_service_test`、`theater_routes_test` | **V（宿主存储/记忆隔离子集）** | 真实 Narrator（未配置 503）、客户端/分享渲染、生成侧内容审核 |
| CR-06 | 每日目标、check_day、streak、7 天窗口、归档 | H 覆盖 `goals_service_test`、`goals_routes_test`；C 覆盖 `goals_api_test`、`goals_screen_test` | **V（每日目标纵向首片）** | AI 教练/周复盘/日程拆解/通知；仅 daily；UTC offset 创建时固定 |
| CR-07 | 23:00 前预生成、音色一致、静默窗、预算（fake TTS/FakeClock） | H 覆盖 `creative_radio_test`、`creative_authorization_*`、`creative_adapters_test`；C 覆盖 `creative_screen_test`、`creative_api_test`、`creative_closeout_interaction_test` | **V（服务层；默认宿主关闭、无真实 TTS/播放）** | 真实可播放音频、离线缓存、真实 TTS/预算、逐用户时区、完整客户端 |
| CR-08 | 主持开关联动、≥30s/日限/静音/@、关闭立即阻断 | H 覆盖 `hosting_service_test`、`hosting_routes_test`、`group_ai_policy_test`、`group_ai_routes_test` | **V（宿主闸门/intent 子集）** | 五类行为仅 `intent_recorded`；真实群 AI 生产/文案/投票/精华/客户端 |
| CR-09 | 审批/转赠状态机、payloadRef 校验、生成标注 | H 覆盖 `gifts_service_test`、`gifts_routes_test`（断言 `generationVerified=false`/`deliveryVerified=false`） | **P（仅审批骨架；不生图/不送达）** | 实际生图、生成前审核/配额/媒体解析、送达/通知、客户端/实机 |
| CR-10 | 墙面状态机、ownerOnly/both 过滤、撤下、密文 | H 覆盖 `museum_service_test`、`museum_routes_test`（`sourceAuthorizationVerified=false`） | **P（仅墙面状态机；授权源未接）** | 生产记忆/相册授权源、AI 查看 HTTP、时间轴客户端、真机 |
| CR-11 | 留言/转写降级/playable/listenedAt/AI 日限 | H 覆盖 `voicemail_service_test`、`voicemail_routes_test`、`voicemail_default_assembly_test` | **V（宿主状态机子集）** | 真实转写/摘要厂商、系统通知、音频上传/转码、客户端/实机 |
| CR-12 | 规则候选、收件箱确认、banner/目标板、due/clear、升级 | H 覆盖 `sticky_service_test`、`sticky_routes_test`、`sticky_inbox_port_test`；C 覆盖 `sticky_*`、`offline_sticky_*`、`companion_sticky_*`、`client_runtime_sticky_test`、`jy_session_dismiss_test` | **V（规则型纵向首片）** | 模型自然语言抽取、系统通知/后台调度、Android 真机；升级范围限制 |

### P.5 不能由非真机闭环的判据与限制

1. **设备/平台类（必须留待完整版后的 Android 真机/模拟器复验）**：AC-11 真机音频输出；AC-13 Tailscale 真机通话/
   AEC/相机权限/音频路由；AC-16 Android 保活/来电降级/原生通知、原生分享
   Intent、系统通知点击定位；AC-21 真机音频/完整房间；AC-22 实体机 WebView/30fps；AC-24 卡通化身渲染与
   同步；AC-25 真机画质/显存/帧率/资产安全；AC-26 多台 Android 设备的真实模型对照/句边界/WebGL 恢复；
   AC-29 原生保存对话框；CR-04/05/12 客户端与实机主路径。
2. **真实付费 provider 类（默认套件不跑）**：AC-10 真实公网 LLM（`JINGYU_LIVE_*` skip）；AC-11/13/21 真实
   TTS/ASR/视觉厂商（默认 `UnavailableVisionUnderstanding`）；AC-15 加密备份/恢复演练（opt-in）；CR-05 真实
   Narrator（未配置 503）；CR-07 真实 TTS；CR-09 生图；CR-11 真实转写/摘要；AC-35 真实 Provider 下 -50% 量化。
3. **功能未实现/未接线类**：AC-03 AI operator 预授权；AC-04 L0 在途取消/L4 完整联动；
   AC-05 通用分类器/T2 全隔离/supersede；AC-06 摘要接回复链/农历；AC-07 默认日记生成；AC-08 `model_claim`/
   自动抽取/通知/追问；AC-09 LLM 生活节点；AC-10 六类管理 UI/保存前连接测试；AC-14 真实配额/磁盘探测/真实清理；
   AC-17 群 AI 实际生产/群记忆隔离；AC-18 实时推送/多设备未读/全类型补传；AC-19 引用/提醒/合并转发；
   AC-20 浮窗/聊天文件夹；AC-22 宿主权威移动/2–5Hz；AC-23 拜访主链；AC-24 化身编辑；AC-25 Android 缺包回退/
   启动重核；AC-27 12 项 CR 设备间主路径；AC-28 多来源收件箱/批量接口；AC-29 隐私仪表盘/完整导入/删除回执；
   AC-30 通知正文隐藏；AC-32 图片/文件进 AI 上下文；AC-33 群聊 S2/S1 计费/客户端开关；AC-34 三层梗库/
   提议/embedding；AC-35 五层全验/缓存/预算观 UI/-50%；CR 侧对应缺口见 P.4。
4. **本票不做/不能做的**：实体机与模拟器验收；真实厂商付费调用；`integration_test/`（3 个文件，需设备/
   模拟器）；age 备份/恢复演练（需 `JINGYU_RUN_AGE_*` 与年龄工具链）。平台插件包 `dart test` 不适用，已用 `flutter test` 复核
   （street3d_android 6 passed、llama_android 13 passed）。已取消的桌面构建不再执行。
5. **本票无产品/UI 代码改动**（仅 `docs/acceptance.md` 与 `docs/requirements-traceability.md` 文档），
   不涉及界面变化，故无 Before/After 视觉证据义务；也未关闭任何「部分」AC/CR。
6. **PR #220（插件 Agent/MCP）不在本复核基线**：它在本复核完成后才合入 main（`d7fb89e`），本轮
   未运行其新增测试，也不引用 MCP/Agent 生产证据；插件相关结论只到 `db78893` 的运行时单测
   （`jingyu_plugin_runtime` 426 passed / 1 skipped）。

### P.6 对 §B/§C/§D 的更新与结论

- §B 仍为：**通过（限定）2 条**（AC-02、AC-31，均按 `db78893` 重盖证据）、**部分 32 条**、**未实现 1 条**
  （AC-12）；§C 12 条全部「部分」。本轮没有把任何「部分」升级为「通过」，也没有关闭任何真机/真实厂商判据。
- 按 §P 已修正的证据等级：AC-15（加密备份/恢复演练 opt-in 默认不跑）、AC-16（native 无自动化、仅源码/构建）、
  AC-30（通知正文隐藏只有偏好/开关、无消费者）；CR-03/CR-07 补入 `creative_reports_test`/`creative_radio_test`
  的服务层按期/预生成证据，但默认宿主生成/播放仍关闭。
- 全量套件的 2 个唯一失败均为满载并行下的超时（H `default_host_chat_export_test` 3 分钟、C
  `plugin_install_flow_test` 15s UI 等待），单文件复跑分别通过；按「失败先保留」原则，本节如实记录全量
  EXIT 1，未以单跑通过掩盖，也不把 fail 算作通过。
- 结论：矩阵的**非真机证据已完成当前修订的逐条复核**；完整版仍差 P.5 所列真机/真实厂商/未实现功能，
  AC/CR 的「通过」判定留待完整版齐了之后的真机复验。

---

## Q. 完整版真机验收（fresh，2026-12-02，ticket `device-acceptance-final-284c834bcd36`）

> **本节是真机复核（fresh，完整版）。** 基线为 §P 非真机复核之后的最终树：`main b1e2eda` 再合并创意细节 PR #223（`d2585e5`，见 Q.1）。
> 设备为 HUAWEI <redacted-device> / Android 12，宿主为本地 ticket 目录内全新初始化的隔离实例，手机经 `adb reverse` 回环连接宿主
> （**不是** Tailscale/tailnet/HTTPS）。本节只记录**真机能够证明的子项**：§P 的非真机结论仍然有效，两节证据层级不同、不能相互替代；
> 也不能由单设备真机证据外推多设备、真实厂商或生产网络验收。
>
> **结论先行：** D1 真机 After **PASS**、D2 **FAIL（复现，未修复）**、D3 **PASS**（Q.3）；CR-04 **PASS**（客户端卡片/手选/三开关/宿主持久化），
> CR-03 **PASS（fixture 数据）** 并发现**新缺陷 D-NEW-1**（分享图文件名追加 `.json`，未修复），CR-12 **SKIPPED**（无中文输入通道）（Q.4）。
> **本轮没有升级任何 AC/CR 状态**：§B 仍为通过（限定）2 条（AC-02、AC-31）、部分 32 条、未实现 0 条（AC-12 已实现但证据部分），§C 12 条仍全部「部分」，
> AC-27 仍「部分」；具体行级改动见 Q.7，汇总见 §D。本节把两个缺陷如实记录，不把“真机跑通”写成“产品验收通过”。

### Q.1 环境与身份

| 项 | 值 |
|---|---|
| 客户端 revision / tree | `d2585e5aa1dc67b29198dc130a0a8ee5eb5c571c`（Merge PR #223，parents `b1e2eda` + `181b0d4`） / `f09ff8a5f07401875bc8cbfd1db17a7ba2b6abc4`。APK 由本地重建 merge `1c7eca3`（tree 与官方一致，GitHub 拉取不稳）构建；证据身份按官方 merge + tree 记录，见证据 README §1 |
| 创意细节 PR | #223（`feat(client): creative details — CR-04 mood weather strip and CR-03 report share image`，merge commit `d2585e5`）。合并前 `main b1e2eda` 不含 CR-04 情绪天气条/CR-03 分享图，故 Q.4 只对含 #223 的最终树成立 |
| 宿主 revision / tree | 同一最终树 `d2585e5` / `f09ff8a5`，`apps/host/bin/server.dart` 默认装配（`ReportsService generationEnabled=false`、`ReportsModule enableTimer=false`，直接影响 Q.4.2 CR-03） |
| APK | `apps/client_flutter` 下 `flutter build apk --debug`；字节数 `205,980,024`，SHA-256 `90E6C7E06196D1FA42859DFDE4A317F19BB7F6537EBB791AF9BDE6F3B3FC0916`，`versionName 1.0.1 / versionCode 2`，clean install `firstInstallTime 2026-12-02 17:11:11` |
| 设备 | HUAWEI <redacted-device>，Android 12（SDK 31），arm64-v8a，1176×2400 物理像素 @480dpi（逻辑约 392×800，正是 D3 的窄屏分支），`font_scale 1.0` |
| 宿主环境 | ticket 本地 `host-data` 全新初始化（`tool/init_host.ps1`；旧演练数据另行归档），监听 `127.0.0.1:18981`，`GET /api/v1/health` → `{"status":"ok"}`（验收开始/结束均复核）；宿主进程 PID 等运行细节保留在 ticket 本地，不入库 |
| 连接拓扑 | `adb reverse tcp:18981 tcp:18981`（USB 回环）；客户端宿主地址 `http://127.0.0.1:18981`。**非 tailnet、非 HTTPS、非多设备** |
| 静音 | 组合证据（Q.5）：`Ringer mode=SILENT`（internal/external）、`zen_mode=ZEN_MODE_NO_INTERRUPTIONS`、可静音流前后均 `Muted: true` + `streamVolume: 0`、`media_session` 0 会话；平台钳制流如实记录；全程未执行任何播放动作 |
| 证据索引 | `apps/client_flutter/evidence/device-acceptance-final/README.md`（身份、分场景结果、D1/D2/D3、CR-03 披露、静音、性能、SHA-256 清单、限制）；本节引用该目录内 `screens/`、`ui/`、`logs/`、`artifacts/` 的相对路径 |
| 采集 | `device-runner` 于 2026-12-02 17:11–18:26（Asia/Shanghai）在最终 APK 上执行；仓库提交为选定子集（99 个文件），ticket 本地保留全量 245 项证据 |

### Q.2 分场景结果表

> 结果只认“真机截图 + UI dump + 必要宿主/文件校验”。`PASS` = 真机按预期完成；`FAIL` = 已执行但不符预期（写实际现象）；`SKIPPED` = 未执行/不可达（写原因）。
> “PASS/CHECK” 表示主路径成立、但该场景的完整判据仍有明确未验部分（见备注）。证据列路径相对 `apps/client_flutter/evidence/device-acceptance-final/`。

| 场景号 | 场景 | 结果 | 证据（仓库提交子集） | 备注 |
|---|---|---|---|---|
| S00 | 预检与干净安装（卸载旧包 → 安装最终 APK → 首启） | **PASS** | `screens/00-launch.png`、`logs/00-preflight.txt`、`logs/00-package.txt` | `versionName 1.0.1/versionCode 2`、`firstInstallTime 17:11:11`；APK SHA-256 与构建记录一致 |
| S01 | 初次设置：邀请码注册 → 通知权限 → 形象步骤 → shell | **PASS**（脚本重试 1 次） | `screens/01-avatar-step.png`、`screens/01-shell-home.png`、`logs/01-db-accounts.txt`、`logs/01-db-invite.txt`、`logs/01-registration-retry.log` | 账号 `FinalQA`，邀请码 `used_count=1`；首次脚本尝试因 IME/返回键问题未点中连接按钮（未创建账号、未消耗邀请码），修正脚本后重试成功；**未提交含邀请码的表单截图/uidump** |
| S02 | D1：首个会话「动态」页不得显示“当前未连接宿主”（#221 After） | **PASS** | `screens/02-d1-moments-after.png`、`screens/02-d1-moments-after-refresh.png`、`ui/02-d1-moments-after.xml`、`logs/02-d1-moments.log` | 空态「还没有动态」；`刷新动态` 可用且无错误；顶栏在线；无「当前未连接宿主」 |
| S03 | 设置 → 我的 AI → 创建 AI 账户（CR-04 前置） | **PASS**（脚本重试 1 次） | `logs/03-s04-ai-account.log`、`logs/03-db-accounts-retry.txt` | AI 账户 `AhJing` 创建成功；首次尝试因对话框被返回键关闭（未创建），重试成功；创建截图未提交（体积裁剪） |
| S04 | 授权主人私聊 → 打开 canonical 1:1（CR-04/CR-12 前提） | **PASS** | `screens/04-own-ai-consent-enabled.png`、`screens/04-direct-chat-open.png`、`screens/04-relaunch-shell.png`、`logs/04-db-grant.txt`、`logs/04-consent-direct-chat.log` | `owner_ai_direct_grants.enabled=1`、`conversation_id` 非空、`direct_conversations` 1 行；重启 App 后仍在线、`打开私聊` 仍在（grant 持久） |
| S05 | CR-04 情绪天气：读取 → 手选 → 三开关 → 停用/恢复 → 宿主持久化 | **PASS** | `screens/05-mood-initial.png`、`screens/05-mood-picked-sunny.png`、`screens/05-mood-allow-toggles.png`、`screens/05-mood-disabled2.png`、`screens/05-mood-reenabled3.png`、`screens/05-mood-persisted-after-relaunch.png`、`ui/05-mood-initial.xml`、`ui/05-mood-picked-sunny.xml`、`ui/05-mood-sheet.xml`、`logs/05-db-mood-final.txt`、`logs/05-mood-retry.log` | 详见 Q.4.1；AI 天气保持“未记录”是正确行为（宿主无生活引擎/推断器） |
| S06 | CR-12 便利贴：显式前缀 → 收件箱 → banner → 目标板（可选） | **SKIPPED** | — | EMUI 上 `adb shell cmd clipboard` 无实现（“No shell command implementation”），`adb shell input text` 不支持中文，无法输入显式前缀；**未伪造候选/便利贴**，不写通过 |
| S07 | 群聊创建 + D3 窄屏群头部（#221 After） | **PASS** | `screens/07-d3-group-header-after.png`、`screens/07-d3-group-more-menu.png`、`ui/07-d3-group-header-after.xml`、`logs/07-08-group-d3-d2.log` | 标题单行省略（`QA-Final-Acceptance-Group…`）、`已连接` 横排、内联 `群工具`/`更多`；`更多` 菜单 4 项（定时消息/置顶消息/添加成员/群语音房） |
| S08 | D2：发送后自动跟到最新消息（#221 After） | **FAIL（复现）** | `screens/08-d2-history-before-send2.png`、`screens/08-d2-after-send-visible2.png`、`screens/08-d2-after-send9-no-scroll.png`、`ui/08-d2-history-before-send2.xml`、`ui/08-d2-after-send9-no-scroll.xml`、`logs/08-d2-strong.log`、`logs/08-d2-defect-note.txt`、`logs/08-db-messages-strong.txt` | 翻到历史后发送 `Hello-final-8/9`：DB `messages` n=9 已落库，但 1.2s/3s/6s 视口仍停留历史（可见 1–4/2–5），新消息不可见；重进会话才显示 7–9。详见 Q.3 |
| S09 | 群工具 → 群投票：创建 → 投票 → 计数（可选） | **SKIPPED** | — | 时间原因未执行；不写通过 |
| S10 | 朋友圈：发布文字动态 → 验证 → 删除 | **PASS**（脚本重试 1 次） | `screens/10-moments-published2.png`、`screens/10-moments-deleted2.png`、`logs/10-db-moments-after-publish2.txt`、`logs/10-db-moments-after-delete2.txt`、`logs/10-moments-retry.log` | 发布 1 行（visibility=friends）→ UI 卡片可见 → 删除确认 → DB 0 行；删除确认截图未提交（体积裁剪） |
| S11 | 世界 3D 街区（WebView）首帧 + 我的别墅本机保存 | **PASS/CHECK（首帧）** | `screens/11-street3d-rendered.png`、`logs/11-world3d.log`、`logs/11-gfxinfo-street3d.txt` | WebView 首帧渲染成功、无 `loadFailed/crashed/unsupported` 面板、可返回；**30fps 预算/寻路/宿主权威移动/2–5Hz 同步/拜访/门锁未验**；别墅“保存到本机”未完成（时间原因，未写通过） |
| S12 | 应用锁：设置 PIN → 退后台 → 上锁 → 解锁 → 关闭 | **PASS** | `screens/12-applock-enabled.png`、`screens/12-lock-screen.png`、`screens/12-unlocked.png`、`screens/12-applock-disabled.png`、`ui/12-lock-screen.xml`、`logs/12-applock-retry.log` | HOME 后重开必上锁（`解锁鲸言鲸语`）→ 合成 PIN 解锁 → 关闭；锁屏截图不含 PIN；通知正文隐藏仍未验 |
| S13 | CR-03：报告列表 → 详情 → 生成分享图 → Android 保存器落盘 PNG（fixture 数据） | **PASS（fixture）+ 缺陷 D-NEW-1** | `screens/13-report-list-refreshed.png`、`screens/13-report-annual-detail.png`、`screens/13-share-sheet.png`、`screens/13-share-save-picker-crop.png`、`screens/13-share-saved.png`、`artifacts/13-share-annual.png`、`ui/13-share-sheet.xml`、`ui/13-share-saved.xml`、`logs/13-db-seed.txt`、`logs/13-db-reports-seeded.txt`、`logs/13-share-verify.txt`、`logs/13-cr03-reports.log` | 真实宿主 HTTP GET 2 行 fixture → 详情 → 分享图预览 → 系统保存器落盘有效 PNG（1080×2010、SHA-256 `54FA9147…`、水印人工目检清晰）；**落盘名 `鲸言鲸语-分享图.png.json.png`（D-NEW-1，未修复）**；详见 Q.4.2 |
| S14 | 设置 → AI 运行配置读取（未绑定/未初始化人格） | **PASS** | `screens/14-ai-config-read2.png` | 如实显示「未绑定」「该 AI 尚未初始化人格。」「人格卡读取失败或响应无法验证」；无乐观“可用”文案；不等于模型可用 |
| S15 | 插件中心 / 私有市场空态 | **PASS** | `screens/15-plugin-center-empty.png`、`screens/15-plugin-market-empty.png` | 空态「还没有安装插件。」/「市场还是空的。」；入口不崩；**插件 WebView 运行未验** |
| S16 | 手机本机模型页（许可/权重状态只读） | **PASS** | `screens/16-local-model.png` | 「当前：远程 API」「尚未下载模型权重。」、Qwen2.5 0.5B 信息、许可与来源；**未点下载/未推理** |
| S17 | 断链离线（`adb reverse --remove`）→ 进程重启 → 恢复在线 | **PASS/CHECK** | `screens/17-offline-state.png`、`screens/17-relaunch-offline.png`、`screens/17-online-restored.png`、`ui/17-offline-state.xml`、`logs/17-reverse-state.txt`、`logs/17-offline-persistence.log` | 断链后刷新无伪造成功；重启后保持登录态/shell；恢复 reverse 后回在线；未观察到强“离线”横幅（以实际 UI 为准）；**这是 USB reverse 断链，不是移动网络/Tailnet** |
| S18 | 性能与稳定性（gfxinfo/meminfo/crash/ANR） | 已完成（描述性） | `logs/18-gfxinfo.txt`、`logs/18-meminfo.txt`、`logs/18-process.txt`、`logs/18-logcat-crash.txt`、`logs/18-19-perf-silence.log` | 见 Q.6；crash buffer 的 FATAL 均为 uiautomator 工具进程，无本 App 崩溃；ANR 0；进程存活 |
| S19 | 静音终检与证据封口 | **PASS** | `logs/audio-pre.txt`、`logs/audio-post.txt`、`logs/audio-pre-summary.txt`、`logs/media-session-pre.txt`、`logs/media-session-post.txt`、`logs/zen-pre.txt`、`logs/zen-post.txt`、`logs/logcat-audio-grep.txt`、`logs/19-silence-verify.txt`、`logs/19-reverse-final.txt` | 见 Q.5；邀请码/凭据泄漏扫描 CLEAN |

### Q.3 D1 / D2 / D3 真机 After（#221 闭环）

> Before 侧全部为**真机截图**（#219 构建的全量安装包，历史证据，见 `apps/client_flutter/evidence/device-fixes/README.md` §3）；
> After 侧为**本最终 APK 的真机截图**，不是 headless/模拟器渲染。`apps/client_flutter/evidence/device-fixes/after/` 下的
> headless Before/After 只在 #221 工单内有效，不作为本节对照。

| 缺陷 | Before（真机证据，仓库既有） | After（本次真机证据） | 结论 | 备注 |
|---|---|---|---|---|
| D1 首个会话「动态」误显“当前未连接宿主” | [`device-before-d1-moments.png`](../apps/client_flutter/evidence/device-fixes/before/device-before-d1-moments.png) | [`02-d1-moments-after.png`](../apps/client_flutter/evidence/device-acceptance-final/screens/02-d1-moments-after.png)、[`02-d1-moments-after-refresh.png`](../apps/client_flutter/evidence/device-acceptance-final/screens/02-d1-moments-after-refresh.png) | **PASS（已修复）** | 正常空态「还没有动态」，刷新无错误；注册后不重启 App 立即验证 |
| D2 发送后列表不跟随到最新消息 | [`device-before-d2-third-sent.png`](../apps/client_flutter/evidence/device-fixes/before/device-before-d2-third-sent.png) | [`08-d2-history-before-send2.png`](../apps/client_flutter/evidence/device-acceptance-final/screens/08-d2-history-before-send2.png)、[`08-d2-after-send-visible2.png`](../apps/client_flutter/evidence/device-acceptance-final/screens/08-d2-after-send-visible2.png)、[`08-d2-after-send9-no-scroll.png`](../apps/client_flutter/evidence/device-acceptance-final/screens/08-d2-after-send9-no-scroll.png) | **FAIL（复现，未修复）** | 翻到历史后发送 `Hello-final-8/9`：DB `messages` n=9（`max_seq=9`）已落库，但 1.2s/3s/6s 视口仍停在历史（可见 1–4 或 2–5），新消息不可见；重新进入会话才显示 7–9。缺陷证据 `logs/08-d2-defect-note.txt`、`logs/08-d2-strong.log`、`logs/08-db-messages-strong.txt` |
| D3 窄屏群聊头部换行/竖排 | [`device-before-d3-group-header.png`](../apps/client_flutter/evidence/device-fixes/before/device-before-d3-group-header.png) | [`07-d3-group-header-after.png`](../apps/client_flutter/evidence/device-acceptance-final/screens/07-d3-group-header-after.png)、[`07-d3-group-more-menu.png`](../apps/client_flutter/evidence/device-acceptance-final/screens/07-d3-group-more-menu.png) | **PASS（已修复）** | 392 逻辑宽触发 compact：标题单行省略、`已连接` 横排、内联只留 `群工具`/`更多`（4 项菜单） |

- **D2 结论**：`#221` 的 D2 修复在最终版“翻历史→发送新消息”场景下**仍不完整**；本票只记录、不修改产品代码。该缺陷不写进任何 AC 状态，也不能用“输入框清空/消息落库”替代滚动判据。
- **D1/D3 结论**：真机 After 与 #221 修复目标一致；D1 的触发链路（注册中系统通知授权导致短暂后台）未在本次重现，按“首会话正常态”如实记录。

### Q.4 CR-04 / CR-03 / CR-12 真机路径

> 本节只写这三条 CR 在 Android 真机上实际走通/未走通的**子项**，不据此升级 CR 状态。CR-04/CR-03 依赖 PR #223 合并后的最终树；
> CR-12 依赖 S04 的 canonical 会话与中文输入条件。

#### Q.4.1 CR-04 情绪天气（S04 + S05）：PASS

- **会话前提**：设置 → `我的 AI` → `刷新授权状态` → `授权主人私聊`（确认弹窗）→ `打开私聊`。canonical 本人↔本人 AI 1:1 是情绪天气条唯一渲染位置；
  设置页另一个「私聊我的 AI」（Android 私有直连）**不是**本卡片位置；群聊/好友私聊不渲染。
- **真机步骤与结果**（全部 PASS）：

| 步骤 | 实际 |
|---|---|
| 打开 canonical 私聊 | 头部下方出现情绪天气条 `你：未记录 · AhJing：未记录`（另见 04-direct-chat-open） |
| 点条打开面板 | 标题 `情绪天气`、说明「只在你与自己 AI 的私聊里显示；今日天气由你手选。」、chips 晴/多云/雨/暴雨/雪/风 |
| 点 `晴` | 回执 `已保存今天你的天气。`，面板显示 `已记录今天：晴`；关闭面板后条变为 `你：晴 · AhJing：未记录` |
| 打开 `允许推断` / `允许关怀` | 回执 `设置已保存。`，两开关为开 |
| 关闭 `启用` | 条显示 `情绪天气已关闭`（开启）；再次打开后恢复摘要 |
| 重启 App 后 | 条仍为 `你：晴 · AhJing：未记录`（宿主持久化经重启读回） |

- **宿主只读核对**（`logs/05-db-mood-final.txt` / `logs/19-db-final-summary.txt`）：
  `mood_settings`：`enabled=1`、`allow_inferred=1`、`allow_care=1`；`mood_entries`：`subject=owner`、`weather=sunny`、`source=manual`、`day_key=2026-12-02`。
- **`AI 天气未记录是正确行为`**：默认宿主没有生活引擎/情绪推断器，`recordAiMood` 只允许可信内部写入，真机不应出现任何伪造 AI 天气。
  本项只验证“客户端卡片读取/手选/三开关 + 宿主持久化”，**不验证**聊天/生活情绪推断、AI 天气生成、关怀生产触发与真实发消息（均未实现）；
  跨设备常驻卡片未验。

#### Q.4.2 CR-03 关系周报/年报（S13）：PASS（fixture 数据）

- **数据来源披露（必读）**：默认宿主 `ReportsService generationEnabled=false`、`ReportsModule enableTimer=false`，`bin/server.dart` 也没有生成入口/路由，
  **生产装配的宿主不会自己产生任何报告行**。本次按 Lead 批准的 **G5**，由验收执行者向 `host-data/host.sqlite` 的 `creative_reports` 写入 2 行
  **测试夹具（fixture）**：`annual / 2026` 与 `weekly / 2026-11-30`，`status=generated`，`report_json` 为合成 JSON（共同话题「雨天通勤/夜宵」、
  完成约定 3、打卡 21 天、关键词「雨/夜/陪伴」、里程碑 2 条等）；`letter` 内容明确标注“验收夹具，不是模型生成”。
  写入脚本 `scripts/seed-reports.js` 留在 ticket 本地、**不入库**；记录见 `logs/13-db-seed.txt`、`logs/13-db-reports-seeded.txt`。
- **真机链路（PASS）**：真实宿主 HTTP GET 列表 → 展开「年报 · 2026」详情（窗口/完成约定/打卡天数/共同话题/关键词/里程碑/最热闹的一天/来源范围/信）
  →「生成分享图」→ 分享图预览（水印 `由鲸言鲸语生成 · 仅统计已授权范围`）→「保存 PNG」→ Android 系统保存器 `ACTION_CREATE_DOCUMENT`（image/png）
  → App 状态 `已保存：鲸言鲸语-分享图.png.json.png`。
- **落盘校验**：`artifacts/13-share-annual.png`，172,406 B；PNG 签名 `89 50 4E 47 0D 0A 1A 0A`；IHDR **1080×2010**；
  SHA-256 `54FA9147E949C879A2E60ED2EBD5A5107BDE32AFFD91A21084CF080888FFC9DB`；水印**人工目检**清晰可读。
- **新缺陷 D-NEW-1（未修复）**：App 建议名 `鲸言鲸语-分享图.png` 被原生层 `sanitizeBackupName()` 无条件追加 `.json`，
  系统保存器再按 `image/png` 追加 `.png`，最终落盘 `鲸言鲸语-分享图.png.json.png`；内容仍是有效 PNG。
  根因（只读定位）：`apps/client_flutter/android/app/src/main/kotlin/com/jingyu/client_flutter/MainActivity.kt:508-514`。
  证据：`screens/13-share-save-picker-crop.png`（系统保存器文件名栏）、`screens/13-share-saved.png`（App 回显）、`logs/13-share-verify.txt`。
- **限制**：未验系统分享 Intent/朋友圈图片上传（本端不提供，面板文案已明确“保存后由你自行分享”）；未验按期生成（周日 21:30/年度）、
  真实活动生产者、逐用户时区/真实预算、生成后授权复核；fixture 数据不代表真实生成质量。

#### Q.4.3 CR-12 便利贴（S06）：SKIPPED

- **未执行原因**：`adb shell cmd clipboard` 在 EMUI 上返回 “No shell command implementation”，`adb shell input text` 不支持中文，
  无法输入显式前缀（`记得…`/`待办…`/`别忘了…`）；按验收计划 S06 标记 **SKIPPED**。
- **未做**：未生成候选、未确认便利贴、未写 `sticky_notes` 数据；**未手写 DB 伪造**，也不把 headless 证据挪用为真机证据。
- **仍缺**：模型自然语言抽取（未实现）、系统通知/后台调度、升级崩溃注入与 Android 真机路径；本轮不改变 CR-12 的「部分」状态与原有缺口表述。

### Q.5 静音与无音频证明

> 硬约束：**全程不播放任何声音**。本节只写可证明的事实，不写“物理可听性已验证”。

| 检查项 | 验收前 | 验收后 | 证据 |
|---|---|---|---|
| Ringer mode（internal/external） | `SILENT` / `SILENT` | `SILENT` / `SILENT` | `logs/audio-pre.txt`、`logs/audio-post.txt` |
| 免打扰 / zen | `ZEN_MODE_NO_INTERRUPTIONS` | `ZEN_MODE_NO_INTERRUPTIONS` | `logs/zen-pre.txt`、`logs/zen-post.txt` |
| 可静音流 SYSTEM/RING/MUSIC/ALARM/NOTIFICATION/SYSTEM_ENFORCED/DTMF | 均 `Muted: true` + `streamVolume: 0` | 均 `Muted: true` + `streamVolume: 0` | `logs/audio-pre-summary.txt`、`logs/19-silence-verify.txt` |
| `dumpsys media_session` | 0 个会话 | 0 个会话 | `logs/media-session-pre.txt`、`logs/media-session-post.txt` |
| logcat 播放相关（AudioTrack/MediaPlayer/playback） | — | 无本 App 播放事件（grep 结果为空文件） | `logs/logcat-audio-grep.txt` |
| 播放动作 | 全程未点击朗读/试听/播放/语音/录音/通话/群语音房；未按音量键；未改 DND/zen | 同左 | 执行记录（Q.9） |

- **平台钳制（如实记录，不掩盖）**：`STREAM_VOICE_CALL`（min 1）、`STREAM_BLUETOOTH_SCO`（min 1）、`STREAM_TTS`（min 1）、
  `STREAM_ULTRASOUND` 在 HUAWEI/EMUI 上无法用 shell 置 0；本验收路径**不触达**通话/TTS/蓝牙 SCO/超声，且 DND 会拦截来电铃声；
  因此**不写“所有音频流已静音”**。
- **未验证物理可听性**：按要求不播放声音，无法也不应验证“能不能听到”；本节只证明“未播放 + 可静音流为 0 + 无媒体会话 + Ringer SILENT + DND”。
- **音频类判据不升级**：AC-11/AC-13/AC-21 与 CR-07 真实播放不在本次范围（默认宿主也未配置真实 TTS/ASR 厂商），静音不能反证其通过。

### Q.6 性能与稳定性（描述性）

| 项 | 实测（原始值） | 证据 |
|---|---|---|
| `dumpsys gfxinfo com.jingyu.client_flutter`（reset 后一轮切页/刷新） | `Total frames rendered` 10；`Janky frames` 0（0.00%）；50th 7ms（样本很小） | `logs/18-gfxinfo.txt` |
| `dumpsys meminfo com.jingyu.client_flutter` | `TOTAL PSS` 341,603 KB；`TOTAL RSS` 480,420 KB；`TOTAL SWAP PSS` 224 KB | `logs/18-meminfo.txt` |
| crash buffer | 155 行；4 个 FATAL **全部为 `com.android.commands.uiautomator` dump 工具进程**（UiAutomationService 重复注册，由高频 dump 触发）；**无 `com.jingyu.client_flutter` 崩溃** | `logs/18-logcat-crash.txt` |
| ANR | `ANR in com.jingyu.client_flutter` 0 命中 | `logs/18-process.txt`、`logs/18-19-perf-silence.log` |
| 进程存活 | 存活（pid 5748） | `logs/18-process.txt` |
| 3D WebView 帧率 | 未测（仅首帧渲染成功） | `logs/11-gfxinfo-street3d.txt`（仅描述） |

- **不设通过阈值**：项目未定义性能预算，本节只记录原始数字与“无本 App 崩溃/无 ANR”的事实，不计算得分、不与前票基线做通过性对比。
  前票（`device-install-test-0c757828060d`）记录 PSS 343,681 KB、220 帧 23 jank 10.45%，仅作背景参考，不写入对比结论。

### Q.7 对 §B / §C / §D 的更新（最小）

> 下列行只补入**真机能够证明的 PASS 子项**并收窄缺口；**状态列全部不变**。“通过（限定）2 条”沿用 §P.6 的汇总口径；
> §B 状态列原词分别为 AC-02「通过（当前宿主/HTTP 判据）」、AC-31「通过（从零宿主初始化子集）」，本节不修改这两处措辞。
> §B/§C 原文在同一交付分支中同步修改（见该分支的文档/行更新提交），本节只列改动要点。CR-12 因 S06 SKIPPED **不追加证据**、不改缺口。

| 行 | 状态（不变） | 补入“当前证据/参考”的措辞 | “剩余缺口”调整 |
|---|---|---|---|
| AC-02 | 通过（当前宿主/HTTP 判据） | `§Q 真机旁证：客户端完成邀请码注册、通知权限与形象步骤进入 shell（S01；首个脚本尝试失败但未创建账号/未消耗邀请码）` | 不改 |
| AC-31 | 通过（从零宿主初始化子集） | `§Q 真机旁证：宿主由 tool/init_host.ps1 从零初始化、客户端经 adb reverse 回环连上（非 tailnet，S01）` | 不改 |
| AC-22 | 部分 | `§Q 真机：HUAWEI <redacted-device> 上 3D 街区 WebView 首帧可加载、可返回，未出现 loadFailed/crashed/unsupported（S11）；gfxinfo 原始值见 §Q.6` | 改为：`实体机 WebView 首帧已验证，但 30fps 预算、宿主权威移动、2–5Hz 同步/插值、门锁/超时日志仍未验；好友小院/拜访主链未实现；别墅本机保存未完成` |
| AC-29 | 部分 | `§Q 真机：ACTION_CREATE_DOCUMENT 保存 PNG 成功（与备份保存共用的原生保存桥；文件校验见 §Q.4.2；保存文件名缺陷 D-NEW-1 见 §Q.4.2）` | 改为：`隐私仪表盘、完整账号导出/持久导入、删除回执/轮转清除仍未闭环；备份 JSON 保存路径未验；PNG 保存子项成立但文件名缺陷未修复` |
| AC-30 | 部分 | `§Q 真机：PIN 应用锁启用/退后台必上锁/PIN 解锁/关闭（<redacted-device>，S12）` | 改为：`锁屏消息正文隐藏仍无真实通知消费者；生物识别与系统通知点击定位未验` |
| CR-03 | 部分 | `§Q 真机：报告详情→生成分享图→系统保存器落盘带水印 PNG（fixture 行，明确披露；保存文件名缺陷 D-NEW-1 未修复）；默认宿主生成仍关闭` | 改为：`获批活动生产者、逐用户时区/真实预算、按期生成、生成后授权复核未接；分享图只在 fixture 下真机验证` |
| CR-04 | 部分 | `§Q 真机：Android canonical 1:1 头部天气卡片读取、手选天气、三开关，宿主 mood_settings/mood_entries 持久化并经重启读回（S04/S05）` | 改为：`无聊天/生活情绪推断器与 AI 天气、关怀生产触发/文案/真实发消息；跨设备同步未验` |

- **§D 汇总新增一条**：
  `2026-12-02 §Q 完整版真机验收：D1 PASS / D2 FAIL（复现，未修复）/ D3 PASS 见 §Q.3；CR-04 PASS、CR-03 PASS（fixture，含未修复缺陷 D-NEW-1）、CR-12 SKIPPED 见 §Q.4；AC-22/AC-29/AC-30 与 AC-02/AC-31 旁证见 §Q.7；状态不变——通过（限定）仍 2 条（AC-02、AC-31），其余部分/未实现不关闭，AC-27 保持部分。`
- **§D「产品级阻断项」补一句**：
  `§Q 为单设备（HUAWEI <redacted-device>/Android 12）真机证据，不等于设备间/真实厂商/多设备/生产网络 验收；S08 D2 在最终版“翻历史后发送”场景仍复现、D-NEW-1 分享图文件名缺陷（`.json` 后缀）均未修复；CR-03 报告行为 fixture 数据（§Q.4.2 披露），按期生成仍未验。`

### Q.8 限制与未覆盖

以下不因本节被视为通过：

1. **单设备**：只有 HUAWEI <redacted-device> / Android 12 一台设备；跨设备 E2E、多设备、第 3 设备真机踢线未做。
2. **连接拓扑**：`adb reverse` 回环，不是真实 tailnet/HTTPS/Tailscale；AC-31 的真实 tailnet 部署仍缺。
3. **音频类**：真实 TTS/ASR 厂商、朗读/语音消息播放、1:1 通话、群语音房、语音工作台、电台真实音频/离线收听；AEC/打断/字幕/相机；
   按静音约束不触达，且默认宿主未配置语音厂商。AC-11/AC-13/AC-21、CR-07 真实播放不升级。
4. **真实模型/Provider**：默认宿主无真实聊天模型/付费 provider 配置；S14 只读配置页显示未绑定/未初始化人格，不证明模型可用、计费、降级；AC-10/AC-33/AC-35、CR-05 Narrator 不升级。
5. **CR-03 按期生成**：`generationEnabled=false`、`enableTimer=false`、无生成路由；只验 fixture 数据下的客户端读取/渲染/保存 PNG，
   未验周日 21:30/年度生成、真实活动生产者、逐用户时区/预算、生成后授权复核；另含未修复缺陷 D-NEW-1（保存文件名 `.json` 后缀）。
6. **CR-04 推断/关怀**：无聊天/生活情绪推断器与 AI 天气、关怀生产触发/文案/真实发消息；只验手选/开关/宿主持久化/客户端卡片；跨设备卡片未验。
7. **CR-12**：S06 SKIPPED（无中文输入通道）；模型自然语言抽取（未实现）、系统通知/后台调度、升级崩溃注入 未验。
8. **AC-12 生图主链**：已实现；CR-09 仅是审批/转赠状态机（`generationVerified=false`），本轮未点生成，不得合并。
9. **其它未交付/未验**：CR-01/05/08/09/10/11 客户端主路径；图片/文件/相册上传与附件进 AI 上下文；闪照真实设备间；备份导出/导入/加密备份演练；
   隐私仪表盘/删除回执；Live2D/VRM 真机渲染与热切换、卡通化身换装；系统通知内容与点击定位、锁屏正文隐藏；
   插件 WebView 运行（无插件包，未安装）；本机模型下载/推理；开机自启/保活。
10. **测试夹具**：CR-03 报告行为 fixture（Q.4.2 披露）；其它 CR 不允许用 SQL 伪造（mood/sticky/grant/account 均走真实 UI + 宿主回执）。
11. **静音声明边界**：只证明“未播放 + 可静音流为 0 + Ringer SILENT + DND + 无媒体会话”，未验证物理可听性，也不等于“所有音频流已静音”（平台钳制见 Q.5）。
12. **矩阵状态**：本节**不改变 AC-27 的部分结论**，不把任何“部分”写成“通过”；AC-12 已实现但证据部分；AC-02/AC-31 保持通过（限定）。
13. **未修复缺陷（本阶段）**：S08 D2（翻历史后发送不回到最新端）、D-NEW-1（分享图保存文件名追加 `.json`）、D-NEW-2（用量对账缺省无 reconcile，见下）；均只记录、未改产品代码。
14. **D-NEW-2（未修复）**：真实模型调用失败后 `usage_ledger` 的 `source_usage_unknown=1` 行会让 `UsageMeter` 安全阻塞后续 owner-AI 调用（`FailureCode.unavailable`，`Provider usage requires settlement or reconciliation`）；默认宿主没有结算/对账路由，一次失败可能持续阻塞聊天，直到人工结算。
15. **上游渠道不稳定**：`api.hcnsec.cn` 的 `auto` 组会返回 HTTP 500 `No available channel for model sensenova-6.8-flash-lite under group auto`（另一次 HTTP 200 `step-5-preview`），属厂商/中转侧；它会触发 D-NEW-2，不当作客户端缺陷，但会阻塞真实链路验收。
16. **平台范围已收敛**：客户端仅 Android；Windows 仅作为宿主。历史桌面客户端缺口全部 superseded，不再执行，也不作为产品阻断项。
17. **Q.10 补测的静音边界**：19:20–19:55 补测期间宿主于 19:26:59 重启、`adb reverse` 一度丢失并于 19:27 恢复；手机保持 SILENT、无媒体会话、未播放任何声音；观察到 `zen_mode` 由 2 被外部改为 1（执行者未改 DND/音量），该外部变化不计入静音证据。

### Q.9 证据与复核方式

- **证据目录**：`apps/client_flutter/evidence/device-acceptance-final/`（仓库提交选定子集，99 个文件）：`README.md`、`screens/`（真机截图，1176×2400 PNG）、
  `ui/`（关键页 `uiautomator` dump）、`logs/`（静音/DB/gfxinfo/meminfo/logcat/应用日志/SHA-256 清单）、`artifacts/13-share-annual.png`（设备落盘后拉回的分享图）。
  清单：`logs/sha256-list.txt`（格式 `字节数<TAB>SHA-256<TAB>相对路径`，覆盖本目录除清单自身外的文件）。
- **采集身份**：`device-runner` 于 2026-12-02 17:11–18:26 在最终 APK（SHA-256 `90E6C7E0…FC0916`）上采集；ticket 本地保留全量证据 245 项
  （`logs/sha256-all.txt`）；仓库内为选定子集，未提交文件（如全量 `18-logcat-full.txt`、系统保存器原图、部分中间态截图）只在 ticket 本地。
- **关键 dump**：`ui/02-d1-moments-after.xml`、`ui/05-mood-sheet.xml`、`ui/07-d3-group-header-after.xml`、`ui/08-d2-history-before-send2.xml`、
  `ui/12-lock-screen.xml`、`ui/13-share-sheet.xml`；宿主侧只读查询输出 `logs/05-db-mood-final.txt`、`logs/19-db-final-summary.txt`、`logs/13-db-seed.txt`。
- **隐私脱敏**（仅四处，未改变结论）：`logs/00-preflight.txt` 的设备序列号/本机路径替换为占位符；`logs/19-db-final-summary.txt` 移除含主机名/设备名的 `device` 段、
  管理员账号 ID 替换为占位符；`logs/01-db-accounts.txt`、`logs/03-db-accounts-retry.txt`、`logs/03-s04-ai-account.log`、`logs/17-offline-persistence.log` 的 `device_name`（非 <redacted-device>）与管理员账号 ID 替换为占位符；`screens/13-share-save-picker-crop.png` 仅保留系统保存器底部文件名栏（整屏会显示设备下载目录中其它 App 文件）。
  邀请码/口令/设备序列号扫描：**CLEAN**；S01 表单页（含邀请码）未纳入证据。
- **失败复跑**：D2 已按“翻历史→发送”精确复现两次（Hello-final-8/9），失败态截图与 `08-d2-defect-note.txt` 保留；复跑需相同 APK SHA-256、
  相同 tree 与相同宿主 fixture（CR-03），否则结果不可直接比较。EMUI 系统保存器的按钮文案/默认目录以当次 dump 为准（Q.4.2 按实际记录）。
- **可复核性**：截图与 dump 同名可追溯，`logs/sha256-list.txt` 可逐个文件复核；不提供可重放脚本，但采集 APK/revision/时间/设备与失败复现步骤均已写明。
- **补测证据（§Q.10）**：`provider-verify/`（25 个文件 + 独立清单 `sha256-provider-verify.txt`）；主清单 `logs/sha256-list.txt` 仍只覆盖主证据，两者分开核对。

### Q.10 真实文字/语音 API 静音补测（fresh，2026-12-02 19:20–19:55）

> **补测目的与授权**：回答需求方「之前给过文字和语音 API，为什么没测、能否不发声补测」。本轮只做**静音可验证**的子集；
> 未改产品代码，只在 ticket 本地隔离宿主 `host-data` 做一次性测试配置（provider/binding/budget/persona/voice-vendor），
> 密钥只经环境变量注入，未写入仓库、未出现在证据里。补测期间宿主于 **19:26:59 重启**（`Voice runtime registered (provider: doubao)`），
> `adb reverse tcp:18981` 一度丢失并于 **19:27 恢复**；手机保持 SILENT、`media_session` 0 会话，未播放任何声音。
> **静音边界**：期间观察到 `zen_mode` 由 2 被**外部**改为 1（device-runner 未改 DND/音量），该外部变化不计入静音证据；
> 静音结论仍以主验收 Q.5 的可静音流/媒体会话/SILENT 证据为准。
>
> **结论先行：** 文字真实 provider 链路**宿主侧 PASS**（`completed`、`source=s2`、136 tokens），且该真实回复在**真机 canonical 聊天可见**（seq3，与 DB 一致）；
> 设备触发的第二次及后续 S2 发送 **FAIL**（上游渠道抖动 + 用量对账保护，记录为 **D-NEW-2**）；豆包 TTS/ASR **宿主侧静音 PASS**
> （TTS 96,516 B/3,013 ms、ASR 文本匹配）。**不升级任何 AC/CR 状态**。

#### Q.10.1 为什么上一轮 §Q 没有测真实 API

- 主验收（§Q）按**默认宿主装配**在全新隔离数据目录运行；默认装配不含真实模型 Provider、也不含豆包 TTS/ASR 配置。
- 需求方此前确实给过文字 API（`https://api.hcnsec.cn/v1`，model `auto`）与豆包语音 key，但上一轮**未接入**隔离宿主；
  §Q 当时按计划把“真实模型/真实厂商”列为未覆盖，这与设备路径无关，不是设备问题。
- 语音此前只标“未测”，原因是验收**禁止播放声音**；但 TTS 合成与 ASR 转写可以**只在宿主/厂商链路完成、不播放**，本轮据此补测。

#### Q.10.2 文字 API（真实模型）

| 项 | 值（ticket 本地临时配置） |
|---|---|
| Provider | `base_url=https://api.hcnsec.cn/v1`，model `auto`，capability `chat` + `chatFast` |
| 绑定 | `/ai-profiles/…/bindings/chat`、`/bindings/chatFast`（均 ok） |
| 预算（临时） | `b2DeepChat=300000`、`b1FastBrain=50000`、`chat=300000`、`chatFast=50000` |
| 人格/社交 | `POST /persona/initialize`（p0/p1/p2），社交等级 L0；canonical 1:1 grant 沿用主验收建立的授权 |

| 路径 | 结果 |
|---|---|
| 宿主侧真实 S2 调用（复杂中文） | **PASS**：`owner_reply_status=completed`、`reply_source=s2`、`recorded_tokens=136`（input 76 / output 60）、`sync_message_count=3`；回复文本：`你好，我是AhJing，一个温柔安静的AI助手，很高兴在这里陪你聊聊天。` |
| 真机可见性 | **PASS（真实模型回复在真机聊天可见）**：该回复出现在 canonical 私聊 seq3，与宿主 DB 一致（`device-text-before-send.png` / `.xml`） |
| 设备触发发送 #1（19:31:26，ASCII 简单句 `Hello-from-device-real-model-1`） | **FAIL**：`owner_reply_attempts` 为 `failed/modelUnavailable`；设备只出现 S1 filler `嗯……`（DB seq5），无 S2 回复；客户端出现红色横幅 `TimeoutException after 0:00:15.000000: Future not completed`（`device-text-reply.png` 已截到），随后自动消失 |
| 设备触发发送 #2（19:36:52，复杂英文句） | **FAIL**：`owner_reply_attempts` 为 `failed/unavailable`；`usage_ledger` 无该请求的 S2 token 行；最终 UI 只有 filler `嗯……`，无真实中文回复（`device-text-s2-reply.png` / `.xml`） |
| 上游直连复核 | 一次 `POST https://api.hcnsec.cn/v1/chat/completions`（model auto）返回 **HTTP 200**（`model=step-5-preview`，中文自我介绍）；另一次返回 **HTTP 500** `No available channel for model sensenova-6.8-flash-lite under group auto` → **上游通道/路由模型可用性波动** |

**D-NEW-2（新产品风险，未修复）**：设备侧第一次失败留下 `usage_ledger` 的 `source_usage_unknown=1` 行（chatFast/chat 各一条）。
之后 `UsageMeter` 对未知用量**安全阻塞**：后续 owner-AI 调用返回 `FailureCode.unavailable`（`Provider usage requires settlement or reconciliation`），
而默认宿主**没有暴露结算/对账路由**；因此**一次厂商调用失败会让聊天持续不可用，直到人工结算**。同时失败前 S1 衬垫 `嗯……` 已发出，
界面表现为“只收到衬垫、随后可能显示超时错误”。这是真机 + 真实厂商场景下的产品风险，本票只记录、不修改产品代码。

**结论口径**：不写“真机真实模型回复已通过”——设备触发的两次发送均失败；但宿主侧 `completed` + 136 tokens + 真机 seq3 可见，
证明**真实 provider 链路与客户端渲染链路可用**，失败原因是上游渠道抖动与用量对账保护（D-NEW-2）。

#### Q.10.3 语音 API（豆包 TTS/ASR，静音）

- 配置：ticket 本地 `host-data/voice-vendor.json`（provider=doubao，speaker=`zh_female_gaolengyujie_uranus_bigtts`，
  `tts=seed-tts-2.0`，`asr=volc.seedasr.sauc.duration`）；密钥仅经 `JINGYU_VOICE_API_KEY` 环境变量注入，未写入仓库/证据。
- **静音冒烟**（`apps/host/tool/voice_smoke.dart --data-dir <ticket>/host-data`，只在内存合成/识别，不播放、不落音频）：
  `TTS audioBytes=96,516`、`wav=true`、`durationMs=3,013`、SHA-256 `75c4076e…4c2fee`、`mimeType=audio/wav`；
  `ASR ok=true`，转写 `你好，我是精言精语的测试语音。`，`matched=true`，进程 exit 0。
- **结论：PASS（宿主侧真实豆包 TTS 合成 + ASR 识别，静音）**；**未验证**真机音频输出/路由、AEC、试听/朗读播放（按需求全程禁音）。
- 客户端「音色工作台」页面可见（`device-voice-settings.png`），但**未显示 per-AI voice 绑定已配置**、未进入 per-AI 工作台、未点「朗读」「试听」。

#### Q.10.4 静音与安全

- 全程未播放任何声音：未点朗读/试听/播放/语音/录音，未按音量键；宿主侧冒烟只在内存处理字节，**未写音频到仓库**。
- 能力密钥只经环境变量注入进程；`text-provider-config.txt` 与 `voice-vendor-config-redacted.txt` 中 key 均为 `<redacted>`，证据中无密钥。
- 补测期间宿主重启一次（19:26:59），`adb reverse` 恢复后继续；手机保持 SILENT、`media_session` 0 会话；见 Q.10 引言的外部 `zen_mode` 变化说明。

#### Q.10.5 对矩阵的影响

- **不升级任何 AC/CR 状态**：AC-10 / AC-11 / AC-33 / AC-35 仍为「部分」，仅在「当前证据/参考」列补入本节指针；
  AC-13 不变（通话/音频输出/AEC 仍未验）。
- **D-NEW-2**（用量对账缺省无 reconcile 路由 + 上游渠道抖动会阻塞后续对话）作为未修复产品风险记录；不据此关闭任何判据。
- **平台范围**：客户端仅 Android；Windows 仅作为宿主。历史桌面客户端缺口全部 superseded，不再作为产品阻断项；本轮补测也未新增其他客户端平台判据。
- 证据：`provider-verify/`（25 个文件 + 独立清单 `sha256-provider-verify.txt`），README 见
  [`provider-verify/README.md`](../apps/client_flutter/evidence/device-acceptance-final/provider-verify/README.md)。

---

## R. 全矩阵非真机复核（fresh，2026-12-04，ticket `matrix-closeout-f680c8cb2bcc`）

> **本节为最终复核记录（2026-12-04）**：P/Node 基线数字在 `99b3781` 实测；最终修订（代码头 `147a26d`）的
> H/P/Node 证据取自同修订 CI run `47313072240`（本机 H 未重跑，Lead 决定复用同修订 CI，见 R.3 口径说明）；
> C/analyze/AC-31/APK/host_migrate 为本机 Phase 2 实测，结果已全部填入 R.3 表（无遗留占位）。
>
> 授权与范围：人类要求「把验收矩阵剩余 AC 逐条闭环（fresh 证据 + 标注剩余缺口），并修复此前审计的高优先级
> 问题」。本节沿用 §P 方法论。**真机复验推迟到次日上午**：本节不连接实体机/模拟器、不运行
> `integration_test/`（含本区间新增的 `http_smoke_test.dart`）、不接真实付费厂商、不播放音频、
> 不运行 opt-in 的 age 备份/恢复演练。
>
> **范围变更（历史记录；2026-12-05 已收敛）**：① 电脑客户端彻底取消，Windows 仅作宿主；桌面构建为 superseded，不再执行、不计失败或缺口；审计 A-06 随该客户端取消，不再保留静态数据缺口。② 服务器改为阿里云公网云主机（IP 直连 + 显式 opt-in 明文 HTTP，
> #238/#242/#239 已合并），Tailscale 不再是目标拓扑；本节不声称任何 tailnet 真机验证。③ 审计 P0 修复
> 落地集合为 **A-01/02/03/04/05/07/08**（无 A-06），由并行工单实现，以最终修订为准。
>
> 「闭环」仍指每行有当前证据、状态与缺口，不表示 AC 判据通过，也不把套件通过数换算成需求通过数。
> 旧版本证据不自动晋升为当前版本通过。

### R.1 环境与修订

| 项 | 值 |
|---|---|
| Phase 1 基线 | `99b37816e7be2311be90524a5790673571988780`（`99b3781`，Merge PR #239） |
| 最终代码修订 | `147a26d86d57cb0125ce5f37ccb514ee886a5f8f`（`147a26d`，"merge: A-01 real departure deletion + A-02 durable SQLite import sink"；集成分支 `agent/matrix-closeout-f680c8cb2bcc`，含 A-07 `7182142`、A-03+A-08 `070de43`、A-04 `388add7`、A-05+hardening `58bdc7a`/`61936d4`、A-01+A-02 `147a26d`） |
| 文档修订 | 最终 docs commit = `p0-ac` HEAD（即本节所在提交，代码头 `147a26d` 之上**仅文档**；Phase 1 草稿 `478d1c2` 已 cherry-pick 并定稿）。**所有套件在代码头 `147a26d` + 仅文档差异的树上运行，与验证 `147a26d` 等价** |
| 分支 | `wt-ac` detached HEAD（`git rev-parse HEAD` = `478d1c225edf5ed0794b1c508294ac0a5dabce81`；`git log --oneline -1` = `478d1c2 docs(acceptance): add R Phase 1 draft ...`）；最终文档提交到 `p0-ac` |
| 系统 | Windows 11 专业版 10.0.26200，8 CPU；磁盘 C: 剩余约 15 GB（Phase 2 构建前复核，构建后清理 build/） |
| Dart | 3.14.0（stable，windows_x64）；`dart pub get`（在线，各包 EXIT 0） |
| Flutter | 3.50.0（stable） |
| Node | v22.19.0 |
| 日期 | 2026-12-04（Asia/Shanghai） |

> 盘点方法说明：本地克隆原为 shallow（graft 点 `001738f`），经 `git fetch --deepen=300 origin main`
> 补齐历史后 `git rev-list --count db78893..99b3781` = **87**。§P 基线为 `db78893`（#221），§Q 真机树为
> `d2585e5`（#223）；#222/#224 即 §P/§Q 文档票本身。#220 在 §P 明确排除（P.5.6），本节起纳入复核。

### R.2 合并增量盘点（db78893..99b3781）

| PR | Merge | 内容 | 影响 AC/CR 行（证据性质） |
|---|---|---|---|
| #220 | `d7fb89e` | 插件 Agent/MCP 生产激活 + 跨启动信任持久化（plugin_runtime activation/trust；客户端插件中心/详情/信任 UI） | AC-27（包级自动化 + headless widget）；真实 MCP server/真实发布者未验 |
| #222 | `b1e2eda` | §P 验收对账文档 | 仅文档 |
| #223 | `d2585e5` | CR-04 情绪天气条 + CR-03 报告分享图（§Q 真机树已含） | CR-03/CR-04（§Q.4 真机子项已记录，历史证据） |
| #224 | `5ecf162` | §Q 真机验收文档 + 证据 | 仅文档/证据 |
| #225 | `f2feb8d` | 新手使用指南 | 仅文档 |
| #226 | `3c3f540` | D2 发送后滚动修复 + D-NEW-1 分享文件名修复 + 首启形象创建修复 | 聊天 UX（D2，headless Before/After + widget；§Q 未绑定具体 AC）；AC-29/CR-03（D-NEW-1，Kotlin/JUnit + Dart）；首启设置 UX；**真机复验待次日上午** |
| #227 | `9d2cc90` | host_migrate 加密备份/迁移包工具（export/verify/drill/import）+ 跨平台 AES-256-GCM/KEK（pointycastle）+ Linux 部署/systemd/CI linux-host + SIGTERM 优雅停机 | AC-15（宿主备份密文/完整性/恢复探针自动化，`apps/host/test/migration/`、`storage_crypto*`）；AC-31（Linux 部署路径）；30 天轮转/保留策略仍无 |
| #229 | `7019b9f` | UI v3 refactor：AI 页、Settings 分组、个人资料页（本机昵称/签名/头像风格）、聊天内联图片/全屏查看器、对话框宽度约束、misty-green 色板 | AC-16（壳/设置 UI）；聊天图片查看 UX（显示层）；注意：本地资料头像 ≠ AC-24 卡通化身换装主链 |
| #230 | `d2faf91` | 性能：主题/字体切换 rebuild storm 抑制 + 打开会话轮询 | AC-18 相关（open-chat polling，`runtime_latency_test`）；UI 性能证据，不构成 token 预算判据 |
| #231 | `19e7539` | v3 batch 1：聊天页 + 世界页 + 字号/动效 tokens | AC-16/19/22/25/26（UI 级 headless Before/After + widget） |
| #232 | `cc40c1c` | v3 batch 2：壳/导航 + AI 伙伴卡片 | AC-16（壳 UI） |
| #233 | `e592dec` | Telegram 风格头像替换 light-core companion | AC-03/16（联系人/ companion 头像 UI）；不构成 AC-24 换装判据 |
| #234 | `9b5a7e4` | v3 batch 3：关系/待处理/朋友圈页 | AC-03/17/28（UI） |
| #235 | `0505668` | v3 batch 4：语音/通话页 | AC-11/13/21（UI；真实音频/设备判据不变） |
| #236 | `f29fa50` | v3 batch 5/6：设置与设备会话开放版面 | AC-02/16（设备会话 UI） |
| #237 | `174c92f` | v3 batch 5：插件中心/安装/配置/宿主槽位（**审计基线修订即此 merge**） | AC-27（插件 UI） |
| #238 | `c6219e6` | 明文 HTTP 仅限 selfhost 构建（Android selfhost flavor + network security config；Dart 侧 per-login opt-in） | AC-10/31（客户端→宿主连接策略；**不是宿主 provider 出站策略**，审计 H-M7 未变） |
| #239 | `99b3781` | 开启不安全 HTTP 前风险确认对话框 + 设置页明文连接警告 | AC-10/31（`http_consent_ui_test`；票级 API 36 模拟器 `integration_test/http_smoke_test.dart` 证据为历史，本节不重跑） |
| #240 | `7717dc7` | v3 插件动效与 reduced-motion 状态完成 | AC-27（插件 UI 动效/减少动效） |
| #241 | `021cc5f` | v3 batch 6：设置、AI 模型设置、低频工具 | AC-10/16（模型设置 UI） |
| #242 | `001738f` | 登录页 HTTP/HTTPS 开关 | AC-10/31（onboarding UI，headless Before/After） |

> #221 即 §P 基线本身；#228 未出现在本区间合并历史。各 v3 批次的 UI 证据为 headless widget 渲染 + widget
> 测试（见 `apps/client_flutter/evidence/ui-v3-*/` 各 README），**不是真机截图**；真机复验推迟。
> `tool/init_host.ps1` 在本区间无改动（AC-31 复跑口径不变）。

### R.3 fresh 套件结果

命令口径同 §P.2：**H**＝`apps/host` 下 `dart test`（全量）；**C**＝`apps/client_flutter` 下 `flutter test`
（全量，不含 `integration_test/`）；**P**＝对应 package 的 `dart test` / `node --test`；analyze 均为
`dart analyze --fatal-infos`（Flutter 包为 `flutter analyze --no-pub`）。

**Phase 1 实测（基线 `99b3781`，2026-12-04）**：

| 套件 | 命令 | fresh 结果 | 退出码 |
|---|---|---|---|
| `packages/jingyu_core` | `dart pub get` → `dart analyze --fatal-infos` → `dart test -r compact` | analyze No issues；**31 passed / 0 failed / 0 skipped**（00:08） | 0 |
| `packages/jingyu_protocol` | 同上 | analyze No issues；**65 passed / 0 failed / 0 skipped**（00:07） | 0 |
| `packages/jingyu_host_kit` | 同上 | analyze No issues；**10 passed / 0 failed / 0 skipped**（00:05） | 0 |
| `packages/jingyu_client_kit` | 同上 | analyze No issues；**501 passed / 0 failed / 0 skipped**（00:31；本次无需 `--compiler source`） | 0 |
| `packages/jingyu_live2d_web`（Dart） | 同上 | analyze No issues；**4 passed / 0 failed / 0 skipped**（00:09） | 0 |
| `jingyu_live2d_web` Node 8 套件 | `node --test test/viewer_behavior.test.cjs test/motion.test.cjs test/behavior.test.cjs test/physics.test.cjs test/pose.test.cjs test/texture_budget.test.cjs test/hot_scene.test.cjs test/switcher.test.cjs`（check.ps1 口径） | **134 passed / 0 failed / 0 skipped**（2.5s） | 0 |
| `packages/jingyu_plugin_runtime` | `dart pub get` → analyze → `dart test -r compact` | analyze No issues；**487 passed / 0 failed / 1 skipped**（01:11；较 §P 426 增加 61，来自 #220 activation/trust 测试；1 skip 为 `plugin_ecosystem_io_test` POSIX-only 用例） | 0 |
| `jingyu_street3d_web` | `node --test test_node/` | **101 passed / 0 failed / 0 skipped**（26 suites，1.7s） | 0 |
| `jingyu_street3d_android` | `flutter pub get` → `flutter analyze --no-pub` → `flutter test` | analyze No issues（117.4s）；**6 passed / 0 failed**（00:26） | 0 |
| `jingyu_llama_android` | 同上 | analyze No issues（13.9s）；**13 passed / 0 failed** | 0 |

> 如实记录：live2d Node 首次尝试 `node --test test/`（带尾斜杠）被 Node v22 解析为模块路径，报
> MODULE_NOT_FOUND（1 个 “test” 失败，EXIT 1）；这是**命令调用错误**，不是产品失败；改用 check.ps1 的
> 显式 8 文件命令复跑 **134/134 通过**。两个平台插件包的 `dart test` 仍为结构性 N/A（§P.2.4：未声明
> `test` dev_dependency），本次直接以 `flutter test` 复核。

**Phase 2 最终修订（代码头 `147a26d`）实测**：

| 套件 | 命令 / 来源 | fresh 结果 | 退出码 |
|---|---|---|---|
| **H `apps/host` 全量（同修订 CI）** | GitHub Actions run `47313072240`（PR #243，headSha `147a26d`，2026-12-04T10:08:22Z）job `check`（windows-latest，`tool/check.ps1`）：`dart pub get` → `dart analyze --fatal-infos` → `dart test` | analyze No issues；**2343 passed / 0 failed / 19 skipped**（host 段 10:10:01→10:26:11Z ≈ 16 分钟） | 0（job success） |
| `apps/host` analyze（同修订 CI） | 同上 | **No issues found!** | 0 |
| `packages/jingyu_core`（同修订 CI） | 同上 | analyze No issues；**31 passed** | 0 |
| `packages/jingyu_protocol`（同修订 CI） | 同上 | analyze No issues；**65 passed** | 0 |
| `packages/jingyu_host_kit`（同修订 CI） | 同上 | analyze No issues；**10 passed** | 0 |
| `packages/jingyu_client_kit`（同修订 CI） | 同上 | analyze No issues；**501 passed** | 0 |
| `packages/jingyu_live2d_web`（Dart，同修订 CI） | 同上 | analyze No issues；**4 passed** | 0 |
| `packages/jingyu_plugin_runtime`（同修订 CI） | 同上 | analyze No issues；**487 passed / 1 skipped**（POSIX-only） | 0 |
| `jingyu_live2d_web` Node 8 套件（同修订 CI） | `node --test test/viewer_behavior.test.cjs test/motion.test.cjs test/behavior.test.cjs test/physics.test.cjs test/pose.test.cjs test/texture_budget.test.cjs test/hot_scene.test.cjs test/switcher.test.cjs` | **137 passed / 0 failed / 0 skipped**（A-07 后 134→137；含 3 个新增极端 FPS/每帧预算回归） | 0 |
| `jingyu_live2d_web` Node 8 套件（本机复跑） | 同上 | **137 passed / 0 failed / 0 skipped**（4.4s） | 0 |
| **linux-host（同修订 CI）** | run `47313072240` job `linux-host`（ubuntu-latest，`tool/check_linux.sh` + `tool/linux_host_smoke.sh`） | core 31 / protocol 65 / host_kit 10 / host **2335 passed / 0 failed / 27 skipped**（POSIX 下 Windows-only 用例 skip）；Linux 宿主 smoke：4 次启动健康检查通过、KEK 0600、`schema_migrations=93`、`PRAGMA integrity_check=ok`、SIGINT/SIGTERM 优雅停机 EXIT 0 且端口释放、重启数据一致 → **PASSED** | 0（job success） |
| `apps/client_flutter` analyze | `flutter analyze --no-pub`（本机，代码头 `147a26d`+仅文档提交 `478d1c2`） | **No issues found!（490.5s）** | 0 |
| **C `apps/client_flutter` 全量** | `flutter test -r compact --concurrency=4 --timeout=180s`（本机；不含 `integration_test/`） | **2651 passed / 64 failed / 3 skipped**（194:04）；64 失败经单文件复跑（-j1/180s）后 **23 项恢复（负载 flake）、41 项仍失败**；41 项在基线 `origin/main 99b3781` 独立 worktree 复跑**逐文件逐数一致复现**（+30/-41），判定为**主干既有失败、非本 PR P0 引入**（详见下方分类与 R.7） | 1 |
| C 失败单文件复跑 | `flutter test -r compact --concurrency=1 --timeout=180s <19 个失败文件>`（本机） | **+120 passed / 41 failed**（07:46）；恢复 23 项：foreground_message_notice×6、first_session_moments_binding×4、chat_pins_ui×3、chat_reactions_ui×2、creative_share_image×2、runtime_text_send/scheduled_messages_ui/flash_photo_api/lifecycle_backup_preview_route/local_model_http/plugin_details_runtime_action/persona_history_api 各 1 | 1 |
| C 失败基线分类 | 同 7 个仍失败文件在 `99b3781`（origin/main）独立 detached worktree：`flutter test -r compact --concurrency=1 --timeout=180s` | **+30 passed / 41 failed**（04:09），逐文件计数与最终修订完全一致：owner_rule_greeting_ui×14、owner_reply_preferences_ui×12、owner_memory_notes_ui×10、ui_foundation_presence×2、owner_rule_greeting_settings_panel×1、runtime_group×1、runtime_owner_ai_readback×1 → **全部为主干既有失败** | 1 |
| A-04 原生编译证明 | `gradle :app:compileDebugKotlin --offline`（本机 Gradle 9.5.0 发行版，JDK 21；仓库无 gradlew 脚本，直接用发行版 bin/gradle.bat） | **BUILD SUCCESSFUL（9m52s）**，`:app:compileDebugKotlin` 通过（含 A-04 `PrivateAiVault.kt` fsync 改动）；仅 Kotlin/AGP 弃用警告，无错误 | 0 |
| AC-31 `tool/init_host.ps1` | 全新空目录、`127.0.0.1` 空闲端口（PowerShell 5.1，合成口令） | **第 1 次 EXIT 1**（`ac31-data`/18991，327.4s）：建库/管理员成功（`host.sqlite` 1,921,024 B、`host.sqlite.kek` 262 B），但临时宿主在脚本 60s 健康窗口内未打印监听行（`init-server.out.log` 0 B），抛「宿主未通过健康检查」，finally 停止进程、端口释放——**满载外因（外部 qemu ≈3.5 核），非产品失败**。**第 2 次 EXIT 0**（全新 `ac31-data-r2`/18992，186.6s）：建库/唯一管理员 `L5LwLTCCIZtjxjbcTLpfNw`、首个邀请码 `S5dQZ6qd1y81dyIO61-DbQ`、健康检查通过、`host.env` 写入；产物 `host.sqlite` 1,921,024 B / `host.sqlite.kek` 262 B / `host.env` 121 B / `init-server.out.log` 290 B；结束后 18992 无监听。同修订 CI Linux smoke 亦 4 次启动健康通过 | 1（第 1 次）/ **0（第 2 次）** |
| Android debug 构建 | `flutter build apk --debug --no-pub`（本机） | **EXIT 0**（611s；Gradle `assembleDebug` 599.8s）；`app-debug.apk` **176,867,196 B**，SHA-256 `B44BDD0D8FD9286E1B201DC14E06B5FF8FD0921A59A584B131C1225FB2CCFB03`；A-05 签名改动不影响 debug 构建。构建后清理 `build/`（见 R.7） | 0 |
| host_migrate 合成数据演练 | `dart run tool/host_migrate.dart export --online / verify / drill / import`（用 AC-31 第 2 次新数据目录 `ac31-data-r2`，一次性 32 字符合成口令文件，仓库外） | **四步均 EXIT 0**：export members=3 / payload 1,921,177 B / `integrity=ok` / schema_version=1206 / migrations=93 / account=1 / device=1 / key_store=1；verify 同；drill probe `integrity=ok key_store=ok message_body=skipped`（该目录 messages=0，按工具文档 skipped 仍视为通过）；import `kek=platform_protected`（目标机 DPAPI 重封装）、probe 同、`import: ok`。**新鲜 AC-15 加密备份/迁移/恢复探针证据**；不含消息正文故 message_body 子项为 skipped（如实记录） | 0 |
| 已取消的桌面构建（历史） | — | **superseded**：不再执行；§P 的旧构建记录不计通过、失败或缺口 | — |

**证据来源与诚实口径**：
- **本地 H 全量未重跑**（Lead 决定）：同修订 GitHub Actions `check`（windows-latest，`tool/check.ps1`，含 `apps/host` 全量 + 7 包 analyze/test + live2d Node 8 套件）已 SUCCESS，见 run `47313072240` / headSha `147a26d`；其数字从 CI 日志逐项提取（`gh run view --job 144973081273 --log`）。§P 的本地 H 数字（2240/1/10）属旧修订，不作最终修订结论。
- **C 第一次尝试（-j1）被中止**：`flutter test -r compact`（默认并发 1）在 41:43 时仅 +332 passed / 2 failed（均为负载下 30s 测试超时：`attachment_send_flow_test.dart` happy path、`backup_file_preview_test.dart` 4 MiB+1，后者另有 Windows 临时文件占用清理错误），因外部 qemu 满载下预计还需 4–5 小时，经 Lead 同意中止并改用 `--concurrency=4 --timeout=180s` 重跑；两次结果都如实记录，若重跑仍有失败将按 §P.2.4 单文件复跑并记录两次结果。
- **H 的 19 个 skip**（同修订 CI，逐项提取）：age 备份/恢复演练 2、live model/provider/worker/host listener 4（缺 `JINGYU_LIVE_*`/`JINGYU_RUN_LIVE_LISTENER` 配置）、`admin_no_content_test` 记忆正文 1、`cross_user_test` 通用记忆域 1、`cross_user_test` 客户端展示层 1、`outbound_test` 真实出站运行时 1、`storage_key_provider_test` POSIX-only 9（#227 新增，Windows 上 skip、Linux CI 覆盖）。均不计通过。
- **linux-host 的 27 个 skip** 为 Linux 上不适用的 Windows/DPAPI/age 等用例（如 `age_sqlite_operator_test` Windows-only 项），不计通过；POSIX KEK 9 项在 Linux 实跑。
- **C 的 64 个失败分类（诚实记录，不掩盖）**：单文件复跑后 23 项恢复（负载 flake），41 项仍失败；这 41 项在基线 `origin/main 99b3781` 独立 detached worktree 以相同命令复跑，**逐文件逐数完全一致复现**（owner_rule_greeting_ui×14、owner_reply_preferences_ui×12、owner_memory_notes_ui×10、ui_foundation_presence×2、owner_rule_greeting_settings_panel×1、runtime_group×1、runtime_owner_ai_readback×1），故**全部为主干既有失败，非本 PR P0 修复引入**。其中 37 项 owner 簇根因为产品 UI 变更 `ea49c99`（#241，已在主干）：`ai_config_editor.dart` 的 `_currentModelSummary()` 新增第二处 `档案：$profileId` 文本（约 882 行），与原选择器下方标签（约 953 行）并存，共享夹具 `support/owner_reply_preferences_fixture.dart:255`、`support/owner_rule_greeting_fixture.dart:299` 仍断言 `find.text('档案：profile-a') findsOneWidget` → 实得 2。其余 4 项：ui_foundation_presence（JyAvatar/JyPresenceOrb 断言）、runtime_group（5s `Future not completed` 超时）、runtime_owner_ai_readback（`Expected ['0','0']` vs `Actual ['0','0','1']`）。**本票不修产品 UI、不以测试改写掩盖**；按 Lead 口径记为主干既有缺陷并保留 C 非全绿事实，留待后续工单处理。


### R.4 逐条 AC 非真机复核（AC-01～AC-35）

> 最终口径：结论列沿用 §P.3/§B 状态（V/P/U 含义同 §P.3），**本轮未把任何「部分」升级为「通过」**。
> 「新增证据」列登记合并增量与已落地 P0 修复的证据性质：H/P/Node 数字来自同修订 CI run `47313072240`
> （headSha `147a26d`），C/AC-31/APK 为本机 Phase 2 实测（见 R.3）；真机/真实付费厂商判据一律不关闭。

| 编号 | 本轮结论（沿用 §P/§B） | db78893 以来新增证据/变化 | 剩余缺口（除实际关闭外不变） |
|---|---|---|---|
| AC-01 | V（宿主子集） | **A-01 已落地（`147a26d`）**：`lifecycle_departure_delete_test` 离开后逐表数据消失、token 立即失效、回执计数真实、缺生产表 fail-closed 显式拒绝（同修订 CI H 全量通过）；跨用户隔离断言不变 | 通用 memories 未挂载、展示层隔离无自动化（CI 中对应 2 个 skip） |
| AC-02 | V；保持通过（限定） | #236 设备会话 v3 版面（UI 级）；`accounts_http_acceptance_test` 等在同修订 CI 全量通过 | 宿主账号/设备判据不变；不外推真机多设备体验 |
| AC-03 | V（人类好友子集） | #234 关系/待处理页 v3、#233 Telegram 风格头像（UI 级） | AI operator 预授权未实现；真实设备间闭环未验 |
| AC-04 | V（等级/问候/护栏子集） | 无变化 | L0 在途取消、L4 完整联动、真实 Provider |
| AC-05 | V（本人私聊记忆子集） | **A-08 已落地（`070de43`）**：`memory_collection_gate` + `owner_auto_memory_optout_test`（别记/别外传及中文变体零采集零索引零日志、禁采优先于记忆指令、阳性对照仍采集、`MemoryStore.capture` opt-out 真实库零写入）+ `owner_auto_memory_optout_host_test`（默认宿主 observer 零落库、全库无明文）；CI 日志 `A08_HOST_OK optOutZeroWrite,positiveControlCaptured,dbScanClean` | 通用分类器、T2 全隔离、supersede |
| AC-06 | V（档案/提醒子集） | 无变化 | 摘要未接回复链、农历/闰月未实现 |
| AC-07 | V（数据/隐私子集） | 无变化 | 默认日记生成 writer 未注入 |
| AC-08 | V（候选状态机子集） | 无变化 | model_claim、自动抽取、通知、追问一次 |
| AC-09 | V（规则生活子集） | 无变化 | LLM 生活节点、主动生活事件 |
| AC-10 | V（离线 provider/安全子集） | #238/#242/#239 客户端→宿主明文 HTTP 显式 opt-in + 风险确认（`http_consent_ui_test` widget/loopback；票级 API 36 模拟器 `integration_test/http_smoke_test.dart` 为历史证据，未重跑）；#241 模型设置 v3 UI。**宿主 provider 出站策略未变**：审计 H-M7（云 provider 公网 HTTP）不在 P0 集合，缺口保留 | 六类管理 UI/保存前连接测试；真实公网 provider opt-in 不跑（CI 中 live 用例 skip）；H-M7 |
| AC-11 | V（适配器/工作台子集） | #235 语音/通话页 v3（UI 级） | 厂商克隆/目录/到期保活、真机音频 |
| AC-12 | P | 已实现非真机书面主链 | 真实设备/厂商、日记/朋友圈/礼物审批仍未闭环 |
| AC-13 | V（通话管线子集） | #235 通话页 v3（UI 级）；**目标拓扑改为阿里云 IP 直连（用户决定）**，Tailscale 真机端到端不再是目标判据，历史缺口措辞相应更新 | AEC/无回声、真机音频路由/相机权限、真实视觉模型 |
| AC-14 | V（配额/清理策略子集） | 无变化 | 真实配额/磁盘探测、90 天真实清理 |
| AC-15 | P（导出/离开子集；age 演练 opt-in） | **#227 host_migrate**：加密迁移包 export/verify/drill/import + 跨平台 KEK 重封装，`test/migration/` 与 `storage_crypto*` 自动化进 H 全量（同修订 CI 通过；POSIX KEK 9 项 Linux 实跑、Windows skip）；票级生产副本演练记录见 `docs/testing/host-migration-tool.md` §11.1（历史，本节未重跑）。**A-01/A-02 已落地（`147a26d`）**：`lifecycle_departure_delete_test`（真实逐表删除/回执）+ `lifecycle_import_sqlite_test`/`sqlite_import_sink_test`（导入→关闭重开→按 owner 读回、owner 隔离、joined 隐私、失败整体回滚不返回成功计数） | 30 天轮转/保留策略仍无（systemd timer 仅调度示例）；age 演练仍 opt-in（CI 中 2 个 skip）；删除回执后**轮转快照**清除仍未验证 |
| AC-16 | P（Android 源码/构建/分享 widget） | #229/#231/#232/#236/#241 壳/设置/AI 页/资料页 v3（UI 级）；电脑客户端范围已取消，不设其验收或缺口 | Android 保活/来电降级/原生通知无自动化；原生分享 Intent/系统通知未验；真机推迟 |
| AC-17 | V（群策略/朋友圈/搜索子集） | #234 朋友圈页 v3（UI 级） | 群 AI 实际生产、群记忆隔离 |
| AC-18 | V（同步/重试子集） | **#226 D2 发送后滚动修复**（`chat_send_scroll_test` + headless Before/After；真机复验待次日上午）；#230 open-chat polling（`runtime_latency_test`）；**A-04 已落地（`388add7`）**：`vault_blob_store_crash_test`（各写入边界崩溃注入只读完整旧/新值、legacy 快照迁移、损坏 journal/index fail-closed） | 实时推送、设备间未读一致、多设备断网恢复、全类型补传 |
| AC-19 | V（消息操作子集） | #229 聊天内联图片/全屏查看器（`message_image_preview_ui_test`，显示层 UX）；#226 D2 相关聊天 UX | 引用/提醒/合并转发；闪照 Android-only、无截屏检测 |
| AC-20 | V（收藏/搜索/附件子集） | 无变化 | 浮窗、聊天文件夹设备间同步 |
| AC-21 | V（语音房子集） | #235 语音房页 v3（UI 级）；**A-03 已落地（`070de43`）**：`voice_access_revocation` + `voice_room_revocation_test` 7 项真实 WS 回归（移除成员无后续帧且旧 socket 关闭、管理员停用账号关闭 socket、`removeOwnAi` 关闭 AI socket、直删 DB 成员行被逐帧复验、移除后 join 拒绝、停用者发言不转发、self leave 关闭自身 socket） | 服务端混音/AEC/重连、群聊 S2、真机音频 |
| AC-22 | V（寻路/离线/自宅子集） | #231 世界页 v3（UI 级）；street3d Node 101 passed（Phase 1 基线实测，包未变） | 宿主权威移动、2–5Hz、门锁/超时日志、真机 30fps |
| AC-23 | P（仅基础策略） | 无变化 | 拜访主链全部未交付 |
| AC-24 | P（仅引用契约） | #233 Telegram 风格头像、#229 本地资料头像选择器为**联系人/本人资料头像 UI**，不构成卡通化身换装/肤色/发型判据 | 卡通化身主链仍未交付 |
| AC-25 | V（Android 本机形象子集） | #231 世界页 v3（UI 级）；**A-07 已落地（`7182142`）**：physics3 FPS 合理上下限 + 每帧步数/时间预算确定性截断 + settings/input/output/vertices 上限；Node 8 套件 134→**137**（同修订 CI 与本机复跑均 137/137，含极端 FPS 与每帧预算回归） | Android 缺包回退/启动重核；真机画质/显存/帧率 |
| AC-26 | V（设备隔离/切换契约） | 同 AC-25（A-07 关系物理稳定性）；设备隔离断言在同修订 CI 通过 | 多台 Android 设备的双真实模型对照、句边界门控、WebGL 恢复 |
| AC-27 | P（12 CR 均有切片） | **#220 Agent/MCP 生产激活 + 跨启动信任持久化**（plugin_runtime 487/1 skip：Phase 1 基线实测与同修订 CI 一致；客户端 activation/trust widget；headless Before/After）；#237 插件中心 v3、#240 动效/reduced-motion 完成 | 真实 MCP server/真实发布者未验；12 CR 设备间主路径、真实生成/播放/投递仍缺 |
| AC-28 | V（四类收件箱子集） | #234 待处理页 v3（UI 级） | 多来源汇总、批量接口 |
| AC-29 | P（导出/离开子集） | **#226 D-NEW-1 分享文件名修复**（Kotlin/JUnit + Dart；真机复验待次日上午）；#227 host_migrate 为宿主运维备份，**不是客户端完整账号导出**；**A-01/A-02 已落地（`147a26d`）**：真实删除回执 + owner 隔离事务化 SQLite ImportSink（证据同 AC-15） | 隐私仪表盘未实现；完整导出缺人格/记忆/附件；删除回执后轮转清除仍未闭环 |
| AC-30 | P（应用锁有自动化；通知隐私无消费者） | **A-06 随电脑客户端范围取消**，不再保留静态数据缺口；Android 应用锁不变 | 系统消息通知与锁屏正文隐藏仍无消费者；生物识别未验 |
| AC-31 | V；保持通过（限定） | #227 Linux 部署（install_host_linux.sh/systemd/CI linux-host：同修订 Linux smoke 4 次启动健康通过、SIGINT/SIGTERM 优雅停机、KEK 0600）；**服务器拓扑改为阿里云 IP 直连 + opt-in HTTP（用户决定）**；`tool/init_host.ps1` 区间内无改动，Phase 2 本机全新目录复跑见 R.3（首次环境失败 + 重试记录） | 真实 tailnet 不再是目标拓扑（历史措辞更新）；生产 worker/模型/客户端组合未验 |
| AC-32 | V（草稿/附件/群主/字幕子集） | A-04 已落地（`388add7`，证据同 AC-18）关系待发/草稿快照可靠性 | 图片/文件进 AI 上下文未接 |
| AC-33 | V（本人私聊快慢脑子集） | #241 模型设置 v3（UI 级） | 群聊 S2、S1 计费、真实 Provider |
| AC-34 | V（通用梗/领域卡子集） | 无变化 | 三层梗库、提议收件箱、embedding |
| AC-35 | V（预算/用量内部链子集） | #230 为 UI 性能，不构成 token 预算判据 | 五层全验、缓存复用、预算观 UI、-50% 量化 |

### R.5 逐条 CR 非真机复核（CR-01～CR-12）

> 口径同 R.4：结论沿用 §P.4/§C，H 侧数字来自同修订 CI；本轮未把任何「部分」升级为「通过」。

| 编号 | §P 结论（沿用） | 新增证据/变化 | 剩余缺口 |
|---|---|---|---|
| CR-01 | V（宿主同步/导出子集） | 无变化 | WebSocket 实时同屏、AI 作画、客户端 |
| CR-02 | V（文字胶囊纵向首片） | 无变化 | 照片/语音胶囊、AI 时机、推送 |
| CR-03 | V（服务层；默认宿主生成关闭） | **#226 D-NEW-1 分享文件名修复**（自动化；§Q fixture 真机证据为历史，真机复验待次日上午） | 获批生产者、按期生成、真实预算 |
| CR-04 | V（宿主闸门子集） | 无变化（§Q.4.1 真机子项为历史证据） | 情绪推断、关怀生产、设备间 |
| CR-05 | V（宿主存储/记忆隔离子集） | 无变化 | 真实 Narrator、客户端 |
| CR-06 | V（每日目标纵向首片） | 无变化 | 教练/周复盘/日程/通知 |
| CR-07 | V（服务层；默认关闭、无真实 TTS） | 无变化 | 真实音频、离线收听 |
| CR-08 | V（宿主闸门/intent 子集） | 无变化 | 真实群 AI 生产 |
| CR-09 | P（仅审批骨架） | 无变化 | 不生图、不送达 |
| CR-10 | P（仅墙面状态机） | 无变化 | 授权源未接 |
| CR-11 | V（宿主状态机子集） | 无变化 | 真实转写、通知、客户端 |
| CR-12 | V（规则型纵向首片） | 无变化 | 模型抽取、系统通知 |

### R.6 审计 P0 修复对照（审计报告 `鲸言鲸语-项目代码审计报告-174c92f3.md`，审计修订 `174c92f` = #237 merge）

| 编号 | 问题 | 修复（commit / 工单） | 状态 | 关联 AC/CR | 落地证据（同修订 CI run `47313072240` + 本机 Phase 2） |
|---|---|---|---|---|---|
| A-01 | 离开未真实删除却回执 | `463bd9d` + `09c2bad`（review 修复）→ merge `147a26d`；task-2 / p0-lifecycle | **已落地**（PR #243） | AC-15/AC-29（删除回执）、AC-01 | `lifecycle_departure_delete_test`：离开后逐表数据消失、token 立即失效、回执计数真实；persona 不可变历史阻塞时整体回滚显式拒绝；transfer/retain 处置；唯一管理员无人接管时显式拒绝；缺生产表 fail-closed。同修订 CI H 全量通过（含 Linux） |
| A-02 | 默认导入仅内存假成功 | 同上（`147a26d`）；task-2 / p0-lifecycle | **已落地**（PR #243） | AC-29（持久导入） | `sqlite_import_sink.dart`（owner 隔离事务化 SQLite ImportSink，fail-closed）；`lifecycle_import_sqlite_test` + `sqlite_import_sink_test`：导入→关闭重开→按 owner HTTP 读回生产密文消息、owner 隔离互不覆盖、joined 隐私语义、写入失败整体回滚且不返回成功计数 |
| A-03 | 退群/停用后既有语音房连接仍收音频 | `7216f33` → merge `070de43`；task-3 / p0-live | **已落地**（PR #243） | AC-21 | `voice_access_revocation.dart` + `voice_room_revocation_test` 7 项真实 WS：移除成员无后续帧且旧 socket 关闭、管理员停用账号关闭 socket、`removeOwnAi` 关闭 AI socket、直删 DB 成员行被逐帧复验、移除后 join 拒绝、停用者发言不转发、self leave 关闭自身 socket |
| A-04 | Android 多块快照非事务 | `24434c1` → merge `388add7`；task-4 / p0-vault | **已落地**（PR #243） | AC-18/AC-32（离线数据可靠性） | `vault_blob_store.dart`（不可变 generation/chunk 键、刷盘后原子切换索引、回收旧 generation）+ `PrivateAiVault.kt`；`vault_blob_store_crash_test`：rewrite/first-write/reclaim 各写入边界崩溃注入只读完整旧/新值、legacy pre-generation 快照迁移、损坏 journal/index fail-closed（写失败不破坏读） |
| A-05 | release 显式 debug 签名 | `9f4ae75` → merge `58bdc7a`；`a4c1396`（child-env 口令加固）→ merge `61936d4`；task-4 / p0-vault | **已落地**（PR #243） | 发布判据（非 AC 直接行） | `android/RELEASE_SIGNING.md` + `app/build.gradle.kts`：release 默认从受保护配置读独立 keystore、缺失构建失败、便利变体分离、签名口令经子进程环境变量传入。本票只复跑 **debug** 构建验证不受影响（见 R.3 APK 行）；release 签名验证按该文档/CI 流程，不在本票执行 |
| A-06 | 已取消电脑客户端的聊天/草稿/离线缓存明文 | 客户端范围已彻底取消，task-5 不再执行 | **不适用（随客户端取消）** | 不再关联 AC-30，也不计缺口 | 历史审计项仅作 superseded 记录；不计已修复，也不保留产品缺口 |
| A-07 | Live2D physics3 FPS 无上限 | `7182142`；task-6 / lead | **已落地**（PR #243） | AC-25/AC-26 | `live2d_physics.js` FPS 合理上下限 + 每帧步数/时间预算确定性截断 + settings/input/output/vertices 上限；`physics.test.cjs` 新增 3 项极端 FPS/每帧预算回归；Node 8 套件 **137 passed / 0 failed / 0 skipped**（同修订 CI + 本机复跑一致） |
| A-08 | 「别记」正文仍入库 | `9cf19a6` → merge `070de43`；task-3 / p0-live | **已落地**（PR #243） | AC-05 | `memory_collection_gate.dart`（验证/加密/落库前统一「别记/别外传」闸门，真实 opt-out）；`owner_auto_memory_optout_test`（中文变体零采集零索引零日志、禁采优先于记忆指令、阳性对照仍采集、MemoryStore.capture 真实库零写入）+ `owner_auto_memory_optout_host_test`（默认宿主 observer 零落库全库无明文）；CI 日志 `A08_HOST_OK optOutZeroWrite,positiveControlCaptured,dbScanClean` |

> 中优先级 H-M*/F-M*/R-M*/C-M* 与低优先级项不在本票 P0 集合，缺口全部保留（特别地：H-M7 云 provider
> 公网 HTTP 与客户端→宿主 opt-in HTTP 是两回事；D-NEW-2 用量对账阻塞不在本票 P0 修复集合）。
> 审计 E-01 CI 覆盖缺口（client/llama/street3d 不在 check.ps1）仍存在，本票以自行运行套件覆盖，
> 不声称 CI 门禁已修复。

### R.7 限制与未执行项（不计通过）

1. **真机/模拟器复验推迟次日上午**：#226 D2/D-NEW-1/形象创建修复、各 v3 批次 UI、#239 HTTP opt-in
   设备路径（票级 `integration_test/http_smoke_test.dart` 为 API 36 模拟器历史证据）在本节均无真机 fresh 证据。
2. **真实付费厂商、age opt-in 演练、音频播放**：未执行。
3. **已取消的桌面构建与 A-06**：均为 superseded，不再执行、不计通过/失败，也不保留 AC-30 或产品阻断缺口。
4. **Tailscale**：不再是目标拓扑（阿里云 IP 直连 + opt-in HTTP）；本节不声称 tailnet 验证，也不把公网
   明文 HTTP 当作安全通过——opt-in 是显式风险接受路径，默认仍为 HTTPS/环回。
5. **Linux 部署分支（#227）**：同修订 CI `linux-host` 已覆盖（POSIX KEK/权限分支、宿主 smoke 4 次启动健康通过、
   SIGINT/SIGTERM 优雅停机、重启数据一致）；本 Windows 机不重复跑 Linux 分支，Linux 部署验收以该 CI 为准。
6. **数字口径**：Phase 1 数字只在 `99b3781` 上有效；最终修订证据以 R.3 的同修订 CI（H/P/Node/linux-host）
   与本机 Phase 2 实测（C/analyze/AC-31/APK/host_migrate）为准，结果均已填入、无遗留占位。Android debug
   构建后已清理 `apps/client_flutter/build/`；基线分类用的临时 detached worktree（`99b3781`）与合成数据目录
   均在仓库外临时路径，验收后移除，不入库。
7. **本节（矩阵复核）自身仅改文档**（`docs/acceptance.md` 与 `docs/requirements-traceability.md`）；本 PR 另含
   审计 P0 产品代码修复（host/client/live2d，非 UI），其证据见 R.6 的新增回归测试 + CI run `47313072240`；
   因无 UI/界面改动，无 Before/After 视觉证据义务；不关闭任何「部分」AC/CR。最终 docs commit 是已验证代码头
   `147a26d` 之上的**仅文档提交**。
8. **C 非全绿（主干既有失败，非本 PR 引入）**：C 全量 2651/64/3；单文件复跑后 41 项仍失败，且在基线
   `99b3781` 逐文件逐数一致复现（见 R.3 分类）。37 项 owner 簇根因为主干产品 UI 变更 #241（`ea49c99`）
   令 `档案：` 标签出现两处而共享夹具仍断言唯一；其余 4 项（ui_foundation_presence×2、runtime_group×1、
   runtime_owner_ai_readback×1）亦为主干既有。**本票不修产品 UI、不改写测试掩盖**，C 保留非全绿事实，
   这些主干缺陷留待后续工单（含设计/视觉证据）处理；AC 状态不因 C 局部失败或局部通过而改变。

### R.8 对 §B/§C/§D 的更新与结论

- **§B 状态不变**：通过（限定）**2 条**（AC-02、AC-31）、部分 **32 条**、未实现 **0 条**（AC-12 已实现但证据部分）；§C 12 条
  全部「部分」。本轮未把任何「部分」升级为「通过」，未关闭任何真机/真实付费厂商判据。
- **证据刷新（最终代码修订 `147a26d`）**：H/P/Node 以同修订 CI run `47313072240` 为准（H **2343 passed /
  19 skipped / 0 failed**、各包 analyze No issues、core 31、protocol 65、host_kit 10、client_kit 501、
  live2d Dart 4、plugin_runtime 487/1 skip、live2d Node **137/137**；linux-host **2335 passed / 27 skipped /
  0 failed** + Linux smoke PASSED）。本机 Phase 2：客户端 analyze **No issues**；C 全量 **2651 passed /
  64 failed / 3 skipped**，单文件复跑后 23 项恢复、41 项仍失败且经基线 `99b3781` 复跑判定为**主干既有失败
  （非本 PR P0 引入）**；A-04 原生 `:app:compileDebugKotlin --offline` **BUILD SUCCESSFUL**；AC-31 init
  第 1 次环境失败（EXIT 1）、第 2 次全新目录 **EXIT 0**；Android debug APK 与 host_migrate 演练结果见 R.3 表。
  本地 H 未重跑是 Lead 决定的同修订 CI 证据复用，非未验证。
- **P0 修复落地**：A-01/02/03/04/05/07/08 均已合入 PR #243（证据见 R.6）；**A-06 随电脑客户端范围取消**，不再保留静态数据缺口。
- **相对 §P 的证据等级变化（不升级状态）**：AC-15 新增 host_migrate 自动化 + 真实删除回执 + 持久导入证据，
  但 30 天轮转与删除后轮转清除仍缺，故仍 **P**；AC-05 新增「别记」闸门（仍 V 子集）；AC-21 新增真实 WS
  撤权回归（仍 V 子集）；AC-18/AC-32 新增 Android 快照事务性（仍 V 子集）；AC-25/26 新增 physics 预算回归
  （仍 V 子集）；AC-27 纳入 #220 插件 Agent/MCP（仍 P）；AC-10/31 增加客户端→宿主 HTTP opt-in 与阿里云
  IP 直连拓扑（AC-31 保持限定通过，Tailscale 历史措辞更新）。
- **明确未修复/未关闭**：D-NEW-2 用量对账阻塞不在本票 P0 集合；A-06 已随电脑客户端取消、不计缺口，其它中低优先级
  审计项保留；#226 的 D2/D-NEW-1/形象创建修复与各 v3 UI 批次仅有 headless/widget 证据，真机复验留待次日上午；
  审计 E-01 的 CI 覆盖缺口（client/llama/street3d 不在 check.ps1）仍存在，本票以自行运行套件覆盖、不声称
  CI 门禁已修复。
- **结论**：矩阵的非真机证据已在最终代码修订上完成逐条复核；完整版仍差 R.7 所列真机/真实厂商/未实现功能，
  AC/CR 的「通过」判定留待完整版齐了之后的真机复验。

---

## S. 3D 世界与形象 v2 需求变更登记（2026-12-10，ticket `world-live2d-plan-8f9ce087ffe0`）

> 本节登记需求 v4.3（2026-12-10 用户决定）带来的 AC 变更与新增 AC。**E11 验收对账（2026-12-11，见 §T）按已合并 PR 更新状态：已实现子集标「部分」，未实现核心标「未实现」，不升级任何未真机/未真实包验证项**；不改变 §B/§C/§D 的历史快照与结论。

| AC | 变更 | 状态（E11 对账，2026-12-11） |
|---|---|---|
| AC-22 | 新增：室内 presence 仅对主人与有效访客可见（fail-closed） | **部分**：寻路/离线/自宅/玩家行走（#305）/宿主行走权威＋室内隐私门禁＋迁移 908（#312）/VRM 居民（#309）子集；真机 30fps、2–5Hz 同步/插值、门锁/超时日志、完整联机拜访未验（详见 §T.2） |
| AC-23 | 新增：获得室内邀请后可进行受限实时动作同步；拉黑/请出/拜访结束立即失效；离线降级不伪造 | **部分**：拜访策略/容量≤4/接待开关/室内隐私门禁（#312）子集；室内邀请 UI、好友室内渲染、门实体、**室内实时动作同步（无推送帧）未实现** |
| AC-25 | 新增：导入容器支持单卷未加密 rar；不做授权校验，授权风险由上传者承担；技术安全校验不放松 | **部分**：本机导入/渲染/VRM 导入＋二选一（#310）/RAR junrar 容器（#310）子集；真机画质/显存/帧率、真实 RAR4/5 包、真实 CC0 VRM 模型未验 |
| AC-26 | 修订：安装包不捆绑第三方用户模型或 Cubism SDK/Core 资产；用户模型可经应用与服务端通道存储分发且不做授权校验 | **部分**：设备隔离/切换契约/安装包不含用户模型（#310）子集；多台真机真实模型对照、句边界门控、切换不中断音频真机、**模型经应用/服务端分发链路（REQ-137）未实现** |
| AC-36 | 新增：VRM 跨设备好友可见（好友可见/非好友与拉黑不可见/删除失效/失败回退默认 VRM） | **未实现**：宿主 VRM 资产库/分发未实现；#309 好友用随包默认 VRM，非主人导入模型 |
| AC-37 | 新增：室内多人实时动作同步（≤4 访客；动作延迟目标 ≤1s，实测为准；弱网/重启收敛一致；隐私门禁生效） | **未实现**：仅隐私门禁（#312）与行走/批量 presence 轮询基础；**world 推送帧/室内实时动作同步/真机延迟未实现**（#312 未改 StreamHub） |
| AC-38 | 新增：AI 自主房间与世界状态（自主选房间并移动；准确说出已登记家具与在场者；越权/不可达有日志；不编造事实） | **未实现**：AI 自主房间仅设计调研，无实现 |

证据要求（实现后）：真机多人同步录像与延迟记录、室内 presence 隐私用例、VRM 好友可见/拉黑/删除用例、AI 房间事实核对记录、模型字节处理与安装包内容检查；目标值与实测值分开记录，不以估算冒充实测。

需求追踪见 `docs/requirements-traceability.md` 的「3D 世界与形象 v2 需求变更」一节（REQ-134～REQ-140）。

---

## T. E11 验收对账（2026-12-11，ticket `world-live2d-plan-8f9ce087ffe0`）

> 本节把已合并/待合并 PR 对账到 AC-22/23/25/26/36/37/38 与 REQ-134～140。**不升级未验证项**：无真机/无真实包/无推送帧入 main 的判据一律如实标缺口；未合并 PR 不得据此验收。历史快照（§B/§P/§Q/§R）与 §S 登记不改写。
> 对账基线：main HEAD `d96068be7c7d9fbac894a2116da7f8bd00dd4e0a`。PR 合并状态与改动范围经 `gh pr list`、`gh pr view --json files` 核对；CI 结论经对应 run 核对（见 T.5）。

### T.1 PR 合并状态与相关性

| PR | 内容 | 合并状态 | CI（run） | 相关性 |
|---|---|---|---|---|
| #302 | E0 需求 v4.3＋REQ-134~140 登记 | 已合并 | — | 需求基线（非实现） |
| #303 | M1 画质档/自适应渲染比例/清晰名牌/VRM viewer DPR（v1.3，页面侧） | 已合并 | — | NFR-04 画质支撑，不直接关闭功能 AC |
| #305 | M4 轮盘/本地玩家/跟随镜头/互动键/input·player（v1.4，页面侧） | 已合并 | — | AC-22 玩家行走客户端侧 |
| #309 | VRM 居民接入 3D 世界（v1.5，页面侧，合成夹具，程序化姿态） | 已合并 | — | AC-25/26 VRM 渲染子集；好友用随包默认 VRM |
| #310 | VRM 导入＋Live2D/VRM 二选一＋Live2D RAR 导入（junrar，客户端） | 已合并 | — | AC-25/26 VRM 导入/RAR；REQ-138；未开放上传/分发 |
| #312 | 宿主行走权威＋室内 presence 隐私门禁＋迁移 908＋形象停用＋批量 presence＋LayoutLimits | 已合并 | — | AC-22 宿主权威/隐私门禁；REQ-139；未改 StreamHub |
| #316 | 室内可进入与门互动（协议 v1.6，页面侧） | 已合并 | — | AC-23 自家室内/门（无好友室内） |
| #319 | StreamHub world 推送帧＋多人实时动作同步（host+protocol；客户端消费在 #328） | 待合并 | 48615006951 success | AC-37/REQ-134 室内实时动作同步；未改页面 |
| #324 | AI 世界快照中立端口＋构建器＋室内 entry 星型图＋决策 schema（E6 基础） | 待合并 | 48617435928 success | AC-38/REQ-136 基础设施 |
| #329 | E6 接线：生活/聊天/主动性注入 worldScene + roomMove + presence cellId（堆叠 #324） | 待合并 | 未在本轮确认 | AC-38/REQ-136 接线；生产主人回复路径未直接加世界段 |
| #326 | E8 宿主 VRM 资产库/好友可见（上传/配额/下载/删除/审计，迁移 909）（堆叠 #324） | 待合并 | 48635477176 success | AC-36/REQ-135/137 宿主分发 |
| #330 | E8 客户端公开形象/分片上传/内容寻址缓存＋回退（堆叠 #326） | 待合并 | 48644545924 success | AC-36/REQ-135 客户端公开形象/缓存 |
| #325 | E3 真实室内 GLB 降预算接入（Poly Haven CC0，保留程序化回退） | 待合并 | 48619893107 success | AC-23 真实室内资产（自家） |
| #332 | v1.6 室内门与进入路由 + cellId 室内行走权威（堆叠于 main） | 待合并 | 未在本轮确认 | AC-22/23 门/室内行走；门状态进程内 |
| #327 | FR-39 形象热切换播放状态门控（客户端） | 待合并 | 48632966838 success | AC-25/26 句边界/口型≈0 热切换；无句边界可得 |
| #311 | 私聊大图预览（解除 8MiB 预览上限） | 已合并 | — | 聊天图片 AC，非本次 3D AC |
| #313 | 聊天消息列表同一 id 只渲染一次（红屏修复） | 已合并 | — | 聊天稳定性，非本次 3D AC |
| #322 | 默认 VRM 换成真实可再分发 Seed-san（VRM Public License 1.0，含署名与 blob: 纹理路径修复） | 已合并 | — | AC-25/26 生产默认形象从合成占位升级为真实可再分发模型 |
| #320 | RAR5 mainHeader null 不再误拒＋RAR5 回归 | 已合并 | — | REQ-138 rar 兼容修补 |

### T.2 AC 对账（已实现子集 / 仍缺 / 状态）

| AC | 已合并实现子集 | 仍缺（不升级） | 状态 |
|---|---|---|---|
| AC-22 | 寻路/离线世界/自宅内景（REQ-076/106/122）；玩家轮盘（#305）；宿主行走权威＋室内隐私门禁＋迁移 908（#312）；VRM 居民（#309）；画质（#303） | 真机 30fps、2–5Hz 同步/插值、门锁/超时日志真机、好友小院/室内邀请完整联机拜访、别墅本机保存；#332（门/室内行走）待合并 | **部分（寻路/离线/自宅/玩家行走/宿主权威/室内隐私子集）** |
| AC-23 | 拜访策略/容量≤4/接待开关（既有）；室内隐私门禁＋行走室内权限（#312）；自家室内与门（#316） | 室内邀请 UI、好友室内渲染、室内 waypoint 图、门实体状态持久化、室内实时动作同步（#319/#328 待合并）、真实室内 GLB（#325 待合并）、门/进入路由（#332 待合并） | **部分（拜访策略/接待/隐私门禁/自家室内子集）** |
| AC-25 | Live2D 导入链（既有）；VRM 导入＋avatarMode＋聊天卡＋引用回写（#310）；RAR junrar 容器（#310，#320 修补）；真实可再分发默认 VRM（#322） | 真机画质/显存/帧率、真实 RAR4/5 正向包、真实 CC0 VRM（MToon/纹理/springbone）、缺包回退/启动重核真机、#327 FR-39 播放门控（待合并） | **部分（本机导入/渲染/VRM 导入/RAR 容器/生产默认 VRM 子集）** |
| AC-26 | 设备隔离/热切换契约（既有）；VRM/Live2D 仅本机、安装包不含用户模型（#310） | 多台真机真实模型对照、句边界门控（#327 待合并）、切换不中断音频真机、WebGL 恢复、模型经应用/服务端分发链路（#326/#330 待合并） | **部分（设备隔离/切换契约/安装包合规子集）** |
| AC-36 | 无（#309 好友用随包默认 VRM） | 宿主 VRM 资产库（#326 待合并）与客户端公开/上传/缓存（#330 待合并）；好友发现通路（按好友列出公开形象路由缺）、**好友 VRM 页面渲染平台层缺** | **未实现** |
| AC-37 | 隐私门禁（#312）；行走权威＋批量 presence 轮询基础（#312） | world 推送帧（StreamHub，#319 待合并）/客户端消费（#328 待合并）/室内动作同步/真机延迟 P95/弱网重启收敛 | **未实现** |
| AC-38 | 无（ai-world 仅设计调研） | AI 房间决策/world snapshot 接地（#324 待合并）/实际注入与自主房间移动（#329 待合并）；生产主人回复路径未直接加世界段 | **未实现** |

### T.3 REQ-134～140 对账

| REQ | 最新状态（不升级） | 依据（待合并 PR / 既有） |
|---|---|---|
| REQ-134 室内实时动作同步 | **未实现** | #319（host+protocol，run 48615006951 success）与 #328（客户端消费，run 48633329792 success）均待合并；#312 仅提供轮询/权威/隐私基础，未改 StreamHub 于 main |
| REQ-135 VRM 好友可见 | **未实现** | #326/#330 待合并（CI 全绿）；好友发现通路、好友 VRM 页面渲染平台层缺；需求修订为前置门槛 |
| REQ-136 AI 自主房间与世界状态 | **未实现** | #324 基础设施（run 48617435928 success）+#329 接线（CI 未在本轮确认）待合并；仅设计调研可同时成立 |
| REQ-137 模型经应用/服务端存储分发不校验 | **未实现** | #326/#330 待合并；`backup_excluded` 标记与 media/ 外存储需备份/导出侧接线确认 |
| REQ-138 Live2D rar | **部分（代码/契约已合并；真实 RAR4/5 包与真机未验）** | #310 junrar（ClientKit 39 项 + Android 单测）已合并，#320 mainHeader null 修补已合并；真实 RAR 正向路径真实包未验证 |
| REQ-139 室内 presence 隐私门禁 | **部分（已合并/契约通过；真机未验）** | #312 已合并（内存+SQLite 双实现契约测试，CI 全绿）；`filterVisiblePresence` 在生产已生效，真机未验 |
| REQ-140 室内动作同步延迟 ≤1s | **未实现** | 无室内同步链路入 main；真机延迟/帧率记录待 E11 实测，目标非实测 |

### T.4 剩余缺口（按类）

- **真机基线（全部）**：30fps（avg/P95/1% low）、draw calls/三角形/纹理显存、DPR/canvas 后备分辨率与名牌近景、温度/内存/加载时间、2–5Hz 同步与插值、轮盘 input→player 校正跟手、拜访/门锁/超时日志联机、多台 Android 真实模型对照、句边界热切换不中断音频、WebGL 恢复。
- **真实包/真实模型**：RAR4/RAR5 正向真实包导入（junrar 路径仅魔数/策略单测）；真实可再分发 CC0 VRM 的 MToon 材质/纹理/springbone 运行（#322 仅完成加载/骨架/姿态/回退链路）；真实 Live2D 模型真机画质/显存。
- **好友 VRM 可见（平台层缺口）**：`vrm-model` 只接受同源 URL，Android `WebViewAssetLoader` 只服务 APK 资产；好友缓存到页面的 feed 需要平台层改动（不在 #330 范围）；宿主缺「按好友列出公开形象」发现路由；账号级公开形象独立宿主表未建（现复用 per-device 引用）。
- **门/室内状态持久化**：#319/#332 的门状态为进程内（宿主重启回 closed），未建 `world_doors` 表（与 v1 §10.2.3 一致）；迁移 909 的 `vrm_assets` 与室内 bounds 为 append-only nullable。
- **E5/E6 后续接线**：#332 门/进入路由 + cellId 行走待合并；#329 生产主人回复路径（`stateless_owner_chat`/`owner_ai_direct_reply_observer`）未直接加世界段，仅 persona P2 与 ContextualChat；家具语义目录（`asset_semantics_missing`）与真实墙体邻接拓扑二期；AI 串门默认关且无执行路径。
- **单测/CI 与本机差异**：CI 为准（Windows `check` 全量 Dart），本机复跑受深工作树相对 SDK 路径 spawn 限制（dart/flutter test 编译器相对路径问题，属环境非代码）；Windows `check` 中宿主 `brain_liveness_host_test.dart` 两个用例超时＋PathAccessException 属负载偶发（同 run Linux 全绿，重跑通过）。mp-sync 早期 A/B（旧基线）回归 17/3 由 #328 在当前基线 20/0 解决。
- **#329/#332 CI 在本轮未确认**：回报具体已实现测试数字以 PR 正文为准；#328/#330 的 run 均已完成 success（48633329792 / 48644545924）。

> 结论沿用 §S：v4.3 各新增 AC 均未验收完成；#327、#319、#324、#329、#326、#330、#325、#332、#328 依序（#328→#319、#329→#324、#326→#324、#330→#326）合并前不得关闭。目标值与实测值分开记录，不以估算冒充实测。

---

## U. R3/V2 最终发布验证（2026-12-27，候选 `8d7f0747`）

> 本节是追加的**新口径与新矩阵入口**，不修改 §B/§C/§D、§P/§Q/§R 旧快照，也不改写 §S/§T 的 2026-12-10/12-11 记录。历史标题仍写 AC-01～35，但现行规格正文为 v4.3，实际包含 AC-01～38。

- 候选：`8d7f0747d755bd56e585345847590bc58a3185ac`（main，G8 #509 合入）。新矩阵：[`docs/r3/v2/acceptance-matrix.md`](r3/v2/acceptance-matrix.md)，共 **62 项**（AC-01～38、NFR-01～12、CR-01～12）；完整结论与复跑入口：[`docs/r3/v2/README.md`](r3/v2/README.md)。
- 矩阵状态分布：`已实现未验证` **31**、`受阻` **29**、`待实现` **2**；完整条目 `验证通过` **0**。这是证据完整性结论，不表示所有功能不可用；各行均记录候选 SHA、环境、实际结果、原始证据、缺口与补验步骤。
- 候选自动化：GitHub Actions `52029410031` 12/12 全绿；宿主 **4257 passed / 31 skipped / 0 failed**，客户端 **5038 passed / 63 skipped / 0 failed**；Node **137/137**，架构门禁 **0 new edges**。零用例不计通过。
- 制品与升级：本地通用 debug APK 的许可门禁、`apksigner`、版本解析、更新暂存与源/副本 SHA-256 相等已留证；更新场景的宿主/客户端自动化用例在候选 CI 全绿。该 APK 是 **debug 签名、不可分发**，不代表正式发布包；生产 `production` 签名 secrets 缺失，正式 AAB/universal/per-ABI 签名包未产出。
- 发布阻断：旧审核 P1-07 的两条集成工作流已修复到能真正执行测试/报告非零计数的路径，但 HTTP 冒烟仍因 `JINGYU_SMOKE_*` secrets 缺失而失败；夜间、HTTP、发布各次失败均保留原日志，详见 V2 报告。跨用户/撤权/删除复活/旧 Agent 复活/重复执行与扣费/G7 交接的候选自动化证据单独汇总于 V2。
- 真机/双机/真实模型/私有 DSH/厂商通道/真实外部 age·第二盘·远端/低磁盘等缺环境项仍标未验证，**本矩阵不是生产放行书**；正式生产发布须按 V2 最终实测与缺口清单另行裁决。
