# R3/W0 已装包与室内资产复现

> **范围**：本目录是 R3 批次 0 的 W0 复现与录屏报告；只新增本目录，不改生产代码。
> **基线提交**：`6268097e6a551c011a4cb4b37730032e11eb8380`（`main`） · **采集日**：2026-12-16（Asia/Shanghai）
> **设备边界**：全部设备证据来自 AVD `jy-street3d`（Android 16 / API 36 / x86_64 / 软件渲染），**不是实体手机**；本轮没有 arm64 真机与双机。

## 0. 结论摘要

| 验收项 | 结果 | 证据 |
|---|---|---|
| 构建版本 / WebView | 已装包 `com.jingyu.client_flutter` `1.1.0+8`（221,422,586 B，SHA-256 `0948e17b95055ebc1f3f21c52dd8300f9a55867e6240ef1b2868b0132d71c536`）；模拟器 API 36、WebView `133.0.6943.137` | `device/device-info.txt`、`device/screens/street-A-01.png` |
| manifest / 校验值 / 13 GLB 18,004,360 B | APK 内 `web/assets/interior/` 含 manifest v2（12 房间、13 门洞＝9 铰链门＋4 常开洞、56 家具，**无 checksum 字段**）与 13 个 GLB；合计 **18,004,360 B**，逐文件 SHA-256 与 B0 记录一致，且与基线源码逐字节一致 | `data/apk-interior-assets.json` |
| 9 扇门 180 步角度/碰撞 | 逐门记录；`entry`、`guestbath`、`laundry` 的 `openDeg=0`：角度全程 0°，第 18 步（0.3 s）起 `isDoorOpen=true` 且门板碰撞移除；其余 6 门到达各自角度；4 个常开洞在请求关闭后仍保持通行 | `data/door-180-steps.json`、`data/door-180-steps.md` |
| 差异一：好友只见提示 | **屏幕级可复现**（生产 `Street3DScreen`）：好友 `enter-home` 成功返回布局后只显示提示、不发 `home`、不渲染内景。已装包 UI 无法触发该分支（页面只对自家别墅发 `enter-home`，好友别墅只发 `tap`） | `flutter/w0_screen_repro_test.dart` |
| 差异二：在线进屋变离线快照 | **设备可复现**：在线状态下进入自家别墅，标题为「我的家（离线）」并显示离线冻结提示；宿主 `enter` 路由全程 **0 次调用**，presence 轮询在进屋后停止 | `device/screens/online-own-home.png`、`device/recordings/street-online-enter.mp4`、`device/access.log` |
| 差异三：居民落当前 cell 中心 | **真实网页运行时可复现**：同一份居民输入在不同初始 cell 下被放到该 cell 中心＋0.3×输入偏移，motion 恒为 idle | `web/glb-foyer.json`、`web/glb-study.json`、`web/ldk.json`、`web/ldk-interior-settled.png` |
| 回退原因可辨 | 网页运行时三种回退各有一条可区分的原因（shell 加载失败、显式 `assets=0`、manifest 被拦截）；**已装包内不暴露原因**（见 §5） | `web/blocked-shell-foyer.json`、`web/procedural-foyer.json`、`web/no-manifest.json` |
| 现有测试 | `jingyu_street3d_web` node 测试 177 通过 / 0 失败；客户端世界相关 6 个测试文件 101 通过；W0 屏幕级复现 2 通过 | §6 |

## 1. 范围、方法与边界

- 静态与驱动复现都直接使用基线仓库里的 `web/assets/interior/manifest.json` 与未改动的 `web/src/interior.js`；没有另造夹具。
- 网页运行复现用本包自带的 `scripts/serve.mjs` 起本地服务，无头 Chromium 经 CDP 驱动；居民实际坐标在 `main.js:683` 的调试器断点处读取，不改页面代码。
- 设备复现用 B0 重建并已装在 AVD 上的 baseline debug APK；宿主是本机 `apps/host` 的真实 HTTP 服务，前面加一个**只记录请求方法与路径**的本地代理（不记录头与正文），用于证明设备实际发了什么、停止发什么。
- 设备账号 A（主人）与 B（好友）均为合成、可撤销的测试账号；口令与令牌只保存在工单本地，不入库。
- 本 PR 无生产代码或界面改动，UI Before/After 不适用；设备截图与录屏是复现证据，不是界面变更对比。

