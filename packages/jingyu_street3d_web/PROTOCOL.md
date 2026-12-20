# jingyu_street3d_web 桥接协议 v1.9

状态：v1.9，2026-12-20。

本协议的两端：
- 宿主：Flutter 客户端里的 3D 街区页面（Dart 侧）。
- 页面：WebView 里的 three.js 页面 `web/index.html`。

页面只负责渲染和点击。位置、拜访、权限的权威都在鲸语宿主机（FR-36、FR-37），Dart 侧只转发宿主机的数据。

## 1. 传输

- Android：宿主用 `WebViewCompat.addWebMessageListener` 注入名为 `Street3DBridge` 的 JS 对象，`allowedOriginRules` 只放 `https://appassets.androidplatform.net`。页面由 `WebViewAssetLoader` 从这个 origin 加载，因为 ES 模块需要 https origin，不能用 `file://`。
  - 页面 → 宿主：`Street3DBridge.postMessage(json)`。
  - 宿主 → 页面：用回调里拿到的 `JavaScriptReplyProxy.postMessage(json)` 发送，页面从 `Street3DBridge.onmessage` 的 `event.data` 收到。
- 没有 `Street3DBridge` 时：
  - URL 带 `?demo=1`：页面启用内置 demo 宿主（`web/src/demo-host.js`）。demo 宿主按本协议回 `hello-ack`，并发送合成的 `layout` 和 4 Hz 的 `presence`。它供 Edge 冒烟截图和 node 测试使用，数据全部是合成的。附加 `&street=1` 时额外注入一个明确标注的合成公共街道行人，用于该坐标空间的渲染对照；不代表真实宿主行程或拜访。
  - 否则页面停在“等待宿主”提示，不建场景。
- 每条消息是一个 JSON 对象序列化成的 UTF-8 字符串，不超过 256 KiB。桥上不传二进制：VRM 模型字节从不经过桥，宿主只能下发**本机已存在模型**的同源引用（见第 5 节 `vrm-model`）。

## 2. 信封

```json
{"v":1,"type":"presence","id":"p-42","ts":1764057600000,"payload":{}}
```

| 字段 | 类型 | 规则 |
|---|---|---|
| `v` | int | 协议主版本，本文为 `1`。`v` 不是 1 的消息会被丢弃，页面回 `error`（`bad_envelope`，非致命）。 |
| `type` | string | 取值见第 4、5 节。不认识的 type 会被丢弃，页面回 `error`（`unknown_type`，非致命）。 |
| `id` | string，可选 | 由发送方自定，不超过 64 字符。`error.ref` 用它指回出错的那条消息。 |
| `ts` | int | 发送方墙钟时间，Unix 毫秒。只用于日志，页面不用它插值。 |
| `payload` | object | 缺省时按 `{}` 处理。 |

完整版本号是 `"1.9"`（major.minor）。minor 升级只增加可选字段或可选消息类型，双方都忽略不认识的字段。

## 3. 握手与生命周期

1. 页面加载完模块、建好 WebGL 上下文后发 `hello`。如果 WebGL 不可用，页面改发 `error`（`webgl_unavailable`，致命），不再发 `hello`。
2. 宿主每收到一次 `hello`，都按新会话处理：先回 `hello-ack`，再依次发 `theme`（可选）、`layout` 和最近一次 `presence`。页面重载（WebView 重建）时会再发 `hello`，宿主同样全部重发。
3. 页面在收到 `hello-ack` 之前收到的其它消息先排队，最多 64 条，超出时丢最旧的；排队中的 `presence` 只保留最新一条。收到 `hello-ack` 后，页面按到达顺序处理队列。
4. 页面处理完 `hello-ack` 和第一条 `layout`、画出首帧后发 `ready`。
5. 主版本不符：`hello-ack.payload.v` 的 major 不是 1 时，页面发 `error`（`protocol_mismatch`，致命），之后只显示错误提示，忽略后续消息。宿主不支持 `hello.payload.v` 的主版本时，不回 `hello-ack`，也不再发任何消息，直接改显示原生降级界面（提示版本不一致）。宿主收到任何致命 `error` 后，同样改显示原生降级界面。
6. WebGL 上下文丢失：页面调用 `preventDefault()`，停止渲染循环，发 `error`（`context_lost`，非致命）。上下文恢复后，页面用内存里的 layout 和 presence 重建 GPU 资源，然后发 `ready`（`restored: true`）。宿主不必重发数据，重发也没有副作用。
7. 宿主界面不可见（切到后台、被别的路由盖住）时发 `pause`，回到前台时发 `resume`。`pause` 期间宿主不发 `presence`。此外，页面在 `document.hidden` 时也会自行停止渲染循环。1.9 起 `pause`/断线立即清空未完成的对象动作请求以及本地座位/持物预测并冻结画面；对象标志本身不动，30 秒拜访重连窗内可恢复拜访，但座位与手持必须由宿主新回执/新 `home` 重新申请，页面不按旧 5 秒 grace 续租或推断。收到新 `home` 或 `object-state` 后再按权威快照原子恢复，旧 `requestId`、旧 `generation` 或旧 `controlGen` 的迟到回执丢弃。

## 4. 页面 → 宿主

