# 05 · 与 DSH 插件系统的差距清单和开放路线

> 对照基线：本机只读安装的 DeepSeek Harness `0.2.1-rc.3`（2026-12-01 读取）。
> 项目基线：本仓库插件规范 v1、bundle 方案 v3 切片与 ADR-0001/0002/0003/0005。
> 本文件是差距清单和分批路线，不是完整安全审计，也不把“已合并代码”当作“已验证运行”。

## 1. 结论

鲸言鲸语已经具备 DSH 的部分**包管理与策略**能力：zip 包严格校验、bundle 强类型模型、安装/更新/启停/卸载状态机、权限审批、设备本地私有市场和插件管理 UI。  
但与 DSH 的**开放程度**相比，最大差距不在安装界面，而在以下三点：

1. **插件还不能真正运行**：WebView / Dart 运行适配器和 slot 渲染层没有接线，启用状态只是管理器记录。[03-plugin-runtime.md](03-plugin-runtime.md) 已如实记录这一点。
2. **扩展面很窄且未落到宿主**：目前只有 13 个静态 slot key、27 个桥方法和 4 个编译期 `ClientPlugin` 扩展点；宿主 UI 没有注册表、没有 slot 渲染器，也没有真正的宿主能力网关。
3. **生态入口和开发体验不足**：只有设备本地目录市场；没有远程/自定义索引、Git/目录/压缩包等安装源、版本范围兼容检查、JS SDK、配置表单、HMR、动态插件和 MCP。

DSH 的开放不是“允许任意代码改宿主”，而是**在明确的组合、生命周期和安全边界内开放大量扩展点**：Host 侧通过 Cordis `apply(ctx, config)` 注入服务/事件/工具/会话投影，Client 侧通过带 owner 的 slot 注册 React 组件，安装侧通过 bundle patch、兼容范围和审核后的构建脚本组合。鲸言鲸语应学习这种“**强边界 + 多扩展点 + 可诊断**”的结构，而不是简单地放开宿主对象。

## 2. DSH 的开放模型（只列与本项目对照相关的部分）

| 面向 | DSH 0.2.1-rc.3 的实际机制 | 对开放程度的意义 |
|---|---|---|
| 分发单位 | npm 包声明 `dsh.bundle.patch`，一个包可提供一个或多个 Loader 行；profile 由 bundle 层 + profile patch + home patch 组合 | 插件可以只加配置、只加 Host 行、或同时加 Host/Client 半边 |
| 安装源 | registry 包、Git 地址、tarball、本地目录、工作区 link；安装前可 `inspect`，安装中可取消/看日志，安装后可报告 `applied / restart-required / overridden / failed` | 生态入口多，且失败有可恢复的状态，不是只有一个本地压缩包 |
| 版本边界 | `engines.dsh` 或 DSH peer 范围；精确 `包@版本 → 运行时版本` 豁免；不兼容在组合边界拒绝，不导入模块 | 升级插件/DSH 不会静默带入不兼容代码 |
| 构建脚本 | pnpm 待批准构建脚本单独列出，用户显式批准后才执行 | 把供应链风险变成可见决策，而不是隐藏安装副作用 |
| Host 扩展 | `apply(ctx, config)`；可声明 `inject`；服务/事件/工具/系统提示/session projection/会话 UI 等通过 `ctx` 注册，`ctx.effect`/`ctx.on` 负责清理 | 插件能改变 Agent 行为，但被生命周期和依赖注入约束 |
| Client 扩展 | 包声明 `dsh.client` 和 `./client` 导出；通过 `window.__ModuleLoader__` 工厂加载；用 `ctx.slots.inject(...) -> ctx.slots.register(...)` 注册 React 组件；slot 有 owner、scope、cardinality、props 和 replace 风险标注 | UI 开放到大量明确的“座位”，而不是让插件改整棵 DOM |
| UI 规模 | 本机 `slot-catalog` 列出 100+ 个 slot（会话、输入区、侧栏、设置、插件页、工具视图等）；同时保留动态消息卡片/工具视图 | 插件可以融入宿主界面，而不是只能弹独立页 |
| 配置 | 每个插件行有 JSON Schema；装载时校验；配置 UI/CLI 可检查 | 用户和 Agent 都能发现、校验、修改配置 |
| 管理/发现 | Web 插件管理页 + `plugin_manager` 工具 + 可选自定义市场索引（`plugin_market`）+ 官方按需目录 + 只读插件 inventory | 人能装，Agent 也能发现和安装；状态可诊断 |
| 热更新 | HMR 串行重载模块/profile，报告 `restart-required` 原因；失败保留旧代码或明确停止 | 开发迭代快，但仍以可解释状态收尾 |
| 动态包 | 受批准/用户手势触发的 Host + Browser 半边动态包，slot 注册、生命周期、渲染崩溃上报 | 模型可以生成并运行受限扩展，同时保留用户审批 |
| 安全边界（DSH 自己承认的限制） | 兼容检查不是恶意代码沙箱；slot 有两种风险级别；管理操作需审批；动态包有 guard 白名单 | “开放”必须同时给出威胁模型，不能只说能力数量 |

