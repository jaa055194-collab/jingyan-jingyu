# 完整交付增量：整合后 Before/After 证据（本票）

本文件记录本票三块切片整合后的统一 Before/After 捕获，供 PR 描述直接引用。各切片的详细证据同时保留在
`evidence/moments.md`、`evidence/goals.md`、`evidence/capsules.md`。

## 对比修订

| 角色 | 修订 | 说明 |
|---|---|---|
| Before | `63b1a09`（`origin/main`，PR #193/#194/#195 合并后） | 未含本票改动：主导航「动态」是 CR-03/CR-07 只读创作页；设置页没有「创作与陪伴」分区 |
| After | `4a5fd1d`（本票整合提交：三片集成 + 评审修复 + 合并最新 main；本组 PNG 在该工作树生成） | 「动态」为 FR-26/27 朋友圈；设置页新增「创作与陪伴」：关系周报与电台 / 共同目标 / 时间胶囊 |

同一驱动 `apps/client_flutter/evidence/full_build_batch_capture_test.dart`（SHA-256
`5bcc75d334f5f0e4351df1848fd49b14bff54564235c7e603cdcba201052bd55`）以
`--dart-define=CAPTURE_MODE=before|after` 运行于两份修订；基线路径不 import 新类型，靠可见文本与
`Key` 交互。Before 在 detached 基线 worktree（`63b1a09`）执行，After 在本票工作树执行。
（`1008f05` → `63b1a09` 的 #195 只改了离线图片/运行时，不影响本组界面；仍在新基线上重新捕获。）

## 场景与运行条件

- 视口 `390 × 844` 逻辑像素，DPR 1；浅色主题；Flutter 3.50.0 / Dart 3.14.0。
- 同一合成 fixture：已登录 `fixture-owner`、同一连接（`http://fixture.invalid`）、同一帧时间；
  仅注入只读 JSON（动态 2 条、目标 2 条、胶囊 2 条、周报/电台各 1 条）。捕获期间断言无任何写请求。
- 字体：`simhei.ttf` 同时注册到 `Roboto` / `Ahem` / `FlutterTest` 三族，另注册 Flutter SDK
  Material Icons；因此 CJK 可读（无黑方块）。
- 设置页对比使用同一锚点：滚到设置列表底部。Before 底部为「我的 AI」区块（无「创作与陪伴」）；
  After 同锚点上方多出「创作与陪伴」三项入口与「我的 AI」区块。
- PNG 为无头 Flutter `RenderRepaintBoundary.toImage`（真实 widget 渲染，非桌面截图、非 mockup）；
  未在真机或真实宿主运行。

## 图片与 SHA-256

| 状态 | 文件 | SHA-256 | 说明 |
|---|---|---|---|
| Before | `full-build-batch/before-moments-tab-63b1a09.png` | `ab1e3bc0e51fdf15b33b6640abfee12b51fc79dd02556d8d8e57173c0f69d432` | 主导航「动态」= CR-03 关系周报/年报 + CR-07 深夜电台只读页 |
| After | `full-build-batch/after-moments-feed.png` | `5a40ca44b43093f4506927cdee1343f83d5b68337dfa51b68615d5276711fbf2` | 同主导航「动态」= FR-26/27 朋友圈信息流（可见性/话题/点赞/评论） |
| Before | `full-build-batch/before-settings-bottom-63b1a09.png` | `653dd69aebeb3c7952e0ba7eb378d8136d1cab31f351e967bc76c4816a4894fe` | 设置页底部：无「创作与陪伴」分区 |
| After | `full-build-batch/after-settings-creative.png` | `a61ae9153a59337d710654d236463a7b33943d273dae102e56df0ffaf4d65b4d` | 同锚点：「创作与陪伴」三项入口 + 我的 AI 区块 |
| After | `full-build-batch/after-goals.png` | `f8e74c2615b33feee73765674a4729b32b87d53e0afe60b5c04e74f7ea324bef` | CR-06 共同目标页（我的目标/她的目标、streak、打卡） |
| After | `full-build-batch/after-capsules.png` | `ea4dcf06683bf11fc594868a1e4088c95738df1eda285442e030b461257cea0b` | CR-02 时间胶囊页（未到期锁定 / 到期等待投递，不含正文） |

6 张 PNG 均为 `390 × 844`、非空、两两 SHA-256 互异。

## 复现命令（在 `apps/client_flutter` 下）

```powershell
flutter test --no-pub evidence/full_build_batch_capture_test.dart `
  --dart-define=CAPTURE_MODE=after `
  --dart-define="CAPTURE_DIR=<absolute output dir>" `
  --dart-define="CAPTURE_CJK_FONT=C:/Windows/Fonts/simhei.ttf" `
  --dart-define="CAPTURE_ICON_FONT=<flutter>/bin/cache/artifacts/material_fonts/materialicons-regular.otf"
```

Before 用同一命令、`CAPTURE_MODE=before`，在 `63b1a09` 的基线工作树运行（驱动复制到其
`evidence/` 下，不改任何产品源码）。Before/After 两次均 `All tests passed!`。

## 局限

- 无头渲染证据，不是 Android/Windows 真机或真实宿主的实拍；截图证明界面状态与交互路径，不证明设备性能、真实宿主联调或视觉美观。
- fixture 数据为合成数据；「动态」时间显示为 UTC（客户端明确标注），未在本机时区重排。
- Before 侧「动态」页展示的是当时已合并的 CR-03/CR-07 只读页，不是空占位；它代表改动前的真实状态。
- 真机、真实宿主、真实模型与推送/通知均未在本票验证。