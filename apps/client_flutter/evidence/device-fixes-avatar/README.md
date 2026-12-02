# 形象创建接口（首次设置「选择你的形象」）Before / After 证据

本目录是实机验收遗留缺陷「**形象创建接口未实现（首次设置会报错）**」的修复证据：初次设置第 2 步「选择你的形象」点「下一步」时，修复前必然报错并停在 2/3；修复后进入第 3 步「创建你的房间」。

- Before 基线：`main` 提交 `d2585e5`（本 PR 的 base）。`apps/client_flutter/lib/app/runtime.dart` 的 `ClientRuntime.chooseCharacter` 直接 `throw HttpException('宿主人物创建接口尚未提供，无法保存形象')`。
- After：本 PR 分支 head。`chooseCharacter` 通过宿主已挂载的世界形象接口登记并启用形象（见 `lib/net/world_api.dart` 的 `createAvatar` / `enableAvatar` 与 `lib/app/runtime.dart`）。

## 捕获方式

同一份驱动 `avatar_capture_test.dart` 分别在基线工作树（`d2585e5`，未修复）与本分支（修复后）各运行一次；场景、视口、主题、字体、账号完全相同：

- 真实 Flutter 渲染：生产 `OnboardingScreen` 与真实 `ClientRuntime`（假宿主在 loopback 上返回真实 HTTP 形状的响应：sign-in、会话列表、`POST /api/v1/world/avatars`、`POST /api/v1/world/avatars/{id}/enable`）；不连接真实宿主、不含真实用户数据。
- 视口 392x800 DPR1 浅色（等于验收机 HUAWEI <redacted-device> 的 1176x2400 物理像素 / 3）；字体为本机 SimHei（CJK）与 Flutter SDK MaterialIcons。
- 场景：已登录（账号 `alice`）、世界设置未完成 → 第 2 步「选择你的形象」→ 截「点下一步前」→ 点「下一步」→ 截「点下一步后」。

运行命令（`apps/client_flutter` 下，`CAPTURE_DIR` 指向本目录绝对路径；`CAPTURE_PHASE` 为 `before` 或 `after`）：

```powershell
flutter test --no-pub evidence/device-fixes-avatar/avatar_capture_test.dart `
  --dart-define="CAPTURE_DIR=<本目录绝对路径>" `
  --dart-define=CAPTURE_PHASE=before `
  --dart-define="CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf" `
  --dart-define="CAPTURE_ICON_FONT=<Flutter SDK>\bin\cache\artifacts\material_fonts\MaterialIcons-Regular.otf"
```

## Before / After 对照

| 状态 | Before（基线 `d2585e5`） | After（本 PR） |
| --- | --- | --- |
| 第 2 步：选择你的形象 | ![before-step-before](avatar-before-1-character-step-392x800-light.png) | ![before-step-after](avatar-after-1-character-step-392x800-light.png) |
| 点「下一步」之后 | ![after-next-before](avatar-before-2-after-next-392x800-light.png) | ![after-next-after](avatar-after-2-after-next-392x800-light.png) |

- 两张「选择你的形象」截图逐字节相同（SHA-256 均为 `8CCFC34C22EDE7EEFE06AEB0E7C6B8263F2100DCE90458955E6892E9503C50C8`），证明两列的场景、视口、主题与账号一致，差异只来自「下一步」的行为。
- Before「点下一步后」：仍停在 2/3，底部错误条 `HttpException: 宿主人物创建接口尚未提供，无法保存形象`。SHA-256 `8D753E1558F4F914595C6AD0FCB3363C3A599E984DE7BD29917B0574280F30D6`。
- After「点下一步后」：进入 3/3「创建你的房间」。SHA-256 `68894F2BAA1647FD23980A4727F4A633588FA2489C93CA6AF905398697BC76D9`。

## 限制

- After 是 headless 的生产 widget 渲染，不是真机截图：本工单执行时没有连接 Android 设备；真机复验仍需在设备上重跑首次设置。
- 第 3 步「创建你的房间」仍依赖房间生成插件（`generateRoom` 未接），不在本票范围；第 2 步成功后可用「稍后设置，先进入聊天」。
- 形象创建按 FR-38 在宿主登记 VRM 引用；设备没有本机模型时按规格回退默认 VRM，本目录不覆盖渲染。