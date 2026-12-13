import 'package:jingyu_core/jingyu_core.dart';

import '../storage/database.dart';

/// Bounds of the read-only agent cost window. The default is one week; the cap
/// keeps both the SQL window and the projected bucket list naturally bounded.
const int minAgentUsageDays = 1;
const int maxAgentUsageDays = 30;
const int defaultAgentUsageDays = 7;

/// Read-only, owner-scoped agent-layer cost/usage aggregation for the cost panel.
///
/// Implementations aggregate only the tables that already exist:
/// * `usage_ledger` rows with `layer='agent'` for provider-reported tokens;
/// * `agent_model_usage` for the settled cost companion of the same request.
///
/// They never write, settle or reconcile a row, never estimate a missing value
/// and never project message bodies, tool arguments, provider credentials or
/// another owner's identifiers. There is deliberately no model-level breakdown:
/// neither table records a model column, so the only honest grouping keys are
/// the recorded budget day and (optionally) the AI profile.
abstract interface class AgentUsageReport {
  /// Aggregates the last [days] recorded budget days for [ownerId].
  ///
  /// [ownerId] is the authenticated principal's own account; it is never taken
  /// from a body, query or model. [aiId] optionally narrows the aggregation to
  /// one AI profile, which must still belong to [ownerId] for any row to match.
  Future<Result<AgentUsageView>> read({
    required String ownerId,
    String? aiId,
    int days = defaultAgentUsageDays,
  });
}

/// One projected budget-day bucket. Counters are exact: tokens stay decimal
/// strings because the ledger stores them as TEXT to avoid int64 overflow.
final class AgentUsageDayView {
  const AgentUsageDayView({
    required this.budgetDay,
    this.aiId,
    required this.inputTokens,
    required this.outputTokens,
    required this.totalTokens,
    required this.costMicros,
    required this.requests,
    required this.unknownUsageRequests,
    required this.unsettledCostRows,
  });

  /// The recorded civil ledger day (`YYYY-MM-DD`), not a host-local invention.
  final String budgetDay;

  /// The filtered AI profile; null when the bucket sums every AI of the owner.
  final String? aiId;

  final BigInt inputTokens;
  final BigInt outputTokens;
  final BigInt totalTokens;

  /// Settled provider cost in micros. Unsettled rows contribute nothing.
  final int costMicros;

  /// Agent-layer model requests recorded on this day.
  final int requests;

  /// Requests whose provider usage is still unresolved (`source_usage_unknown`).
  final int unknownUsageRequests;

  /// Cost rows whose `cost_micros` is still null (started, never settled).
  final int unsettledCostRows;

  Map<String, Object?> toJson() => {
    'day': budgetDay,
    'aiId': ?aiId,
    'inputTokens': inputTokens.toString(),
    'outputTokens': outputTokens.toString(),
    'totalTokens': totalTokens.toString(),
    'costMicros': costMicros,
    'requests': requests,
    'unknownUsageRequests': unknownUsageRequests,
    'unsettledCostRows': unsettledCostRows,
  };
}

/// Sum over every bucket of the window.
final class AgentUsageTotals {
  const AgentUsageTotals({
    required this.inputTokens,
    required this.outputTokens,
    required this.totalTokens,
    required this.costMicros,
    required this.requests,
    required this.unknownUsageRequests,
    required this.unsettledCostRows,
  });

  final BigInt inputTokens;
  final BigInt outputTokens;
  final BigInt totalTokens;
  final int costMicros;
  final int requests;
  final int unknownUsageRequests;
  final int unsettledCostRows;

  Map<String, Object?> toJson() => {
    'inputTokens': inputTokens.toString(),
    'outputTokens': outputTokens.toString(),
    'totalTokens': totalTokens.toString(),
    'costMicros': costMicros,
    'requests': requests,
    'unknownUsageRequests': unknownUsageRequests,
    'unsettledCostRows': unsettledCostRows,
  };
}

/// The whole window: exactly [windowDays] day buckets, oldest first.
final class AgentUsageView {
  const AgentUsageView({
    required this.windowDays,
    required this.offsetMinutes,
    required this.startDay,
    required this.endDay,
    this.aiId,
    required this.totals,
    required this.days,
  });

