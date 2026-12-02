# 04 · 插件界面与私有市场（客户端）

> 代码：`apps/client_flutter/lib/features/plugins/`、`apps/client_flutter/lib/data/plugin_state_store.dart`、`apps/client_flutter/lib/data/plugin_market_repository.dart`、`packages/jingyu_plugin_runtime/lib/src/plugin_market.dart`。
> 测试：`apps/client_flutter/test/plugin_*_test.dart`、`packages/jingyu_plugin_runtime/test/plugin_market_test.dart`。
> 依据：插件方案 v3 §9 阶段 4/5 的客户端部分。本文件描述**管理 UI 与设备本地私有市场**，不是完整插件生态，也不等于 M11 验收。

## 1. 范围

本切片实现三块客户端能力：

- **插件管理界面**：列出已安装 bundle（名称、版本、id、来源、启用状态、权限、入口与依赖），支持启用/停用、卸载、查看详情。
- **插件安装界面**：从本机文件选择插件包 → 安全校验与预览（名称 / 版本 / 权限 / 入口 / 大小 / sha256）→ 用户显式确认后安装或更新。
- **私有市场（v1，设备本地目录）**：在本机维护一个私有插件包目录；可把本地插件包加入市场、从市场安装/更新、移出市场。不联网、不上传、不访问公共商店。

明确未实现（不得表述为已实现）：

- **WebView 页面运行已接入（Android B1）**：插件详情页可在启用后运行 WebView 页面；宿主能力目前仅 `host` / `ui.chrome` / `storage`，且 storage 只在会话内有效。见 [06-webview-plugin-runtime.md](06-webview-plugin-runtime.md)。
- **宿主 UI slot 与配置（Android B2）**：`ui.registerSlot` 已接入受限注册表与宿主锚点；配置 schema 会实际校验并生成原生表单，配置写入沿用管理器原子持久化。详见 [07-plugin-sdk-and-slots.md](07-plugin-sdk-and-slots.md)。
- **仍未实现**：Windows WebView2 适配、Dart 运行行、Agent/Host 扩展、私有 Git/局域网市场、HMR、动态生成插件、真实签名。
- **真机实测**：按本 ticket 明确跳过，由需求方最后统一提供真机；仓库内只保留模拟器/真机可复跑的集成测试。

## 2. 界面

插件分区与插件中心使用客户端 v2 设计系统（`apps/client_flutter/lib/ui`：`JySlab` / `JyGroup` / `JySectionHeader` / `JyBanner` / `JyBusyIndicator` / `JySwitcher` 等），跟随主题与「减少动效」设置；Key、诚实文案与业务行为不随视觉变化。

### 2.1 设置入口

设置页在「隐私与安全」之后新增「插件」分区，两个入口：

| 入口 | 打开 |
|---|---|
| 插件管理 | 插件中心 · 已安装 Tab |
| 私有市场 | 插件中心 · 私有市场 Tab |

### 2.2 插件中心

顶部概览卡展示：已安装数量、已启用数量、市场条目数量，并给出诚实说明：

> Android：插件在设备本地管理，可运行 WebView 页面；B2 已接入六个受限宿主 slot 与配置表单。Agent 扩展仍待接入。
> 未接入运行适配器的平台：启用状态只代表管理器记录，不代表插件正在运行。

两个 Tab：

- **已安装**：每个 bundle 一行，显示名称、版本、id、启用开关、权限数、入口数、来源；点击进入详情。空态给出“从本地安装插件包”的入口。
- **私有市场**：每个市场条目显示名称、版本、发布者、描述、权限、大小；按已安装版本显示“可安装 / 可更新 / 已安装”。支持把本地插件包加入市场与移出市场。空态说明市场是设备本地目录、不会联网。

右上角“从文件安装”按钮在任一 Tab 可用。

### 2.3 安装 / 更新预览

选择插件包后先执行 `loadPluginBundle`（与运行时同一套校验：包安全、清单、API 版本、平台、入口文件、`configSchema`、依赖），通过后显示：

- 包名、版本、bundle id、文件大小、sha256 摘要；
- 权限清单（scope 的中文名称、说明与风险级别）；
- 插件行（runtime / entry / slots）；
- 若同 bundleId 已安装：显示当前版本 → 新版本、以及本次新增权限。

用户点“确认安装 / 确认更新”后，才会调用 `PluginManager.install` / `update`，并且：

- `userApproved: true` 是硬要求；
- `grantedPermissions` 只包含包实际声明的 scope；
- `expectedSha256Hex` 使用预览时算出的整包 sha256；
- 更新必须版本严格递增，新增权限必须在本轮确认中授予。

### 2.4 详情与卸载

详情页展示：bundle 名称/版本/id、来源、安装时间、整包 sha256、权限清单、插件行及入口、依赖、启用状态。卸载前弹确认；若其它已启用插件依赖该 bundle，`PluginManager` 拒绝并显示原因。

## 3. 数据与文件

所有插件状态均为**设备本地**数据，位于平台外壳提供的应用数据目录（`getDataDirectory`）下：

```text
<appData>/plugins/
  state.json                         # PluginManagerState（schemaVersion=1）
  packages/
    <sha256Hex>.jingyu-plugin        # 安装成功后保留的插件包字节
  market/
    market.json                      # PrivatePluginMarketState（schemaVersion=1）
    <sha256Hex>.jingyu-plugin        # 市场保存的插件包字节
```

