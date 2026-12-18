# R3/W3 (1/2) 角色输入、镜头与拾取：Before / After 证据

## 修订标识

- **Before（基线）**：`main@a731cde3b750aea1258d2be8a7bb9da14caf9546`。`packages/jingyu_street3d_web` 在该提交与 W2 合并提交 `be2fa326cef384111616a2313e60c306699350c5` 之间没有文件差异，因此基线包与当前 main 的 3D 页面一致。
- **After（变更）**：分支 `agent/controls/controls-w3-b063d0e799be` 的 PR head；准确 head SHA 记录在 PR 描述。截图由合入前的最终工作树实跑生成。

## 同一场景与视口

- 页面：`web/index.html?demo=1&home=1&cell=ldk&assets=1&quality=high&adaptive=0`
- 视口：540 × 1200 CSS px，设备像素比 2（截图 1080 × 2400）
- 主题：light；真实室内 GLB 资产开启；没有降低画质或渲染比例
- 浏览器：Microsoft Edge headless + SwiftShader 软件渲染（不是真机性能证据）
- 驱动脚本：`packages/jingyu_street3d_web/scripts/w3-controls-check.mjs`

| 步骤 | Before | After | 观察点 |
|---|---|---|---|
| 0 入室 | `before-controls-0-entered.png` | `after-controls-0-entered.png` | 同一 LDK 室内与门状态；After 使用房间约束的第三人称跟随镜头 |
| 1 开门 | `before-controls-1-door-open.png` | `after-controls-1-door-open.png` | 同一扇 `ldk_corridor`；After 显示由同一门状态/距离派生的操作提示 |
| 2 穿门切房 | `before-controls-2-room-change.png` | `after-controls-2-room-change.png` | 两端都进入 corridor；After 切房时清输入并重新取景 |
| 3 轮盘跟随 | `before-controls-3-follow.png` | `after-controls-3-follow.png` | After 镜头目标跟随角色；Before 镜头不跟随 |
| 4 失焦清输入 | `before-controls-4-input-cleared.png` | `after-controls-4-input-cleared.png` | 轮盘仍按住时触发 `blur`；After 轮盘归零，Before 页面没有失焦清理 |

## 实跑结果

- Before：`before-controls.json`（基线没有新诊断字段，`followed=false`，失焦项为 `null`；入室、开门、切房均成功）。
- After：`after-controls.json`，脚本以 `--requireControls=1` 运行：
  - `followed=true`
  - `blurStickCleared=true`
  - `blurPointerCleared=true`
  - `doorOpened=true`
  - `cellChanged=true`
  - `consoleErrors=0`、`exceptions=0`

## 证据边界

这组截图证明同一合成宿主场景下的页面行为与画面差异；它不证明真机帧率、双机门状态收敛或宿主权威室内校正，这些属于 W3 (2/2) 与真机验收。
