import 'dart:async';

import 'package:flutter_agent_harness/flutter_agent_harness.dart'
    hide Err, Ok, Result, SqliteDatabase;
import 'package:jingyu_core/jingyu_core.dart';

import '../storage/database.dart';
import '../storage/usage_reservation.dart';
import 'agent_policy_store.dart';

/// Budgeting StreamFunction for one complete-agent run.
///
/// The proxy reserves a distinct `agent` row in the existing usage ledger,
/// settles only provider-reported usage, and turns an over-budget completion
/// into an error terminal after durable settlement. It never invents tokens.
final class AgentModelProxy {
  AgentModelProxy({
    required StreamFunction inner,
    required Database database,
    required Clock clock,
    required AgentPolicyStore policyStore,
    required String ownerId,
    required AiId ai,
    required String runId,
    required DateTime startedAt,
  }) : _inner = inner,
       _database = database,
       _clock = clock,
       _policyStore = policyStore,
       _ownerId = ownerId,
       _ai = ai,
       _runId = runId,
       _startedAt = startedAt;

  final StreamFunction _inner;
  final Database _database;
  final Clock _clock;
  final AgentPolicyStore _policyStore;
  final String _ownerId;
  final AiId _ai;
  final String _runId;
  final DateTime _startedAt;

  int _calls = 0;
  int _runTokens = 0;
  int _runCostMicros = 0;

  StreamFunction get streamFunction => call;

  AssistantMessageEventStream call(
    Model model,
    Context context, {
    CancelToken? cancelToken,
  }) {
    final outer = AssistantMessageEventStream(traced: false);
    unawaited(_pump(outer, model, context, cancelToken));
    return outer;
  }

  Future<void> _pump(
    AssistantMessageEventStream outer,
    Model model,
    Context context,
    CancelToken? cancelToken,
  ) async {
    try {
      if (cancelToken?.isCancelled == true) {
        outer.push(
          _error(model, 'Operation aborted', reason: StopReason.aborted),
        );
        return;
      }
      final begun = await _begin();
      if (begun.error != null) {
        outer.push(_error(model, begun.error!));
        return;
      }
      _calls++;
      final stream = _inner(model, context, cancelToken: cancelToken);
      await for (final event in stream) {
        final policy = await _readPolicy();
        if (policy == null) {
          outer.push(_error(model, 'Agent policy disabled'));
          return;
        }
        if (event is DoneEvent) {
          // A terminal provider report is settled before any budget check so
          // real usage is never dropped, even when the run outlived its
          // duration; the hard stop is applied after durable settlement.
          final failure = await _settleAndCheck(event.message.usage, policy);
          final expired =
              _elapsed(policy) >= policy.budgets.maxDurationSeconds;
          outer.push(
            failure != null
                ? _error(model, failure, usage: event.message.usage)
                : expired
                ? _error(
                    model,
                    'Agent budget exhausted',
                    usage: event.message.usage,
                  )
                : event,
          );
          return;
        }
        if (event is ErrorEvent) {
          if (_knownUsage(event.error.usage)) {
            final failure = await _settleAndCheck(event.error.usage, policy);
            if (failure != null) {
              outer.push(_error(model, failure, usage: event.error.usage));
              return;
            }
          }
          outer.push(event);
          return;
        }
        if (_elapsed(policy) >= policy.budgets.maxDurationSeconds) {
          outer.push(_error(model, 'Agent budget exhausted'));
          return;
        }
        outer.push(event);
      }
      outer.push(_error(model, 'Agent model unavailable'));
    } catch (_) {
      // Provider and storage details can contain credentials or prompt text.
      outer.push(_error(model, 'Agent model unavailable'));
    } finally {
      outer.end();
    }
  }

  Future<AgentPolicy?> _readPolicy() async {
    final result = await _policyStore.read(ownerId: _ownerId, ai: _ai);
    if (result.isErr ||
        !result.value.enabled ||
        result.value.scenarios[AgentScenario.privateChat] != true) {
      return null;
    }
    return result.value;
  }

  int _elapsed(AgentPolicy policy) =>
      _clock.now().toUtc().difference(_startedAt.toUtc()).inSeconds;