## 2. 构建版本、WebView、manifest 与校验值

| 项 | 值 |
|---|---|
| 已装包 | `com.jingyu.client_flutter`，versionName `1.1.0`，versionCode `8`，minSdk 26，targetSdk 36 |
| APK 大小 / SHA-256 | 221,422,586 B / `0948e17b95055ebc1f3f21c52dd8300f9a55867e6240ef1b2868b0132d71c536` |
| 设备 | AVD `jy-street3d`，`sdk_gphone64_x86_64`，Android 16 / API 36，x86_64，1080×2400 @ 420dpi（模拟器） |
| WebView | `com.google.android.webview` 133.0.6943.137 |
| manifest | 版本 2；12 房间；13 门洞（9 铰链门、4 常开洞）；56 家具；APK 内 15,682 B，SHA-256 见 `data/apk-interior-assets.json`；**没有 checksum 字段** |
| 13 GLB | 合计 18,004,360 B；APK 路径 `assets/flutter_assets/packages/jingyu_street3d_web/web/assets/interior/cells/`；逐文件字节数与 SHA-256 全部与 B0 `data/three-d-assets.json` 一致，且与基线源码逐字节一致 |

## 3. 9 扇门 180 步角度/碰撞（重点 entry / guestbath / laundry）

驱动：未改动的 `web/src/interior.js`，对每扇铰链门 `createDoorStates` → `setDoorTarget(open)` → 以 1/60 s 步长 `stepDoors` 180 次（3 s）；`OPEN_THRESHOLD=0.5`，`DOOR_OPEN_SECONDS=0.6`，因此第 18 步起判定为「开」。

| door | connects | width m | openDeg | angle@180 | isDoorOpen@180 | collision@180 | 首次判定为开的步 | 零角度但放行 |
|---|---|---:|---:|---:|---|---|---:|---|
| entry | foyer ↔ outside | 1 | 0 | 0 | true | removed | 18 | **是** |
| ldk_corridor | ldk ↔ corridor | 0.9 | 75 | 75 | true | removed | 18 | 否 |
| bed2 | bed2 ↔ corridor | 0.9 | -40 | -40 | true | removed | 18 | 否 |
| study | study ↔ corridor | 0.9 | -60 | -60 | true | removed | 18 | 否 |
| guestbath | guestbath ↔ corridor | 0.8 | 0 | 0 | true | removed | 18 | **是** |
| laundry | laundry ↔ corridor | 0.8 | 0 | 0 | true | removed | 18 | **是** |
| master | master ↔ gallery | 0.9 | -70 | -70 | true | removed | 18 | 否 |
| masterbath | master ↔ masterbath | 0.8 | 30 | 30 | true | removed | 18 | 否 |
| closet | master ↔ closet | 0.8 | 55 | 55 | true | removed | 18 | 否 |

4 个常开洞（`case_gallery_ldk`、`case_tea_ldk`、`case_foyer_gallery`、`case_tea_foyer`）在请求关闭并推进 180 步后仍 `isDoorOpen=true`、无碰撞，只参与连通。

结论：三扇门的「开」只体现在碰撞与通行判定上，门板角度恒为 0；根因在清单数据（`openDeg: 0`），不是动画步进。逐门采样（含第 29/30/31/35/36 步与反向关闭 180 步）在 `data/door-180-steps.json`。本记录是清单驱动的逻辑复现，**设备上的真实通行未验证**。

## 4. 三处差异

### 4.1 好友只见提示

