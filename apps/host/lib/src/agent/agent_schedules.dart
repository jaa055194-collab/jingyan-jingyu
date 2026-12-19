import 'dart:convert';
import 'dart:math';

import 'package:jingyu_core/jingyu_core.dart';

import '../audit/audit_log.dart';
import '../storage/cipher.dart';
import '../storage/database.dart';
import '../storage/sqlite_audit_log.dart';
import 'agent_policy_store.dart';

/// The complete read tier an unattended scheduled run may ever expose.
///
/// This is an explicit constant, not "whatever tier the harness happens to
/// assign": most of the app read tools do not declare `ApprovalTier.read`, so a
/// tier-derived gate would be both unstable and too narrow. Every id here is a
/// tool that only reads the launch owner's own data:
///
/// * `read` / `ls` — the built-in file-read family (workspace only).
/// * the P2 app read families (`list_conversations` … `read_persona`).
/// * `list_files` / `read_file` — read-only owner-file tools. Their stored
///   capability family is named `appWriteOwnerFiles`, but neither tool writes.
///
/// Deliberately absent: every write family (`write`, `edit`, the P3 app write
/// tools), `bash` and the background-job family, `web_search` (outbound
/// network), `mcp` (external tool surface), `task` (subagents) and
/// `read_memory` — private recall is never available to an unattended run.
const Set<String> agentScheduledReadToolIds = {
  'read',
  'ls',
  'list_conversations',
  'read_messages',
  'list_groups',
  'get_own_profile',
  'search_messages',
  'list_favorites',
  'list_scheduled_messages',
  'list_moments',
  'read_persona',
  'list_files',
  'read_file',
};

/// Upper bounds of one scheduled prompt, in runes. The prompt is owner text and
/// is encrypted at rest; it never reaches an audit row or a run event.
const int agentSchedulePromptMaxRunes = 2000;

/// How far in the future a schedule may be armed.
const Duration agentScheduleMaxHorizon = Duration(days: 366);

/// How stale a due occurrence may be at creation time (a one-shot "run soon"
/// is allowed, a month-old slot is a client defect).
const Duration agentScheduleMaxPast = Duration(days: 1);

/// Strictly parses one owner-supplied schedule due instant (ISO-8601 string)
/// into UTC, bounded to `[now - maxPast, now + maxHorizon]`. Shared by creation
/// and the explicit reschedule entry so both enforce the same window.
DateTime parseAgentScheduleDueAt(Object? raw, {required DateTime now}) {
  if (raw is! String || raw.length > 64) {
    throw const FormatException('Invalid agent schedule due time');
  }
  final dueAt = DateTime.tryParse(raw)?.toUtc();
  if (dueAt == null ||
      dueAt.isBefore(now.toUtc().subtract(agentScheduleMaxPast)) ||
      dueAt.isAfter(now.toUtc().add(agentScheduleMaxHorizon))) {
    throw const FormatException('Invalid agent schedule due time');
  }
  return dueAt;
}

/// Recurrence of a schedule. The next occurrence is always derived from the
/// previous one, so a host outage skips missed slots instead of replaying them.
enum AgentScheduleRecurrence {
  once('once', null),
  daily('daily', Duration(days: 1)),
  weekly('weekly', Duration(days: 7));

  const AgentScheduleRecurrence(this.wire, this.interval);

  final String wire;
  final Duration? interval;

  static AgentScheduleRecurrence? tryParse(Object? value) {
    for (final recurrence in values) {
      if (recurrence.wire == value) return recurrence;
    }
    return null;
  }

  /// The occurrence strictly after [now], or null for a one-shot schedule.
  ///
  /// Missed slots are skipped whole: a schedule that was due three days ago
  /// fires once now and then resumes on its own cadence, never in a burst.
  DateTime? nextDue(DateTime occurrence, DateTime now) {
    final step = interval;
    if (step == null) return null;
    var next = occurrence.add(step);
    var guard = 0;
    while (!next.isAfter(now) && guard < 10000) {
      next = next.add(step);
      guard++;
    }
    return next;
  }
}

/// Per-run budget caps of one scheduled run.
///
/// A cap can only tighten the live policy budgets ([clampBudgets] takes the
/// minimum), so a schedule can never widen what the owner's policy allows.
final class AgentScheduleCaps {
  const AgentScheduleCaps({
    required this.maxSteps,
    required this.maxToolCalls,
    required this.maxDurationSeconds,
    required this.maxTokens,
    required this.maxCostMicros,
  });

  static const Set<String> keys = {
    'maxSteps',
    'maxToolCalls',
    'maxDurationSeconds',
    'maxTokens',
    'maxCostMicros',
  };

  final int maxSteps;
  final int maxToolCalls;
  final int maxDurationSeconds;
  final int maxTokens;
  final int maxCostMicros;

  Map<String, Object?> toJson() => {
    'maxSteps': maxSteps,
    'maxToolCalls': maxToolCalls,
    'maxDurationSeconds': maxDurationSeconds,
    'maxTokens': maxTokens,
    'maxCostMicros': maxCostMicros,
  };

  /// Strict parse: exactly the declared keys, bounded integers, nothing else.
  factory AgentScheduleCaps.parse(Object? raw) {
    if (raw is! Map || raw.length != keys.length) {
      throw const FormatException('Invalid agent schedule budget caps');
    }
    final values = <String, int>{};
    for (final entry in raw.entries) {
      final key = entry.key;
      final value = entry.value;
      if (key is! String || !keys.contains(key) || value is! int) {
        throw const FormatException('Invalid agent schedule budget caps');
      }
      values[key] = value;
    }
    int bounded(String key, int minimum, int maximum) {
      final value = values[key]!;
      if (value < minimum || value > maximum) {
        throw FormatException('Invalid agent schedule budget cap $key');
      }
      return value;
    }

    return AgentScheduleCaps(
      maxSteps: bounded('maxSteps', 1, 64),
      maxToolCalls: bounded('maxToolCalls', 1, 128),
      maxDurationSeconds: bounded('maxDurationSeconds', 1, 86400),
      maxTokens: bounded('maxTokens', 1, 10000000),
      maxCostMicros: bounded('maxCostMicros', 1, 1000000000000000),
    );
  }

