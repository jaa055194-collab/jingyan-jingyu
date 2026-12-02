# 完整版真机验收证据（Android 真机 · 2026-12-02）

对应工单：完整版真机验收（`docs/acceptance.md` §Q，ticket `device-acceptance-final-284c834bcd36`）。
范围：**单台 Android 真机**（HUAWEI <redacted-device> / Android 12）上的完整版安装包验收；宿主为本地全新初始化的隔离实例，
手机经 `adb reverse` 回环连接（非 tailnet）。本目录是 §Q 的证据索引，只覆盖真机可证明的子项，**不代表 AC/CR 全产品验收**。

## 0. 结论

- 修订：最终 `main` `d2585e5aa1dc67b29198dc130a0a8ee5eb5c571c`（tree `f09ff8a5f07401875bc8cbfd1db17a7ba2b6abc4`，= `b1e2eda` + PR #223 merge）。
  构建来自本地重建 merge `1c7eca3674286fe9759baa782c0a39752e5ace3e`（GitHub 拉取不稳），**tree 与官方一致**。
- APK：`205,980,024` B，SHA-256 `90E6C7E06196D1FA42859DFDE4A317F19BB7F6537EBB791AF9BDE6F3B3FC0916`；clean install `versionName 1.0.1 / versionCode 2`，`firstInstallTime 2026-12-02 17:11:11`。
- **D1 真机 After：PASS**（首会话动态为正常空态，无“当前未连接宿主”）。
- **D2 真机 After：FAIL（复现）**（翻历史后发送新消息，DB 已落库但列表不回到最新端）；**D3 真机 After：PASS**（标题单行省略、状态横排、按钮内联）。
- **CR-04：PASS**（客户端卡片 + 手选 + 三开关 + 宿主持久化；重启后仍在）；**CR-03：PASS（fixture）**，同时发现**新缺陷 D-NEW-1**（分享图文件名被追加 `.json`）。
- **CR-12 便利贴：SKIPPED**（无中文输入通道）；**S09 群投票：SKIPPED**（时间原因）；S11/S17 为 PASS/CHECK（只验到首帧/断链恢复）。
- 静音：全程未播放任何声音；Ringer=SILENT（int/ext）、DND=NO_INTERRUPTIONS、可静音流=Muted+0、`media_session` 0 会话；平台钳制流如实记录；**未验证物理可听性**。
- 状态：本目录不升级任何 AC/CR；§B 仍通过（限定）2 条（AC-02、AC-31）+ 部分 32 条 + 未实现 1 条（AC-12），§C 12 条全部部分，AC-27 仍部分。真实 API 静音补测（§Q.10）也不升级状态：文字宿主侧 PASS/设备触发 FAIL（D-NEW-2）、豆包 TTS/ASR 宿主静音 PASS，Windows 客户端移出范围。

## 1. 修订与构建身份

| 项 | 值 |
|---|---|
| 最终官方 main / tree | `d2585e5aa1dc67b29198dc130a0a8ee5eb5c571c` / `f09ff8a5f07401875bc8cbfd1db17a7ba2b6abc4`（PR #223 merge，parents `b1e2eda` + `181b0d4`） |
| 本地构建 HEAD / tree | `1c7eca3674286fe9759baa782c0a39752e5ace3e`（本地重建 merge；tree 与官方一致，按 tree 等价记录） |
| 创意细节 PR | #223（CR-04 情绪天气条、CR-03 分享图） |
| 宿主 revision | 同一最终 tree `f09ff8a5`；`apps/host/bin/server.dart` 默认装配（`generationEnabled=false`/`enableTimer=false`，影响 CR-03） |
| 构建命令 | `flutter pub get` → `flutter build apk --debug`（ticket 本地日志） |
| APK 字节 / SHA-256 | `205,980,024` / `90E6C7E06196D1FA42859DFDE4A317F19BB7F6537EBB791AF9BDE6F3B3FC0916` |
| 包名 / 版本 / firstInstallTime | `com.jingyu.client_flutter` / `1.0.1 (2)` / `2026-12-02 17:11:11` |

