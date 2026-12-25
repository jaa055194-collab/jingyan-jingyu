/// PR-2C-2：世界动作五态投影。
///
/// [replayWorldActionFacts] 是无 IO 纯函数：只按 stable_source_id 选择最大
/// source_revision（并列再按 instance_seq），不执行动作、不调用模型、不发消息、
/// 不计费、不写世界表。只有 rev5 + host_receipt 是权威完成。
library;

import 'package:jingyu_core/jingyu_core.dart';

import '../context/world_action_events.dart';
import '../../storage/database.dart';
import '../../storage/delete_watermark.dart';
import 'organism_commitment_switch.dart';
import 'organism_events.dart';

final class WorldActionFact {
  const WorldActionFact({
    required this.ownerId,
    required this.aiProfileId,
    required this.stableSourceId,
    required this.state,
    required this.sourceRevision,
    required this.instanceSeq,
    required this.occurredAt,
    required this.evidenceLevel,
    required this.authEpoch,
    required this.payload,
    this.causeId,
  });

  final String ownerId;
  final String aiProfileId;
  final String stableSourceId;
  final String state;
  final int sourceRevision;
  final int instanceSeq;
  final DateTime occurredAt;
  final String evidenceLevel;
  final int authEpoch;
  final Map<String, Object?> payload;
  final String? causeId;

  bool get isAuthoritativeCompletion =>
      state == WorldActionEvidenceState.completed &&
      sourceRevision == 5 &&
      evidenceLevel == 'host_receipt';
}

List<WorldActionFact> replayWorldActionFacts(
  Iterable<OrganismEvent> events, {
  String? ownerId,
  String? aiProfileId,
  int? currentAuthEpoch,
  Set<String> deletedSourceIds = const <String>{},
}) {
  final latest = <String, OrganismEvent>{};
  for (final event in events) {
    if (event.sourceDomain != 'world' ||
        event.audience != 'owner_private' ||
        (ownerId != null && event.ownerId != ownerId) ||
        (aiProfileId != null && event.aiProfileId != aiProfileId) ||
        (currentAuthEpoch != null && event.authEpoch != currentAuthEpoch) ||
        deletedSourceIds.contains(event.stableSourceId)) {
      continue;
    }
    final state = WorldActionEvidenceState.forRevision(event.sourceRevision);
    if (state == null || event.kind != 'world.${event.payload['operation']}.$state') {
      continue;
    }
    final occurredAt = DateTime.tryParse(event.occurredAt);
    if (occurredAt == null) continue;
    final previous = latest[event.stableSourceId];
    if (previous == null ||
        event.sourceRevision > previous.sourceRevision ||
        (event.sourceRevision == previous.sourceRevision &&
            event.instanceSeq > previous.instanceSeq)) {
      latest[event.stableSourceId] = event;
    }
  }
  final ordered = latest.values.toList()
    ..sort((a, b) {
      final bySeq = a.instanceSeq.compareTo(b.instanceSeq);
      return bySeq != 0 ? bySeq : a.id.compareTo(b.id);
    });
  return List<WorldActionFact>.unmodifiable([
    for (final event in ordered)
      WorldActionFact(
        ownerId: event.ownerId,
        aiProfileId: event.aiProfileId,
        stableSourceId: event.stableSourceId,
        state: WorldActionEvidenceState.forRevision(event.sourceRevision)!,
        sourceRevision: event.sourceRevision,
        instanceSeq: event.instanceSeq,
        occurredAt: DateTime.parse(event.occurredAt).toUtc(),
        evidenceLevel: event.evidenceLevel,
        authEpoch: event.authEpoch,
        payload: Map<String, Object?>.unmodifiable(event.payload),
        causeId: event.causeId,
      ),
  ]);
}

/// 当前实例的可用投影读取器。pilot 才向消费者开放；shadow 仍可用纯函数重放。
/// 有效授权、当前授权代次与 owner 删除水位每次读取都重新核验。
final class WorldActionProjection {
  WorldActionProjection({
    required this.database,
    required Clock clock,
    OrganismCommitmentSwitch? config,
    OrganismEventStore? events,
  }) : config = config ?? OrganismCommitmentSwitch.off,
       events = events ?? OrganismEventStore(database: database, clock: clock),
       _deletions = DeleteWatermarkStore(database: database, clock: clock);

  final Database database;
  final OrganismCommitmentSwitch config;
  final OrganismEventStore events;
  final DeleteWatermarkStore _deletions;

  Future<List<WorldActionFact>> project({
    required String ownerId,
    required String aiProfileId,
  }) async {
    if (config.effectiveFor(ownerId: ownerId, aiProfileId: aiProfileId) !=
        OrganismCommitmentMode.pilot) {
      return const <WorldActionFact>[];
    }
    final deleted = await _deletions.watermark(
      ownerId: ownerId,
      scopeKey: 'account',
      kind: DeleteWatermarkKind.owner,
    );
    if (deleted > 0) return const <WorldActionFact>[];
    final grants = await database.query(
      '''SELECT g.revision FROM owner_ai_direct_grants g
JOIN direct_conversations d ON d.id=g.conversation_id
 AND ((d.account_low=g.owner_account_id AND d.account_high=g.ai_account_id)
   OR (d.account_high=g.owner_account_id AND d.account_low=g.ai_account_id))
JOIN ai_profile p ON p.id=g.ai_profile_id AND p.account_id=g.ai_account_id
JOIN account ai ON ai.id=p.account_id AND ai.kind='ai' AND ai.disabled=0
JOIN ai_operator o ON o.ai_id=ai.id AND o.operator_id=g.owner_account_id
JOIN account h ON h.id=o.operator_id AND h.kind='human' AND h.disabled=0
WHERE g.owner_account_id=? AND g.ai_profile_id=? AND g.enabled=1''',
      [ownerId, aiProfileId],
    );
    if (grants.length != 1) return const <WorldActionFact>[];
    final epoch = grants.single['revision'] as int? ?? 0;
    final recorded = await events.listEvents(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      sourceDomain: 'world',
    );
    return replayWorldActionFacts(
      recorded,
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      currentAuthEpoch: epoch,
    );
  }
}
