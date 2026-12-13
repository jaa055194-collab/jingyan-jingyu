/// S1 local message-notification policy.
///
/// The policy is deliberately pure: it never reads Flutter state, the shell or
/// the host. The runtime feeds it canonical rows that have just been accepted;
/// the Android bridge only renders what a returned candidate says. Keeping the
/// decision here makes the privacy, dedupe and aggregation rules unit-testable
/// without a device or a socket.
library;

/// One system notification update for a conversation.
class MessageNotificationCandidate {
  const MessageNotificationCandidate({
    required this.conversationId,
    required this.seq,
    required this.title,
    required this.body,
    required this.unread,
  });

  final String conversationId;
  final int seq;
  final String title;
  final String body;
  final int unread;

  /// The exact `jingyu/platform.showMessageNotification` payload.
  Map<String, Object?> toPlatformPayload() => {
        'conversationId': conversationId,
        'title': title,
        'body': body,
        'unreadCount': unread,
      };
}

/// Decides which accepted canonical rows may raise a system notification.
///
/// Rules (S1):
/// * only while the app is not in the foreground;
/// * never the signed-in account's own rows;
/// * never flash photos (they are one-view and must not surface in any
///   notification preview);
/// * one update per conversation and seq, so a reconnect or a repeated refresh
///   cannot notify twice;
/// * the body is masked whenever the app lock is locked and the user enabled
///   "hide notification body"; the title stays the conversation title;
/// * every accepted row advances the watermark, including rows that are
///   suppressed, so background catch-up never replays old rows.
class MessageNotificationGate {
  MessageNotificationGate({
    this.maxTitleLength = 64,
    this.maxBodyLength = 160,
  });

  final int maxTitleLength;
  final int maxBodyLength;

  /// Host provenance for messages the owner did not ask for in the open chat:
  /// AI proactive sends (`mp_`), rule greetings (`rg_`) and scheduled agent
  /// deliveries (`schdlv_`). Their text must never be previewed.
  static const Set<String> _neutralSources = {
    'owner_model_proactive',
    'owner_rule_greeting',
    'scheduled',
  };

  final Map<String, int> _lastSeq = {};

  MessageNotificationCandidate? consider({
    required String conversationId,
    required int seq,
    required String senderId,
    required String selfAccountId,
    required String kindWire,
    required Map<String, Object?> body,
    required String conversationTitle,
    required bool appForeground,
    required bool locked,
    required bool hideNotificationBody,
    required int unread,
  }) {
    if (conversationId.isEmpty || seq < 1) return null;
    final seen = _lastSeq[conversationId] ?? 0;
    if (seq <= seen) return null;
    _lastSeq[conversationId] = seq;

    if (appForeground) return null;
    if (senderId == selfAccountId) return null;
    if (kindWire == 'flash') return null;

    final title = boundedText(conversationTitle, maxTitleLength);
    final preview = _preview(kindWire, body);
    final visibleBody = locked && hideNotificationBody ? '新消息' : preview;
    return MessageNotificationCandidate(
      conversationId: conversationId,
      seq: seq,
      title: title,
      body: boundedText(visibleBody, maxBodyLength),
      unread: unread.clamp(1, 9999),
    );
  }

  /// Forgets a conversation (account switch / logout). Ordinary navigation must
  /// not call this: the watermark is what prevents duplicate notifications.
  void forgetConversation(String conversationId) => _lastSeq.remove(conversationId);

  /// Forgets every watermark.
  void reset() => _lastSeq.clear();

  static String _preview(String kindWire, Map<String, Object?> body) {
    final source = body['source'];
    if (source is String && _neutralSources.contains(source)) return '新消息';
    if (kindWire == 'text') {
      final text = body['text'];
      if (text is String) {
        final bounded = boundedText(text, 160);
        if (bounded != '新消息') return bounded;
      }
      return '新消息';
    }
    return switch (kindWire) {
      'image' || 'generated_image' => '图片',
      'file' => '文件',
      'audio' => '语音',
      'card' => '卡片',
      _ => '新消息',
    };
  }
}

/// Collapses whitespace, bounds the length and substitutes a neutral label for
/// empty values. A single grapheme may be two UTF-16 code units, so the bound
/// is expressed in code units and the ellipsis is appended within that bound.
String boundedText(String? raw, int maxLength) {
  final collapsed = (raw ?? '').replaceAll(RegExp(r'\s+'), ' ').trim();
  if (collapsed.isEmpty) return '新消息';
  if (collapsed.length <= maxLength) return collapsed;
  if (maxLength <= 1) return '…';
  return '${collapsed.substring(0, maxLength - 1)}…';
}
