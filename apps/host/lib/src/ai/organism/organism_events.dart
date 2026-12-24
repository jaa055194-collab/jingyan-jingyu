/// PR-1 append-only 事件账本 `organism_events`（迁移 1331）。
///
/// 纪律（共同稿 v2 §2 / §7.1）：
/// * 事件只追加：本类只暴露 [OrganismEventStore.recordEvent] /
///   [OrganismEventStore.recordEventInTx]（业务事务内登记）与
///   [OrganismEventStore.listEvents]（重放读取）；**不存在**任何设值、重置、
///   删除或改写接口。
/// * 同一实例（owner + ai_profile）内 `(source_domain, stable_source_id,
///   source_revision)` 是幂等键：重复写入返回已有事件（`duplicate=true`），
///   不新增行；同键但内容不同 → conflict，不覆盖。
/// * 迟到旧版本只追加成它自己那一行；重放/投影按 `source_revision` 取最新，
///   旧版本永远不会覆盖新状态。
/// * `instance_seq` 是实例内单调提交序号，同一事务内分配，重放按它排序。
library;

import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';

import '../../storage/database.dart';

/// 一条已登记的事件。
final class OrganismEvent {
  const OrganismEvent({
    required this.id,
    required this.ownerId,
    required this.aiProfileId,
    required this.sourceDomain,
    required this.stableSourceId,
    required this.sourceRevision,
    required this.kind,
    required this.occurredAt,
    required this.receivedAt,
    required this.instanceSeq,
    required this.evidenceLevel,
    required this.audience,
    required this.authEpoch,
    required this.payload,
    this.causeId,
  });

  final int id;
  final String ownerId;
  final String aiProfileId;
  final String sourceDomain;
  final String stableSourceId;
  final int sourceRevision;
  final String kind;
  final String? causeId;
  final String occurredAt;
  final String receivedAt;
  final int instanceSeq;
  final String evidenceLevel;
  final String audience;
  final int authEpoch;
  final Map<String, Object?> payload;

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'ownerId': ownerId,
    'aiProfileId': aiProfileId,
    'sourceDomain': sourceDomain,
    'stableSourceId': stableSourceId,
    'sourceRevision': sourceRevision,
    'kind': kind,
    'causeId': causeId,
    'occurredAt': occurredAt,
    'receivedAt': receivedAt,
    'instanceSeq': instanceSeq,
    'evidenceLevel': evidenceLevel,
    'audience': audience,
    'authEpoch': authEpoch,
    'payload': payload,
  };
}

/// 写入结果：`duplicate=true` 表示幂等命中已有事件（没有新增行）。
typedef OrganismEventWrite = ({OrganismEvent event, bool duplicate});

/// `organism_events` 的唯一入口（只追加 + 只读重放）。
final class OrganismEventStore {
  OrganismEventStore({required Database database, required Clock clock})
    : _database = database,
      _clock = clock;

  final Database _database;
  final Clock _clock;