  Future<_BeginResult> _begin() async {
    final policy = await _readPolicy();
    if (policy == null) {
      return const _BeginResult(error: 'Agent policy disabled');
    }
    final budgets = policy.budgets;
    if (_calls >= budgets.maxSteps ||
        _runTokens >= budgets.maxTokens ||
        _runCostMicros >= budgets.maxCostMicros ||
        _elapsed(policy) >= budgets.maxDurationSeconds) {
      return const _BeginResult(error: 'Agent budget exhausted');
    }
    final requestId = '${_runId}_model_${_calls + 1}';
    return _database.transaction((tx) async {
      final owner = await tx.query(
        '''
SELECT 1 FROM ai_profile p
JOIN account a ON a.id=p.account_id AND a.kind='ai' AND a.disabled=0
JOIN ai_operator o ON o.ai_id=a.id
JOIN account h ON h.id=o.operator_id AND h.kind='human' AND h.disabled=0
WHERE p.id=? AND o.operator_id=?
''',
        [_ai.value, _ownerId],
      );
      if (owner.isEmpty) {
        return const _BeginResult(error: 'Agent policy disabled');
      }
      final unknown = await tx.query(
        "SELECT layer,budget_day,offset_minutes FROM usage_ledger WHERE owner_id=? AND ai_id=? AND layer='agent' AND source_usage_unknown=1",
        [_ownerId, _ai.value],
      );
      if (unknown.any(
        (row) => usageReservationBlocks(
          layer: row['layer'] as String,
          budgetDay: row['budget_day'] as String,
          offsetMinutes: row['offset_minutes'] as int,
          now: _clock.now(),
        ),
      )) {
        return const _BeginResult(error: 'Agent model usage unavailable');
      }
      final config = await tx.query(
        'SELECT offset_minutes FROM usage_budget WHERE owner_id=? AND ai_id=?',
        [_ownerId, _ai.value],
      );
      final configuredOffset = config.singleOrNull?['offset_minutes'];
      final offset =
          configuredOffset is int &&
              configuredOffset >= -840 &&
              configuredOffset <= 840
          ? configuredOffset
          : 0;
      final day = _clock
          .now()
          .toUtc()
          .add(Duration(minutes: offset))
          .toIso8601String()
          .substring(0, 10);
      final rows = await tx.query(
        "SELECT total_tokens FROM usage_ledger WHERE owner_id=? AND ai_id=? AND layer='agent' AND budget_day=? AND source_usage_unknown=0",
        [_ownerId, _ai.value, day],
      );
      var dailyTokens = BigInt.zero;
      for (final row in rows) {
        dailyTokens += BigInt.parse(row['total_tokens'] as String);
      }
      final costRows = await tx.query(
        'SELECT cost_micros FROM agent_model_usage WHERE owner_id=? AND ai_id=? AND budget_day=? AND cost_micros IS NOT NULL',
        [_ownerId, _ai.value, day],
      );
      var dailyCost = BigInt.zero;
      for (final row in costRows) {
        dailyCost += BigInt.from(row['cost_micros'] as int);
      }
      if (dailyTokens >= BigInt.from(budgets.dailyTokens) ||
          dailyCost >= BigInt.from(budgets.dailyCostMicros)) {
        return const _BeginResult(error: 'Agent budget exhausted');
      }
      final now = _clock.now().toUtc().toIso8601String();
      await tx.execute(
        '''
INSERT INTO usage_ledger(
 owner_id,ai_id,request_id,budget_day,offset_minutes,layer,capability,source_usage_unknown
) VALUES(?,?,?,?,?,'agent','chat',1)
''',
        [_ownerId, _ai.value, requestId, day, offset],
      );
      await tx.execute(
        '''
INSERT INTO agent_model_usage(
 owner_id,ai_id,request_id,run_id,budget_day,cost_micros,created_at
) VALUES(?,?,?,?,?,NULL,?)
''',
        [_ownerId, _ai.value, requestId, _runId, day, now],
      );
      return _BeginResult(requestId: requestId, day: day);
    });
  }

  bool _knownUsage(Usage usage) =>
      usage.input >= 0 &&
      usage.output >= 0 &&
      usage.cacheRead >= 0 &&
      usage.cacheWrite >= 0 &&
      usage.totalTokens > 0 &&
      // The harness reports cache reads/writes separately from uncached
      // input, while totalTokens includes all four buckets. DeepSeek returns a
      // large prompt-cache hit on tool-calling turns, so validating only
      // input + output rejects a real provider report as unknown usage.
      BigInt.from(usage.input) +
              BigInt.from(usage.output) +
              BigInt.from(usage.cacheRead) +
              BigInt.from(usage.cacheWrite) ==
          BigInt.from(usage.totalTokens) &&
      usage.cost.total.isFinite &&
      usage.cost.total >= 0;