- 屏幕级复现（`flutter/w0_screen_repro_test.dart`）：好友空间 `enter-home` 成功返回布局与居民后，屏幕只出现「已进入好友室内授权范围；好友内景渲染将在后续接入。」，不向页面发 `home`，不出现室内控件，标题保持「3D 街区」。
- 已装包 UI **无法到达**该分支：`web/src/main.js` 的互动只对自家别墅发 `enter-home`，好友别墅发 `tap`，宿主侧只弹出「步行去小院」。设备上复现的是受邀拜访本身（见下），不是提示分支。
- 设备受邀拜访：A 点好友别墅 → 「拜访 W0-B Guest」→ 步行去小院 → 宿主 `POST /api/v1/world/journeys`（20:28:23）→ 提示「已到达 W0-B Guest 的小院，拜访进行中。」；界面没有进入好友内景的入口。证据：`device/screens/visit-sheet.png`、`device/screens/visit-journey.png`、`device/recordings/visit-friend.mp4`。

### 4.2 在线进屋变离线快照

- 设备（在线，状态栏「在线」）：走近自家别墅门点「互动」后，标题为「我的家（离线）」，横幅为「离线：自己的家来自本机加密缓存，居民位置已冻结。」，底部显示「已进入室内 · 客厅」。
- 代理日志：进屋前 presence 以 2 Hz 轮询三个空间（最后一次 20:07:33.739），此后不再轮询；整段会话 **`/api/v1/world/spaces/{id}/enter` 调用 0 次**——已装包走的是本机离线自宅仓库，不是宿主 enter。
- 屏幕级复现同样成立：在线源 `enter-home` 成功后标题与横幅相同，且进屋后 presence 调用数不再增加。
- 离线自宅：把宿主置为不可达后进入自家别墅，标题与横幅相同；街区只显示自家别墅并提示「有 1 栋别墅暂时读取失败，没有显示。」。证据：`device/screens/online-own-home.png`、`device/screens/offline-home-2.png`、`device/screens/offline-home.png`、`device/recordings/street-online-enter.mp4`、`device/recordings/offline-own-home.mp4`、`device/access.log`。

### 4.3 居民落当前 cell 中心

同一份宿主居民输入 `(-2,-1)` 与 `(2,1)`，只在初始 cell 不同时得到不同落点，均为「该 cell 中心 + 0.3 × 输入偏移」并钳制在房间内，motion 恒为 idle：

| 初始 cell | 房间范围 (x / z) | 居民一 实际落点 | 居民二 实际落点 |
|---|---|---|---|
| foyer | 8.5–12.5 / -8–-4 | (9.9, -6.3) | (11.1, -5.7) |
| study | -7.5–-3 / 2.5–8 | (-5.85, 4.95) | (-4.65, 5.55) |
| ldk | -12.5–2.5 / -8–1 | (-5.6, -3.8) | (-4.4, -3.2) |

居民没有 `roomId`/锚点，也不随 presence 更新；切换房间只移动镜头与当前 cell。截图 `web/ldk-interior-settled.png` 显示真实 GLB 室内里居民站在当前 cell 中心附近。

## 5. 回退原因可辨

| 场景 | 页面状态 | 可见原因 |
|---|---|---|
| 正常加载 | `mode=glb`，shell 207 个子节点，9 个门叶节点 | 无 |
| shell GLB 被拦截 | `mode=procedural` | 控制台 `[interior] falling back to the procedural interior: shell: Failed to fetch` |
| 显式 `?assets=0` | `mode=procedural` | 无警告（主动关闭，不是失败） |
| manifest 被拦截 | 旧单间 home | **无任何提示**（`loadInteriorManifest` 失败静默吞掉） |

即：GLB 失败有明确原因，显式关闭与 manifest 失败没有原因可辨。设备上进入自宅后的首屏只看到居民站在平地上（`device/screens/online-own-home.png`），推动摇杆后才看到真实 GLB 的墙与门框（`device/screens/home-A-stick-up.png`）；logcat 中没有 `Street3D` 控制台警告。已装包内既不显示回退原因，也无法从外部区分「manifest 未加载」与「其他渲染状态」。

