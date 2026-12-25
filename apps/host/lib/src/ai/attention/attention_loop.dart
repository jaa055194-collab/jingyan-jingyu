import 'package:jingyu_core/jingyu_core.dart';

import '../context/activity_evidence.dart';
import '../context/attention_decision.dart';
import '../context/world_action_events.dart';

/// One minimal, read/decide/record attention loop. It has no activity start,
/// resume or restart API; the owner's complete reply always commits first.
final class AttentionLoop implements OwnerReplyAttentionHook {
  AttentionLoop({
    required AttentionEvidencePort evidence,
    required AttentionDecisionJournal journal,
    required Clock clock,
  }) : _evidence = evidence,
       _journal = journal,
       _clock = clock;

  final AttentionEvidencePort _evidence;
  final AttentionDecisionJournal _journal;
  final Clock _clock;

  @override
  Future<AttentionTurn?> beforeOwnerReply({
    required String ownerId,
    required String aiProfileId,
    required String aiAccountId,
    required String triggerId,
  }) async {
    if (await _journal.find(
          ownerId: ownerId,
          aiProfileId: aiProfileId,
          triggerId: triggerId,
        ) !=
        null) {
      return null;
    }
    final snapshot = await _evidence.read(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      aiAccountId: aiAccountId,
    );
    final current = snapshot.current;
    if (!snapshot.authorized || current == null) return null;
    final projected = _projectedFor(snapshot, current);
    if (projected == null) return null;
    final now = _clock.now().toUtc();
    final planned = projected.state == WorldActionEvidenceState.planned &&
        current.phase == 'beforeDeparture';
    final acting = projected.state == WorldActionEvidenceState.inProgress &&
        current.isCurrentAt(now);
    if (!planned && !acting) return null;
    return AttentionTurn(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      aiAccountId: aiAccountId,
      triggerId: triggerId,
      capturedAt: now,
      authEpoch: snapshot.authEpoch,
      actionId: current.actionId,
      activity: current.activity,
      previousVersion: projected.sourceRevision,
      previousWorldRevision: current.revision,
      evidenceRefs: [projected.evidenceRef],
      progressRefs: acting ? _progressRefs(snapshot, current, now) : const [],
    );
  }

  @override
  Future<AttentionDecision> afterOwnerReplyCommitted(
    AttentionTurn turn, {
    required String replyMessageId,
  }) async {
    final recorded = await _journal.find(
      ownerId: turn.ownerId,
      aiProfileId: turn.aiProfileId,
      triggerId: turn.triggerId,
    );
    if (recorded != null) return recorded;

    final snapshot = await _evidence.read(
      ownerId: turn.ownerId,
      aiProfileId: turn.aiProfileId,
      aiAccountId: turn.aiAccountId,
    );
    final now = _clock.now().toUtc();
    if (!snapshot.authorized) {
      return _record(
        turn,
        replyMessageId: replyMessageId,
        choice: AttentionChoice.abandonActivity,
        reason: 'authorization_revoked',
        progress: AttentionProgress.unknown,
        authEpoch: snapshot.authEpoch,
        version: turn.previousVersion,
        worldRevision: turn.previousWorldRevision,
        decidedAt: now,
        evidenceRefs: turn.evidenceRefs,
      );
    }

    final current = snapshot.current;
    final projected = _projectedFor(
      snapshot,
      current,
      actionId: turn.actionId,
      activity: turn.activity,
    );
    if (projected == null) {
      return _record(
        turn,
        replyMessageId: replyMessageId,
        choice: AttentionChoice.abandonActivity,
        reason: 'evidence_unavailable',
        progress: AttentionProgress.unknown,
        authEpoch: snapshot.authEpoch,
        version: turn.previousVersion,
        worldRevision: current?.revision ?? turn.previousWorldRevision,
        decidedAt: now,
        evidenceRefs: turn.evidenceRefs,
      );
    }

    final refs = [projected.evidenceRef];
    if (projected.state == WorldActionEvidenceState.planned) {
      return _record(
        turn,
        replyMessageId: replyMessageId,
        choice: AttentionChoice.unknown,
        reason: 'plan_without_progress',
        progress: AttentionProgress.unknown,
        authEpoch: snapshot.authEpoch,
        version: projected.sourceRevision,
        worldRevision: current?.revision ?? turn.previousWorldRevision,
        decidedAt: now,
        evidenceRefs: refs,
      );
    }
    if (projected.state != WorldActionEvidenceState.inProgress) {
      final replaced = current != null && current.actionId != turn.actionId;
      return _record(
        turn,
        replyMessageId: replyMessageId,
        choice: AttentionChoice.abandonActivity,
        reason: replaced
            ? 'replaced'
            : switch (projected.state) {
                WorldActionEvidenceState.completed => 'completed',
                WorldActionEvidenceState.resultUnknown => 'result_unknown',
                _ => current?.phase == 'cancelled' ? 'cancelled' : 'failed',
              },
        progress: AttentionProgress.unknown,
        authEpoch: snapshot.authEpoch,
        version: projected.sourceRevision,
        worldRevision: current?.revision ?? turn.previousWorldRevision,
        decidedAt: now,
        evidenceRefs: refs,
      );
    }
    if (current == null || current.actionId != turn.actionId) {
      return _record(
        turn,
        replyMessageId: replyMessageId,
        choice: AttentionChoice.abandonActivity,
        reason: current == null ? 'cancelled' : 'replaced',
        progress: AttentionProgress.unknown,
        authEpoch: snapshot.authEpoch,
        version: projected.sourceRevision,
        worldRevision: current?.revision ?? turn.previousWorldRevision,
        decidedAt: now,
        evidenceRefs: refs,
      );
    }
    if (!current.isCurrentAt(now)) {
      return _record(
        turn,
        replyMessageId: replyMessageId,
        choice: AttentionChoice.deferActivity,
        reason: 'activity_not_current',
        progress: AttentionProgress.unknown,
        authEpoch: snapshot.authEpoch,
        version: projected.sourceRevision,
        worldRevision: current.revision,
        decidedAt: now,
        evidenceRefs: refs,
      );
    }
    final progressRefs = _progressRefs(snapshot, current, now);
    if (progressRefs.isEmpty) {
      return _record(
        turn,
        replyMessageId: replyMessageId,
        choice: AttentionChoice.deferActivity,
        reason: 'progress_not_observed',
        progress: AttentionProgress.unknown,
        authEpoch: snapshot.authEpoch,
        version: projected.sourceRevision,
        worldRevision: current.revision,
        decidedAt: now,
        evidenceRefs: refs,
      );
    }
    return _record(
      turn,
      replyMessageId: replyMessageId,
      choice: AttentionChoice.continueActivity,
      reason: 'valid_with_real_progress',
      progress: AttentionProgress.observed,
      authEpoch: snapshot.authEpoch,
      version: projected.sourceRevision,
      worldRevision: current.revision,
      decidedAt: now,
      evidenceRefs: refs,
      progressRefs: progressRefs,
    );
  }

