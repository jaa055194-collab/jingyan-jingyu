# R3/T4 「用量与对账」客户端 PR2 · Before/After 证据

- 工单：R3 T4「能力用量、预算与对账」PR2（客户端）；接口与页面口径见 `docs/r3/t4/ledger.md`（宿主 PR1）与 GPT大人《R3 T4 实施建议》§5、§6.1/§6.2 (A13)。
- **Before**：`main@94b61f0023db0a7a9f3aefe112d5d74d4c7b5ba9`（本分支 base，未改任何客户端文件）。
- **After**：分支 `agent/r3-t4-ui/usage-t4-8b4817c5d032`（本工作树，尚未提交）。
- 真实 Flutter widget 渲染（`matchesGoldenFile` 落盘），**不是 Android 模拟器/真机截图**，也不证明真实宿主端到端或真实供应商扣费。

## 固定条件（两阶段完全一致）

| 条件 | 值 |
|---|---|
| 视口 | 390 × 844 逻辑像素，设备像素比 1.0 |
| 主题 | `buildAppTheme(Brightness.light)`（浅色） |
| 字体 | `C:\Windows\Fonts\simhei.ttf` 以 `Ahem`/`Roboto`/`CaptureCJK` 载入；正文与 Chip 标签钉到 `CaptureCJK` |
| 图标 | Flutter SDK `bin/cache/artifacts/material_fonts/materialicons-regular.otf` |
| 入口页夹具 | `ModelAccessScreen`：1 个 Provider、1 个 AI「鲸 A」（`profile-a`）、今日已记录 18400 tokens、日预算 100000、语音合成有未结算用量 |
| 对账页夹具 | 只读 `UsageAttemptsApi` 假宿主（端口无任何写方法）：`schemaVersion=usageAttempts/1`、预算日 2026-12-19、窗口 2026-12-13 至 2026-12-19 |
| 滚动 | 入口两图都把「预算与用量」组头钉到滚动视口顶部（`Scrollable.ensureVisible(alignment: 0.0)`） |

## 场景与对照

| 场景 | Before | After | 说明 |
|---|---|---|---|
| 模型接入 · 该 AI 今日用量卡 | `before/model-access-usage-card.png` | `after/model-access-usage-card.png` | 同视口/主题/夹具/滚动位置；Before 只有「配置预算」，After 多出「用量与对账」入口 |
| 对账页 · 默认（有记录） | **无基线对应物** | `after/reconciliation-default.png` | After-only：待核实笔数与最早时间、受影响能力/额度、当前预算日额度（已确认/仍预留/剩余可用/上限） |
| 对账页 · 明细行 | **无基线对应物** | `after/reconciliation-items.png` | After-only：能力、预算层、执行端、预算日、发起时间、状态、单位、预留/已结/仍预留、原因、脱敏请求编号 |
| 对账页 · 待核实与未知 | **无基线对应物** | `after/reconciliation-pending.png`、`after/reconciliation-pending-items.png` | After-only：上界未知→「上界未知，已暂停此额度」，未知金额显示「未知」而非 0，原因码文案 |
| 对账页 · 空窗口 | **无基线对应物** | `after/reconciliation-empty.png` | After-only：如实显示「没有已记录的用量尝试」，不显示 0 |
| 对账页 · 读取失败 | **无基线对应物** | `after/reconciliation-error.png`、`after/reconciliation-no-connection.png` | After-only：失败/未连接只显示失败与重试，不保留旧页、不伪造数字 |
| 设置页「AI 与语音」组 | `before/settings-ai-entry.png` | — | 额外上下文：本 PR 入口按 GPT 建议放在模型接入的用量卡上，设置组未改 |
| 既有 Agent 用量面板 | `before/agent-usage.png` | — | 额外上下文：`AgentUsageScreen` 保持不变 |

`before/settings-ai-entry.png` 与 `before/agent-usage.png` 由基线工作树中的 `scratch/capture/usage_reconciliation_baseline_capture_test.dart` 渲染后复制到本目录（该驱动不在本分支内）。`before/model-access-usage-card.png` 由本分支的 `test/t4_usage_before_capture_test.dart` 在基线修订上渲染，该驱动带基线 SHA 栅栏，不会在后续分支上覆盖 Before 图。

## 运行

从 `apps/client_flutter` 运行（`--update-goldens` 才会落盘；新工作树先 `flutter pub get --offline`）：

```powershell
# Before（仅在基线修订、未改客户端文件时）
flutter test --no-pub --update-goldens test/t4_usage_before_capture_test.dart `
  --dart-define=T4_BEFORE_CAPTURE=true `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=<FLUTTER_ROOT>\bin\cache\artifacts\material_fonts\materialicons-regular.otf

# After
flutter test --no-pub --update-goldens test/t4_usage_after_capture_test.dart `
  --dart-define=T4_AFTER_CAPTURE=true `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=<FLUTTER_ROOT>\bin\cache\artifacts\material_fonts\materialicons-regular.otf
```

