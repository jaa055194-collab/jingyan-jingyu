# 产品决策实施：UI Before/After 证据

- Baseline：main `7f04f97`（PR #287 合并点）。
- Changed：本 ticket 分支；PR 中会以 head SHA 标识。
- 同场景：390×844 逻辑像素、DPR 1、浅色主题；生产 Flutter 页面 headless golden 渲染，不是设计稿。
- 截图不含真实账号、宿主、聊天内容或厂商凭据。

## 2A：模型接入

| Before（main 现有 `model_hub` 首片） | After（本分支完整页） |
|---|---|
| `model-hub-before-390x844-light.png`（原 `evidence/model-hub/model-hub-overview-providers-after.png`，基线 main 实际页面） | `model-access-after-390x844-light.png` |

After 覆盖 Provider 卡片、停启用/编辑/删除、目录连接检查、账号默认、文本 fallback、绑定矩阵、预算/用量和未接线能力的诚实状态。Before 只有概览/文本/生图三个 Tab，无账号默认、fallback、矩阵或完整 Provider 生命周期。

## 5A / 7c：设置入口

| Before（main） | After（本分支） |
|---|---|
| `settings-ai-before-390x844-light.png` | `settings-ai-after-390x844-light.png` |

After 新增「AI 与语音」组：模型接入、音色工作台、梗库。颜色、字号、滚动位置和页面主题一致。

## 3A：群 AI 静音

| Before（main） | After（本分支） |
|---|---|
| `group-ai-mute-before-390x844-light.png`（只读说明，无静音控件） | `group-ai-mute-after-390x844-light.png`（按 AI 账户 ID 读取宿主状态、设置/取消静音） |

## 复现

```powershell
cd apps/client_flutter
flutter test --update-goldens --reporter expanded `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=<Flutter>\bin\cache\artifacts\material_fonts\MaterialIcons-Regular.otf `
  evidence\decision-plan\settings_ai_capture_test.dart `
  evidence\decision-plan\model_access_capture_test.dart `
  evidence\decision-plan\group_ai_mute_capture_test.dart
```

Before 截图需在 main `7f04f97` worktree 中分别用 `--dart-define=CAPTURE_PHASE=before` 运行 `settings_ai_capture_test.dart`，并运行 `group_ai_mute_before_capture_test.dart`。`model-hub-before` 来自 main 已提交的 `evidence/model-hub/model-hub-overview-providers-after.png` 同一真实页面。

## 未包含截图的部分

1A/7a/7b 已在 main 的其他 PR 交付；本 PR 不重复改这些页面。模型接入完整页、设置新增入口、梗库入口和群 AI 静音有上述真实截图。
