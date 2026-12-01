# 09 · B4 Host 扩展、HMR、动态插件与 MCP 运行时

> 实现起点：GitHub `main` 的 PR #212 合并提交 `a04b2f2e214b7695ce86fcfaa391110c97c6bda7`。本批只新增 `jingyu_plugin_runtime` 的独立模块、测试与本文，不修改 Flutter/UI、安卓全离线工作正在修改的既有运行时文件或旧公共 barrel。
>
> 本批交付**可接线的运行时与 IO 能力**。它不单独构成可见插件中心改版、生产 Host/Agent 装配或 Android 真机验收。

## 1. 信任模型与公共入口

纯 Dart 能力由 `package:jingyu_plugin_runtime/plugin_b4.dart` 导出；需要进程或网络的 MCP 适配器由 `plugin_mcp_io.dart` 单独导出。核心模块不 import Flutter 或 `dart:io`，不新增第三方依赖。

B4 严格区分两类代码：

- **可信 Host 扩展**：`runtime: dart` 的 `entry` 只是宿主预注册工厂的查找键。工厂及其代码必须已经编译进宿主；运行时不会从 zip 求值、编译或加载 Dart 字节。
- **模型生成的动态包**：只允许经过既有包加载器验证的 WebView / 声明式数据行，并再经动态包白名单。生成包不能借道 Host 工厂、MCP 进程或其它原生入口执行任意代码。

安装记录里的 `enabled`、包元数据或 inventory 的 `pageReady` 都不代表 Host 扩展、动态包或 MCP 会话已经运行。各模块保留自己的激活、重载、审批、运行和失败状态。

## 2. Host 扩展

Host 扩展以上下文注册服务、事件 waterfall、工具、系统提示、会话投影和命令。上下文只暴露有界配置、显式注入的服务与注册方法，不提供宿主对象图或任意网络能力。

| 能力 | scope |
|---|---|
| 服务提供与 inject | `host.service` |
| Agent 工具 | `agent.tool` |
| 系统提示 | `agent.systemPrompt` |
| 会话投影 | `agent.sessionProjection` |
| 事件 waterfall | `agent.event` |
| 命令 | `agent.command` |

约束如下：

1. 每个工厂声明所需服务键；缺失或类型不符时，激活在任何贡献可见之前失败。
2. 每类贡献都有对应 scope。注册时同时核对 entry 声明与宿主传入的实际授权，不能仅凭清单自我授权。
3. 工具、命令和服务按稳定名称唯一；waterfall 事件按注册顺序允许多个处理阶段。owner 之间不能覆盖或注销对方贡献。
4. 激活先写暂存注册，`apply` 全部成功后才原子发布。任何注册或回调失败都会撤销本次暂存贡献。
5. `effect`、订阅与注册在同一 owner 生命周期内清理；停止按相反顺序执行，单个清理失败不会阻断其余清理。
6. 工具、命令、事件和投影回调有错误隔离与有限等待。诊断只记 owner、贡献名、阶段和错误码，不记录参数、会话正文、提示词正文、返回正文或原异常文本。
7. 配置和事件参数在边界复制并冻结为合法、有界 JSON；非有限数字、过深结构和超大输入被拒绝。

Host 扩展可改变 Agent 的工具、提示和投影结果，但本批不把这些注册表接入具体模型供应商，也不让服务端返回的工具元数据获得额外权限。

## 3. 串行操作与 HMR

`PluginOperationLock` 是安装、配置、动态启动与热更新共用的显式串行边界。调用方必须把相关管理器操作放进同一个锁；绕过该适配层直接调用旧 `PluginManager`，不会被新模块“隔空”串行化。

HMR API 接受已经过 `loadPluginBundle` 的 `LoadedPluginBundle`，核对 active/candidate 的 bundle 身份并拒绝过期 base generation。generation 内部保留私有防御快照，公开 `loaded` 每次返回独立副本，调用方对旧 Uint8List 的修改不能污染 apply/restore。生产适配器从安装记录恢复或重建 generation 时，仍须按已安装 sha256 重读固定字节并重新加载。开发期同版本页面重载不改写旧 `PluginManagerState`，也不绕过其更新必须递增版本的规则。`config` 只有提供 `PluginManager` 时才持久化；未提供时只更新当前 generation 与 target，不写安装快照。

结果明确区分：