| type | payload | 说明 |
|---|---|---|
| `hello` | `{v:"1.9", caps:[...], limits:{maxSpaces:12, maxResidents:8, maxResidentsPerMessage:32}, renderer:{three:"r160", vrm:"3.4.3", webgl:1或2}}` | `caps` 列出页面支持的可选能力：`tap`、`camera`、`stats`、`focus`、`theme`、`home`、`vrm`、`interior`、`interact`。`renderer.vrm` 是页面内置的 three-vrm 版本。 |
| `ready` | `{restored:bool, spaces:int, residents:int}` | 发送时机见第 3 节。 |
| `tap` | `{kind:"villa"或"resident", id, spaceId?}` | 点别墅时 `id` 是 spaceId；点居民时 `id` 是 residentId，`spaceId` 是居民所在的空间。单指、移动小于 10 px、按下到抬起不到 300 ms 才算点击，其余都算拖动镜头。点地面不上报。 |
| `camera` | `{mode:"overview"或"villa", spaceId?}` | 可选。镜头飞到一栋别墅或回到全景后报一次，拖动过程中不报。 |
| `error` | `{code, message, fatal:bool, ref?}` | code 见下表。 |
| `stats` | `{fps, frameMs, calls, mode, residents:{shown, culled, unplaced}, pixelRatio?, renderScale?, vrm?, heapUsedMb?, window?, profile?, assets?, milestones?, actions?}` | 可选。`mode` 取 `running`、`idle`、`paused`、`hidden`。只有 `hello-ack.config.statsIntervalMs` 不小于 1000 时才按该间隔发送。`pixelRatio` 与 `renderScale`（1.3 新增，可选）是渲染器当前像素比与自适应渲染比例；`vrm`（1.5 新增，可选）是 `{state, instances}`，VRM 关闭时不带该字段。`heapUsedMb`（1.8 新增，可选）是 Chromium `performance.memory` 的 JS 堆占用，不提供时省略。`window`（1.8 新增，可选）见下；`profile`/`assets`/`milestones`/`actions`（1.8 新增，可选）见第 7 节遥测口径。旧宿主只读旧字段，旧页面不发送 1.8 块。 |

`stats.window`（1.8，W6 遥测；每秒一批，全部可选）：

| 字段 | 含义 |
|---|---|
| `frames`, `durationMs` | 本窗口实际绘制的帧数（整数）和真实墙钟毫秒数。**30 fps 验收**用 `1000 × Σframes / ΣdurationMs`（只统计 `mode=running` 的窗口）；无绘制帧的窗口记 `frames=0`，不算进分母。 |
| `windowSeq`, `segment`, `dropped` | 窗口序号、采集段号（暂停/隐藏/重载/换档/入室等边界递增）和超过 600 个间隔上限而丢弃的计数。 |
| `intervalsUs` | 本窗口内相邻两次成功 `stage.render()` 提交的毫秒间隔（整数微秒，按时间顺序，最多 600 个；保留 >250 ms 的真实卡顿）。旧页面/旧宿主可忽略。 |
| `fps`, `p50Ms`, `p95Ms`, `p99Ms`, `worstMs`, `meanMs`, `slow1MeanMs`, `low1Fps`, `low1Unavailable` | 由 `intervalsUs` 推导的节奏诊断：`fps = 1000 × N / ΣΔt`；P50/P95/P99 用最近秩（第 `ceil(p×N)` 个）；`slow1MeanMs` 为最慢 `ceil(0.01×N)` 个间隔的均值（毫秒）；`low1Fps = 1000 / slow1MeanMs`，仅当 `N ≥ 100` 时给出，否则为 `null` 且 `low1Unavailable="sample_below_100"`。 |
| `cpuStepMeanMs`, `cpuStepPeakMs`, `callsMean`, `callsPeak`, `triangles`, `geometries`, `textures`, `programs` | 本窗口 `step()` 的 CPU 耗时均值/峰值、draw call 均值/峰值，以及提交后的 three.js 计数。 |

`stats.profile` = `{quality, profileVersion, adaptiveResolution, pixelRatio, renderScale, bufferWidth, bufferHeight, antialias, shadowMapSize, pageEpochMs}`，记录**实际生效**画质档与渲染缓冲；`stats.assets` = `{mode, shellReady, currentCellReady, loadedCells, doorLeaves, loadedVrm, visibleActors, vrmInstances}`；`stats.milestones` 记录页面纪元起的毫秒数 `{pageReadyMs, homeReceivedMs, shellAttachedMs, cellAttachedMs, firstContentSubmitMs, visualConfirmedMs, interactiveReadyMs}`：`firstContentSubmitMs` 是首个包含真实 shell 与当前 cell 的提交帧（旧单间占位不计），`visualConfirmedMs` 是其后下一帧 rAF 的代理时间（物理显示需外部同框录像核对），`interactiveReadyMs` 为可操作帧；`stats.actions` = `{submitted, applied, failed, pending, samples:[{kind, ms}]}` 是页面侧动作往返诊断（`kind` 取 `input`、`door`、`tap`、`enter-home`、`room-change`、`interact`；`ms` 为页面发起至收到对应权威回执/状态应用的时间；双机主指标仍以发起端操作到另一端可见为准，本字段不替代）。
| `input` | `{seq, move:{x,z}, pos?:{x,z}, indoor?:true, cellId?}` | 1.4 新增，可选。轮盘走动时最多每秒 5 条，且只在 `hello-ack.config.walk` 为 true 时发送。`move` 是长度 0–1 的地面向量，`pos` 是页面预测位置；页面不把它当权威坐标。1.7 起室内输入带 `indoor:true` 与当前 `cellId`，坐标为房间局部坐标。 |
| `vrm` | `{state, source, modelId, instances, reason?}` | 1.5 新增，可选。VRM 加载状态变化时发送（最多几次，不随每帧/居民变化发送）。`state` 取 `loading`、`ready`、`fallback`、`disabled`；`source` 取 `"default"`（随包默认模型）、`"host"`（宿主下发的本机模型引用）或 `null`；`modelId` 是宿主下发的引用 id 或 `null`；`instances` 是当前 VRM 居民实例数；`reason` 只在回退时出现，不超过 160 字符，不含模型 URL 或字节。 |
| `enter-home` | `{spaceId?, doorId?}` | 1.6 新增，可选。玩家在自家正门/院门请求进入室内；权限由宿主判定，宿主同意后回现有 `home` 消息。不认识该类型的旧宿主忽略它（页面保持在街区）。 |
| `door-interact` | `{doorId, open?}` | 1.6 新增，可选。玩家请求开/关某扇门；`open` 缺省表示切换。页面先本地动画，宿主可用 `door-state` 确认或覆盖（好友室内门权限由宿主拜访决定）。 |
| `room-change` | `{roomId}` | 1.6 新增，可选。玩家穿过敞开门洞进入另一个房间 cell 后上报；宿主据此更新 presence 的 cell/room，页面不把它当权威坐标。 |
| `interact` | `{requestId, action, objectId, target?:{x,z,yaw?}, expectedObjectRevision?, layoutVersion?, slotId?, generation?, controlGen?}` | 1.9 新增，可选。页面请求固定动作 `light.toggle`、`seat.sit`、`seat.stand`、`item.pick`、`item.place`；`objectId` 取 `light:<roomId>:ceiling` 或 `furn:<manifest furniture id>`。`requestId` 由页面会话内生成，页面**不传 `commandId`**（Flutter 生成并复用 commandId 调宿主 HTTP）。`target` 只用于 `item.place` 的落点提议，仍需宿主复验；`expectedObjectRevision`/`layoutVersion` 是页面所见版本，`generation`/`controlGen` 是页面所见对象/控制代次，`slotId` 对单椅座位为 `"0"`（整件搬动不使用页面槽位）。仅在 `hello.caps` 含 `interact` 且 `hello-ack.config.interactions=true` 时发送。 |