  Future<String?> _settleAndCheck(Usage usage, AgentPolicy policy) async {
    if (!_knownUsage(usage)) return 'Agent model unavailable';
    final cost = (usage.cost.total * 1000000).round();
    final requestId = '${_runId}_model_$_calls';
    // usage_ledger keeps the host-wide contract input + output == total. The
    // harness separates cache reads/writes from uncached input, so fold both
    // cache buckets into the stored input while keeping the provider total.
    final ledgerInput =
        BigInt.from(usage.input) +
        BigInt.from(usage.cacheRead) +
        BigInt.from(usage.cacheWrite);
    await _database.transaction((tx) async {
      final rows = await tx.query(
        "SELECT budget_day FROM usage_ledger WHERE owner_id=? AND ai_id=? AND request_id=? AND layer='agent' AND source_usage_unknown=1",
        [_ownerId, _ai.value, requestId],
      );
      if (rows.length != 1) throw StateError('Agent usage reservation missing');
      await tx.execute(
        '''
UPDATE usage_ledger SET input_tokens=?,output_tokens=?,total_tokens=?,source_usage_unknown=0
WHERE owner_id=? AND ai_id=? AND request_id=? AND layer='agent' AND source_usage_unknown=1
''',
        [
          ledgerInput.toString(),
          usage.output.toString(),
          usage.totalTokens.toString(),
          _ownerId,
          _ai.value,
          requestId,
        ],
      );
      await tx.execute(
        '''
UPDATE agent_model_usage SET cost_micros=?,settled_at=?
WHERE owner_id=? AND ai_id=? AND request_id=? AND cost_micros IS NULL
''',
        [
          cost,
          _clock.now().toUtc().toIso8601String(),
          _ownerId,
          _ai.value,
          requestId,
        ],
      );
    });
    _runTokens += usage.totalTokens;
    _runCostMicros += cost;
    final budgets = policy.budgets;
    if (_runTokens > budgets.maxTokens ||
        _runCostMicros > budgets.maxCostMicros) {
      return 'Agent budget exhausted';
    }
    final day = _clock.now().toUtc().toIso8601String().substring(0, 10);
    final row = await _database.query(
      'SELECT budget_day,offset_minutes FROM usage_ledger WHERE owner_id=? AND ai_id=? AND request_id=?',
      [_ownerId, _ai.value, requestId],
    );
    final storedDay = row.single['budget_day'] as String;
    final offset = row.single['offset_minutes'] as int;
    final currentDay = _clock
        .now()
        .toUtc()
        .add(Duration(minutes: offset))
        .toIso8601String()
        .substring(0, 10);
    if (storedDay != currentDay && day != storedDay) {
      return 'Agent budget exhausted';
    }
    final totals = await _database.query(
      "SELECT total_tokens FROM usage_ledger WHERE owner_id=? AND ai_id=? AND layer='agent' AND budget_day=? AND source_usage_unknown=0",
      [_ownerId, _ai.value, storedDay],
    );
    var dailyTokens = BigInt.zero;
    for (final item in totals) {
      dailyTokens += BigInt.parse(item['total_tokens'] as String);
    }
    final costs = await _database.query(
      'SELECT cost_micros FROM agent_model_usage WHERE owner_id=? AND ai_id=? AND budget_day=? AND cost_micros IS NOT NULL',
      [_ownerId, _ai.value, storedDay],
    );
    var dailyCost = BigInt.zero;
    for (final item in costs) {
      dailyCost += BigInt.from(item['cost_micros'] as int);
    }
    if (dailyTokens > BigInt.from(budgets.dailyTokens) ||
        dailyCost > BigInt.from(budgets.dailyCostMicros)) {
      return 'Agent budget exhausted';
    }
    return null;
  }

  ErrorEvent _error(
    Model model,
    String message, {
    StopReason reason = StopReason.error,
    Usage usage = Usage.zero,
  }) => ErrorEvent(
    reason: reason,
    error: AssistantMessage(
      content: const [],
      api: model.api,
      provider: model.provider,
      model: model.id,
      usage: usage,
      stopReason: reason,
      errorMessage: message,
      timestamp: _clock.now().toUtc(),
    ),
  );
}

final class _BeginResult {
  const _BeginResult({this.requestId, this.day, this.error});
  final String? requestId;
  final String? day;
  final String? error;
}
