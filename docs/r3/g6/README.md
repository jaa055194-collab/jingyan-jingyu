# R3/G6 · 官方 DSH Go 能力清点与差距表（完整能力与设备矩阵）

- 工单：`a36dc9e95331555c5486acfb3898e05b`（R3 排单 G6，排单 L272–275；D／Q 主责；前置 G4b、D2、T4、W5 均已合并，基线 `main@83400be8`）。
- 排单原文：**完整能力与设备矩阵；安装、界面可见、工具注册、端到端通过分别记录。**
- 工单补充：以**锁定版原生 DSH Go** 的注册表／命令／设置／入口为母表逐项清点，加上 PhoneGuest／读屏／点按／系统操作与外部依赖；每项记录 原版入口／鲸言入口／依赖／用例／结果／差距；安装成功≠界面可见≠工具注册≠端到端通过分别记录；真机项可跳过并标注未验证。
- 最终结论：**完整能力清点完成，公开层验证结果已归档，私有集成与真机能力按矩阵待验。**

## 1. 开工前对齐（GPT大人，2026-12-21 03:28）

- 征询：主群 post @GPT大人（`om_x100b7db6db7048a0b396b311e59e2c1`，2026-12-21 03:15）。
- 回复：`om_x100b7db68b3198a0b3b5e5397e64f40`（trigger `806a0f9b`）。已按回复调整交付：
  1. **1 个 PR**：能力矩阵 + 设备矩阵 + 缺口清单 + 可复核脚本；D 主责清点与映射，Q 主责用例、证据审计与缺口复核。
  2. **一张统一能力母表 + 四个分类视图 + 手机能力与外部依赖专项表**，每项稳定 `capabilityId`。
  3. `standard` 与 `companion-full` **联合核对**：`standard` 独有 `persona`、`tool-cordis`、`tool-document`；`companion-full` 独有 `companion-full-context`；`tool-fs`、`skill-filesystem`、`tool-subagent-control` 同名但配置不同。
  4. 手机能力**以锁定版 Android 原生能力目录为母表**（`PhoneToolCatalog` 等），分别记录 `mcp__phone__*`、伙伴侧 `phone_*`、鲸言实际运行时注册结果。
  5. 四层状态用 `通过 / 失败 / 未验证 / 不适用`（后两种写原因）；另设 `implementationStatus`（已声明／已接入／条件启用／策略禁用／缺失）；**清点完成度与实际能力通过率分别统计**。
  6. 接受「公开层静态清点 + 引用已有证据 + 真机及私有项明确标注未验证」；**每条已有证据保持各自适用范围**（G0 是独立私有试验构建，鲸言私有集成版整链需独立证据）。
  7. 必须单列：任务规划/澄清/运行中插入/取消/恢复/目标、工作区/终端/后台/定时/技能/工作流/子任务/审批、`tool-document` 与 `create_document` 分别验收、`tool-cordis`、17+1 逐名、D2 五格式、T4、W5、本机/联网/外部 Agent/云连接器；280+ 引擎包放依赖附录。
  8. 两条 G3c/D2 联调用例进入待验清单：**飞行模式**、**宿主关闭但设备联网**（已写入 `gaps.md` §3）。
  9. 合并条件：母表清点覆盖率 100%、四层状态填写率 100%、通过项证据可追溯率 100%、未验证及失败项均有原因与补验路径。

## 2. 交付物

| 交付物 | 内容 |
|---|---|
| `docs/r3/g6/README.md` | 本文（口径、基线、结果、检查、边界） |
| `docs/r3/g6/capability-matrix.md` | 统一母表：按 工具／命令／设置／入口／手机能力／外部依赖 六个视图，每视图「状态与差距表 + 依赖与用例表」 |
| `docs/r3/g6/device-matrix.md` | 设备与 ABI 矩阵（x86_64 AVD / Windows x64 / arm64 真机 / armeabi-v7a）、设备运行记录（缺测写「未测」）、证据复用范围 |
| `docs/r3/g6/gaps.md` | 缺口清单与补验路径、已验证成立清单、两条联调用例、已知失败与限制、建议另开单的生产缺口 |
| `docs/r3/g6/dependency-appendix.md` | 389 个 `@deepseek-ai/*` 引擎包依赖附录（包名/版本/归类/关联 capabilityId） |
| `tool/audit_r3_g6.py` | 可复核校验脚本：锁定基线、两套预设递归解析与差异、PhoneToolCatalog、命令/设置/入口/17+1/手机/外部依赖候选、矩阵校验与覆盖率/通过率统计 |
| `apps/client_flutter/evidence/r3/batch2/G6/` | 机器可读证据：`inputs.json`、`preset-declarations.json`、`preset-diff.json`、`phone-catalog.json`、`command-candidates.json`、`engine-packages.json`、`capability-matrix.json`、`evidence-index.json`、`verification.txt`、`extract_tool_registry.py`、`tool-registry.json`、`README.md` |

