/// Wire value of a completed delivery.
const String agentDeliveryDelivered = 'delivered';

/// Wire value of a failed delivery. It is stored on the run row
/// (`scheduled_delivery_status` / `scheduled_delivery_error`) and on the
/// schedule row (`last_delivery_status`), plus one audit row: a failed delivery
/// is always visible, never a silent drop.
const String agentDeliveryFailed = 'failed';

/// The wire prefix of the message idempotency key of a delivered answer.
///
/// One run appends at most one message: the canonical `messages` UNIQUE
/// `(conversation_id, sender_id, client_msg_id)` makes a repeated delivery of
/// the same run a no-op that returns the already-stored message.
const String agentDeliveryClientMsgIdPrefix = 'schdlv_';

/// Deterministic, bounded message idempotency key for one run's delivery.
String agentDeliveryClientMsgId(String runId) =>
    '$agentDeliveryClientMsgIdPrefix$runId';

/// The outcome of one delivery attempt, as recorded durably.
///
/// It deliberately carries primitives only — the canonical id, the payload in
/// the host-wide `StoredMessage.toPayload()` shape consumed by
/// `MessageEventPublisher.publishMessageEvent`, and the target conversation —
/// so the agent module does not need to import the messages kernel to describe
/// a delivered answer.
final class AgentDeliveryReport {
  const AgentDeliveryReport.delivered({
    required this.messageId,
    required this.conversationId,
    required this.messagePayload,
  }) : errorCode = null;

  const AgentDeliveryReport.failed(this.errorCode)
    : messageId = null,
      conversationId = null,
      messagePayload = null;

  /// Canonical id of the appended message; null when delivery failed.
  final String? messageId;

  /// The owner's own direct conversation the answer landed in; null on failure.
  final String? conversationId;

  /// The appended row in the canonical `StoredMessage.toPayload()` shape, ready
  /// for `MessageEventPublisher.publishMessageEvent`; null on failure.
  final Map<String, Object?>? messagePayload;

  /// Fixed, neutral error code of a failed delivery; null on success.
  final String? errorCode;

  bool get delivered => errorCode == null;

  String get status => delivered ? agentDeliveryDelivered : agentDeliveryFailed;
}

/// The port the agent module uses to deliver the bounded answer of one
/// completed scheduled run into the owner's own private direct conversation
/// with the same AI.
///
/// The product decision is structural and lives in the implementation:
///
/// * the target is resolved from the owner's **own enabled consent grant** for
///   exactly that AI profile (`owner_ai_direct_grants` → canonical
///   `direct_conversations` pair). No conversation is ever created, so a
///   delivery can never open a chat the owner did not already have;
/// * a group is impossible: the resolved conversation id comes from
///   `direct_conversations`, whose pair is exactly `(owner, aiAccount)`;
/// * another account is impossible: the sender is the grant's AI account and it
///   must equal the run's AI account id, and the recipient pair must be the
///   owner and that AI;
/// * the append goes through the ordinary encrypted message store, so the body
///   carries the same `messages:body:<id>` AAD as every chat message;
/// * one run appends at most one message (deterministic client message id).
///
/// The agent module only owns this contract: the SQLite implementation needs
/// the message store and the social consent grant, so it is composed in
/// `lib/src/composition/agent_scheduled_delivery_sqlite.dart` and injected by
/// the host composer. That keeps the agent module independent of M03 (messages)
/// and M05 (social) — the same reason the generated-image delivery guard lives
/// in composition.
abstract interface class AgentScheduledAnswerDelivery {
  Future<AgentDeliveryReport> deliver({
    required String runId,
    required String scheduleId,
    required String ownerId,
    required String aiProfileId,
    required String aiAccountId,
    required String answer,
  });
}
