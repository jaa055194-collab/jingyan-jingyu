# 12 · Agent/MCP 生产激活与跨启动信任持久化

> 本批把 B4 的受信任 Host 扩展运行时与 MCP 工具注册表接入客户端生产链路，并把 B5 的发布者信任配置从“仅本次会话”改为设备本地持久化。只做本地安装与本地私有市场；不接公网市场、不做私钥托管、PKI 或网络吊销。
>
> 实现位置：`packages/jingyu_plugin_runtime/lib/src/plugin_activation.dart`、`.../plugin_trust.dart`、`apps/client_flutter/lib/features/plugins/plugin_activation_host.dart`、`.../plugin_trust_section.dart`、`apps/client_flutter/lib/data/plugin_trust_store.dart`。

## 1. 范围

### 1.1 本批交付

- **Agent（Host 扩展）激活**：已安装且启用的 bundle 里 `runtime: dart` 的行，只有宿主**编译期预注册的可信工厂**能激活。运行时按安装记录重新读取真实包字节、用固定 sha256 重新加载并核对 bundle/entry 身份，再走 `PluginHostExtensionRuntime` 的权限复核、事务注册与诊断边界。包内代码不会被求值、编译或动态加载。
- **MCP 激活**：`runtime: declarative` 且声明 `mcp` scope 的行，按包内 JSON 严格解析 MCP server 配置，经宿主策略（授予 scope + 精确进程白名单）与注入的传输工厂连接，发布 `mcp__<server>__<tool>` 工具。stdio 在 Android 明确不支持；HTTP 每次请求先过注入的 URL guard。
- **统一工具箱**：`PluginActivationService` 暴露 `tools` 与 `callTool`，把 Host 扩展工具与 MCP 工具放在同一边界内；名称冲突、权限撤销、owner 失效都 fail-closed。工具说明与 inputSchema 只作为不可信元数据。
- **可解释状态**：每个 bundle / entry 有独立的激活状态与无正文诊断；`enabled`、`pageReady` 不再被当作“Agent/MCP 已运行”。停用、卸载、更新、应用退出都会撤销对应贡献并关闭会话。
- **跨启动信任持久化**：可信 Ed25519 公钥、撤销 keyId 与“要求签名”策略保存到 `<appData>/plugins/trust.json`（schemaVersion 1，原子写 + `.bak`），启动时恢复并应用到安装检查。坏快照不静默当空，改为显示“信任配置不可读”并拒绝覆盖写入。
- **界面**：插件中心显示 Agent/MCP 激活概览与发布者信任入口；详情页显示每个入口的激活状态、工具数量与诊断；信任对话框不再写“仅本次会话”。

### 1.2 明确未包含

- **模型供应商工具调用**：现有模型适配器（宿主 OpenAI 兼容适配器与 Android 本地模型 HTTP 适配器）都不支持 `tools` / `tool_choice`，本批不改造模型协议。工具箱是给后续 Agent 适配器的稳定集成面，不冒充“模型已经会调用插件工具”。
- **动态 Dart**：没有源码求值、编译、热加载或进程隔离；`runtime: dart` 只能是宿主编译期预注册的工厂。
- **HMR 自动重载**：配置/入口变化后的热替换仍走 B4 事务适配器；本批只把“启用/停用/卸载/更新”接到激活与撤销，不宣称运行中热更新。
- **公网市场**：不部署真实索引/包服务器，不做发布者运营与市场签名元数据背书；远程索引仍默认关闭，只保留既有可选实现。
- **私钥托管、PKI、x.509、网络吊销、时间戳抗重放**。
- **Windows 客户端适配与 Android 真机证据**：本批的激活证据来自可复跑的单元/widget 测试与合成 fixture，不是真机、真实 MCP 服务器或真实发布者证明。

## 2. 激活生命周期

```text
应用启动 / initialize
  └─ PluginManager.restore → 读取 trust.json → 应用信任到安装检查
     └─ activateAll：对每个 enabled bundle
        ├─ 读取 <sha256>.jingyu-plugin 真实字节（缺失 → failed.packageMissing）
        ├─ loadPluginBundle(expectedSha256Hex) 重新校验（失败 → failed.packageInvalid）
        ├─ 核对 loaded.bundle.id / entry id 与安装快照一致（不一致 → failed.identityMismatch）
        ├─ runtime: dart → PluginHostExtensionRuntime.activate（受信任工厂 + 权限交集）
        ├─ declarative + mcp → 解析 mcpServers → McpToolRegistry.connect
        └─ webview → 只记录 pageRuntime，不冒充 Agent/MCP 激活

停用 / 卸载 / 更新 / dispose
  └─ deactivateBundle：撤销 Host 扩展贡献（逆序 effect）→ 关闭 MCP client
```

状态机：

| 状态 | 含义 |
|---|---|
| `inactive` | 未激活（停用、尚未激活或没有可激活入口）。 |
| `activating` | 正在读取/校验/连接；界面显示进行中。 |
| `active` | 至少一个 Host 扩展或 MCP 会话已提交并可见。 |
| `failed` | 包缺失/损坏、身份不符、权限不足、工厂缺失、MCP 配置或传输失败；带无正文问题码。 |

Bundle 级状态由入口状态聚合：任一入口 `active` → bundle `active`；没有 `active` 且任一 `failed` → `failed`；否则 `inactive`。`pageRuntime` 入口不计入 Agent/MCP 激活。

## 3. 权限与信任边界

