# 契约兼容约定：HTTP JSON DTO

> 适用于 `apps/client_flutter` 与 `apps/host` 之间所有 HTTP JSON 请求/响应。
> 决议：宿主新增字段采用「**只增可选字段**」策略；客户端不得因已知可选字段缺失而整页读取失败。
> 防复发要求：可选的「字段数必须完全相等」解析一律禁止，统一走 `lib/net/strict_json.dart`。

## 1. 解析规则（客户端）

| 字段类别 | 响应中缺失 | 响应中存在 | 处理方式 |
|---|---|---|---|
| 必填 | **拒绝**：`FormatException`（页面显示 malformed，不猜「宿主不支持」） | 必须类型/范围正确 | `requiredFields` + 强类型取值助手 |
| 必填但可为 null | **拒绝**：键必须出现 | 值为 null 或类型正确 | `requiredNullable*` 助手 |
| 已知可选 | **接受**：取文档默认值，不得报错 | 必须类型正确；非空字段给 null 视为类型错误 | `optionalFields` + `optional*` 助手 |
| 未知 | — | **拒绝**，便于发现契约漂移 | 未列入白名单的键一律 `FormatException` |

两条容易混淆的边界：

1. **nullable ≠ optional**。宿主一直返回、只是值可能为 null 的字段属于「必填但可为 null」，键仍必须存在；直到宿主与客户端书面约定它可以整体缺失，才可放进 optional 白名单。
2. **可选字段存在时仍要严格校验**。可选只豁免「缺失」，不豁免类型、范围、跨字段一致性。
3. 未知键拒绝是刻意的：新增可选字段必须同步更新客户端白名单与契约测试，不允许静默忽略，否则契约漂移不可见。

## 2. 共享实现

`apps/client_flutter/lib/net/strict_json.dart` 的 `StrictJsonObject` 统一做三件事：

- 校验必填键存在、拒绝未声明键、为可选键填默认值；
- 提供取值助手：`requiredString` / `requiredInt(min:, max:)` / `requiredBool` / `requiredUtc`、`requiredNullableString/Int/Utc`、`optionalString/Int/Bool/Utc`、`requiredValue` / `optionalValue`；
- 用调用方传入的 `message` 抛 `FormatException`；跨字段校验用 `invalid()` 保持同一错误文案。

```dart
final fields = StrictJsonObject(
  json,
  requiredFields: const {'revision', 'enabled', 'quietStartMinute'},
  optionalFields: const {'actor': null, 'dailyLimit': null},
  message: '设置响应无效',
);
final revision = fields.requiredInt('revision', min: 0);
final actor = fields.optionalString('actor');
if (quietStart == quietEnd) fields.invalid();
```

禁止再写 `json.length != fields.length` 或 `values.length != (hasX ? n + 1 : n)`；新增解析器直接复用该工具，不要复制字段计数逻辑。

## 3. 当前白名单与默认值

只有下表字段是「已知可选」。未列出的键（包括 nullable 键）缺失时仍按 malformed 拒绝。

