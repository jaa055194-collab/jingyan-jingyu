# 来源与许可

本文件只写核对过的内容（2026-11-26 核对；2026-12-10 增补 VRM 部分）。

## feiyu 房间模板

- 项目：大肥鱼房子模板（feiyu-room-template），`package.json` 里的名称是 `dafiyu-house-template`，版本 3.0.0，MIT 许可。
- 地址：<https://github.com/sh2234113/feiyu-room-template>。核对的是这个仓库的提交 `201a4ecad48e7e77cfdd6422fb8f55a77a7b9f5f`（2026-11-12），下文的行号都指这个提交里的文件。
- 许可证：[LICENSE-feiyu-room-template.txt](LICENSE-feiyu-room-template.txt) 与模板的 `LICENSE` 逐字节相同（SHA-256 `c8ba59c3ce65542fbe3311384bd8b5fa12f481d0b37cdd7e87356657e12411fa`，1128 字节），`pubspec.yaml` 把它和页面一起打包。
- 本包只改编了模板的代码，没有带上模板的素材文件。模板 `THIRD_PARTY_NOTICES.md` 单独列出许可的素材，例如 dsh-pet 的立绘、动画和音效（CC BY-NC-SA 4.0）和作者的 3D 模型 `da-feiyu.glb`、`da-feiyu.opt.glb`，这些都不在本包里。

### 各文件的来源

表里的模板文件都在模板的 `public/room/` 下。

| 本包文件 | 来源 |
|---|---|
| `web/src/actor.js` | 改编自 `actor3d.js` 的 `ChibiActor` 类（:190），对应本包的 `ResidentActor` 类。沿用了 `toon()`（:22）带 `gradientMap` 的 `MeshToonMaterial` 卡通着色、`shadowTexture()`（:64）用 canvas 画的阴影贴图，以及 `update()`（:607）里走路时的起伏 `\|sin(8t)\| × 0.025` 和手脚摆动。 |
| `web/src/camera.js` | `fitView()` 改编自 `garden-camera.js` 的 `getGardenFraming()`（:11）：在 `bounds(radius)` 上二分搜索轨道半径，让一组世界坐标点刚好放进可用的视口区域。头注释只把 `fitView()` 标为改编；`CameraRig` 驱动 three.js 的 `OrbitControls`，模板 `public/room/` 下的 .js 文件里没有用到 `OrbitControls`。 |
| `web/src/kit.js` | `geometry()`（按种类缓存单位几何体）和 `batch()`（`put`、`rod`、`flush`：同一几何体加同一材质的部件合成一个 `InstancedMesh`）改编自 `garden-world.js` 中 `createGardenWorld()` 的同名内部函数（:36、:62）；头注释只把这两个函数标为改编。 |
| `web/src/stage.js` | 渲染器设置改编自 `app.js` 顶层的 `WebGLRenderer` 初始化（:70–79：ACES 色调映射、sRGB 输出、PCF 软阴影、`shadowMap.autoUpdate = false`）；半球光加投影的太阳光改编自 `world.js` 的 `buildLights()`（:1686）。 |
| `web/src/street.js`、`web/src/villa.js` | 为本项目编写。部件经 `kit.js` 的 `batch()` 实例化，也就是 `garden-world.js` 的做法。 |
| `web/src/main.js` | 为本项目编写，负责把桥接、场景和上面这些模块串起来。 |
| `web/src/label.js` | 为本项目编写。 |
| `web/src/protocol.js`、`web/src/bridge.js`、`web/src/lots.js`、`web/src/demo-host.js` | 为本项目编写，实现 [PROTOCOL.md](PROTOCOL.md)。 |
| `web/src/interp.js` | 为本项目编写，做法见下面的“技术参考”。 |
| `web/index.html`、`scripts/serve.mjs`、`scripts/smoke.mjs`、`test_node/` | 为本项目编写。 |