## 6. 现有测试

- `packages/jingyu_street3d_web`：`node --test test_node/*.test.mjs` → **177 passed / 0 failed**。
- `apps/client_flutter`：`flutter test --no-pub test/street3d_screen_test.dart test/street3d_protocol_test.dart test/street3d_source_test.dart test/offline_home_test.dart test/world_offline_test.dart test/world_sync_test.dart` → **101 passed / 0 failed**。
- W0 屏幕级复现：`flutter test --no-pub evidence/r3/batch0/W0/flutter/w0_screen_repro_test.dart` → **2 passed / 0 failed**。
- 未跑宿主测试与 Android 集成测试（本单不改宿主与原生代码）。

## 7. 缺口与给 W1 的输入

1. **实体设备缺失**：全部设备证据为 AVD 软件渲染；arm64 真机、双机与真实性能数据仍缺。
2. **9 门只做了清单驱动的逻辑复现**：真实通行、门板可视角度与碰撞一致需要在设备上逐门核对。
3. **manifest 无 checksum**：W1 生成清单时应把逐文件摘要纳入版本化校验（`data/apk-interior-assets.json` 可作基线）。
4. **三扇门 `openDeg=0`**：属于清单数据缺口，需在 W1 的清单生成/门轴契约中定义初始姿态、闭合基准、开启方向与有效行程。
5. **好友内景入口不存在**：页面与宿主之间没有好友 `enter-home` 的 UI 路径，W2 需要同时补页面入口与独立室内订阅。
6. **在线自宅未走宿主**：已装包进入自宅不调用 `enter`，居民与门状态都来自本机快照；W2 的在线室内数据源需要先接通这条路径。
7. **回退原因在已装包内不可辨**：manifest 加载失败与资源失败需要可观测的原因（桥接诊断或界面提示），建议随 W1/W6 一并处理。
8. **画质优先（主人 2026-12-16 口径）**：3D 世界可以使用贴图，不得为性能降低画质。本单的复现与录屏没有做任何画质取舍；W6 的画质档与优化需按此约束，不以静默降分辨率换帧率。

## 8. 复现入口

```text
# 9 门 180 步（基线仓库）
node apps/client_flutter/evidence/r3/batch0/W0/scripts/door-record.mjs \
  --pkg=packages/jingyu_street3d_web --out=<输出目录>

# 网页运行复现（基线仓库）
node apps/client_flutter/evidence/r3/batch0/W0/scripts/web-repro.mjs \
  --pkg=packages/jingyu_street3d_web --out=<输出目录> --prefix=glb-foyer --cell=foyer
#   --assets=0            显式程序化
#   --block-shell=1       拦截 shell.glb
#   --block-manifest=1    拦截 manifest.json

# 屏幕级复现
(cd apps/client_flutter && flutter test --no-pub evidence/r3/batch0/W0/flutter/w0_screen_repro_test.dart)
```

设备复现需要：已装 baseline debug APK 的 AVD、本机 `apps/host`、一个只记录请求行的本地代理；账号与口令为工单本地合成数据，不在仓库内。

## 9. 文件索引

- `data/door-180-steps.json`、`data/door-180-steps.md`：9 门与 4 洞的 180 步记录。
- `data/apk-interior-assets.json`：APK 内 manifest 与 13 GLB 的字节数、SHA-256 与一致性核对。
- `scripts/door-record.mjs`、`scripts/web-repro.mjs`：复现脚本（不进入生产构建）。
- `web/*.json`、`web/*-interior-settled.png`：网页运行复现的原始记录与截图。
- `flutter/w0_screen_repro_test.dart`：屏幕级复现。
- `device/device-info.txt`、`device/host-fixture.json`：设备与宿主夹具（合成账号 ID，无口令）。
- `device/screens/*.png`、`device/recordings/*.mp4`：设备截图与录屏；录屏是 1 fps 截图序列编码，不是原生 `screenrecord`。
- `device/access.log`：设备侧请求方法与路径的时间序列（不含请求头与正文）。