  /// The live budgets with every per-run cap applied. Daily and tool-count
  /// budgets are untouched: they are policy-wide, not per-run.
  AgentBudgets clampBudgets(AgentBudgets live) => AgentBudgets(
    maxSteps: min(maxSteps, live.maxSteps),
    maxToolCalls: min(maxToolCalls, live.maxToolCalls),
    maxDurationSeconds: min(maxDurationSeconds, live.maxDurationSeconds),
    maxTokens: min(maxTokens, live.maxTokens),
    maxCostMicros: min(maxCostMicros, live.maxCostMicros),
    dailyTokens: live.dailyTokens,
    dailyCostMicros: live.dailyCostMicros,
    toolCountCap: live.toolCountCap,
  );
}

/// The structural constraints of ONE scheduled run.
///
/// [allows] is the gate the supervisor and the broker both consult; it answers
/// true only for a tool id that is BOTH in the read tier and in the schedule's
/// own allowlist. A corrupted or hostile stored allowlist therefore cannot
/// widen a scheduled run: an id outside the read tier is dropped here, at
/// construction, and is false forever after.
final class AgentScheduledRun {
  AgentScheduledRun({
    required this.scheduleId,
    required this.occurrenceAt,
    required Iterable<String> allowedToolIds,
    required this.caps,
    this.deliverToChat = false,
    this.scheduleGeneration = 1,
  }) : allowedToolIds = Set.unmodifiable(
         allowedToolIds.where(agentScheduledReadToolIds.contains),
       );

  final String scheduleId;

  /// The due time this run was fired for. It is the idempotency key: the same
  /// `(scheduleId, occurrenceAt)` pair can start at most one run.
  final DateTime occurrenceAt;
  final Set<String> allowedToolIds;
  final AgentScheduleCaps caps;

  /// The schedule generation this occurrence was scanned/claimed under. Owner
  /// enable/disable/reschedule changes it; `markFired` advancing to the next
  /// slot does not. Admission and queued resume refuse to start when the live
  /// row no longer carries this generation.
  final int scheduleGeneration;

  /// The schedule's delivery toggle as captured when this occurrence was fired.
  /// Default off: the answer then stays encrypted on the run row only.
  final bool deliverToChat;

  /// Milliseconds since the epoch of the due occurrence.
  String get occurrenceKey =>
      occurrenceAt.toUtc().millisecondsSinceEpoch.toString();

  /// Synthetic, durable run identity for this occurrence. The `agent_runs`
  /// table is UNIQUE on `source_message_id`, so this string is what makes one
  /// due occurrence start at most one run even across a host restart.
  String get occurrenceSourceId => 'scheduled:$scheduleId:$occurrenceKey';

  /// The sentinel conversation of a scheduled run. It is the run's own scope
  /// marker, never a real conversation: the run reads through its tool
  /// allowlist, and a delivered answer goes to the owner's own direct
  /// conversation only (see `agent_scheduled_delivery.dart`).
  String get sentinelConversationId => 'scheduled:$scheduleId';

  bool allows(String toolId) =>
      agentScheduledReadToolIds.contains(toolId) &&
      allowedToolIds.contains(toolId);
}

/// A strictly parsed creation request for one schedule.
final class AgentScheduleDraft {
  const AgentScheduleDraft({
    required this.ai,
    required this.prompt,
    required this.dueAt,
    required this.recurrence,
    required this.allowedToolIds,
    required this.caps,
    this.deliverToChat = false,
  });

  /// The six required fields plus the one optional delivery toggle. Anything
  /// else in the body is a client defect, not a silently ignored field.
  static const Set<String> keys = {
    'aiId',
    'prompt',
    'dueAt',
    'recurrence',
    'allowedToolIds',
    'budgetCaps',
  };

  /// The optional key: accepted, strictly typed, and absent means DEFAULT OFF.
  static const String deliverToChatKey = 'deliverToChat';

  final AiId ai;
  final String prompt;
  final DateTime dueAt;
  final AgentScheduleRecurrence recurrence;
  final List<String> allowedToolIds;
  final AgentScheduleCaps caps;

  /// Explicit per-schedule delivery opt-in. Default off: the completed answer
  /// is then stored encrypted on the run row and never appended anywhere.
  final bool deliverToChat;