## 2. 设备、宿主与连接拓扑

| 项 | 值 |
|---|---|
| 设备 | HUAWEI <redacted-device>（序列号不入库），Android 12 / SDK 31，arm64-v8a |
| 屏幕 | 1176×2400 物理像素 @480dpi（逻辑约 392×800），`font_scale 1.0` |
| 宿主 | ticket 本地全新 `host-data`（`tool/init_host.ps1` 初始化；旧演练数据另行归档），`127.0.0.1:18981`，health `{"status":"ok"}`（开始/结束复核） |
| 连接 | `adb reverse tcp:18981 tcp:18981`（USB 回环）；**非 tailnet/HTTPS**；结束时仍生效 |
| 采集时间 | 2026-12-02 17:11–18:26（Asia/Shanghai），执行者 `device-runner` |
| 证据根 | 主证据（99 个文件）+ `provider-verify/`（25 个文件 + 独立清单）；ticket 本地全量证据 245 项（含未提交文件） |

## 3. 分场景结果（S00–S19）

> 本表是 ticket 全量结果（`results.md`）的摘录，证据列只列**本目录已提交**的文件；未提交的日志/截图保留在 ticket 本地。

| 场景 | 结果 | 本目录证据 | 备注 |
|---|---|---|---|
| S00 预检与干净安装 | **PASS** | `screens/00-launch.png`、`logs/00-preflight.txt`、`logs/00-package.txt` | firstInstallTime 17:11:11；APK SHA 与 Lead 给定一致 |
| S01 邀请码注册→通知→形象→shell | **PASS**（脚本重试 1 次） | `screens/01-avatar-step.png`、`screens/01-shell-home.png`、`logs/01-db-accounts.txt`、`logs/01-db-invite.txt`、`logs/01-registration-retry.log` | 账号 FinalQA；邀请码 `used_count=1`；首次脚本尝试未创建账号/未消耗邀请码；**未纳入含邀请码的表单截图/uidump** |
| S02 D1 首会话动态 | **PASS** | `screens/02-d1-moments-after.png`、`screens/02-d1-moments-after-refresh.png`、`ui/02-d1-moments-after.xml`、`logs/02-d1-moments.log` | 无「当前未连接宿主」；空态 + 刷新可用 |
| S03 创建自有 AI 账户 | **PASS**（脚本重试 1 次） | `logs/03-s04-ai-account.log`、`logs/03-db-accounts-retry.txt` | AI 账户 AhJing；创建截图未纳入（体积/隐私裁剪） |
| S04 授权主人私聊 + canonical 1:1 + 重启持久 | **PASS** | `screens/04-own-ai-consent-enabled.png`、`screens/04-direct-chat-open.png`、`screens/04-relaunch-shell.png`、`logs/04-db-grant.txt`、`logs/04-consent-direct-chat.log` | `owner_ai_direct_grants.enabled=1`、`conversation_id` 非空；重启后仍在线、`打开私聊` 仍在 |
| S05 CR-04 情绪天气 | **PASS** | `screens/05-mood-initial.png`、`screens/05-mood-picked-sunny.png`、`screens/05-mood-allow-toggles.png`、`screens/05-mood-disabled2.png`、`screens/05-mood-reenabled3.png`、`screens/05-mood-persisted-after-relaunch.png`、`ui/05-mood-initial.xml`、`ui/05-mood-picked-sunny.xml`、`ui/05-mood-sheet.xml`、`logs/05-db-mood-final.txt`、`logs/05-mood-retry.log` | 手选晴落库；settings 1/1/1；关闭/重开正确；重启后 `你：晴 · AhJing：未记录` |
| S06 CR-12 便利贴（可选） | **SKIPPED** | — | `adb shell cmd clipboard` 在 EMUI 不可用、`input text` 不支持中文；无法输入显式前缀，按计划如实跳过（未伪造） |
| S07 群创建 + D3 窄屏头部 | **PASS** | `screens/07-d3-group-header-after.png`、`screens/07-d3-group-more-menu.png`、`ui/07-d3-group-header-after.xml`、`logs/07-08-group-d3-d2.log` | 标题单行省略；`已连接` 横排；`群工具`/`更多` 内联；`更多` 菜单 4 项 |
| S08 D2 发送自动跟到最新 | **FAIL（复现）** | `screens/08-d2-history-before-send2.png`、`screens/08-d2-after-send-visible2.png`、`screens/08-d2-after-send9-no-scroll.png`、`ui/08-d2-history-before-send2.xml`、`ui/08-d2-after-send9-no-scroll.xml`、`logs/08-d2-strong.log`、`logs/08-d2-defect-note.txt`、`logs/08-db-messages-strong.txt` | 翻历史后发送 Hello-final-8/9：DB n=9 已落库，6s 后视口仍停历史（1-4/2-5），最新消息不可见；重进会话才显示 7-9 |
| S09 群投票（可选） | **SKIPPED** | — | 时间原因未执行；不写通过 |
| S10 朋友圈发布/删除 | **PASS**（脚本重试 1 次） | `screens/10-moments-published2.png`、`screens/10-moments-deleted2.png`、`logs/10-db-moments-after-publish2.txt`、`logs/10-db-moments-after-delete2.txt`、`logs/10-moments-retry.log` | 发布 1 行（visibility=friends）→ 删除后 DB 0 行；删除确认截图未纳入（体积裁剪） |
| S11 世界 3D 街区（WebView） | **PASS/CHECK（首帧）** | `screens/11-street3d-rendered.png`、`logs/11-world3d.log`、`logs/11-gfxinfo-street3d.txt` | WebView 首帧渲染成功、无失败面板、可返回；**30fps/寻路/宿主权威移动未验**；别墅本机保存未完成（未写通过） |
| S12 应用锁 PIN | **PASS** | `screens/12-applock-enabled.png`、`screens/12-lock-screen.png`、`screens/12-unlocked.png`、`screens/12-applock-disabled.png`、`ui/12-lock-screen.xml`、`logs/12-applock-retry.log` | 启用→HOME 后重开必上锁→PIN 解锁→关闭；锁屏截图不含 PIN |
| S13 CR-03 报告/分享图 | **PASS（fixture）+ 缺陷 D-NEW-1** | `screens/13-report-list-refreshed.png`、`screens/13-report-annual-detail.png`、`screens/13-share-sheet.png`、`screens/13-share-save-picker-crop.png`、`screens/13-share-saved.png`、`artifacts/13-share-annual.png`、`ui/13-share-sheet.xml`、`ui/13-share-saved.xml`、`logs/13-db-seed.txt`、`logs/13-db-reports-seeded.txt`、`logs/13-share-verify.txt`、`logs/13-cr03-reports.log` | PNG 有效（1080×2010，SHA-256 `54FA9147…`），水印人工目检清晰；文件名缺陷见 §4.2 |
| S14 AI 配置读取 | **PASS** | `screens/14-ai-config-read2.png` | 如实显示「未绑定」「该 AI 尚未初始化人格」，无乐观文案 |
| S15 插件中心/市场空态 | **PASS** | `screens/15-plugin-center-empty.png`、`screens/15-plugin-market-empty.png` | 空态正确；未安装/未运行插件 WebView |
| S16 手机本机模型页 | **PASS** | `screens/16-local-model.png` | 「当前：远程 API」「尚未下载模型权重」、Qwen2.5 0.5B 信息、许可与来源；**未点下载** |
| S17 离线（reverse 断链）+ 重启 | **PASS/CHECK** | `screens/17-offline-state.png`、`screens/17-relaunch-offline.png`、`screens/17-online-restored.png`、`ui/17-offline-state.xml`、`logs/17-reverse-state.txt`、`logs/17-offline-persistence.log` | 断链后刷新无伪造成功；重启保持登录态/会话；恢复 reverse 回在线；未观察到强离线横幅（以实际 UI 为准） |
| S18 性能/稳定性（描述性） | 已完成（描述性） | `logs/18-gfxinfo.txt`、`logs/18-meminfo.txt`、`logs/18-process.txt`、`logs/18-logcat-crash.txt`、`logs/18-19-perf-silence.log` | 见 §6；crash buffer 中的 FATAL 均为 uiautomator 工具进程，无本 App 崩溃；ANR 0 |
| S19 终检静音 + 封口 | **PASS** | `logs/audio-pre.txt`、`logs/audio-post.txt`、`logs/audio-pre-summary.txt`、`logs/media-session-pre.txt`、`logs/media-session-post.txt`、`logs/zen-pre.txt`、`logs/zen-post.txt`、`logs/logcat-audio-grep.txt`、`logs/19-silence-verify.txt`、`logs/19-reverse-final.txt` | 见 §5；邀请码泄漏扫描 CLEAN |

