# 本人 AI 私聊 · 聊天历史自动记忆（宿主切片）

这是一张独立、默认关闭、按 AI 单独开启的聊天历史自动记忆授权：仅在主人本人 AI 私聊中采集**主人自己的文字消息**，并提供一个有界的查看/删除/清空管理器。它不是 `ownerTextOnly`、手动记忆便签、回复偏好或规则问候；绝不采集群聊或第三人内容，不主动发送或通知。复用既有 `encrypted_memory` / `memory_source_messages`（迁移 600），本功能只新增自己的设置表、目标代、accepted-source 来源戳、三条路由，以及一条有界的 `untrusted_owner_memory` user-role 注入段。

## 数据与采集

- [迁移 607](../../apps/host/lib/src/ai/memory/owner_auto_memory_migration.dart) 新增 `owner_auto_memory_settings`（每 owner/AI 一行、默认无行）、`owner_auto_memory_target_epochs` 与 `owner_auto_memory_sources`。目标代与触发器完全照搬手动便签的失效模式：Provider/绑定/凭据或本功能私聊授权变化都会使设置失效，不复活旧目标。accepted-source 来源戳只回填“接受时已开启”的来源，因此旧消息、重放或之后开启都不会补采。
- 采集规则优先：显式记忆指令（“记住 / 记下 / 别忘了 / 以后 / 别忘”）且长度有界 → `tier=t0`、`evidence=userStated`、`status=active`；其余主人文字 → `tier=t1`、`evidence=userStated`、`status=pending`。绝不 `t2`。每 AI 最多 50 条 active+pending，单条正文 ≤ 512 UTF-8 字节（超长拒绝该候选）。scope 只用 `private:<aiProfileId>:<ownerAccountId>`。
- 采集经由 `MemoryStore.capture` 落库，复用其 cipher/AAD；生产 [授权器](../../apps/host/lib/src/ai/memory/owner_memory_authorization.dart) `OwnerPrivateMemoryAuthorization` 在 capture/read/transition 上按同一事务复核：owner 是该 AI 的 operator、scope 为 `private:` 且第三段是 owner 本人、来源账号是 owner、来源消息在当前有效 grant 内、settings 已开启且 target_token 匹配。模型不能自确认（`MemoryStore.transition` 与授权器的 `isModelActor` 拒绝双保险）。
- 采集前还会拒绝：已撤回、已编辑、非 `text`、非单字段 `{"text":…}`、群聊会话（`social_conversations` 命中）、以及超长/含控制字符的正文。
- **T2 没有自动采集路径**：产品不允许从聊天历史自动推断“密码/创伤/证件”等私密内容，因此本切片只提供主人显式路径——主人把已采集的 T0/T1 条目手动“设为私密”，tier 改为 `t2`（状态保持不变，active/pending 均可）。T2 只出现在独立的“T2 私密记忆”列表，只有认证主人可读/删；不进入普通列表、不注入模型上下文、不进入导出（`MemoryPolicy.mayExport(t2)=false`），也没有模型或自动路由可写入 T2。

## HTTP 契约

- `GET/PUT /api/v1/ai-profiles/{aiId}/owner-auto-memory/settings`：`{"revision":int,"enabled":bool,"target":{"providerId":string,"model":string,"origin":string,"token":string}|null}`；未配置返回 `revision:0,enabled:false,target:null`。开启需 `target` 且 `expectedTargetToken` 精确匹配，关闭 token 必须为 null。过期 409、字段/范围错 400、非 owner/无效 AI 404、未认证 401。
- `GET /api/v1/ai-profiles/{aiId}/owner-auto-memory`：`{"revision":int,"maxEntries":50,"entries":[{"id":string,"text":string,"tier":string,"status":string,"createdAt":string}]}`，只解密本人私有 scope，**只含 T0/T1**，排除 T2；正文解密后原样返回（active/pending 均可见）。
- `POST /api/v1/ai-profiles/{aiId}/owner-auto-memory/{memoryId}/confirm`：`{"expectedRevision":int}`，把 pending 的 T1 置为 active（T0 active 或已 active 的条目返回 409）；成功 revision+1 并返回普通列表。确认后该 T1 进入可注入集合；后续被接受的来源消息（新 settings revision 的来源戳）才会携带它。审计只记动作/ID/revision/时间。
- `POST .../{memoryId}/reject`：`{"expectedRevision":int}`，把 pending 置为 rejected，成功 revision+1 并返回普通列表；rejected 永不注入。
- `POST .../{memoryId}/private`：`{"expectedRevision":int}`，主人把该 T0/T1 条目手动移入 T2（tier→`t2`，状态不变），成功 revision+1 并返回 **T2 私密列表**。这是进入 T2 的唯一路径；没有自动采集、模型路由或公开 HTTP 写入 T2。
- `GET .../owner-auto-memory/private`：`{"revision":int,"maxEntries":50,"entries":[{"id","text","tier":"t2","status","createdAt"}]}`，仅认证主人可读；普通列表、注入与导出均不包含这些条目。
- `DELETE .../owner-auto-memory/private/{memoryId}`：`{"expectedRevision":int}`，主人删除一条 T2（active→deleted、pending→rejected），成功 revision+1 并返回 T2 私密列表。
- `DELETE /api/v1/ai-profiles/{aiId}/owner-auto-memory/{memoryId}` 与 `DELETE .../owner-auto-memory`：`{"expectedRevision":int}`，transition 到 deleted（active）或 rejected（pending，因策略禁止 pending→deleted），成功 revision+1 并返回当前列表。审计只记动作/ID/revision/时间，绝不含正文；来源 ID 不可变。

