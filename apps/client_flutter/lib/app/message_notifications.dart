/// Compatibility export for the R3/N1 notification modules.
///
/// The S1 message-only gate now lives under `notifications/` as the unified
/// [NotificationIntentCenter] (also aliased as [MessageNotificationGate] for
/// older callers). Importing this library keeps the old symbols available:
/// [boundedText], [MessageNotificationCandidate] and the gate/center.
library;

export 'notifications/notification_center.dart';
export 'notifications/notification_intent.dart';
export 'notifications/notification_policy.dart';
