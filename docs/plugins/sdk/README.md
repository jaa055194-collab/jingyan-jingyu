# `@jingyu/plugin-sdk` 本地源文件（v1）

这是随仓库分发、可复制进插件包的零依赖 SDK；当前不发布到 npm，也不访问 registry。

- `jingyu_plugin_sdk.js`：浏览器全局 `window.JingyuPluginSdk`，同时提供 CommonJS 导出以便本地测试。
- `jingyu_plugin_sdk.d.ts`：TypeScript 声明。
- `jingyu_plugin_sdk.test.cjs`：Node 内置 test runner 的行为测试。

```html
<script src="sdk/jingyu_plugin_sdk.js"></script>
<script src="main.js"></script>
```

```js
const sdk = window.JingyuPluginSdk.createPluginSdk();
const info = await sdk.host.getInfo();
sdk.notify('host.log', { message: 'started' });
const offReady = sdk.subscribe('host.ready', (params) => { /* host notification */ });
```

## API 约定

- `request(method, params)` 返回 `Promise<result>`；JSON-RPC `error` 转成带 `code/data` 的 `PluginBridgeError`，不会把错误响应当成成功。
- `notify(method, params)` 发送无 `id` 通知。`host.log` 不记录参数正文到宿主磁盘。
- `subscribe(method, handler)` 监听宿主通知并返回取消函数。`host.ready` 可直接使用；其它远程事件仍需对应宿主事件源，`events.on` 不会伪造订阅成功。
- `ui.registerSlot(...)` 返回注册描述和 `unregister()`；页面关闭时宿主仍会兜底清理 owner 的全部注册。
- `settings.read/write` 只访问本 bundle 配置；写入仍经 `PluginManager` schema 校验与原子持久化。
- `storage` 沿用 B1 页面会话存储，当前不跨启动持久化。
- `dispose()` 取消本地监听并拒绝所有未完成请求。

完整契约与限制见 [07-plugin-sdk-and-slots.md](../07-plugin-sdk-and-slots.md)。示例见 [slot-settings](../samples/slot-settings/)。