客户端列表在 UI 侧显示三层汇总：`T0 明确记忆 n · T1 普通陈述 n · 待确认 n · T2 私密 n`（T2 计数来自独立私密列表，不进入普通列表响应）。

## 注入与失效

active 的 `t0`/`t1` 记忆经 [服务](../../apps/host/lib/src/ai/memory/owner_auto_memory.dart) 的 `forSourceInTx`/`isFreshInTx` 快照与复核，按最新优先最多 5 条、合计 ≤ 1024 UTF-8 字节注入本人私聊 B2 回复，作为独立 `untrusted_owner_memory` user-role 段（区别于 `untrusted_owner_memory_notes`）。pending 永不注入；**T2 永不注入**（SQL 只取 `tier IN ('t0','t1')`，即使 T2 行为 active 也不会进入快照）。每次设置变更、确认/拒绝/删除/清空、目标变化或 accepted-source 失效都会 bump revision 并使旧快照作废；确认后的条目由之后接受的消息携带注入，旧来源不会因确认而复活。`MemoryStore.transition` 对 `isModelActor` 的 active 迁移返回 forbidden，模块路由也只接受 human owner 的 bearer，因此模型无法自确认。

## 接线契约（给 Lead）

构造与注册（与 `OwnerMemoryNotes` 同形）：

```dart
final ownerAutoMemory = OwnerAutoMemory(
  database: storage.database,
  cipher: storage.cipher,
  clock: clock, // Clock
);
// 迁移：...memoryMigrations（600）+ ownerAutoMemoryMigration（607）
// 模块：OwnerAutoMemoryModule(ownerAutoMemory, DbAuthenticator(accounts).call)
// 采集：OwnerAutoMemory implements AcceptedMessageObserver，可直接并入既有
//   AcceptedMessageFanout([rules, ownerReplies, ownerAutoMemory]) 或单独注册。
```

采集入口（二选一，等价，均为 post-commit、best-effort、不重试）：

```dart
Future<void> onAccepted(StoredMessage message);      // AcceptedMessageObserver
Future<void> captureAccepted(StoredMessage message); // 同义命名入口
```

B2 注入 API（本切片只暴露，不改观察者/stateless chat）：

```dart
Future<OwnerAutoMemoryUse?> forSourceInTx(Tx tx, OwnerAiDirectGrant grant, String sourceMessageId);
Future<bool> isFreshInTx(Tx tx, OwnerAiDirectGrant grant, String sourceMessageId, OwnerAutoMemoryUse expected);
```

`OwnerAutoMemoryUse` 提供 `List<String> entries`（≤5 条、合计 ≤1024 字节）、`matchesRecipient(providerId, model, baseUrl)`、`static const kind = 'untrusted_owner_memory'`，以及 `toJson()` → `{"kind":"untrusted_owner_memory","entries":[…]}`。建议在 B2 里作为**独立 user 段**放在系统提示之后、当前主人文本之前，不要与人格卡或 `untrusted_owner_memory_notes` 合并；准备事务取快照、模型交递前与发布事务用 `isFreshInTx` 复核（与 memory notes 完全同构）。观察者需要新增 `memoryNotes` 之外的一个可选 `autoMemory` 参数，并把 `use.entries` 传进 stateless chat 的新可选参数（新增 `untrusted_owner_memory` kind，仿照现有 `untrusted_owner_memory_notes` 的 5 条/1024 字节校验）。

## 验证边界

- 宿主目录 `dart analyze --fatal-infos` 与 `dart test test/owner_auto_memory_layers_test.dart`（真实 SQLite + FakeClock）。覆盖：T1 pending→confirm→active 且后续来源注入、reject 后不注入、CAS 409/严格字段 400/匿名 401/非 owner 404、模型 actor 不能确认、手动入 T2 后普通列表与注入均排除、即使库中已有 active T2 行也不注入、T2 导出策略为 false、T2 列表与删除仅主人可用、审计无正文。
- 既有 `dart test test/owner_auto_memory_test.dart test/owner_auto_memory_optout_test.dart test/owner_auto_memory_optout_host_test.dart test/memory_store_test.dart` 保持全绿（31 项）。
- 客户端 `apps/client_flutter/test/owner_auto_memory_layers_api_test.dart`、`owner_auto_memory_layers_ui_test.dart` 覆盖严格解码（普通列表拒 t2、私密列表拒 t0/t1）、确认/拒绝/私密/私密删除的精确路径与 CAS 体、三层统计与待确认数量、T2 独立区块操作。
- UI Before/After 证据（390×844 浅色，合成数据）在 `apps/client_flutter/evidence/memory-layers/`：`before-390x844-light.png` 取自 main `a286c53`，`after-390x844-light.png` 与 `after-private-390x844-light.png` 取本切片；由 `owner_auto_memory_evidence_test.dart` 的 RepaintBoundary golden harness 生成。
- 未使用真实用户数据、外部模型或原生设备；不替代 FR-49/50 的完整记忆管理器，也不包含主动模型生成消息。T2 仍是主人手动管理的边界，不做自动私密分类。