依据：本机安装包 `dsh-package-manifest`、`dsh-app-boot`、`dsh-plugin-manager`、`dsh-hmr`、`dsh-host-plugin-inventory`、`dsh-plugin-market`、`dsh-cordis-client-runner` 的 README/类型，以及 `cordis-plugin-development` skill 的 host/ui/mcp 参考。这里只引用公开包文档，不复制私有内容。

## 3. 鲸言鲸语现状（有代码或文档依据）

| 能力 | 现状 | 依据 |
|---|---|---|
| 插件包校验 | zip 条目数/体积/压缩比/zip-slip/重复/符号链接/清单/JSON 深度/sha256，纯函数、失败不抛未受控异常 | `plugin_package.dart`、ADR-0001/0005 |
| bundle 模型 | 多行插件、runtime（webview/dart/declarative）、entry、slots、permissions、configSchema、network、依赖版本区间 | `plugin_bundle.dart`、ADR-0002/0003 |
| 安装生命周期 | 安装/更新/启停/卸载/配置、权限审批、依赖检查、版本递增、原子快照 | `plugin_manager.dart` |
| 沙箱策略 | 每插件逻辑 origin、固定 CSP、默认禁网、方法白名单、scope 二次校验、消息限制、限流、并发、超时、无正文审计 | `plugin_sandbox.dart` |
| 管理 UI | 插件中心、安装预览、权限风险、详情、启停/卸载、坏快照禁用写操作 | `apps/client_flutter/lib/features/plugins/` |
| 私有市场 | 设备本地目录、包文件 sha256 命名、加入/移除/安装、不联网 | `plugin_market.dart`、`04-plugin-ui-and-market.md` |
| 编译期插件契约 | `PluginManifest`、`PluginHost.load`、4 个扩展点（斜杠/设置/卡片/房间） | `plugin.dart`、`plugin_host.dart` |
| 实际运行 | **未接线**：没有 Android WebView / Windows WebView2 宿主，没有 slot 渲染，没有真实能力网关；`PluginHost` 也未在 shell 启动时加载内置插件 | `03-plugin-runtime.md` §1.2、`plugin_controller.dart`、`runtime.dart` |

这意味着当前“插件中心”本质上是**安全包管理器和元数据预览器**，而不是可扩展应用平台。这个判断必须继续出现在 UI 文案和验收口径里，直到运行链路真正通过真机证据。

## 4. 差距矩阵

优先级：P0 = 不做就没有“插件运行”；P1 = 开放生态的关键；P2 = 接近 DSH 开放度；P3 = 本项目独立加固/平台差异。

