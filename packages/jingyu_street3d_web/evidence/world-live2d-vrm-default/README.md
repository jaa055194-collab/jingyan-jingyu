# 证据：随包默认 VRM 换成真实可再分发的 Seed-san（E7-资产，2026-12-11）

本目录记录把 `web/assets/vrm/default.glb` 从合成占位夹具换成 **Seed-san model by VirtualCast, Inc.**（VRM Public License 1.0）后的无头 Edge 渲染证据。

## 资产与许可

- 资产：`Seed-san.vrm`，来源 <https://github.com/vrm-c/vrm-specification/tree/master/samples/Seed-san/vrm/Seed-san.vrm>（VRM 官方规范仓库样例）。
- 体积 **10,917,800 字节**（约 10.4 MiB），SHA-256 `624d0d554bc205bbdc33e22a68a2c3c20edebb3e573011ead8878a65e5329b23`。
- 文件内 `extensions.VRMC_vrm.meta`：`allowRedistribution=true`、`avatarPermission=everyone`、`modification=allowModificationRedistribution`、`commercialUsage=corporation`、**`creditNotation=required`**、`licenseUrl=https://vrm.dev/licenses/1.0/`、`authors=["VirtualCast, Inc."]`。
- 15 张内嵌 PNG，最大边 **1024**（≤2048）；无外部 URI；51 根人形骨骼、9 组 springbone、表情预设、lookAt；无动画片段。
- **未做减面/纹理压缩**：已满足 ≤15 MB 与纹理 ≤2048 目标，未引入 gltf-transform/Blender 等额外工具或许可。

## 采集方式

- 命令：`node scripts/vrm-check.mjs [--query=...] --out=<png> --json=<json>`（本包既有脚本）。
- 环境：无头 Microsoft Edge（`--headless=new`）、`--use-angle=swiftshader --enable-unsafe-swiftshader`、`--mute-audio`（不播放声音）。
- 视口：540×1200 CSS，`--force-device-scale-factor=2`（画布 1080×2400），`devicePixelRatio=2`。
- 页面：`web/index.html?demo=1`（合成宿主），可加 `&focus=resident:demo-resident-4` 或 `&vrm=0`。
- **不是真机**：SwiftShader 软件渲染只能证明加载/解析/骨架/姿态/渲染与回退链路，**不能证明真机帧率、显存、温度与触控**。

## 结果

| 文件 | 场景 | 结果 |
|---|---|---|
| `after-street3d-default.png/.json` | `?demo=1` 全景 | `vrm.state=ready`、`source=default`、**7 个 VRM 居民、0 chibi**、控制台错误 0、异常 0 |
| `after-street3d-closeup.png/.json` | `?demo=1&focus=resident:demo-resident-4` 近景 | 同上；近景可见 Seed-san 人形与名牌「阿青」 |
| `after-street3d-fallback.png/.json` | `?demo=1&vrm=0` 关闭 VRM | `vrm.state=disabled`、**7 个 chibi、0 VRM**、错误 0（回退链保持） |

页面左下角保留署名「默认形象 Seed-san model by VirtualCast, Inc.（VRM Public License 1.0）」（`creditNotation=required`）。

## 修复的真实缺陷（本 PR 一并修）

替换前用真实纹理模型跑同一检查会失败：`vrm.state=fallback`，原因 `Cannot set properties of undefined (setting 'colorSpace')`，控制台 15 条 `THREE.GLTFLoader: Couldn't load texture blob:...`。

根因：three.js 把 GLB 内嵌图片解码成**内存 `blob:` object URL**，而 `vrm.js` 的 `LoadingManager.setURLModifier` 对**任何** URL 抛错，连本地 blob 也被拒。合成夹具没有纹理，所以这条路径从未被触发。

修法：把 URL 策略抽成纯函数 `vrm-model.js` 的 `isEmbeddedVrmResource` / `allowEmbeddedVrmResource`——只放行 `blob:`/`data:`，其余（http(s)/file:/ftp:/路径/穿越）一律拒绝；`vrm.js` 与 `live2d_web/web/vrm/vrm_viewer.js` 使用同一策略。新增 2 组 node 回归测试覆盖放行与拒绝。

## 限制

- 无真机：帧率/显存/温度/触控未测；同屏 8 个真实 VRM 的真机性能未验。
- 远端克隆实例不做 springbone 模拟（既有取舍，未改）。
- 未做 LOD/KTX2；真实模型接入后若真机不达标，另开性能工单。