  Future<AttentionDecision> _record(
    AttentionTurn turn, {
    required String replyMessageId,
    required AttentionChoice choice,
    required String reason,
    required AttentionProgress progress,
    required int authEpoch,
    required int version,
    required int worldRevision,
    required DateTime decidedAt,
    required List<String> evidenceRefs,
    List<String> progressRefs = const [],
  }) => _journal.record(
    AttentionDecision(
      ownerId: turn.ownerId,
      aiProfileId: turn.aiProfileId,
      triggerId: turn.triggerId,
      replyMessageId: replyMessageId,
      choice: choice,
      reason: reason,
      progress: progress,
      actionId: turn.actionId,
      activity: turn.activity,
      authEpoch: authEpoch,
      previousVersion: turn.previousVersion,
      version: version,
      worldRevision: worldRevision,
      decidedAt: decidedAt,
      evidenceRefs: evidenceRefs,
      progressRefs: progressRefs,
    ),
  );

  PresenceActionEvidence? _projectedFor(
    AttentionEvidenceSnapshot snapshot,
    CurrentActivityEvidence? current, {
    String? actionId,
    String? activity,
  }) {
    final expectedId = actionId ?? current?.actionId;
    final expectedActivity = activity ?? current?.activity;
    for (final item in snapshot.actions) {
      if (item.stableSourceId == 'action:$expectedId' &&
          item.operation == 'action' &&
          item.activity == expectedActivity) {
        return item;
      }
    }
    return null;
  }

  List<String> _progressRefs(
    AttentionEvidenceSnapshot snapshot,
    CurrentActivityEvidence current,
    DateTime now,
  ) {
    final started = current.actingAt;
    if (started == null) return const [];
    final rows = snapshot.progress.where((row) {
      final at = row.occurredAt.toUtc();
      return row.activity == current.activity &&
          !at.isBefore(started.toUtc()) &&
          !at.isAfter(now) &&
          !at.isAfter(current.updatedAt.toUtc());
    }).toList()
      ..sort((a, b) {
        final byTime = a.occurredAt.compareTo(b.occurredAt);
        return byTime != 0 ? byTime : a.id.compareTo(b.id);
      });
    return [for (final row in rows) row.evidenceRef];
  }
}
