# 室内空间清单（R3/W1 单一来源）

`source.json` 是室内空间的唯一手写来源，使用 Blender Z-up 坐标；`manifest.json` 由脚本生成，禁止手改。页面、校验脚本与宿主坐标契约都读取同一份生成结果。

- 坐标契约：Blender `(x, y, z)` → glTF/three.js `(x, z, -y)`；地面平面 `(x, y)` → `(x, -y)`（即 `z = -y`）。反变换 `(x, y, z)` → `(x, -z, y)`。
- 清单规模：**12 区 / 9 扇带轴门 / 4 个常开洞 / 56 个家具足迹**；另有 12 个房间锚点、入口锚点与 13 个门洞锚点（铰链 `hinge`、门洞中心 `center`、两侧房间内 `sides` 安全点）。
- 门轴语义：`hinge` 是门板转轴；`dir` 是关闭时门板从铰链延伸的单位轴；`width` 是门宽；`openDeg` 是有效开启角（带轴门必须非 0 且 |角度| ≤ 90°；常开洞为 `null`）。页面按绝对角度 `openDeg × open` 设置叶节点，不叠加 GLB 内烘焙的初始角度。`entry`（75°）、`guestbath`（−45°）、`laundry`（−60°）的开启角在 W1 修正，避免“逻辑可开但门板不动”。
- 锚点：房间锚点与门侧锚点都在房间内且避开家具足迹；`entry` 是入户门内侧起点，路网覆盖 12 区与 13 个门洞，含入口的任意房间对均可经门洞到达。

## 生成与校验

```sh
node scripts/build-interior-manifest.mjs            # 由 source.json 重新生成 manifest.json
node scripts/build-interior-manifest.mjs --check    # 校验入库存档与来源一致（不写文件）
node scripts/verify-interior-assets.mjs             # 校验 GLB 包围盒、门叶铰链、预算
node --test test_node/interior_manifest.test.mjs    # 坐标往返、数量、门轴、锚点、可达性
```

`--check` 在清单漂移时退出码非 0；`interior_manifest.test.mjs` 也逐字节比对生成结果与入库清单。

## CC0 记录

- 室内家具模型与贴图来自 [Poly Haven](https://polyhaven.com)，许可 **CC0 1.0**（<https://creativecommons.org/publicdomain/zero/1.0/>），可再分发、可商用、无需署名；来源与逐文件哈希详见 [CREDITS.md](../../CREDITS.md) 与机器可读字段 `source.json.license` / `manifest.json.license`。
- 房屋平面布局、壳体（`shell.glb`）为本项目自制；随包 VRM 形象（Seed-san）不是 CC0，按 VRM Public License 1.0 单独记录在 `CREDITS.md` 与 `THIRD_PARTY_NOTICES.md`，不属于室内 CC0 资产。
- W0 记录的逐资产外部清单 `D:\jingyu-blender\assets\LICENSES.md`（33 models + 9 textures + 1 HDRI）未随仓库分发；仓库内可复核的是随包 GLB 的逐文件 SHA-256（`CREDITS.md`）与 CC0 来源声明，逐资产 author/source 表仍缺，作为 W1 已知限制记录在 PR。