“为本项目编写”的依据：这些文件的头注释都没有说文件本身改编自模板。protocol.js、bridge.js、lots.js、interp.js、demo-host.js 和 main.js 的头注释写明 Written for this package；street.js 和 villa.js 只说部件经 kit.js 的实例化批处理，即 `garden-world.js` 的做法；label.js、`web/index.html` 和两个脚本没有写来源，`test_node/` 是这次新写的测试。模板 `public/room/` 下的 .js 文件（不含 `vendor/`）里也找不到街道、别墅风格或本协议的标识符（如 `Street3DBridge`、`hello-ack`、`parseEnvelope`、`SnapshotInterpolator`）。模板也用 canvas 画文字标签（`garden-world.js` 的 `label()`、`world.js` 的 `buildLabels()`），但没有用 three.js 的 `Sprite`；模板的 `scripts/room-shot.mjs` 也做无头截图，但它通过 CDP 截图，`smoke.mjs` 用的是浏览器的 `--screenshot` 参数。

## three-vrm 3.4.3（2026-12-10 增补）

- 来源：npm 包 `@pixiv/three-vrm@3.4.3`，MIT 许可，仓库 <https://github.com/pixiv/three-vrm>。
- `web/vendor/vrm/` 的文件是从本仓库已有副本 `packages/jingyu_live2d_web/web/vrm/vendor/` 原样复制的；那份副本由 live2d/VRM 查看器工单核对并记录（2026-12-10），本包只引入、不改内容。
- `three-vrm.module.js` 只从裸模块名 `'three'` 导入；`web/index.html` 的 import map 把它指向本包 `web/vendor/three.module.js`（r160）。兼容结论与验证方法见本包交付说明 `notes-vrm-world.md`（工单目录）：Node 侧解析 + 无头 Edge 实际渲染。

| 本包文件 | 上游路径 | 字节数 | SHA-256 |
|---|---|---|---|
| `web/vendor/vrm/three-vrm.module.js` | `three-vrm@3.4.3` 的 `lib/three-vrm.module.js` | 961365 | `fe5122cb1c2b9f386a5b59487c6dce35862775204c7978e80d0033078d5bde7b` |
| `web/vendor/vrm/loaders/GLTFLoader.js` | `three@0.180.0` 的 `examples/jsm/loaders/GLTFLoader.js` | 114739 | `67ac5551fdafa6e349bd80c8f8e5e39c136d6b2fb1ad647db9abb21dc86f9e4a` |
| `web/vendor/vrm/utils/BufferGeometryUtils.js` | `three@0.180.0` 的 `examples/jsm/utils/BufferGeometryUtils.js` | 35539 | `fda7e946b8e0b5ab39b779206589e7a1079a22eb24efb89d7223e03fdfb1f751` |
| `web/vendor/vrm/LICENSE-three-vrm.txt` | `three-vrm@3.4.3` 的 `LICENSE` | 1072 | `387a46128d34de9d85ea1e07a5a716dba532dbabca6c10adad447f48a29518d3` |
| `web/vendor/vrm/LICENSE-three.txt` | `three@0.180.0` 的 `LICENSE`（随 GLTFLoader 副本带入） | 1081 | `bfe119ea4fd413f5f7ca3fcd63adb0c4a073ed39daa2fe7d3e6b769e21272601` |

- `web/src/vrm.js` 里 `cloneSkinnedScene()` 的“深拷贝层级并重新绑定 SkinnedMesh 骨架”逻辑改编自 three.js `examples/jsm/utils/SkeletonUtils.js` 的 `clone()`（MIT，同一 three.js 仓库）；没有单独 vendored 该文件，只重写了本包需要的部分。
- 运行时没有加载任何 VRMA/动画片段：`web/src/vrm-motion.js` 的 idle/walk/sit/wave 姿态是本项目按 VRM 规范化人形骨骼空间编写的程序化姿态，因此没有额外动画资产许可要记录。

## 随包默认 VRM：Seed-san（2026-12-11 替换合成夹具）