  /// Strict body parse. Unknown keys, missing keys, non-scalar values, an
  /// out-of-window due time and any tool id outside the read tier all throw.
  /// `deliverToChat` is the single optional key: when present it must be a
  /// boolean; when absent delivery stays off.
  factory AgentScheduleDraft.parse(Object? raw, {required DateTime now}) {
    if (raw is! Map ||
        raw.length < keys.length ||
        raw.length > keys.length + 1) {
      throw const FormatException('Invalid agent schedule object');
    }
    final body = <String, Object?>{};
    for (final entry in raw.entries) {
      final key = entry.key;
      if (key is! String || (!keys.contains(key) && key != deliverToChatKey)) {
        throw const FormatException('Unknown agent schedule field');
      }
      body[key] = entry.value;
    }
    if (body.length !=
        keys.length + (body.containsKey(deliverToChatKey) ? 1 : 0)) {
      throw const FormatException('Invalid agent schedule object');
    }
    final rawDeliver = body[deliverToChatKey];
    if (body.containsKey(deliverToChatKey) && rawDeliver is! bool) {
      throw const FormatException('Invalid agent schedule delivery flag');
    }
    final aiId = body['aiId'];
    if (aiId is! String) {
      throw const FormatException('Invalid agent schedule ai');
    }
    final AiId ai;
    try {
      ai = AiId.parse(validateId(aiId, kind: 'ai'));
    } on FormatException {
      throw const FormatException('Invalid agent schedule ai');
    }
    final prompt = body['prompt'];
    if (prompt is! String) {
      throw const FormatException('Invalid agent schedule prompt');
    }
    final trimmedPrompt = prompt.trim();
    final promptRunes = trimmedPrompt.runes.length;
    if (promptRunes == 0 || promptRunes > agentSchedulePromptMaxRunes) {
      throw const FormatException('Invalid agent schedule prompt');
    }
    final dueAt = parseAgentScheduleDueAt(body['dueAt'], now: now);
    final recurrence = AgentScheduleRecurrence.tryParse(body['recurrence']);
    if (recurrence == null) {
      throw const FormatException('Invalid agent schedule recurrence');
    }
    final rawTools = body['allowedToolIds'];
    if (rawTools is! List || rawTools.isEmpty || rawTools.length > 16) {
      throw const FormatException('Invalid agent schedule tool list');
    }
    final tools = <String>{};
    for (final item in rawTools) {
      if (item is! String || !agentScheduledReadToolIds.contains(item)) {
        throw const FormatException(
          'Scheduled runs allow read-tier tools only',
        );
      }
      if (!tools.add(item)) {
        throw const FormatException('Duplicate agent schedule tool');
      }
    }
    final caps = AgentScheduleCaps.parse(body['budgetCaps']);
    return AgentScheduleDraft(
      ai: ai,
      prompt: trimmedPrompt,
      dueAt: dueAt,
      recurrence: recurrence,
      allowedToolIds: tools.toList()..sort(),
      caps: caps,
      deliverToChat: rawDeliver == true,
    );
  }
}

/// One durable owner-scoped schedule. [prompt] is plaintext in memory only; it
/// is encrypted at rest and never projected into an audit row.
final class AgentSchedule {
  const AgentSchedule({
    required this.id,
    required this.ownerId,
    required this.aiId,
    required this.aiAccountId,
    required this.prompt,
    required this.dueAt,
    required this.recurrence,
    required this.enabled,
    required this.allowedToolIds,
    required this.caps,
    required this.createdAt,
    required this.updatedAt,
    this.deliverToChat = false,
    this.lastRunId,
    this.lastStatus,
    this.lastDeliveryStatus,
    this.lastFiredAt,
    this.consumedOccurrenceAt,
    this.generation = 1,
  });

  final String id;
  final String ownerId;
  final String aiId;
  final String aiAccountId;
  final String prompt;
  final DateTime dueAt;
  final AgentScheduleRecurrence recurrence;
  final bool enabled;
  final List<String> allowedToolIds;
  final AgentScheduleCaps caps;
  final DateTime createdAt;
  final DateTime updatedAt;

  /// Owner-intent generation (R3/G5). Incremented by enable/disable and an
  /// explicit reschedule, never by the scheduler advancing the slot or by the
  /// delivery toggle. Kept internal: the T3 wire projection does not expose it.
  final int generation;

  /// The explicit per-schedule delivery toggle. Default off: the answer of a
  /// completed run then stays encrypted on the run row and is never appended.
  final bool deliverToChat;
  final String? lastRunId;

  /// The wire status of the last run this schedule started, or `duplicate`
  /// when a due occurrence was already claimed. Visible failure surface.
  final String? lastStatus;

  /// The outcome of the last run's answer delivery (`delivered` / `failed`), or
  /// null when delivery never applied (toggle off or no run yet). This is the
  /// schedule-level surface that makes a failed delivery visible.
  final String? lastDeliveryStatus;
  final DateTime? lastFiredAt;

  /// The one-off occurrence this schedule has already consumed, or null.
  ///
  /// A one-off auto-disables once its slot is consumed (`enabled = 0`). That is
  /// exhaust, not an owner decision, and this marker is the only durable way to
  /// tell the two apart: a run that had to queue behind a busy slot must still
  /// start when the slot frees.
  final DateTime? consumedOccurrenceAt;

  /// True when [occurrence] is exactly the one-off occurrence this schedule
  /// already consumed. The schedule is then disabled because it is exhausted.
  bool consumed(DateTime occurrence) =>
      consumedOccurrenceAt != null &&
      consumedOccurrenceAt!.isAtSameMomentAs(occurrence);

  AgentScheduledRun runFor(DateTime occurrence) => AgentScheduledRun(
    scheduleId: id,
    occurrenceAt: occurrence,
    allowedToolIds: allowedToolIds,
    caps: caps,
    deliverToChat: deliverToChat,
    scheduleGeneration: generation,
  );

  AgentSchedule copyWith({
    DateTime? dueAt,
    bool? enabled,
    bool? deliverToChat,
    String? lastRunId,
    String? lastStatus,
    String? lastDeliveryStatus,
    DateTime? lastFiredAt,
    DateTime? updatedAt,
    int? generation,
  }) => AgentSchedule(
    id: id,
    ownerId: ownerId,
    aiId: aiId,
    aiAccountId: aiAccountId,
    prompt: prompt,
    dueAt: dueAt ?? this.dueAt,
    recurrence: recurrence,
    enabled: enabled ?? this.enabled,
    allowedToolIds: allowedToolIds,
    caps: caps,
    createdAt: createdAt,
    updatedAt: updatedAt ?? this.updatedAt,
    deliverToChat: deliverToChat ?? this.deliverToChat,
    lastRunId: lastRunId ?? this.lastRunId,
    lastStatus: lastStatus ?? this.lastStatus,
    lastDeliveryStatus: lastDeliveryStatus ?? this.lastDeliveryStatus,
    lastFiredAt: lastFiredAt ?? this.lastFiredAt,
    consumedOccurrenceAt: consumedOccurrenceAt,
    generation: generation ?? this.generation,
  );

