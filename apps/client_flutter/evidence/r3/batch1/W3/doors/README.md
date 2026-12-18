# R3/W3 (2/2) 门对象恢复与 revision：Before / After 证据

## 修订标识

- **Before（基线）**：W3 (1/2) PR #445 head `56efee4c2b055b4397b3fa2ce4c0bc68726fbad9`。
- **After（变更）**：分支 `agent/doors/controls-w3-b063d0e799be` 的 PR head；准确 head SHA 记录在 PR 描述。

## 同一场景与视口

- 页面：`web/index.html?demo=1&home=1&cell=ldk&assets=1&quality=high&adaptive=0&w3=1`
- 视口：540 × 1200 CSS px，设备像素比 2（截图 1080 × 2400）
- 主题：light；真实室内 GLB；没有降低画质或渲染比例
- 浏览器：Microsoft Edge headless + SwiftShader
- `w3=1` 只让 v1.7 演示宿主在 `home.doors` 中给出 `{doorId:"ldk_corridor", state:"open", revision:3}`；Before 页面忽略该参数，After 页面在进入/重入时原子恢复它。

| 步骤 | Before | After | 观察点 |
|---|---|---|---|
| 0 入室/重入 | `before-controls-0-entered.png` | `after-controls-0-entered.png` | After 入室即恢复 revision 3 的已开门；Before 仍从关闭门开始 |
| 1 门对象 | `before-controls-1-door-open.png` | `after-controls-1-door-open.png` | After 不需要本地开门，提示为“关门”；Before 先本地开门 |
| 2 穿门切房 | `before-controls-2-room-change.png` | `after-controls-2-room-change.png` | 两端都经同一门进入 corridor |
| 3 跟随 | `before-controls-3-follow.png` | `after-controls-3-follow.png` | 同一跟随镜头场景 |
| 4 失焦清输入 | `before-controls-4-input-cleared.png` | `after-controls-4-input-cleared.png` | 两端都清输入 |

## 实跑结果

- Before：`before-controls.json`，`doorRestored=false`，入室、开门、切房成功。
- After：`after-controls.json`：
  - `doorRestored=true`
  - `hint="关门 · 客厅—走廊门"`
  - `cellChanged=true`
  - `consoleErrors=0`、`exceptions=0`

## 证据边界

这组截图证明同一合成宿主场景下，门对象随 `home` 恢复并按 revision 应用的页面差异；双订阅者一致性、SQLite 重开、门口延迟关门与 A*/碰撞由宿主测试证明，不是真机双机录屏。
