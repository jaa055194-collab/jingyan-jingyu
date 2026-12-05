# AI API 配置简化与草稿保持证据

- 场景：`AiConfigEditor`（AI 运行配置写入页）的 Provider/API 与聊天绑定表单。
- 视口：390 × 1400，浅色主题，同一滚动位置。
- `provider-form.png`：初始空表单的截图。
- `returned-form.png`：填入 API 地址与密钥后离开页面、重新打开时的表单。

## Before（基线 main 0820cf96）

- 旧版把名称、Base URL、API Key、能力、已有 Provider ID 全部平铺，且离开页面后已填地址丢失。
- 见 `before/provider-form.png`、`before/returned-form.png`。

## After（本分支）

- 新版按“① 连接 API → ② 绑定聊天模型”分步；名称可留空，能力默认 `chat`；已有 Provider 的更新入口默认收起。
- 保存 API 设置后自动填入 Provider ID；切屏返回后未保存的地址和密钥仍保留（密钥仍为遮蔽输入）。
- 见 `after/provider-form.png`、`after/returned-form.png`。
