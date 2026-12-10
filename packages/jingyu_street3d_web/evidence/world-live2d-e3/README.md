# world-live2d-e3 取证（E3：室内可进入与门互动）

日期：2026-12-11。基线：main `1f7cd3e0f6fd618212af877605853fdf2e49d688`（`repo-baseline` 工作树，等同 main street3d）。
After：本分支（含 #309 的 VRM 基础；E3 提交堆叠在其上）。

## 场景与采集条件（Before/After 一致）

- URL：`web/index.html?demo=1&home=1&cell=ldk&quality=high&adaptive=0`（静态服务随机端口，其余一致）。
- 窗口 540×1200 CSS，设备像素比 2，无头 Microsoft Edge（SwiftShader，`--mute-audio`，不播放声音）。
- 同一脚本 `scripts/interior-check.mjs`（本包）对两个工作树各跑一次：三步 = 进入室内 → 点「互动」开门 → 拖轮盘穿过门洞切房。

## 文件

| 文件 | 内容 |
|---|---|
| `before-interior-0-entered.png` 等 | 基线（main）：进入 `home` 只有单间程序化房间，没有门实体、没有 cell（脚本检查项按预期不通过）。 |
| `after-interior-0-entered.png` | 本分支：进入室内，按 cell 加载（ldk + 门相连邻居），可见墙/地/家具占位/门。 |
| `after-interior-1-door-open.png` | 点「互动」后 `ldk_corridor` 门打开（门板绕铰链旋开）。 |
| `after-interior-2-room-change.png` | 拖轮盘穿过门洞，`currentCell` 由 `ldk` 变为 `corridor`（`room-change`）。 |
| `before-interior.json` / `after-interior.json` | 结构化状态：`currentCell`、`doorsOpen`、玩家坐标、控制台错误/异常。 |

## 结果摘要（after-interior.json）

- `entered=true`（scene=home，manifest=true，currentCell=ldk，玩家出生在 `ldk_corridor` 门内侧）。
- `doorOpened=true`（`doorsOpen` 含 `ldk_corridor`；拱门 `case_*` 恒为开）。
- `cellChanged=true`，`finalCell=corridor`；`consoleErrors=0`、`exceptions=0`。

## 局限

- **资产缺口（已如实标注）**：`D:\tools\blender` 与 `D:\jingyu-blender\blend\sample_flat.blend` 可用，`D:\jingyu-blender\exports\` 已有按房间 GLB（单文件 0.3–11 MB，合计约 60 MB）与 anchors/collision 元数据；本 PR **没有**打包这些 GLB（体积与坐标/轴向尚未在页面验证），而是把同一份 `anchors.json`（12 房间、13 门）+ `placement_report.json`（家具包围盒）转成 `web/assets/interior/manifest.json`，用结构化程序化几何（墙/地/门板/家具占位盒）实现进入、切房、碰撞与门动画。真实 GLB 替换（减面/烘焙/KTX2/碰撞 proxy）属于后续资产工单，房间/门 id 与家具包围盒已对齐，可直接替换 cell 组而不改协议。
- 室内没有天花板与光照烘焙；家具是按真实包围盒生成的占位盒，不区分材质。
- 所有测量来自无头 Edge + SwiftShader；未做 Android 真机验证（帧率、触控、宿主路由）。
- 好友室内门权限：页面只表现，权限仍由宿主拜访/邀请与 `door-state` 决定；本 PR 未改宿主。