  Map<String, Object?> toJson() => {
    'scheduleId': id,
    'aiId': aiId,
    'prompt': prompt,
    'dueAt': dueAt.toUtc().toIso8601String(),
    'recurrence': recurrence.wire,
    'enabled': enabled,
    'deliverToChat': deliverToChat,
    'allowedToolIds': allowedToolIds,
    'budgetCaps': caps.toJson(),
    'lastRunId': ?lastRunId,
    'lastStatus': ?lastStatus,
    'lastDeliveryStatus': ?lastDeliveryStatus,
    'lastFiredAt': ?lastFiredAt?.toUtc().toIso8601String(),
    'consumedAt': ?consumedOccurrenceAt?.toUtc().toIso8601String(),
    'createdAt': createdAt.toUtc().toIso8601String(),
    'updatedAt': updatedAt.toUtc().toIso8601String(),
  };
}

/// Durable schedule repository. Every mutating call is owner-scoped: the owner
/// is taken from the authenticated principal, never from the body.
abstract interface class AgentScheduleStore {
  Future<Result<AgentSchedule>> create({
    required String ownerId,
    required AgentScheduleDraft draft,
  });

  Future<Result<List<AgentSchedule>>> list({
    required String ownerId,
    String? aiId,
  });

  Future<Result<AgentSchedule>> read({
    required String ownerId,
    required String id,
  });

  Future<Result<AgentSchedule>> setEnabled({
    required String ownerId,
    required String id,
    required bool enabled,
  });

  /// The explicit per-schedule delivery toggle. Independent of enablement: an
  /// owner may arm or disarm delivery while the schedule is disabled.
  Future<Result<AgentSchedule>> setDelivery({
    required String ownerId,
    required String id,
    required bool deliverToChat,
  });

  /// Explicit owner reschedule (G5): moves the due instant while keeping the
  /// current enabled state. A new generation invalidates any occurrence that
  /// was already queued or scanned under the old one. Rescheduling to the same
  /// instant is an idempotent no-op (no generation bump, no audit row).
  Future<Result<AgentSchedule>> reschedule({
    required String ownerId,
    required String id,
    required DateTime dueAt,
  });

  Future<Result<void>> delete({required String ownerId, required String id});

  /// Enabled schedules whose due time has passed, oldest first.
  Future<Result<List<AgentSchedule>>> due({
    required DateTime now,
    int limit = 8,
  });

  /// Records that this schedule just started [runId] as its latest run. Called
  /// right after the occurrence is claimed, BEFORE the run executes, so the
  /// terminal status written by [markOutcome] always lands on the right row.
  Future<bool> declareRun({
    required String id,
    required String runId,
    required String status,
  });

  /// Records that [occurrence] was fired and arms the next occurrence. The CAS
  /// on `due_at` makes a concurrent double fire a no-op; the schedule's run id
  /// and status are owned by [declareRun] / [markOutcome].
  ///
  /// A null [nextDue] means the schedule is exhausted: it is disabled AND the
  /// consumed occurrence is recorded ([AgentSchedule.consumed]), so an
  /// exhausted one-off is distinguishable from one the owner switched off.
  ///
  /// [generation] is the generation the fired occurrence was scanned under.
  /// When given, the advance is fenced on it: a schedule the owner re-armed at
  /// the same instant is a NEW generation and must not have its slot advanced
  /// by the stale run.
  Future<bool> markFired({
    required String id,
    required DateTime occurrence,
    required DateTime? nextDue,
    int? generation,
  });

  /// Advances an occurrence that was already claimed (duplicate admission):
  /// the run exists, so the slot must never be offered again. Consumes the
  /// occurrence exactly like [markFired].
  Future<bool> advanceOccurrence({
    required String id,
    required DateTime occurrence,
    required DateTime? nextDue,
    int? generation,
  });

  /// Records the terminal outcome of the run this schedule started.
  Future<bool> markOutcome({
    required String id,
    required String runId,
    required String status,
  });

  /// Records the delivery outcome of the run this schedule started. Guarded on
  /// `last_run_id`, so a stale run can never overwrite the visible status.
  Future<bool> markDelivery({
    required String id,
    required String runId,
    required String status,
  });
}

/// SQLite schedule repository.
final class SqliteAgentScheduleStore implements AgentScheduleStore {
  SqliteAgentScheduleStore({
    required Database database,
    required ColumnCipher cipher,
    required Clock clock,
    AuditLog? audit,
  }) : _database = database,
       _cipher = cipher,
       _clock = clock,
       _audit = audit;

  final Database _database;
  final ColumnCipher _cipher;
  final Clock _clock;
  final AuditLog? _audit;
  final Random _random = Random.secure();

  static const String _select = '''
SELECT s.id,s.owner_id,s.ai_id,s.prompt,s.due_at,s.recurrence,s.enabled,
 s.deliver_to_chat,s.allowed_tool_ids,s.budget_caps,s.last_run_id,s.last_status,
 s.last_delivery_status,s.last_fired_at,s.consumed_occurrence_at,
 s.created_at,s.updated_at,s.generation,p.account_id AS ai_account_id
FROM agent_schedules s
JOIN ai_profile p ON p.id=s.ai_id
''';