## 4. D1 / D2 / D3 After（#221 真机闭环）

> Before 均为**真机截图**（历史构建；仓库内 `../device-fixes/before/`）。After 为本次**最终 APK 真机截图**，不是 headless。

| 缺陷 | Before（真机，仓库既有） | After（本次真机，本目录） | 结论 |
|---|---|---|---|
| D1 首个会话动态显示「当前未连接宿主」 | `../device-fixes/before/device-before-d1-moments.png` | `screens/02-d1-moments-after.png`、`screens/02-d1-moments-after-refresh.png` | **PASS**：正常空态，无断连文案 |
| D2 发送后停在历史、新消息在视口下方 | `../device-fixes/before/device-before-d2-third-sent.png` | `screens/08-d2-history-before-send2.png`、`screens/08-d2-after-send-visible2.png`、`screens/08-d2-after-send9-no-scroll.png` | **FAIL（复现）**：见 §4.1 |
| D3 窄屏群头部标题/状态竖排 | `../device-fixes/before/device-before-d3-group-header.png` | `screens/07-d3-group-header-after.png`、`screens/07-d3-group-more-menu.png`、`ui/07-d3-group-header-after.xml` | **PASS**：标题单行省略、状态横排、按钮内联 |

### 4.1 D2 缺陷细节（本次发现，未修复）

