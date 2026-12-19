/// R3/N1 notification-intent ledger.
///
/// Pure state machine behind every system notification row. It owns the dedupe
/// key -> maximum revision table, terminal recalls, the per-conversation read
/// floor, live rows, task-page intents and the active account scope. It never
/// talks to Flutter, the host or the platform bridge.
library;

import 'notification_intent.dart';

class NotificationLedger {
  NotificationLedger({this.agentNotificationsEnabled = true});

  /// Bounded in-memory task-page inbox; G5 renders it on the Agent task page.
  static const int maxTaskPageIntents = 50;

  String? _accountId;
  bool _accountBound = false;
  bool agentNotificationsEnabled;
  final Map<String, int> _maxRevision = {};
  final Set<String> _recalled = {};
  final Map<String, int> _readThrough = {};
  final Map<String, int> _messageWatermark = {};
  final Map<String, NotificationRow> _rows = {};
  final List<NotificationIntent> _taskPageIntents = [];

  String? get accountId => _accountId;

  List<NotificationRow> get activeRows =>
      List<NotificationRow>.unmodifiable(_rows.values);

  List<NotificationIntent> get taskPageIntents =>
      List<NotificationIntent>.unmodifiable(_taskPageIntents);

  bool isRecalled(String dedupeKey) => _recalled.contains(dedupeKey);

  int? maxRevisionFor(String dedupeKey) => _maxRevision[dedupeKey];

  int readThroughFor(String conversationId) => _readThrough[conversationId] ?? 0;

  /// Admits one intent and decides where it may surface.
  ///
  /// [appForeground] is true while the app is visible (S1: no system row in
  /// the foreground); [systemAllowed] is false when the platform cannot post
  /// (permission denied, non-Android, channel blocked); [inCurrentConversation]
  /// is true only while the intent's own conversation is actually on screen
  /// (当前会话免弹).
  NotificationDecision admit(
    NotificationIntent intent, {
    required bool appForeground,
    bool systemAllowed = true,
    bool inCurrentConversation = false,
  }) {
    if (intent.dedupeKey.isEmpty ||
        intent.revision < 0 ||
        intent.accountId.isEmpty) {
      return const NotificationDecision(
        route: NotificationRoute.suppressed,
        accepted: false,
        suppression: NotificationSuppression.invalid,
      );
    }
    // The first intent of a fresh center binds the account; runtime binds it
    // explicitly from the published session before any row can arrive. After
    // an explicit setAccount(null) (logout) nothing auto-binds again.
    if (!_accountBound) {
      _accountId = intent.accountId;
      _accountBound = true;
    }
    if (intent.accountId != _accountId) {
      return NotificationDecision(
        route: NotificationRoute.suppressed,
        accepted: false,
        suppression: NotificationSuppression.accountMismatch,
        intent: intent,
      );
    }
    if (_recalled.contains(intent.dedupeKey)) {
      return NotificationDecision(
        route: NotificationRoute.suppressed,
        accepted: false,
        suppression: NotificationSuppression.recalled,
        intent: intent,
      );
    }
    final seenRevision = _maxRevision[intent.dedupeKey];
    if (seenRevision != null && intent.revision <= seenRevision) {
      return NotificationDecision(
        route: NotificationRoute.suppressed,
        accepted: false,
        suppression: seenRevision == intent.revision
            ? NotificationSuppression.duplicate
            : NotificationSuppression.staleRevision,
        intent: intent,
      );
    }

    final conversationId = intent.target.conversationId;
    final seq = intent.target.seq;
    final watermark = conversationId == null
        ? 0
        : (_messageWatermark[conversationId] ?? 0);
    if (conversationId != null && seq > 0 && seq < watermark) {
      // An older message arriving after a newer one was already considered is
      // recorded for dedupe but must never replace the newer notification.
      _maxRevision[intent.dedupeKey] = intent.revision;
      return NotificationDecision(
        route: NotificationRoute.suppressed,
        accepted: false,
        suppression: NotificationSuppression.olderSeq,
        intent: intent,
      );
    }
    if (conversationId != null &&
        seq > 0 &&
        seq == watermark &&
        !_maxRevision.containsKey(intent.dedupeKey)) {
      // The seq was already considered as a row that never got an intent key
      // (own or flash row): one seq can never notify twice.
      return NotificationDecision(
        route: NotificationRoute.suppressed,
        accepted: false,
        suppression: NotificationSuppression.duplicate,
        intent: intent,
      );
    }

    _maxRevision[intent.dedupeKey] = intent.revision;
    if (conversationId != null && seq > watermark) {
      _messageWatermark[conversationId] = seq;
    }

    if (conversationId != null &&
        seq > 0 &&
        seq <= (_readThrough[conversationId] ?? 0)) {
      return NotificationDecision(
        route: NotificationRoute.suppressed,
        accepted: true,
        suppression: NotificationSuppression.readThrough,
        intent: intent,
      );
    }

    if (intent.channel == NotificationChannel.task &&
        !agentNotificationsEnabled) {
      _recordTaskPage(intent);
      return NotificationDecision(
        route: NotificationRoute.taskPage,
        accepted: true,
        suppression: NotificationSuppression.agentNotificationsOff,
        intent: intent,
      );
    }

    if (inCurrentConversation) {
      return NotificationDecision(
        route: NotificationRoute.suppressed,
        accepted: true,
        suppression: NotificationSuppression.currentConversation,
        intent: intent,
      );
    }

    if (appForeground) {
      return NotificationDecision(
        route: NotificationRoute.suppressed,
        accepted: true,
        suppression: NotificationSuppression.foreground,
        intent: intent,
      );
    }

    if (!systemAllowed) {
      return NotificationDecision(
        route: NotificationRoute.suppressed,
        accepted: true,
        suppression: NotificationSuppression.permissionDenied,
        intent: intent,
      );
    }

    final existing = _rows[intent.rowKey];
    if (existing != null &&
        existing.intent.dedupeKey != intent.dedupeKey &&
        conversationId != null &&
        existing.intent.target.conversationId == conversationId &&
        existing.intent.target.seq > seq) {
      return NotificationDecision(
        route: NotificationRoute.suppressed,
        accepted: true,
        suppression: NotificationSuppression.olderSeq,
        intent: intent,
      );
    }
    _rows[intent.rowKey] = NotificationRow(rowKey: intent.rowKey, intent: intent);
    return NotificationDecision(
      route: NotificationRoute.system,
      accepted: true,
      effect: NotificationEffect.show(intent),
      intent: intent,
    );
  }