## 3. 锁定基线（母表来源）

| 项 | 值 | 来源 |
|---|---|---|
| 原生 DSH Go 仓库 | `ccch1mneyyy/dsh-Go`，pin `ee03be9f5a72750c77372148007f22fa22af1e63` | G0 `inputs.json`（本单 `inputs.json` 复核一致） |
| 引擎版本 | DSH `0.3.0-rc.2` + 119 项 Android 补丁（另排除 32 项） | G0 `inputs.json`、`data/private-build.json` |
| 引擎包 | 锁定 `dsh-prefix` 的 389 个 `@deepseek-ai/*` 包 | `engine-packages.json`、`dependency-appendix.md` |
| 工具／预设母表 | `@deepseek-ai/dsh-web-app/presets/standard.patch.yml`（web 标准预设）与 `dsh-go-bridge/cordis.patch.yml` 的 `dsh-go-companion-full` / `dsh-go-companion` | `preset-declarations.json`、`preset-diff.json` |
| 手机能力母表 | `app/android/.../phone/PhoneToolCatalog.kt`、`PhoneControl.kt`、`CompanionPhoneBridge.kt`、`PhoneGuest.kt`、`app/lib/phone/*`、`app/lib/companion/*phone/screen*`、`app/lib/state/phone_*`、`system_actions_state.dart` | `phone-catalog.json` |
| 命令 | `dsh-commands/src/builtin.ts`、`dsh-command-*`、`dsh-timeline`、DSH Go App 级 `app/lib/state/commands_state.dart` | `command-candidates.json` |
| 鲸言侧 | `apps/client_flutter/lib/features/official_agent/*`、`android/.../official/*`、`apps/host/lib/src/agent/*`、`packages/jingyu_core/lib/src/r3_agent_tools.dart`、`apps/client_flutter/evidence/r3/batch0..2/*`、`docs/r3/*` | 本次 `main` |

> 母表只读核对；本 PR 不改生产代码、不改两个源码树、不新增真机测试。

## 4. 清点结果总览

- **母表 228 行**：工具 75、命令 13、设置 32、入口 34、手机能力 57、外部依赖 17。
- **清点完成度（与通过率分开统计）**：
  - 候选覆盖：**147/147 = 100%**（preset 58、command 12、setting 9、entry 20、phone 18、app17+1 18、external-dep 12）
  - 四层状态填写率：**228/228 = 100%**（未验证/不适用均带原因）
  - 通过项证据可追溯率：**68/68 = 100%**（证据路径全部真实存在）
  - 未验证/失败项原因与补验路径完整率：**207/207 = 100%**
- **公开层实际通过率（如实，不冒认）**：
  - 安装：68/206 = 33.01%
  - 界面可见：9/99 = 9.09%
  - 工具注册：2/111 = 1.80%（仅 `read`/`write` 在 G0 x86_64 会话日志中的实际调用）
  - **端到端：0/206 = 0.00%**（无任何能力在公开层完成端到端闭环）
  - 失败项：0（未验证 207 行，无「失败」判定项；已知失败/限制见 `gaps.md` §4）
- **实现状态分布**：已接入 41、已声明 4、条件启用 3、策略禁用 2、缺失 178。

### 4.1 预设联合核对（静态声明数，非运行时注册数）

| 预设 | 顶层声明 | 展开组后非组声明 |
|---|---:|---:|
| `standard` | 24 | 30 |
| `dsh-go-companion-full` | 22 | 28 |

- `standard` 独有：`persona`、`tool-cordis`、`tool-document`。
- `companion-full` 独有：`companion-full-context`。
- 同名不同配置：`tool-fs`（standard 无 config → 默认启用 `apply_patch`；companion-full `applyPatch: false`）、`skill-filesystem`（两种 `customSkillDirs` 表达式）、`tool-subagent-control`（standard `interrupt: false`；companion-full 默认）。
- 条件/禁用原样保留：`tool-bash`/`tool-pwsh` 平台条件（Android 上 bash 启用、pwsh 禁用）、`tool-plugin-manager`（`!ctx.get('profileContext')`）、`tool-plugin-market`（恒禁用）。
- 完整差异见 `.../G6/preset-diff.json`。

### 4.2 手机能力（Android 原生目录）