| ID | 差距 | DSH 基线 | 鲸言鲸语现状 | 影响 | 优先级 | 批次 |
|---|---|---|---|---|---|---|
| PAR-01 | 插件实际执行 | Host 插件在进程内 `apply`；Client 半边由模块加载器运行 | 仅加载/校验，未启动 WebView/Dart 行 | “启用”不等于“运行” | P0 | B1 |
| PAR-02 | 页面级插件宿主 | 插件页/panel 由 Client slot 渲染 | 无 WebView 平台视图，无独立插件页 | 插件无法显示任何界面 | P0 | B1 |
| PAR-03 | UI slot 注册与渲染 | 100+ slot，注册有 owner、props、清理 | 只有 13 个 key 和桥方法；无注册表/渲染器 | 无法融入会话、侧栏、设置 | P0/P1 | B1 基础，B2 扩展 |
| PAR-04 | 宿主能力网关 | 服务/事件/工具/会话 API 通过 `ctx` 注入 | 桥方法目录存在，但无 gateway 实现 | 插件即使运行也调不到宿主能力 | P0 | B1 最小，B2 完整 |
| PAR-05 | 运行状态与错误可见性 | `pluginInventory` 快照 + activation 状态/日志 | 只有 `lastLoadError`，运行后无状态 | 用户无法判断插件是否真的在跑 | P1 | B1/B3 |
| PAR-06 | 配置 schema 实际校验与编辑 | 每行 Config schema，装载时校验，UI/CLI 可检查 | 仅检查 configSchema 是 JSON 对象、`type` 为字符串 | 配置可能无效，用户无法配置 | P1 | B2 |
| PAR-07 | slot 元数据与风险标注 | slot catalog 标注 replace 风险、owner、cardinality | 固定 key，无“是否会遮挡宿主 UI”的元数据 | 不能安全扩展宿主 UI | P1 | B2 |
| PAR-08 | 插件开发 SDK | 模板、JS client runtime、类型/模块加载约定、示例 | Dart 包模型 + 桥常量；无 JS SDK/宿主注入对象说明 | 第三方难以写出可运行插件 | P1 | B2 |
| PAR-09 | 安装源 | registry/Git/tarball/目录/link；inspect + 取消 + 日志 | 仅本地 zip 文件 + 设备本地市场 | 生态入口过窄 | P1 | B3 |
| PAR-10 | 市场/发现 | 自定义 HTTP 索引、搜索分页、安装状态、兼容状态、官方按需目录、Agent tool | 设备本地目录、无索引、无 Agent 发现 | 无法分享和发现插件 | P1 | B3 |
| PAR-11 | 版本兼容边界 | `engines.dsh`/peer 范围、精确豁免、组合前拒绝 | 只有 `apiVersion` 精确相等 | 升级后可能静默不兼容 | P1 | B3 |
| PAR-12 | 构建脚本审批 | pnpm 待批准脚本列表，显式批准才执行 | zip 无安装脚本，暂无此风险面 | 未来支持代码包/依赖时必须补 | P2 | B3 |
| PAR-13 | 热更新 | HMR 串行重载，失败可解释，支持 `restart-required` | 所有变更需重启，运行层尚未接 | 开发和修复循环慢 | P2 | B4 |
| PAR-14 | 动态插件 | 审批 + 用户手势触发 Host/Browser 半边，guard 白名单，崩溃上报 | 未实现 | 无法“生成 → 校验 → 确认 → 运行 → 回滚” | P2 | B4 |
| PAR-15 | Host 级扩展 API | 工具、系统提示、会话投影、事件 waterfall、服务注入、MCP | 内置插件契约只有 4 个 UI 扩展点 | 插件无法改变 Agent 行为 | P2 | B4 |
| PAR-16 | MCP | 配置型 bundle 挂 MCP server（stdio/streamable-http），`mcp__*` 工具 | 未实现 | 无法复用开放 MCP 生态 | P2 | B4 |
| PAR-17 | 签名/发布者可信 | DSH 以 npm 包和版本边界为主，本身不做真实签名 | 只有 sha256 完整性 | 只能发现损坏，不能证明发布者 | P3 | B5 |
| PAR-18 | Windows 运行适配 | DSH Web 端统一浏览器运行 | Android 外壳存在，Windows WebView2 未接 | 跨端插件体验不一致 | P3 | B5 |
| PAR-19 | Android 离线独立运行（本项目硬要求） | DSH 是桌面/Web Harness，没有等价移动端约束 | 目标已写入规格，但运行链路未接 | 断网/无宿主电脑时插件不可用 | P0 | B1 起持续验证 |
| PAR-20 | 开发/管理工具 | 模板、inspect、dump-config、inventory、CLI 管理 | 有 ADR/规范/包构建器；无运行 inspect/开发模板 | 第三方开发门槛高 | P2 | B2/B5 |

## 5. 分批实现顺序

### B1 · 运行地基（P0，本 PR 已落地）

状态：Android WebView 页面插件已从“只能安装”推进到“可实际打开并调用最小宿主能力”。实现与验证边界见 [06-webview-plugin-runtime.md](06-webview-plugin-runtime.md)。

目标：**Android 上安装的 WebView 页面插件可以真正启动、显示、调用最小宿主能力，并在断网/无宿主电脑时独立运行。**