  /// Self and flash rows never notify, but they still advance the per-
  /// conversation watermark so a later catch-up never replays them.
  void noteSuppressedMessage(String conversationId, int seq) {
    if (conversationId.isEmpty || seq < 1) return;
    final watermark = _messageWatermark[conversationId] ?? 0;
    if (seq > watermark) _messageWatermark[conversationId] = seq;
  }

  /// Applies a higher revision of a message that already has a live row.
  ///
  /// Only the message currently displayed by the row may update it; an edit to
  /// any other message (or a stale/lower revision) never rewrites the row and
  /// never advances the dedupe revision, so the first real delivery of an
  /// edited message can still notify with its effective body.
  NotificationEffect? onEdit(
    NotificationIntent intent, {
    bool inCurrentConversation = false,
  }) {
    if (intent.dedupeKey.isEmpty ||
        intent.accountId.isEmpty ||
        intent.accountId != _accountId ||
        _recalled.contains(intent.dedupeKey)) {
      return null;
    }
    final row = _rows[intent.rowKey];
    if (row == null) return null;
    if (row.intent.dedupeKey != intent.dedupeKey) return null;
    if (intent.revision <= row.intent.revision) return null;
    if (inCurrentConversation) return null;
    final conversationId = intent.target.conversationId;
    if (conversationId != null &&
        intent.target.seq > 0 &&
        intent.target.seq <= (_readThrough[conversationId] ?? 0)) {
      return null;
    }
    if (intent.channel == NotificationChannel.task &&
        !agentNotificationsEnabled) {
      return null;
    }
    _maxRevision[intent.dedupeKey] = intent.revision;
    _rows[intent.rowKey] = NotificationRow(rowKey: intent.rowKey, intent: intent);
    return NotificationEffect.show(intent, silent: true);
  }

  /// Marks one message recalled (terminal) and cancels its row when displayed.
  ///
  /// A recall is terminal: any later non-recall revision for the same message
  /// is ignored by [admit] and [onEdit]. A recall for an older message never
  /// cancels the row of a newer message in the same conversation.
  NotificationEffect? onRecall({
    required String conversationId,
    required int seq,
    int revision = 0,
  }) {
    final accountId = _accountId;
    if (accountId == null || conversationId.isEmpty || seq < 1) return null;
    final key = messageDedupeKey(accountId, conversationId, seq);
    _recalled.add(key);
    final seen = _maxRevision[key];
    if (seen == null || revision > seen) _maxRevision[key] = revision;
    _taskPageIntents.removeWhere((intent) => intent.dedupeKey == key);
    NotificationEffect? cancel;
    for (final entry in _rows.entries.toList()) {
      final intent = entry.value.intent;
      final matches =
          intent.dedupeKey == key ||
          (intent.target.conversationId == conversationId &&
              intent.target.seq == seq);
      if (!matches) continue;
      _rows.remove(entry.key);
      cancel = NotificationEffect.cancel(
        rowKey: entry.key,
        conversationId: conversationId,
        cancelReason: NotificationCancelReason.recalled,
        channel: entry.value.channel,
      );
    }
    return cancel;
  }

