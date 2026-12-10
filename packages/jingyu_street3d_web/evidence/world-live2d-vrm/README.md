# world-live2d-vrm 取证（E9：VRM 接入 3D 世界）

日期：2026-12-10。基线：main `1f7cd3e0f6fd618212af877605853fdf2e49d688`（Detached 工作树 `repo-baseline`，street3d 内容等同 main）。
After：分支 `agent/vrm-world/world-live2d-plan-8f9ce087ffe0`（本包工作树 `repo-vrm-world`）。

## 场景与采集条件（Before/After 一致的前提）

- 同一页面路径与查询串：`web/index.html?demo=1&focus=demo-home-1&quality=high&adaptive=0`（静态服务随机端口，其余一致）。
- 同一窗口：540 × 1200 CSS 像素；设备像素比 2；无头 Microsoft Edge（`--headless=new`，SwiftShader 软件渲染，`--mute-audio`，不播放声音）。
- `after-resident-wave.png` / `after-resident-ai.png` 是额外近景：`&focus=resident:demo-resident-4`（挥手，VRM 远端好友）与 `&focus=resident:demo-resident-2`（own_ai 行走），同样 540×1200 / DPR 2。
- `after-walk-*`：同 URL，DevTools 鼠标事件向上拖动轮盘约 3–4 秒，证明本地玩家 VRM 可走。
- 采集脚本：`evidence-driver.mjs`（工单目录，Before/After 同一管线）与 `scripts/vrm-check.mjs`（本包，附结构化状态 JSON）。

## 文件

| 文件 | 内容 |
|---|---|
| `before-0-initial.png` | 基线（main）：程序化 chibi 居民（别墅近景） |
| `after-0-initial.png` | 本分支：同一场景，居民为 VRM |
| `after-resident-wave.png` | VRM 居民近景：好友 阿青 挥手（`motion=wave`） |
| `after-resident-ai.png` | VRM 居民近景：own_ai 小鲸 行走（`motion=walk`） |
| `after-walk-1-walking.png` / `after-walk-2-walking-later.png` | 本地玩家（self）为 VRM，轮盘行走中 |
| `after-walk-3-stopped.png` | 松开轮盘后停住（`motion=idle`） |
| `after-chibi-fallback.png` | `&vrm=0` 时保持现有 chibi（`vrm=disabled`） |
| `after-host-model.png` | `&vrm=./assets/vrm/default.glb` 模拟宿主下发本机模型引用，`source=host` |
| `after-resident-wave.json` / `after-resident-ai.json` / `after-chibi-fallback.json` / `after-host-model.json` | 页面结构化状态：`vrm.state`、`source`、居民 visual 分布、控制台错误/异常 |
| `compat-probe-r160.json` / `compat-probe-r180.json` | three-vrm 3.4.3 兼容性探针：VRM 1.0 夹具解析、`vrm.update`、humanoid 规范化骨骼、`VRMUtils.combineSkeletons` |

## 结果摘要

- After：`vrm.state=ready`、`source=default`，7 个 VRM 居民、0 个 chibi（本地玩家 self 为第 8 个，另有 culled/unplaced），控制台错误与异常均为 0。
- 回退：`&vrm=0` → `vrm.state=disabled`，7 个 chibi 居民，控制台错误 0；随包 `default.glb` 解析失败的回退链由 `vrm-model.js` 与节点测试覆盖。
- 宿主模型引用：`source=host`，7 个 VRM 居民，控制台错误 0。
- 兼容：r160 与 r180 探针均成功解析 VRM 1.0 夹具；页面保留 three r160，未升级。
- 日志里的 `Failed to load resource: 404` 是 `/favicon.ico`（非模型）；`GL Driver Message ... GPU stall due to ReadPixels` 是无头 SwiftShader 截图的性能提示，非错误。

## 局限

- 随包 `default.glb` 是仓库自带的合成 VRM 1.0 测试夹具（无纹理/表情/springbone），所以图片只能证明 VRM 加载、骨架、姿态与渲染链路，不能证明真实 VRM 模型的外观/帧率。
- 所有测量来自无头 Edge + SwiftShader；未做 Android 真机帧率/温度验证（按方案 v2.1 §9.4 留给 M7/M9 真机阶段）。