| error.code | 致命 | 含义 |
|---|---|---|
| `bad_envelope` | 否 | 不是 JSON 对象、`v` 不对或缺少 `type`。 |
| `unknown_type` | 否 | 不认识的 type。 |
| `bad_payload` | 否 | 字段缺失或非法。能用的部分照常应用，非法条目丢弃。 |
| `protocol_mismatch` | 是 | 主版本不符。 |
| `webgl_unavailable` | 是 | 无法创建 WebGL 上下文。 |
| `context_lost` | 否 | WebGL 上下文丢失，正在等待恢复。 |
| `internal` | 视情况 | 页面内部异常。 |

## 5. 宿主 → 页面

### `hello-ack`

`{v:"1.9", config:{theme?, quality?, maxResidents?, statsIntervalMs?, adaptiveResolution?, walk?, interactions?, vrm?}}`

- `theme`：`"light"`（默认）或 `"dark"`。
- `quality`：`"high"`（默认，像素比上限 2）、`"mid"`（1.3 新增，像素比上限 1.5）或 `"low"`（像素比固定为 1）。页面另按连续帧间隔做自适应渲染比例（1 → 0.85 → 0.7 → 0.6），只影响渲染缓冲，不改变 CSS 尺寸；`stats.renderScale` 上报当前值。
- `maxResidents`：1 到 8，默认 8（NFR-04：同屏不超过 8 个形象）。
- `statsIntervalMs`：0（默认，不发 stats）或不小于 1000 的毫秒数。
- `adaptiveResolution`（1.3 新增）：`true`（默认）时页面按连续帧间隔自适应降低/恢复渲染比例；`false` 时固定为档位像素比。
- `walk`（1.4 新增）：`true` 时页面把轮盘输入作为 `input` 上报并接受 `player` 校正；`false`（默认）时不发送 `input`，轮盘只在页面本地移动玩家。
- `interactions`（1.9 新增）：`true` 表示宿主启用 W5 固定动作并会处理 `interact`、回 `interact-state`/`object-state`；缺省或 `false` 时页面仍渲染已有场景，但禁用灯/座/拿放动作并提示“当前版本不支持物件互动”，不会向未声明的宿主发送 `interact`。旧宿主不传该字段时页面按 `false` 处理；旧页面忽略未知字段。
- `adaptiveResolution`（1.3 新增）与 W6 策略（1.8）：R3/W6 起，本 App 的在线与离线两个 3D 入口都显式发送 `adaptiveResolution:false`（含正式包），画质只由显式 `quality` 档位决定，固定 `renderScale=1`；测量模式两入口发送 `statsIntervalMs:1000`，正式包默认 `0`、按需开启。旧宿主不传这些字段时页面沿用原默认值（`quality:"high"`、`adaptiveResolution:true`、`statsIntervalMs:0`）；旧页面忽略未知字段，宿主无法确认固定渲染比例时应在证据里标“固定档未核实”。档位表集中在页面 `web/src/quality.js`（`profileVersion=1`）：low/mid/high 分别对应像素比上限 1/1.5/2、阴影贴图 1024²/2048²/2048²；抗锯齿、真实室内 GLB、同屏人数与动作三档一致（画质优先）。有效值见 `stats.profile`。
- `vrm`（1.5 新增，可选）：`{enabled?:bool, url?:string, modelId?:string}`。缺省时等同 `{enabled:true}`：居民默认用随包 VRM（`web/assets/vrm/default.glb`），加载失败回退程序化 chibi。
  - `enabled:false` 时页面不加载 VRM，居民保持现有 chibi；可用于宿主开关或 A/B 对比。
  - `url` 必须是**与页面同源**的 http(s) 地址（`appassets.androidplatform.net` 下的本机文件），页面只接受 1–512 字符、不得带账号密码；跨域、`file:`、`data:` 一律报 `bad_payload` 并保持默认模型。宿主从未导入本机模型时不要下发。
  - `modelId` 是宿主自己的模型标识（1–128 字符 `[A-Za-z0-9._-]`），只用于回显与审计，不参与解析。
  - 回退链：宿主模型 → 随包默认模型 → chibi；`self`/`own_ai` 用宿主模型（若下发），好友/访客/他人始终用随包默认模型，不下载他端模型。

### `layout`

`{spaces:[Space, ...]}`