  String _id() =>
      'sch_${_clock.now().microsecondsSinceEpoch.toRadixString(16)}_'
      '${List<int>.generate(10, (_) => _random.nextInt(256)).map((value) => value.toRadixString(16).padLeft(2, '0')).join()}';

  String _aad(String id) => 'agent_schedule:$id';

  /// Resolves the AI the caller owns, returning its AI account id.
  Future<String?> _ownedAiAccount(Tx tx, String ownerId, String aiId) async {
    final rows = await tx.query(
      '''
SELECT p.account_id FROM ai_profile p
JOIN account a ON a.id=p.account_id AND a.kind='ai' AND a.disabled=0
JOIN ai_operator o ON o.ai_id=a.id
JOIN account owner ON owner.id=o.operator_id AND owner.kind='human' AND owner.disabled=0
WHERE p.id=? AND o.operator_id=?
''',
      [aiId, ownerId],
    );
    return rows.isEmpty ? null : rows.single['account_id'] as String;
  }

  AgentSchedule _fromRow(Map<String, Object?> row) {
    final id = row['id'] as String;
    final plain = _cipher.decrypt(row['prompt'] as String, aad: _aad(id));
    if (plain.isErr) throw const FormatException('Unreadable agent schedule');
    final recurrence = AgentScheduleRecurrence.tryParse(row['recurrence']);
    if (recurrence == null) {
      throw const FormatException('Invalid agent schedule recurrence');
    }
    final rawTools = jsonDecode(row['allowed_tool_ids'] as String);
    if (rawTools is! List) {
      throw const FormatException('Invalid agent schedule tools');
    }
    final rawCaps = jsonDecode(row['budget_caps'] as String);
    return AgentSchedule(
      id: id,
      ownerId: row['owner_id'] as String,
      aiId: row['ai_id'] as String,
      aiAccountId: row['ai_account_id'] as String,
      prompt: plain.value,
      dueAt: DateTime.parse(row['due_at'] as String).toUtc(),
      recurrence: recurrence,
      enabled: row['enabled'] == 1,
      allowedToolIds: [
        for (final tool in rawTools)
          if (tool is String && agentScheduledReadToolIds.contains(tool)) tool,
      ],
      caps: AgentScheduleCaps.parse(rawCaps),
      createdAt: DateTime.parse(row['created_at'] as String).toUtc(),
      updatedAt: DateTime.parse(row['updated_at'] as String).toUtc(),
      deliverToChat: row['deliver_to_chat'] == 1,
      lastRunId: row['last_run_id'] as String?,
      lastStatus: row['last_status'] as String?,
      lastDeliveryStatus: row['last_delivery_status'] as String?,
      lastFiredAt: row['last_fired_at'] == null
          ? null
          : DateTime.parse(row['last_fired_at'] as String).toUtc(),
      consumedOccurrenceAt: row['consumed_occurrence_at'] == null
          ? null
          : DateTime.parse(row['consumed_occurrence_at'] as String).toUtc(),
      generation: row['generation'] as int? ?? 1,
    );
  }

  Future<void> _record(
    String ownerId,
    String action,
    String id,
    Map<String, Object?> meta,
  ) async {
    final audit = _audit;
    if (audit == null) return;
    await audit.record(
      AuditEntry(
        at: _clock.now(),
        actorId: ownerId,
        action: action,
        targetKind: 'agent_schedule',
        targetId: id,
        meta: meta,
      ),
    );
  }

