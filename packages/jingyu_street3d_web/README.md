# jingyu_street3d_web

鲸言鲸语「世界」页的 3D 街区网页。页面运行在 Android WebView 里，用 three.js 0.160.0 画一条双车道街道：两侧共 12 块地，宿主发来的每个空间占一块地、建一栋别墅（5 种风格）；居民默认用 three-vrm 3.4.3 渲染为 VRM 形象（随包默认模型，宿主可选下发本机模型引用），VRM 不可用时回退 Q 版小人；自家室内可按房间 cell 加载（真实 Blender 导出 GLB，加载失败回退程序化几何），门有 `doorId`、开合动画与碰撞；最多同时显示 8 个居民；点别墅/居民/门会通知宿主。页面只负责渲染和点击，布局、居民位置与门权限都由宿主提供。

这是纯资源包，没有 Dart 代码，`pubspec.yaml` 打包 `web/`、`web/vendor/`、`web/src/`、`web/assets/`（含 `vrm/`、`interior/` 与子目录）和 `LICENSE-feiyu-room-template.txt`。页面不加载任何外部资源：three.js 与 three-vrm 在 `web/vendor/` 里，默认 VRM 在 `web/assets/vrm/` 里，室内 GLB 在 `web/assets/interior/cells/` 里（约 17 MB），文字只用系统字体，页面的 CSP 也不允许外部 origin。

| 路径 | 内容 |
|---|---|
| [PROTOCOL.md](PROTOCOL.md) | 宿主和页面之间的桥接协议（v1.8；含 W6 画质档表与 1 Hz 遥测字段） |
| `web/index.html`、`web/src/` | 页面入口和各模块（`vrm*.js` 是 VRM 居民，`interior.js`/`interior-build.js` 是室内 cell、门与碰撞） |
| `web/vendor/` | three.js r160 与 three-vrm 3.4.3 的原样副本 |
| `web/assets/vrm/` | 随包默认 VRM（`default.glb`，Seed-san by VirtualCast, Inc.，VRM Public License 1.0，见 CREDITS.md） |
| `web/assets/interior/` | 室内 manifest 与真实 GLB cells（`cells/`，Poly Haven CC0 素材，Blender headless 减面/降纹理） |
| `scripts/` | 本地静态服务 `serve.mjs`、冒烟截图 `smoke.mjs`、VRM 检查 `vrm-check.mjs`、室内取证 `interior-check.mjs`、W6 画质/性能采样 `w6-perf-check.mjs`、资产构建/校验 `build-interior-glb.py`、`build-interior-manifest.mjs`、`verify-interior-assets.mjs` |
| `test_node/` | node:test 测试 |
| [CREDITS.md](CREDITS.md) | 代码来源、`web/vendor/` 与室内资产的哈希和许可证 |

## Android 宿主怎么加载

- 宿主用 `WebViewAssetLoader` 从 origin `https://appassets.androidplatform.net` 加载 `web/index.html`，因为页面用的是 ES 模块，不能从 `file://` 加载。页面文件随 Flutter 打包在 flutter_assets 的 `packages/jingyu_street3d_web/` 下；比如 `AssetsPathHandler` 挂在 `/assets/` 时，地址是 `https://appassets.androidplatform.net/assets/flutter_assets/packages/jingyu_street3d_web/web/index.html`。
- 宿主用 `WebViewCompat.addWebMessageListener` 注入名为 `Street3DBridge` 的 JS 对象，`allowedOriginRules` 只放上面这个 origin。页面用 `Street3DBridge.postMessage(json)` 发消息；宿主用回调里拿到的 `JavaScriptReplyProxy.postMessage(json)` 回消息，页面从 `Street3DBridge.onmessage` 收到。
- 握手、消息类型、上限和错误码见 [PROTOCOL.md](PROTOCOL.md)。

## 本地预览

```sh
node scripts/serve.mjs    # 或 npm run serve；端口默认 8765，可用参数或 PORT 环境变量修改
```

然后在浏览器打开 <http://127.0.0.1:8765/web/index.html?demo=1>。普通浏览器里没有 `Street3DBridge`，`?demo=1` 让页面改用内置的 demo 宿主（`web/src/demo-host.js`），街区和居民都是合成数据；不带 `?demo=1` 时页面停在“等待宿主”提示。不能直接双击打开 HTML 文件，因为 ES 模块不能从 `file://` 加载。

