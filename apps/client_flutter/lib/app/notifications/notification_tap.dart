/// R3/N1 notification tap target and open request.
///
/// Pure Dart. A tap consumed by the Android bridge (cold start or
/// `onNewIntent`) becomes a [NotificationTapTarget]; the runtime publishes a
/// [NotificationOpenRequest] that the shell turns into the same navigation as
/// a normal conversation select, and the chat pane uses to locate the tapped
/// message.
library;

import 'notification_intent.dart';

/// One consumed notification tap.
///
/// R3/G5 adds task-channel rows (`task:run:<runId>`, `task:schedule:<slotId>`).
/// A task tap never carries a conversation and never enables the DSH runtime:
/// it recalls the same run/schedule for the recovery coordinator.
class NotificationTapTarget {
  const NotificationTapTarget({
    required this.conversationId,
    this.messageId = '',
    this.seq = 0,
    this.accountId = '',
    this.channel,
    this.targetKind = '',
    this.runId = '',
    this.scheduleId = '',
    this.sessionId = '',
    this.rowKey = '',
    this.intentKey = '',
    this.revision = 0,
  });

  /// Accepts the legacy `conversationId` string payload, the N1 map and the
  /// G5 task-row map (which has no conversation).
  static NotificationTapTarget? fromPlatformPayload(Object? payload) {
    if (payload is String) {
      if (payload.isEmpty) return null;
      return NotificationTapTarget(conversationId: payload);
    }
    if (payload is! Map) return null;
    final targetKind = payload['targetKind'];
    final isTask = targetKind == 'task_run' || targetKind == 'task_schedule';
    if (isTask) {
      final runId = payload['runId'];
      final scheduleId = payload['scheduleId'];
      final sessionId = payload['sessionId'];
      final accountId = payload['accountId'];
      final rowKey = payload['rowKey'];
      final intentKey = payload['intentKey'];
      final revision = payload['revision'];
      return NotificationTapTarget(
        conversationId: '',
        accountId: accountId is String ? accountId : '',
        channel: NotificationChannel.task,
        targetKind: targetKind,
        runId: runId is String ? runId : '',
        scheduleId: scheduleId is String ? scheduleId : '',
        sessionId: sessionId is String ? sessionId : '',
        rowKey: rowKey is String ? rowKey : '',
        intentKey: intentKey is String ? intentKey : '',
        revision: revision is int && revision > 0 ? revision : 0,
      );
    }
    final conversationId = payload['conversationId'];
    if (conversationId is! String || conversationId.isEmpty) return null;
    final messageId = payload['messageId'];
    final seq = payload['seq'];
    final accountId = payload['accountId'];
    final channel = payload['channel'];
    return NotificationTapTarget(
      conversationId: conversationId,
      messageId: messageId is String ? messageId : '',
      seq: seq is int && seq > 0 ? seq : 0,
      accountId: accountId is String ? accountId : '',
      channel: channel is String ? NotificationChannel.fromWire(channel) : null,
    );
  }

  final String conversationId;
  final String messageId;
  final int seq;

  /// Account the notification row belonged to; empty when the native side did
  /// not record one (older rows). A non-empty value that does not match the
  /// current account makes the tap stale.
  final String accountId;

  final NotificationChannel? channel;

  /// G5 task target: `task_run`, `task_schedule`, or empty for conversation rows.
  final String targetKind;
  final String runId;
  final String scheduleId;
  final String sessionId;
  final String rowKey;
  final String intentKey;
  final int revision;

  bool get hasLocate => messageId.isNotEmpty && seq > 0;

  /// True for a G5 Agent task row tap (never a conversation navigation).
  bool get isTask => targetKind == 'task_run' || targetKind == 'task_schedule';
}

/// One published request to open a tapped conversation and locate its message.
class NotificationOpenRequest {
  const NotificationOpenRequest({
    required this.conversationId,
    required this.revision,
    this.messageId = '',
    this.seq = 0,
  });

  final String conversationId;

  /// Monotonic revision; the shell and chat pane consume each request once.
  final int revision;

  final String messageId;
  final int seq;

  bool get hasLocate => messageId.isNotEmpty && seq > 0;
}
