# 首页私聊 Provider 与“宿主不支持”修复证据

- 基线：main `195f4cf97798b2740a3f10775545a754d731044e`（2026-12-07 最新测试包，不含本修复）。
- 修复：本目录所属 PR 的分支头。
- 视口 / 主题：390×844，浅色。
- Flutter 证据由真实 Widget 树捕获；插件证据由 Playwright 驱动真实打包后的页面，桥接层返回同一个失败响应。

## Provider 保存

- Before：`provider-create-before-390x844-light.png`
- After：`provider-create-after-390x844-light.png`

当前宿主 Provider 响应带 `kind` 字段；修复前客户端解析失败，保存结果未确认且 Provider ID 不自动填入聊天绑定；修复后同一响应确认成功并自动填入。

## 社交等级错误文案

- Before：`social-level-refused-before-390x844-light.png`
- After：`social-level-refused-after-390x844-light.png`

宿主返回 404/403/400 时，修复前会误说“宿主不支持此设置”；修复后如实说明配置可能不存在或被拒绝，并给出刷新“我的 AI”的可恢复步骤。

## 文档插件桥

- Before：`plugin-document-before-390x844-light.png`
- After：`plugin-document-after-390x844-light.png`

同一份含冒号、超长标题和 201 行预览的文档；修复前被误报“当前宿主不支持”，修复后按实际桥接失败显示可恢复提示。

## 提供商目录与模型目录测试

- Before：`provider-selection-before-390x844-light.png`
- After：`provider-selection-after-390x844-light.png`

修复后可直接选择宿主已保存的提供商，选择时自动读取模型目录；测试按钮只验证目录读取，不把成功夸大为模型已获授权。

## 旧版人格卡读取

- Before：`persona-legacy-before-390x844-light.png`
- After：`persona-legacy-after-390x844-light.png`

修复前旧版人格卡被当成“未返回人格卡”；修复后完整显示旧版 p0/p1/p2 内容，并可继续导入或编辑 v2。
