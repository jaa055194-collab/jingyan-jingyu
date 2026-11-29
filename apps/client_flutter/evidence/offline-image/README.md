# 离线发图片：Before / After

## 场景

同一个账号在宿主在线时登录并打开会话，随后宿主离线；在聊天里选择一张 `photo.png` 并点发送。视口 412×915、DPR 1、浅色主题、同一个合成宿主与设备快照。

- **Before**：`origin/main` `4e4cec0`。离线发送在本地被拒绝，聊天页顶部显示 `FormatException: 请联网并确认当前会话的附件设置后再发送`，没有出现待发送图片。
- **After**：本工单分支。图片先复制到应用私有目录并进入待同步队列，聊天页显示「图片：photo.png · 等待补传」和「1 条待发送」；重新连上宿主后上传并作为一条图片消息发送。

## 证据

| 状态 | 截图 | SHA-256 |
|---|---|---|
| Before `4e4cec0` | [before-412x915-light.png](before-412x915-light.png) | `C3D2D241D97874758D808AD37BD499483B41BEA6109C131385CDAE6DFE0AFD67` |
| After（本分支） | [after-412x915-light.png](after-412x915-light.png) | `B74B980977A4B7A526A301D6AAD80C351919E9890EC353B6AA683385AFA45AFD` |

两张图都是 **headless Flutter widget render**：真实 `ClientRuntime` 对着合成 loopback 宿主运行，真实应用 `WhaleChatApp` 渲染；不是模拟图，也不是真机截图。除应用源码版本外，两次运行的驱动、宿主响应、设备数据、字体、视口和主题相同。

## 复现

将 `offline_image_capture_test.dart` 原样复制到两个工作树的 `apps/client_flutter/evidence/`，分别执行：

```powershell
flutter test --no-pub evidence/offline_image_capture_test.dart `
  --dart-define=CAPTURE_PATH=<绝对 PNG 路径> `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=<Flutter>/bin/cache/artifacts/material_fonts/materialicons-regular.otf `
  --reporter expanded
```

## 源文件哈希

| 版本 | `apps/client_flutter/lib/app/runtime.dart` |
|---|---|
| Before `4e4cec0` | `1399774F38071DC88EE3C647DF48A8D04440F3C9802CAEC93753628875F2A5B7` |
| After（本分支） | `375DB40C7ECD9F40493F498DED84A73C9782D001F36FDAD47495CA1A629D927D` |

## 限制

- 这是组件/运行时级渲染证据，不是 Android 真机或模拟器截图。
- 合成宿主在离线时统一返回 503；上传、消息提交和补发由 `test/runtime_offline_attachment_test.dart` 在合成 HTTP 上验证。
- 待发送图片暂以应用私有目录中的明文副本保存；账号快照本身目前也仍是明文 JSON。本 PR 不改变既有落盘加密方式，**不满足**「所有安卓端数据加密存储」的要求；该要求需要单独的数据层改造。