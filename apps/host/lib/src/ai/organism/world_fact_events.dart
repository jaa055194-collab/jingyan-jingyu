/// PR-2C-2：世界动作回执 → organism_events（source_domain='world'）。
///
/// 每次写入重新解析 AI account → owner/ai_profile、独立世界开关与 I6 直连授权；
/// 访客和未授权实例零事件。completed 是唯一使用 `host_receipt` 的权威完成证据，
/// 其余修订使用 `host_decision`。同键异内容抛出 StateError；事务内调用方因此
/// 回滚业务事务。零新表/零迁移，跨重启在途证据复用同一 append-only 账本。
library;

import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';

import '../context/world_action_events.dart';
import '../../storage/database.dart';
import 'organism_commitment_switch.dart';
import 'organism_events.dart';

abstract final class OrganismWorldEvents {
  static const String worldDomain = 'world';
}

typedef WorldGrantActiveInTx =
    Future<bool> Function(
      Tx tx, {
      required String ownerId,
      required String aiProfileId,
    });

final class WorldFactEventRecorder {
  WorldFactEventRecorder({
    required Database database,
    required Clock clock,
    required OrganismCommitmentSwitch config,
    OrganismEventStore? events,
    this.grantActiveInTx,
  }) : _database = database,
       config = config,
       events = events ?? OrganismEventStore(database: database, clock: clock);

  final Database _database;
  final OrganismCommitmentSwitch config;
  final OrganismEventStore events;
  final WorldGrantActiveInTx? grantActiveInTx;

  Future<void> recordEvent(WorldActionEvidenceEvent event) => _database.transaction(
    (tx) => recordEventInTx(WorldActionEventTxAdapter(tx), event),
  );

  /// 世界命令在回执 TTL/重启清理后可能以同一 commandId 重试。相同修订若已有
  /// 同 kind、同稳定载荷（仅发生时间不同），视为同一操作的回执重试；载荷改变
  /// 仍按同键异内容拒绝。普通记录入口 [recordEvent]/[recordEventInTx] 不变。
  Future<void> recordEventIfAbsent(
    WorldActionEvidenceEvent event,
  ) => _database.transaction(
    (tx) => recordEventIfAbsentInTx(WorldActionEventTxAdapter(tx), event),
  );

  Future<void> recordEventIfAbsentInTx(
    WorldActionEventTx tx,
    WorldActionEvidenceEvent event,
  ) async {
    event.sourceRevision;
    final instance = await _resolveActorInTx(tx, event.actorId);
    if (instance == null) return;
    if (!await _canRecord(
      tx,
      ownerId: instance.ownerId,
      aiProfileId: instance.aiProfileId,
    )) {
      return;
    }
    final existing = await tx.query(
      'SELECT kind, payload FROM organism_events WHERE owner_id=? '
      'AND ai_profile_id=? AND source_domain=? AND stable_source_id=? '
      'AND source_revision=?',
      [
        instance.ownerId,
        instance.aiProfileId,
        OrganismWorldEvents.worldDomain,
        event.stableSourceId,
        event.sourceRevision,
      ],
    );
    if (existing.isNotEmpty) {
      final payload = <String, Object?>{
        ...event.payload,
        'operation': event.operation,
      };
      final decoded = jsonDecode(existing.single['payload']! as String);
      final samePayload =
          decoded is Map &&
          _canonicalJson(decoded) == _canonicalJson(payload);
      if (existing.single['kind'] == event.kind && samePayload) return;
      throw StateError('Organism world event conflict: same key, new content');
    }
    await _writeResolvedInTx(
      tx,
      event,
      ownerId: instance.ownerId,
      aiProfileId: instance.aiProfileId,
    );
  }

  Future<void> recordEventInTx(
    WorldActionEventTx tx,
    WorldActionEvidenceEvent event,
  ) async {
    // 固定修订验证先于任何持久化；非法状态永远不能进入账本。
    event.sourceRevision;
    final instance = await _resolveActorInTx(tx, event.actorId);
    if (instance == null) return;
    await _writeResolvedInTx(
      tx,
      event,
      ownerId: instance.ownerId,
      aiProfileId: instance.aiProfileId,
    );
  }

  /// 启动恢复只把“当前最新仍为 planned/in_progress”的操作补为 unknown。
  /// rev3 已 unknown 不重复；rev4/rev5 终态绝不回退。迟到 rev5 仍可补全 rev3。
  Future<void> reconcileNonTerminalInTx(
    WorldActionEventTx tx,
    DateTime occurredAt,
  ) async {
    final rows = await tx.query(
      '''SELECT e.* FROM organism_events e
WHERE e.source_domain='world' AND e.source_revision IN (1,2)
AND NOT EXISTS (
  SELECT 1 FROM organism_events newer
  WHERE newer.owner_id=e.owner_id AND newer.ai_profile_id=e.ai_profile_id
   AND newer.source_domain=e.source_domain
   AND newer.stable_source_id=e.stable_source_id
   AND newer.source_revision>e.source_revision
)
ORDER BY e.owner_id, e.ai_profile_id, e.stable_source_id''',
    );
    for (final row in rows) {
      final ownerId = row['owner_id'] as String;
      final aiProfileId = row['ai_profile_id'] as String;
      final stableSourceId = row['stable_source_id'] as String;
      final decoded = jsonDecode(row['payload']! as String);
      final previousPayload = decoded is Map
          ? decoded.cast<String, Object?>()
          : const <String, Object?>{};
      final prefix = stableSourceId.split(':').first;
      final operation = switch (previousPayload['operation'] ?? prefix) {
        WorldActionOperation.action => WorldActionOperation.action,
        WorldActionOperation.journey => WorldActionOperation.journey,
        WorldActionOperation.interact => WorldActionOperation.interact,
        _ => null,
      };
      if (operation == null) continue;
      final payload = <String, Object?>{
        ...previousPayload,
        'reason': 'host_restart',
      };
      await _writeResolvedInTx(
        tx,
        WorldActionEvidenceEvent(
          actorId: '',
          operation: operation,
          stableSourceId: stableSourceId,
          state: WorldActionEvidenceState.resultUnknown,
          occurredAt: occurredAt.toUtc(),
          payload: payload,
          causeId: row['cause_id'] as String?,
        ),
        ownerId: ownerId,
        aiProfileId: aiProfileId,
      );
    }
  }

