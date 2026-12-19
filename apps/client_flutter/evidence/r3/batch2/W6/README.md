# R3/W6 (1/2) 画质档、遥测与可复现基线：Before / After 证据

## 修订标识

- **Before（基线）**：`main@94b61f00`（`Merge pull request #465`，main HEAD）。基线包由独立 worktree（`git worktree add --detach <dir> 94b61f00`）提供，未做任何改动。
- **After（变更）**：分支 `agent/r3-w6-quality/quality-w6-074829dfe6bd`（PR1）head；准确 head SHA 记录在 PR 描述。采集用合入前的最终工作树实跑。
- 同一台机器、同一浏览器、同一视口、同一画质档与同一脚本参数；差异只来自代码。

## 环境与边界（必须先读）

- 机器：Intel Core i7-8650U（1.90 GHz），Windows x64；浏览器 Microsoft Edge headless=new，**本机 GPU（`--use-angle=d3d11`）**，环境标签 `edge-hardware`。
- 视口：390 × 844 CSS px，设备像素比 2，主题 light，页面 URL `web/index.html?demo=1&quality=<档>&adaptive=0&stats=1000…`（本地静态服务 + 合成 demo 宿主，无真实账号/数据）。
- **这不是 Android 真机**：中端 Android 30 fps、真机 PSS/RSS、电池与 SoC 温度、双机真实动作 P95、冷进房 ≤1.5 s 仍为**待验**（按 `tool/perf/README.md` 采集）。桌面数据只用于同机同画质 Before/After 对比与口径验证；SwiftShader（`edge-swiftshader`）与桌面 GPU（`edge-hardware`）分开标记，本目录主数据均为 `edge-hardware`。
- 采样：预热 8 s，采样 30 s，**每场景一轮**（GPT 建议的 3 轮 ×120 s 与 15 min 长稳留到真机/PR2 复测）；单轮 1% low 与 P99 波动较大，表中只作量级参考。

## 测量口径（脚本 `packages/jingyu_street3d_web/scripts/w6-perf-check.mjs`）

- **30 fps 验收**：页面 v1.8 `stats.window` 的 `1000 × Σframes / ΣdurationMs`，只计 `mode=running` 的窗口（无绘制帧的窗口记 `frames=0`，不进入分母）。基线页面没有 v1.8 窗口，所以基线只用外部探针对照。
- **外部只读探针**（基线/变更通用）：CDP 注入包装页面自身 `requestAnimationFrame(drawFrame)`，在其执行期间钩住 WebGL 首次 draw call，记录实际渲染帧起点；`renderFps` = 渲染帧数 / 活跃墙钟，`P50/P95/P99` 为相邻渲染帧间隔的最近秩百分位，`1% low = 1000 / 最慢 1% 间隔均值`。
- **页面侧节奏诊断**：`intervalsUs`（整数微秒原始间隔）复算的 P50/P95/P99 与 1% low；样本 <100 个间隔时 1% low 为空（`sample_below_100`）。
- **首帧 / 里程碑**：`firstRenderMs` 为导航开始到第一次 WebGL 绘制；页面 v1.8 `milestones`（相对页面纪元）：`pageReadyMs`、`homeReceivedMs`、`shellAttachedMs`、`cellAttachedMs`、`firstContentSubmitMs`（首个含真实 shell + 当前 cell 的提交帧）、`visualConfirmedMs`（其后下一帧 rAF 的代理时间，物理显示需外部同框录像核对）、`interactiveReadyMs`。

## 同机同画质原始数据

| 场景（390×844@2，high，adaptive=0） | 指标 | Before `94b61f00` | After PR1 |
|---|---|---:|---:|
| 街区 8 空间 7 shown（`demo=1&street=1`） | 外部探针渲染 FPS | 29.49 | 29.28 |
| | 探针 P50 / P95 / P99 (ms) | 33.6 / 37.8 / 48.6 | 33.4 / 37.4 / 39.5（首轮） |
| | 探针 1% low FPS | 20.09 | 11.57–24.28（两轮） |
| | 页面验收 FPS（Σframes/ΣdurationMs） | 无 v1.8 窗口 | **29.30**（938 帧 / 32,011 ms） |
| | 页面 P50 / P95 / P99 (ms) | — | 33.3 / 39.3 / 46.9 |
| | 页面 1% low FPS | — | 11.57（N=938） |
| | 首帧 (ms) / JS 堆峰值 (MB) | 541.7 / 76.7 | 499.5 / 76.6 |
| 自宅室内行走（`home=1&w3=1` + 轮盘） | 外部探针渲染 FPS | 28.14 | 29.15 |
| | 探针 P50 / P95 / P99 (ms) | 33.3 / 34.7 / 35.8 | 33.3 / 34.9 / 35.7 |
| | 页面验收 FPS | 无 v1.8 窗口 | **28.74**（891 帧 / 31,002 ms） |
| | 页面 1% low FPS | 探针 4.03 | 0.91（N=891，见下） |
| | 首帧 (ms) / JS 堆峰值 (MB) | 791.3 / 72.7 | 541.4 / 76.9 |
| 自宅室内静止（`home=1&w3=1`） | 采样窗渲染帧 | 0（按需渲染） | 0（按需渲染） |
| | 首帧 (ms) | 574.3 | 448.5 |

原始 JSON（环境、握手与生效档、逐窗口 `frames/durationMs/intervalsUs`、`profile/assets/milestones/actions`、GLB 请求计数、错误）与 ready/end 截图见 `raw/`：`before-*.json` / `after-*.json`。

### 显式画质档生效值（After，街区场景）

