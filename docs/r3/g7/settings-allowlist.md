# R3/G7 官方设置白名单与运行时身份权限门

公开仓库实现：`official_settings_policy.dart`、`official_identity_gate.dart` 及测试 `official_settings_policy_test.dart`、`official_identity_gate_test.dart`。官方 Web 页面内的实际 DOM 隐藏/禁用与导航拦截属于私有/页面接线层，当前 **未在真机/页面层验证**。

## 设置白名单

允许的 5 类（可展示/可操作）：

1. 外观（主题/字号/显示）
2. 编辑/输入（编辑器偏好、输入设置）
3. 会话导航（会话切换/定位）
4. 已批准工作区（仅已批准根内）
5. 模型选择（仅已授权模型集合内）

受管/隐藏项（`OfficialSettingsPolicy.standard.managedEntries`）：账号与登录、设备凭据、人格/记忆范围、模型凭据、预算/用量/配额、权限授予、插件/MCP/云连接等；对受管或未知设置路由 `evaluateRoute`/`canNavigate` 拒绝并给出 `jingyu://settings/...` 入口。

`evaluateModelSelection(modelId, authorizedModelIds)` 仅允许授权集合内模型；授权撤销/未授权模型返回拒绝。

## 运行时身份权限门（每次调用重验）

`OfficialIdentityGate` 每次调用重新读取 active identity、mapping store 与 generation，校验账号、AI、映射活跃状态、session/generation 与 auth/persona 戳：

| 操作 | 规则 |
|---|---|
| `sidebar` / `recent` / `search` | 只返回当前活跃身份映射；stale/revoked/retired/跨账号/跨 AI 过滤；无身份/存储不可读 fail-closed |
| `exportSession` | 需活跃映射 + 明确批准；跨身份/旧代次拒绝 |
| `forkSession` | 新 generation 严格高于源及该逻辑键所有 tombstone；旧 session 被 fence；调用方在单次提交中落库 |
| `subtask` | 继承审批层级，不得提升（widening 拒绝） |
| `workspace` | 仅允许已批准根内；POSIX/Windows/UNC 大小写与 `..` 规范化后做词法包含；相对路径/traversal/空字节拒绝 |

拒绝时返回 `OfficialIdentityDenial` 与恢复提示（重新进入/重建/重新批准/选择已批准工作区）。测试覆盖 60+ 场景；页面控制器/Web 脚本对上述操作的强制调用与 DOM 策略尚未接线（限制见 README）。