  @override
  Future<Result<AgentSchedule>> create({
    required String ownerId,
    required AgentScheduleDraft draft,
  }) async {
    try {
      validateId(ownerId, kind: 'owner');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'Invalid owner');
    }
    return _database.transaction((tx) async {
      final aiAccountId = await _ownedAiAccount(tx, ownerId, draft.ai.value);
      if (aiAccountId == null) {
        return err(FailureCode.notFound, 'AI identity not found');
      }
      final now = _clock.now().toUtc();
      final id = _id();
      final dueAt = draft.dueAt.toUtc();
      await tx.execute(
        '''
INSERT INTO agent_schedules(
 id,owner_id,ai_id,schema_version,prompt,due_at,recurrence,enabled,
 deliver_to_chat,allowed_tool_ids,budget_caps,created_at,updated_at
) VALUES(?,?,?,1,?,?,?,0,?,?,?,?,?)
''',
        [
          id,
          ownerId,
          draft.ai.value,
          _cipher.encrypt(draft.prompt, aad: _aad(id)),
          dueAt.toIso8601String(),
          draft.recurrence.wire,
          draft.deliverToChat ? 1 : 0,
          jsonEncode(draft.allowedToolIds),
          jsonEncode(draft.caps.toJson()),
          now.toIso8601String(),
          now.toIso8601String(),
        ],
      );
      await SqliteAuditLog.recordInTransaction(
        tx,
        AuditEntry(
          at: now,
          actorId: ownerId,
          action: 'agent.schedule.created',
          targetKind: 'agent_schedule',
          targetId: id,
          // Body-free: the prompt is described by its rune count only.
          meta: {
            'aiId': draft.ai.value,
            'recurrence': draft.recurrence.wire,
            'dueAt': dueAt.toIso8601String(),
            'allowedTools': draft.allowedToolIds.join(','),
            'enabled': false,
            'deliverToChat': draft.deliverToChat,
            'promptChars': draft.prompt.runes.length,
          },
        ),
      );
      return Ok(
        AgentSchedule(
          id: id,
          ownerId: ownerId,
          aiId: draft.ai.value,
          aiAccountId: aiAccountId,
          prompt: draft.prompt,
          dueAt: dueAt,
          recurrence: draft.recurrence,
          enabled: false,
          deliverToChat: draft.deliverToChat,
          allowedToolIds: draft.allowedToolIds,
          caps: draft.caps,
          createdAt: now,
          updatedAt: now,
        ),
      );
    });
  }

  @override
  Future<Result<List<AgentSchedule>>> list({
    required String ownerId,
    String? aiId,
  }) async {
    try {
      validateId(ownerId, kind: 'owner');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'Invalid owner');
    }
    if (aiId != null && !RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(aiId)) {
      return err(FailureCode.invalidArgument, 'Invalid agent id');
    }
    final rows = aiId == null
        ? await _database.query(
            '$_select WHERE s.owner_id=? ORDER BY s.created_at DESC,s.id DESC '
            'LIMIT 100',
            [ownerId],
          )
        : await _database.query(
            '$_select WHERE s.owner_id=? AND s.ai_id=? '
            'ORDER BY s.created_at DESC,s.id DESC LIMIT 100',
            [ownerId, aiId],
          );
    try {
      return Ok([for (final row in rows) _fromRow(row)]);
    } on FormatException {
      return err(FailureCode.internal, 'Agent schedules unavailable');
    } on TypeError {
      return err(FailureCode.internal, 'Agent schedules unavailable');
    }
  }

  @override
  Future<Result<AgentSchedule>> read({
    required String ownerId,
    required String id,
  }) async {
    if (!_validScheduleId(id)) {
      return err(FailureCode.notFound, 'Agent schedule not found');
    }
    final rows = await _database.query(
      '$_select WHERE s.id=? AND s.owner_id=?',
      [id, ownerId],
    );
    if (rows.isEmpty) {
      return err(FailureCode.notFound, 'Agent schedule not found');
    }
    try {
      return Ok(_fromRow(rows.single));
    } on FormatException {
      return err(FailureCode.internal, 'Agent schedule unavailable');
    } on TypeError {
      return err(FailureCode.internal, 'Agent schedule unavailable');
    }
  }

  @override
  Future<Result<AgentSchedule>> setEnabled({
    required String ownerId,
    required String id,
    required bool enabled,
  }) async {
    if (!_validScheduleId(id)) {
      return err(FailureCode.notFound, 'Agent schedule not found');
    }
    return _database.transaction((tx) async {
      final rows = await tx.query('$_select WHERE s.id=? AND s.owner_id=?', [
        id,
        ownerId,
      ]);
      if (rows.isEmpty) {
        return err(FailureCode.notFound, 'Agent schedule not found');
      }
      final AgentSchedule current;
      try {
        current = _fromRow(rows.single);
      } on FormatException {
        return err(FailureCode.internal, 'Agent schedule unavailable');
      } on TypeError {
        return err(FailureCode.internal, 'Agent schedule unavailable');
      }
      if (current.enabled == enabled) return Ok(current);
      final now = _clock.now().toUtc();
      // Re-arming an overdue schedule fires one occurrence at the next tick
      // instead of replaying every slot missed while it was off.
      final dueAt = enabled && !current.dueAt.isAfter(now)
          ? now
          : current.dueAt;
      // Owner enable/disable is a new scheduling generation: any occurrence
      // already queued or scanned under the old intent is fenced.
      final generation = current.generation + 1;
      await tx.execute(
        'UPDATE agent_schedules SET enabled=?,due_at=?,generation=?,updated_at=? '
        'WHERE id=? AND owner_id=?',
        [
          enabled ? 1 : 0,
          dueAt.toIso8601String(),
          generation,
          now.toIso8601String(),
          id,
          ownerId,
        ],
      );
      await SqliteAuditLog.recordInTransaction(
        tx,
        AuditEntry(
          at: now,
          actorId: ownerId,
          action: enabled
              ? 'agent.schedule.enabled'
              : 'agent.schedule.disabled',
          targetKind: 'agent_schedule',
          targetId: id,
          meta: {'dueAt': dueAt.toIso8601String()},
        ),
      );
      return Ok(
        current.copyWith(
          enabled: enabled,
          dueAt: dueAt,
          updatedAt: now,
          generation: generation,
        ),
      );
    });
  }

  @override
  Future<Result<AgentSchedule>> setDelivery({
    required String ownerId,
    required String id,
    required bool deliverToChat,
  }) async {
    if (!_validScheduleId(id)) {
      return err(FailureCode.notFound, 'Agent schedule not found');
    }
    return _database.transaction((tx) async {
      final rows = await tx.query('$_select WHERE s.id=? AND s.owner_id=?', [
        id,
        ownerId,
      ]);
      if (rows.isEmpty) {
        return err(FailureCode.notFound, 'Agent schedule not found');
      }
      final AgentSchedule current;
      try {
        current = _fromRow(rows.single);
      } on FormatException {
        return err(FailureCode.internal, 'Agent schedule unavailable');
      } on TypeError {
        return err(FailureCode.internal, 'Agent schedule unavailable');
      }
      if (current.deliverToChat == deliverToChat) return Ok(current);
      final now = _clock.now().toUtc();
      await tx.execute(
        'UPDATE agent_schedules SET deliver_to_chat=?,updated_at=? '
        'WHERE id=? AND owner_id=?',
        [deliverToChat ? 1 : 0, now.toIso8601String(), id, ownerId],
      );
      await SqliteAuditLog.recordInTransaction(
        tx,
        AuditEntry(
          at: now,
          actorId: ownerId,
          action: deliverToChat
              ? 'agent.schedule.delivery_on'
              : 'agent.schedule.delivery_off',
          targetKind: 'agent_schedule',
          targetId: id,
          // Body-free: a boolean preference, no prompt and no answer text.
          meta: {'deliverToChat': deliverToChat},
        ),
      );
      return Ok(current.copyWith(deliverToChat: deliverToChat, updatedAt: now));
    });
  }

  @override
  Future<Result<AgentSchedule>> reschedule({
    required String ownerId,
    required String id,
    required DateTime dueAt,
  }) async {
    if (!_validScheduleId(id)) {
      return err(FailureCode.notFound, 'Agent schedule not found');
    }
    final target = dueAt.toUtc();
    return _database.transaction((tx) async {
      final rows = await tx.query('$_select WHERE s.id=? AND s.owner_id=?', [
        id,
        ownerId,
      ]);
      if (rows.isEmpty) {
        return err(FailureCode.notFound, 'Agent schedule not found');
      }
      final AgentSchedule current;
      try {
        current = _fromRow(rows.single);
      } on FormatException {
        return err(FailureCode.internal, 'Agent schedule unavailable');
      } on TypeError {
        return err(FailureCode.internal, 'Agent schedule unavailable');
      }
      final now = _clock.now().toUtc();
      try {
        parseAgentScheduleDueAt(target.toIso8601String(), now: now);
      } on FormatException {
        return err(
          FailureCode.invalidArgument,
          'Invalid agent schedule due time',
        );
      }
      // Same instant: idempotent no-op, no generation bump and no audit row.
      if (current.dueAt.isAtSameMomentAs(target)) return Ok(current);
      // A real schedule move is owner intent: the new generation fences any
      // occurrence already queued or scanned under the previous instant, while
      // the enabled state is deliberately left as it is.
      final generation = current.generation + 1;
      await tx.execute(
        'UPDATE agent_schedules SET due_at=?,generation=?,updated_at=? '
        'WHERE id=? AND owner_id=?',
        [
          target.toIso8601String(),
          generation,
          now.toIso8601String(),
          id,
          ownerId,
        ],
      );
      await SqliteAuditLog.recordInTransaction(
        tx,
        AuditEntry(
          at: now,
          actorId: ownerId,
          action: 'agent.schedule.rescheduled',
          targetKind: 'agent_schedule',
          targetId: id,
          meta: {'dueAt': target.toIso8601String(), 'generation': generation},
        ),
      );
      return Ok(
        current.copyWith(dueAt: target, updatedAt: now, generation: generation),
      );
    });
  }

  @override
  Future<Result<void>> delete({
    required String ownerId,
    required String id,
  }) async {
    if (!_validScheduleId(id)) {
      return err(FailureCode.notFound, 'Agent schedule not found');
    }
    return _database.transaction((tx) async {
      final removed = await tx.execute(
        'DELETE FROM agent_schedules WHERE id=? AND owner_id=?',
        [id, ownerId],
      );
      if (removed != 1) {
        return err(FailureCode.notFound, 'Agent schedule not found');
      }
      final now = _clock.now().toUtc();
      await SqliteAuditLog.recordInTransaction(
        tx,
        AuditEntry(
          at: now,
          actorId: ownerId,
          action: 'agent.schedule.deleted',
          targetKind: 'agent_schedule',
          targetId: id,
        ),
      );
      return const Ok(null);
    });
  }

  @override
  Future<Result<List<AgentSchedule>>> due({
    required DateTime now,
    int limit = 8,
  }) async {
    if (limit < 1 || limit > 64) {
      return err(FailureCode.invalidArgument, 'Invalid agent schedule limit');
    }
    final rows = await _database.query(
      '''
SELECT s.id,s.owner_id,s.ai_id,s.prompt,s.due_at,s.recurrence,s.enabled,
 s.deliver_to_chat,s.allowed_tool_ids,s.budget_caps,s.last_run_id,
 s.last_status,s.last_delivery_status,s.last_fired_at,s.consumed_occurrence_at,
 s.created_at,s.updated_at,s.generation,p.account_id AS ai_account_id
FROM agent_schedules s
JOIN ai_profile p ON p.id=s.ai_id
JOIN account a ON a.id=p.account_id AND a.kind='ai' AND a.disabled=0
JOIN ai_operator o ON o.ai_id=a.id AND o.operator_id=s.owner_id
JOIN account owner ON owner.id=s.owner_id AND owner.kind='human' AND owner.disabled=0
WHERE s.enabled=1 AND s.due_at<=?
ORDER BY s.due_at,s.id LIMIT ?
''',
      [now.toUtc().toIso8601String(), limit],
    );
    final result = <AgentSchedule>[];
    for (final row in rows) {
      try {
        result.add(_fromRow(row));
      } catch (_) {
        // An unreadable schedule is failed closed and disabled: it can never
        // run, and it must not be retried forever on every tick. The audit row
        // is the visible failure surface.
        final id = row['id'] as String;
        final ownerId = row['owner_id'] as String;
        await _database.execute(
          'UPDATE agent_schedules SET enabled=0,last_status=?,updated_at=? '
          'WHERE id=?',
          ['failed', _clock.now().toUtc().toIso8601String(), id],
        );
        await _record(ownerId, 'agent.schedule.failed', id, const {
          'errorCode': 'schedule_unreadable',
          'disabled': true,
        });
      }
    }
    return Ok(result);
  }

  @override
  Future<bool> declareRun({
    required String id,
    required String runId,
    required String status,
  }) async {
    final now = _clock.now().toUtc();
    final updated = await _database.execute(
      'UPDATE agent_schedules SET last_run_id=?,last_status=?,last_fired_at=?,'
      'updated_at=? WHERE id=?',
      [runId, status, now.toIso8601String(), now.toIso8601String(), id],
    );
    return updated == 1;
  }

  @override
  Future<bool> markFired({
    required String id,
    required DateTime occurrence,
    required DateTime? nextDue,
    int? generation,
  }) => _advance(
    id: id,
    occurrence: occurrence,
    nextDue: nextDue,
    generation: generation,
  );

  @override
  Future<bool> advanceOccurrence({
    required String id,
    required DateTime occurrence,
    required DateTime? nextDue,
    int? generation,
  }) => _advance(
    id: id,
    occurrence: occurrence,
    nextDue: nextDue,
    generation: generation,
  );

  /// Consumes [occurrence] (CAS on the slot AND on `enabled = 1`, plus the
  /// generation when supplied) and arms [nextDue]. A null [nextDue] means there
  /// is no next occurrence: the schedule is exhausted, so it disables AND
  /// records which occurrence was consumed. The marker is what tells
  /// "exhausted" apart from "the owner switched it off", so a queued one-off
  /// run is not failed as `schedule_disabled` when its slot frees.
  Future<bool> _advance({
    required String id,
    required DateTime occurrence,
    required DateTime? nextDue,
    int? generation,
  }) async {
    final now = _clock.now().toUtc();
    final consumed = nextDue == null
        ? occurrence.toUtc().toIso8601String()
        : null;
    final updated = generation == null
        ? await _database.execute(
            'UPDATE agent_schedules SET due_at=?,enabled=?,'
            'consumed_occurrence_at=COALESCE(?,consumed_occurrence_at),updated_at=? '
            'WHERE id=? AND due_at=? AND enabled=1',
            [
              (nextDue ?? occurrence).toUtc().toIso8601String(),
              nextDue == null ? 0 : 1,
              consumed,
              now.toIso8601String(),
              id,
              occurrence.toUtc().toIso8601String(),
            ],
          )
        : await _database.execute(
            'UPDATE agent_schedules SET due_at=?,enabled=?,'
            'consumed_occurrence_at=COALESCE(?,consumed_occurrence_at),updated_at=? '
            'WHERE id=? AND due_at=? AND enabled=1 AND generation=?',
            [
              (nextDue ?? occurrence).toUtc().toIso8601String(),
              nextDue == null ? 0 : 1,
              consumed,
              now.toIso8601String(),
              id,
              occurrence.toUtc().toIso8601String(),
              generation,
            ],
          );
    return updated == 1;
  }

  @override
  Future<bool> markOutcome({
    required String id,
    required String runId,
    required String status,
  }) async {
    final updated = await _database.execute(
      'UPDATE agent_schedules SET last_status=?,updated_at=? '
      'WHERE id=? AND last_run_id=?',
      [status, _clock.now().toUtc().toIso8601String(), id, runId],
    );
    return updated == 1;
  }

  @override
  Future<bool> markDelivery({
    required String id,
    required String runId,
    required String status,
  }) async {
    final updated = await _database.execute(
      'UPDATE agent_schedules SET last_delivery_status=?,updated_at=? '
      'WHERE id=? AND last_run_id=?',
      [status, _clock.now().toUtc().toIso8601String(), id, runId],
    );
    return updated == 1;
  }
}