- 每条 `layout` 都是整条街的全量：不在本条里的空间会从街上移除。
- `Space` 就是宿主机 `GET /world/spaces/{spaceId}/layout` 返回的 WorldSpaceLayout JSON（`spaceId`、`version`、`style`、`mainColor?`、`rooms`、`updatedAt?`），另加三个街区字段：
  - `slot?`：0 到 11 的地块编号（见第 6 节）。缺省时用数组下标。两个空间占同一 slot 时，后出现的顺延到下一个空 slot。
  - `label?`：显示名，不超过 32 字符。
  - `relation?`：`"self"`、`"own_ai"`、`"friend"` 或 `"other"`。
- 最多 12 个空间，多出的丢弃，页面回 `bad_payload`。`spaceId` 必须匹配 `^[A-Za-z0-9_-]{1,64}$`（与 jingyu_core 的 `validateId` 一致）。
- 同一个 `spaceId`：`version` 变大才重建别墅；`version` 不变时只更新 `slot`、`label`、`relation`（只移动，不重建）；`version` 变小则忽略这一条。
- `style` 取宿主机 `RoomStyle.wire` 的值：`seaside`、`forest`、`modern`、`cyber`、`chinese_courtyard`，不认识的按 `modern` 处理。`mainColor` 接受 `#RRGGBB` 或 `#RGB`，非法时用该风格的默认色。
- 外景 `layout` 仍只用 `rooms` 数量决定楼层，不绘制家具；进入自己的家时使用下方 `home` 全量室内消息。

### `presence`

`{t, residents:[Resident, ...]}`

- `t`：宿主的单调毫秒计数（例如 Dart 的 `Stopwatch`），同一页面会话内严格递增。如果 `t` 不大于已处理过的最大值，整条丢弃（latest wins）。
- 每条都是全量快照：不在本条里的居民从场景中移除。每条最多 32 个居民，多出的丢弃。宿主手上超过 32 个时，按第 7 节的优先级挑出 32 个再发；宿主不知道镜头位置，跳过“镜头所在别墅”这一级。
- `Resident`：`{residentId, spaceId, x, y, z, motion, updatedAt?, label?, role?}`
  - `x`、`y`、`z`：单位米，是 `spaceId` 对应地块的局部坐标（见第 6 节），必须是有限数。保留空间 `street` 例外：它表示公共街道，坐标直接是全局街区坐标，不经过地块变换或钳制。宿主机 JSON 里的 `position{x,y,z}` 在这里拍平成三个字段。
  - `motion`：`idle`、`walk`、`sit`、`wave`（FR-40，即宿主机 `PresenceMotion.wire`），不认识的按 `idle` 处理。
  - `updatedAt`：ISO-8601 UTC 时间，只用于剔除时排序。
  - `label`：不超过 32 字符。`role`：`self`、`own_ai`、`friend`、`visitor` 或 `other`。
  - `residentId` 必须匹配 `^[A-Za-z0-9_-]{1,64}$`。
- 频率为 2 到 5 Hz，每秒最多 5 条。每个周期的所有居民合并成一条发送。`pause` 期间不发。

### `pause` 和 `resume`

payload 都是 `{}`。
- `pause`：页面停止渲染循环，清空插值缓冲。
- `resume`：页面先画一帧。之后收到的第一条 `presence` 直接落位，不跨越暂停期插值。

### `theme`（可选）

`{mode:"light"或"dark"}`，可以随时切换。

### `focus`（可选）

`{kind:"overview"或"villa"或"resident", id?}`：镜头飞到全景、某栋别墅或某个居民。到位后页面回一条 `camera`。

### `home`（可选）

`{space:Space, residents:[Resident, ...], localDefault:bool, roomId?, doors?:[DoorState, ...], objects?:[ObjectState, ...], safePoint?:{x,z,yaw?,roomId?,cellId?}, layoutVersion?:int, generation?:int, epoch?:int, controlGen?:int, viewerId?, hostSpaceId?, allowedInteractions?}`：把同一个 three.js 场景切到本人住宅的真实室内，而非外景缩放。`space.relation` 为 `self` 时是原有自宅载荷：必须没有访客字段，居民只接受同一空间的 `self` / `own_ai`，最多 8 个。`space.relation` 为 `friend`/`other` 时是**经宿主授权的访客室内载荷**，必须同时给出 `viewerId`（调用者，非目标空间 ID）、`hostSpaceId`（等于 `space.spaceId`）、`allowedInteractions`（访客只允许 `door`、`light`、`seat`，不得含 `item`）、`generation`/`epoch`（及可选 `controlGen`）；居民接受同一空间的 `self`/`own_ai`/`friend`/`visitor`，页面不绘制 `viewerId` 本人。访客载荷只在当前授权会话驻留，退出、拉黑、切号或收到新 `home` 立即清场。`localDefault=true` 表示没有本账号缓存时生成、仅存在内存中的本机默认自宅，不代表已保存或待同步。家具沿用内置生成器坐标：`x/y` 为房间内地面坐标，`z` 为离地高度，`rotation` 为角度；页面用本地几何体绘制，不下载素材。`roomId`/`itemId` 使用宿主布局允许的有界文本：1–64 个 UTF-16 码元、不得含控制字符；不套用街区 ASCII `ID_RE`。没有任何可渲染房间时整条 `home` 被拒绝。1.7 的可选 `doors` 用与 `door-state` 相同的对象在进入/重入时原子恢复门状态。1.9 的可选 `objects`（最多 96 项）、`safePoint`、`layoutVersion`、`generation` 在同一帧原子恢复 W5 对象状态（`ObjectState = {objectId, kind:"light"|"seat"|"item", roomId, revision, state, slotId?, occupiedBySelf?, heldBySelf?, x?, z?, yaw?}`）、角色安全点与对象版本；旧宿主省略时按空对象、默认站立与版本 0 处理，页面不保留重载前的旧座位/持物/动作。`safePoint` 完全由宿主下发，页面不硬编码坐标；本人自宅首选由宿主下发 foyer `(10.5,-6.0)`。`home.epoch` 是页面/Flutter 本地重同步代次（整数），不是宿主进程 `epoch` 字符串；`controlGen` 是页面本地控制代次，用于丢弃迟到回包，宿主连接代次由宿主权威。

