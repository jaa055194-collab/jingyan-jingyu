# 离线朋友圈：Before / After 截图证据

阶段四工单（`phase-android-offline-world-312764eaa557`）「宿主离线时朋友圈可进入并只展示本机加密缓存的本人动态」的视觉证据。截图是 **headless Flutter widget render**（真实 `ClientRuntime` + `WhaleChatApp` + 合成 loopback 宿主 + `RepaintBoundary.toImage`），与 `evidence/offline-boot/README.md` 同级别证据，**不是 Android 真机或模拟器截图**。

## 场景（Before / After 完全相同）

同一合成账号（`alice`）先在合成宿主在线时打开过一次「动态」并成功读取信息流（本人 2 条 + 好友 1 条），缓存写入该账号的本地存储；随后宿主离线（合成 loopback 宿主所有路由统一返回 503），应用重启（离线启动），打开底部导航「动态」tab。

- **Before**：`main 58bf0fd9`（工单目录只读工作树 `baseline-main\`，本地快照提交 `87f8dee`）。应用没有离线朋友圈缓存：动态 tab 显示诚实失败态「暂时无法读取动态 / 宿主暂不可用；不会自动重试」，可手动重试；页面上不出现任何缓存内容。
- **After**：工单分支 `e71df69`（在 `d6150a1` 基础上合入 integration 真回归修复 `18daf31`；PR 发布后以 GitHub PR 页 head sha 为准）。动态 tab 显示本机加密缓存的**本人**动态（含可见性/话题）、顶部离线 banner「离线：显示本机加密缓存（上次同步 …）。发布与删除会先存本机，联网后自动同步；点赞与评论需联网。」；离线发布一条后 banner 变为「1 条动态待联网同步。」，新行动态带「待同步」标签。

拍摄条件（两组完全相同）：412×915、DPR 1、浅色主题、同一 CJK 字体（`C:\Windows\Fonts\simhei.ttf` 以 `Roboto`/`Ahem`/`FlutterTest` 三个族名注册）与 `MaterialIcons`；同一份 capture 驱动、同一组合成宿主数据、同一设备快照。

## 证据

| 文件 | 版本 | SHA-256 | 内容 |
|---|---|---|---|
| [before-moments.png](before-moments.png) | main `58bf0fd9` | `7B5EA1EC20A07BC8565BA7D86E9F2DEDB8AE744F004CFDCF600508C6C4EC3C46` | 动态 tab：离线诚实失败态，无缓存内容 |
| [after-moments.png](after-moments.png) | 工单分支 `d6150a1` | `43E5B8AFD8B7AA66D621B680AFFFF632B8344384A9CC59D7985112186165B6F3` | 动态 tab：缓存的本人 2 条动态 + 离线 banner |
| [after-moments-pending.png](after-moments-pending.png) | 工单分支 `d6150a1` | `07E6F216A677B27B5A184A4F5B26E25416731836BE368632734BB4BDA1CB8078` | 离线发布后：待同步 banner + 行内「待同步」标签 |
| [capture-notes-before-moments.json](capture-notes-before-moments.json) | — | — | 截图前探测到的 UI 状态、账号快照标记、截图文件字节数/哈希 |
| [capture-notes-after-moments.json](capture-notes-after-moments.json) | — | — | 同上（After）；另含离线发布后的探测状态与快照标记 |

关键探测值（来自 notes JSON，由驱动在截图前实测）：

- Before：`momentsUnavailable=true`、`momentsFeed=false`、`offlineCacheBanner=false`；账号快照无 `moments.offline.v1` 段。
- After：`momentsFeed=true`、`offlineCacheBanner=true`、`showsOwnText=true`、`showsFriendText=false`；快照 `moments.offline.v1` 只含本人动态；发布后 `pendingSyncLabel=true`、`pendingCount` banner 出现。

## 复现

capture 驱动与本目录同仓库：`evidence/offline_moments_world_capture_test.dart`（SHA-256 `FEF51138DFD94B065D4DB3914C6885D037765031E7E81425D6AB3CA43887D771`（最终提交版本；仅删除一个未使用 import，截图内容未变）），Before/After 使用同一份文件。

After（在工单分支 `apps/client_flutter` 下）：

```powershell
flutter test --no-pub evidence/offline_moments_world_capture_test.dart `
  --dart-define=CAPTURE_MODE=after `
  --dart-define=CAPTURE_DIR=<输出目录> `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=<Flutter>\bin\cache\artifacts\material_fonts\materialicons-regular.otf `
  --reporter expanded
```

Before：把同一文件原样复制到 `baseline-main\apps\client_flutter\evidence\`，用 `--dart-define=CAPTURE_MODE=before` 与另一输出目录执行同一条命令，跑完删除临时副本。Before 运行在 baseline 工作树上 `+2: All tests passed!`（日志见工单目录 `verify/logs/capture-before-*.log`），After 在工单分支上 `+2: All tests passed!`（`verify/logs/capture-after-*.log`）。

## 限制（诚实说明）

- 这是组件/运行时级 headless 渲染，不是 Android 真机或模拟器截图；真机字体、状态栏、返回手势未覆盖。
- 宿主是合成 loopback 服务，不是生产宿主；「离线」由该服务统一返回 503 模拟；截图中的动态、账号、时间全部为合成数据，不含任何私有内容。
- Windows/headless 测试适配器把账号快照写到既有的 `FilePersistence` 文件；Android 真机走既有 Keystore vault（加密 blob）。本工单没有新增明文落盘文件（隐私探针另行断言）。
- 测试与截图流程全程静音：驱动不触碰播放/系统提示音；独立静音探针统计 `jingyu/platform` 的播放类方法调用为 0。
- After 的离线 banner 依赖 shell 在运行时状态变化后重建；本证据在进入动态 tab 后截图（驱动会等待缓存 feed 渲染完成）。