- 步骤：群聊发送 Hello-final-1..7（DB 均落库）→ `input swipe` 翻到历史（确认 Hello-final-7 不在视口）→ 输入并发送 `Hello-final-8`（随后精确复现再发 `Hello-final-9`）。
- 实际：发送成功且 DB `messages` 计数 8→9（`max_seq=9` 连续），但发送后 1.2s/3s/6s 视口仍停留历史（可见 Hello-final-1..4 或 2..5），`Hello-final-8/9` 不可见；重新进入会话后才显示 Hello-final-7..9。
- 结论：**D2 在最终构建仍复现 FAIL**；不把“输入框清空/消息落库”当作 D2 通过。本票**未修改产品代码**。
- 证据：`screens/08-d2-*`、`ui/08-d2-*`、`logs/08-d2-strong.log`、`logs/08-d2-defect-note.txt`、`logs/08-db-messages-strong.txt`。

### 4.2 D-NEW-1 缺陷细节（本次新发现，未修复）

- 现象：报告详情 →「生成分享图」→「保存 PNG」→ Android 系统保存器默认名被追加 `.json`，系统再按 `image/png` 追加 `.png`，最终落盘 `鲸言鲸语-分享图.png.json.png`；App 状态文本回显同名。
- 影响：文件内容仍是**有效 PNG**（可正常分享），但扩展名错误（`.png.json.png`），影响体验与可预期性。
- 根因（只读定位）：`apps/client_flutter/android/app/src/main/kotlin/com/jingyu/client_flutter/MainActivity.kt:508-514` 的 `sanitizeBackupName()` 对 PNG 未豁免，无条件补 `.json`。
- 证据：`screens/13-share-save-picker-crop.png`（系统保存器文件名栏）、`screens/13-share-saved.png`（App 回显）、`logs/13-share-verify.txt`（`filename_defect` 记录、PNG 校验）。

## 5. 静音与无音频证明

