# 媒体接入页 Before / After 证据

本目录只包含合成数据：Provider、AI、模型 ID 均为测试夹具，不含用户账号、飞书截图、密钥或 Live2D 测试模型内容。

## 场景

- 页面：模型接入 → 绑定矩阵
- 视口：412 × 915，DPR 1，浅色主题
- 数据：一个启用全部能力的合成 Provider、一个合成 AI，以及四类媒体的合成默认/显式绑定
- 驱动：`capture_test.dart` 通过真实 `ModelAccessScreen` 和 `Live2DImportPanel`（如适用）渲染；只替换网络/系统文件选择边界

## Before

- revision：`397ffe623503a929ded2bd830c2ddef79aaaedee`（main）
- 文件：`before-model-access-matrix-412x915-light.png`
- 结果：视觉理解、语音合成、语音识别、嵌入固定显示“未接入”，即使合成 Provider 已声明能力且绑定已存在

捕获命令（在 `apps/client_flutter` 下）：

```powershell
flutter test evidence/media-connect/capture_test.dart --update-goldens --dart-define=MEDIA_ACCESS_CAPTURE=true --dart-define=MEDIA_ACCESS_PHASE=before
```

## After

- revision：修复后的分支工作区（与最终提交的 UI 实现一致；PR 描述记录最终 head SHA）
- 文件：`after-model-access-matrix-412x915-light.png`
- 结果：同一合成 Provider/AI 场景下，四类媒体能力显示已绑定模型，账号默认与每 AI 矩阵可编辑；未配置/停用仍按真实状态提示

```powershell
flutter test evidence/media-connect/capture_test.dart --update-goldens --dart-define=MEDIA_ACCESS_CAPTURE=true --dart-define=MEDIA_ACCESS_PHASE=after
```

## Live2D 非 Live2D 包诊断

同一 412 × 915 / DPR 1 / 浅色场景，使用合成 MMD ZIP（PMX + PNG + readme），不含用户测试包内容。真实 `openLocalLive2DZip` 在 `setUpAll` 中完成本机预检并返回失败，真实 `Live2DImportPanel` 展示该失败；没有暂存文件或模型导入。

- Before：`before-live2d-mmd-import-412x915-light.png`，基线 revision `397ffe623503a929ded2bd830c2ddef79aaaedee`，提示“模型包格式有误，或超出本机预览限制。”
- After：`after-live2d-mmd-import-412x915-light.png`，修复后的工作区，明确提示检测到 MMD、需要 `*.model3.json` 与 `.moc3`，且不转换格式。

```powershell
flutter test evidence/media-connect/live2d_capture_test.dart --update-goldens --dart-define=LIVE2D_FORMAT_CAPTURE=true --dart-define=LIVE2D_FORMAT_PHASE=before
flutter test evidence/media-connect/live2d_capture_test.dart --update-goldens --dart-define=LIVE2D_FORMAT_CAPTURE=true --dart-define=LIVE2D_FORMAT_PHASE=after
```
