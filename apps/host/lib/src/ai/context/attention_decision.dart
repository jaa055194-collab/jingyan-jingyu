/// Model-neutral attention decision contract shared by replies and schedulers.
library;

enum AttentionChoice { continueActivity, deferActivity, abandonActivity, unknown }

enum AttentionProgress { observed, unknown }

final class AttentionTurn {
  AttentionTurn({
    required this.ownerId,
    required this.aiProfileId,
    required this.aiAccountId,
    required this.triggerId,
    required this.capturedAt,
    required this.authEpoch,
    required this.actionId,
    required this.activity,
    required this.previousVersion,
    required this.previousWorldRevision,
    required List<String> evidenceRefs,
    required List<String> progressRefs,
  }) : evidenceRefs = List<String>.unmodifiable(evidenceRefs),
       progressRefs = List<String>.unmodifiable(progressRefs);

  final String ownerId;
  final String aiProfileId;
  final String aiAccountId;
  final String triggerId;
  final DateTime capturedAt;
  final int authEpoch;
  final String actionId;
  final String activity;
  final int previousVersion;
  final int previousWorldRevision;
  final List<String> evidenceRefs;
  final List<String> progressRefs;
}

final class AttentionDecision {
  AttentionDecision({
    required this.ownerId,
    required this.aiProfileId,
    required this.triggerId,
    required this.replyMessageId,
    required this.choice,
    required this.reason,
    required this.progress,
    required this.actionId,
    required this.activity,
    required this.authEpoch,
    required this.previousVersion,
    required this.version,
    required this.worldRevision,
    required this.decidedAt,
    required List<String> evidenceRefs,
    required List<String> progressRefs,
  }) : evidenceRefs = List<String>.unmodifiable(evidenceRefs),
       progressRefs = List<String>.unmodifiable(progressRefs);

  final String ownerId;
  final String aiProfileId;
  final String triggerId;
  final String replyMessageId;
  final AttentionChoice choice;
  final String reason;
  final AttentionProgress progress;
  final String actionId;
  final String activity;
  final int authEpoch;
  final int previousVersion;
  final int version;
  final int worldRevision;
  final DateTime decidedAt;
  final List<String> evidenceRefs;
  final List<String> progressRefs;

  Map<String, Object?> toJson() => <String, Object?>{
    'schema': 1,
    'triggerId': triggerId,
    'replyMessageId': replyMessageId,
    'choice': choiceWire(choice),
    'reason': reason,
    'progress': progress.name,
    'actionId': actionId,
    'activity': activity,
    'authEpoch': authEpoch,
    'previousVersion': previousVersion,
    'activityVersion': version,
    'worldRevision': worldRevision,
    'decidedAt': decidedAt.toUtc().toIso8601String(),
    'evidenceRefs': evidenceRefs,
    'progressRefs': progressRefs,
  };
}

String choiceWire(AttentionChoice choice) => switch (choice) {
  AttentionChoice.continueActivity => 'continue',
  AttentionChoice.deferActivity => 'defer',
  AttentionChoice.abandonActivity => 'abandon',
  AttentionChoice.unknown => 'unknown',
};

/// Scheduler-facing consumption result. The recorded choice, progress state and
/// evidence refs are preserved verbatim; only `canContinueExisting` is derived,
/// and even that never authorizes starting or restarting an activity.
final class AttentionSchedulingResult {
  const AttentionSchedulingResult(this.decision);

  final AttentionDecision decision;

  AttentionChoice get choice => decision.choice;
  AttentionProgress get progress => decision.progress;
  int get version => decision.version;
  int get previousVersion => decision.previousVersion;
  List<String> get evidenceRefs => decision.evidenceRefs;
  List<String> get progressRefs => decision.progressRefs;

  /// True only for a recorded `continue` backed by observed real progress.
  /// `defer`, `abandon`, `unknown`, and an unverified continue are all ineligible.
  bool get canContinueExisting =>
      decision.choice == AttentionChoice.continueActivity &&
      decision.progress == AttentionProgress.observed;
}

/// Durable idempotence and scheduler read port. Replaying a decision must never
/// execute, resume or restart an activity.
abstract interface class AttentionDecisionJournal {
  Future<AttentionDecision?> find({
    required String ownerId,
    required String aiProfileId,
    required String triggerId,
  });

  Future<AttentionDecision?> latestForActivity({
    required String ownerId,
    required String aiProfileId,
    required String actionId,
  });

  Future<AttentionDecision> record(AttentionDecision decision);
}

/// Narrow observer hook, kept in neutral context to avoid a brain→attention
/// module edge. The concrete loop is installed by composition.
abstract interface class OwnerReplyAttentionHook {
  Future<AttentionTurn?> beforeOwnerReply({
    required String ownerId,
    required String aiProfileId,
    required String aiAccountId,
    required String triggerId,
  });

  Future<AttentionDecision> afterOwnerReplyCommitted(
    AttentionTurn turn, {
    required String replyMessageId,
  });
}