| 检查项 | 验收前 | 验收后 | 文件 |
|---|---|---|---|
| Ringer mode | `SILENT`（internal/external） | `SILENT`（internal/external） | `logs/audio-pre.txt`、`logs/audio-post.txt` |
| zen/DND | `ZEN_MODE_NO_INTERRUPTIONS` | `ZEN_MODE_NO_INTERRUPTIONS` | `logs/zen-pre.txt`、`logs/zen-post.txt` |
| 可静音流（SYSTEM/RING/MUSIC/ALARM/NOTIFICATION/SYSTEM_ENFORCED/DTMF） | `Muted: true` + `streamVolume: 0` | `Muted: true` + `streamVolume: 0` | `logs/audio-pre-summary.txt`、`logs/19-silence-verify.txt` |
| `media_session` | 0 会话 | 0 会话 | `logs/media-session-pre.txt`、`logs/media-session-post.txt` |
| logcat 播放相关 grep | — | 无本 App 播放事件（空文件） | `logs/logcat-audio-grep.txt` |

- 平台钳制（如实记录，不掩盖）：`STREAM_VOICE_CALL`(15)、`STREAM_BLUETOOTH_SCO`(12)、`STREAM_TTS`(6)、`STREAM_ULTRASOUND`(5)
  在 HUAWEI/EMUI 上无法用 shell 置 0；本验收路径**不触达**通话/TTS/蓝牙 SCO/超声，DND 拦截来电铃声；**不写“所有音频流已静音”**。
- 全程未点击朗读/试听/播放/语音/录音/通话/群语音房；未按音量键、未改 DND/ringer。
- **未验证物理可听性**：按要求全程不播放，无法也不应验证“能不能听到”。

## 6. 性能与稳定性（描述性，不设通过阈值）

| 项 | 原始值 | 文件 |
|---|---|---|
| gfxinfo（reset 后一轮切页/刷新） | `Total frames` 10；`Janky frames` 0（0.00%）；50th 7ms（样本很小，仅描述） | `logs/18-gfxinfo.txt` |
| meminfo | `TOTAL PSS` 341,603 KB；`TOTAL RSS` 480,420 KB；`TOTAL SWAP PSS` 224 KB | `logs/18-meminfo.txt` |
| crash buffer | 155 行；4 个 FATAL **全部为 `com.android.commands.uiautomator` dump 工具进程**（UiAutomationService 重复注册，由高频 dump 触发），**无 `com.jingyu.client_flutter` 崩溃** | `logs/18-logcat-crash.txt` |
| ANR | `ANR in com.jingyu.client_flutter` 0 命中 | `logs/18-process.txt`、`logs/18-19-perf-silence.log` |
| 进程 | 存活（pid 5748） | `logs/18-process.txt` |

- 项目未定义性能预算：只记录原始数字与“无本 App 崩溃/无 ANR”，不与前票基线做通过性对比（前票 PSS 343,681 KB 仅作背景）。

## 7. CR-03 披露（fixture 数据 + 生成链限制）

- 默认宿主装配 `ReportsService(generationEnabled:false)`、`ReportsModule(enableTimer:false)`，`bin/server.dart` 无生成路由
  → **生产宿主不会自行产生报告行**。
- 本次按 Lead 批准的 **G5**，在 `host-data/host.sqlite` 的 `creative_reports` 写入 **2 行 fixture**（annual/2026、weekly/2026-11-30，
  status=generated，`report_json` 为合成 JSON）；脚本 `scripts/seed-reports.js`（ticket 本地），记录 `logs/13-db-seed.txt`、`logs/13-db-reports-seeded.txt`。
- 真机验证到的是：**真实宿主 HTTP GET 读取 → 生产 widget 渲染 → Android 系统保存器落盘 PNG** 这一段；
  **按期生成（周日 21:30/年度）、活动生产者、逐用户时区/预算、生成后授权复核未验证**；信件文案不是模型输出。
  **仅 CR-03 使用 fixture；mood/sticky/grant/account 等一律未用 SQL 伪造。**
- 分享 PNG 校验：`artifacts/13-share-annual.png`，172,406 B，SHA-256 `54FA9147E949C879A2E60ED2EBD5A5107BDE32AFFD91A21084CF080888FFC9DB`，
  PNG 签名 `89 50 4E 47 0D 0A 1A 0A`，IHDR 1080×2010；水印「由鲸言鲸语生成 · 仅统计已授权范围」人工目检清晰可读。