### `home-room`（可选）

`{roomId}`：切换到 `home.space.rooms` 中的另一个房间并重建该房间的家具网格。

### `home-exit`（可选）

payload 为 `{}`：退出室内，恢复原有街区、外景和冻结/实时居民状态。

### `home-presence`（可选，1.7）

`{t, residents:[Resident, ...]}`：室内居民的全量增量快照，字段与 `presence` 相同。页面只接受当前 `home.space.spaceId` 的 `self` / `own_ai`，按居民集合与位置更新室内角色；不重建房间、门或镜头。旧页面回 `unknown_type`（非致命），旧宿主不发该消息时页面保留 `home` 的初始居民。

### `player`（可选，1.4）

`{seq, x, z, yaw?, indoor?:true, cellId?}`：宿主对本地玩家的权威位置。默认是街区坐标（米）；1.7 起 `indoor:true` 表示房间局部坐标，`cellId` 是权威当前房间。页面按街道/室内分别丢弃旧 `seq`，小误差平滑并入、误差 ≥0.75 m 直接落位；`seq` 必须是非负整数，`x`/`z` 必须是有限数。宿主不发送 `player` 时，页面保持本地预测位置。

### `vrm-model`（可选，1.5）

`{enabled?, url?, modelId?}`：运行时切换本机 VRM 模型引用，字段与 `hello-ack.config.vrm` 相同（校验失败回 `bad_payload`，当前模型不变）。用于宿主导入/启用/停用本机模型后热切换；页面下一帧重建居民形象（失败仍回退默认模型，再回退 chibi）。不认识的旧页面忽略该消息并回 `unknown_type`（非致命），宿主不应依赖它被处理。

### `object-state`（可选，1.9）

`{layoutVersion, generation, objects:[ObjectState, ...]}`：对象状态的全量权威快照，任何对象变化（灯/座/拿放）、占用释放或恢复后整份下发，最多 96 项。`generation` 非负整数对应宿主空间代次（重启递增），`layoutVersion` 非负整数；页面丢弃更小 generation 或更小 layoutVersion 的整帧，并在同一代内按 `objectId` 丢弃更低 `revision` 的条目（不会因单条旧数据回退其他对象）。`ObjectState` 字段同 `home.objects`（可选 `slotId` 是座位槽，单椅为 `"0"`）；`occupiedBySelf`/`heldBySelf` 只表示接收者本人，不含占用者身份；`state` 按类型取 `on|off`、`available|occupied|held`（可搬座椅被拿起时为 `held`）、`placed|held`。默认的旧宿主不发此消息时页面保留 `home.objects` 的初始状态。

### `interact-state`（可选，1.9）

`{requestId?, commandId, action, objectId, status:"completed"|"rejected", reason?, state?, objectRevision, claimId?, slotId?, generation?, controlGen?, landing?:{roomId,x,z,yaw?}, layoutVersion}`：宿主对一次 `interact` 的终态回执。`requestId` 回显页面请求（可选；页面仅在非空且与当前 pending 一致时应用，旧 requestId 的迟到回执丢弃）；`commandId` 是宿主命令幂等键；`status=rejected` 必须带原因码且不得改变对象状态/角色位置，页面撤销 ghost、角色回正并显示原因；`status=completed` 时才应用 `state`/`landing`：`seat.sit` 的 `landing` 是坐点、`seat.stand` 是站点、`item.place` 是物件落点；`item.pick` 无 `landing`。`slotId` 回显座位槽；可选 `generation` 是宿主对象代次回显，`controlGen` 是页面/Flutter 本地控制代次回显（不是宿主连接代次），页面丢弃比当前对象代次更旧或与当前页面控制代次不一致的回包。`claimId` 是占用的租约标识（活跃交互由 Flutter 每 2s 续租、6s 失效，页面不自行续租或推断占用）。
失败原因与宿主 HTTP 稳定枚举一致：`seat_occupied`→“这个座位刚有人坐下”、`too_far`→“离得太远”、`furniture_collision`/`object_overlap`/`door_zone_blocked`/`out_of_room`/`no_landing`/`room_not_found`→“这里放不下”、`stale_object_revision`/`stale_layout`→“状态已变化，请重试”、`item_held`、`object_in_use`、`not_holding`、`not_seated`、`already_seated`、`wrong_room`、`claim_expired`、`command_reused`、`object_not_found`、`forbidden`、`blocked`、`host_absent`、`host_restart`（宿主重启后旧占用/持物已释放，页面应回到 `home`/`object-state` 的安全点与权威对象）。页面只为 UX 预检落点并显示 ghost；最终占用与落点一律以本回执及 `object-state` 为准。

### `door-state`（可选，1.6）

`{doorId, state:"open"|"closed"|"locked", reason?, revision?:int>=0, pendingClose?:bool}`：宿主对某扇门的权威对象。`open`/`closed` 驱动页面门动画与碰撞；1.9 起 `locked` 是持久权威状态（不再只是拒绝提示），页面把门保持关闭/锁定且不提供本地开门，直到宿主下发解锁后的 `closed`（或 `open`）新 revision；`reason` 可选、≤120 字符。1.7 的 `revision` 是门对象版本，页面按门丢弃更旧版本；`pendingClose:true` 表示门口有人、宿主保持门开并将在清空后自动关闭。页面本地 `door-interact` 先做动画，收到 `door-state` 后以宿主为准；已锁的门不做乐观开门。好友室内门的权限由宿主拜访/邀请判定，页面只表现。

## 6. 坐标

