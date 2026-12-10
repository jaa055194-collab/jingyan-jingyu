# 群管理客户端入口 — Before/After 证据

基线：main `d96068b`。本切片仅客户端接入既有宿主群管理路由，不改宿主。

## 截图（headless，静音，无音频）

- `before-settings-unbound.png`：群设置未接线/未连接宿主时的诚实空态（基线没有群管理入口）。
- `after-settings-owner.png`：接线后的群主视角：群公告与编辑入口、成员列表、转让群主/移除成员、退群说明与按钮。

同一 390×844 / DPR1 / 浅色主题、同一合成成员/公告夹具。CJK 字体 SimHei，图标字体 Flutter SDK materialicons-regular.otf。

复跑（`apps/client_flutter` 下）：

```powershell
flutter test --no-pub test/group_manage_evidence_capture_test.dart `
  --dart-define=CAPTURE_MODE=before `
  --dart-define=CAPTURE_DIR=<abs>/apps/client_flutter/evidence/group-manage `
  --dart-define=CAPTURE_CJK_FONT=C:/Windows/Fonts/simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=<flutter>/bin/cache/artifacts/material_fonts/materialicons-regular.otf
# CAPTURE_MODE=after 再跑一次
```

无 define 时 capture 测试自动 skip，普通 `flutter test` 保持绿。

## 行为证据

- `test/group_manage_api_test.dart`：listMembers/readAnnouncement/transferOwner/leaveGroup/removeMember/setAnnouncement 的路由、严格解析、ID/公告长度校验与不重试。
- `test/group_settings_screen_test.dart`：群主确认后可转让/移除/编辑公告；取消不改；成员只读 owner 动作但可退群；读取失败诚实可重试；hub 入口仅在接线时出现、不可用禁用。
- 既有 `group_api_test.dart`、`group_tools_hub_test.dart` 回归通过。

## 限制

- 未跑全量套件；未用模拟器/真机验收。
- hub 动画 sheet 的 headless 截图在负载下可能停滞，证据覆盖群设置页本身；hub 入口由 widget 测试佐证。
- 未触碰 owner Live2D/VRM 测试包。
