# 07 · B2 宿主槽位、配置表单与 WebView SDK

> 基线：B1 合并提交 `9f93df0cebc561f33fb148adb1ec140b4dc6a243`。B2 沿用 Android 私有 WebView、既有包校验、权限审批与 JSON-RPC 沙箱，不开放任意 DOM / Flutter 对象替换。

## 1. 宿主槽位渲染

B2 的宿主 UI 扩展统一走 bundle / WebView 运行模型。旧编译期 `ClientPlugin` / `PluginHost` 保持源码兼容，但不是第二套动态 UI 注册路径；新宿主槽位只由本文件的 bundle 注册表提供。`page.plugin` 继续使用插件详情页的“运行页面插件”入口。

| slot | 宿主锚点 | 内容 / 上限 | 风险 |
|---|---|---|---|
| `conversation.composer.actions` | 聊天输入条动作区 | 宿主按钮或打开受限 WebView；6 | embed |
| `conversation.composer.dock` | 输入条下方 | 280dp 高的受限 WebView；3 | embed |
| `settings.section` | 设置 → 插件分区 | 宿主 ListTile 或打开受限 WebView；12 | embed |
| `shell.sidebar.entry` | 宽屏导航板 | 宿主 ListTile；8 | embed |
| `shell.overlay` | 内容区浮动面板 | 受限 WebView；1 | overlay |
| `page.plugin` | 插件详情运行入口 | 独立受限 WebView 页面；16 | embed |

`conversation.message.card.<type>` 已接入 host-only 文本卡片（见 [11-plugin-production.md](11-plugin-production.md)）：仅 canonical 消息的精确 `cardType`、受限 `title` / `text` 与既有 owner 会话清理；不包含 WebView 正文桥、发送卡片或持久化。

### 注册参数

`ui.registerSlot` 仅接受：

- `slot`：必须在上表或动态消息卡片目录中，且已写入该插件行的 manifest `slots`；
- `handle`：owner 内唯一，匹配 `[a-z][a-z0-9_-]{0,63}`；
- `kind`：`webview`（默认）或 `host`。`host` 只由宿主渲染受限组件，不允许携带 `entry` 或可执行对象；
- `entry`：WebView 必需，必须是已加载包内的安全相对路径；
- `title`、`props`、`order`：有界 JSON 元数据；`props` ≤16 KiB、嵌套 ≤8；
- `replace`：B2 一律拒绝替换宿主 UI。

重复 handle、未授予 `ui.slot`、超过 cardinality、未声明 slot、不安全路径均失败。`ui.unregisterSlot` 只能移除同 owner 的 handle；沙箱停止、页面关闭、插件停用/卸载和控制器销毁均清理注册。渲染由 `PluginSlotView` 在宿主锚点完成，插件拿不到宿主 widget 树。

## 2. 配置 schema 与自动表单

`loadPluginBundle` 不再只检查 `type` 是字符串：schema 会在安装/更新/预览/启动前经过同一个有界子集解析器。详情页出现“插件配置”，生成原生表单；`PluginManager.setConfig` 再校验并沿用现有 `state.json` 原子保存，更新保留配置、卸载删除配置。

支持：

- 顶层 `type: object`、`properties`、`required`；字段最多 64；
- 字段类型 `string` / `boolean` / `integer` / `number` / `array` / 自由 JSON `object`；
- `title`、`description`、`default`、`enum`；
- 数字 `minimum/maximum`，字符串 `minLength/maxLength`，数组 `items/minItems/maxItems`；
- 字符串 / 数字 / 布尔等标量的 `[type, "null"]`；数组 enum 由多选 chip 渲染，其它数组按每行一个字符串编辑；object 以 JSON 文本编辑。

不支持 `$ref`、`oneOf/allOf`、正则 pattern、远程 schema、嵌套 object properties、任意扩展关键字；遇到未知关键字或不合法默认值在安装边界拒绝，而不是静默忽略。多行 bundle 的配置合并到既有 bundle 级 config，字段名跨行必须唯一。配置值路径使用 `/field` 或 `/array/0`，表单字段和错误提示关联。

## 3. WebView 插件 SDK

源文件与类型位于 [`sdk/`](sdk/)，零外部依赖、无网络请求。提供：

- `request` / `notify` / `subscribe` / `dispose`；
- `host.getInfo/log`；`ui.setTitle/close/toast/registerSlot/unregisterSlot`；
- `document.save/present`；`storage.get/set/remove/keys`；`settings.read/write`；`events.on/off` 的显式失败语义。

`document.save` 与 `document.present` 只接受有界 `PluginDocumentPayload`：三种 OOXML MIME、匹配扩展名、1..40 KiB 原始字节和受控文本预览。旧宿主对未实现方法显式失败，不会假装保存或预览成功。

请求错误以 `PluginBridgeError(code, message, data)` 拒绝 Promise。桥错误码仍为：`-32700` parse、`-32600` invalid request、`-32601` method not found、`-32602` invalid params、`-32603` internal error、`-32001` permission denied、`-32002` message too large、`-32003` rate limited、`-32004` timeout、`-32005` sandbox unavailable。

完整示例 [`samples/slot-settings/`](samples/slot-settings/) 同时演示 SDK、设置槽位和配置读取。

## 4. 发布前检查与本地打包

在 `packages/jingyu_plugin_runtime` 下：

```powershell
dart bin/plugin_sdk.dart check <插件目录> android
dart bin/plugin_sdk.dart pack <插件目录> <输出.jingyu-plugin> android
```

检查会真实构造确定性 zip，并执行包安全、manifest、API/平台、入口文件、slot 可渲染性、config schema 与跨行字段冲突检查。`pack` 只在检查通过后写文件，默认不覆盖既有输出；不使用网络、账号或付费服务。

## 5. 验证与边界

- `jingyu_plugin_runtime`：schema、slot registry、owner 清理、CLI 实际 check/pack 及全量 Dart 测试。
- `apps/client_flutter`：生成表单的正反校验与恢复、详情入口、slot 宿主锚点、网关注册/注销与配置读写。
- SDK：Node 行为测试覆盖请求成功/错误、通知、订阅取消、slot 包装和超时/关闭。
- UI Before/After 使用同一 fixture、视口、主题的真实 Flutter widget 捕获；证据见 `apps/client_flutter/evidence/plugin-b2/`。

仍未实现：跨启动 storage、远程安装源、HMR、动态生成、Agent/Host 深层扩展、MCP 与签名。平台运行范围仅 Android；表单和 SDK 的自动化测试不等同于真机端到端验收。
