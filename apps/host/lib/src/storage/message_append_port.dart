/// 可在调用方事务内追加消息的窄接口（P2-14）。
///
/// 放在共享内核，而不是 `messages/` 模块内：主动问候、模型主动消息、私聊入站、
/// 私聊回复观察者与时间胶囊等跨模块投递来源只依赖本接口，由装配层注入具体
/// 实现（SQLite 消息存储），不再 import 具体的消息存储实现文件。差集同步、
/// 搜索、修订等其余能力仍走既有消息模块路由/观察者。
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'database.dart';

/// 已存储的消息。
class StoredMessage {  const StoredMessage({
    required this.conversationId,
    required this.seq,
    required this.messageId,
    required this.senderId,
    required this.clientMsgId,
    required this.kind,
    required this.body,
    required this.sentAt,
    this.revision = 0,
  });

  final String conversationId;
  final int seq;
  final String messageId;
  final String senderId;
  final String clientMsgId;
  final MessageKind kind;
  final Map<String, Object?> body;
  final DateTime sentAt;

  /// 会话内单调修订号（P1-03）；0 表示从未编辑/撤回。
  ///
  /// 编辑与撤回原地更新正文并保留 [seq]，已同步的设备只能靠修订号增量合并。
  final int revision;

  /// 下发给客户端的载荷（与 MessageEventFrame.payload 同构）。
  Map<String, Object?> toPayload() => {
    'conversationId': conversationId,
    'seq': seq,
    'messageId': messageId,
    'senderId': senderId,
    'kind': kind.wire,
    'body': body,
    'sentAt': sentAt.toUtc().toIso8601String(),
    if (revision > 0) 'revision': revision,
  };
}

/// 追加结果：[duplicate] 为 true 表示命中幂等，返回的是首次写入的那条。
class AppendResult {
  const AppendResult(this.message, {required this.duplicate});

  final StoredMessage message;
  final bool duplicate;
}

/// R3 M1 message origin classes. Lives in the shared storage kernel (next to
/// [MessageTxAppender]) so every source module can tag its append without a
/// new cross-module import edge. Stored as stable ASCII strings.
abstract final class MessageOrigin {
  /// Human-authored ordinary message (HTTP send, including owner↔AI direct).
  static const human = 'human';

  /// Rule-generated greeting (life rules, L3/L4).
  static const ruleGreeting = 'rule_greeting';

  /// Model-initiated proactive message.
  static const modelProactive = 'model_proactive';

  /// Independent scheduled message (`scheduled_messages` delivery).
  static const scheduled = 'scheduled';

  /// Group AI reply (curated S1 or group model reply).
  static const groupAi = 'group_ai';

  /// Agent final answer / synchronized DSH question written back to chat.
  static const agent = 'agent';

  /// Owner↔AI direct final reply written by the reply observer. It keeps the
  /// existing real-time publish semantics and registers the push destination,
  /// but never re-enters reply observers (R3/N2). Stored as ASCII.
  static const ownerAiReply = 'owner_ai_reply';

  /// Edit, recall or delete of an already stored message.
  static const revision = 'revision';

  static const values = <String>{
    human,
    ruleGreeting,
    modelProactive,
    scheduled,
    groupAi,
    agent,
    ownerAiReply,
    revision,
  };
}

/// Post-commit M1 push destination event (R3/N2).
///
/// The accepted-message dispatcher has already revalidated the effective
/// revision; a stale append never reaches the sink. `senderId`, `seq`,
/// `source` and `kindWire` are null when the message row no longer exists
/// (hard delete).
class PushDispatchEvent {
  const PushDispatchEvent({
    required this.messageId,
    required this.conversationId,
    required this.operation,
    required this.origin,
    required this.revision,
    this.senderId,
    this.seq,
    this.source,
    this.kindWire,
    this.recalled = false,
  });

  final String messageId;
  final String conversationId;
  final String operation;
  final String origin;
  final int revision;
  final String? senderId;
  final int? seq;
  final String? source;
  final String? kindWire;
  final bool recalled;
}

/// M1 destination sink resolved from the host service registry. The push
/// module provides it; the dispatcher registers the `push` lane only when a
/// sink is composed, so tests and custom module lists without push keep their
/// existing destination sets.
abstract interface class PushDeliverySink {
  Future<void> onMessageDispatch(PushDispatchEvent event);
}

/// Read-ACK coverage hook, called inside `SqliteMessageStore.ack()`'s
/// transaction so the read timepoint shares the ACK commit (R3/N2).
abstract interface class MessageAckFollowUps<T> {
  Future<void> onAckInTransaction(
    T tx, {
    required String accountId,
    required String deviceId,
    required String conversationId,
    required int seq,
    required DateTime at,
  });
}

/// Operations recorded in the dispatch key `(message, operation, revision,
/// destination)`. Revision-bearing operations are separate rows from the
/// original append so a single body still produces exactly one append effect.
abstract final class MessageOperation {
  static const append = 'append';
  static const edit = 'edit';
  static const recall = 'recall';
  static const delete = 'delete';

  static const revisionOperations = <String>{edit, recall, delete};
}

/// 事务内消息追加端口（P2-14）：由装配层注入 SQLite 存储实现。
///
/// 实现必须在 [tx] 内完成幂等查重与写入：相同 (conversationId, senderId,
/// clientMsgId) 只写一次并返回 `duplicate: true`；调用方在事务内抛出时随事务
/// 回滚；提交前消息对其它请求不可见。本接口只承诺写入，不承诺实时发布或
/// 搜索索引；需要这些下游动作的来源按显式策略在提交后处理。
///
/// R3 M1：[origin] 非空时，实现还必须在同一 [tx] 内为这条消息登记按来源选择
/// 的后续分发目的地（索引/事件/观察者，见 `messages/message_dispatch.dart`），
/// 使消息与分发意图一起提交或一起回滚。`null` 保持旧行为：不登记任何分发。
abstract interface class MessageTxAppender {
  Future<Result<AppendResult>> appendInTransaction(
    Tx tx, {
    required String conversationId,
    required String senderId,
    required String clientMsgId,
    required MessageKind kind,
    required Map<String, Object?> body,
    String? origin,
  });
}