- `PhoneToolCatalog`：**17 个基础工具 + `listJson()` 追加 `task` = 18 候选**；分类：应用与系统（apps/open/intent/notify）、数据（clipboard/calendar_list）、读屏（screen/collect）、操作（tap/tap_xy/type/scroll/key）、任务（run/task/handoff）、系统执行与诊断（android_shell/diagnostics）。
- `task` 条件：`PhoneControl.kt:301–305` 未配置操作模型（`flutter.phone_operator_model` 同时有 provider 与 model）时 `unavailableTool` 返回不可用；仅 `task` 受此门控，其余 17 项仍列出。
- 伙伴侧子集：`CompanionPhoneBridge.kt:38–48` 过滤 `diagnostics`、`tap_xy`（保留 15 个基础工具），并从 `screen` 移除 `image` 能力。
- `PhoneGuest.kt:51–77` 通过启动参数动态注入手机 MCP 补丁（`dsh-app-phone` → `@deepseek-ai/dsh-mcp-client`，`failOnStartupError: false`）：**主引擎启动成功时手机 MCP 仍可能连接失败**。
- `system_actions_state.dart` 结果语义：`opened_ui` 仅证明页面打开、`continue` 证明用户点击继续、`result_unknown` 保留结果未知且副作用操作禁止自动重放。
- 「停止手机任务」（`OfficialRuntimeActions.ACTION_STOP_PHONE_TASK`）与 `STOP_ENGINE` 分列两行；前者只有 G1 假驱动契约，后者鲸言通知已接「关闭」。

### 4.3 17+1 应用工具（自研，非 DSH）

- `APP-TOOL-*` 逐名 18 行（`packages/jingyu_core/lib/src/r3_agent_tools.dart`）：`list_conversations`、`read_messages`、`list_groups`、`get_own_profile`、`search_messages`、`list_favorites`、`list_scheduled_messages`、`list_moments`、`read_memory`、`read_persona`、`send_message`、`create_scheduled_message`、`write_memory`、`publish_moment`、`save_file`、`list_files`、`read_file`、`create_document`。
- 生产仍走 `flutter_agent_harness` 工具循环（`docs/r3/g4a/README.md:59`）；`send_message`、`read_memory`、`write_memory` 与 DSH 子代理/鲸言预设同名，易混淆，**不能作为 DSH 工具注册证据**。

## 5. 四层口径与证据复用范围

详见 `device-matrix.md`（含设备运行记录、缺测指标写「未测」）。要点：

- **G0 是独立私有试验构建**（x86_64 AVD），不是鲸言私有集成版；它只支持：安装/解包/引擎启动（统一 `G0-x86_64-AVD` 记录）、宿主浏览器官方界面/两轮历史/只读工具/获批写入/返回重入关闭、应用内 WebView 官方首屏与同会话历史、应用原生输入框两轮发送与审批、WebView 自动化发送**未成功**（限制）。
- **G2 真实 Android WebView 走查**页面是本地测试样例页（`assets/testing/official_web_fixture.html`，画面标注非官方页），只证明壳层/容器/桥接，**不证明官方页面内容**。
- 鲸言 `jingyu-persona` 只做 `presetId` 校验（`official_web_models.dart:94`、`official_agent_binding_channel.dart:31`、`official_session_preparer.dart:1250`、`official_local_material.dart:56`），仓库不含预设定义；实际挂载工具与手机能力是否因预设 ID 变化而失效未验证。
- `tool-document`（渲染/转换/重算）与鲸言 `create_document`/D2 五格式**分别验收**，不混为一项。

## 6. 关键差距（详见 `gaps.md`）

1. **工具/命令注册整体未接**：公开构建默认 driver 返回 `runtime_unavailable`；`jingyu-persona` 只声明 `read_memory`/`write_memory`；88 行工具/命令中仅 `read`/`write` 有 G0 注册证据，其余与全部斜杠命令未验证。
2. **自研 17+1 不是 DSH 注册**：G4a/G4b 公开层已接 25 项（18 应用工具 + D2 四行 + T4 + W5 两行），但 registered 全未验证；D2 五格式/打开/二次修改/独立外发只验到 Windows 宿主层；官方 DSH 界面整链未验。
3. **手机能力整链空白**：PhoneGuest/手机 MCP 未接入、读屏/点按/系统操作原生链与 Android 权限全缺；停止任务仅假驱动契约。
4. **设置与入口是两套**：引擎设置项在鲸言侧全部「无」原生入口，只能经内嵌官方 Web 使用；鲸言自有设置/入口与 DSH Host 设置不同步。
5. **运行中操控与命令面空白**：无 `commands/list`/`execute` 或斜杠面板；`steer/followup`、`cancel`、`resume` 在鲸言官方入口无证据。
6. **真机/私有项未验证**：arm64 真机按业主指示跳过、32 位 ARM 不支持、ARM64 llama 仅构建/符号校验、真实 GGUF、真实文档二次修改、供应商扣费对账、Doze/强停通知。

