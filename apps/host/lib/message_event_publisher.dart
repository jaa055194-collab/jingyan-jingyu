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
