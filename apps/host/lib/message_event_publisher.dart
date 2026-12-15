/// Ephemeral real-time event sink for accepted messages and streamed AI replies.
///
/// This is a trusted, optional capability: it carries no authorization or
/// persistence guarantee. Implementations scope delivery to the accounts that
/// may read the conversation, keep only bounded per-connection buffering, and
/// must never throw or block the caller (a slow or absent subscriber can never
/// turn an accepted send or a generated reply into a failure).
///
/// The contract intentionally lives at the host package root (next to the
/// composition entry point) instead of inside one `src/<module>` folder: it is a
/// cross-module port that both `messages`/`brain` producers and the `stream`
/// implementation consume, and the architecture import gate treats non-module
/// root files as public host surface rather than a module dependency.
///
/// Message payloads use the canonical `StoredMessage.toPayload()` shape and
/// already contain the conversation id.
abstract interface class MessageEventPublisher {
  /// Publishes one canonical accepted message row.
  void publishMessageEvent(Map<String, Object?> messagePayload);

  /// Publishes one frame of an ephemeral AI reply preview.
  ///
  /// [requestId] is the deterministic owner-reply attempt request id, which is
  /// also the eventual canonical AI message's `clientMsgId`; clients use it to
  /// reconcile the preview with the stored row. The producer sends one start
  /// frame (`delta: ''`, `done: false`, no [errorCode]) as soon as the reply is
  /// decided, so the wait is visible before the first token and every attempt
  /// ends with exactly one terminal frame. [done] marks that terminal preview
  /// update: a successful attempt sends `done:true` without [errorCode] and the
  /// canonical row replaces the preview, while a failed attempt sends one
  /// `done:true` frame with [errorCode] and clients keep the failed preview
  /// visible instead of discarding it (there is no re-dispatch route). The
  /// preview text is untrusted UI data and is never persisted.
  void publishAiReplyDelta({
    required String conversationId,
    required String requestId,
    required String senderId,
    required String delta,
    required bool done,
    String? errorCode,
  });
}

/// 修订事件的实时扇出端口（P1-03）。
///
/// 编辑与撤回保留原 `seq`，因此不能复用新消息事件（客户端会按重复丢弃）。
/// 这是**可选能力**：未装配时只靠差集同步里的 `revisions` 增量补齐，语义不变。
/// 实现必须沿用消息事件的可见性判定，并且永不抛错或阻塞调用方。
abstract interface class MessageRevisionPublisher {
  /// 发布一条已落库消息的修订行（`StoredMessage.toPayload()` 形状 + revision）。
  void publishMessageRevision(Map<String, Object?> messagePayload);
}

/// 账号+会话合并已读上界的实时扇出端口（P2-01）。
///
/// 已读仍按设备 ACK 记录在 `message_acks`；这里只发布该账号所有设备的最大
/// 已读序号，供同账号其它设备直接计算未读上界。这是**可选能力**：未装配时
/// 差集同步的可选 `accountReadSeq` 仍会让另一端收敛，语义不变。实现必须限定
/// 为同账号且仍有读权限的连接，并且永不抛错或阻塞调用方。
abstract interface class MessageReadPublisher {
  void publishMessageRead({
    required String conversationId,
    required String accountId,
    required int accountReadSeq,
  });
}

/// Late-bound publisher for trusted components built before the host service
/// registry exists (for example the owner-DM reply observer). The delegate is
/// assigned once the stream hub is constructed; before that every call is a
/// no-op. Calls always delegate, so swapping the delegate is safe.
final class MessageEventPublisherSlot implements MessageEventPublisher {
  MessageEventPublisher? delegate;

  @override
  void publishMessageEvent(Map<String, Object?> messagePayload) {
    delegate?.publishMessageEvent(messagePayload);
  }

  @override
  void publishAiReplyDelta({
    required String conversationId,
    required String requestId,
    required String senderId,
    required String delta,
    required bool done,
    String? errorCode,
  }) {
    delegate?.publishAiReplyDelta(
      conversationId: conversationId,
      requestId: requestId,
      senderId: senderId,
      delta: delta,
      done: done,
      errorCode: errorCode,
    );
  }
}
