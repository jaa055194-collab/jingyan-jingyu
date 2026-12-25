/// Neutral, read-only activity evidence shared by presence and attention.
///
/// The composition root adapts the authoritative world action service to these
/// DTOs. No type in this file can execute, resume or restart an activity.
library;

/// The host action service's current (or latest terminal) authoritative state.
final class CurrentActivityEvidence {
  const CurrentActivityEvidence({
    required this.actionId,
    required this.activity,
    required this.state,
    required this.phase,
    required this.currentActivity,
    required this.publicLabel,
    required this.performing,
    required this.redacted,
    required this.revision,
    required this.windowStart,
    required this.windowEnd,
    required this.actingAt,
    required this.updatedAt,
    this.reasonCode,
  });

  final String actionId;
  final String activity;
  final String state;
  final String phase;
  final String? currentActivity;
  final String? publicLabel;
  final bool performing;
  final bool redacted;
  final int revision;
  final DateTime? windowStart;
  final DateTime? windowEnd;
  final DateTime? actingAt;
  final DateTime updatedAt;
  final String? reasonCode;

  String get stableSourceId => 'action:$actionId';

  /// Only a matching, actually-acting action inside its declared window may be
  /// described as happening now. Reserved plans and terminal revisions fail
  /// closed; timestamps from the future are not evidence.
  bool isCurrentAt(DateTime now) {
    final start = windowStart;
    final end = windowEnd;
    final acting = actingAt;
    return actionId.isNotEmpty &&
        activity.isNotEmpty &&
        state == 'acting' &&
        phase == 'acting' &&
        performing &&
        currentActivity == activity &&
        start != null &&
        end != null &&
        end.isAfter(start) &&
        !now.isBefore(start) &&
        now.isBefore(end) &&
        acting != null &&
        !acting.isAfter(now) &&
        !updatedAt.isAfter(now) &&
        revision > 0;
  }
}

/// Latest per-operation revision returned by `WorldActionProjection.project()`.
final class PresenceActionEvidence {
  const PresenceActionEvidence({
    required this.stableSourceId,
    required this.operation,
    required this.activity,
    required this.state,
    required this.sourceRevision,
    required this.instanceSeq,
    required this.occurredAt,
  });

  final String stableSourceId;
  final String operation;
  final String activity;
  final String state;
  final int sourceRevision;
  final int instanceSeq;
  final DateTime occurredAt;

  String get evidenceRef => 'world/$stableSourceId@$sourceRevision';
}

/// A durable `activity_log` row. It is evidence of elapsed host activity, not a
/// plan and not a fabricated percentage or artifact.
final class ActivityProgressEvidence {
  const ActivityProgressEvidence({
    required this.id,
    required this.activity,
    required this.occurredAt,
  });

  final String id;
  final String activity;
  final DateTime occurredAt;

  String get evidenceRef => 'activity_log:$id';
}

/// One consistent post-capture read for the minimal attention loop.
final class AttentionEvidenceSnapshot {
  AttentionEvidenceSnapshot({
    required this.authorized,
    required this.authEpoch,
    required this.current,
    List<PresenceActionEvidence> actions = const [],
    List<ActivityProgressEvidence> progress = const [],
  }) : actions = List<PresenceActionEvidence>.unmodifiable(actions),
       progress = List<ActivityProgressEvidence>.unmodifiable(progress);

  final bool authorized;
  final int authEpoch;
  final CurrentActivityEvidence? current;
  final List<PresenceActionEvidence> actions;
  final List<ActivityProgressEvidence> progress;
}

/// Presence-only current authoritative activity lookup.
abstract interface class ActivityEvidencePort {
  Future<CurrentActivityEvidence?> current({
    required String ownerId,
    required String aiProfileId,
    required String aiAccountId,
  });
}

/// Attention-only evidence lookup. Implementations re-read all fields on every
/// call; the decision journal, rather than a mutable scheduler, supplies idem-
/// potence for repeated reply callbacks.
abstract interface class AttentionEvidencePort {
  Future<AttentionEvidenceSnapshot> read({
    required String ownerId,
    required String aiProfileId,
    required String aiAccountId,
  });
}