## 8. 限制与未覆盖（诚实边界）

1. 本目录仅 **Android 单设备（HUAWEI <redacted-device> / Android 12）**，不等于双端/Windows/多设备/真实 tailnet（`adb reverse` 环回，非 Tailscale）。
2. **音频类**（AC-11/AC-13/AC-21、真实 TTS/ASR/朗读/播放/通话/语音房/AEC）未验证，且全程静音禁止触发。
3. **真实模型/Provider**（AC-10/AC-33/AC-35、CR-05 Narrator）未配置、未验证；S14 仅只读显示未绑定/未初始化人格。
4. **CR-03 按期生成/真实活动生产者**未验证（fixture 已披露）；**CR-04 情绪推断/AI 天气生成/关怀生产**未实现，AI 天气「未记录」是正确行为；**CR-12 便利贴**因无中文输入通道 SKIPPED，模型抽取/通知未验。
5. **D2 自动滚动**在最终构建**仍复现失败**（§4.1）；**D-NEW-1** 分享图文件名缺陷（§4.2）；两者均未修复。
6. **S09 群投票**时间原因 SKIPPED；**S11** 只验 WebView 首帧/可返回，未验 30fps/寻路/宿主权威移动/拜访，别墅本机保存未完成。
7. **AC-16 通知/托盘/自启/保活、原生分享 Intent、系统通知正文隐藏**未验证；应用锁只验证 PIN 主路径，锁屏通知正文隐藏无消费者。
8. **备份/导出/加密恢复演练、图片/文件/相册上传、闪照、语音消息播放、Live2D/VRM 真机渲染、插件 WebView 运行、本机模型下载/推理**均未验证。
9. **未验证物理可听性**；平台钳制的流（VOICE_CALL/BT SCO/TTS/ULTRASOUND）未 0。
10. 首次脚本尝试（S01/S03/S10）因测试脚本 IME/返回键问题失败并已修正重试；**不影响**产品结论，过程记录保留在 ticket 本地（`logs/*-retry.log` 中的已提交部分）。

## 9. 文件清单与 SHA-256

- 提交版清单：`logs/sha256-list.txt`（格式 `字节数<TAB>SHA-256<TAB>相对路径`，覆盖本目录除该清单自身外的全部文件）。
- 关键文件：

| 文件 | 字节 | SHA-256 |
|---|---|---|
| `screens/00-launch.png` | 172,556 | `988E240234E55A44D8737F697DFA3080E1EFABECAF28A6F7F1F317411445DDA0` |
| `screens/02-d1-moments-after.png` | 155,216 | `30EFE85DE98FE01FC6ECFC6E9453E638C65F2A1E9A75302FA772410B0E445D44` |
| `screens/07-d3-group-header-after.png` | 153,117 | `5887631685B0AACFFF1F8295CF3ABCF2A6E0F2A12FF06D413B8F25087117CCF2` |
| `screens/08-d2-after-send9-no-scroll.png` | 153,585 | `865C93914C24FB2A991879A42EC5B6380C6F0E9C0FEB586E645BBFB2D91E3B5F` |
| `screens/13-share-saved.png` | 231,086 | `28ED64C51DD3430F04A9BE064252D266DCA2C0571D6F587D0436A85B7F84FF86` |
| `screens/13-share-save-picker-crop.png` | 16,094 | `196938CC11F9B9D4E1B8F92A3684C22F845172F022B3FCC62F7D2FFFD822703F` |
| `artifacts/13-share-annual.png` | 172,406 | `54FA9147E949C879A2E60ED2EBD5A5107BDE32AFFD91A21084CF080888FFC9DB` |
| 最终 APK（不在本目录） | 205,980,024 | `90E6C7E06196D1FA42859DFDE4A317F19BB7F6537EBB791AF9BDE6F3B3FC0916` |

