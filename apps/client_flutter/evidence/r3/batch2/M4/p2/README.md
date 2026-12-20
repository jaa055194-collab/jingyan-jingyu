# R3/M4 PR2 证据：群 AI 状态/设置页与定位失败三态（Flutter）

本目录放 M4-2（PR2）Flutter 侧的同场景 Before/After 截图与驱动。截图都是**真实生产 widget 的 Flutter 渲染结果**（`matchesGoldenFile` 落盘），驱动用真实 `GroupAiSettingsScreen` + 真实 `GroupAiApi` 严格解析 + 只读假 `HostConnection`（不发 HTTP、不连数据库、无真实账号），以及真实 `ChatPane` + 合成会话；**不是** mockup、**不是** Android 真机/模拟器截图，也**不**证明真实宿主端到端（宿主契约由宿主侧定向测试证明）。

## 修订

| 角色 | 修订 / 分支 | 工作树 |
|---|---|---|
| Before | 基线 main `d52950d9`（detached） | `wt-base`（取证后已删除临时驱动，基线受跟踪文件未改动） |
| After | `agent/m4-p2/search-m4-c3db9b8f86e9`（本 PR2 Flutter 改动） | `wt-p2` |

## 固定条件（Before / After 完全相同）

| 条件 | 值 |
|---|---|
| 群 AI 页 | `GroupAiSettingsScreen(conversationId: 'group-evidence', canEdit: true, …)`，外层 `MaterialApp(debugShowCheckedModeBanner: false)`，根节点 `RepaintBoundary(key: 'group-ai-evidence')` 即捕获对象 |
| 群 AI 数据 | 同一份合成宿主：`ai-settings` = `{dailyCap:12, maxPerRound:1, minIntervalSeconds:30, autonomousInterjection:true, interjectionGapSeconds:600, hosting:false}`；`ai-stats` 见驱动（`ledger` / `ruleOnly` / `hidden` 三种 `cost`，以及 404 的旧宿主） |
| 定位页 | `ChatPane(model: _LocateModel)`：合成 40 条历史消息（账号 `alice`、会话 `g`），先拖动到历史区（offset > 48），再发布一次 `NotificationOpenRequest(messageId: 'history-999', seq: 999)`（目标不在已加载历史中） |
| 视口 | 390 × 844 与 1280 × 960 逻辑像素；设备像素比 1.0（落盘 PNG 即同像素） |
| 主题 | `buildAppTheme(Brightness.light)`（浅色）；`textTheme` 字体族钉到已载入的 `Roboto` |
| 字体 | Windows 微软雅黑 `C:/Windows/Fonts/msyh.ttc` 以 `Roboto` / `Ahem` / `FlutterTest` 载入；`MaterialIcons` 载入 Flutter SDK `bin/cache/artifacts/material_fonts/materialicons-regular.otf` |
| 时间 | 采集机时区为 Asia/Shanghai（UTC+08:00），`nextAllowedAt` 按本机时区显示；宿主值固定为 `2099-01-02T03:04:05.000Z` 与 `null` |
| 捕获方式 | `matchesGoldenFile` + `--update-goldens`；驱动默认 `skip`（`M4_P2_CAPTURE` / `CAPTURE_STAGE` 未设置时不运行） |

## 配对

| 场景 | Before | After | 说明 |
|---|---|---|---|
| 群 AI 设置 + 状态 390×844 | `group-ai-status-390x844-before.png` | `group-ai-status-390x844-after.png` | 同视口/主题/数据/滚动位置（未滚动）。Before 只有设置表单（每日上限、每轮次数、自主插话间隔、开关、静音）；After 在表单上方新增「群 AI 状态（宿主）」（今日成功 5/上限 12、剩余 7、预算日、两个 AI 的成功数/有效间隔/静音/下次允许时间）与「群 AI 费用（模型账本）」（尝试 5、已结算 3、待核对 1、不扣费 1，**未知费用不填 0** 的红字提示）。After 的「每轮每个 AI 最多次数」为固定只读的 1 |
| 群 AI 设置 + 状态 1280×960 | `group-ai-status-1280x960-before.png` | `group-ai-status-1280x960-after.png` | 同上，宽视口 |
| 定位失败三态 390×844 | `locate-unavailable-390x844-before.png` | `locate-unavailable-390x844-after.png` | 同一目标 `history-999`（不在已加载历史）。Before：目标找不到时**跳回最新边**（显示 31–40）并释放阅读上界，没有任何提示；After：补拉历史仍找不到，列表**停在原位置**（显示 25–33）并显示「原消息暂不可查看」+「已保留当前阅读位置」提示，不回最新边 |

## After-only 补充图（不构成配对声明）

| 文件 | 场景 |
|---|---|
| `group-ai-rules-only-390x844-after.png` | 规则 S1 回复：`cost` 可见且 `modelCalls=0` → 「规则回复不调用模型，无模型费用」，不显示任何调用次数 |
| `group-ai-cost-hidden-390x844-after.png` | 调用方不是模型账本主体：`cost={visible:false}` → 「费用明细仅模型账本主体可见」，成功计数仍可读 |
| `group-ai-old-host-390x844-after.png` | 旧宿主没有 `ai-stats` 路由（404）：「宿主不支持群 AI 状态查询」，不显示任何伪造数字，设置表单仍可读取与保存 |

## 文件与 SHA-256