- `applied`：新页面或配置已提交，generation 增加；
- `restartRequired`：当前变化不能安全热替换，并给出稳定原因；典型情况包括 Dart Host 行、MCP 会话，以及 runtime、entry 集合、slot、权限、网络、配置 schema 或依赖变化；
- `failed`：apply 或配置保存失败，旧 generation 不变；适配器尝试恢复旧实例，恢复失败会明确标记需要修复。

平台适配器通过 `apply(candidate)` / `restore(previous)` 提供事务边界；具体实现可在内部使用 prepare/commit。apply 或配置保存失败必须恢复旧实例，恢复失败则明确报告需要修复。HMR 不把“Future 已返回”当作页面已经渲染成功。

## 4. 动态插件：生成、审批、运行、回滚

动态流水线只处理新 bundle：

1. Agent/模型提交包字节；模块复制并固定字节，经真实 `loadPluginBundle` 做包安全、manifest、平台、入口、配置、依赖、宿主版本和 sha256 检查。
2. 动态 guard 再把 runtime 限为 WebView/声明式、权限限为 `storage` / `ui.chrome` / `ui.slot`，并要求 `network: deny`；Dart、MCP/进程权限和其它 scope 在审批前被拒绝。
3. inspect 阶段不写管理器、不启动沙箱，也不产生审批。可信宿主分别注入审批 gate 与用户手势 gate，两个 gate 都收到同一个带完整 sha256 和权限集合的私有 inspection。
4. 审批与手势在每次安装调用中重新执行，只作用于该次 inspection；审批结果不是可跨调用或跨包重放的 token。拒绝审批、拒绝手势或权限不足时，不得进入管理器。
5. 通过后才以 `PluginInstallSource.generated` 安装并启动沙箱适配器。启动前再次从私有、digest 固定的字节加载执行快照，审批回调拿到的公开对象不能替换执行内容。启动有绝对超时；启动失败、超时或平台通过 `reportCrash` 报告运行崩溃都会进入回滚。
6. 回滚先停止新会话并禁用 bundle，再卸载本次新增记录，使依赖检查和管理器原子保存仍然生效。任一步失败都会返回 `rollbackFailed`；仍存在的记录或待修复会话会保留在活动/待修复列表中，不能伪报为已清除。

平台适配器必须区分正常关闭与崩溃，不能把正常关闭伪报成崩溃回滚。超时只表示宿主停止等待并启动回滚，不宣称远端或平台侧副作用已被撤销。

本批没有实现动态包更新/降级的旧版本恢复；因此只接受新 bundle，而不是留下无法回滚的半状态。回滚或旧会话清理尚未修复时，同 ID 重装返回 `repairRequired`，不会覆盖待修复会话。

## 5. MCP 配置型 bundle

MCP 使用现有声明式行的 `entry` 指向包内 JSON，例如：

```json
{
  "mcpServers": {
    "local": {
      "type": "stdio",
      "command": "C:\\jingyu\\mcp-server.exe",
      "args": ["--readonly"],
      "workingDirectory": "C:\\jingyu"
    },
    "remote": {
      "type": "streamable-http",
      "url": "https://example.invalid/mcp"
    }
  }
}
```

对应 manifest 行仍是 `runtime: declarative`。所有 MCP server 需要 `mcp` scope；stdio 另需 `process.spawn`，HTTP 另需 `network: host-gateway` 和宿主出口授权。scope 必须同时出现在 entry 与宿主策略的实际授予集合中，并在启动、列表和每次工具调用时复核。

配置解析采用严格未知字段拒绝，限制 server、参数、工具、分页、字符串、JSON 深度与响应字节。`inputSchema` 作为有界、不可信的 JSON 元数据保留；本批不声称实现完整 JSON Schema 校验。

### 5.1 协议与工具路由

客户端固定支持 MCP `2025-06-18`，校验必需的 `serverInfo.name/version`、capabilities 和可选 instructions，执行 `initialize` → `notifications/initialized`。只有协商到 `tools` capability 才执行完整 `tools/list` 并发布工具；未声明该能力时返回空工具表，且不发送 list/call。列表分页有页数、总数与重复 cursor 防护；初始化或列表失败时不保留半份工具表。

公共名称为 `mcp__<配置别名>__<上游原始工具名>`。每个注册表保存完整名称到所属 client 和上游名称的路由，不靠拆字符串推断 owner。名称冲突、注册表关闭或权限撤销都会拒绝调用；调用只转发路由中已登记的上游名称，不自动重试可能产生副作用的 `tools/call`。

