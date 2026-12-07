# AC-12 生产者 / 日记 / 朋友圈接图 Before / After 证据

## 对比条件

- 场景：
  - **朋友圈**：本人 AI 发布的一条动态，宿主投影带 `attachmentId/generated/generatedLabel`；界面显示真实 PNG、`生成` 标签和“宿主生成插画，非真实照片”说明。
  - **AI 日记**：一篇 owner 可见的已写日记，宿主带 `attachmentId/generationId/generated/generatedLabel`；界面显示真实 PNG 插画与 `生成` 标签。
  - **提议收件箱**：`image_approval` 事项；显示 `生图审批` 类型标签、`generationId` 对应的真实 PNG 预览，并复用现有同意/拒绝决定路由。
- 视口 / 主题：
  - Before：390 × 844，DPR 1，浅色主题，文本缩放 1。
  - After：390 × 844 浅色；1280 × 960 深色；均为 DPR 1。
- 渲染：真实 Flutter `MomentsScreen`、`DiaryScreen`、`ProposalInboxScreen` widget；不是 mockup、拼接图或手绘占位图。
- 图片 fixture：`test/fixtures/ac12_producers_illustration.png`（48 × 32，程序生成的真实 PNG），由测试通过 typed image loader 交给页面。host fixture 数据使用契约 §4 的字段形状；不访问真实网络。
- 基线：`a973cf3`（main）。
- After：本工单客户端变更；不 commit，最终提交号由 Lead 汇总。

## 截图

### 朋友圈

| Before（a973cf3，无配图字段） | After（390 × 844 浅色） |
|---|---|
| ![朋友圈 Before](ac12-producers-moments-before-390x844-light-a973cf3.png) | ![朋友圈 After](ac12-producers-moments-after-390x844-light.png) |

After 深色 / 宽视口：

![朋友圈 After 深色](ac12-producers-moments-after-1280x960-dark.png)

### AI 日记

| Before（a973cf3，无插画字段） | After（390 × 844 浅色） |
|---|---|
| ![日记 Before](ac12-producers-diary-before-390x844-light-a973cf3.png) | ![日记 After](ac12-producers-diary-after-390x844-light.png) |

After 深色 / 宽视口：

![日记 After 深色](ac12-producers-diary-after-1280x960-dark.png)

### 生图审批收件箱

| Before（a973cf3，同类待决事项，无生图审批类型/预览） | After（390 × 844 浅色） |
|---|---|
| ![收件箱 Before](ac12-producers-inbox-before-390x844-light-a973cf3.png) | ![收件箱 After](ac12-producers-inbox-after-390x844-light.png) |

After 深色 / 宽视口：

![收件箱 After 深色](ac12-producers-inbox-after-1280x960-dark.png)

## 基线说明与限制

- 朋友圈与日记的 Before 照片在客户端源码仍为 `a973cf3` 时先捕获；host fixture 不含新增 attachment/provenance 字段。
- `a973cf3` 的收件箱解析器不认识 `image_approval`。为了不伪造旧 UI，Before 使用当时已支持的 `diary_share` 待决卡片承载同一句审批标题；因此收件箱 Before 只能证明旧页没有类型标签与图片预览，不能冒充旧版 `image_approval` 类型。
- 深色 Before 不在验收要求内，未额外生成。

## 捕获命令

在 `apps/client_flutter`：

```powershell
# Before：先在客户端源码等于 a973cf3 时运行
flutter test test/ac12_producers_evidence_test.dart --no-pub --update-goldens --dart-define=CAPTURE_AC12_PRODUCERS=true --dart-define=AC12_PRODUCERS_BASELINE=true

# After：接图 UI 与 typed loader 就绪后运行
flutter test test/ac12_producers_evidence_test.dart --no-pub --update-goldens --dart-define=CAPTURE_AC12_PRODUCERS=true
```

捕获夹具：`test/ac12_producers_evidence_test.dart`；加载 Material Icons 与本机中文字体，关闭 debug banner。这些都是 headless Flutter 渲染证据，不冒充真机验收；真实 host 路由、Android 触控/TalkBack 仍需集成验证。
