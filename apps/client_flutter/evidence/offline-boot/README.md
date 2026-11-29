# Android 离线启动：会话列表 Before / After

## 场景

同一个账号先在宿主在线时打开过一次（会话列表与消息写入本机快照），随后宿主离线、应用重启。视口 412×915、DPR 1、浅色主题、同一组合成宿主数据与同一台设备快照。

- **Before**：`origin/main` `7b2be6f`（本工单基线）。离线重启后会话列表为空，页面显示「暂时离线」。
- **After**：本工单分支（离线性会话列表恢复）。同一离线场景下显示上次同步的会话列表与未读数。

## 证据

| 状态 | 截图 | SHA-256 |
|---|---|---|
| Before `7b2be6f` | [before-412x915-light.png](before-412x915-light.png) | `B67EB3A61E01D19F17FA29701B8D0E8A1A1E23FB56E6A8A504BD6D88047900BE` |
| After（本分支） | [after-412x915-light.png](after-412x915-light.png) | `5114108465ACCE0D154CA00D050D4E5AC3F1309A10F68C9A4CCF78F689AB799D` |

两张图都是 **headless Flutter widget render**：真实 `ClientRuntime` 对着合成 loopback 宿主运行，真实应用 `WhaleChatApp` 渲染；不是模拟图，也不是真机截图。除应用源码版本外，两次运行的驱动、宿主响应、设备数据、字体、视口和主题相同。

## 复现

将 `offline_boot_capture_test.dart` 原样复制到两个工作树的 `apps/client_flutter/evidence/`，分别执行：

```powershell
flutter test --no-pub evidence/offline_boot_capture_test.dart `
  --dart-define=CAPTURE_PATH=<绝对 PNG 路径> `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=<Flutter>/bin/cache/artifacts/material_fonts/materialicons-regular.otf `
  --reporter expanded
```

## 源文件哈希

| 版本 | `apps/client_flutter/lib/app/runtime.dart` |
|---|---|
| Before `7b2be6f` | `27A738B5B50DB3F066BC9A14F7FC759F6BA01ADBB61437DF0A36C164A5F6FB93` |
| After（本分支） | `B43A2FD4439EAC9CEEC310F206C81C47D9805A41BE587A7457265129397A080D` |

## 限制

- 这是组件/运行时级渲染证据，不是 Android 真机或模拟器截图；真实设备上的字体、状态栏和返回手势未覆盖。
- 宿主是合成 loopback 服务，不是生产宿主；离线状态由该服务统一返回 503 模拟。
- 截图证明「离线启动时能看到上次缓存的会话列表」；消息阅读、离线发送与重连补传由 `test/runtime_offline_boot_test.dart` 的 3 个运行时用例覆盖。
