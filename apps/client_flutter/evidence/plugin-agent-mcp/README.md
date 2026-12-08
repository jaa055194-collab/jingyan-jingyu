# Agent / MCP 生产激活与跨启动信任：Before / After 视觉证据

对应 `docs/plugins/12-plugin-agent-mcp.md` §5。所有 PNG 都是 `flutter test` 的
`flutter_tester` 真实渲染 Flutter widget 后用 `RenderRepaintBoundary.toImage()`
导出的，不是 mockup；但也不是真机、真实 MCP 服务器或真实发布者证据（见 §5）。

## 1. 对照基线

| 项 | 值 |
|---|---|
| Before | GitHub `main` `1a183ad5eb603f66c10b3d6115d6dbcbad7b57b5` 的插件界面快照；本仓库本地根提交 `e29c746`（`chore: main snapshot 1a183ad`，树与 main 相同） |
| Before 工作树 | `C:\jgy\baseline`（`git worktree add C:\jgy\baseline e29c746`，仅本地，不联网） |
| After | 当前工作树 `C:\jgy\repo`（本分支未提交改动） |
| 基线说明 | 本 PR 已基于最新 `main` `db7889307026aeecc543e75a5b886140d4ff77b3` 重放改动（该提交之后 main 合入与本功能无关的 device-fixes）；`plugin-center` / `plugin-details` / 信任对话框不在这批 device-fixes 的改动文件内，因此 Before 仍以 `1a183ad` 快照为对照 |
| 渲染环境 | `flutter test` + `flutter_tester`（`--enable-software-rendering --skia-deterministic-rendering`），DPR 1，textScale 1 |
| 字体 | 中文/正文 `C:\Windows\Fonts\msyh.ttc`（同时注册为 `Ahem` / `Roboto` / `FlutterTest`），图标 `…/bin/cache/artifacts/material_fonts/materialicons-regular.otf`；截图 harness 另把对话框标题/正文字族钉到 `Roboto`（见 §6） |
| 视口 / 主题 | 412x915（手机）与 1280x800（桌面）；`buildAppTheme(Brightness.light)` |

## 2. 合成 fixture（Before 与 After 完全相同）

| bundle | 版本 | 状态 | 运行时 | 权限 / 网络 |
|---|---|---|---|---|
| `jingyu.demo.notes` | 1.2.0 | 已启用 | `webview` | `storage`、`ui.slot`；slots `settings.section`、`chat.sidebar` |
| `jingyu.demo.weather` | 0.9.0 | 已停用 | `webview` | `chat.read` |
| `jingyu.demo.agent` | 1.0.0 | 已启用 | `dart`，entry `main.dart` | `agent.tool` |
| `jingyu.demo.mcp` | 1.0.0 | 已启用 | `declarative`，entry `mcp.json` | `mcp`；`network: host-gateway`；一个 `streamable-http` server `local` |

Before 只安装（基线没有激活服务，这 4 个包保持未激活）；After 额外注入
`PluginActivationService`（内存 MCP 传输 + 内存信任存储），并保存一条设备本地
信任配置（真实 Ed25519 公钥，`requireSignatures: false`）。

## 3. 文件与对照

| 场景 | Before | After | 差异 |
|---|---|---|---|
| 插件中心顶部 412x915 | `before/before-plugin-center-412x915-light.png` | `after/after-plugin-center-412x915-light.png` | 顶部概览与 4 个已安装包一致；After 顶部不出现新区块（两个新区块在列表末尾） |
| 插件中心列表末尾 412x915 | `before/before-plugin-center-bottom-412x915-light.png` | `after/after-plugin-center-bottom-412x915-light.png` | 基线列表一屏放得下，滚到底与顶部相同、没有新内容；After 末尾新增「Agent / MCP 激活」与「发布者信任」 |
| 插件详情页 412x915 | `before/before-plugin-details-412x915-light.png` | `after/after-plugin-details-412x915-light.png` | 两张都以「插件行与入口」为锚点；After 在其下方新增「Agent 与 MCP 激活」，显示入口 `jingyu.demo.agent.main` 的 `Agent 扩展 · 已激活 · 1 个工具` |
| 发布者信任对话框 412x915 | `before/before-plugin-trust-dialog-412x915-light.png` | `after/after-plugin-trust-dialog-412x915-light.png` | Before 标题「发布者信任设置（仅本次会话）」+「保存本次信任配置」；After 标题「发布者信任设置」+「保存到本设备」，并说明保存在本设备 `trust.json`、重启后仍然生效 |
| 插件中心顶部 1280x800 | — | `after/after-plugin-center-1280x800-light.png` | 桌面宽度补充 |