  /// R3/G5: cancels task-channel rows by their N1 row key (approval handled,
  /// resume offer retired, or a stale row posted by a background pass).
  /// Removing a row never replays it; a strictly newer revision may still
  /// notify the same business object later.
  List<NotificationEffect> cancelTaskRows(Set<String> rowKeys) {
    if (rowKeys.isEmpty) return const [];
    final cancels = <NotificationEffect>[];
    for (final key in rowKeys) {
      final row = _rows.remove(key);
      if (row == null) continue;
      cancels.add(
        NotificationEffect.cancel(
          rowKey: key,
          conversationId: row.intent.target.conversationId,
          cancelReason: NotificationCancelReason.recalled,
          channel: row.channel,
        ),
      );
    }
    _taskPageIntents.removeWhere((intent) => rowKeys.contains(intent.rowKey));
    return cancels;
  }

  /// Advances the read floor for [conversationId] and cancels covered rows.
  ///
  /// The floor is monotonic. Rows for newer messages (seq above [readSeq])
  /// stay; intents for messages at or below the floor are suppressed even when
  /// they arrive later (read bound before message).
  List<NotificationEffect> onRead(String conversationId, int readSeq) {
    if (conversationId.isEmpty || readSeq < 1) return const [];
    final previous = _readThrough[conversationId] ?? 0;
    if (readSeq > previous) _readThrough[conversationId] = readSeq;
    final cancels = <NotificationEffect>[];
    for (final entry in _rows.entries.toList()) {
      final target = entry.value.intent.target;
      if (target.conversationId == conversationId &&
          target.seq > 0 &&
          target.seq <= readSeq) {
        _rows.remove(entry.key);
        cancels.add(
          NotificationEffect.cancel(
            rowKey: entry.key,
            conversationId: conversationId,
            cancelReason: NotificationCancelReason.read,
            channel: entry.value.channel,
          ),
        );
      }
    }
    return cancels;
  }

  /// Switches the active account. Rows of the previous account are returned as
  /// cancels and every piece of per-account state is dropped.
  List<NotificationEffect> setAccount(String? accountId) {
    if (_accountBound && _accountId == accountId) return const [];
    final cancels = <NotificationEffect>[
      for (final row in _rows.values)
        NotificationEffect.cancel(
          rowKey: row.rowKey,
          conversationId: row.intent.target.conversationId,
          cancelReason: NotificationCancelReason.accountChanged,
          channel: row.channel,
        ),
    ];
    _accountId = accountId;
    _accountBound = true;
    _maxRevision.clear();
    _recalled.clear();
    _readThrough.clear();
    _messageWatermark.clear();
    _rows.clear();
    _taskPageIntents.clear();
    return cancels;
  }

  /// Toggles Agent task notifications. Turning them off cancels existing task
  /// rows and moves them to the task page; turning them back on never replays
  /// old task intents as system notifications.
  List<NotificationEffect> setAgentNotificationsEnabled(bool enabled) {
    if (agentNotificationsEnabled == enabled) return const [];
    agentNotificationsEnabled = enabled;
    if (enabled) return const [];
    final cancels = <NotificationEffect>[];
    for (final entry in _rows.entries.toList()) {
      if (entry.value.intent.channel != NotificationChannel.task) continue;
      _rows.remove(entry.key);
      _recordTaskPage(entry.value.intent);
      cancels.add(
        NotificationEffect.cancel(
          rowKey: entry.key,
          conversationId: entry.value.intent.target.conversationId,
          cancelReason: NotificationCancelReason.agentNotificationsOff,
          channel: entry.value.channel,
        ),
      );
    }
    return cancels;
  }

  /// Forgets one conversation's watermark, read floor and rows.
  void forgetConversation(String conversationId) {
    _messageWatermark.remove(conversationId);
    _readThrough.remove(conversationId);
    _rows.removeWhere(
      (_, row) => row.intent.target.conversationId == conversationId,
    );
  }

  /// Drops every row and every piece of per-account state. The Agent
  /// notification preference is a device setting and is kept.
  void reset() {
    _accountId = null;
    _accountBound = false;
    _maxRevision.clear();
    _recalled.clear();
    _readThrough.clear();
    _messageWatermark.clear();
    _rows.clear();
    _taskPageIntents.clear();
  }

  void _recordTaskPage(NotificationIntent intent) {
    _taskPageIntents.removeWhere(
      (existing) => existing.dedupeKey == intent.dedupeKey,
    );
    _taskPageIntents.insert(0, intent);
    while (_taskPageIntents.length > maxTaskPageIntents) {
      _taskPageIntents.removeLast();
    }
  }
}
