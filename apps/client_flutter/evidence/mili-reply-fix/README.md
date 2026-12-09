# 米粒「嗯」/ 人格卡读取 / 模型接入修复：UI Before/After 证据

- Baseline：main `1b7835b`（未改应用源码的 pristine worktree，仅加入同一个 capture test）。
- Changed：本 ticket 分支（PR 中以 head SHA 标识）。
- 同场景：390×844 逻辑像素、DPR 1、浅色主题；渲染的是**真实** Flutter 页面
  （`PersonaV2Card`、`ModelAccessScreen`）与**真实** API 类（`PersonaV2Api`、
  `ModelAccessApi`），宿主侧是脚本化连接，不是设计稿。
- 截图不含真实账号、宿主、聊天内容或厂商凭据；Provider 用的是公开官方地址，密钥为掩码。

## 1. 人格卡 v2 读取（米粒）

| Before（main） | After（本分支） |
|---|---|
| `before/persona-card.png` | `after/persona-card.png` |

宿主保存的旧版三层值里带普通换行（Android 人格编辑器的字段内容是多行输入框），
客户端却用导入级严格解析去读宿主数据：

- Before：显示「人格卡读取失败或响应无法验证；不会自动重试。」与「尚未读取或导入人格卡。」，
  即使上面的旧版三层（P2 · 情绪）能正常读取。
- After：按宿主自己的规则校验旧层（值允许制表符/换行、旧卡可超出导入上限），
  v2 字段正常载入，并显示「已读取人格卡：旧版三层 P0 1 项 · P1 1 项 · P2 1 项 · v2 示例 5 段 · 爱好 1 项」。
  「查看 JSON」仍原样包含宿主旧层；v2 保存只发送 `v2` 块，不改写旧层。

## 2. 模型接入页（名下有一个已移除/停用的 AI）

| Before（main） | After（本分支） |
|---|---|
| `before/model-access.png` | `after/model-access.png` |

- Before：`loadAiProfiles` 对名下已停用的 AI 也请求 `POST /ai-profiles/register`，
  宿主按设计返回 404，导致整页只显示「无法读取模型接入 / 目标已不存在，请刷新后重试。」。
- After：跳过无法注册（已停用/已移除）的 AI 账号，页面正常加载 Provider 与可配置的 AI；
  账号默认模型一节即使读不到，也只显示一条诚实说明，不影响每个 AI 的显式绑定。

## 复现

```powershell
cd apps/client_flutter
flutter test --no-pub test/mili_reply_fix_evidence_capture_test.dart `
  --dart-define=CAPTURE_MODE=after `
  --dart-define=CAPTURE_SCENARIO=persona|model-access `
  --dart-define=CAPTURE_DIR=<repo>/apps/client_flutter/evidence/mili-reply-fix `
  --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
  --dart-define=CAPTURE_ICON_FONT=<Flutter>\bin\cache\artifacts\material_fonts\MaterialIcons-Regular.otf
```

Before 截图在 main `1b7835b` 的 pristine worktree（不改应用源码，只放同一个
capture test）中用 `CAPTURE_MODE=before` 运行得到。

## SHA-256

| 文件 | bytes | sha256 |
|---|---|---|
| `before/persona-card.png` | 31372 | `12092befe1415a51689d56633087858d5a6873191c2a9e22970a6ce13a44a861` |
| `after/persona-card.png` | 63650 | `6146169298e50fcf44ea4bb0a42d5e8675f69ded272478adaf12169b2fbc3e86` |
| `before/model-access.png` | 17236 | `425d7427bd0dc638ff866b2bee0720731dc5204638d6fac252a57a0b8774275a` |
| `after/model-access.png` | 59449 | `291e36e7fbad1d192d707ed005d9dd4494e71ec2c696d746a386b4638b699102` |

## 限制

- headless widget 渲染（`flutter test` 软件光栅），不是真机或模拟器；字体用 SimHei 与
  Flutter 自带 MaterialIcons，字形不是生产字体。chips/胶囊等组件的样式走测试默认字体回退，
  中文标签显示为方框——这是仓库既有证据截图里同样存在的渲染限制，不是本改动引入。
- 宿主是脚本化连接，不是生产宿主；人格卡内容、账号与 Provider 均为合成数据。
- 「每次回复先发独立嗯」的移除发生在宿主侧，界面截图无法直接证明；它由宿主测试
  `brain_owner_liveness_test.dart`、`owner_reply_preferences_host_test.dart`、
  `owner_ai_direct_model_flow_test.dart`、`host_live_listener_test.dart` 断言
  「一次回复只产生一条 AI 消息，且不再存 `嗯……`」覆盖。
- 模型目录「目录暂不可读」（宿主访问 Provider `/models` 失败）未在本改动内修复：
  宿主把上游原因折叠成同一状态，需宿主侧证据才能定位；已在原会话向负责人询问 Provider 地址。
