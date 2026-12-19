/// R3/N1 unified notification intent model.
///
/// Pure Dart: no Flutter, platform or host imports. Every notification-worthy
/// event is normalized into one [NotificationIntent] carrying its account
/// scope, product channel, stable dedupe key, maximum revision and click
/// target. The ledger and policy decide whether that intent may surface as a
/// system notification, only on the task page, or not at all.
library;

/// The five product notification channels.
///
/// The wire names are part of the Android bridge contract (`channel` in the
/// `jingyu/platform` notification payload); the Android channel ids are the
/// stable system channel ids the native side creates.
enum NotificationChannel {
  normal('normal', 'jingyu_messages', '新消息'),
  proactive('proactive', 'jingyu_proactive', 'AI 主动消息'),
  call('call', 'jingyu_calls', '来电与未接来电'),
  task('task', 'jingyu_tasks', 'Agent 任务'),
  persistent('persistent', 'jingyu_connection', '连接保活');

  const NotificationChannel(this.wire, this.androidChannelId, this.label);

  /// Stable wire name shared with the Android bridge and tests.
  final String wire;

  /// Android `NotificationChannel` id owned by this product channel.
  final String androidChannelId;

  /// User-visible channel label used by the Android system settings screen.
  final String label;

  static NotificationChannel fromWire(Object? value) {
    for (final channel in values) {
      if (channel.wire == value) return channel;
    }
    return NotificationChannel.normal;
  }
}

/// Where an accepted intent is allowed to surface.
enum NotificationRoute {
  /// The Android system notification surface (in-place row update).
  system,

  /// Only the in-app Agent task page; never a system notification.
  taskPage,

  /// Not surfaced anywhere (duplicate, stale, suppressed or already read).
  suppressed,
}

/// Why an intent did not become a system notification. Diagnostics only; the
/// reason is never shown to a user.
enum NotificationSuppression {
  invalid,
  accountMismatch,
  duplicate,
  staleRevision,
  olderSeq,
  recalled,
  readThrough,
  self,
  flash,
  foreground,
  currentConversation,
  agentNotificationsOff,
  permissionDenied,
}

/// What a click on the notification should open.
enum NotificationTargetKind {
  conversation('conversation'),
  taskSchedule('task_schedule'),
  taskRun('task_run'),
  call('call'),
  none('none');

  const NotificationTargetKind(this.wire);

  final String wire;

  static NotificationTargetKind fromWire(Object? value) {
    for (final kind in values) {
      if (kind.wire == value) return kind;
    }
    return NotificationTargetKind.none;
  }
}

/// The click target of one notification intent.
///
/// Message intents target a conversation and carry the message identity for
/// click-to-locate. Agent task intents target a schedule or run on the task
/// page; call and persistent intents have no in-app conversation target.
class NotificationTarget {
  const NotificationTarget.conversation({
    required String this.conversationId,
    this.messageId = '',
    this.seq = 0,
  }) : kind = NotificationTargetKind.conversation,
       scheduleId = '',
       runId = '',
       callId = '';

  const NotificationTarget.taskSchedule(this.scheduleId)
    : kind = NotificationTargetKind.taskSchedule,
      conversationId = null,
      messageId = '',
      seq = 0,
      runId = '',
      callId = '';

  const NotificationTarget.taskRun(this.runId)
    : kind = NotificationTargetKind.taskRun,
      conversationId = null,
      messageId = '',
      seq = 0,
      scheduleId = '',
      callId = '';

  const NotificationTarget.call(this.callId)
    : kind = NotificationTargetKind.call,
      conversationId = null,
      messageId = '',
      seq = 0,
      scheduleId = '',
      runId = '';

  const NotificationTarget.none()
    : kind = NotificationTargetKind.none,
      conversationId = null,
      messageId = '',
      seq = 0,
      scheduleId = '',
      runId = '',
      callId = '';

  final NotificationTargetKind kind;
  final String? conversationId;
  final String messageId;
  final int seq;
  final String scheduleId;
  final String runId;
  final String callId;

  /// Stable row key: one live row per channel and target surface.
  ///
  /// Message rows are separated per channel so a proactive or task delivery
  /// never overwrites the ordinary conversation row; the legacy ordinary row
  /// id on Android still hashes only the conversation id.
  String rowKeyFor(NotificationChannel channel) => switch (kind) {
    NotificationTargetKind.conversation => '${channel.wire}:$conversationId',
    NotificationTargetKind.taskSchedule => 'task:schedule:$scheduleId',
    NotificationTargetKind.taskRun => 'task:run:$runId',
    NotificationTargetKind.call => 'call:$callId',
    NotificationTargetKind.none => channel.wire,
  };

  Map<String, Object?> toPlatformPayload() => {
    'targetKind': kind.wire,
    'conversationId': conversationId ?? '',
    'messageId': messageId,
    'seq': seq,
    'scheduleId': scheduleId,
    'runId': runId,
    'callId': callId,
  };
}

