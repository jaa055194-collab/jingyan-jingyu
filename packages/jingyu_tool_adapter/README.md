# jingyu_tool_adapter

R3/G4a 的纯 Dart 参考实现：共享工具注册、逐次审批、会话预算、恰好一次认领回执、结果未知对账、有界事件缓冲与终态查询。宿主与 DSH 适配层共用 `packages/jingyu_core/lib/src/r3_agent_tools.dart` 的 17+1 工具定义清单。

## 入口

```dart
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_tool_adapter/jingyu_tool_adapter.dart';

final adapter = ToolAdapter(
  policy: myLivePolicy,        // ToolAccessPolicy：每次 begin / claim 前重读授权
  ledger: myDurableLedger,     // ToolCallLedger：同步写回执；默认 InMemoryToolCallLedger
  clock: myClock,
  approvalTtl: const Duration(minutes: 2),
  dispatchTimeout: const Duration(seconds: 30),
  eventCapacity: 256,          // 事件环上限；溢出淘汰最旧事件
  defaultMaxPendingEvents: 64, // 单个慢消费者未读上限；溢出断开订阅
);
adapter.registerManifest(jingyuAgentToolManifest(), handlerFor);
adapter.setBudget(ownerId: ..., aiProfileId: ..., runId: ..., budget: ToolBudget(maxCalls: 20, maxCost: 20));

final receipt = await adapter.begin(invocation, preview: boundedPreview);
// awaitingApproval 时由 owner 决策，只有绑定主体可决策：
final decided = adapter.decideApproval(
  receipt.approvalId!,
  actorId: invocation.ownerId,
  decision: ToolApprovalDecision.once, // once / always / deny
);
final done = await adapter.dispatch(invocation);
if (done.needsReconciliation) {
  final resolved = await adapter.reconcile(invocation); // 查真实回执，禁止原地重跑
}
final events = adapter.readEvents(afterSeq: cursor, limit: 64);
if (events.needsResync) {
  final current = adapter.query(invocation); // 事件被淘汰/重启后走终态查询
}
```

## 保证

- **同名工具只注册一次**：`register` / `registerManifest` 在任何写入前检查重复名；重复抛 `tool_already_registered`，原处理器保持有效。
- **同调用只认领一次**：`ownerId + aiProfileId + runId + callId` 是逻辑调用键。状态迁移均在 `await` 之外同步完成，并发 `dispatch` 最多一个进入处理器；后续调用返回既有回执，`claimCount` 不超过 1。
- **改参/改代次/改授权版本重新授权**：审批绑定主体、AI、运行、调用 ID、执行代次、参数 SHA-256 摘要、授权版本和过期时间。未认领调用改参/换代/换授权版本会作废旧审批并要求新审批；已认领调用复用同 ID 改参抛 `call_conflict`。
- **结果未知先对账**：写工具抛异常或超时进入 `unknown`；`dispatch` 不再重试，只能通过处理器 `reconcile` 查询真实回执；迟到完成不会覆盖对账结果。只有明确的 `notApplied` 才落 `failed/not_applied`，仍不原地重试。
- **关闭时恰好批准**：`close()` 原子取消所有未决审批与未认领的 `approved` 调用；每个审批最多产生一次 `approvalResolved`。审批先赢则保留一次批准记录但不再执行；已认领处理器继续完成自己的回执；关闭后 `begin/dispatch/decideApproval/reconcile` 抛 `adapter_closed`，`query/readEvents` 仍可用。
- **有界事件与慢消费者断开重查**：事件环容量固定，生产不阻塞；订阅未读上限固定，溢出即断开（`slow_consumer`）。重连按 `lastAckedSeq` 读事件，若游标已被淘汰或来自旧进程则 `needsResync`，改查持久回执；终态查询不依赖事件保留。
- **重启恢复**：复用同一 `ToolCallLedger` 重建时，待审批/已批准未认领调用 fail-closed 为 `expired/restart_expired`；崩溃时处于 `claimed` 的调用变为 `unknown/restart_unknown`，必须对账。

## 边界

- `InMemoryToolCallLedger` 是参考/测试账本；生产需注入持久化 `ToolCallLedger`（同步、同事务或至少同提交落盘），否则重启恢复不成立。
- `StaticToolAccessPolicy` 是测试策略；生产必须由宿主真实策略/授权版本驱动 `ToolAccessPolicy`。
- 本包不直接依赖 Flutter、SQLite 或网络；DSH Go 侧适配器与宿主生产接线由后续集成/工单通过上述端口完成。事件和回执摘要不含工具参数正文与结果正文；`preview` 仅用于审批展示并限制为 280 runes。
- 测试覆盖见 `test/tool_adapter_test.dart` 与 `test/event_buffer_test.dart`；验收对照见仓库 `docs/r3/g4a/README.md`。