demo 参数：`&focus=<spaceId>` 飞到一栋别墅，`&focus=resident:<residentId>` 飞到某个居民（VRM 近景用），`&quality=low|mid|high`、`&adaptive=0`、`&theme=` 控制画质与主题，`&stats=1000` 让 demo 宿主在 `hello-ack` 请求 1 Hz 遥测窗口（W6 取证用；默认 0），`&vrm=0` 关闭 VRM 以对比 chibi，`&vrm=<同源路径>` 模拟宿主下发本机模型引用，`&cell=<roomId>` 指定室内起始 cell（demo/取证用），`&assets=0` 强制程序化室内回退（真实 GLB 对照与回归用）。`&street=1`、`&home=1` 含义不变。

W6 画质与性能采样（同机同画质 Before/After；只读 CDP 探针，不改页面代码；`--pkg` 可指向基线或改动后的包目录）：

```sh
node scripts/w6-perf-check.mjs --pkg=. --out=<证据目录> --prefix=after \
  --scenario=street|home|home-walk|static-entry --quality=high --adaptive=0 --stats=1000 \
  --gpu=swiftshader|d3d11 --warmup=8000 --sample=30000 [--delay-cell=foyer --delay-ms=1500]
```

输出 `<prefix>-<scenario>-<quality>.json`（实际绘制帧数/活跃窗、渲染 FPS 与 P50/P95/P99、1% low、首帧、JS 堆峰值、长任务、页面 v1.8 `window` 原值、`profile`/`assets`/`milestones`/`actions`、GLB 请求计数、错误）和 ready/end/static 截图。`--gpu=swiftshader` 标记 `edge-swiftshader`，`--gpu=d3d11` 标记 `edge-hardware`；两者都不是 Android 真机。

## 冒烟截图

```sh
node scripts/smoke.mjs <输出.png> [宽=1080] [高=2400]
```

脚本在 127.0.0.1 的随机端口起服务，用无头 Microsoft Edge（SwiftShader 软件渲染）打开 `web/index.html?demo=1` 并截图；不给输出路径时写到当前目录的 `smoke.png`。退出码只跟随浏览器（0 为成功），脚本不检查截图内容。环境变量：`EDGE` 浏览器路径（默认 `C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe`，也可以换成别的 Chromium），`BUDGET_MS` 虚拟时间预算（默认 6000），`TIMEOUT_MS` 超时（默认 90000），`SCALE` 设备像素比（默认 1），`STREET3D_QUERY` 追加的查询串（例如 `&focus=demo-home-1` 让镜头飞到一栋别墅）。脚本会在输出文件旁建 `edge-profile/` 目录，所以输出路径最好放在包外。

VRM 专项检查（等待页面 VRM 加载完成，输出结构化状态/控制台错误，可截图；VRM 未就绪或一个 VRM 居民都没有时退出码非 0）：

```sh
node scripts/vrm-check.mjs --query="&focus=resident:demo-resident-1&quality=high&adaptive=0" --out=<输出.png> [--walk=1] [--json=<报告.json>]
```

## 测试

```sh
node --test test_node/    # 或 npm test
```

测试用 `node:test` 和 `node:assert` 写成，只用 Node 自带的模块，不用安装依赖。测试覆盖不依赖 DOM 的 protocol.js、bridge.js、lots.js、interp.js、quality.js、demo-host.js、vrm-model.js 和 vrm-motion.js，并对照 PROTOCOL.md 检查信封和错误码、`hello-ack` 之前的排队、地块上限、插值、VRM 模型引用/回退链/姿态，以及随包 `default.glb`（Seed-san）的 GLB 容器合法性、必需人形骨骼与再分发许可字段。在 Node 22 上，`node --test test_node/` 会把这个目录当作一个入口文件来运行，所以由 `test_node/index.js` 导入全部 `*.test.mjs`；单个文件也可以单独运行，比如 `node --test test_node/bridge.test.mjs`。

## 来源与许可证

见 [CREDITS.md](CREDITS.md)。three.js 是 MIT 许可（`web/vendor/LICENSE-three.txt`），three-vrm 是 MIT 许可（`web/vendor/vrm/LICENSE-three-vrm.txt`）。角色、相机取景、实例化批处理、渲染器和灯光的部分代码改编自 feiyu 房间模板，也是 MIT 许可（`LICENSE-feiyu-room-template.txt`）。随包默认 VRM 是 **Seed-san model by VirtualCast, Inc.**，[VRM Public License 1.0](https://vrm.dev/en/licenses/1.0/index)（文件内 `allowRedistribution=true`、`avatarPermission=everyone`、`creditNotation=required`），页面左下角保留署名；VRM 动画为程序化姿态，没有引入 VRMA 片段，因此没有额外的动画资产许可。
