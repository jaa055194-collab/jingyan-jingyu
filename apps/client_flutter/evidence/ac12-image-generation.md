# AC-12 生图 UI Before / After 证据

## 对比条件

- 场景：本人 ↔ 本人 AI 私聊，空消息状态；同一「生图工作台」展开高级选项状态。
- 视口：390 × 844 逻辑像素，DPR 1，浅色主题，文本缩放 1。
- 渲染：真实 Flutter `ChatPane` / 生图工作台 widget；不是 mockup，也不是 Web/静态拼接图。
- Before：main `53177f723328e16f841143e318a77ac74636bf4e`。仅将参与视觉的 tracked UI 文件恢复到该修订；保留不参与画面的 typed API / 路由常量供同一捕获夹具编译。
- After：本工单 PR 头提交；精确提交号在 PR 描述中记录。
- 捕获夹具：`test/ac12_image_generation_evidence_test.dart`，加载 Material Icons 与本地中文字体，关闭 debug banner。

## 截图

### 聊天入口

| Before | After |
|---|---|
| ![Before](ac12-chat-before-53177f7.png) | ![After](ac12-chat-after.png) |

### 生图工作台（After）

![Workbench after](ac12-workbench-after.png)

## 捕获命令

在 `apps/client_flutter`：

```powershell
# Before（先按上述说明恢复基线 UI 文件）
flutter test test/ac12_image_generation_evidence_test.dart --no-pub --update-goldens --dart-define=CAPTURE_AC12=true --dart-define=AC12_BASELINE=true

# After
flutter test test/ac12_image_generation_evidence_test.dart --no-pub --update-goldens --dart-define=CAPTURE_AC12=true
```

这些是 headless Flutter 渲染证据，不冒充真机验收。真实生图厂商、模型审核能力、Android 真机触控/TalkBack 仍需另行验证。
