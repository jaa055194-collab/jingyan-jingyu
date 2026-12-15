# P2-10 导出范围提示 Before/After 证据

## 修订与范围

- **Before**：`64c2bcc116cda9a3aaacdcf2a2165422d69ccde0`（main 基线）**客户端 + 基线形态导出响应**
  （`coverage.scope = 'chatHistory'`、`pendingDomains = [persona, memories, attachments]`）。
- **After**：分支 `agent/export/fix-audit-p2-c26d5883996d`（UI 改动提交 `b23a668d`）**客户端 + 新形态导出响应**
  （`coverage.scope = 'accountData'`、四域 included、4 个不支持域、附件字节部分排除）。
- **兼容图**：同一分支 **新客户端 + 旧聊天包**（文案应与基线一致）。
- 这是**同场景对比**，但两种响应形态不同，属于"基线客户端 + 旧包 / 新客户端 + 新包"；不构成"同一响应下的
  纯客户端差异"声明。兼容图用于证明新客户端对旧包仍显示基线文案。
- 全部为**真实 Flutter widget 渲染**（`matchesGoldenFile` + `--update-goldens` 落盘），不是 mockup；
  **不是 Android 模拟器/真机截图**，也不证明真实宿主端到端。

## 固定条件

| 条件 | 值 |
|---|---|
| 视口 | 390 × 844 逻辑像素 |
| 设备像素比 | 1.0 |
| 主题 | `buildAppTheme(Brightness.light)`（浅色）；捕获时把 `textTheme`/`primaryTextTheme`/dialog 文本样式钉到 `Roboto`（与仓库既有截图夹具一致） |
| 字体 | `C:\Windows\Fonts\msyh.ttc` 以 `Ahem`/`Roboto` 载入；图标 `MaterialIcons-Regular.otf`（`FLUTTER_ROOT` 或 `%LOCALAPPDATA%/Programs/Flutter/flutter`） |
| 页面 | `BackupQuotaScreen(api: LifecycleApi(假 HostConnection))`（真实生产 widget 树，lib/features/lifecycle/backup_quota_screen.dart） |
| 交互 | 进入页面 → 点击"导出"（`Key('export-lifecycle')`）→ `ensureVisible(Key('lifecycle-action-notice'))` 把范围提示横幅滚入视口 |
| 数据 | 假连接只回答本页所需 3 个只读 GET（配额/离开清点/清理预览）与 1 个导出 POST，其余请求抛错；配额/清点/清理预览三份 fixture 在两种形态下**完全相同** |
| 导出响应 | 合成夹具，字段与对应版本 host 断言一致：基线形态 = `default_host_chat_export_test` 断言的 `coverage`；新形态 = `owner_data_export_test` / `export_capabilities.dart` 的 `domains`/`coverage`（counts/excluded/domains/coverage 字段同构） |
| 文件数 | 两种响应均为 6 个文件（manifest/SHA256SUMS/persona/memories/attachments/一个会话 JSONL），仅 manifest 形态与 counts 不同 |

## 配对与补充图

| 场景 | 图 | 说明 |
|---|---|---|
| 基线客户端 + 旧聊天包 | `before/baseline-old-client-old-chat-package.png` | 显示基线文案"当前仅导出有权读取的聊天记录；不包含人格、记忆和附件内容，不是完整账号备份。" |
| 新客户端 + 新账号数据包 | `after/new-client-new-package.png` | 显示新文案"当前导出不包含：provider/密钥配置、账号设置、VRM 模型资产、设备本地模型、附件（超出传输预算的部分未导出）。不是完整账号备份。"；不再出现"仅导出聊天记录" |
| 新客户端 + 旧聊天包（兼容） | `after/new-client-old-chat-package.png` | **兼容证据**：文案与基线图逐像素一致（SHA-256 相同），证明旧包在新客户端仍显示基线提示 |

## 文件与 SHA-256

| 文件 | 字节 | SHA-256 |
|---|---:|---|
| `before/baseline-old-client-old-chat-package.png` | 64356 | `10854eedbfe1ac331b73995062c9316051b0aebbca3d22f9f69e2a645f9b958d` |
| `after/new-client-old-chat-package.png` | 64356 | `10854eedbfe1ac331b73995062c9316051b0aebbca3d22f9f69e2a645f9b958d` |
| `after/new-client-new-package.png` | 61730 | `0e70119294b5d57cad67d82391289835baf3bee4c14b85fe46ee34ac94150b83` |

## 复现

驱动：`apps/client_flutter/test/p2_10_export_scope_evidence_capture_test.dart`（默认 `skip`，
需 `--dart-define=P2_10_CAPTURE=true`；`P2_10_NEW_UI=true` 只在新分支启用"新包"用例；
`P2_10_GOLDEN_ROOT`/`P2_10_GOLDEN_OLD`/`P2_10_GOLDEN_NEW` 指定输出）。

本分支（After + 兼容图），从 `apps/client_flutter`：

```powershell
$env:FLUTTER_ROOT='C:\Users\hu888\AppData\Local\Programs\Flutter\flutter'
flutter test --no-pub --update-goldens `
  --dart-define=P2_10_CAPTURE=true `
  --dart-define=P2_10_NEW_UI=true `
  --dart-define=P2_10_GOLDEN_OLD=after/new-client-old-chat-package.png `
  --dart-define=P2_10_GOLDEN_NEW=after/new-client-new-package.png `
  test/p2_10_export_scope_evidence_capture_test.dart
```

基线（`64c2bcc1` 的临时工作树 `wt-base`），同一驱动文件临时拷入 `test/`、输出写到工单目录临时路径，
取证后已删除临时驱动与临时目录（基线树 `git status` 干净、HEAD 未变）：

```powershell
$env:FLUTTER_ROOT='C:\Users\hu888\AppData\Local\Programs\Flutter\flutter'
flutter test --no-pub --update-goldens `
  --dart-define=P2_10_CAPTURE=true `
  --dart-define=P2_10_GOLDEN_ROOT=../../../../tmp-p2-10-before/ `
  --dart-define=P2_10_GOLDEN_OLD=baseline-old-client-old-chat-package.png `
  test/p2_10_export_scope_evidence_capture_test.dart
# 产物复制到本目录 before/ 后删除 tmp-p2-10-before/
```

运行结果：基线 `+1 ~1: All tests passed!`（新包用例在基线 UI 下 skip）；本分支 `+2: All tests passed!`。
驱动内断言：旧包 → 基线文案三段 + 不含文件内容；新包 → 新文案全文 + 不再出现"仅导出聊天记录" +
不含文件内容。

## 已知限制

- 无物理设备/模拟器、无真实宿主与真实 provider；仅为 widget 渲染证据。
- 导出响应为按对应版本 manifest 结构合成的夹具（不是本次运行从宿主抓取的真实包）；字段同构由 host 侧
  定向测试（`default_host_chat_export_test` / `owner_data_export_test` / `export_preflight_test`）断言。
- 截图为"点击导出后把提示横幅滚入视口"的滚动位置，页面顶部内容会被 AppBar 截断（真实滚动状态）。
- 未修改 UI 源码以外的任何界面；`design-system/jingyu/pages/tools.md` 中的旧文案清单未同步更新。
- 新增的宿主预检路由（`/lifecycle/export/preflight`、`/lifecycle/import/preflight`）客户端尚未接入，
  本证据不涉及。
