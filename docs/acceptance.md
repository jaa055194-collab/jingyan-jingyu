# 验收矩阵：AC-01～AC-35 与 CR-01～CR-12（M13 hardening）

> 基线：origin/main `ef43bf8`（已合并 PR#68 语音 vendor 适配器、PR#69 avatar/Live2D 契约、
> PR#58/67 客户端外壳；更早的 PR#60 后端模块切片）；本票分支
> `agent/acceptance-matrix/takeover-pr-rebase-status-aab5824adc83`。环境：Windows x64，
> Dart SDK 3.14.0（`dart pub get --offline`），`apps/host` 默认宿主装配，临时数据目录。
> 初始记录日期：2026-11-17。第一期候选的范围、复核命令与边界见[第一期证据索引](phase-one/README.md)及[需求追踪](requirements-traceability.md#第一期候选本人-ai-私聊人格导入和聊天内消息操作)。本表旧基线不自动晋升为第一期或正式版验收。

## 阅读须知（状态口径）

本文件区分三类证据，**不把矩阵完整当成产品验收通过**：

- **本票实测（fresh，§A3）**：本次对已合并切片运行的新增 host 验收回归 + 既有 PR#68/PR#69
  host 测试 + client_kit Live2D 包测试，命令与结果可复现。
- **历史记录（§A/§A2/§E）**：PR#60/M13 前序票据的回归与 init 记录，**本票未重跑**，保留作背景。
- **基线证据**：`docs/requirements-traceability.md` / `docs/implementation-status.md` 的历史结论。

状态取值：`通过（子集）`、`部分（基础切片）`、`部分（已实现，待实机）`、`部分（包校验+参考契约）`、
`部分（本票未重跑）`、`未覆盖`、`未实现`。凡是“未装配 / 无真实厂商 / 无真机 / 无 UI”的判据，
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

**未覆盖（诚实标注，待实机验证）：**真实 TTS/ASR 厂商连通与真实凭据、真实音频播放、真机
Live2D 解包/渲染与热切换、托盘/自启/通知/Android 保活等端侧行为、日志落地。均未在本票执行，
不得把本子集当作真实厂商/真机已验收。

> 注：本沙箱默认 kernel 编译器在 `packages/jingyu_client_kit` 下会因测试编译器子进程路径解析失败
> 而无法加载用例；`--compiler source` 下 59/59 通过。该现象属本机运行环境问题，不是被测代码失败。

---

## A4. 火山豆包 TTS/ASR 真实接入（fresh，本工单实测，2026-11-30）

**范围**：把真实火山豆包语音（新版控制台 `X-Api-Key` 鉴权）接入默认宿主，并打通最小用户路径
“本人 AI 私聊文字 → 宿主用该 AI 固定音色合成 → Android 客户端朗读”。密钥只存本机数据目录
（仓库外、`.gitignore` 兜底），仓库零明文。**通话音视频管线、音色工作台写入、群语音房、Windows
播放不在本切片，不据此声明 FR-30/31/32 或 AC-13 完整验收。**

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
- 客户端：本人 AI 私聊的 AI 文字消息出现“朗读/停止朗读”入口（Android 原生播放通道复用；
  Windows `supportsAssistantVoice=false` 诚实不支持）；DTO 严格校验 `{mime,size,sha256,dataBase64,durationMs}`
  与 mp3/wav 魔数、大小、摘要；相关 widget/API 测试与 Before/After 证据见
  [`apps/client_flutter/evidence/voice-doubao/`](../apps/client_flutter/evidence/voice-doubao/README.md)
  （同一 AVD `Flutter_API_36`、1080×2400/420dpi、浅色、同账号同会话：Before `07e87bd` 无朗读入口，
  After PR head 有“朗读”；APK SHA 与截图步骤见该目录 README；模拟器 `-no-audio`，未点击朗读）。

**未覆盖（诚实标注）：** Android 真机音频输出（仅在模拟器/widget 级验证）、Windows 朗读播放、
通话音视频管线（VAD/流式 ASR/视觉/LLM→流式 TTS/口型/AEC/200–300ms 打断/实时字幕/摘要卡/主动来电/
语音信箱）、群语音房（FR-33/34）、音色创建/导入/试听/A-B/到期保活、转写账号级配额/限流、
真实模型联调。不得把本子集当作 FR-30/31/32 或 AC-13 整体通过。

---

## B. AC-01～AC-35

| 编号 | 验收判据（摘要） | 本票实测 / 基线证据 | 结果 | 未覆盖 / 缺口 |
|---|---|---|---|---|
| AC-01 | 跨用户串数据回归全绿；管理端任何页面不返回他人正文、记忆正文、明文 key | §A 历史：`cross_user_test`（8 通过）+ `admin_no_content_test`（4 通过）；本票朋友圈 domain 跨用户可见性与 404 隔离（REQ-066） | **通过（子集）** | 记忆/日记域与客户端未覆盖；朋友圈域已装配并覆盖跨用户隔离，但非全量回归 |
| AC-02 | 邀请并发兑换不双花；失败锁定；第 3 设备踢线且旧 token 失效 | 基线 M02 账号契约/HTTP/持久化与限流测试（REQ-004） | 部分（本票未重跑） | 并发双花、失败锁定、第 3 设备踢线专项未见本票通过证据 |
| AC-03 | 好友需同意；AI 无预授权不能加好友；拉黑后看不到朋友圈/不能私信 | 基线 friendship/private 后端（REQ-018）；本票朋友圈双向拉黑隐藏动态/点赞/评论（REQ-066） | 部分（好友同意后端 + 朋友圈拉黑联动） | AI 好友预授权未实现；朋友圈仅在线文字切片，图片/语音与 AI 自主发动态未做 |
| AC-04 | L0–L4 生效；改 L0 停主动；L4 受 max_turns/冷却/额度约束 | 基线 AI social-level 配置（REQ-054，仅配置） | 部分（内部能力） | L0 任务取消、实际回复、L4 开关与自动行为未接线 |
| AC-05 | 记忆分档/T1 不注入/T2 不外泄/冲突 supersede | 基线内部 MemoryStore（REQ-017） | 部分（内部能力） | 未生产装配，无端到端记忆注入口；跨用户/外部群授权未齐 |
| AC-06 | 档案编辑下轮生效；敏感字段不外泄；农历闰月；静默窗顺延 | 基线 persona 编辑/历史（REQ-020） | 未覆盖 | 农历闰月、静默窗顺延、档案注入链无证据；仅内部人格版本 |
| AC-07 | 无素材日记跳过；默认仅自己可见；分享标注；候选 pending | — | 未实现 | 日记模块未交付 |
| AC-08 | 候选事件默认 model_claim；确认才 confirmed；追问一次 | — | 未实现 | 候选事件/收件箱未交付 |
| AC-09 | 60s 规则心跳；额度用尽退规则；离线只记 gap | 默认 `LifeModule` 60s 规则心跳 + 持久 `life_state`/`activity_log` + 离线单条 gap + 只读生活面 + P2 联动（REQ-070，`brain_liveness_host_test`/`life_rules_test`）；基线内部 LifeEngine（REQ-022） | **部分（已默认装配规则心跳）** | 无 LLM 价值节点、主动行为、静默窗接线与客户端表达面；额度耗尽退规则未接；未真机/逐 owner 时区 |
| AC-10 | 6 类 provider 与绑定矩阵；key 无明文；私有 base_url 拒；重定向/DNS 复验 | 基线 REQ-010/012/013/053 + §A `outbound_test`（结构+接缝） | **部分（子集）** | 管理 UI、保存前连接测试、真实 provider 互通、6 类绑定全矩阵未覆盖 |
| AC-11 | 语音单 provider+voice_id；到期提醒/保活；故障降文字不换音色 | §A4：真实豆包 TTS/ASR 接入默认宿主（本机密钥、仓库零明文），静音 smoke 返回真实 WAV/回读文本；host 新增/受影响 54 项通过；客户端 Android 朗读入口 widget/API 测试 + [`evidence/voice-doubao`](../apps/client_flutter/evidence/voice-doubao/README.md) Before/After（同一 AVD/视口/账号/会话） | **部分（真实厂商已接入，待真机音频）** | 到期提醒/保活、音色创建/试听/A-B/工作台写入 UI、真实设备音频输出未覆盖；通话管线不含 TTS 队列/打断/字幕 |
| AC-12 | 生图工具按开关可见；to_friends 硬关；审批；标注生成；日上限 | — | 未实现 | 生图未交付 |
| AC-13 | 通话 Tailscale 路径；打断无回声；视觉脱敏；关闭视觉仍纯语音 | §A2 历史 CallService 状态机 + §A3 PR#68 vendor 适配器（TTS/ASR 仅音频，不含通话传输/视觉） | **部分（已实现，待实机）** | 真实 Tailscale 通话、回声消除、视觉理解/脱敏、真机端到端未实现 |
| AC-14 | 配额 80% 告警/100% 停大文件/磁盘<10% 全停；90 天清理留占位 | §A2 历史：`quota_*` + M12 `cleanup_test`/`cleanup_store_test` | **部分（基础切片）** | 真实 blob 删除/磁盘探测/存储适配器未接；内存实现 |
| AC-15 | 备份密文、30 天轮转、integrity_check、删除回执后快照不含其数据 | §A2 历史：M12 `export_import_test` + `departure_test` | **部分（基础切片）** | 密文备份 tar+age、30 天轮转、integrity_check 恢复演练未实现 |
| AC-16 | Windows 托盘/自启/通知；Android 保活/来电降级；分享面板 | PR#58/67 客户端外壳已合并（`apps/client_flutter`：shell/runtime/conversation mapping/world screen/settings/diagnostics） | **部分（已实现，待实机）** | 未在真机运行；托盘/自启/AUMID 通知/Android 前台保活/来电降级/系统分享未实测，无真机与日志 |
| AC-17 | 群 AI 默认仅 @；防刷屏；群记忆不串私聊；朋友圈可见性服务端判定；搜索不跨用户 | 基线群成员/群 AI 策略（REQ-007/023/024）；本票朋友圈 self/friends/all 可见性全部服务端判定（REQ-066） | 部分（内部能力 + 朋友圈可见性已服务端判定） | AI 自动发言 admission 未接实际发送事务；群记忆未做；朋友圈仅在线文字切片 |
| AC-18 | seq/ack/幂等/差集同步全绿；双端未读一致；断网补传不重复 | 基线设备 ack 子集（REQ-006）；§A cross_user 覆盖差集可见性 | 部分（子集） | WebSocket、双端未读、客户端 last_ack 持久化未接入 |
| AC-19 | 撤回/编辑留痕/引用/表情/置顶/提醒/定时/闪照/合并转发且留审计 | 基线服务端撤回/编辑/定时/表情/置顶（REQ-028~031/033）+ §A audit_coverage | 部分（子集） | 引用回复、闪照、合并转发、消息提醒、客户端入口未完成 |
| AC-20 | 收藏/浮窗/全局搜索按可见范围过滤；聊天文件夹双端同步 | 基线收藏/搜索/文件搜索（REQ-032/034/035/036/039/040）+ §A cross_user 隔离 | 部分（子集） | 浮窗、聊天文件夹双端同步、客户端 UI 未做 |
| AC-21 | 群语音房可进出、AI 旁听转候选、点名受约束、音频不录存 | — | 未实现 | 群语音房未交付 |
| AC-22 | 3D 街区寻路、位置权威在宿主、2–5Hz、门锁/超时日志 | §A2 历史：M10 `world_pathfinding_test`/`world_test` | **部分（基础切片）** | 3D 渲染、2–5Hz 同步/插值、客户端、门锁/超时日志未实现 |
| AC-23 | 拜访小院/室内邀请/访客上限 4/主人不在 AI 接待可关 | §A2 历史：M10 `world_test`/presence 契约基础 | **部分（基础切片）** | 完整拜访规则/室内邀请/访客上限/接待开关/客户端未实现 |
| AC-24 | 卡通化身可换装/肤色/发型并同步；不做真人相似 | §A3：新增 `merged_slices_acceptance_test`（host AvatarRegistry reference-only）+ 既有 PR#69 `world_test`（AvatarRegistry 契约） | **部分（已实现，待实机）** | 卡通化身换装/渲染/双端同步仅参考契约；真机渲染与客户端未验证 |
| AC-25 | 各端本地导入/param_map；模型与映射只存本设备、不跨端同步 | §A3：client_kit `live2d_package/profile/store` 59 项通过（包校验/profile DTO/store 无模型字节）+ host AvatarRegistry 按设备隔离 | **部分（包校验+参考契约）** | 真实解包渲染、设备持久化、完整安全导入与热切换未实现/未验真机 |
| AC-26 | 同账号手机与电脑各用不同模型互不影响；缺资源回退 VRM；不分发模型/Cubism 资产 | §A3：`world_test` 覆盖同 owner 手机/PC 独立启用与互不可读；client_kit store 快照不含模型字节 | **部分（契约已测，待实机）** | 真实 VRM 回退、真机渲染与资产分发未验证 |
| AC-27 | CR-01～CR-12 主路径全部通过、边界生效 | §A2 历史：CR-03/CR-07 基础切片；本票 CR-02 时间胶囊（加密/到期投递/客户端）与 CR-06 共同目标（每日打卡/streak/客户端）首片（REQ-068/REQ-067） | **部分（基础切片 + CR-02/CR-06 首片）** | CR-02 无照片/语音胶囊与 AI 自选时机；CR-06 仅每日目标、无教练/周复盘/拆解；其余 CR 未交付 |
| AC-28 | AI 提议收件箱汇总待决；未批准不生效；过期失效留审计 | — | 未实现 | 提议收件箱未交付 |
| AC-29 | 隐私仪表盘；导出完整可导入；删除回执 | §A2 历史：M12 `export_import_test` + `departure_test` | **部分（基础切片）** | 隐私仪表盘未实现；导出/导入/回执为内存实现，未接真实存储/UI |
| AC-30 | 应用锁；锁屏通知正文可隐藏 | — | 未实现 | 端侧未交付 |
| AC-31 | 从零部署无旧依赖；一键初始化脚本可搭建宿主 | §E 历史：`tool/init_host.ps1` 端到端 EXIT 0 | **通过（子集）** | 仅本机 `127.0.0.1` 回退验证；真实 tailnet 探测未测 |
| AC-32 | 图片/文件给 AI 上下文提示；草稿持久化；群主可转让；通话字幕开关不落历史 | 基线群主转让后端（REQ-023） | 部分（内部能力） | 图片/文件上下文提示、通话字幕未实现；草稿仅客户端纯 Dart（未接外壳） |
| AC-33 | S1/S2 路由；S1 秒回不写记忆/事实；衬垫/拟人延迟可关；不确定升级 S2 | 默认回复链接入 M07：简单消息梗/规则 S1 直答不调用 S2、复杂消息衬垫 + 1–4s 延迟 + S2、每 AI 开关经 CAS 持久化（REQ-069，`brain_owner_liveness_test`/`brain_liveness_host_test`） | **部分（已接入本人私聊自动回复链）** | 群聊 S2、S1 token 计费、B1 耗尽纯规则接线、预算观与客户端开关 UI、真实 provider/真机验收未完成；S1 不写记忆由既有“仅采集 owner 文本”保证，未新增自迭代/记忆消费 |
| AC-34 | 梗库三层命中失效；新梗入收件箱；领域卡组 ≤500 字不落历史；领域外说不熟 | 梗库通用层（内置 12 条）命中接梗、领域卡组单轮注入 ≤500 码点且不落历史、超额重试一次（REQ-069，`brain_owner_liveness_test`/`brain_content.dart`） | **部分（通用层已接回复链）** | 用户/圈内/个人梗持久化与共享、T1 入册、AI 新梗提议收件箱、embedding 语义检索、operator 领域卡维护/RSS、unfamiliar 生产数据与客户端 UI 未完成 |
| AC-35 | token 五层降级；缓存复用；预算观面板；闲聊消耗较基线下降可量化 | 基线预算/用量内部账本（REQ-015/044/045/051） | 部分（内部能力） | 缓存复用、预算观面板、对比基线量化未做 |

---

## C. CR-01～CR-12

| 编号 | 功能 | 结果 | 缺口 |
|---|---|---|---|
| CR-01 | 灵魂画布（实时共创画布） | 未实现 | 产品未交付 |
| CR-02 | 时间胶囊 | **部分（首片：宿主+客户端）** | 加密胶囊、到期投递、取消与客户端列表/创建/到期查看已交付（REQ-068）；无照片/语音胶囊、AI 自选时机条件、投递推送通知；投递依赖既有已同意私聊 |
| CR-03 | 关系周报与年度报告 | **部分（基础切片）** | M09 `ReportsService`：按期生成/范围过滤/预算门/可选信；分享图/水印/UI/默认装配未接 |
| CR-04 | 情绪天气 | 未实现 | 产品未交付 |
| CR-05 | 双人小剧场（角色扮演） | 未实现 | 产品未交付 |
| CR-06 | 共同目标（习惯打卡） | **部分（首片：宿主+客户端）** | 每日目标、服务端打卡/streak/7 天窗口、归档与客户端目标页已交付（REQ-067）；仅每日目标、无 AI 教练提醒/模型周复盘/日程拆解/通知 |
| CR-07 | 深夜电台 | **部分（基础切片）** | M09 `RadioService`：定时生成/离线缓存语义/预算/音色档案；真实 TTS/客户端/默认装配未接 |
| CR-08 | AI 群主持人 | 未实现 | 仅有群 AI 限流配置（REQ-024），不构成主持行为；主路径未交付 |
| CR-09 | 生成式礼物 | 未实现 | 产品未交付 |
| CR-10 | 记忆博物馆 | 未实现 | 产品未交付 |
| CR-11 | 语音信箱 | 未实现 | 产品未交付 |
| CR-12 | 便利贴（她的备忘） | 未实现 | 产品未交付 |

---

## D. 汇总

- **本票 fresh 新证据（§A3）**：新增 host 验收回归 9/9；既有 PR#68/PR#69 host 测试 75/75；
  既有 client_kit Live2D 包测试 59/59。据此 AC-11/13/24/25/26 记为“部分（已实现，待实机）/
  部分（包校验+参考契约）”，AC-16 记为“部分（外壳已实现，待实机）”。
- 历史 §A/§A2：AC-01（子集）、AC-14/15/22/23/27/29（基础切片）、AC-31（子集）。
- AC-10/17/18/19/20/32/33/34/35 等为“部分（内部能力/子集，多数未本票重跑）”；其余 未覆盖/未实现。
- CR-01～CR-12：仅 CR-03/CR-07 有宿主基础切片，其余 未实现。
- 本矩阵**不构成产品验收通过**；真实厂商连通、真机渲染/端侧行为均为**待实机验证**，不是通过。
- **M14 增量（见 §F）**：`GET /api/v1/friends`、`GET /api/v1/lifecycle/cleanup/preview` 已验证
  （host 单测/真 SQLite + 默认装配断言）；客户端联系人/创作/语音/附件查看/Settings 分组/清理预览
  为 widget/loopback 已验证、**待真机**；附件列表的合并后复核见 §F.3。
- **M15 增量（见 §G）**：通话读取、宿主通知、离线受信链回归、live 测试辅助与诊断面板已合并；
  客户端收件箱接线待解决 PR #116 冲突，好友接受/拒绝尚未交付。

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
  真实厂商、真实后端数据、通知/托盘/自启动等端侧行为仍属**待真机验证**。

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
| 客户端接线/会话 | M11 规则 8 | runtime 按会话创建离线 repository/source（账号级加密 persistence、动态 api/isOnline 闭包、切换/登出/锁屏 epoch 重建）；`_performRefresh` 在 `_online=true` 且 shell.flush 后按序 flush 两类队列（瞬态不打回离线；replay 在逐会话 canonical sync 之后，修复与既有聊天收敛时序的窄竞态）；`shell_app` 动态/3D 入口改为认证+缓存可用（不再要求 connection），session 失效清空；`saveOwnVilla` | 集成 `runtime_offline_moments_test`/`runtime_offline_world_test`（离线重启→缓存可见→离线写→恢复在线幂等补发；重复 refresh 不重复）；壳层相关测试更新。Lead 最终树独占全量 `flutter test --no-pub --timeout=180s`：**1827 passed / 3 skipped / 3 failed（16:49）**；3 个失败均为 `main 58bf0fd9` 基线同样失败的既有环境问题（`message_favorite_action_test:169`、`runtime_voice_playback_test:413`、`voice_message_playback_test:164`；baseline 独立复跑 `+39/-3` 对照），本工单引入的 `runtime_group_test` replay 竞态已由 `18daf31` 修复并在最终树通过；`flutter analyze --no-pub` → No issues found | **已实现并自动化验证（运行时级）**；own-AI 目录自动刷新仅在 Android（桌面按需 `loadOwnAi()` + 账号快照 `ownAiAccounts` 持久化/恢复）；Windows/非 Android 仍为既有 `FilePersistence` 明文；未真机 |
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
| AC-13 | 宿主通话管线（WS Bearer/归属、ringing→active、30s 未接、ASR→LLM→固定音色 TTS、打断三项清理与 `中途被打断` 标记、字幕不落历史、`kind=card` 摘要卡与幂等、原音视频不落盘）由 `call_media_test` 等覆盖；视觉帧双端校验、临时上下文、未配置诚实降级由 `vision_guard_test`/`call_media_test` 视觉用例覆盖；客户端通话页状态机/字幕开关/视觉开关由 fake stream/media widget 测试与 headless 截图覆盖 | **部分（子集）**：语音管线/打断/字幕/摘要卡/视觉隐私子集已验证；**不是**完整 AC-13 | 真实 Tailscale 真机通话、AEC/回声消除、真机音频输出与音频路由、相机权限全场景；真实视觉模型未配置（默认 `unavailable`）；未真机 |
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
- Windows 客户端通话/工作台/语音房入口不提供（继续暂停；宿主仍可作服务器）。
- 客户端全量套件不在 CI（`tool/check.ps1` 不含 client_flutter），本票自行运行并记录。


## M. 阶段六增量：群聊协作工具、闪照与语音消息转写（2026-11-30，ticket phase-group-moments-6c49debddef9）

> 产品代码基线 `origin/main 478a4ac`（PR #205 合并后的 main，含阶段五人格框架 v2.1 与阶段七语音通话）。本票交付 8 项群聊/媒体能力：群投票、群接龙、群待办、群相册、群文件、群日历（联动 FR-53 约定引用）、闪照（FR-20/C-6）、语音消息 + 转写（FR-19 子集）；Android 保持独立运行、Windows 客户端继续暂停；开发与测试静音。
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
| 语音消息 + 转写 | FR-19 子集；NFR-06 | Android `VoiceRecorder.kt`（AudioRecord 16kHz 单声道 16-bit PCM+WAV 头 ≤60s、RECORD_AUDIO 运行时权限）；发送/播放复用既有附件上传与播放通道；`VoiceTranscriptionApi` 复用宿主 `/voice/transcription`（16kHz WAV ≤2MiB/≤60s，不落盘）；宿主语音附件 mime 增加 audio/wav | 客户端 `voice_message_recording_test`/`message_voice_wav_test`/`voice_transcription_api_test`/`voice_transcription_ui_test`/`runtime_voice_transcription_test` 28/28；宿主既有语音回归 80/80；host_smoke ASR 诚实 503（未配置厂商） | **已实现并自动化验证（假原生通道/组件级）**；格式为 WAV PCM 非 AAC-LC 48k m4a；波形/变速/续播记忆未做；转写仅 WAV 行、仅内存展示、不进模型上下文；真机录音未验 |
| 群工具 Hub/接线 | M11 规则 8；用户硬约束 Android 独立运行 | 群会话聊天页 `open-group-tools` → Hub 六入口；所有新页仅认证+在线+未锁屏可用，每次 await 复核会话；离线/锁屏诚实不可用；不新增离线队列、不本地伪造权威结果 | 客户端 `group_tools_hub_test` 8/8、全量套件对照；`flutter analyze --no-pub` No issues；模拟器安装启动截图 | **已实现并自动化验证（组件/运行时级 + 模拟器）**；无实时推送；未真机 |
| 真实宿主 HTTP 冒烟 | 交付要求：真实数据链路 | `verify/host_smoke.py`（setup/test/stop/status，一次性数据目录+端口 18188，70+ 检查：权限 404、关闭 409、闪照焚毁、ASR 诚实 503、审计无正文） | **77/77 通过（真实宿主进程 + 真实 HTTP，修订 d90a15e）**；证据 `verify/host-smoke/` | **已验证（宿主 HTTP 级）**；非客户端 UI E2E；客户端模拟器对宿主冒烟另见 emulator 记录 |
| Before/After 证据 | 交付要求：UI 改动同场景对比 | headless 390×844/DPR1/浅色、真实 widget + 合成数据；Before = `fa83b0a` 基线 worktree 同驱动；After = 本分支 | `apps/client_flutter/evidence/group-tools/`（Before/After 聊天页、Hub、六页、闪照、语音控件 18+ 张 PNG + README SHA-256）、`evidence/flash-photo/`、`evidence/voice-transcription/`；模拟器基线/候选截图与 logcat | **已提供**（headless + 模拟器；真机缺失，如实记录） |

**本表未做/未验证**：真机（HUAWEI <redacted-device> 测试机开发期间从 adb 消失，最终未连接）；真实客户端 UI 对真实宿主的完整端到端（仅宿主 HTTP 冒烟 + 模拟器启动/部分截图）；朋友圈图片/语音动态、AI 自主发动态审批、FR-28 分享链路、FR-29「那年今天」；群精华/群管理员/群话题扩展；实时 WebSocket/推送；语音 AAC-LC 格式与波形/变速；闪照截屏检测；客户端全量套件不在 CI（`tool/check.ps1` 不含 client_flutter），本票自行运行并记录；Windows 客户端继续暂停。以上缺口不因本表而关闭。

## N. 阶段九增量：CR-12 便利贴（2026-12-01，ticket phase-remaining-gaps-0f846251d53f）

> 基线 `origin/main 5e34d72`（PR #206 合并后的 main；本分支从 e0ba51d 起步、同 tree）。本切片交付 CR-12 宿主 + Android 纵向主路径：规则候选→FR-56 收件箱确认→聊天顶部/目标板、到期页面位点、一键清空 CAS、升级 FR-53 candidate；Android 账号分区加密离线缓存、离线清空待同步、写后缓存、离线 canonical 证明、锁屏 route dismiss。Windows 客户端继续暂停；开发/测试静音，无模型调用、付费服务、真实用户数据或密钥。
>
> 证据：宿主真实 SQLite+AES+认证 HTTP；Android widget/runtime fake（含真实路由级锁屏测试）；Before/After 为 headless Flutter render（不是真机）。缺口不因本表关闭。

| 项 | 规格 | 实现 | 本次验证 | 状态与缺口 |
|---|---|---|---|---|
| 宿主 CR-12 | v4.2 CR-12；FR-53/56；NFR-07/08 | Migration 812；StickyNoteService/Observer/Module；六个认证路由；审计无正文；StickyInboxPort；默认装配；grant stamp 复核、问句分类拒绝、upgrade 二阶段 state/content/expiry 校验 + 同事务重读 candidate | `sticky_service_test` 16、`sticky_routes_test`（含 MessagesModule owner-DM 端到端）、`sticky_inbox_port_test`；宿主定向（含 host_models_assembly/host_test）**74 passed**；`dart analyze --fatal-infos` No issues | **已实现并自动化验证（宿主/SQLite/HTTP）**；仅显式规则、无模型抽取/系统通知；upgrade 受 FR-53 标题/时间范围限制；两阶段未做真实崩溃注入 |
| Android API/仓储/UI | v4.2 CR-12；NFR-03/07/09；Android 独立运行硬要求 | StickyApi 严格解析/limit 100；宿主达到 100 后第 101 条确认 conflict、不静默生效；OfflineStickyRepository account+AI Keystore 分区、clear 队列、CAS/operation 幂等、损坏 fail-closed、applyNote；目标板/收件箱/聊天 banner；离线 own-AI 目录；canonical 成员对持久化；`JySessionDismiss` + sessionActive 锁屏 route dismiss | 新增/受影响客户端定向 **67 passed**（含 100 条边界、真实 Settings 离线路径、banner/目标板路由锁屏、既有 companion）；`flutter analyze --no-pub` No issues；修复前全量 **2255 passed / 3 skipped / 0 failed**（32:54），修复后局部改动由 67 项定向覆盖、未再跑 33 分钟全量 | **已实现并自动化验证（组件/运行时级）**；未真机；`stickyDirectMembers` best-effort；离线仅清空入队，批准/修改/升级在线 |
| Before/After | 交付要求：同场景/viewport/theme | Before = e0ba51d（与 main 5e34d72 同 tree）worktree；After = 本 PR 产品 UI（worktree snapshot blob 625b734b…） | 7 组 capture 命令 **11 passed / 0 failed**，13 PNG；390×844/DPR1/浅色主对比 + 目标板 7 态/深色/大字号；哈希/复跑/限制见 `apps/client_flutter/evidence/sticky-phase-nine/README.md` | **已提供（headless widget render，非真机）**；新增目标板/banner/generic 基线不存在，未伪造 Before；首页两帧均页首同锚点 |
| 全量门禁 | 仓库 CI | `tool/check.ps1` + Flutter 全量 | 安卓修复前全量 2255/3/0；本次修复定向 67。宿主本机全量曾暴露 2 项新增模块/迁移期望清单失败，已修复并单跑 `host_models_assembly 17 + host_test 28 + sticky/companion 46` 全过；本机在线 `tool/check.ps1` 因无网络卡在 `pub get`，长尾全量以 PR CI 最终结果为准 | 以 PR CI 最终结果为准；不把本机定向或离线等价检查当作 CI 通过 |
| Android 构建 | 可安装产物 | debug APK | `flutter build apk --debug --no-pub` 成功 446.9s，**163,264,191 B**，SHA-256 `BADBBDE7D2326D268E0BDB5BE02CF4F4E78481F0F02765C285BE37A4C33D78C5` | **构建通过**；无设备连接，未做安装/真机交互 |

**明确未做/未验证**：真机/模拟器对真实宿主的完整 E2E；系统通知/后台调度；模型自然语言抽取；FR-53 范围外的便利贴升级（400 保留 note）；upgrade 真实进程崩溃注入；`stickyDirectMembers` 写失败场景的离线 banner；Windows 客户端 UI；CR-04/10、FR-25 群话题。AC-27 仍为部分，不能据此声明完整 CR-12 或全产品验收。