JSON-RPC 错误与合法结果中的 `isError: true` 保持不同语义。工具说明、annotations、server instructions、错误和结果都是不可信数据，不会自动成为系统提示或授权依据。

### 5.2 stdio

stdio 使用换行分隔的单个 JSON-RPC 对象，在等换行前也执行字节上限。进程以 `runInShell: false`、不继承父环境启动；宿主策略默认拒绝一切，并绑定**绝对可执行文件、完整参数列表、显式环境与绝对固定 workingDirectory**，拒绝 Windows `.bat` / `.cmd` 的隐式 shell 例外。仅允许 `dart`/`node` 等程序名而不限制参数不构成安全边界。这里保证的是精确启动配置，不是加密文件身份或 symlink 防护。

Android 不支持本批 stdio 进程适配器时明确返回不支持。stdio 子进程是受信任的本地代码执行，**不是沙箱**；`network: deny` 不会阻止子进程自行联网。stderr 有界丢弃，不写日志或错误正文。

### 5.3 Streamable HTTP

每个 JSON-RPC 消息使用新的 POST，`Accept` 同时包含 `application/json` 与 `text/event-stream`。客户端支持单 JSON 响应和有界 SSE（分片、CRLF、注释与多行 data），并传播经过严格校验的 `Mcp-Session-Id` 和协商后的 `MCP-Protocol-Version`。

每个 POST/DELETE 都必须先经过注入的出口授权；授权负责 URL 与 DNS 结果检查，IO 连接固定到已批准的地址，同时保留原 TLS 主机名。默认 DIRECT、无代理、无自动解压、无重定向、无隐式凭据，响应与清理均有绝对时限。3xx、不合法 session header、超限正文和传输失败均 fail-closed。session ID 只在 initialize 响应中接受；后续替换或带 session 的 404 会使该 transport 失效，后续调用不再发起 guard/socket 请求。需要恢复时必须显式创建新 client 并重新 initialize，不会自动重放工具调用。

关闭时 DELETE 有绝对时限；405 可接受，其它失败向上报告，注册表仍继续关闭其余 client。网络不可用表示 MCP transport 不可用，不等于本地插件包损坏。

### 5.4 恢复与生命周期边界

`InstalledPluginBundle` 的快照只保存 entry 元数据，不保存解包后的 MCP 配置。恢复激活必须按安装记录的 sha256 重新读取真实包、再次 `loadPluginBundle(expectedSha256Hex)` 并核对 bundle/entry 身份，不能从 metadataOnly 快照直接启动进程或网络。

调用方按 owner/bundle 持有注册表；`close` 先移除全部工具路由，再关闭各 client 的传输，注册表重复关闭幂等，底层 stdio/HTTP transport 的重复关闭共享同一完成结果。HTTP close 会强制关闭并在时限内等待活动请求，guard 返回后也会再次检查关闭状态，不能在 close 后新创建 POST；stdio 的排队、写入、flush 和响应等待共用一个绝对 deadline，迟到响应按 request id 丢弃。生产宿主适配器必须在停用、卸载、更新和应用退出时调用这些清理入口。

## 6. 明确未包含

- 没有 Flutter 页面、审批弹窗或可见 UI，因此没有 Before/After 截图；真实 UI 手势由后续可信适配器提供。
- 没有把 Host 工具或 `mcp__*` 描述暴露给现有模型适配器，没有实现模型侧调用确认界面。
- 没有修改旧 `PluginManager`、安装器、沙箱或 Flutter controller；生产装配需要显式使用本批锁与生命周期适配器。
- MCP 配置的语义检查在激活边界执行；既有安装/CLI 若不调用本模块，不会提前理解 `mcp.json`。
- 不含 OAuth、旧版 HTTP+SSE fallback、GET listener/resumability、resources/prompts、服务器主动 sampling/elicitation/roots。
- 不含动态 Dart 执行、动态包更新回滚、插件签名、Windows WebView2、公网 MCP 互操作或 Android 全离线设备验收。

## 7. 验证

采用测试先行：新增行为先在本机观察到因模块/行为缺失而失败，再实现并复跑。最终定向测试、`jingyu_plugin_runtime` 全量 `dart analyze --fatal-infos` / `dart test`、全仓检查与 GitHub CI 的实际结果记录在 PR；不把单元测试写成真机、生产网络或模型装配已经验收的证据。