| DTO / 解析器 | 已知可选字段 | 缺失默认值 | 备注 |
|---|---|---|---|
| `ProviderConfigView`（`ai_config_write_api.dart`） | `kind` | `'cloud'` | 旧宿主不返回 kind；仍需是 `cloud`/`local` |
| `OwnerModelProactiveSettings`（`owner_model_proactive_api.dart`） | `actor`、`changedAt`、`reason`、`dailyLimit`、`budgetBlockReason`；R3/T3 计划投影 21 键：`timeZoneId`、`zoneRevision`、`timeZoneSource`、`effectiveOffsetMinutes`、`zoneDataVersion`、`catchUpMinutes`、`nextNominalLocal`、`nextDueLocal`、`nextNominalAtUtc`、`nextDueUtc`、`nextCatchUpUntilUtc`、`nextPlanLocalDay`、`nextPlanSlot`、`nextDeferredByQuiet`、`pendingState`、`pendingReason`、`lastAttemptAt`、`lastSkipAt`、`lastSkipReason`、`lastSkipDetail`、`asOf` | 均为 `null` | `actor` 与 `changedAt` 成对，必须同时缺失；`dailyLimit` 只校验 1–3，不进入展示模型。R3/T3：存在时严格校验类型/范围/格式/枚举与跨字段不变量（`nextDueUtc ≥ nextNominalAtUtc`、`nextCatchUpUntilUtc ≥ nextDueUtc`、来源与时区名一致）；`timeZoneId` 非空时启用态不再要求 `offsetMinutes`。写请求只增可选键 `timeZoneId`（缺省=不变，`null`=清除并回退 `offsetMinutes`）。`pendingState` 枚举：`disabled|blocked|scheduled|deferred|claimed|due`；`lastSkipReason` 枚举：`quiet|expired|quota|budget|grant_revoked|plan_disabled|level|global_stop|zone_unknown|zone_changed|model_unavailable|failed|cancelled|superseded`（未知值一律拒绝）；`pendingReason` 为短机器码字符串（原样展示，不猜测） |
| `OwnerRuleGreetingSettings`（`owner_rule_greeting_api.dart`） | 同上 R3/T3 计划投影 21 键 | 均为 `null` | 同上（含 `pendingState`/`lastSkipReason` 枚举与写侧 `timeZoneId`） |
| `Moment`（`moments_api.dart`） | `attachmentId`、`generated`、`generatedLabel` | `null`、`false`、`null` | 三者是一组 AC-12 配图元数据：要么整体缺失（旧宿主），要么整体出现；不完整组仍拒绝 |
| `ScheduledMessage`（`scheduled_messages_api.dart`） | `nextDueLocal`、`catchUpUntilUtc`、`pendingState`、`lastSkipReason`、`lastSkipDetail` | 均为 `null` | R3/T3 逐 ID 计划投影；列表响应顶层可选 `asOf`、`timeZoneId`、`timeZoneSource`；列表 query 可选 `timeZoneId`（仅本地展示建议值，不传则宿主返回 `nextDueLocal=null`） |
| `AgentScheduleItem`（`owner_visibility_api.dart`） | `aiId`、`allowedToolIds`、`budgetCaps`、`lastRunId`、`lastStatus`、`lastDeliveryStatus`、`lastFiredAt`、`consumedAt`、`createdAt`、`updatedAt`、`nextDueUtc`、`nextDueLocal`、`pendingState`、`lastSkipReason` | 均为 `null` | 宿主既有投影键此前未做白名单，R3/T3 起纳入 `StrictJsonObject`，未知键一律拒绝 |

`ReplyPolicyState`、`SkippedMessage`、`SkippedMessagePage`、`LocalModelStatus`、`OwnerReplyPreferences`、`GlobalGreetingStop`、`GlobalProactiveStop` 当前没有已知可选字段；它们已接入共享工具做必填 + 未知键校验。

R3/T3 起 `ProactiveHistoryEntry`/`ProactiveHistoryPage`、`ScheduledMessage`、定时消息读/取消回执与 `AgentScheduleItem` 全部改用 `StrictJsonObject`（不再数键数），未知键仍一律拒绝。

## 4. 变更流程（新增可选字段）

1. **先定契约**：明确字段名、类型、默认值、是否成组、旧宿主行为；默认值必须能安全降级（不能触发新的必填 gate）。
2. **客户端先行**：在对应 DTO 的 `optionalFields` 增加字段并给默认值；保留原有必填/未知键校验；跨字段一致性放进解析器。
3. **补契约回归测试**：在 `test/contract_compat_test.dart` 增加至少三类用例：
   - 未知额外键仍被拒绝；
   - 该可选字段（或成组字段）缺失时能解析，且默认值等于本文件第 3 节；
   - 任一新必填键（如果有）缺失时被拒绝。
4. **再发宿主**：宿主开始返回新字段的版本不得早于携带白名单的客户端发布；宿主只增字段，不删字段、不改必填性/类型/语义。
5. **评审检查**：PR 中能指出白名单、默认值、契约测试三处改动；缺任何一处不合并。

## 5. 反例与事故对应

- 事故：宿主多返回 `dailyLimit`，客户端字段数严格相等 → 主动联系卡片整页读取失败。正确处理：`dailyLimit` 进 optional 白名单。
- 事故：旧宿主不返回动态的 `attachmentId/generated/generatedLabel` → 动态流与发布回执被判无效。正确处理：三元组整体 optional，缺失按无配图处理。
- 事故：Provider `kind`、模型绑定 `kind` 的类似字段数差异。正确处理：`kind` optional 默认 `cloud`，其余字段仍严格。
- 不允许的修法：放宽成「忽略一切未知字段」或「任意字段缺失都返回默认」——会掩盖真正的契约漂移。