/// One normalized notification intent.
///
/// Identity is `(accountId, channel, target, dedupeKey)`; [revision] is the
/// maximum revision of the business object (message revision, task attempt,
/// call state). A lower or equal revision for the same [dedupeKey] is stale.
class NotificationIntent {
  const NotificationIntent({
    required this.channel,
    required this.accountId,
    required this.dedupeKey,
    required this.revision,
    required this.target,
    required this.title,
    required this.body,
    required this.unread,
    this.source = '',
    this.agentNotification = false,
  });

  final NotificationChannel channel;
  final String accountId;

  /// Stable key of the business object this intent is about.
  final String dedupeKey;

  /// Maximum revision of that business object carried by this intent.
  final int revision;

  final NotificationTarget target;
  final String title;
  final String body;
  final int unread;

  /// Host message source for message intents; empty for other channels.
  final String source;

  /// Whether this intent is an Agent task notification (task channel).
  final bool agentNotification;

  String get rowKey => target.rowKeyFor(channel);

  String? get conversationId => target.conversationId;

  int get seq => target.seq;

  /// The exact `jingyu/platform.showMessageNotification` payload.
  ///
  /// The first four fields are the S1 contract (kept for older native builds
  /// and existing tests); the rest are the N1 intent fields.
  Map<String, Object?> toPlatformPayload() => {
    'conversationId': target.conversationId ?? '',
    'title': title,
    'body': body,
    'unreadCount': unread,
    'channel': channel.wire,
    'intentKey': dedupeKey,
    'revision': revision,
    'accountId': accountId,
    'messageId': target.messageId,
    'seq': target.seq,
    'targetKind': target.kind.wire,
    if (target.scheduleId.isNotEmpty) 'scheduleId': target.scheduleId,
    if (target.runId.isNotEmpty) 'runId': target.runId,
    if (target.callId.isNotEmpty) 'callId': target.callId,
  };
}

/// One live system-notification row.
class NotificationRow {
  const NotificationRow({required this.rowKey, required this.intent});

  final String rowKey;
  final NotificationIntent intent;

  NotificationChannel get channel => intent.channel;
}

enum NotificationEffectKind { show, cancel }

enum NotificationCancelReason { read, recalled, accountChanged, agentNotificationsOff }

/// One native side effect the runtime must apply.
class NotificationEffect {
  NotificationEffect.show(NotificationIntent this.intent, {this.silent = false})
    : kind = NotificationEffectKind.show,
      rowKey = intent.rowKey,
      conversationId = intent.target.conversationId,
      channel = intent.channel,
      cancelReason = null;

  NotificationEffect.cancel({
    required this.rowKey,
    required this.conversationId,
    required this.cancelReason,
    this.channel,
  }) : kind = NotificationEffectKind.cancel,
       intent = null,
       silent = true;

  final NotificationEffectKind kind;
  final String rowKey;
  final String? conversationId;

  /// Present for [NotificationEffectKind.cancel]: the channel whose row must
  /// be cleared. Null means every message row (account switch / logout).
  final NotificationChannel? channel;

  /// Present for [NotificationEffectKind.show].
  final NotificationIntent? intent;

  /// Present for [NotificationEffectKind.cancel].
  final NotificationCancelReason? cancelReason;

  /// An in-place edit update must not alert again.
  final bool silent;
}

/// The result of offering one intent to the center.
class NotificationDecision {
  const NotificationDecision({
    required this.route,
    required this.accepted,
    this.suppression,
    this.effect,
    this.intent,
  });

  final NotificationRoute route;

  /// Whether this intent was new enough to be recorded in the dedupe ledger.
  final bool accepted;

  final NotificationSuppression? suppression;
  final NotificationEffect? effect;
  final NotificationIntent? intent;

  bool get showsSystem =>
      route == NotificationRoute.system &&
      effect != null &&
      effect!.kind == NotificationEffectKind.show;
}

/// Stable dedupe key for one message in a conversation.
///
/// `seq` is stable for a message across edits and recalls (M2 revisions keep
/// the original seq), so recall-before-original and edits map to the same key
/// even when a recall frame carries no message id.
String messageDedupeKey(String accountId, String conversationId, int seq) =>
    'msg:$accountId:$conversationId:$seq';

/// Stable dedupe key for one Agent schedule occurrence.
String taskScheduleDedupeKey(
  String accountId,
  String scheduleId,
  String occurrence,
) => 'task:$accountId:schedule:$scheduleId:$occurrence';

/// Stable dedupe key for one Agent run.
String taskRunDedupeKey(String accountId, String runId) =>
    'task:$accountId:run:$runId';

/// Stable dedupe key for one call.
String callDedupeKey(String accountId, String callId) =>
    'call:$accountId:$callId';

/// Stable dedupe key for the single persistent row of one account.
String persistentDedupeKey(String accountId) => 'persistent:$accountId';