- 截图均为 1176×2400 PNG（设备物理像素；`13-share-save-picker-crop.png` 为 1176×195 的裁剪图）。
- `ui/` 为与截图同名的 `uiautomator` dump（仅关键页；全量 dump 在 ticket 本地）。`provider-verify/` 有独立清单 `sha256-provider-verify.txt`（25 项），主清单 `sha256-list.txt`（98 项）不含补测文件，两者分开核对。

## 10. 隐私与脱敏说明

- 本目录**不含**邀请码、管理员/账户密码、bearer token、设备序列号；提交前对全部文本文件做了邀请码/口令/序列号/本机路径/主机名扫描：**CLEAN**。
- 脱敏/裁剪（仅此四处，均未改变结论）：
  1. `logs/00-preflight.txt`：`adb_devices` 序列号替换为 `<REDACTED-SERIAL>`，本机绝对路径替换为 `<ticket>`；
  2. `logs/19-db-final-summary.txt`：移除含主机名/设备名的 `device` 段，管理员账号 ID 替换为 `<admin-account-id>`；`logs/01-db-accounts.txt`、`logs/03-db-accounts-retry.txt`、`logs/03-s04-ai-account.log`、`logs/17-offline-persistence.log` 的 `device_name`（非 <redacted-device>）替换为 `<redacted-device>`、管理员账号 ID 替换为 `<admin-account-id>`；
  3. `screens/13-share-save-picker-crop.png`：系统保存器整屏截图会显示设备下载目录里其它 App 的文件（隐私），
     故只裁剪底部**文件名栏**（`鲸言鲸语-分享图.png.js…` + 保存按钮）；原图保留在 ticket 本地。
- 未提交含邀请码的表单截图/uidump；S01 只提交注册成功后的形象/shell 页（账号 ID 可见，非凭据）。`provider-verify/` 的 `text-provider-config.txt` / `voice-vendor-config-redacted.txt` 中 key 均为 `<redacted>`，无密钥。
- ticket 本地保留全量证据与 `sha256-all.txt`（245 项，含未提交文件）；本目录清单只覆盖已提交文件。

## 11. 真实文字/语音 API 静音补测（§Q.10）

补测时间 2026-12-02 19:20–19:55，证据在 `provider-verify/`（独立清单 `sha256-provider-verify.txt`），摘要：

- 文字真实 provider（`https://api.hcnsec.cn/v1`，model `auto`）：**宿主侧 PASS**（`completed`、`source=s2`、136 tokens），该回复在真机 canonical 聊天 seq3 可见（`device-text-before-send.png`）；设备触发的两次 S2 发送均 FAIL（上游 channel 抖动 + 用量对账保护），记录为 **D-NEW-2（未修复产品风险）**；上游曾返回 HTTP 500 `No available channel for model sensenova-6.8-flash-lite under group auto`。
- 豆包 TTS/ASR：**宿主侧静音 PASS**（TTS 96,516 B WAV / 3,013 ms / SHA-256 `75c4076e…`；ASR 转写匹配）；未播放、未验真机音频输出/AEC；客户端音色工作台仅截图（`device-voice-settings.png`），未点朗读/试听。
- 全程未播放声音；密钥仅环境变量注入，证据无 key。设备侧失败/超时证据：`device-text-reply.png`（红色 `TimeoutException after 0:00:15`）、`device-text-s2-reply.png`。
- Windows 客户端已由需求方删除、不再纳入验收范围（Windows 仅作为宿主）；D-NEW-2 只记录、未修改产品代码。

## 12. 诚实声明

本 README 及其证据**仅代表**最终构建（tree `f09ff8a5…`）在单台 HUAWEI <redacted-device>/Android 12 上的真机实测结果，
**不代表** AC-01～35 / CR-01～12 全产品验收，也不改变 `docs/acceptance.md` 中任何“部分/未实现”状态。
所有 PASS 均有对应截图+dump+（必要时）宿主 DB 校验；FAIL/SKIPPED 如实记录、不伪造；CR-03 数据为**验收夹具**并已披露；
全程未播放声音、未验证物理可听性。D2 与 D-NEW-1 两个缺陷均**未修复**，已在 §4 与本 README 中如实记录。
