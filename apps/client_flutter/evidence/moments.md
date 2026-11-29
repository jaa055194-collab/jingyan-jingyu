# 朋友圈（FR-26 / FR-27）动态流 — Before / After 证据

本切片把 FR-26/FR-27 的在线动态（朋友圈）接入宿主与客户端：

- 宿主新增迁移 310（`moments` / `moment_topics` / `moment_likes` / `moment_comments` + 单调 `moment_seq` 计数器）、`MomentService`、认证路由与 `MomentsModule`。正文、话题、评论正文均用既有 AES-GCM 列加密；可见性（self / friends / all）与双向拉黑完全由服务端判定；审计只记 action 与 id。
- 客户端新增 `lib/net/moments_api.dart` 与 `lib/features/moments/moments_screen.dart`：真实信息流、发布 sheet、评论 sheet、删除确认，以及诚实空态 / 未连接 / 离线 / 拒绝 / 响应无效态。「动态」主导航由 CR-03/CR-07 创作页改为朋友圈信息流；CR-03/CR-07 按 Lead 裁决最小改挂到设置页新增的「创作与陪伴」分区（`关系周报与电台`）。

## Before / After 配对

同一驱动、同视口、同浅色主题、同一 fixture（`fixture-owner`、固定 2026-11-20 数据）。Before 在基线 worktree `wt-base-moments`（detached `1008f056c424ab5d24ca2935b1e129467a70a3ac`）运行；After 在 `wt-moments` 分支 `agent/fpb-moments` 的交付 commit `47d759eee4d5773fd15701d2afe3a6504841c39b` 运行。

| 场景 | Before（基线 1008f05） | After（交付 47d759e） |
| --- | --- | --- |
| 动态 tab（主导航「动态」） | [Before feed](moments/moments-before-feed.png)：CR-03/CR-07 创作页（关系周报卡片 + 深夜电台行） | [After feed](moments/moments-after-feed.png)：朋友圈信息流（作者、时间、可见性、正文、话题 chip、点赞/评论计数） |
| 发布 | — | [After compose](moments/moments-after-compose.png)：发布 sheet，正文、三档可见性（选中「所有人可见」）、话题输入与本地计数 2000 |
| 发布回执 | — | [After published](moments/moments-after-published.png)：提交后宿主回执成功，新动态置顶并显示「已发布到动态。」 |
| 评论 | — | [After comments](moments/moments-after-comments.png)：评论 sheet 读取既有评论、发表新评论（仅回执后追加）、本人评论可删 |
| 设置页「创作与陪伴」 | [Before settings](moments/moments-before-settings.png)：账号卡后直接是「隐私与安全」，无该分区 | [After settings](moments/moments-after-settings.png)：账号卡与「隐私与安全」之间有「创作与陪伴 / 关系周报与电台」入口 |

视口统一 390 × 844 逻辑像素、DPR 1、浅色主题、字体 scale 1.0。所有 PNG 都是无头 Flutter `RenderRepaintBoundary.toImage` 捕获（非真机 / 非真实宿主截图），尺寸 390 × 844。

## 驱动中实际做的交互断言

驱动 `evidence/moments_capture_test.dart` 只用 key / 文本断言，不 import 任何本切片新增类型，因此基线 revision 能编译同一文件。

- Before 模式：
  - 点「动态」后显示 `周报 · 2026-11-15` 与「深夜电台」，且不存在 `moments-feed` 键（证明基线「动态」是创作页）；
  - 打开设置后「创作与陪伴」与 `open-creative-reports` 入口都不存在。
- After 模式：
  - 点「动态」后显示 `moments-feed`、fixture 正文、`#日常` 话题，并断言恰好一次 `GET /api/v1/moments`（bounded read，query `limit=20`）；
  - 点「发布」打开 `moments-compose-sheet`，输入正文与「咖啡 秋天」话题、选择「所有人可见」，捕获 sheet；提交后断言 sheet 关闭、新正文置顶、「已发布到动态。」出现，且恰好一次 `POST /api/v1/moments`；
  - 打开新动态的 `moments-comments` sheet，输入并发送「第一口确实很秋天。」，断言仅宿主回执后追加、恰好一次 `POST .../comments`，并捕获评论 sheet；通过真实遮罩点击关闭 sheet；
  - 打开设置：断言「创作与陪伴」分区与 `open-creative-reports` 入口存在。
