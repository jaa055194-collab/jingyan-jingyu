# 证据：live2d_web VRM 兜底查看器加载 Seed-san（E7-资产，2026-12-11）

`web/vrm/default.glb` 与 `jingyu_street3d_web/web/assets/vrm/default.glb` 是同一份逐字节副本（**Seed-san** by VirtualCast, Inc.，VRM Public License 1.0，10,917,800 字节，SHA-256 `624d0d554bc205bbdc33e22a68a2c3c20edebb3e573011ead8878a65e5329b23`）。

## 采集方式

- 工单本地驱动 `asset-work/vrm-viewer-check.mjs`（未提交）：起本地静态服务指向本包 `web/`，无头 Edge（`--headless=new`、SwiftShader、`--mute-audio`）打开 `vrm/vrm_viewer.html`，轮询 `window.__vrmState`，截图并记录控制台。
- 视口 420×420 CSS、`deviceScaleFactor=2`（840×840）。
- **不是真机**，不播放声音。

## 结果

| 文件 | 结果 |
|---|---|
| `after-live2d-viewer.png/.json` | `ready=true`、`error=null`、`model="./default.glb"`；异常 0；1 条 **warning**（`VRMUtils.removeUnnecessaryJoints` 已弃用，建议 `combineSkeletons`——既有代码，非本次引入） |

截图可见 Seed-san 人形完整渲染（T-pose 为查看器默认，无动画驱动），底部保留署名「默认形象 Seed-san model by VirtualCast, Inc.（VRM Public License 1.0）」。

## 说明

- 查看器同样修复了内嵌纹理的 `blob:` URL 放行（与 street3d 同一策略），否则真实模型会解析失败。
- `logEntries` 中的 404 为本地静态服务未提供 favicon；`GL Driver Message ... GPU stall due to ReadPixels` 为 SwiftShader 截图性能提示，均非模型错误。
- 未做真机验证；聊天卡/世界页的真机表现另验。
