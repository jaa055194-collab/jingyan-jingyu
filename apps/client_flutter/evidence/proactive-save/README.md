# 模型主动联系 · 设置保存修复 Before/After 证据

工单：修复「模型主动联系」设置无法保存（主人截图：未授权 + 预算暂不可用，
最短间隔改为 144 后「复核并授权」置灰，无任何可保存入口）。

- 基线（Before）：`5862d61f851d11b925f2cc4f03c84085307a56a2`（main）。
  未授权态下唯一写入口「复核并授权」被预算门槛置灰，草稿无法保存。
- 修复（After）：本 PR 分支 `agent/proactive-save-0e3233c58609`。
  未授权态新增「保存设置（保持未授权）」→ 二次确认 → 以 `enabled=false`
  写入时间与频率（宿主仅校验 revision CAS），授权状态不变。

同一驱动 `proactive_save_capture_test.dart`、同一视口 390x1000、同一浅色
Material 3 主题与字体（SimHei + MaterialIcons）、同一滚动锚定：草稿态回到
卡顶框住状态、预算门槛、编辑态与按钮行，再分别截取确认与保存回执。

## 运行

在两个 worktree 的 `apps/client_flutter` 下分别执行（`--update-goldens`
写出 PNG 到本目录）：

```powershell
flutter test --no-pub --update-goldens `
  evidence/proactive-save/proactive_save_capture_test.dart `
  --dart-define=CAPTURE_STAGE=before `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=<Flutter SDK>\bin\cache\artifacts\material_fonts\materialicons-regular.otf
```

After 把 `CAPTURE_STAGE` 换成 `after`。Before 在基线 worktree 运行。

## 产物

- `proactive-save-before-draft.png`：编辑态；仅置灰的「复核并授权」，无保存入口。
- `proactive-save-after-draft.png`：同编辑态；新增可用的「保存设置（保持未授权）」。
- `proactive-save-after-confirm.png`：二次确认面板（仅保存时间与频率，不开启授权）。
- `proactive-save-after-saved.png`：保存回执「设置已保存；授权状态不变。」，仍为未授权。