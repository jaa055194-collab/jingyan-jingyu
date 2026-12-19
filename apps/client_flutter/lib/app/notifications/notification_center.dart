/// R3/N1 notification center: the runtime's single entry for notification
/// intents.
///
/// Combines the pure [NotificationLedger] with message formatting and channel
/// classification. Runtime code offers accepted canonical rows and receives a
/// [NotificationDecision] (or [NotificationEffect]) that it applies through the
/// Android bridge; the center itself never performs IO.
library;

import 'notification_intent.dart';
import 'notification_ledger.dart';
import 'notification_policy.dart';

/// Compatibility alias: S1 code and tests called this the message gate. It is
/// now the unified notification intent center.
typedef MessageNotificationGate = NotificationIntentCenter;

class NotificationIntentCenter {
  NotificationIntentCenter({
    this.maxTitleLength = defaultMaxTitleLength,
    this.maxBodyLength = defaultMaxBodyLength,
    bool agentNotificationsEnabled = true,
  }) : _ledger = NotificationLedger(
         agentNotificationsEnabled: agentNotificationsEnabled,
       );

  final int maxTitleLength;
  final int maxBodyLength;
  final NotificationLedger _ledger;

  bool get agentNotificationsEnabled => _ledger.agentNotificationsEnabled;

  String? get accountId => _ledger.accountId;

  List<NotificationRow> get activeRows => _ledger.activeRows;

  /// Task-channel intents that were routed to the Agent task page because
  /// Agent notifications are off (newest first, bounded).
  List<NotificationIntent> get taskPageIntents => _ledger.taskPageIntents;

  int readThroughFor(String conversationId) =>
      _ledger.readThroughFor(conversationId);

  /// S1-compatible candidate decision. Kept for existing callers/tests; new
  /// runtime code uses [offerMessage] and the full [NotificationIntent]
  /// payload.
  MessageNotificationCandidate? consider({
    required String conversationId,
    required int seq,
    String messageId = '',
    int revision = 0,
    required String senderId,
    required String selfAccountId,
    required String kindWire,
    required Map<String, Object?> body,
    required String conversationTitle,
    required bool appForeground,
    required bool locked,
    required bool hideNotificationBody,
    required int unread,
    bool inCurrentConversation = false,
    String? accountId,
  }) {
    final decision = offerMessage(
      conversationId: conversationId,
      seq: seq,
      messageId: messageId,
      revision: revision,
      senderId: senderId,
      selfAccountId: selfAccountId,
      kindWire: kindWire,
      body: body,
      conversationTitle: conversationTitle,
      appForeground: appForeground,
      locked: locked,
      hideNotificationBody: hideNotificationBody,
      unread: unread,
      inCurrentConversation: inCurrentConversation,
      accountId: accountId,
    );
    final effect = decision.effect;
    final intent = effect?.intent;
    if (intent == null || effect!.kind != NotificationEffectKind.show) {
      return null;
    }
    return MessageNotificationCandidate(
      conversationId: intent.target.conversationId ?? conversationId,
      seq: intent.target.seq,
      title: intent.title,
      body: intent.body,
      unread: intent.unread,
    );
  }

  /// Offers one accepted canonical message row and returns where it may
  /// surface. Self and flash rows advance the watermark but never notify.
  NotificationDecision offerMessage({
    required String conversationId,
    required int seq,
    String messageId = '',
    int revision = 0,
    required String senderId,
    required String selfAccountId,
    required String kindWire,
    required Map<String, Object?> body,
    required String conversationTitle,
    required bool appForeground,
    required bool locked,
    required bool hideNotificationBody,
    required int unread,
    bool inCurrentConversation = false,
    bool systemAllowed = true,
    String? accountId,
  }) {
    final owner = accountId ?? selfAccountId;
    if (conversationId.isEmpty || seq < 1 || owner.isEmpty) {
      return const NotificationDecision(
        route: NotificationRoute.suppressed,
        accepted: false,
        suppression: NotificationSuppression.invalid,
      );
    }
    if (senderId == selfAccountId) {
      _ledger.noteSuppressedMessage(conversationId, seq);
      return const NotificationDecision(
        route: NotificationRoute.suppressed,
        accepted: false,
        suppression: NotificationSuppression.self,
      );
    }
    if (kindWire == 'flash') {
      _ledger.noteSuppressedMessage(conversationId, seq);
      return const NotificationDecision(
        route: NotificationRoute.suppressed,
        accepted: false,
        suppression: NotificationSuppression.flash,
      );
    }
    final intent = _messageIntent(
      owner: owner,
      conversationId: conversationId,
      seq: seq,
      messageId: messageId,
      revision: revision,
      kindWire: kindWire,
      body: body,
      conversationTitle: conversationTitle,
      locked: locked,
      hideNotificationBody: hideNotificationBody,
      unread: unread,
    );
    return _ledger.admit(
      intent,
      appForeground: appForeground,
      systemAllowed: systemAllowed,
      inCurrentConversation: inCurrentConversation,
    );
  }