范围：
- 新增纯 Dart 的 WebView 页面启动描述（每 bundle 稳定 origin 映射、entry URL、CSP、bridge 名），不改变既有 bundle/manifest API。
- 新增应用内 Android WebView 平台视图：`WebViewAssetLoader` 只服务该插件已校验的暂存目录；唯一 HTTPS 私有域名；固定 CSP；禁文件/内容访问、禁多窗口/下载/地理位置/文件选择/外链导航；非本插件资源 fail-closed。
- 新增 Android 页面宿主：把页面消息送入既有 `PluginSandboxSession`，把宿主响应回送页面；页面关闭/崩溃/恢复有明确状态。
- 最小能力网关：`host.getInfo/log`、`ui.setTitle/close/toast`、插件私有 `storage`；其余 scope 明确返回不可用，不假装已实现。
- 插件详情页提供“运行页面插件”入口；缺包、停用、无 WebView 行、加载失败都给出可读原因。
- 更新 UI 中的“运行适配器未接入”旧文案，改为准确描述“仅页面插件、Android、最小能力已接入；slot/Agent 扩展尚未接入”。
- 测试：纯 Dart 启动描述测试、暂存目录安全测试、控制器失败路径测试、Android 构建和真机/模拟器端到端（插件页通过桥修改标题）。

非目标：不改整棵宿主 UI，不实现全量 slot、HMR、动态生成、远程市场、MCP、签名。

### B2 · 宿主 UI 扩展与开发者体验（P1，本批次）

状态：六个既定宿主锚点、owner 生命周期、受限注册参数、配置 schema 校验/自动表单、SDK 源文件与本地 check/pack 已接入。实现与验证边界见 [07-plugin-sdk-and-slots.md](07-plugin-sdk-and-slots.md)。旧编译期 `PluginHost` 不作为第二条动态 UI 路径；新宿主槽位统一使用 bundle 运行模型。

- 实现 slot 注册表 + 至少 `conversation.composer.actions`、`conversation.composer.dock`、`settings.section`、`shell.sidebar.entry`、`shell.overlay`、`page.plugin` 的渲染；slot 内容使用受限 WebView 或宿主组件，并保留 owner 清理。
- 为 slot 增加 owner、replace 风险、生命周期和 `registerSlot` 参数校验，对齐 DSH 的 slot catalog 思路；不开放任意 DOM 替换。
- 配置 auto-form（JSON Schema → 表单）与装载时 schema 校验；配置持久化。
- 提供 WebView 插件 SDK：桥对象封装（request/notification/subscription）、示例包、本地打包说明、错误码；发布前检查。
- 把内置 `PluginHost` 的 4 个扩展点接入 shell，或明确迁移到 bundle 运行模型，避免两套插件模型。

### B3 · 生态入口、版本与可诊断性（P1）

- 安装源：本地目录、Git/tarball（可校验 commit/sha）、可选 HTTP 索引；每类先 `inspect` 再确认安装。
- 市场索引：自定义 HTTP 索引、分页/搜索、安装状态、兼容状态；默认不启用、不上传、不访问未知源。
- 版本边界：为 bundle 增加宿主兼容范围（类似 `engines.jingyu`），组合/安装前判定；精确豁免需显式风险确认。
- 管理可观测性：运行状态、激活结果、失败原因、安装日志和可取消安装；测试覆盖失败恢复。
- 如果未来允许依赖构建脚本，必须单独审批，不能沿用“zip 无脚本”的假设。

#### B3a · 宿主版本边界与 inventory（本批已落地）

- `PluginBundle` 可声明 `engines.jingyu` SemVer 范围；未声明不受限。加载器与 `PluginManager` 默认按当前运行时版本 `0.1.0` 评估，不兼容在组合边界拒绝，不进入激活。
- 精确 `bundleId@version → runtimeVersion` 豁免可由调用方在用户显式确认风险后传入；不会自动继承到别的版本或运行时。`PluginManager` 不默认授予豁免。
- 已安装快照持久化 `hostVersionConstraint`；旧快照没有该字段时保持兼容。`_copyBundle` 与更新保留范围。
- `buildPluginInventory` 输出启用状态、兼容性、包文件存在证据和 `pageReady`；只有“启用 + 兼容 + Android WebView + 包证据存在”才是可启动，绝不把 metadataOnly 当作正在运行。
- 测试：runtime 共 **188** 项通过（含兼容范围、豁免、恢复、inventory），`dart analyze --fatal-infos` 无问题。
- 尚未覆盖：安装源/索引、安装日志与取消、跨设备分享；这些仍是 B3 后续工作，不据此声称 B3 全部完成。

### B4 · Host 扩展、HMR、动态包、MCP（P2）