  /// The requested window length in recorded budget days (1..30).
  final int windowDays;

  /// The stored budget offset the window was anchored with.
  final int offsetMinutes;

  final String startDay;
  final String endDay;

  /// Present only when the request filtered one AI profile.
  final String? aiId;

  final AgentUsageTotals totals;
  final List<AgentUsageDayView> days;

  Map<String, Object?> toJson() => {
    'window': 'agentRolling',
    'basis': 'recordedBudgetDay',
    'windowDays': windowDays,
    'offsetMinutes': offsetMinutes,
    'startDay': startDay,
    'endDay': endDay,
    'aiId': ?aiId,
    'totals': totals.toJson(),
    'days': [for (final day in days) day.toJson()],
    // Counts are the evidence; this flag only spares the panel the derivation.
    'incomplete':
        totals.unknownUsageRequests > 0 || totals.unsettledCostRows > 0,
  };
}

/// SQLite implementation over the existing P1 agent tables.
///
/// Every query is parameterized by the caller's owner id, and the requested
/// window is at most [maxAgentUsageDays] civil days, so a bucket list can never
/// grow with the owner's history.
final class SqliteAgentUsageReport implements AgentUsageReport {
  SqliteAgentUsageReport({required Database database, required Clock clock})
    : _database = database,
      _clock = clock;

  final Database _database;
  final Clock _clock;

  /// Same shape the agent run routes accept for an AI profile id.
  static final RegExp _aiIdPattern = RegExp(r'^[A-Za-z0-9_-]{1,128}$');

  /// The ledger stores a plain decimal counter; never reinterpret it as `int`.
  static final RegExp _decimal = RegExp(r'^(0|[1-9][0-9]*)$');

  @override
  Future<Result<AgentUsageView>> read({
    required String ownerId,
    String? aiId,
    int days = defaultAgentUsageDays,
  }) async {
    if (days < minAgentUsageDays || days > maxAgentUsageDays) {
      return err(FailureCode.invalidArgument, 'Invalid agent usage window');
    }
    if (aiId != null && !_aiIdPattern.hasMatch(aiId)) {
      return err(FailureCode.invalidArgument, 'Invalid agent id');
    }
    try {
      return await _database.transaction(
        (tx) => _readInTransaction(tx, ownerId, aiId, days),
      );
    } catch (_) {
      // Storage drift or an undecodable counter is never projected.
      return err(FailureCode.internal, 'Agent usage unavailable');
    }
  }

