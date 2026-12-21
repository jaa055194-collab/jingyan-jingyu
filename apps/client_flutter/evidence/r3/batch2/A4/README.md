# R3/A4 证据（PR1：配额预占/结算、80% 告警、满额拦截、磁盘 <10%）

- 工单：`quota-a4-c012c4f74e64`（R3/A4）。
- 基线：`main@f16336e4`（PR1 之前），改动分支：`agent/r3-a4-quota/quota-a4-c012c4f74e64`。
- 截图：`before/quota-baseline.png`（基线 main）与 `after/quota-warning.png`（本分支），均为真实
  `BackupQuotaScreen` 组件渲染（桌面 `flutter test` 捕获，真实 App 主题 light）。
- 同一场景、同一视口、同一主题、同一 UI 状态：视口 1280×1400、`devicePixelRatio = 1`、light 主题；
  账号状态固定为 已用 900 MiB / 配额 1 GiB / 在途预占 16 MiB（仅 After 宿主可表达）/ 磁盘可用 9 B、总 100 B /
  最近一条 80% 阈值事件；清理预览与离开清点相同（运行日 2026-12-21）。
- 捕获命令（Windows）：
  ```powershell
  flutter test evidence/r3/batch2/A4/quota_capture_test.dart `
    --dart-define=CAPTURE_PATH=evidence/r3/batch2/A4/after/quota-warning.png `
    --dart-define=CAPTURE_MODE=after `
    --dart-define=CAPTURE_CJK_FONT=C:/Windows/Fonts/simhei.ttf `
    --dart-define=CAPTURE_ICON_FONT=<flutter>/bin/cache/artifacts/material_fonts/materialicons-regular.otf
  ```
  基线在 `main@f16336e4` 的独立 worktree 上以 `CAPTURE_MODE=before` 运行（基线宿主只有旧 4 字段配额响应，
  因此 Before 只呈现 已用/配额/磁盘 三行）。

## 对比说明

| 项 | Before（基线 main） | After（本 PR） |
| --- | --- | --- |
| 用量 | 已用 900.0 MiB / 配额 1.0 GiB | 相同，另显示「在途预占：16.0 MiB」与「最近阈值告警：已达 80%」 |
| 80% 告警 | 无 | 「已达到 80% 聊天配额：满额后仅拦截大于 50 MiB 的新文件…」 |
| 磁盘 <10% | 仅显示 9 B / 100 B | 另显示「磁盘剩余低于 10%：已暂停全部新上传，优先保护数据库。」 |
| 导出入口 | 「导出」按钮 | 保持不变（仍在同页操作区） |

## 未验证项（如实标注）

- 桌面组件捕获，未在 Android 真机/模拟器截图（老板指示真机暂不可用）。
- 宿主行为由 `apps/host/test/quota_ledger_test.dart`、`quota_routes_test.dart`、`quota_test.dart`、
  `quota_service_test.dart` 的真实 SQLite/假时钟测试覆盖；本目录只记录界面证据。

## PR2（A4-2 到期/提醒/回收）界面证据

- 基线：PR1 头 `5713fb79`（PR2 之前）；改动分支：`agent/r3-a4-reclaim/quota-a4-c012c4f74e64`。
- `pr2/before-expiring.png`（PR1 头）与 `pr2/after-expiring.png`（PR2 分支），同一场景、同一视口
  （1280×1400，1×）、同一 light 主题、同一账号状态（已用 900 MiB / 配额 1 GiB / 磁盘 9 B / 100 B）。
- 差异：After 的清理预览新增「即将到期 / 已到期条目（到期前可在本页「导出」；到期后读取停止，
  原消息保留占位）」及两条条目（视频 · 12.0 MiB · 剩余 5 天；视频 · 3.0 MiB · 已到期）。
- 捕获方式同上（`CAPTURE_MODE=before` 在 PR1 头独立 worktree 运行，`CAPTURE_MODE=after` 在 PR2 分支运行）。