- 每个捕获前断言 `tester.takeException()` 为空；PNG 尺寸断言 390 × 844。

## 复现命令

两个 worktree 使用同一驱动文件（After 与 Before 的 driver SHA-256 相同）。

```powershell
# After（wt-moments/apps/client_flutter）
flutter test --no-pub evidence/moments_capture_test.dart `
  --dart-define=CAPTURE_MODE=after `
  --dart-define=CAPTURE_DIR=<wt-moments>/apps/client_flutter/evidence/moments `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=C:\Users\hu888\AppData\Local\Programs\Flutter\flutter\bin\cache\artifacts\material_fonts\materialicons-regular.otf

# Before（wt-base-moments/apps/client_flutter，同一 driver 复制进去后）
flutter test --no-pub evidence/moments_capture_test.dart `
  --dart-define=CAPTURE_MODE=before `
  --dart-define=CAPTURE_DIR=<wt-base-moments>/apps/client_flutter/evidence/moments `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=C:\Users\hu888\AppData\Local\Programs\Flutter\flutter\bin\cache\artifacts\material_fonts\materialicons-regular.otf
```

- Driver SHA-256（After 与 Before 一致）：`1F4784BC21CC2EF714820C5014015E8A9057BEEBB745544E9D8D8EECE82D136F`
- CJK 字体 `C:\Windows\Fonts\simhei.ttf` SHA-256：`9B1959DB3B3ABEB7EFDAEC26EDF7DFE871A6039DE8D614AF7248575207BE629E`
- Material Icons SHA-256：`D9865B671A09D683D13A863089D8825E0F61A37696CE5D7D448BC8023AA62453`
- 客户端 `pubspec.lock` SHA-256：`DCE07B47D3B19B718CA8A78EE3D5CD7E5F1FD339364535B2B515B0744FB18B92`
- Flutter 3.50.0 / Dart 3.14；两个 worktree 使用同一依赖锁。

## PNG SHA-256

| PNG | SHA-256 |
| --- | --- |
| `moments-before-feed.png` | `E08D0E9FC952722CD37361F778E83AB502A0AD28789B1378A08096FB169A46D5` |
| `moments-before-settings.png` | `F28DE3F172F69E76B27AB86B23D827C9267B38573F6C46B14A56A15E3BCCB8FD` |
| `moments-after-feed.png` | `B8427DB794C6029D084F3232D062B097CF9C313C5B83095194EE53CE48D09ADC` |
| `moments-after-compose.png` | `CF01A7ABE379486A73A63A99B72BC64FB32667B256DECED314675D3762957A54` |
| `moments-after-published.png` | `FFB533804C6EDC6342F53B407B50230CD55BEEBF173A24B28622EA8FF28251C5` |
| `moments-after-comments.png` | `AB1842E96DF61EECEBB814EB356DBCCF447E56B3C17235C8C9E9CBE9AD522491` |
| `moments-after-settings.png` | `0B1B1A3EB6739A4AC6C00A39BA6FB83FFAF5C2038CB15BBFF2FF92CF226BE891` |

## 诚实局限

- PNG 是无头 widget 捕获，不是真机或真实宿主截图；fixture connection 是进程内假连接，不做真实 HTTP。真实宿主行为由 host 侧的 SQLite+AES 服务测试与默认宿主 loopback HTTP 测试覆盖（`apps/host/test/moments_service_test.dart`、`moments_routes_test.dart`），本文件不声称真机验收。
- CJK 字形在无头测试中由 Ahem 字体渲染，PNG 中文字显示为方框占位（与仓库既有 headless 证据一致）；可读文本由驱动中的 finder 断言证明，仍需人工视觉评审。
- 本片不实现：AI 自主发动态与 operator 审批（宿主对非人类作者 fail-closed 403，记为缺口）、图片 / 语音 / 生成图动态、实时增量推送（只做拉取与 `seq` 游标翻页）、聊天转动态（FR-28）、共享相册与「那年今天」（FR-29）。
- 话题过滤为有界扫描（最多 200 条当前可见候选行），不是全表解密扫描；`afterSeq` 是向下翻页游标（更早的动态），不是实时增量游标。
- CR-03/CR-07 创作页仅做「最小改挂」到设置页入口，未改动其内容；goals / capsules 切片会在同一「创作与陪伴」分区追加条目，合并时由 Lead 统一调和为三项。
- 未运行 Android / Windows 真机，未运行全量套件（由 Lead 集成时统一执行）。