bool _validScheduleId(String id) =>
    RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(id);

/// A policy-store decorator that applies one schedule's per-run budget caps to
/// every read. The model proxy reads budgets through the store, so wrapping it
/// is what makes the token/cost/duration caps hold even for a long run that
/// re-reads a live policy.
final class AgentCappedPolicyStore implements AgentPolicyStore {
  AgentCappedPolicyStore({
    required AgentPolicyStore inner,
    required AgentScheduleCaps caps,
  }) : _inner = inner,
       _caps = caps;

  final AgentPolicyStore _inner;
  final AgentScheduleCaps _caps;

  AgentPolicy _cap(AgentPolicy policy) =>
      policy.copyWith(budgets: _caps.clampBudgets(policy.budgets));

  @override
  Future<Result<AgentPolicy>> read({
    required String ownerId,
    required AiId ai,
  }) async {
    final result = await _inner.read(ownerId: ownerId, ai: ai);
    return result.isErr ? result : Ok(_cap(result.value));
  }

  @override
  Future<Result<AgentPolicy>> write({
    required String ownerId,
    required AiId ai,
    required int expectedRevision,
    required AgentPolicy policy,
  }) => _inner.write(
    ownerId: ownerId,
    ai: ai,
    expectedRevision: expectedRevision,
    policy: policy,
  );
}