两个驱动默认 `skip`（缺少 `--dart-define` 时只登记一个跳过用例），不影响常规 `flutter test`。金图写到 `../evidence/r3/batch2/T4/{before,after}/`；本工作树为稀疏检出，`evidence/` 不在检出范围内，落盘前需先创建该目录或 `git sparse-checkout add apps/client_flutter/evidence/r3/batch2/T4`。

本次运行结果：Before 驱动 1/1 通过；After 驱动 5/5 通过（Flutter 3.50.0 / Dart 3.14.0，Windows）。

## 文件与 SHA-256

| 文件 | 字节 | SHA-256 |
|---|---:|---|
| `before/model-access-usage-card.png` | 48809 | `67fc3ab2b36bd622c892456ff66add3f9bdc3464fe19ecd5c4febe5e5f9a15cd` |
| `before/settings-ai-entry.png` | 53039 | `730bb950fa5c0b901641e5aceed312ab79acf1e39c064b77acd8c9a8b8db568e` |
| `before/agent-usage.png` | 42428 | `b2a59a8a6941a12908da9ce97a099875bc1367481165de4d14d89751a7669e95` |
| `after/model-access-usage-card.png` | 47359 | `9c022884307d51f0a14d6d36ea2fec893cb395d04da909dc3ac5d169c202bfec` |
| `after/reconciliation-default.png` | 56245 | `888af5d2a82304994c9b863bc776338c80202380694dd77c485e2dcda1411a94` |
| `after/reconciliation-items.png` | 60160 | `04e76c116f982f838a3a9aeb3860f4ba4bb6a0341c4bff11652a34894389d242` |
| `after/reconciliation-pending.png` | 57517 | `491104d9894b4d0b663af0ec6ee5e4face76648282d1d532728a34ab918d3dd6` |
| `after/reconciliation-pending-items.png` | 59208 | `43fbc7e9bcfbecbf9e97421ea9081ac0eef59755c5ff61db36c746254101dfb4` |
| `after/reconciliation-empty.png` | 42205 | `02162cd833bca74a628d034175287675143bf13b82b64d0f852f38c5ea2c807c` |
| `after/reconciliation-error.png` | 15534 | `91b5b7fa7b55cd18f0ada7e4c6d3e074a7a971beb7017b477f8c9dd28ccad1ed` |
| `after/reconciliation-no-connection.png` | 15064 | `e4ef8eb228cae03127d15e861392fad51d96ef5b99f5c05eeccf7630c4b61807` |

## 相对契约 §8 / §7 的偏离与边界

1. **不做 `recheck`**：客户端没有任何 POST，页面只读（刷新、加载更多、复制脱敏请求编号）；不存在手动填费用、清零或强制释放入口。
2. **不做手机 BYOK / 本地推理计量**：页面只按宿主给的 `executor`/`backend` 如实显示，不在客户端计算设备消耗或离线额度。
3. **不消费单笔详情路由** `GET .../usage/attempts/{publicId}`（含 `receipts[]`）：本 PR 只有列表页，详情解析与页面未接线。
4. **`summary.buckets` 是当前预算日状态**（按 ledger-audit 口径），不是窗口合计；页面把该段标题写为「当前预算日额度」并标注预算日，明细行才覆盖所选窗口。
5. **`outstanding` 覆盖该 AI 的全部待核实**（尊重筛选，不受窗口限制），`outsideWindow` 时页面如实提示窗口之外仍有待核实。
6. **`zoneRevision` 可为 null**；`200 {"configurationRequired": true}`（单键）映射为「尚未配置预算」状态，不显示任何数字；该标记与页面字段混用时整页拒绝。
7. **严格解析**：精确键白名单（`StrictJsonObject`）、金额为规范非负十进制字符串（`^(0|[1-9][0-9]*)(\.[0-9]+)?$`，≤64 字符）、`null`=未知且绝不当作 0、未知枚举/能力/预算层整页拒绝、时刻必须 `Z` 结尾（本地/偏移形式拒绝）、预算日拒绝 2026-02-31 类回滚、页大小不得超过请求 `limit`、页内 `publicId` 不得重复、空页不得带 `nextCursor`、游标 ≤512 字符且无控制字符；days 1..30、limit 1..100、非法 AI 标识在请求前抛错；一次读只发一次有界 GET（无重试、无 owner 查询参数）。
8. **`budgetLayer` 只接受 B0–B4**（`b0Life`/`b1FastBrain`/`b2DeepChat`/`b3Proactive`/`b4Maintenance`）：Agent 尝试由 `origin='agent'` 标识并仍须给出真实预算层；宿主若发 `budgetLayer='agent'`，整页会被拒绝（已与 ledger-audit 对齐，宿主侧改为发真实层）。

## 已知限制

- 无物理设备/模拟器、无真实宿主与真实供应商；夹具为合成数据，仅证明客户端渲染与严格解析。
- 尚未与宿主 PR1 的真实路由联调；宿主 JSON 与本目录夹具同形（`usageAttempts/1`），若宿主读模型调整需同步改解析器。
- 未跑全量客户端测试；仅运行本 PR 新增用例及所改文件直接相关的 `model_access_screen_test.dart`、`settings_model_access_entry_test.dart`。