- `state.json` 由 `JsonFilePluginManagerStore` 通过原子写（临时文件 + `.bak`）持久化；坏快照不会被静默当作空状态，`PluginManager.restore` 会记录 `lastLoadError`，界面显示“状态不可读”并在读取出错期间禁用安装/加入市场等写操作，避免用空状态覆盖坏文件（旧文件仍以 `.bak` 形式保留，供人工恢复）。
- `packages/<sha256Hex>.jingyu-plugin` 在安装/更新成功后写入；卸载时 best-effort 删除；更新到新 sha 后 best-effort 删除旧 sha 文件。管理器只保存元数据，包字节由本目录承接，供后续运行适配器使用。
- `market.json` 由 `PrivatePluginMarket` 严格解析；坏快照置空并记录 `lastLoadError`。
- 市场包文件以整包 sha256 命名；市场条目只保存元数据（bundleId / 名称 / 版本 / 权限 / 平台 / 大小 / sha256 / 加入时间）。
- 私有市场不创建任何网络请求；插件包不会上传到宿主或第三方。

## 4. 安全边界

- 安装/更新前先做包级校验（zip 条目数/体积/压缩比/zip-slip/重复/符号链接/清单严格解析）与运行期校验（API 版本、平台、入口、配置、依赖）。失败只显示问题码与消息，不安装。
- 权限审批：安装必须 `userApproved=true`；市场加入不安装、只保存本地包；从市场安装仍走同一审批与校验链路，安装时重新校验包字节。
- 私有市场包与手动导入包一样**只证明完整性（sha256），不证明发布者身份**；没有签名验证。运行期隔离的残余风险与 [03-plugin-runtime.md](03-plugin-runtime.md) §1.3 相同。
- `runtime: dart` 的插件在宿主进程内运行、拥有全能力；本 UI 不提供源码审查，不把“通过安装校验”当成安全背书。
- 插件配置不是任意代码：声明的 schema 生成原生表单，保存时由 `PluginManager` 再校验并原子持久化。

## 5. 测试与验证

| 测试 | 覆盖 |
|---|---|
| `packages/jingyu_plugin_runtime/test/plugin_market_test.dart` | 市场快照严格序列化/反序列化、坏快照、重复 sha、同版本拒绝、新版本替换、依赖未装可入库、坏包拒绝、store 失败回滚、移除、替换时保留旧描述/发布者、`previewPackage`。 |
| `packages/jingyu_plugin_runtime/test/plugin_versions_test.dart` | `comparePluginVersions` 的预发布、build 元数据、位数不齐与非法字符串回退。 |
| `apps/client_flutter/test/plugin_controller_test.dart` | controller 初始化、安装/更新/启停/卸载、市场加入/移除与包文件写入回滚、更新后旧包文件清理、坏快照下禁用写操作。 |
| `apps/client_flutter/test/plugin_center_screen_test.dart` | 已安装列表、启停、卸载、详情、概览与诚实说明、坏快照提示。 |
| `apps/client_flutter/test/plugin_install_flow_test.dart` | 包预览、权限、确认安装/更新、非法包错误、pre-release 版本更新判定、详情页包文件状态不闪报错。 |
| `apps/client_flutter/test/plugin_market_screen_test.dart` | 市场空态、加入包（含依赖未装）、从市场安装、移出、sha 不匹配与包文件缺失拒绝。 |
| `apps/client_flutter/test/settings_plugin_entries_test.dart` | 设置页两个入口可见并可打开插件中心对应 Tab。 |
| `apps/client_flutter/test/plugin_runtime_staging_test.dart` | 页面插件暂存、复用、越界路径与坏 hash 拒绝。 |
| `apps/client_flutter/test/plugin_runtime_controller_test.dart` | 页面启动前读取/校验，停用、缺包、无形、坏包和不支持平台的可读失败。 |
| `apps/client_flutter/test/plugin_page_gateway_test.dart` | 页面最小能力网关：host/ui.chrome/storage、不暴露密钥、未实现能力显式失败。 |
| `apps/client_flutter/test/plugin_page_screen_test.dart` | 页面宿主的非 Android 诚实不可用状态、标题与关闭动作。 |
| `packages/jingyu_plugin_runtime/test/plugin_compatibility_test.dart` | `engines.jingyu`、精确豁免、安装/加载边界。 |
| `packages/jingyu_plugin_runtime/test/plugin_inventory_test.dart` | inventory 的启用/兼容/包证据状态、恢复快照与旧快照兼容。 |
| `apps/client_flutter/test/plugin_details_runtime_action_test.dart` | 启用插件在详情页显示运行动作，点击后进入页面宿主。 |
| `apps/client_flutter/integration_test/plugin_page_android_test.dart` | Android 真机/模拟器：实际 WebView 加载页面并经桥改标题。 |

验证口径：`flutter analyze` 无问题；上述测试与全量 `flutter test` 通过。UI 改动在 PR 描述中附同一场景、同一视口与主题的 Before/After 实际渲染截图；不把 widget 渲染截图当作真机证据。

## 6. 残余风险与后续

- **运行未接入**：管理 UI 与市场只覆盖“包管理”，插件真正运行、插槽渲染、WebView 隔离在真机生效仍需平台适配器与真机实测。
- **市场同步**：v1 是单设备目录；跨设备共享需要手动复制目录文件或后续实现私有 Git / 局域网索引。
- **包来源可信**：只有 sha256 完整性，无签名；市场包可被篡改者连同目录一起替换。
- **状态恢复**：坏 `state.json` / `market.json` 不会被静默覆盖：界面显示不可读提示，并在读取出错期间禁用安装/加入市场等写操作；旧内容仍以 `.bak` 保留，恢复需用户或后续工具处理。