| 文件 | 字节 | SHA-256 |
|---|---:|---|
| `group-ai-status-390x844-before.png` | 54975 | `4776d0197a396109765407f67c43a02c4c27811eb7299b1776c5e9cf05a08661` |
| `group-ai-status-390x844-after.png` | 68380 | `0370f36221a6dc0b388ce4df568ce7976e1c24e87706115642fb499d9938967f` |
| `group-ai-status-1280x960-before.png` | 66592 | `aeb0183dd88f4028851c8220258b1b500a76e67b55570042f21179c103dcdab8` |
| `group-ai-status-1280x960-after.png` | 90345 | `673120d4249caf7d34ba722ecdc1c194cbd6fa9f7e7131ef65ff1e7702498b42` |
| `locate-unavailable-390x844-before.png` | 38009 | `cc7439f009d77e70ecd0866a598ea9536b8ec1870b9d6ea4c27e1e0a7cdaf555` |
| `locate-unavailable-390x844-after.png` | 42649 | `a5208cc69a9af4f223ffe41b9118432197363855c1cecc8fe56f213bf4d08f48` |
| `group-ai-rules-only-390x844-after.png` | 66368 | `4482d64a323861e55f2f145677effb3978eea194586bd962c4276b84b6ebbf78` |
| `group-ai-cost-hidden-390x844-after.png` | 69529 | `70ba9abc7e3c4cdd6c2992dadd8402245ea44e552d0924988363db1d3b5be5ae` |
| `group-ai-old-host-390x844-after.png` | 63072 | `4704e6cea007d36c6bd59b2fb749b610639bc79dc212b5729a4142b1c90cde77` |
| `group_ai_settings_capture_test.dart` | — | 群 AI 驱动（After 版，提交在本分支） |
| `locate_unavailable_capture_test.dart` | — | 定位驱动（Before/After **同一份源码**，两版均编译运行） |

## 复现

After（从 `apps/client_flutter`，仅 `--update-goldens` 才落盘）：

```powershell
$font = 'C:/Windows/Fonts/msyh.ttc'
$icons = '<flutter-sdk>/bin/cache/artifacts/material_fonts/materialicons-regular.otf'
flutter test --no-pub --update-goldens `
  --dart-define=M4_P2_CAPTURE=true `
  --dart-define=CAPTURE_CJK_FONT=$font `
  --dart-define=CAPTURE_ICON_FONT=$icons `
  evidence/r3/batch2/M4/p2/group_ai_settings_capture_test.dart

flutter test --no-pub --update-goldens `
  --dart-define=CAPTURE_STAGE=after `
  --dart-define=CAPTURE_CJK_FONT=$font `
  --dart-define=CAPTURE_ICON_FONT=$icons `
  evidence/r3/batch2/M4/p2/locate_unavailable_capture_test.dart
```

Before（同一工单的基线工作树 `wt-base`，`main@d52950d9`）：

```powershell
# 1) 定位驱动：同一份源码直接复制到 wt-base 的同名路径后运行（只需把 STAGE 换成 before）
Copy-Item wt-p2/apps/client_flutter/evidence/r3/batch2/M4/p2/locate_unavailable_capture_test.dart `
  wt-base/apps/client_flutter/evidence/r3/batch2/M4/p2/
flutter test --no-pub --update-goldens `
  --dart-define=CAPTURE_STAGE=before `
  --dart-define=CAPTURE_CJK_FONT=$font `
  --dart-define=CAPTURE_ICON_FONT=$icons `
  evidence/r3/batch2/M4/p2/locate_unavailable_capture_test.dart

# 2) 群 AI 驱动：基线页面没有 `loadStats` 参数，临时驱动 = 本目录驱动去掉
#    `loadStats: () => api.readStats(_group),` 这一行与四个状态专用用例，
#    并把 golden 名改成 `-before.png`；fixture/宿主/视口/主题/pump 完全相同。
#    取证后已从 wt-base 删除，未提交到基线。
```

## 已知限制（如实记录）

- 假 `HostConnection` 不解析 query、不发 HTTP、不连数据库；真实宿主的 `ai-stats` 授权、预算日、费用聚合与 404 语义由宿主侧测试证明，不在图范围内。客户端对 `ai-stats` 的严格解析（多余/缺失键、类型、非负、`remainingToday` 自洽、`perAi` 升序唯一、30 秒下限、UTC 时间、`cost` 两种形状与自洽）由 `test/group_ai_api_test.dart` 覆盖。
- 群 AI 页只截取了两种视口下 `ledger` 形态的配对；`ruleOnly` / `hidden` / 旧宿主 404 三种状态只有 390×844 的 After 补充图，没有基线对应物。
- 定位失败配对使用合成 `ShellViewModel`：After 中 `loadMessageHistoryAround` 走基类默认实现（返回「未找到」），**没有**在截图里演示真实的宿主补拉。真实补拉（同步到包含目标的一页 + 目标附近有界历史页 + `mergeBackfilledRows`）与已读上界由 `test/runtime_locate_test.dart`、`test/chat_locate_test.dart`、`test/runtime_notification_tap_test.dart` 覆盖。
- 无物理设备/模拟器、无真实宿主与真实 provider、无无障碍验收；字形为 Windows 微软雅黑，与真机默认字体不同；`nextAllowedAt` 的显示时区取决于采集机时区。
- `group-ai-status-1280x960-*.png` 中表单在首屏下方，未滚动；Before/After 均停在同一滚动位置（顶部）。