  /// Offers one non-message intent (call, task or persistent channel).
  NotificationDecision offer(
    NotificationIntent intent, {
    required bool appForeground,
    bool systemAllowed = true,
    bool inCurrentConversation = false,
  }) => _ledger.admit(
    intent,
    appForeground: appForeground,
    systemAllowed: systemAllowed,
    inCurrentConversation: inCurrentConversation,
  );

  /// Applies a higher revision of a message that may already have a live row.
  /// Returns a silent in-place update effect only when that exact message is
  /// the one currently displayed.
  NotificationEffect? onEditMessage({
    required String conversationId,
    required int seq,
    String messageId = '',
    int revision = 0,
    required String senderId,
    required String selfAccountId,
    required String kindWire,
    required Map<String, Object?> body,
    required String conversationTitle,
    required bool locked,
    required bool hideNotificationBody,
    required int unread,
    bool inCurrentConversation = false,
    String? accountId,
  }) {
    final owner = accountId ?? selfAccountId;
    if (conversationId.isEmpty ||
        seq < 1 ||
        owner.isEmpty ||
        senderId == selfAccountId ||
        kindWire == 'flash') {
      return null;
    }
    final intent = _messageIntent(
      owner: owner,
      conversationId: conversationId,
      seq: seq,
      messageId: messageId,
      revision: revision,
      kindWire: kindWire,
      body: body,
      conversationTitle: conversationTitle,
      locked: locked,
      hideNotificationBody: hideNotificationBody,
      unread: unread,
    );
    return _ledger.onEdit(intent, inCurrentConversation: inCurrentConversation);
  }

  /// Marks a message recalled (terminal) and cancels its displayed row.
  NotificationEffect? onRecall({
    required String conversationId,
    required int seq,
    int revision = 0,
  }) => _ledger.onRecall(
    conversationId: conversationId,
    seq: seq,
    revision: revision,
  );

  /// Advances the read floor and returns cancels for covered rows.
  List<NotificationEffect> onRead(String conversationId, int readSeq) =>
      _ledger.onRead(conversationId, readSeq);

  /// R3/G5: cancels task-channel rows by row key (approval handled, resume
  /// offer retired or a stale background row).
  List<NotificationEffect> cancelTaskRows(Set<String> rowKeys) =>
      _ledger.cancelTaskRows(rowKeys);

  /// Switches the active account; cancels every row of the old account.
  List<NotificationEffect> setAccount(String? accountId) =>
      _ledger.setAccount(accountId);

  /// Toggles Agent task notifications; disabling cancels task rows and moves
  /// them to the task page.
  List<NotificationEffect> setAgentNotificationsEnabled(bool enabled) =>
      _ledger.setAgentNotificationsEnabled(enabled);

  /// Forgets one conversation's watermark, read floor and rows.
  void forgetConversation(String conversationId) =>
      _ledger.forgetConversation(conversationId);

  /// Drops every row and every piece of per-account state.
  void reset() => _ledger.reset();

  NotificationIntent _messageIntent({
    required String owner,
    required String conversationId,
    required int seq,
    required String messageId,
    required int revision,
    required String kindWire,
    required Map<String, Object?> body,
    required String conversationTitle,
    required bool locked,
    required bool hideNotificationBody,
    required int unread,
  }) {
    final channel = channelForMessageSource(body['source']);
    final source = body['source'];
    return NotificationIntent(
      channel: channel,
      accountId: owner,
      dedupeKey: messageDedupeKey(owner, conversationId, seq),
      revision: revision < 0 ? 0 : revision,
      target: NotificationTarget.conversation(
        conversationId: conversationId,
        messageId: messageId,
        seq: seq,
      ),
      title: boundedText(conversationTitle, maxTitleLength),
      body: messageNotificationBody(
        kindWire: kindWire,
        body: body,
        locked: locked,
        hideNotificationBody: hideNotificationBody,
        maxLength: maxBodyLength,
      ),
      unread: unread.clamp(1, 9999),
      source: source is String ? source : '',
      agentNotification: channel == NotificationChannel.task,
    );
  }
}
