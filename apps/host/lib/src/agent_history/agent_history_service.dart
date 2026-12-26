import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';

import '../storage/cipher.dart';
import '../storage/database.dart';
import 'agent_history_models.dart';

/// Read-only access to the historical Agent tables. R3/G8 retired execution
/// and queue processing; this class has no writes, recovery, scheduler,
/// approval or live-event path.
final class AgentHistoryService {
  AgentHistoryService({
    required Database database,
    required ColumnCipher cipher,
  }) : _database = database,
       _cipher = cipher;

  final Database _database;
  final ColumnCipher _cipher;

  static final RegExp _aiIdPattern = RegExp(r'^[A-Za-z0-9_-]{1,128}$');

  Future<Result<AgentRunView>> runState({
    required String id,
    required String ownerId,
  }) async {
    final rows = await _database.query(
      'SELECT * FROM agent_runs WHERE id=? AND owner_id=?',
      [id, ownerId],
    );
    if (rows.isEmpty) return err(FailureCode.notFound, 'Agent run not found');
    try {
      final row = rows.single;
      int? position;
      if (row['status'] == 'queued') {
        final count = await _database.query(
          "SELECT COUNT(*) AS n FROM agent_runs WHERE status='queued' "
          'AND queue_seq IS NOT NULL AND queue_seq <= ?',
          [row['queue_seq']],
        );
        position = count.single['n'] as int;
      }
      final lastSeqRows = await _database.query(
        'SELECT COALESCE(MAX(seq),0) AS last_seq '
        'FROM agent_run_events WHERE run_id=?',
        [id],
      );
      return Ok(
        _runView(
          row,
          lastSeq: lastSeqRows.single['last_seq']! as int,
          queuePosition: position,
        ),
      );
    } catch (_) {
      return err(FailureCode.internal, 'Agent run unavailable');
    }
  }

  /// P4 run history: the caller's own recent runs, newest first. Metadata only;
  /// no message body, tool arguments or event payloads are projected. [aiId]
  /// optionally narrows to one AI profile; [limit] is bounded to 1..50.
  Future<Result<List<AgentRunView>>> recentRuns({
    required String ownerId,
    String? aiId,
    int limit = 20,
  }) async {
    if (limit < 1 || limit > 50) {
      return err(FailureCode.invalidArgument, 'Invalid agent run limit');
    }
    if (aiId != null && !_aiIdPattern.hasMatch(aiId)) {
      return err(FailureCode.invalidArgument, 'Invalid agent id');
    }
    final rows = aiId == null
        ? await _database.query(
            'SELECT * FROM agent_runs WHERE owner_id=? '
            'ORDER BY created_at DESC, id DESC LIMIT ?',
            [ownerId, limit],
          )
        : await _database.query(
            'SELECT * FROM agent_runs WHERE owner_id=? AND ai_id=? '
            'ORDER BY created_at DESC, id DESC LIMIT ?',
            [ownerId, aiId, limit],
          );
    if (rows.isEmpty) return const Ok([]);
    final placeholders = List.filled(rows.length, '?').join(',');
    final seqRows = await _database.query(
      'SELECT run_id, MAX(seq) AS last_seq FROM agent_run_events '
      'WHERE run_id IN ($placeholders) GROUP BY run_id',
      [for (final row in rows) row['id']],
    );
    final seqByRun = {
      for (final row in seqRows)
        row['run_id']! as String: row['last_seq']! as int,
    };
    try {
      // queuePosition is intentionally not projected here: the history list is
      // a single bounded query, and a queued run's recorded position is
      // available from runState. No body or event payload is ever read.
      return Ok([
        for (final row in rows)
          _runView(row, lastSeq: seqByRun[row['id']] ?? 0),
      ]);
    } catch (_) {
      return err(FailureCode.internal, 'Agent runs unavailable');
    }
  }

