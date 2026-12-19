/// R3/N1 message notification formatting and channel classification.
///
/// Pure Dart helpers shared by [NotificationIntentCenter] and the S1
/// compatibility gate. No Flutter, platform or host imports.
library;

import 'notification_intent.dart';

const int defaultMaxTitleLength = 64;
const int defaultMaxBodyLength = 160;

/// Host provenance for messages the owner did not ask for in the open chat:
/// AI proactive sends (`mp_`), rule greetings (`rg_`), scheduled agent
/// deliveries (`schdlv_`) and Agent write-backs (`agent_`). Their text must
/// never be previewed.
const Set<String> neutralMessageSources = {
  'owner_model_proactive',
  'owner_rule_greeting',
  'scheduled',
  'agent',
};

/// Maps one host message source onto its product notification channel.
///
/// Ordinary messages and ordinary AI replies use [NotificationChannel.normal];
/// rule greetings and model-initiated proactive sends use
/// [NotificationChannel.proactive]; scheduled deliveries and Agent write-backs
/// use [NotificationChannel.task] (gated by the Agent notification switch).
NotificationChannel channelForMessageSource(Object? source) {
  if (source == 'owner_model_proactive' || source == 'owner_rule_greeting') {
    return NotificationChannel.proactive;
  }
  if (source == 'scheduled' || source == 'agent') {
    return NotificationChannel.task;
  }
  return NotificationChannel.normal;
}

bool isNeutralMessageSource(Object? source) =>
    source is String && neutralMessageSources.contains(source);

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

/// Bounded, privacy-safe preview of one message body.
///
/// Neutral sources (proactive, scheduled, Agent) always show 「新消息」;
/// non-text kinds use a bounded placeholder instead of inventing text; a text
/// body that is not a non-empty string never leaks a raw map.
String messagePreview(String kindWire, Map<String, Object?> body) {
  if (isNeutralMessageSource(body['source'])) return '新消息';
  if (kindWire == 'text') {
    final text = body['text'];
    if (text is String) {
      final bounded = boundedText(text, defaultMaxBodyLength);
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

/// Final notification body after the lock + hide-body rule and length bound.
String messageNotificationBody({
  required String kindWire,
  required Map<String, Object?> body,
  required bool locked,
  required bool hideNotificationBody,
  required int maxLength,
}) {
  final preview = messagePreview(kindWire, body);
  final visibleBody = locked && hideNotificationBody ? '新消息' : preview;
  return boundedText(visibleBody, maxLength);
}

/// The S1 message-notification candidate shape, kept as a compatibility view
/// over the unified intent model. New code uses [NotificationIntent] directly.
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

  /// The S1 `jingyu/platform.showMessageNotification` payload (four fields).
  Map<String, Object?> toPlatformPayload() => {
    'conversationId': conversationId,
    'title': title,
    'body': body,
    'unreadCount': unread,
  };
}
