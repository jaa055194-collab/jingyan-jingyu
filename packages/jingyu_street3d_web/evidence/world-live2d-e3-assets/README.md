# world-live2d-e3-assets 取证（E3-资产：真实室内 GLB 接入）

日期：2026-12-11。基线（Before）：本分支同一页面代码，`&assets=0` 强制程序化室内回退；After：默认加载真实 GLB。

## 场景与采集条件（Before/After 一致）

- URL：`web/index.html?demo=1&home=1&cell=ldk&assets=0|1&quality=high&adaptive=0`（随机端口，其余一致）。
- 窗口 540×1200 CSS，设备像素比 2，无头 Microsoft Edge（SwiftShader，`--mute-audio`，不播放声音）。
- 同一脚本 `scripts/interior-check.mjs`：进入 ldk cell → 点「互动」开 `ldk_corridor` 门 → 拖轮盘穿过门洞切到 `corridor`。

## 文件

| 文件 | 内容 |
|---|---|
| `before-interior-*.png` | `assets=0` 程序化室内（墙/地/门/家具占位盒），同一相机与交互。 |
| `after-interior-0-entered.png` | 真实 GLB：皮沙发、餐桌椅、吊灯、木地板与 VRM 居民。 |
| `after-interior-1-door-open.png` | 真实 shell 的 `DoorLDKcorr_leaf` 绕铰链开合。 |
| `after-interior-2-room-change.png` | 穿门后 `currentCell` 变为 `corridor`（真实走廊）。 |
| `before-interior-assets.json` / `after-interior-assets.json` | `entered`/`doorOpened`/`cellChanged`、`mode`（procedural/glb）、`cells`、doorsOpen、控制台错误/异常。 |

## 结果摘要（JSON）

- Before：`mode=procedural`，`entered=true`、`doorOpened=true`、`cellChanged=true`（→ corridor），错误 0。
- After：`mode=glb`，`entered=true`、`doorOpened=true`、`cellChanged=true`（→ corridor），错误 0。
- 资产校验（`scripts/verify-interior-assets.mjs`）：shell bbox 覆盖整套房、13 扇门的 leaf 节点原点与 manifest 铰链一致（≤8 cm）、12 个 cell 包围盒在房间范围内（墙面挂件容差 0.45 m）、纹理 ≤512、单文件 ≤3.19 MB、总计 17.17 MB（预算 ≤12 MB/cell、≤35 MB 总）。

## 局限

- 真实资产为 Blender headless 减面（逐网格 ≤1500 三角面）＋贴图 ≤512 的版本；未做 KTX2/烘焙光照，视觉精度低于母版。
- 碰撞/门权限仍由 manifest 与宿主协议驱动（真实网格只作视觉）；程序化回退保留（资产缺失/加载失败/`assets=0`）。
- 房间天花板在部分机位不可见（相机在室内抬升受限），属相机取景限制。
- 无真机帧率/温度数据；无头 SwiftShader 只证明可加载/可渲染/可交互。