- `web/assets/vrm/default.glb` 与 `packages/jingyu_live2d_web/web/vrm/default.glb` 是同一份资产的逐字节副本（**10,917,800 字节**，SHA-256 `624d0d554bc205bbdc33e22a68a2c3c20edebb3e573011ead8878a65e5329b23`）。
- 资产：**Seed-san**，作者 **VirtualCast, Inc.**，来源 <https://github.com/vrm-c/vrm-specification/tree/master/samples/Seed-san/vrm/Seed-san.vrm>（VRM 官方规范仓库的样例；官方 README 标注 [VRM Public License 1.0](https://vrm.dev/en/licenses/1.0/index)）。**注意：它不是 CC0**，而是 VRM Public License 1.0。
- 文件内 `extensions.VRMC_vrm.meta`（2026-12-11 直接读取）：`name = "Seed-san"`、`authors = ["VirtualCast, Inc."]`、`copyrightInformation = "VirtualCast, Inc."`、`licenseUrl = https://vrm.dev/licenses/1.0/`、**`allowRedistribution = true`**、`avatarPermission = "everyone"`、`modification = "allowModificationRedistribution"`、`commercialUsage = "corporation"`、**`creditNotation = "required"`**（必须署名）。
- 体积 10,917,800 字节（约 10.4 MiB）；15 张内嵌 PNG，最大边 **1024**（≤2048），合计约 10.8M 像素 / 6.95 MB；VRM 1.0、51 根人形骨骼、9 组 springbone、表情预设与 lookAt；**无外部 URI、无动画片段**；未使用任何 Cubism SDK/Core 资产。
- **未做减面/纹理压缩**：资产已满足 ≤15 MB 与纹理 ≤2048 的目标，因此没有引入 gltf-transform/Blender 等额外工具或许可。
- **署名要求**：任何界面/文档展示该默认形象时应保留 "Seed-san model by VirtualCast, Inc." 与 VRM Public License 1.0 链接（`creditNotation=required`）。

## three.js r160

- 来源：npm 包 `three@0.160.0`，MIT 许可，仓库 <https://github.com/mrdoob/three.js>。`three.module.js` 里的 `REVISION` 是 `'160'`。
- `web/vendor/` 里只有下面 3 个文件，都是原样副本：2026-11-26 从 jsDelivr 下载 `three@0.160.0` 的对应文件比对过，SHA-256 相同。

| 本包文件 | 上游路径（`three@0.160.0`） | 字节数 | SHA-256 |
|---|---|---|---|
| `web/vendor/three.module.js` | `build/three.module.js` | 1272972 | `76dea8151bc9352aef3528b4262e249b2604f62543828328db978d060d61a495` |
| `web/vendor/OrbitControls.js` | `examples/jsm/controls/OrbitControls.js` | 29868 | `5a44a9e86a2a0fb11933eed69bc2cd33c76a496854c1aed6ed776efa87d7b064` |
| `web/vendor/LICENSE-three.txt` | `LICENSE` | 1081 | `852e0e8699169bf9f6fdc6bda3e682d078dcbc738b5d33e74df594721bff271d` |

- 哈希是用 `Get-FileHash -Algorithm SHA256` 对仓库里的文件算的，这些文件都是 LF 换行；检出时如果换行被转成 CRLF，算出来的值会不同。
- `OrbitControls.js` 用裸模块名 `'three'` 导入，`web/index.html` 的 import map 把它指向 `./vendor/three.module.js`。
- 本包没有 `examples/jsm/utils/BufferGeometryUtils.js`：`web/vendor/` 里没有这个文件，代码也没有用到它。

## 室内真实资产（2026-12-11 增补）