- 安装时用户批准的 scope 保存在 `InstalledPluginBundle.grantedPermissions`；激活时再与宿主 `PluginActivationPolicy.grantedScopes` 取交集。两次都必须覆盖入口声明，否则 `permissionDenied`，且不调用任何工厂、不建立连接。
- MCP 额外要求 `mcp` scope；stdio 额外要求 `process.spawn` 且启动参数、环境、工作目录与宿主 `allowedProcesses` **精确匹配**；HTTP 要求清单 `network: host-gateway`，并且每次请求先经 `McpHttpGuard`。
- 生产 HTTP 守卫采用“只允许公网地址”的安全默认：拒绝 loopback、私有网段、链路本地、CGNAT、组播、未指定地址与 IPv6 ULA，DNS 结果为空也拒绝；每次请求固定已解析的地址。**因此本批的 MCP HTTP 只能连接公网 server；局域网或本机 MCP server 尚未开放**（Android 明确不支持 stdio，桌面客户端已暂停），是否允许 LAN 出口属于后续产品与安全决定，不在本批静默放开。
- Host 服务注入（`inject`）只解析宿主显式提供的服务；缺失返回 `missingDependency`。
- 工具名冲突（MCP 之间、与宿主保留名）在注册阶段拒绝；调用时重新核对 owner 会话是否仍然可见。
- 诊断只包含 bundle/plugin 标识、操作、名称与稳定问题码，不含参数、提示词正文、工具结果、异常正文或 MCP 配置值。
- 信任配置只接受独立核实的原始 Ed25519 公钥（64 位小写 hex，即 `SHA-256(raw public key)`）与撤销 keyId；不从远程索引或 envelope 建立信任，不接收私钥。

## 4. 持久化格式

`<appData>/plugins/trust.json`：

```json
{
  "schemaVersion": 1,
  "trustedPublicKeys": ["<64 hex>"],
  "revokedKeyIds": ["<64 hex>"],
  "requireSignatures": false
}
```

- 严格解析：未知字段、错误类型、非 64 位小写 hex、重复 key 都拒绝；数组排序去重后写回，保证幂等。
- 原子写：临时文件 + rename，保留 `.bak`；读取失败记录 `lastLoadError`，界面显示不可读并在修复前禁止写入，避免用空配置覆盖坏文件。
- 文件不存在视为“未配置信任”：保持既有默认（`optional` 策略、空 trust store），不影响未签名本地包。

## 5. 验证

- `packages/jingyu_plugin_runtime`：`dart analyze --fatal-infos` 无问题；`dart test` **487 passed / 1 skipped**，新增 `plugin_activation_test`（28 项）与 `plugin_trust_test`（33 项）使用真实 bundle 字节、内存 MCP 传输与 fake 工厂。
- `apps/client_flutter`：`flutter analyze --no-pub` 无问题；插件相关 23 个测试文件 **162 项通过**（激活 host 17、激活区块 8、信任存储 13、信任区块 10、控制器接线 12，其余为既有插件回归）。
- 全量 `flutter test --no-pub --timeout=180s`：**2492 passed / 3 skipped / 2 failed**；两项失败为 `chat_pins_ui_test`、`plugin_install_flow_test` 各 1 项，单独重跑两个文件 21 项全部通过，属全量并发负载下的 flaky，与本批插件改动无因果关系。
- `flutter build apk --debug --no-pub`：成功（`assembleDebug` 834s，产出 `app-debug.apk`）。
- Before/After 视觉证据：`apps/client_flutter/evidence/plugin-agent-mcp/`（`before/` 4 张 + `after/` 5 张 PNG，说明见该目录 `README.md`）。同一合成 fixture（`notes` v1.2.0 启用、`weather` v0.9.0 停用、`agent` v1.0.0 `runtime: dart`、`mcp` v1.0.0 declarative + `mcp.json`）、同一视口 412x915/1280x800 与浅色主题；Before 在基线工作树 `PRIVATE_LOCAL_PATH_6`（`e29c746`，树同 `1a183ad5eb603f66c10b3d6115d6dbcbad7b57b5`）渲染，After 在当前工作树渲染。本 PR 已基于最新 `main` `db7889307026aeecc543e75a5b886140d4ff77b3` 重放（其后 main 的 device-fixes 不涉及插件中心/详情/信任界面）。实际结果：插件中心顶部基本不变；列表末尾 Before 没有额外内容，After 出现「Agent / MCP 激活」（已激活 bundle 2、失败 0、工具 2，工具箱列出 `agent.echo` 与 `mcp__local__echo`）与「发布者信任」（可信公钥 1 个、撤销 0 个、要求签名未开启，说明保存在本设备 `trust.json`、重启后生效）；详情页 Before 只有「插件行与入口」，After 增加每入口激活状态（`jingyu.demo.agent.main · Agent 扩展 · 已激活 · 1 个工具`）；信任对话框标题/按钮从「仅本次会话」「保存本次信任配置」变为「发布者信任设置」「保存到本设备」。截图是 `flutter_tester` widget 捕获（MCP 传输为内存 fake、信任为内存 store、对话框标题字族由截图 harness 钉到 CJK 字体），不是真机、真实 MCP 服务器或真实发布者证据。

## 6. 残余风险

- `runtime: dart` 在宿主进程内运行，拥有宿主全部能力；激活只做声明与身份复核，不是恶意代码沙箱。
- 不可信 MCP server 返回的工具说明、schema 与结果只能当数据；模型侧确认界面未实现。
- 生产 MCP HTTP 守卫只允许公网地址；局域网/本机 MCP server、stdio 进程（Android 不支持）与桌面客户端适配均不在本批可用范围内。
- 远程索引与包服务器仍非可信来源；信任持久化只解决“每次启动重新配置”的可信键管理问题，不改变发布者身份模型。
- 坏信任文件需要人工恢复（`.bak` 保留）；本批不提供自动修复或迁移 UI。
