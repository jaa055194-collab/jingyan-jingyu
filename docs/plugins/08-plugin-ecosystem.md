# 08 · B3b 安装源、远程市场索引与兼容诊断

> 基线：GitHub `main` `fbf478bb9477a47920b16df84241b9355a8bee19`。本切片只增加 `jingyu_plugin_runtime` 的独立生态模块、IO 适配器、测试与本文；不改 Flutter 页面、全局 `runtime.dart`、现有 `PluginManager` / 设备本地 `PrivatePluginMarket`、公共 barrel 或依赖清单。

## 1. 范围与诚实边界

本切片提供可被客户端或工具接线的领域能力：

- 本地插件包、本地源码目录、Git 树和 tar/tar.gz 的统一 `inspect → 用户确认 → install/update` 流程；
- 显式启用后才访问的自定义 HTTP 市场索引，同源多页读取、本地搜索/分页、安装状态与宿主兼容诊断；
- 结构化、无包正文的操作日志，以及读取、检查和提交前的协作取消；
- `dart:io` 适配器。网络、文件与 Git 进程均在运行时核心之外，测试可用内存替身，不访问外部服务。

**本 PR 不新增可见 UI，也不把远程索引接入现有设备本地市场。** 调用方仍需在既有插件预览/权限确认界面展示真实检查结果并传入用户决定。没有新增发布者签名、远程索引离线缓存、registry/workspace link、HMR、Agent/Host/MCP 或精确豁免绕过。

## 2. 安装源与确认边界

公共纯 Dart API 由 `package:jingyu_plugin_runtime/plugin_ecosystem.dart` 导出：

```dart
final installer = PluginInstaller(
  manager: manager,
  reader: reader,
  platform: 'windows',
);

final inspection = await installer.inspect(
  PluginInstallationSource.localDirectory(Uri.file('/path/to/plugin')),
);
if (!inspection.ok) {
  // 展示 inspection.issue / loadIssues；不得安装。
}

final result = await installer.install(
  inspection,
  userApproved: true,
  grantedPermissions: inspection.permissions,
);
```

来源类型：

| 来源 | 完整性与身份边界 |
|---|---|
| `localPackage` | 读取本地 `.jingyu-plugin`；可提供预期整包 sha256 |
| `remotePackage` | 从索引给出的 HTTP(S) 地址读取插件包；必须有预期整包 sha256 |
| `localDirectory` | 从含根 `plugin.json` 的目录确定性打包，再执行相同检查 |
| `git` | 在指定 ref/packagePath 下打包；返回完整 commit，提供 expectedCommit 时必须精确一致 |
| `tarball` | tar/tar.gz 内定位插件目录；必须提供预期归档 sha256 |

所有来源都复用 `loadPluginBundle`：包安全、manifest、API、平台、入口、配置 schema、依赖、`engines.jingyu` 和整包 sha256 不会因为来源或索引元数据而跳过。`inspect` 不写管理器状态；`install` 和 `update` 默认 `userApproved=false`，只有显式 `true` 才能进入既有管理器，并继续执行权限、版本递增与原子保存规则。确认阶段不会重新读取来源，避免“预览一个包、安装另一个包”。

`PluginInstaller` 的 `installSource` 只允许 `imported` 或 `market`；市场下载应使用后者，更新仍由既有管理器保留原来源。Git commit 与包/归档 sha256 是不同证据：commit 固定源码修订，sha256 固定实际检查的字节；两者都不是发布者签名。

### 取消和日志提交点

`PluginOperationCancellation` 是单向、协作式 token。读取/下载、检查前和管理器调用前都会检查；进入 `PluginManager.install/update` 后，取消**不代表事务回滚**，调用方必须采用管理器的真实结果。日志只带序号、时间、操作、阶段、级别、问题码以及安全的 id/version/hash/commit 字段，不保存插件正文、响应正文、URL 凭据或查询参数。

## 3. 自定义 HTTP 市场索引

