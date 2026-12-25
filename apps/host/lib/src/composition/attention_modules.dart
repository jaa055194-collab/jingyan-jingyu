import 'package:jingyu_core/jingyu_core.dart';

import '../ai/attention/attention_loop.dart';
import '../ai/context/activity_evidence.dart';
import '../ai/organism/attention_decision_journal.dart';
import '../ai/organism/world_action_projection.dart';
import '../social/owner_ai_direct_consent.dart';
import '../storage/database.dart';
import '../world/action_service.dart';

export '../ai/organism/attention_decision_journal.dart'
    show OrganismAttentionDecisionJournal;

typedef AttentionInputs = ({
  Database database,
  Clock clock,
  WorldActionService actions,
  WorldActionProjection projection,
});

typedef AttentionComposition = ({
  AttentionLoop loop,
  HostAttentionEvidence evidence,
  OrganismAttentionDecisionJournal journal,
});

/// Production wiring for the read-only presence/attention evidence ports.
AttentionComposition composeAttention(AttentionInputs inputs) {
  final evidence = HostAttentionEvidence(
    database: inputs.database,
    clock: inputs.clock,
    actions: inputs.actions,
    projection: inputs.projection,
  );
  final journal = OrganismAttentionDecisionJournal(
    database: inputs.database,
    clock: inputs.clock,
  );
  return (
    loop: AttentionLoop(
      evidence: evidence,
      journal: journal,
      clock: inputs.clock,
    ),
    evidence: evidence,
    journal: journal,
  );
}

/// Re-reads authoritative world action state and real activity_log progress.
/// It never calls submitIntent/cancelAction or any other write path.
final class HostAttentionEvidence
    implements ActivityEvidencePort, AttentionEvidencePort {
  HostAttentionEvidence({
    required Database database,
    required Clock clock,
    required WorldActionService actions,
    required WorldActionProjection projection,
  }) : _database = database,
       _clock = clock,
       _actions = actions,
       _projection = projection;

  final Database _database;
  final Clock _clock;
  final WorldActionService _actions;
  final WorldActionProjection _projection;

  @override
  Future<CurrentActivityEvidence?> current({
    required String ownerId,
    required String aiProfileId,
    required String aiAccountId,
  }) async {
    final access = await _access(ownerId, aiProfileId);
    if (!access.authorized) return null;
    return _current(ownerId, aiAccountId);
  }

  @override
  Future<AttentionEvidenceSnapshot> read({
    required String ownerId,
    required String aiProfileId,
    required String aiAccountId,
  }) async {
    final access = await _access(ownerId, aiProfileId);
    if (!access.authorized) {
      return AttentionEvidenceSnapshot(
        authorized: false,
        authEpoch: access.authEpoch,
        current: null,
      );
    }
    final current = await _current(ownerId, aiAccountId);
    final facts = await _projection.project(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    final actions = <PresenceActionEvidence>[];
    for (final fact in facts) {
      final operation = fact.payload['operation'];
      final activity = fact.payload['activity'];
      if (operation is! String || activity is! String) continue;
      actions.add(
        PresenceActionEvidence(
          stableSourceId: fact.stableSourceId,
          operation: operation,
          activity: activity,
          state: fact.state,
          sourceRevision: fact.sourceRevision,
          instanceSeq: fact.instanceSeq,
          occurredAt: fact.occurredAt,
        ),
      );
    }
    return AttentionEvidenceSnapshot(
      authorized: true,
      authEpoch: access.authEpoch,
      current: current,
      actions: actions,
      progress: await _progress(ownerId, aiProfileId, current),
    );
  }

  Future<({bool authorized, int authEpoch})> _access(
    String ownerId,
    String aiProfileId,
  ) => _database.transaction((tx) async {
    final grant = await OwnerAiDirectConsent.resolveForAiInTx(
      tx,
      ownerAccountId: ownerId,
      aiProfileId: aiProfileId,
    );
    if (grant != null) return (authorized: true, authEpoch: grant.revision);
    final rows = await tx.query(
      'SELECT revision FROM owner_ai_direct_grants '
      'WHERE owner_account_id=? AND ai_profile_id=? ORDER BY revision DESC LIMIT 1',
      [ownerId, aiProfileId],
    );
    return (
      authorized: false,
      authEpoch: rows.isEmpty ? 0 : (rows.single['revision'] as int? ?? 0),
    );
  });

  Future<CurrentActivityEvidence?> _current(
    String ownerId,
    String aiAccountId,
  ) async {
    final snapshot = _actions.snapshotFor(aiAccountId);
    if (snapshot == null ||
        snapshot.ownerId != ownerId ||
        snapshot.residentId != aiAccountId) {
      return null;
    }
    final fact = _actions.factFor(aiAccountId);
    if (fact == null || fact.actionId == null) return null;
    return CurrentActivityEvidence(
      actionId: snapshot.actionId,
      activity: snapshot.activity,
      state: snapshot.state.wire,
      phase: fact.phase,
      currentActivity: fact.currentActivity,
      publicLabel: fact.publicLabel ?? fact.currentActivity,
      performing: fact.performing,
      redacted: fact.redacted,
      revision: snapshot.revision,
      windowStart: snapshot.windowStart,
      windowEnd: snapshot.windowEnd,
      actingAt: snapshot.actingAt,
      updatedAt: snapshot.updatedAt,
      reasonCode: snapshot.reasonCode,
    );
  }

  Future<List<ActivityProgressEvidence>> _progress(
    String ownerId,
    String aiProfileId,
    CurrentActivityEvidence? current,
  ) async {
    final now = _clock.now().toUtc();
    final rows = await _database.query(
      '''SELECT id,activity,at FROM activity_log
WHERE owner_id=? AND ai_profile_id=? AND kind='activity'
AND activity IS NOT NULL AND at>=? AND at<=?
ORDER BY at,id LIMIT 100''',
      [
        ownerId,
        aiProfileId,
        (current?.actingAt ?? now.subtract(const Duration(hours: 1)))
            .toUtc()
            .toIso8601String(),
        now.toIso8601String(),
      ],
    );
    final result = <ActivityProgressEvidence>[];
    for (final row in rows) {
      final id = row['id'];
      final activity = row['activity'];
      final at = DateTime.tryParse(row['at'] as String? ?? '');
      if (id is! String || activity is! String || at == null) continue;
      result.add(
        ActivityProgressEvidence(id: id, activity: activity, occurredAt: at.toUtc()),
      );
    }
    return result;
  }
}