- 单位米，右手系，+y 向上，地面 y = 0。朝向由页面根据插值速度计算，宿主不发朝向。
- 街区坐标（页面内部使用）：街道沿 +x 方向延伸，中心线在 z = 0。车道 |z| ≤ 3.5，人行道 3.5 < |z| ≤ 5。
- 地块局部坐标：每个空间一块 14 m × 14 m 的地块，原点在地块中心的地面上，x 和 z 都在 [-7, 7] 内。+z 从院门指向地块深处，也就是背离街道的方向。
  - 院门在 (0, 0, -7)。
  - 别墅占地块后半部分：x ∈ [-4.5, 4.5]，z ∈ [0.5, 6.5]。正门在 (0, 0, 0.5)，朝 -z。
  - 前院是 z ∈ [-7, 0.5] 的部分，原点位于前院内。
- 地块到街区的变换：列号 c = floor(slot / 2)；slot 为偶数时侧向 s = +1，为奇数时 s = -1。地块原点放在街区坐标 (16c, 0, 12s)，再绕 +y 旋转 θ（s = +1 时 θ = 0，s = -1 时 θ = π），保证局部 +z 总是背离街道：
  - s = +1：X = 16c + x，Z = 12 + z
  - s = -1：X = 16c − x，Z = −12 − z
  - y 不变。按此变换，院门落在 |Z| = 5 处，也就是人行道外沿。
- 保留空间 `street` 使用上述全局街区坐标，专门表示院门、道路与人行道上的居民；它不需要别墅布局，也不计为 unplaced。其它 `spaceId` 不在当前 layout 里时，计为 unplaced，不绘制。别墅空间内超出地块范围的位置会被钳回地块内再绘制。Flutter 数据适配层在发给页面前将各地块局部位置转换为同一个全局 `street` 坐标系，使 `自家门 → 院门 → 街道 → 好友院门` 的空间切换发生在相同几何点，继续由既有插值器平滑绘制。
- 室内 cell 局部坐标：`ObjectState`/`landing`/`safePoint` 的 `x`、`z` 是当前 manifest 房间的地面坐标，`y` 只用于渲染高度；`yaw` 为绕 +y 的朝向，`0` 朝 +z，与 `player.js` 的 `headingOf` 一致。页面不把对象坐标发回宿主，也不把落点候选当权威坐标。

## 7. 插值与性能（FR-36、NFR-04）

- 页面按接收时间为每个居民缓存快照。渲染时刻为 now − delay，其中 delay = 1.5 × 最近几次快照间隔的中位数，并限制在 300 到 750 ms 之间（5 Hz 约 300 ms，2 Hz 约 750 ms）。
- 没有更新的快照时，按最后的速度外推，最多 250 ms，之后原地停住。单步位移超过 8 m 或 `spaceId` 改变时直接瞬移。`motion` 在快照时刻切换。
- 同屏人数不超过 `maxResidents`。超出时按以下优先级保留：`role` 为 `self`，其次 `own_ai`，其次镜头所在别墅里的居民，其次 `updatedAt` 较新的，最后按 `residentId` 字典序。其余的计入 `culled`。
- 按需渲染：镜头静止且没有人移动时不出帧；有动画时不超过 30 fps；像素比按 `quality` 档位（low 1 / mid ≤1.5 / high ≤2），并可在连续帧平均间隔超过约 40 ms 时按 1 → 0.85 → 0.7 → 0.6 逐级降低渲染比例，恢复后再逐级升回。收到 `pause`、`document.hidden` 或上下文丢失时停止渲染循环。
- W6 遥测（1.8）：仅在 `hello-ack.config.statsIntervalMs ≥ 1000` 时启用秒级采样，关闭时释放原始间隔缓冲。统计模块 `web/src/stats.js` 为纯函数：`summarizeIntervalsUs`（最近秩百分位、最慢 1% 均值、`low1Fps`）与 `createWindowMeter`（原始整数微秒间隔的定长环形采样，上限 600）。`stats.window` 每秒给出实际绘制帧数/墙钟时长（30 fps 验收）、提交间隔原始数组与节奏摘要；对照用例：990×33,333 µs + 9×50,000 µs + 1×500,000 µs → `fps=29.455`、`p99Ms=33.333`、`slow1MeanMs=95`、`low1Fps=10.526`。`main.js` 在 `stage.render()` 返回后打戳；自适应关闭时 `trackFrameInterval` 的提前返回与 ≥250 ms 过滤不影响遥测。测量边界（暂停、隐藏、重载、换档、入室）递增 `segment` 并重置间隔基准，跨段间隔不计；`stats.mode` 在窗口无绘制帧时记为 `idle`/`paused`/`hidden`，不进入活动窗口分母。
- 本地玩家（1.4）：页面在首个 `layout` 后生成一个本地玩家（默认在自家前院），用左下轮盘以 2.0 m/s 行走（与宿主行走权威默认速度一致），被别墅占地块推出、限制在街区矩形内；镜头保持当前视角跟随玩家。玩家存在时，页面不再绘制 presence 中 `role` 为 `self` 的居民（计入 `culled`）。右下「互动」键对 2.2 m 内最近的别墅正门或 2 m 内的居民发送 `tap`，含义仍由宿主决定。
- VRM 居民（1.5）：有可用 VRM 时，`self`、`own_ai`、好友、访客和他人居民都用 VRM 实例替换 chibi（同屏上限仍为 `maxResidents`）。随包默认模型只解析一次，其余实例共享几何/材质/纹理；远端角色关 MToon 描边与实时阴影、不做 springbone 模拟、离屏时完全暂停姿态与骨架更新；`self`/`own_ai` 的 springbone 跟随页面上限 30 fps，远端最多 15 Hz。`idle`/`sit` 是静止姿态（没有新数据时不出帧），`walk`/`wave` 才持续出帧，仍不超过 30 fps。VRM 解析失败、模型引用非法或 `vrm.enabled=false` 时回退现有 chibi，不阻塞场景。
- 室内与门（1.6）：进入自家室内后按房间 cell 加载（当前 cell + 门相连的邻居），其余 cell 不建几何；玩家用轮盘在室内行走，被墙/家具/关闭的门推出碰撞体，穿过敞开门洞触发 `room-change` 并切换 cell。门有 `doorId`、开/关缓动动画（约 0.6 s）与碰撞；自家门可本地开关并发 `door-interact`，好友门权限由宿主 `door-state` 决定。室内同样遵守 30 fps 上限与按需渲染（门动画/玩家移动才出帧）。
- W5 对象与固定动作（1.9）：`ObjectState.x/z/yaw`、`interact-state.landing` 与 `home.safePoint` 都是当前房间 cell 的局部地面坐标，`yaw` 沿用本页朝向约定（`0` 朝 `+z`），页面不自行换算成街区坐标。`light.toggle` 用灯罩 emissive 与按画质档受限的局部点光（low/mid/high 强度递减，不新增后处理）；`seat.sit`/`seat.stand` 沿用现成程序化 sit；`item.pick`/`item.place` 用 reach/carry/release 程序化姿态；没有 VRMA/animation clip 时不伪造动画资源。轻触选中对象后由 `#interact` 发起动作（开灯/关灯、坐下、起身、拿起、放下），持物时轻触地面生成落点 ghost（本地预检仅 UX）并立即请求 `item.place`。座位、持物与物件位置只随宿主 `completed` 回执/全量 `object-state` 变化；拒绝时 ghost 取消、物件留在上一权威位置、角色回正。落点/物件只允许同房间平移，持物不跨门。