  Future<Result<AgentUsageView>> _readInTransaction(
    Tx tx,
    String ownerId,
    String? aiId,
    int days,
  ) async {
    validateId(ownerId, kind: 'owner');
    final offsetMinutes = await _offsetMinutes(tx, ownerId, aiId);
    final shifted = _clock.now().toUtc().add(
      Duration(minutes: offsetMinutes),
    );
    final end = DateTime.utc(shifted.year, shifted.month, shifted.day);
    final dates = [
      for (var i = days - 1; i >= 0; i--)
        dayKey(end.subtract(Duration(days: i))),
    ];
    final buckets = <String, _Bucket>{
      for (final date in dates) date: _Bucket(),
    };
    final placeholders = List.filled(dates.length, '?').join(',');
    final args = <Object?>[
      ownerId,
      ?aiId,
      ...dates,
    ];
    final ledger = await tx.query(
      aiId == null
          ? '''
SELECT budget_day,input_tokens,output_tokens,total_tokens,source_usage_unknown
FROM usage_ledger
WHERE owner_id=? AND layer='agent' AND budget_day IN ($placeholders)
'''
          : '''
SELECT budget_day,input_tokens,output_tokens,total_tokens,source_usage_unknown
FROM usage_ledger
WHERE owner_id=? AND ai_id=? AND layer='agent' AND budget_day IN ($placeholders)
''',
      args,
    );
    for (final row in ledger) {
      final bucket = buckets[row['budget_day']];
      if (bucket == null) throw const FormatException('Unrecorded usage day');
      bucket.requests += 1;
      if (row['source_usage_unknown'] == 1) {
        bucket.unknownUsageRequests += 1;
        continue;
      }
      if (row['source_usage_unknown'] != 0) {
        throw const FormatException('Invalid recorded usage status');
      }
      final input = _counter(row['input_tokens']);
      final output = _counter(row['output_tokens']);
      final total = _counter(row['total_tokens']);
      if (input + output != total) {
        throw const FormatException('Inconsistent recorded usage');
      }
      bucket.inputTokens += input;
      bucket.outputTokens += output;
      bucket.totalTokens += total;
    }
    final costs = await tx.query(
      aiId == null
          ? '''
SELECT budget_day,cost_micros FROM agent_model_usage
WHERE owner_id=? AND budget_day IN ($placeholders)
'''
          : '''
SELECT budget_day,cost_micros FROM agent_model_usage
WHERE owner_id=? AND ai_id=? AND budget_day IN ($placeholders)
''',
      args,
    );
    for (final row in costs) {
      final bucket = buckets[row['budget_day']];
      if (bucket == null) throw const FormatException('Unrecorded cost day');
      final micros = row['cost_micros'];
      if (micros == null) {
        // Started and never settled: counted, never guessed as zero cost.
        bucket.unsettledCostRows += 1;
        continue;
      }
      if (micros is! int || micros < 0) {
        throw const FormatException('Invalid recorded cost');
      }
      bucket.costMicros += micros;
    }
    final totals = _Bucket();
    for (final bucket in buckets.values) {
      totals.add(bucket);
    }
    return Ok(
      AgentUsageView(
        windowDays: days,
        offsetMinutes: offsetMinutes,
        startDay: dates.first,
        endDay: dates.last,
        aiId: aiId,
        totals: AgentUsageTotals(
          inputTokens: totals.inputTokens,
          outputTokens: totals.outputTokens,
          totalTokens: totals.totalTokens,
          costMicros: totals.costMicros,
          requests: totals.requests,
          unknownUsageRequests: totals.unknownUsageRequests,
          unsettledCostRows: totals.unsettledCostRows,
        ),
        days: [for (final date in dates) buckets[date]!.view(date, aiId)],
      ),
    );
  }

  /// The ledger day is the civil day under the owner/AI's stored UTC offset, so
  /// the window is anchored the same way the agent proxy budgets. A legacy null
  /// offset falls back to UTC; when no AI is selected the largest stored offset
  /// anchors the window, which keeps every AI's current day inside it.
  Future<int> _offsetMinutes(Tx tx, String ownerId, String? aiId) async {
    final rows = await tx.query(
      aiId == null
          ? 'SELECT MAX(offset_minutes) AS offset_minutes FROM usage_budget WHERE owner_id=?'
          : 'SELECT offset_minutes FROM usage_budget WHERE owner_id=? AND ai_id=?',
      [ownerId, ?aiId],
    );
    final raw = rows.singleOrNull?['offset_minutes'];
    return raw is int && raw >= -840 && raw <= 840 ? raw : 0;
  }

  BigInt _counter(Object? value) {
    if (value is! String || !_decimal.hasMatch(value)) {
      throw const FormatException('Invalid recorded counter');
    }
    return BigInt.parse(value);
  }
}

final class _Bucket {
  BigInt inputTokens = BigInt.zero;
  BigInt outputTokens = BigInt.zero;
  BigInt totalTokens = BigInt.zero;
  int costMicros = 0;
  int requests = 0;
  int unknownUsageRequests = 0;
  int unsettledCostRows = 0;

  void add(_Bucket other) {
    inputTokens += other.inputTokens;
    outputTokens += other.outputTokens;
    totalTokens += other.totalTokens;
    costMicros += other.costMicros;
    requests += other.requests;
    unknownUsageRequests += other.unknownUsageRequests;
    unsettledCostRows += other.unsettledCostRows;
  }

  AgentUsageDayView view(String budgetDay, String? aiId) => AgentUsageDayView(
    budgetDay: budgetDay,
    aiId: aiId,
    inputTokens: inputTokens,
    outputTokens: outputTokens,
    totalTokens: totalTokens,
    costMicros: costMicros,
    requests: requests,
    unknownUsageRequests: unknownUsageRequests,
    unsettledCostRows: unsettledCostRows,
  );
}