像素尺寸：412x915 与 1280x800（PNG IHDR 校验）。

## 4. 复跑命令

Before（基线工作树；先把下面的测试文件原样复制到该工作树）：

```powershell
cd C:\jgy\baseline\apps\client_flutter
flutter pub get --offline
flutter test --no-pub evidence/plugin_agent_mcp_before_capture_test.dart --dart-define=CAPTURE_OUT=C:\jgy\repo\apps\client_flutter\evidence\plugin-agent-mcp\before --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\msyh.ttc --dart-define=CAPTURE_ICON_FONT=C:\Users\hu888\AppData\Local\Programs\Flutter\flutter\bin\cache\artifacts\material_fonts\materialicons-regular.otf
```

After（当前工作树）：

```powershell
cd C:\jgy\repo\apps\client_flutter
flutter test --no-pub evidence/plugin_agent_mcp_capture_test.dart --dart-define=CAPTURE_OUT=C:\jgy\repo\apps\client_flutter\evidence\plugin-agent-mcp\after --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\msyh.ttc --dart-define=CAPTURE_ICON_FONT=C:\Users\hu888\AppData\Local\Programs\Flutter\flutter\bin\cache\artifacts\material_fonts\materialicons-regular.otf
```

两个测试都只在设置了 `CAPTURE_OUT` 时才截图；普通 `flutter test` 里直接返回。

## 5. 截图里能看到的结果（After）

- 插件中心末尾：`已激活 bundle 2`、`失败 0`、`page runtime 2`、`工具 2`；工具箱列出
  `agent.echo`（Agent 扩展工具）与 `mcp__local__echo`（MCP 工具）；发布者信任为
  `可信公钥 1 个`、`撤销 keyId 0 个`、`要求签名：未开启（允许明确未签名包）`，
  并说明配置保存在本设备的 `trust.json`、重启后仍然生效。
- 详情页：`jingyu.demo.agent` 的入口 `jingyu.demo.agent.main` 状态 `已激活`、类型
  `Agent 扩展`、工具数 1；页面入口（notes）只标记 page runtime，不算 Agent/MCP 激活。
- 信任对话框：标题不再写“仅本次会话”，主按钮为「保存到本设备」，正文强调保存在本设备、
  重启后生效，且不接收私钥、不从远程索引自动建立信任。

## 6. 诚实的边界（不要当成真机证据）

- **widget 捕获**：`flutter_tester` 软件光栅 + `RenderRepaintBoundary.toImage()`，
  不是设备截图/录屏，也不代表 Windows/Android 客户端适配或真机行为。
- **MCP 是内存 fake 传输**：只实现 `initialize` / `tools/list` / `tools/call`，
  没有真实 MCP server、网络请求、进程或 stdio；不证明真实 MCP 互操作。
- **信任存储是内存实现**（`InMemoryPluginTrustStore`）：Ed25519 公钥由
  `signTestPackage` 在测试里现场生成，只用于展示“持久化后的界面状态”，不是真实发布者证明。
- **对话框标题/正文的字体是截图 harness 的补丁**：`buildAppTheme` 的
  `dialogTheme.titleTextStyle` / `contentTextStyle` 没有显式 `fontFamily`，生产里由
  系统默认字体渲染中文；`flutter_tester` 的默认测试字体没有中文字形，会显示缺字方块。
  两个 capture test 都用 `_captureTheme()` 把这两个字族钉到已加载的 `Roboto`（实际是
  msyh）——只影响截图，不改变应用主题或任何 `lib/**` 代码。
- **两张信任对话框的底层界面不同**：Before 的信任入口在远程索引面板（基线把信任配置
  放在那里），After 的入口在插件中心底部的「发布者信任」区块；对话框本身是同一功能的
  before/after，底部界面差异已在对照表说明。
- **模型侧仍未接入工具调用**：工具箱可见只证明宿主工具箱边界存在，不证明模型会调用
  插件工具；`docs/plugins/12-plugin-agent-mcp.md` §1.2 已声明本批不含模型工具调用。
- Before 的插件中心列表在 412x915 一屏内放得下，因此 `before-plugin-center-bottom-*`
  与顶部截图内容相同：这正是“基线没有额外区块”的证据，而不是截图失败。