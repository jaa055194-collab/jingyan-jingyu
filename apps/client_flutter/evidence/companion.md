# 阶段二「记忆与陪伴」Before/After 证据

- 工单：`phase-memory-companion-b584b98a09f3`
- 基线（Before）：`origin/main 07e87bd`（#197 合并后），在 detached worktree 中检出本地基线树（tree 与 `07e87bd` 一致）。
- 变更（After）：本 PR 分支 `agent/phase-memory-companion-b584b98a09f3`
- 驱动：`apps/client_flutter/evidence/companion_capture_test.dart`，同一文件在基线与本分支都能编译（不 import 新页面类型/新路由常量，按 Key 与文本驱动）。
- 场景：真实 `WhaleChatApp` + `ClientRuntime` + fixture `HostConnection`，390×844 逻辑像素、DPR 1、浅色主题；CJK 字体 `C:\Windows\Fonts\simhei.ttf`，图标字体 Flutter SDK `materialicons-regular.otf`。Before/After 使用同一 fixture、同一「设置页真实底部」锚点（`jumpTo(maxScrollExtent)` 直到估算稳定）。
- 截图均为 `RenderRepaintBoundary.toImage` 的原始 PNG，未做编辑。

## 截图

| 截图 | revision | 场景与断言 |
|---|---|---|
| [before-main-07e87bd-settings.png](companion/before-main-07e87bd-settings.png) | `07e87bd`（基线） | 设置页真实底部：「创作与陪伴」三个入口 + 「我的 AI」分区之后没有「记忆与陪伴」分区（driver 断言入口 Key、分区文本均不存在）。 |
| [after-settings.png](companion/after-settings.png) | 本 PR | 同一页面、同一底部锚点：新增「记忆与陪伴」分区与入口（断言入口 rect 在 390×844 可视区内），驱动未提前发起任何宿主读取。 |
| [after-home.png](companion/after-home.png) | 本 PR | 点入口后的「记忆与陪伴」首页：AI 选择器（fixture AI「小鲸」）+ 关于我 / AI 日记 / 约定日程 / 提议收件箱四个入口；断言打开 app 到进入首页期间没有伪造数据。 |
| [after-about-me.png](companion/after-about-me.png) | 本 PR | 关于我档案：称呼、生日、喜好、禁忌、作息、重要日子、时区；断言「修订 1」、历史按钮与档案字段来自宿主回执。 |
| [after-diary.png](companion/after-diary.png) | 本 PR | 日记：私密日记只显示「正在收件箱里问你要不要看」且无正文；已同意分享的显示正文；无素材日显示「跳过 / 没有可写的素材」。 |
| [after-schedule.png](companion/after-schedule.png) | 本 PR | 约定日程：到期提醒（含「知道了」回执）、候选约定（确认/拒绝）、未来日程（完成/取消）与新建约定入口。 |
| [after-inbox.png](companion/after-inbox.png) | 本 PR | 统一提议收件箱：档案提议、日记分享、约定候选三类待决事项及逐条「同意/拒绝」；顶部计数来自宿主回执。 |

## 复现

Before（在基线 detached worktree 中）：

```powershell
git -C <repo> worktree add --detach <wt-before> <baseline-sha>
copy apps\client_flutter\evidence\companion_capture_test.dart <wt-before>\apps\client_flutter\evidence\
cd <wt-before>\apps\client_flutter
flutter pub get
flutter test --no-pub evidence/companion_capture_test.dart `
  --dart-define=CAPTURE_PATH=<absolute before png> `
  --dart-define=CAPTURE_MODE=before --dart-define=CAPTURE_STAGE=settings `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=<Flutter SDK>\bin\cache\artifacts\material_fonts\materialicons-regular.otf
```

After（本分支）：

```powershell
cd apps\client_flutter
flutter test --no-pub evidence/companion_capture_test.dart `
  --dart-define=CAPTURE_PATH=<absolute after png> `
  --dart-define=CAPTURE_MODE=after --dart-define=CAPTURE_STAGE=<settings|home|about|diary|schedule|inbox> `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=<Flutter SDK>\bin\cache\artifacts\material_fonts\materialicons-regular.otf
```

## 哈希（SHA-256）

| 产物 | SHA-256 |
|---|---|
| before-main-07e87bd-settings.png | `a61ae9153a59337d710654d236463a7b33943d273dae102e56df0ffaf4d65b4d` |
| after-settings.png | `136983a76b9a544cf698387adcadf2dbf9accfbce497b50b1b022496f7279547` |
| after-home.png | `f06dc6769e9651f0ede94bf7b58194aba5349e55c566ac7f19cd5093545e8e61` |
| after-about-me.png | `63a1f76b3a58056eb98a0c162909ea96d1119e1bc5a80ea9ebf5b17cff5f8ee3` |
| after-diary.png | `ba9081c55db441ebf479fcaf37a509c637190ea9fe20a481c90934e606e5c3ee` |
| after-schedule.png | `f16353e088b0716e171ecdb1b7d04f0f6d74186b74b566c6b8c73152cc9682d9` |
| after-inbox.png | `42d7c847105e1fc1f5559afe1493f76beef444f15d816dbf78bf7aef1d5c4818` |

## 证据边界（诚实限制）

- 这是 Flutter widget harness + fixture `HostConnection` 的渲染截图，不是真实 Android/Windows 设备验收，也不是真实宿主端到端；真机仍待补。
- fixture 返回固定合成数据；真实 SQLite+AES、真实认证 HTTP、跨用户隔离、过期与状态机由宿主测试覆盖（`apps/host/test/companion_routes_test.dart`、`companion_diary_test.dart`），但本证据没有跑真实宿主联调。
- About/日记/日程/收件箱页面中的「离线缓存」回退与写操作禁用由 `test/companion_api_test.dart` 与页面测试覆盖；Android Keystore 加密由既有 #197 测试覆盖。
- 截图是入口与四个页面的代表性状态；未覆盖编辑历史面板、创建约定 sheet 的截图（功能有 widget 测试）。