  AgentRunView _runView(
    Map<String, Object?> row, {
    required int lastSeq,
    int? queuePosition,
  }) => AgentRunView(
    id: row['id'] as String,
    ownerId: row['owner_id'] as String,
    aiId: row['ai_id'] as String,
    aiAccountId: row['ai_account_id'] as String,
    conversationId: row['conversation_id'] as String,
    sourceMessageId: row['source_message_id'] as String,
    status: AgentRunStatus.parse(row['status']),
    policyRevision: row['policy_revision'] as int,
    toolsExecuted: row['tools_executed'] as int,
    createdAt: DateTime.parse(row['created_at'] as String),
    updatedAt: DateTime.parse(row['updated_at'] as String),
    lastSeq: lastSeq,
    errorCode: row['error_code'] as String?,
    finalMessageId: row['final_message_id'] as String?,
    completedAt: row['completed_at'] == null
        ? null
        : DateTime.parse(row['completed_at'] as String),
    queuePosition: queuePosition,
    deliveryStatus: row['scheduled_delivery_status'] as String?,
    deliveryErrorCode: row['scheduled_delivery_error'] as String?,
  );

  /// Reads only the owner's schedules, decrypting the encrypted prompt with
  /// the same at-rest AAD. There is no create/update/delete or scheduler tick.
  Future<Result<List<AgentScheduleHistory>>> listSchedules({
    required String ownerId,
    String? aiId,
  }) async {
    try {
      validateId(ownerId, kind: 'owner');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'Invalid owner');
    }
    if (aiId != null && !_aiIdPattern.hasMatch(aiId)) {
      return err(FailureCode.invalidArgument, 'Invalid agent id');
    }
    final rows = aiId == null
        ? await _database.query(
            'SELECT s.id,s.owner_id,s.ai_id,s.prompt,s.due_at,s.recurrence,'
            ' s.enabled,s.deliver_to_chat,s.allowed_tool_ids,s.budget_caps,'
            ' s.last_run_id,s.last_status,s.last_delivery_status,'
            ' s.last_fired_at,s.consumed_occurrence_at,s.created_at,'
            ' s.updated_at,s.generation,p.account_id AS ai_account_id '
            'FROM agent_schedules s JOIN ai_profile p ON p.id=s.ai_id '
            'WHERE s.owner_id=? ORDER BY s.created_at DESC,s.id DESC LIMIT 100',
            [ownerId],
          )
        : await _database.query(
            'SELECT s.id,s.owner_id,s.ai_id,s.prompt,s.due_at,s.recurrence,'
            ' s.enabled,s.deliver_to_chat,s.allowed_tool_ids,s.budget_caps,'
            ' s.last_run_id,s.last_status,s.last_delivery_status,'
            ' s.last_fired_at,s.consumed_occurrence_at,s.created_at,'
            ' s.updated_at,s.generation,p.account_id AS ai_account_id '
            'FROM agent_schedules s JOIN ai_profile p ON p.id=s.ai_id '
            'WHERE s.owner_id=? AND s.ai_id=? '
            'ORDER BY s.created_at DESC,s.id DESC LIMIT 100',
            [ownerId, aiId],
          );
    try {
      return Ok([for (final row in rows) _scheduleFromRow(row)]);
    } on FormatException {
      return err(FailureCode.internal, 'Agent schedules unavailable');
    } on TypeError {
      return err(FailureCode.internal, 'Agent schedules unavailable');
    }
  }

  AgentScheduleHistory _scheduleFromRow(Map<String, Object?> row) {
    final id = row['id'] as String;
    final plain = _cipher.decrypt(
      row['prompt'] as String,
      aad: 'agent_schedule:$id',
    );
    if (plain.isErr) throw const FormatException('Unreadable agent schedule');
    final recurrence = AgentScheduleRecurrenceHistory.tryParse(row['recurrence']);
    if (recurrence == null) {
      throw const FormatException('Invalid agent schedule recurrence');
    }
    final rawTools = jsonDecode(row['allowed_tool_ids'] as String);
    if (rawTools is! List) {
      throw const FormatException('Invalid agent schedule tools');
    }
    final rawCaps = jsonDecode(row['budget_caps'] as String);
    return AgentScheduleHistory(
      id: id,
      ownerId: row['owner_id'] as String,
      aiId: row['ai_id'] as String,
      aiAccountId: row['ai_account_id'] as String,
      prompt: plain.value,
      dueAt: DateTime.parse(row['due_at'] as String).toUtc(),
      recurrence: recurrence,
      enabled: row['enabled'] == 1,
      deliverToChat: row['deliver_to_chat'] == 1,
      allowedToolIds: [
        for (final tool in rawTools)
          if (tool is String) tool,
      ],
      budgetCaps: rawCaps is Map
          ? rawCaps.cast<String, Object?>()
          : const <String, Object?>{},
      lastRunId: row['last_run_id'] as String?,
      lastStatus: row['last_status'] as String?,
      lastDeliveryStatus: row['last_delivery_status'] as String?,
      lastFiredAt: row['last_fired_at'] == null
          ? null
          : DateTime.parse(row['last_fired_at'] as String).toUtc(),
      consumedOccurrenceAt: row['consumed_occurrence_at'] == null
          ? null
          : DateTime.parse(row['consumed_occurrence_at'] as String).toUtc(),
      createdAt: DateTime.parse(row['created_at'] as String).toUtc(),
      updatedAt: DateTime.parse(row['updated_at'] as String).toUtc(),
    );
  }
}