- 来源：本仓库的 Blender 母版 `sample_flat.blend`（项目自制布局/壳体；家具与贴图来自 [Poly Haven](https://polyhaven.com) 的 CC0 资产）。R3/W1 起，源数据的仓库内记录在 `web/assets/interior/source/`：原始导出 `anchors.json`、`placement_report.json` 与许可底稿 `LICENSES.md` 原样入仓；`polyhaven.json` 是 43 条源素材库的机器可读记录（33 models + 9 textures + 1 HDRI，逐条作者/来源/CC0 1.0，可再分发、可商用、无需署名）。`source.json.provenance` 记录这些文件的 SHA-256。
- 导出：`scripts/build-interior-glb.py`（Blender 4.5.14 headless）按 zone 选择对象，逐网格减面到 ≤1500 三角面、贴图缩到 ≤512，导出 `export_yup=True` 的 GLB（Y-up，米制；Blender 平面 y 映射到 glTF z=-y）。门的 `Door*_leaf` 节点原点即铰链；W1 起页面按 manifest `openDeg` 设置**绝对**角度（闭合 0°），不叠加 GLB 内烘焙的初始角度。
- 页面资产：`web/assets/interior/cells/`（1 个 shell + 12 个房间 cell，共 18,004,360 字节 ≈17.17 MB；单文件最大 `master.glb` 3.19 MB；纹理 ≤512）。`web/assets/interior/source.json` 是唯一手写来源，`scripts/build-interior-manifest.mjs` 生成 `manifest.json` v3（12 区 / 9 带轴门 / 4 洞 / 56 足迹 + 锚点），`--check` 校验漂移；`scripts/verify-interior-assets.mjs` 校验包围盒/门铰链/门叶数量/预算。详见 [web/assets/interior/README.md](web/assets/interior/README.md)。

| 文件 | 字节数 | SHA-256 |
|---|---|---|
| `shell.glb` | 1596916 | `41c49d0847a78bdada8ec5dca3f10df9e8444690b64371e88848fd3c9d03ce5d` |
| `ldk.glb` | 1972732 | `8dbda4d8da8b0e6ba5e6a3ec639d6f301bacf80037aad2223c12f071ac9a18af` |
| `corridor.glb` | 335568 | `403f65ba2df3ba678f0780c3ba6f247c9e41a94ca32d2eb400458fb288e118c6` |
| `bed2.glb` | 2867544 | `83878f37b0f12a053b5f359a8b5d3b85596ae890b9073436bc266667c7f75b29` |
| `study.glb` | 1221572 | `09bf4a13d74035ed2ef2147e4cd0fb55d8210dc63c8179376d2c785070efcd35` |
| `guestbath.glb` | 1149600 | `cf502037dc3184443a60766e167b9451933dd4ceb0a75271c781f14c1cff8338` |
| `laundry.glb` | 161272 | `48a0c56eeaba1590002db50492596168cf0facffe4ee8e6c25e6f281ca600f8e` |
| `master.glb` | 3190684 | `efd621f90b4f21e92ccec54e375b8dd59c108f8b4d2eba4be664a84d659c6c8d` |
| `masterbath.glb` | 1149544 | `3e954fda259da9c97c80401b328459b169eb0b597ce02e7b2f13c11de19022d0` |
| `closet.glb` | 99028 | `f5fa135473746ca8c669caf4e2b12782fa0227b01cddf5ff7c771e1e9436596b` |
| `gallery.glb` | 1618248 | `87cf9bfa1943c540268b91c778de18cf5ea6562dc0f7508d867312e07a57defd` |
| `foyer.glb` | 1572552 | `c13f41b8e48469b3aed9d6853f4053155bff1b6138dc65bfb87f397a60748e55` |
| `tea.glb` | 1069100 | `e58548664c934e5d40b7557a1120470409861cd40a4359fd0fa5e15e9f99f908` |

- 这些 GLB 只用于页面渲染；碰撞/门权限仍由 manifest 与宿主协议决定。真实资产缺失或加载失败时页面回退到程序化室内（`?assets=0` 可强制回退，用于 Before/After 对照与回归）。

## 许可证

- three.js：MIT，全文见 [web/vendor/LICENSE-three.txt](web/vendor/LICENSE-three.txt)（Copyright © 2010-2023 three.js authors）。
- feiyu 房间模板：MIT，全文见 [LICENSE-feiyu-room-template.txt](LICENSE-feiyu-room-template.txt)（Copyright (c) 2026 Derpyu520 and qq-bridge / QSH contributors；Copyright (c) 2026 sh2234113）。

## 技术参考

- `web/src/interp.js` 用的是缓冲实体插值（entity interpolation）：快照按页面收到的时间进缓冲，画面比当前时刻晚一个延迟（最近几次快照间隔中位数的 1.5 倍，限制在 300–750 ms），在前后两个快照之间插值。这种做法的介绍见 Gabriel Gambetta 的 [Fast-Paced Multiplayer (Part III): Entity Interpolation](https://www.gabrielgambetta.com/entity-interpolation.html)。
