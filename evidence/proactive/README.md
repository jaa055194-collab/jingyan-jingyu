# 模型主动联系可诊断性截图

- 基线：当前分支的 `HEAD` / `c156089a1f027bbf435e6eb24844876d7584f6eb`；Before 捕获时仅临时还原 `owner_model_proactive_card.dart` 与 `owner_model_proactive_api.dart`，捕获后恢复任务实现。
- 场景：未授权、L3、本人私聊许可存在、账户未停止、固定 UTC 偏移未设置、B3 不可用。Before 使用旧宿主响应形状；After 在同一业务状态下追加 `budgetBlockReason=b3NotConfigured`。
- 视口与主题：390×844，DPR 1，项目浅色主题；模拟宿主，无真实网络、密钥、发送或音频。
- `before-proactive-budget.png` / `after-proactive-budget.png`：卡片顶部初始状态。
- `before-proactive-cta.png` / `after-proactive-cta.png`：相同数据与视口，均执行一次最大幅度向上拖动至底部，展示草稿保存层级与不开启提示。
- 范围：五门槛状态聚合，预算/模型配置入口，未授权主/次 CTA。并非每个门槛都有跳转。
- 原因码只分类实际 B3 使用门槛：`b3NotConfigured`、`b3Exhausted`、`b3UsageUnknown`、`budgetInvalid`。当前 `_budget` 不检查 chat 绑定或 provider 启停，本任务不宣称覆盖这两种诊断。

复现（在 `apps/client_flutter`，以实际 Flutter SDK 路径替换图标字体路径）：

```text
flutter test --no-pub --timeout 45s test/p1_deadend_evidence_capture_test.dart \
  --dart-define=CAPTURE_MODE=before \
  --dart-define=CAPTURE_DIR=<repo>/evidence/proactive \
  --dart-define=CAPTURE_CJK_FONT=C:/Windows/Fonts/simhei.ttf \
  --dart-define=CAPTURE_ICON_FONT=<flutter>/bin/cache/artifacts/material_fonts/materialicons-regular.otf
```

After 将 `CAPTURE_MODE` 改为 `after`。两次运行均 1/1 通过；普通测试运行未传这些参数时该证据工具跳过。