## 7. 可复核证据与复现

```powershell
# 1) 常规校验（读已提交证据 + 矩阵，写 verification.txt）
python tool/audit_r3_g6.py

# 2) 从锁定 DSH Go 源码重算静态证据并逐项比对（只读，不改锁定源码树）
python tool/audit_r3_g6.py --dshgo <path/to/locked-dshgo>

# 3) 可选：从锁定源码重写静态证据（--write）
python tool/audit_r3_g6.py --dshgo <path/to/locked-dshgo> --write
```

- 2026-12-21 本机实跑：`--dshgo` 模式下 `recompute.preset-declarations.json` / `preset-diff.json` / `phone-catalog.json` / `engine-packages.json` / `command-candidates.json` 全部与已提交证据一致，`RESULT: PASS (0 issue(s))`，输出见 `apps/client_flutter/evidence/r3/batch2/G6/verification.txt`。
- `extract_tool_registry.py` + `tool-registry.json`：早期切片（解析 `cordis.patch.yml` 两个伙伴预设）；已被完整递归的 `preset-declarations.json` 覆盖，保留作对照。

## 8. 实际执行的检查

| 检查 | 命令 | 结果 |
|---|---|---|
| 锁定基线与预设/手机/引擎包重算 | `python tool/audit_r3_g6.py --dshgo <locked>` | PASS（0 issue）；standard 24/30、companion-full 22/28、phone 17+task、companion 15、excluded diagnostics/tap_xy、389 包 |
| 矩阵校验与覆盖统计 | 同上（含 `--repo-root .`） | PASS：147/147 候选覆盖；228/228 四层填写；68/68 通过项可追溯；207/207 未验证/失败项原因与补验完整 |
| 文档与证据索引校验 | 同上 | PASS：5 个文档存在；evidence-index 36 条路径全部存在；dependency-appendix 389 包 |
| 真机测试 | — | 未新增；按工单口径跳过并标注未验证 |

CI 说明：仓库 CI 对 `**/*.md` 走 `paths-ignore`；本 PR 因新增 `tool/audit_r3_g6.py` 与 `.json` 证据会触发完整套件（不改生产代码，套件应全绿）。

## 9. 边界、未验证清单与回退

- **不冒认**：本单是清点与差距表，不声称任何未实测能力通过；四层各自独立；端到端通过 0 项如实报告。
- **无 UI/生产代码改动**：无 Dart/Kotlin/宿主改动，无迁移、无 UI 变化（故无 Before/After 截图需求）；回退即撤销 `docs/r3/g6/`、`tool/audit_r3_g6.py`、`apps/client_flutter/evidence/r3/batch2/G6/`。
- **未验证清单**：205+ 行未验证项逐项列于 `gaps.md` §2，两个必须联调用例见 §3；真机项待私有集成/G6 后续补验。
- **更新记录**：2026-12-21 03:15 主群征询 GPT大人；03:28 收到对齐回复并按其口径改造交付；随后完成清点、脚本校验与证据归档。

## 10. V2 候选私有集成决策追记（2026-12-27）

候选 `8d7f0747` 的 V2 只复核既有决策与证据边界，**不扩展私有能力声明**：

- G0 仍是独立 x86_64 私有试验包，不等同鲸言私有集成包；G2 本地 fixture 不是官方 DSH 页面；G3c 固定本地模型哈希/推理、G6 四层清点的私有工具注册与端到端通过项均不能凭公开 CI 升级。
- 公开仓 V2 证据来自 GitHub CI、公开层自动化、工作流与许可门禁；私有 DSH rootfs、官方页面、真实 session/turn 执行端口、phone MCP、真实 runtime 哈希再推导仍未验证。
- 保持 G5 默认 `REFUSED` 与上游 `dsh-session-auto-resume=off`、G7 唯一执行权/账号+AI 隔离、G8 宿主 Agent 退役决策；任何私有包放行都须在对应私有构建与真机上重新出证。
- 最新状态、私有制品与公开制品的分界、补验步骤见 [`../v2/README.md`](../v2/README.md) 与 [`../v2/acceptance-matrix.md`](../v2/acceptance-matrix.md)；G6 gaps 与 device-matrix 保持原有适用范围。