/// What one due occurrence turned into.
enum AgentScheduledLaunchState {
  /// The occurrence was claimed and its run occupied the slot.
  started,

  /// The occurrence was claimed and its run is durably queued behind the slot.
  queued,

  /// The occurrence was already claimed: nothing was written and nothing ran.
  duplicate,

  /// The occurrence could not be claimed because the schedule is no longer the
  /// one this batch scanned: the owner disabled it, re-armed it to another slot
  /// or deleted it after the due scan. Nothing was written and nothing ran.
  skipped,

  /// The occurrence was refused (policy off, no read tool, schedule gone).
  /// A failed run row plus an audit row make the refusal visible.
  rejected,
}

final class AgentScheduledAdmission {
  const AgentScheduledAdmission(this.state, {this.runId, this.errorCode});

  const AgentScheduledAdmission.duplicate()
    : state = AgentScheduledLaunchState.duplicate,
      runId = null,
      errorCode = null;

  /// The scanned occurrence lost its claim: no run row, no event, no model
  /// call. [errorCode] says why (`schedule_disabled`, `schedule_rescheduled`,
  /// `schedule_unavailable`) so the caller can leave a visible audit trace.
  const AgentScheduledAdmission.skipped(String reason)
    : state = AgentScheduledLaunchState.skipped,
      runId = null,
      errorCode = reason;

  final AgentScheduledLaunchState state;
  final String? runId;
  final String? errorCode;

  bool get claimed =>
      state == AgentScheduledLaunchState.started ||
      state == AgentScheduledLaunchState.queued;
}
