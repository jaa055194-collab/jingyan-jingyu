# 模式与文档

这个包使用现有 `.jingyu-plugin` 安全校验与 Android WebView 沙箱。配套新版宿主中，私聊输入区的模式胶囊临时追加工作或开发技能；可离线生成、修改、预览本插件创建的 DOCX / XLSX / PPTX，并通过系统文档选择器保存，或在本会话中预览。

- `plugin.json`：插件清单，Android，禁网，要求插件运行时 `>=0.2.0`。
- `index.html` / `styles.css` / `main.js`：本地工作台与 Mini Engine。
- `config.schema.json`：由源码生成的有界技能提示默认值。
- `sdk/jingyu_plugin_sdk.js`：仓库现有零依赖插件 SDK 与文档桥包装。
- `THIRD_PARTY_NOTICES.txt`：随包第三方库与许可证。

会话预览只保留在当前私聊本次打开期间，不写入也不同步聊天历史。任意 Office 高保真编辑、宏和公式重算不在本包范围。
