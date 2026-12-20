# R3/W5 网页 Before/After 证据

## 采集口径

- 基线：`main@87142df4bf42c5a6380745968de2b43031e60f06` 的 `packages/jingyu_street3d_web` 副本，生成在仓库外 `baseline-web/`，不是当前工作树。
- After：本地提交 `817838dc`（`agent/interact-w5-pr2-e814b2e8368b`，未 push）。
- 场景：`web/index.html?demo=1&home=1&cell=ldk&assets=1&quality=high&adaptive=0&theme=light&w5=1`。
- 视口：540×1200 CSS，DPR 2（PNG 1080×2400）；主题 light；quality high；adaptive 关闭；真实室内 GLB；Edge headless + SwiftShader。
- 宿主：页面内置 W5 合成宿主，仅用于本地预览/取证；不是 Android 真机，也不是 Flutter WebView 的真实宿主。

## 命令

```sh
# Before：基线包只做同场景对照，脚本会标注“基线无此动作”
node scripts/w5-actions-check.mjs \
  --pkg=<repo 外 baseline-web/packages/jingyu_street3d_web> \
  --out=apps/client_flutter/evidence/r3/batch2/W5/web/before \
  --prefix=before

# After：当前包，要求 W5 交互检查全部通过
node scripts/w5-actions-check.mjs --pkg=. \
  --out=apps/client_flutter/evidence/r3/batch2/W5/web/after \
  --prefix=after --requireInteractions=1
```

驱动用 CDP 的真实 canvas 轻触和 `#interact` 按钮；灯/座/物件目标由页面诊断投影坐标得到。持物后的非法/合法落点候选由 `__street3d.setPlacementCandidate(x,z)` 写入本地 ghost，再点击真实 `#interact` 发 `item.place`；这只替代 headless 下不稳定的地面射线取点，宿主仍执行最终复验，候选不改变对象权威状态。

## 文件

- `before/before-0-entered.png` 至 `before/before-8-restart-recovered.png`：基线同场景帧；每张有红色说明条，明确“基线无此动作，仅同场景对照”。`before-w5-actions.json` 记录 `baselineUnsupported=true`、`interactionsPerformed=0`。
- `after/after-0-entered.png` 至 `after/after-8-restart-recovered.png`：After 交互帧；`after-w5-actions.json` 记录每步状态、回执、对象、动作、提示、相机/玩家与错误。

## After 步骤与结果

1. `0-entered`：进入 LDK 静帧；灯 off、座位/花盆为宿主初始对象，安全点为宿主下发的 foyer `(10.5,-6.0)`。
2. `1-light-on`：轻触灯并点 `#interact`；收到 `completed` 后灯罩 emissive/局部光打开，按钮文案随权威状态变为“关灯”。
3. `2-seated`：轻触扶手椅并点“坐下”；只有 `interact-state completed + landing + state=occupied` 后角色落到坐点并进入 sit。
4. `2b-stood`：点“起身”；宿主回执给出站点，角色回正。
5. `3-seat-contention`：请求已被占用的餐椅；宿主返回 `seat_occupied`，角色保持站立，提示“这个座位刚有人坐下”。
6. `4-pickup`：轻触花盆并点“拿起”；收到 `completed` 后进入 carry，花盆仍在原权威坐标。
7. `5-invalid-place`：候选点 `(3.2,-7.3)` 越出 LDK；宿主返回 `out_of_room`，ghost 红色、提示“这里放不下”，物件/持物权威不变。
8. `5b-invalid-cancelled`：红 ghost 自动取消，角色保持 carry，花盆仍在原位。
9. `6-valid-place`：候选点 `(-3.2,-4.2)`；宿主 `completed` 后花盆才移动到 `landing`，角色 release→idle。
10. `7-reload-restored`：页面重载；新 `home` 原子恢复灯、花盆位置、foyer 安全点，不保留旧 pending/座位/持物。
11. `8-restart-recovered`：暂停后合成宿主 `generation+1` 重启并恢复；对象回到安全初始状态、claim/持物清空、页面回到安全点。

After 报告的 `summary.actionsOk=true`，`noConsoleErrors=true`，`noExceptions=true`。

## 人物可见性修复与逐图说明