- Host 插件模型：服务/事件/工具/系统提示/会话投影/命令注册，带依赖注入、effect 清理、错误隔离和权限边界。
- HMR：运行中重载插件页/配置；无法重载时明确 `restart-required` 原因；与安装操作串行。
- 动态插件：模型生成 → 包校验 → 用户确认 → 沙箱运行 → 崩溃/超时回滚，审批与手势授权不可由 Agent 自行完成。
- MCP：配置型 bundle 连接开放 MCP server；工具命名、权限和网络出口沿用现有边界。

### B5 · 独立加固与跨端（P3）

- 可选发布者签名/信任链（DSH 本身主要依赖 npm 与版本边界，签名是鲸言鲸语的增强，不应反过来阻塞 B1/B2）。
- Windows WebView2 适配与跨端一致的 slot/能力行为。
- 端到端可观测性、崩溃上报（本地、无敏感正文）和插件 inventory。

### B6 · Agent/MCP 生产激活与信任持久化（本批已落地）

- `PluginActivationService` 把已安装且启用的 bundle 真正激活：`runtime: dart` 只解析宿主编译期预注册的受信任工厂，`runtime: declarative` 的 MCP 配置经宿主策略与出口守卫连接并发布 `mcp__*` 工具；统一工具箱暴露 `tools` / `callTool`。
- 客户端插件中心与详情页显示可解释的激活状态、工具数量与无正文诊断；停用、卸载、更新与应用退出都会撤销 Host 贡献并关闭 MCP 会话。
- 发布者信任（原始 Ed25519 公钥、撤销 keyId、要求签名）持久化到 `<appData>/plugins/trust.json`，启动时恢复；坏文件不静默当空。
- 仍未包含：模型适配器工具调用（现有适配器不支持 `tools` / `tool_choice`）、公网市场运营、动态 Dart 执行、HMR 自动重载与 Windows 页面适配。详见 [12-plugin-agent-mcp.md](12-plugin-agent-mcp.md)。

## 6. Android 独立运行的硬约束

B1 起每批都必须满足：

- 插件页从本机 `plugins/packages/<sha256>.jingyu-plugin` 解包到应用私有目录，运行时不访问宿主 PC、不依赖已登录会话。
- 断网时页面加载和最小桥调用仍可用；需要网络的宿主能力必须显式失败，不得把离线误报为插件损坏。
- 测试设备/模拟器使用 `-no-audio`，测试过程不播放声音；不使用付费服务、私有 API 或需要账号的云资源。
- 任何插件 UI/日志/测试证据不得包含聊天正文、密钥、token、手机号或其他私有内容。

## 7. 当前批次（B1）的验收结果

截至本 PR：

1. `jingyu_plugin_runtime`：`dart analyze --fatal-infos` 无问题，174 项 `dart test` 通过（含 `plugin_web_launch_test`）。
2. `apps/client_flutter`：`flutter analyze --no-pub` 无问题；插件中心、安装、暂存、启动描述、页面网关、页面宿主与“运行页面插件”动作的测试通过；既有插件管理测试不回退。
3. `flutter build apk --debug --no-pub` 通过。
4. Android 模拟器（`-no-audio`，软件渲染）实际安装 bundle、打开 WebView 页面，页面经 `JingyuPluginBridge` 调用 `ui.setTitle`，Flutter AppBar 收到“Android 插件已运行”；`integration_test/plugin_page_android_test.dart` 通过。
5. 视觉 Before/After 证据见 `apps/client_flutter/evidence/plugin-ui-runtime/`：同一 fixture、视口、主题，基线 main `5e34d728c15f46c8e1112c6ee70a430afc4eac29` 对比本分支。

B1 未覆盖：全量 slot 渲染、`runtime: dart` 执行、Agent/Host 扩展、Windows WebView2、签名、HMR、远程安装源、页面 storage 跨启动持久化。安装成功仍不等于所有能力可用；只有上列页面级链路是实测通过的。

## 8. 参考与边界

- DSH 文档：本机安装的 `@deepseek-ai/dsh-*` README 与类型；只读取公开包内容。
- 项目文档：[01-plugin-spec.md](01-plugin-spec.md)、[02-assets.md](02-assets.md)、[03-plugin-runtime.md](03-plugin-runtime.md)、[04-plugin-ui-and-market.md](04-plugin-ui-and-market.md)、ADR-0001/0002/0003/0005。
- 开源复用：AndroidX WebKit（Apache-2.0）、既有 `archive`/`crypto`/`pub_semver`；不新增付费服务或封闭 SDK。
- 本清单不表示需求方已批准新的产品范围；视觉、权限、签名、跨端行为等产品决定仍需按现有需求流程确认。