  /// 在调用方事务内登记一条事件。
  ///
  /// 幂等键 = `(ownerId, aiProfileId, sourceDomain, stableSourceId,
  /// sourceRevision)`。重复且内容一致 → 返回已有事件；同键异内容 → conflict。
  Future<Result<OrganismEventWrite>> recordEventInTx(
    Tx tx, {
    required String ownerId,
    required String aiProfileId,
    required String sourceDomain,
    required String stableSourceId,
    required int sourceRevision,
    required String kind,
    required DateTime occurredAt,
    required String evidenceLevel,
    required String audience,
    required int authEpoch,
    Map<String, Object?> payload = const <String, Object?>{},
    String? causeId,
  }) async {
    if (sourceDomain.trim().isEmpty ||
        stableSourceId.trim().isEmpty ||
        kind.trim().isEmpty ||
        sourceRevision < 0 ||
        authEpoch < 0) {
      return err(FailureCode.invalidArgument, 'Invalid organism event');
    }
    final occurred = occurredAt.toUtc().toIso8601String();
    final encoded = _canonicalJson(payload);
    final existing = (await tx.query(
      'SELECT * FROM organism_events WHERE owner_id=? AND ai_profile_id=? '
      'AND source_domain=? AND stable_source_id=? AND source_revision=?',
      [ownerId, aiProfileId, sourceDomain, stableSourceId, sourceRevision],
    )).firstOrNull;
    if (existing != null) {
      final same =
          existing['kind'] == kind &&
          existing['cause_id'] == causeId &&
          existing['occurred_at'] == occurred &&
          existing['evidence_level'] == evidenceLevel &&
          existing['audience'] == audience &&
          existing['auth_epoch'] == authEpoch &&
          _canonicalJson(
                (jsonDecode(existing['payload']! as String) as Map)
                    .cast<String, Object?>(),
              ) ==
              encoded;
      if (!same) {
        return err(
          FailureCode.conflict,
          'Organism event key already recorded with different content',
        );
      }
      return Ok((event: _fromRow(existing), duplicate: true));
    }
    final nextSeq =
        ((await tx.query(
              'SELECT COALESCE(MAX(instance_seq), 0) AS seq '
              'FROM organism_events WHERE owner_id=? AND ai_profile_id=?',
              [ownerId, aiProfileId],
            )).single['seq']!
            as int) +
        1;
    final received = _clock.now().toUtc().toIso8601String();
    await tx.execute(
      'INSERT INTO organism_events '
      '(owner_id, ai_profile_id, source_domain, stable_source_id, '
      'source_revision, kind, cause_id, occurred_at, received_at, '
      'instance_seq, evidence_level, audience, auth_epoch, payload) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      [
        ownerId,
        aiProfileId,
        sourceDomain,
        stableSourceId,
        sourceRevision,
        kind,
        causeId,
        occurred,
        received,
        nextSeq,
        evidenceLevel,
        audience,
        authEpoch,
        encoded,
      ],
    );
    final row = (await tx.query(
      'SELECT * FROM organism_events WHERE owner_id=? AND ai_profile_id=? '
      'AND source_domain=? AND stable_source_id=? AND source_revision=?',
      [ownerId, aiProfileId, sourceDomain, stableSourceId, sourceRevision],
    )).single;
    return Ok((event: _fromRow(row), duplicate: false));
  }

  /// 独立事务登记（无业务事务可挂时的唯一写入口；与 [recordEventInTx] 同语义）。
  Future<Result<OrganismEventWrite>> recordEvent({
    required String ownerId,
    required String aiProfileId,
    required String sourceDomain,
    required String stableSourceId,
    required int sourceRevision,
    required String kind,
    required DateTime occurredAt,
    required String evidenceLevel,
    required String audience,
    required int authEpoch,
    Map<String, Object?> payload = const <String, Object?>{},
    String? causeId,
  }) => _database.transaction(
    (tx) => recordEventInTx(
      tx,
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      sourceDomain: sourceDomain,
      stableSourceId: stableSourceId,
      sourceRevision: sourceRevision,
      kind: kind,
      occurredAt: occurredAt,
      evidenceLevel: evidenceLevel,
      audience: audience,
      authEpoch: authEpoch,
      payload: payload,
      causeId: causeId,
    ),
  );

  /// 只读重放：按实例内提交序（`instance_seq`, `id`）返回事件。
  Future<List<OrganismEvent>> listEvents({
    required String ownerId,
    required String aiProfileId,
    String? sourceDomain,
    String? stableSourceId,
    int? limit,
  }) async {
    final where = StringBuffer(
      'SELECT * FROM organism_events WHERE owner_id=? AND ai_profile_id=?',
    );
    final args = <Object?>[ownerId, aiProfileId];
    if (sourceDomain != null) {
      where.write(' AND source_domain=?');
      args.add(sourceDomain);
    }
    if (stableSourceId != null) {
      where.write(' AND stable_source_id=?');
      args.add(stableSourceId);
    }
    where.write(' ORDER BY instance_seq, id');
    if (limit != null) {
      where.write(' LIMIT ?');
      args.add(limit);
    }
    final rows = await _database.query(where.toString(), args);
    return [for (final row in rows) _fromRow(row)];
  }
}

OrganismEvent _fromRow(Map<String, Object?> row) {
  final decoded = jsonDecode(row['payload']! as String);
  return OrganismEvent(
    id: row['id']! as int,
    ownerId: row['owner_id']! as String,
    aiProfileId: row['ai_profile_id']! as String,
    sourceDomain: row['source_domain']! as String,
    stableSourceId: row['stable_source_id']! as String,
    sourceRevision: row['source_revision']! as int,
    kind: row['kind']! as String,
    causeId: row['cause_id'] as String?,
    occurredAt: row['occurred_at']! as String,
    receivedAt: row['received_at']! as String,
    instanceSeq: row['instance_seq']! as int,
    evidenceLevel: row['evidence_level']! as String,
    audience: row['audience']! as String,
    authEpoch: row['auth_epoch']! as int,
    payload: decoded is Map
        ? decoded.cast<String, Object?>()
        : const <String, Object?>{},
  );
}

/// 稳定 JSON 编码（对象键排序、递归），用于同键内容比较与重放摘要。
String _canonicalJson(Object? value) => jsonEncode(_canonicalValue(value));

Object? _canonicalValue(Object? value) {
  if (value is Map) {
    final keys = value.keys.map((key) => key.toString()).toList()..sort();
    return <String, Object?>{
      for (final key in keys) key: _canonicalValue(value[key]),
    };
  }
  if (value is List) {
    return [for (final item in value) _canonicalValue(item)];
  }
  return value;
}