- 复查发现 VRM 状态刷新把玩家可见性硬设为 `sceneMode === 'street'`，进入室内后 VRM 就绪会隐藏本地玩家；这是页面缺陷，已修为室内使用 `interiorPlayer` 坐标/动作并保持可见，并新增 `playerVisualVisible` 纯函数测试。After 关键帧现在能看到本地 VRM 形象；Before 是基线同场景，不证明基线有 W5 人物呈现。
- `after-0-entered.png`：入室静帧；证明 LDK/灯/对象代理/安全点初始状态，不证明任何动作。
- `after-1-light-on.png`：可见灯罩发光与选中框；JSON 证明 `light.toggle completed`、灯 `on`。
- `after-2-seated.png`：可见本地 VRM 形象在扶手椅坐点；HUD 为“起身”，JSON `pose=sit`、`seatedObjectId=furn:LivingArmchair`、回执 `state=occupied`。
- `after-2b-stood.png`：可见角色回到站立；JSON `pose=idle`、座位释放。
- `after-3-seat-contention.png`：餐椅占用拒绝；JSON `reason=seat_occupied`，角色保持站立，HUD 显示“这个座位刚有人坐下”。
- `after-4-pickup.png`：持物后把角色移回房间中部取景；可见角色与 carry 代理，JSON `heldObjectId=furn:PlantLivingNE`、`pose=carry`。这是同房间持物移动，不是新权威落点。
- `after-5-invalid-place.png`：红色 ghost 与“这里放不下”；JSON `reason=out_of_room`、物件仍为 held/原坐标。
- `after-5b-invalid-cancelled.png`：ghost 已取消、角色仍 carry；JSON 证明没有本地移动。
- `after-6-valid-place.png`：可见角色与移动后的花盆代理；JSON `item.place completed`、`state=placed`、落点 `(-3.2,-4.2)`。
- `after-7-reload-restored.png`：重载后的对象/安全点；JSON 证明无旧 pending/座位/持物。
- `after-8-restart-recovered.png`：暂停后 generation+1 重启；JSON 证明 claim/持物清空、对象回安全初始态、安全点仍为 foyer。

如果某张图因相机夹紧只显示角色局部，仍以对应 JSON 的 `pose/seated/held/receipt` 和 HUD 文案作为动作事实；不得把截图外的状态推断成“已看到完整人物”。

## 可搬座椅 held 状态修复

- 跨端审查发现宿主对可搬椅的 `item.pick` 输出 `kind:"seat", state:"held"`、`item.place` 回 `state:"available"`，而页面旧状态表只允许 seat 为 `available|occupied`，会拒绝整帧对象快照。已把 seat 状态扩展为 `available|occupied|held`；`heldBySelf` 的椅子给出 `item.place`，非本人持有的椅子不可操作；放下回执按 kind 落回 seat `available` / item `placed`；对象上下文与目标筛选也识别被拿起的椅子。
- 本次未重拍 Before/After 截图：现有 After 场景覆盖灯、固定座椅和花盆，不包含可搬椅拿起。该修复由 `test_node/objects.test.mjs`、`test_node/protocol_w5.test.mjs` 的 Node 测试覆盖；页面证据的既有结论不变。

## 局限与未完成项

- 这是 headless Edge + SwiftShader 的桌面软件渲染证据，不是 Android 真机、不是 Flutter WebView 实机，也没有双设备抢座/掉线/宿主 HTTP 的真实联调。
- 页面/合成宿主只能证明单机呈现和状态机；宿主 SQLite、租约 2s/6s、30s 拜访重连窗、真实邀请/拉黑/接待由 PR1/Flutter 侧验证。
- 基线没有 W5 协议、对象、动作或安全点；Before 帧不能被解释为基线完成了任何交互。
- 访客视角已有协议解码、demo 场景和 Node 测试（授权载荷、灯/座允许、拿放 `forbidden`）；本目录没有把访客截图作为完整 After 证据，访客 headless 取证曾因植物目标被相机夹紧而未完成，不能声称访客 UI 已完成视觉验收。
- 合法/非法落点使用诊断候选 + 真实 `#interact` 路径，而非地面轻触；这是为避免 headless 射线取点不稳定，README 如实保留该差异。
- 没有 VRMA/animation clip；`reach/carry/release` 是程序化姿态，不是动画资源。