enum AgentScheduleRecurrenceHistory {
  once('once'),
  daily('daily'),
  weekly('weekly');

  const AgentScheduleRecurrenceHistory(this.wire);

  final String wire;

  static AgentScheduleRecurrenceHistory? tryParse(Object? value) {
    for (final recurrence in values) {
      if (recurrence.wire == value) return recurrence;
    }
    return null;
  }
}

/// Read-only schedule projection, keeping the same wire shape as the retired
/// control plane while carrying no mutation methods.
final class AgentScheduleHistory {
  const AgentScheduleHistory({
    required this.id,
    required this.ownerId,
    required this.aiId,
    required this.aiAccountId,
    required this.prompt,
    required this.dueAt,
    required this.recurrence,
    required this.enabled,
    required this.deliverToChat,
    required this.allowedToolIds,
    required this.budgetCaps,
    required this.createdAt,
    required this.updatedAt,
    this.lastRunId,
    this.lastStatus,
    this.lastDeliveryStatus,
    this.lastFiredAt,
    this.consumedOccurrenceAt,
  });

  final String id;
  final String ownerId;
  final String aiId;
  final String aiAccountId;
  final String prompt;
  final DateTime dueAt;
  final AgentScheduleRecurrenceHistory recurrence;
  final bool enabled;
  final bool deliverToChat;
  final List<String> allowedToolIds;
  final Map<String, Object?> budgetCaps;
  final DateTime createdAt;
  final DateTime updatedAt;
  final String? lastRunId;
  final String? lastStatus;
  final String? lastDeliveryStatus;
  final DateTime? lastFiredAt;
  final DateTime? consumedOccurrenceAt;

  Map<String, Object?> toJson() => {
    'scheduleId': id,
    'aiId': aiId,
    'prompt': prompt,
    'dueAt': dueAt.toUtc().toIso8601String(),
    'recurrence': recurrence.wire,
    'enabled': enabled,
    'deliverToChat': deliverToChat,
    'allowedToolIds': allowedToolIds,
    'budgetCaps': budgetCaps,
    'lastRunId': ?lastRunId,
    'lastStatus': ?lastStatus,
    'lastDeliveryStatus': ?lastDeliveryStatus,
    'lastFiredAt': ?lastFiredAt?.toUtc().toIso8601String(),
    'consumedAt': ?consumedOccurrenceAt?.toUtc().toIso8601String(),
    'createdAt': createdAt.toUtc().toIso8601String(),
    'updatedAt': updatedAt.toUtc().toIso8601String(),
  };
}
