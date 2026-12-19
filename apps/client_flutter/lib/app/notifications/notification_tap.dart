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
class NotificationTapTarget {
  const NotificationTapTarget({
    required this.conversationId,
    this.messageId = '',
    this.seq = 0,
    this.accountId = '',
    this.channel,
  });

  /// Accepts the legacy `conversationId` string payload and the N1 map.
  static NotificationTapTarget? fromPlatformPayload(Object? payload) {
    if (payload is String) {
      if (payload.isEmpty) return null;
      return NotificationTapTarget(conversationId: payload);
    }
    if (payload is! Map) return null;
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

  bool get hasLocate => messageId.isNotEmpty && seq > 0;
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