## 8. 示例

以下 id 均为合成数据。

```json
{"v":1,"type":"hello","ts":1764057600000,"payload":{"v":"1.9","caps":["tap","camera","stats","focus","theme","home","vrm","interior","interact"],"limits":{"maxSpaces":12,"maxResidents":8,"maxResidentsPerMessage":32},"renderer":{"three":"r160","vrm":"3.4.3","webgl":2}}}
{"v":1,"type":"hello-ack","ts":1764057600050,"payload":{"v":"1.9","config":{"theme":"light","quality":"high","maxResidents":8,"statsIntervalMs":0,"adaptiveResolution":false,"walk":false,"interactions":true,"vrm":{"enabled":true}}}}
{"v":1,"type":"stats","ts":1764057601050,"payload":{"fps":29.9,"frameMs":3.2,"calls":71,"mode":"running","residents":{"shown":7,"culled":3,"unplaced":1},"pixelRatio":2,"renderScale":1,"heapUsedMb":48.2,"window":{"frames":30,"durationMs":1000,"windowSeq":1,"segment":1,"dropped":0,"intervalsUs":[33400,33100,34200],"intervalCount":3,"fps":29.79,"p50Ms":33.4,"p95Ms":34.2,"p99Ms":34.2,"worstMs":34.2,"meanMs":33.567,"slow1MeanMs":34.2,"low1Fps":null,"low1Unavailable":"sample_below_100","elapsedMs":1000,"renderedFrames":30,"cpuStepMeanMs":3.2,"cpuStepPeakMs":5.1,"callsMean":71,"callsPeak":74,"triangles":4210,"geometries":18,"textures":9,"programs":6},"profile":{"quality":"high","profileVersion":1,"adaptiveResolution":false,"pixelRatio":2,"renderScale":1,"bufferWidth":780,"bufferHeight":1688,"antialias":true,"shadowMapSize":2048,"pageEpochMs":0},"assets":{"mode":"none","shellReady":false,"currentCellReady":false,"loadedCells":0,"doorLeaves":0,"loadedVrm":false,"visibleActors":7,"vrmInstances":0},"milestones":{"pageReadyMs":1022},"actions":{"submitted":0,"applied":0,"failed":0,"pending":0,"samples":[]}}}
{"v":1,"type":"layout","ts":1764057600060,"payload":{"spaces":[{"spaceId":"demo-home-1","version":3,"style":"seaside","mainColor":"#4F8FBF","rooms":[],"slot":0,"label":"我的别墅","relation":"self"}]}}
{"v":1,"type":"presence","id":"p-42","ts":1764057600300,"payload":{"t":125000,"residents":[{"residentId":"demo-resident-1","spaceId":"demo-home-1","x":-1.5,"y":0,"z":-3,"motion":"walk","updatedAt":"2026-11-25T08:00:00Z","role":"self"}]}}
{"v":1,"type":"vrm","ts":1764057600350,"payload":{"state":"ready","source":"default","modelId":null,"instances":8}}
{"v":1,"type":"enter-home","ts":1764057600400,"payload":{"spaceId":"demo-home-1","doorId":"entry"}}
{"v":1,"type":"door-interact","ts":1764057600450,"payload":{"doorId":"ldk_corridor","open":true}}
{"v":1,"type":"door-state","ts":1764057600500,"payload":{"doorId":"ldk_corridor","state":"open"}}
{"v":1,"type":"room-change","ts":1764057600550,"payload":{"roomId":"corridor"}}
{"v":1,"type":"interact","ts":1764057600600,"payload":{"requestId":"r-1","action":"seat.sit","objectId":"furn:LivingArmchair","expectedObjectRevision":2,"layoutVersion":1}}
{"v":1,"type":"interact-state","ts":1764057600650,"payload":{"requestId":"r-1","commandId":"c-1","action":"seat.sit","objectId":"furn:LivingArmchair","status":"completed","state":"occupied","objectRevision":3,"claimId":"claim-1","landing":{"roomId":"ldk","x":0.9,"z":-5.7,"yaw":0.3},"layoutVersion":1}}
{"v":1,"type":"object-state","ts":1764057600700,"payload":{"layoutVersion":1,"generation":7,"objects":[{"objectId":"light:ldk:ceiling","kind":"light","roomId":"ldk","revision":1,"state":"on"},{"objectId":"furn:LivingArmchair","kind":"seat","roomId":"ldk","revision":3,"state":"occupied","occupiedBySelf":true,"x":0.9,"z":-5.7,"yaw":0.3},{"objectId":"furn:PlantLivingNE","kind":"item","roomId":"ldk","revision":1,"state":"placed","x":2,"z":-7.2}]}}
{"v":1,"type":"tap","ts":1764057601000,"payload":{"kind":"villa","id":"demo-home-1"}}
{"v":1,"type":"error","ts":1764057601200,"payload":{"code":"bad_payload","message":"presence.residents[3].x is not a finite number","fatal":false,"ref":"p-42"}}
```