  Future<void> _writeResolvedInTx(
    WorldActionEventTx tx,
    WorldActionEvidenceEvent event, {
    required String ownerId,
    required String aiProfileId,
  }) async {
    if (!await _canRecord(tx, ownerId: ownerId, aiProfileId: aiProfileId)) {
      return;
    }
    final result = await events.recordEventInTx(
      _OrganismWorldTx(tx),
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      sourceDomain: OrganismWorldEvents.worldDomain,
      stableSourceId: event.stableSourceId,
      sourceRevision: event.sourceRevision,
      kind: event.kind,
      occurredAt: event.occurredAt.toUtc(),
      evidenceLevel: event.state == WorldActionEvidenceState.completed
          ? 'host_receipt'
          : 'host_decision',
      audience: 'owner_private',
      authEpoch: await _authEpochInTx(tx, ownerId, aiProfileId),
      payload: <String, Object?>{
        ...event.payload,
        'operation': event.operation,
      },
      causeId: event.causeId,
    );
    if (result.isErr) {
      throw StateError(
        'Organism world event conflict: ${result.failureOrNull!.code.name}',
      );
    }
  }

  Future<bool> _canRecord(
    WorldActionEventTx tx, {
    required String ownerId,
    required String aiProfileId,
  }) async {
    if (config.effectiveFor(ownerId: ownerId, aiProfileId: aiProfileId) ==
        OrganismCommitmentMode.off) {
      return false;
    }
    return _grantActive(tx, ownerId, aiProfileId);
  }

  Future<({String ownerId, String aiProfileId})?> _resolveActorInTx(
    WorldActionEventTx tx,
    String actorId,
  ) async {
    if (actorId.isEmpty) return null;
    final rows = await tx.query(
      '''SELECT p.id AS profile_id, o.operator_id AS owner_id
FROM ai_profile p
JOIN account a ON a.id=p.account_id AND a.kind='ai' AND a.disabled=0
JOIN ai_operator o ON o.ai_id=a.id
JOIN account h ON h.id=o.operator_id AND h.kind='human' AND h.disabled=0
WHERE p.account_id=?''',
      [actorId],
    );
    if (rows.length != 1) return null;
    return (
      ownerId: rows.single['owner_id']! as String,
      aiProfileId: rows.single['profile_id']! as String,
    );
  }

  Future<bool> _grantActive(
    WorldActionEventTx tx,
    String ownerId,
    String aiProfileId,
  ) async {
    final probe = grantActiveInTx;
    if (probe != null) {
      return probe(
        _OrganismWorldTx(tx),
        ownerId: ownerId,
        aiProfileId: aiProfileId,
      );
    }
    if (!await _tableExistsInTx(tx, 'owner_ai_direct_grants')) return false;
    final rows = await tx.query(
      '''SELECT g.conversation_id FROM owner_ai_direct_grants g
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
    return rows.length == 1;
  }

  Future<int> _authEpochInTx(
    WorldActionEventTx tx,
    String ownerId,
    String aiProfileId,
  ) async {
    final rows = await tx.query(
      'SELECT revision FROM owner_ai_direct_grants '
      'WHERE owner_account_id=? AND ai_profile_id=? AND enabled=1',
      [ownerId, aiProfileId],
    );
    return rows.isEmpty ? 0 : (rows.single['revision'] as int? ?? 0);
  }

  Future<bool> _tableExistsInTx(WorldActionEventTx tx, String name) async {
    final rows = await tx.query(
      "SELECT name FROM sqlite_master WHERE type='table' AND name=?",
      [name],
    );
    return rows.isNotEmpty;
  }
}

String _canonicalJson(Object? value) => jsonEncode(_canonicalValue(value));

Object? _canonicalValue(Object? value) {
  if (value is Map) {
    final keys = value.keys.map((key) => key.toString()).toList()..sort();
    return <String, Object?>{
      for (final key in keys) key: _canonicalValue(value[key]),
    };
  }
  if (value is List) return [for (final item in value) _canonicalValue(item)];
  return value;
}

/// OrganismEventStore 的既有 API 使用 Tx；该适配器只转发，不暴露任何写接口给 world。
final class _OrganismWorldTx implements Tx {
  const _OrganismWorldTx(this._inner);
  final WorldActionEventTx _inner;

  @override
  Future<List<Map<String, Object?>>> query(
    String sql, [
    List<Object?> args = const <Object?>[],
  ]) => _inner.query(sql, args);

  @override
  Future<int> execute(String sql, [List<Object?> args = const <Object?>[]]) =>
      _inner.execute(sql, args);
}
