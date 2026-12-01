# 06 · Android WebView 页面插件运行说明（B1）

> 适用版本：插件 API v1、bundle 方案 v3、Android 外壳。  
> 状态：页面级 WebView 插件已接入；B2 的六个宿主 slot、配置表单和本地 SDK 见 [07-plugin-sdk-and-slots.md](07-plugin-sdk-and-slots.md)。Dart 运行行、Agent 扩展、Windows WebView2 尚未接入。差距和后续批次见 [05-dsh-parity.md](05-dsh-parity.md)。

## 1. 能做什么

一个 bundle 可以声明一行 `runtime: webview` 插件，并提供一个 HTML 入口。用户安装、启用后，在插件详情页点“运行页面插件”，应用会：

1. 从本机 `<appData>/plugins/packages/<sha256>.jingyu-plugin` 读取包字节；
2. 重新执行与安装相同的包校验和运行期校验（API 版本、平台、入口、依赖）；
3. 把包内文件解到 `<appData>/plugins/runtime/<sha256>/`；
4. 在 Android 私有 WebView 中加载该入口，不访问宿主 PC、不依赖在线会话。

页面能通过 JSON-RPC 桥使用当前开放的最小宿主能力：

| 方法 | scope | 说明 |
|---|---|---|
| `host.getInfo` | `host` | 返回 bundleId、pluginId、platform 和插件桥协议版本 |
| `host.log` | `host` | 写一条页面诊断日志（不记录参数正文到磁盘） |
| `ui.setTitle` | `ui.chrome` | 修改插件页标题 |
| `ui.close` | `ui.chrome` | 关闭插件页 |
| `ui.toast` | `ui.chrome` | 显示宿主轻提示 |
| `storage.get/set/remove/keys` | `storage` | 页面会话内的插件私有字符串键值；当前不跨页面持久化 |

其余方法即使 manifest 声明了 scope，也会明确返回“不支持”，不会假装成功。`ui.registerSlot` 属于后续宿主 UI 批次。

## 2. 包结构

```text
page-hello/
  plugin.json
  index.html
  main.js
  assets/              # 可选，随包分发
```

`plugin.json`：

```json
{
  "id": "jingyu.sample.page_hello",
  "name": "页面示例",
  "version": "1.0.0",
  "apiVersion": 1,
  "type": "bundle",
  "platforms": ["android"],
  "plugins": [
    {
      "id": "jingyu.sample.page_hello.main",
      "runtime": "webview",
      "entry": "index.html",
      "slots": ["page.plugin"],
      "permissions": ["host", "ui.chrome"],
      "network": "deny"
    }
  ]
}
```

把目录打成 zip，并将扩展名改为 `.jingyu-plugin`；在插件中心通过“从文件安装”选择并确认权限。

## 3. 页面桥

原生侧在页面文档创建时注入全局对象 `JingyuPluginBridge`。页面用 JSON-RPC 2.0 发请求：

```html
<!doctype html>
<html lang="zh">
  <body>
    <h1>页面示例</h1>
    <button id="rename">改标题</button>
    <script src="main.js"></script>
  </body>
</html>
```

```js
const bridge = window.JingyuPluginBridge;
let nextId = 1;
const pending = new Map();

bridge.addEventListener('message', (event) => {
  const message = JSON.parse(event.data);
  const resolve = pending.get(message.id);
  if (resolve) {
    pending.delete(message.id);
    resolve(message);
  }
});

function request(method, params = {}) {
  const id = nextId++;
  return new Promise((resolve) => {
    pending.set(id, resolve);
    bridge.postMessage(JSON.stringify({ jsonrpc: '2.0', id, method, params }));
  });
}

document.getElementById('rename').addEventListener('click', () => {
  request('ui.setTitle', { title: '页面已连接宿主' });
  request('ui.toast', { message: '桥调用成功' });
});

request('host.getInfo').then((response) => {
  document.body.dataset.plugin = response.result.pluginId;
});
```

宿主启动后还会发送 `host.ready` 通知。页面可在收到后初始化；不需要等待它完成请求的发送。

## 4. 安全边界

- **私有 origin**：每个 bundle 映射到唯一 `https://<24 位哈希>.plugin.jingyu.invalid`；只由 `WebViewAssetLoader` 从该包的暂存目录应答，不发起 DNS/外网访问。
- **固定 CSP**：沿用 `pluginSandboxCsp`；`connect-src 'none'`，不能直接 `fetch`/WebSocket；外链导航、下载、新窗口、地理位置、文件选择、文件/内容访问均关闭。
- **私有资源服务**：HTML/JS/CSS/JSON 以 `Content-Type: ...; charset=utf-8` 和 `Content-Security-Policy` 头返回；页面仍应在 `<head>` 写明 `<meta charset="utf-8">`，避免旧 WebView 对脚本文本编码的歧义。
- **包校验**：只有通过 zip 条目/体积/压缩比/路径/清单/入口检查的包才会被暂存；暂存再次检查路径不越界。
- **桥限制**：沿用既有沙箱会话的消息大小、JSON 深度、方法白名单、scope、限流、并发和超时。
- **会话存储**：`storage` 当前只在页面会话内有效（重启/重新打开后清空）；跨启动持久化在后续批次补齐。
- **未覆盖**：WebView 内核 0day、恶意但语法合法的页面内容、真实发布者身份（仍只有 sha256 完整性）。启用插件不代表信任其代码。

## 5. 开发与验证

```powershell
# 在 apps/client_flutter 下
flutter analyze --no-pub
flutter test --no-pub test/plugin_runtime_staging_test.dart `
  test/plugin_runtime_controller_test.dart `
  test/plugin_page_gateway_test.dart `
  test/plugin_page_screen_test.dart

# Android 模拟器/真机，无音频启动
flutter test --no-pub integration_test/plugin_page_android_test.dart -d <device>
```

端到端测试会安装一个真实 bundle，打开页面，让页面通过桥调用 `ui.setTitle`，并断言 Flutter AppBar 显示该标题。测试和运行页不得播放声音，也不得输出聊天正文或密钥。

## 6. 当前限制

- 仅 Android，且只运行 WebView 页面；`runtime: dart` 仍只有声明级校验。
- B2 已加入六个宿主 slot 锚点、owner 清理和受限注册参数；slot 内容由受限 WebView 或宿主组件渲染，详见 [07-plugin-sdk-and-slots.md](07-plugin-sdk-and-slots.md)。
- B2 配置 schema 会在加载与保存时校验，详情页可生成配置表单；SDK 的 `settings.read/write` 走同一持久化边界。
- 没有插件签名、动态生成、HMR、远程市场、MCP。
- 页面 storage 不持久化。

后续路线和验收口径见 [05-dsh-parity.md](05-dsh-parity.md)。