| 档位 | 像素比 | 渲染缓冲 | renderScale | 自适应 | 阴影贴图 | 页面验收 FPS（单轮） |
|---|---:|---|---:|---|---:|---:|
| high | 2 | 780 × 1688 | 1 | 关 | 2048² | 29.30 |
| mid | 1.5 | 585 × 1266 | 1 | 关 | 2048² | 29.93 |
| low | 1 | 390 × 844 | 1 | 关 | 1024² | 29.84 |

三档都保留抗锯齿（`antialias=true`）、真实室内 GLB、同屏人数与动作；`renderScale` 恒为 1（宿主显式 `adaptiveResolution:false`）。

### 采集开销对照（After，街区 high，同机单轮）

| 模式 | 外部探针 FPS | P95 (ms) | P99 (ms) | 1% low |
|---|---:|---:|---:|---:|
| `stats=0`（关闭采集） | 29.84 | 37.2 | 40.8 | 21.24 |
| `stats=1000`（每秒窗口） | 29.98 | 37.4 | 39.5 | 24.28 |

帧时差异在单轮波动范围内，未见可测开销；JS 堆峰值两轮相差较大（47.6 / 75.8 MB），不作为结论。

### 冷进房与真实资产（After，自宅静止，页面纪元相对毫秒）

| 里程碑 | 值 |
|---|---:|
| `homeReceivedMs` | 148.0 |
| `shellAttachedMs` | 1515.9 |
| `cellAttachedMs` | 1528.8 |
| `firstContentSubmitMs` / `interactiveReadyMs` | **7841.9**（见下） |
| `visualConfirmedMs`（下一帧 rAF 代理） | 7862.7 |
| 已载 cell / 门叶 | 3 / 9 |
| GLB 请求 | default、ldk、corridor、gallery、tea、shell、foyer（各 1 次） |

**两个已复现的 PR2 优化点（PR1 只测量、不修）**：① 真实 shell 与当前 cell 在 1.5 s 左右已挂载，但按需渲染不会因此重绘，首个含真实内容的帧要等到下一次输入/镜头活动才提交（静止进入玄关时画面停在旧状态，与 W0 记录的“进门见平地”一致）；② 玄关入口按清单首项 LDK 先加载 4 个分区，再按真实出生区加载 3 个，其中 gallery、tea 重复，ldk、corridor 超出当前一跳集合。PR1 的 `firstContentSubmitMs`/`glbRequestCounts` 为 PR2 提供了可对照的基线。

## UI Before / After（同一视口 390×844、light、同一固定滚动偏移 -640 px）

| 场景 | Before | After | 观察点 |
|---|---|---|---|
| 设置页：外观与通知之间 | `before/settings-3d-quality.png` | `after/settings-3d-quality.png` | After 新增「3D 街区」分区与「3D 街区画质」条目（高清 · 像素比最高 2× · 阴影贴图 2048²；固定渲染比例） |
| 设置页：选择面板（After-only 补充） | — | `after/settings-3d-quality-sheet.png` | 高清 / 均衡 / 低耗 单选，说明三档都保留真实室内贴图、抗锯齿与同屏人数 |
| 设置页：选中「均衡」后（After-only 补充） | — | `after/settings-3d-quality-mid.png` | 条目副标题与右侧标签变为「均衡」，偏好经运行时持久化 |
| 开发者页顶部 | `before/developer-3d-perf.png` | `after/developer-3d-perf.png` | After 新增「3D 性能诊断」入口（查看/开启 3D 每秒采集、当前画质档与最近窗口，仅导出脱敏计数） |

截图为真实 Flutter widget 渲染（`flutter test` + `RenderRepaintBoundary.toImage`），不是模拟器或真机；Before 由基线 worktree 上的同一脚本（只调用基线已存在的 API）生成。复现命令：

```powershell
# After
flutter test --no-pub evidence/r3/batch2/W6/scripts/settings_quality_after_capture_test.dart `
  --dart-define=CAPTURE_MODE=after --dart-define=CAPTURE_DIR=evidence/r3/batch2/W6 `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=build/unit_test_assets/fonts/MaterialIcons-Regular.otf
# Before（在基线 worktree 的 apps/client_flutter 下，改用 settings_quality_before_capture_test.dart 与 CAPTURE_MODE=before）
```

## 测试

- Node：`node --test packages/jingyu_street3d_web/test_node/` → **240 / 240**（新增 `stats.test.mjs`：W6 统计向量 990×33,333 µs + 9×50,000 µs + 1×500,000 µs → fps 29.455、P99 33.333 ms、slow1Mean 95 ms、1% low 10.526；窗口边界与丢弃；v1.8 载荷边界）。
- Flutter（`apps/client_flutter`）：`flutter test --no-pub test/street3d_protocol_test.dart test/street3d_quality_telemetry_test.dart test/offline_home_screen_test.dart test/street3d_screen_test.dart` → 全部通过；`flutter analyze` 无新增问题。
- 工具链：`python -m unittest discover -s tool/perf -p 'test_*.py'` → **16 / 16**（新增 60,000 ms 内 1,799 帧 FAIL / 1,800 帧 PASS 的原始帧数边界用例）。

## 待验与限制

- 中端 Android 30 fps、真机内存（PSS/RSS/Graphics）、电池与 SoC 温度、15 min 长稳、双机真实动作 P95（发起端操作 → 另一端可见）、冷进房 ≤1.5 s：**真机待验**；页面侧 `stats.actions` 只是本端回执往返诊断，不替代双机主指标。
- 桌面数据为单轮 30 s 采样，1% low 与 P99 波动大；正式结论需 3 轮 ×120 s 与交错 A/B。
- 切换画质档在下次进入 3D 街区（新的页面握手）时生效，不伪造 hello；旧页面无法确认固定渲染比例时，证据中标记“固定档未核实”。
- 导出只含计数与档位，不含账号、昵称、真实空间/模型标识、URL 或桥接原文。
