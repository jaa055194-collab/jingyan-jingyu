# 11 · 客户端生产装配、动态消息卡片、签名与远程索引

## 范围

本批把既有 B3b/B5 运行时接入现有 Flutter 插件控制器和插件中心，并补齐动态 `conversation.message.card.<type>` 的 host 渲染。未修改 Android 全离线工单正在修改的 `runtime.dart`、`shell_app.dart` 或其关联文件。

- `PluginProductionService` 组合真实 `PluginInstaller`、`PluginSignatureVerifier`、`PluginMarketIndex` 与 IO 适配器；本地导入、私有市场和远程索引都经过 inspect → 显式批准 → apply。
- `PluginOperationLock` 串行化安装、更新、配置、启停、卸载、私有市场写入和页面准备；控制器在构造时把同一把锁交给页面运行控制器。
- 远程索引默认关闭，配置和信任设置只保留在本次会话。用户明确输入 HTTP(S) 索引并点击“启用并连接”后才可请求。禁用会取消并使旧读取失效；每次远程检查把同一取消令牌传给下载和安装，停用或重新配置后，旧准备对象即使直接调用 apply 也不能提交。
- 页面启动、slot 注册与页面会话使用安装时持久授权与清单声明的交集，不能因重新读取包清单而扩大权限。
- 索引的 `signature` 是 detached envelope，仅作为不可信验签输入。名称、发布者和权限只是发现元数据；真实 id/version、权限、哈希和兼容性以实际包为准。远程包与索引身份不一致会拒绝。
- **W-7 远程默认强制签名**：远程市场/索引包必须由本机已信任的 Ed25519 发布者密钥签名；`PluginProductionService` 为远程来源单独构造 `PluginSignaturePolicy.required` 验证器，空信任库时远程包全部拒绝并提示先添加发布者公钥，不回退可选策略。本地导入继续使用 `optional` 策略，但安装面板必须显示“未签名：无法验证发布者”，并要求逐次勾选确认后才可安装/更新；界面与日志不会把未签名包称为“已验证”。
- 信任设置接受独立核实的原始 Ed25519 公钥和撤销 keyId；远程市场始终要求签名，本机导入可选择也要求签名（更严格）。不会从索引或 envelope 建立信任，不接收私钥；撤销列表只由本机用户编辑，不从远程索引派生。
- 签名面板区分 `verified`、`unsignedAllowed` 和拒绝状态。已验证显示**完整**可信 keyId 与 id/version/sha256 绑定；未签名明确告知身份未验证；签名错误禁止确认且不降级。
- 安装成功后保存的是本次 inspect 保留的同一批字节；不会为运行存储重新下载。更新时只有新包文件写入成功才 best-effort 删除旧 sha。管理器已提交而包文件写入失败时如实保留警告，不伪称回滚。

## 动态消息卡片

`PluginSlotRegistry` 为合法的动态 `conversation.message.card.<type>` 生成 host-only 描述符，每个类型最多一个注册。沿用 manifest 声明、`ui.slot` 权限、owner、handle、props 上限和既有会话清理。

`ChatPane` 仅对当前 canonical `MessageKind.card` 且 `body.cardType` 精确匹配的行进行宿主文本渲染。显示受长度限制的 `title` / `text`；没有 HTML、URL、动作、导航或任意插件 widget。

- `type: "call"` 的通话摘要不是 `cardType`，不会被插件接管。
- 未注册、撤回、未知、非 canonical 和 owner 会话结束的卡片保留原 `body.text` / `[card]` / 撤回回退。
- 本批不实现 `chat.sendCard`、卡片持久化、自动重建或 WebView 消息正文桥接。

## 明确未包含

- B4 的 Host Agent 工具与 MCP 已由后续批次接入生产激活与统一工具箱（见 [12-plugin-agent-mcp.md](12-plugin-agent-mcp.md)）；动态生成包、HMR 和动态 Dart 仍没有生产消费者，本批不创建空适配器冒充已激活。
- 信任键的跨启动持久化与本地信任管理已由 [12-plugin-agent-mcp.md](12-plugin-agent-mcp.md) 补上；远程地址持久化、私钥托管、PKI、网络吊销、市场签名元数据真实性背书仍未包含。
- 真实公网索引/包服务器、真实发布者运营、Android 真机和跨进程验收。

## 验证位置

- 服务：`plugin_production_service_test.dart`（真实 Ed25519、单次下载、精确字节、索引身份不符、禁用竞态）。
- UI：`plugin_inspected_install_sheet_test.dart`、`plugin_remote_market_test.dart`（未签名、已验证、无效签名、选择 envelope、显式启用、真实包事实、安装与停用）。
- 卡片：`plugin_slot_registry_test.dart`、`plugin_page_gateway_test.dart`、`plugin_message_card_test.dart`（真实 canonical fixture、fallback 与 owner 清理）。
- 生产锁：`plugin_operation_lock_test.dart`（阻塞保存/读取证明安装与页面准备不交叉）。
- 视觉 Before/After：`apps/client_flutter/evidence/plugin-production/`。这些是合成 widget/fake transport 捕获，不是设备或服务器证据。