```dart
final market = PluginMarketIndex(
  uri: Uri.parse('https://plugins.example/index.json'),
  transport: transport,
  remoteEnabled: true, // 默认 false；false 时不发起任何 HTTP。
  platform: 'android',
);

final page = await market.search(
  query: 'demo',
  offset: 0,
  limit: 50,
  installed: manager.installed,
);
```

索引契约示例：

```json
{
  "schemaVersion": 1,
  "entries": [
    {
      "bundleId": "com.example.demo",
      "name": "Demo Search",
      "description": "Local demo",
      "publisher": "Example",
      "version": "1.2.0",
      "source": "packages/demo-1.2.0.jingyu-plugin",
      "sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
      "platforms": ["android", "windows"],
      "engines": {"jingyu": ">=0.1.0 <0.2.0"},
      "signature": {
        "schemaVersion": 1,
        "algorithm": "ed25519",
        "keyId": "<64 lowercase hex>",
        "signature": "<128 lowercase hex>"
      }
    }
  ],
  "next": "index-page-2.json"
}
```

`next` 可相对当前页，但只允许同源 HTTP(S)；页数、条目数、响应字节、JSON 深度和字符串/集合尺寸均有上限。第一次或 `refresh=true` 的读取只有全部页合法才发布缓存；任一页失败会作废旧缓存，不发布部分页，也不继续静默展示旧索引。重叠刷新使用单调 generation，较慢旧响应可以返回自己的完整结果，但不能覆盖较新快照。成功后的搜索只过滤缓存，不把 query 发给服务器。索引不设置 cookies、授权头或上传内容，相对 `source` 可指向包 CDN，但与 `remotePackage` 一样拒绝凭据、query 和 fragment；分页 `next` 自身的 query 只用于同源翻页。

每行包含 `available / installed / updateAvailable / installedNewer / incompatible / unsupportedPlatform` 之一，并保留宿主兼容性、已安装快照与诊断。版本使用 `pub_semver` 精确比较；非法已安装 id 重复或版本数据会 fail-closed，不静默忽略。索引条目的 name/version/permissions/platform/engines 只用于发现与预览，下载后仍须用 `remotePackage` 对真实包执行第 2 节检查。可选 `signature` 按 B5 detached envelope 透传，但它只是不可信验签输入；必须另有本机信任公钥，且实际包的 id/version 也必须与索引一致，不能由索引自证发布者。生产 UI、独立信任配置和禁用生命周期见 [11-plugin-production.md](11-plugin-production.md)。

## 4. IO 与 Android 离线边界

`package:jingyu_plugin_runtime/plugin_ecosystem_io.dart` 单独暴露 `dart:io` 适配器。HTTP 有响应上限、有限同源重定向和取消；目录/tar 条目拒绝绝对路径、越界、链接、重复和超限输入。Git 使用浅/部分克隆，显式 ref 或 commit 先 fetch 到 `FETCH_HEAD` 再核对，archive 以有界 stdout 读取；进程环境采用白名单，隔离 askpass 与 `GIT_CONFIG_*`。进程默认 30 秒超时，取消/输出超限会终止，POSIX 在 grace period 后升级 SIGKILL；输出流收尾也有有限等待，不能因子进程继承管道而无限挂起。

- 文件/目录适配器只能访问调用方已有权限的路径；本 PR 没有新增 Android 系统目录选择器或原生权限。
- 需要本机 `git` 进程的来源在不支持进程的平台（通常包括 Android）返回 `gitUnsupported`，不会把未获取的包报成安装成功。
- 断网时远程索引/远程包明确返回传输失败，**不等于已安装插件损坏**。既有本地包、设备本地市场与 Android 私有 WebView 路径未改动。
- 本切片没有新增 Android 断网设备测试，因此不宣称补齐“安卓全离线”验收；B1/B2 的页面运行证据与本批领域/IO 测试分别成立。

## 5. 验证

最终验证命令、测试数量与 CI 结果记录在 PR。覆盖重点包括：各来源的真实读取与失败、hash/commit/路径/体积边界、审批与取消前后、管理器拒绝后的状态保持、索引默认零网络、跨页原子缓存、搜索分页、安装/更新/不兼容状态，以及索引到真实包安装的端到端流程。