## 9. 变更记录

- 1.0（2026-11-25）：首版。
- 1.1（2026-12-01）：新增向后兼容的 `home`、`home-room`、`home-exit`，支持本机自己的家的真实室内与家具渲染。
- 1.2（2026-12-06）：保留 `street` 为全局公共街道坐标空间；页面无需对应别墅布局即可放置其中的居民。既有 villa-local 消息与插值规则不变。
- 1.3（2026-12-10）：`hello-ack.config.quality` 增加 `"mid"`（像素比上限 1.5）；新增 `hello-ack.config.adaptiveResolution`（默认 true，可关闭自适应渲染比例）；`stats` 增加可选 `pixelRatio` 与 `renderScale`；名牌纹理按设备像素比以 2–3 倍分辨率绘制并在 WebGL2 下启用 mipmap。均为向后兼容的可选项，旧宿主/旧客户端忽略未知字段。
- 1.4（2026-12-10）：新增本地玩家与轮盘走动——页面发送可选 `input`（≤5Hz）、接受可选 `player` 校正，`hello-ack.config.walk` 控制是否上报；页面存在本地玩家时不再绘制 presence 中的 `self` 居民。均为向后兼容的可选项，旧宿主不发 `walk` 时页面只在本地移动。
- 1.5（2026-12-10）：居民形象升级为 VRM（方案 v2.1 §9）——`hello.caps` 增加 `vrm`、`hello.renderer` 增加 `vrm` 版本；`hello-ack.config.vrm` 与新增可选消息 `vrm-model` 允许宿主下发**同源本机模型引用**（桥上仍不传模型字节）；页面新增可选 `vrm` 状态消息与 `stats.vrm` 字段。VRM 不可用时回退现有 chibi。旧宿主不认识的字段/消息被忽略（旧页面回 `unknown_type` 非致命），旧页面不认识的字段被忽略；主版本保持 1。
- 1.6（2026-12-11）：室内可进入与门实体（方案 v2.1 §4）——`hello.caps` 增加 `interior`；新增可选页面消息 `enter-home`、`door-interact`、`room-change` 与可选宿主消息 `door-state`。室内按房间 cell 加载，门有 doorId/开合动画/碰撞，穿门触发切房；权限仍由宿主判定。均为向后兼容可选项，旧端忽略未知字段/消息；主版本保持 1。
- 1.7（2026-12-18）：R3/W3 宿主权威室内与门对象版本——`input`/`player` 增加可选 `indoor`、`cellId`；`door-state` 增加可选 `revision`、`pendingClose`；`home` 增加可选 `doors`；新增可选宿主消息 `home-presence`。均为向后兼容字段/消息，旧端忽略未知内容；主版本保持 1。
- 1.8（2026-12-20）：R3/W6 画质、资源与性能——`stats` 增加可选 `window`（实际绘制帧数/墙钟时长、原始提交间隔微秒、节奏摘要、CPU/draw call/资源计数）、`profile`、`assets`、`milestones`、`actions`、`heapUsedMb`；明确画质档表（low/mid/high 的像素比与阴影贴图，抗锯齿/真实 GLB/同屏人数一致）与 App 显式握手策略（两入口 `adaptiveResolution:false`，测量模式 `statsIntervalMs:1000`，默认 high）。页面 `PROTOCOL_VERSION` 升为 1.8；均为向后兼容可选项，旧端忽略未知字段，主版本保持 1。
- 1.9（2026-12-20）：R3/W5 固定动作与对象权威——`hello.caps` 增加 `interact`，`hello-ack.config.interactions` 显式启用；新增页面消息 `interact`（`requestId, action, objectId, target?, expectedObjectRevision?, layoutVersion?, slotId?, generation?, controlGen?`），新增宿主消息 `interact-state` 与全量 `object-state`；`home` 增加可选 `objects`、`safePoint`、`layoutVersion`、`generation`、`epoch`/`controlGen` 及经授权访客的 `viewerId`/`hostSpaceId`/`allowedInteractions` 并原子恢复；`door-state.locked` 升级为权威持久锁门状态；`stats.actions` 增加 `interact` kind。动作只有宿主 `completed` 才落座/移动物件，`rejected` 回正并显示原因；`pause`/断线清空 pending 与本地座位/持物预测，重载不保留旧动作；本人安全点由宿主下发（默认 foyer `(10.5,-6.0)`），页面不硬编码。可搬座椅拿起时线值为 `kind:"seat", state:"held"`（带 `heldBySelf`），放下回 `state:"available"`；`home.epoch` 是页面/Flutter 本地重同步代次（整数），不是宿主进程 `epoch` 字符串，`controlGen` 是页面本地控制代次，宿主连接代次由宿主权威。均为向后兼容扩展（旧端忽略未知字段/消息，旧宿主未声明 `interactions` 时页面禁用动作，访客载荷必须显式授权且不含 `item`），主版本保持 1；同时修正 1.7 起 `hello-ack` 示例中 `v:"1.7"` 的笔误为当前版本。
