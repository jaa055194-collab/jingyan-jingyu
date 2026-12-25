import 'package:jingyu_core/jingyu_core.dart';

import '../../storage/database.dart';
import '../context/attention_decision.dart';
import 'organism_events.dart';

/// Append-only attention decisions in the existing organism ledger (no schema
/// migration). Stable reply keys make repeated callbacks replay-only.
final class OrganismAttentionDecisionJournal implements AttentionDecisionJournal {
  OrganismAttentionDecisionJournal({required Database database, required Clock clock})
    : events = OrganismEventStore(database: database, clock: clock);

  final OrganismEventStore events;

  static String stableId(String triggerId) => 'owner_reply:$triggerId';

  @override
  Future<AttentionDecision?> find({
    required String ownerId,
    required String aiProfileId,
    required String triggerId,
  }) async {
    final recorded = await events.listEvents(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      sourceDomain: 'attention',
      stableSourceId: stableId(triggerId),
    );
    return recorded.isEmpty ? null : _decision(recorded.last);
  }

  @override
  Future<AttentionDecision?> latestForActivity({
    required String ownerId,
    required String aiProfileId,
    required String actionId,
  }) async {
    final recorded = await events.listEvents(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      sourceDomain: 'attention',
    );
    for (final event in recorded.reversed) {
      if (event.kind == 'attention.owner_reply' &&
          event.payload['actionId'] == actionId) {
        return _decision(event);
      }
    }
    return null;
  }

  @override
  Future<AttentionDecision> record(AttentionDecision decision) async {
    final result = await events.recordEvent(
      ownerId: decision.ownerId,
      aiProfileId: decision.aiProfileId,
      sourceDomain: 'attention',
      stableSourceId: stableId(decision.triggerId),
      sourceRevision: 1,
      kind: 'attention.owner_reply',
      occurredAt: decision.decidedAt,
      evidenceLevel: 'host_decision',
      audience: 'owner_private',
      authEpoch: decision.authEpoch,
      causeId: decision.replyMessageId,
      payload: decision.toJson(),
    );
    if (result.isErr) {
      final existing = await find(
        ownerId: decision.ownerId,
        aiProfileId: decision.aiProfileId,
        triggerId: decision.triggerId,
      );
      if (existing == null) {
        throw StateError('Attention decision could not be recorded');
      }
      return existing;
    }
    return result.value.duplicate
        ? (await find(
            ownerId: decision.ownerId,
            aiProfileId: decision.aiProfileId,
            triggerId: decision.triggerId,
          ))!
        : decision;
  }

  AttentionDecision _decision(OrganismEvent event) {
    final p = event.payload;
    return AttentionDecision(
      ownerId: event.ownerId,
      aiProfileId: event.aiProfileId,
      triggerId: _triggerId(event.stableSourceId),
      replyMessageId: p['replyMessageId'] as String? ?? '',
      choice: switch (p['choice']) {
        'continue' => AttentionChoice.continueActivity,
        'defer' => AttentionChoice.deferActivity,
        'abandon' => AttentionChoice.abandonActivity,
        _ => AttentionChoice.unknown,
      },
      reason: p['reason'] as String? ?? '',
      progress: p['progress'] == 'observed'
          ? AttentionProgress.observed
          : AttentionProgress.unknown,
      actionId: p['actionId'] as String? ?? '',
      activity: p['activity'] as String? ?? '',
      authEpoch: event.authEpoch,
      previousVersion: _int(p['previousVersion']),
      version: _int(p['activityVersion']),
      worldRevision: _int(p['worldRevision']),
      decidedAt: DateTime.parse(p['decidedAt'] as String? ?? event.occurredAt).toUtc(),
      evidenceRefs: _strings(p['evidenceRefs']),
      progressRefs: _strings(p['progressRefs']),
    );
  }

  static String _triggerId(String value) => value.startsWith('owner_reply:')
      ? value.substring('owner_reply:'.length)
      : value;
  static int _int(Object? value) => value is int ? value : 0;
  static List<String> _strings(Object? value) => value is List
      ? [for (final item in value) if (item is String) item]
      : const <String>[];
}
