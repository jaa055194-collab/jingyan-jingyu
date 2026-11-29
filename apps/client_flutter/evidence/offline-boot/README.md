# Android 离线启动：会话列表 Before / After

## 场景

同一个账号先在宿主在线时打开过一次（会话列表与消息写入本机快照），随后宿主离线、应用重启。视口 412×915、DPR 1、浅色主题、同一组合成宿主数据与同一台设备快照。

- **Before**：`origin/main` `c0e585d`（含已合并的 UI 重做 v2，本工单基线）。离线重启后会话列表为空，页面显示「暂时离线」。
- **After**：本工单分支头（离线会话列表恢复 + UI v2）。同一离线场景下显示上次同步的会话列表、时间和未读数。

## 证据

| 状态 | 截图 | SHA-256 |
|---|---|---|
| Before `c0e585d` | [before-412x915-light.png](before-412x915-light.png) | `16E726CACEB48DB3BA0FFC67616B4E70BD0D175ADC252DA3642ACF10DB224244` |
| After（本分支） | [after-412x915-light.png](after-412x915-light.png) | `DF97B66B32A40DF6CA3BD905281725F35DC132D6C83ED9325920D7B7F35ED973` |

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
| Before `c0e585d` | `624AC660D7E0FA8A83E5D8E4E7E948EF2FF6FD90F02D6B5F691462DA868E1A7F` |
| After（本分支） | `F30729F88D7F136411796D18E23C79529C0F9A4E9B169619ABEC11D60D3A6CB9` |

## 限制

- 这是组件/运行时级渲染证据，不是 Android 真机或模拟器截图；真实设备上的字体、状态栏和返回手势未覆盖。
- 宿主是合成 loopback 服务，不是生产宿主；离线状态由该服务统一返回 503 模拟。
- 截图证明「离线启动时能看到上次缓存的会话列表」；消息阅读、离线发送、重连补传、坏缓存与本地建群缓存由 `test/runtime_offline_boot_test.dart` 的 4 个运行时用例覆盖。