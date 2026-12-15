import 'dart:async';
import 'dart:io';

import 'package:flutter_agent_harness/flutter_agent_harness.dart'
    hide AgentCapability, Err, Ok, Result, SqliteDatabase;
import 'package:jingyu_host/src/agent/agent_broker.dart';
import 'package:jingyu_host/src/agent/agent_core_supervisor.dart';
import 'package:jingyu_host/src/audit/audit_log.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/agent/agent_migrations.dart';
import 'package:jingyu_host/src/agent/agent_model_proxy.dart';
import 'package:jingyu_host/src/agent/agent_policy_store.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/models/budget_timezone_migration.dart';
import 'package:jingyu_host/src/models/models_migrations.dart';
import 'package:jingyu_host/src/models/provider_registry.dart';
import 'package:jingyu_host/src/models/usage_meter.dart';
import 'package:jingyu_host/src/models/usage_migrations.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

void main() {
  late Directory directory;
  late SqliteDatabase database;
  late FakeClock clock;
  late _PolicyStore policies;
  final ai = AiId.parse('agent-model-ai');
  const model = Model(
    id: 'fake-model',
    api: 'openai-completions',
    provider: 'fake',
    baseUrl: 'https://models.example/v1',
    contextWindow: 32768,
    maxTokens: 1024,
  );

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('agent-model-');
    database = await SqliteDatabase.open(
      '${directory.path}/db.sqlite',
      migrations: [
        ...allMigrations,
        ...accountsMigrations,
        ...modelsMigrations,
        aiIdentityMigration,
        ...usageMigrations,
        budgetTimezoneMigration,
        ...agentMigrations,
      ],
    );
    clock = FakeClock(DateTime.utc(2026, 12, 11, 12));
    await database.execute(
      "INSERT INTO account VALUES ('owner', 'Owner', 'human', 0, 0, 'hash', 0, 0)",
    );
    await database.execute(
      "INSERT INTO account VALUES ('ai-account', 'AI', 'ai', 0, 0, NULL, 0, 0)",
    );
    await database.execute(
      "INSERT INTO ai_operator VALUES ('ai-account', 'owner')",
    );
    await database.execute(
      "INSERT INTO ai_profile VALUES ('agent-model-ai', 'ai-account')",
    );
    policies = _PolicyStore(
      AgentPolicy.defaults().copyWith(
        enabled: true,
        scenarios: const {AgentScenario.privateChat: true},
      ),
    );
  });

  tearDown(() async {
    await database.close();
    await directory.delete(recursive: true);
  });

  AgentModelProxy proxy(_ScriptedProvider provider, {required String runId}) =>
      AgentModelProxy(
        inner: provider.call,
        database: database,
        clock: clock,
        policyStore: policies,
        ownerId: 'owner',
        ai: ai,
        runId: runId,
        startedAt: clock.now(),
      );

  Future<AssistantMessage> invoke(AgentModelProxy proxy) => proxy
      .streamFunction(model, Context(messages: [UserMessage.text('hello')]))
      .result;

  group('automatic run compaction', () {
    late InMemoryAuditLog audit;
    final approvals = <String>[];
    final calls = <(Model, Context)>[];
    final deltas = <Object?>[];
    final executions = <String>[];

    Future<AgentRunOutcome> run({
      required int maxSteps,
      bool stopAtThreshold = false,
    }) async {
      audit = InMemoryAuditLog(clock: clock);
      approvals.clear();
      calls.clear();
      deltas.clear();
      executions.clear();
      policies.policy = policies.policy.copyWith(
        capabilities: const {AgentCapability.appReadConversations: true},
        budgets: _budgets(
          maxSteps: maxSteps,
          maxTokens: 100000,
          dailyTokens: 100000,
        ),
      );
      var turn = 0;
      AssistantMessageEventStream respond(
        Model bound,
        Context context, {
        CancelToken? cancelToken,
      }) {
        calls.add((bound, context));
        final summary = context.systemPrompt == defaultCompactionPrompts.system;
        if (!summary) turn++;
        final tool = !summary && turn <= (stopAtThreshold ? 2 : 4);
        final total = summary
            ? 777
            : switch (turn) {
                1 => 3,
                2 => 15576,
                3 => 16577,
                _ => 1000,
              };
        final reason = tool ? StopReason.toolUse : StopReason.stop;
        final text = summary ? 'private-summary' : 'done';
        final message = AssistantMessage(
          content: [
            if (tool)
              ToolCall(
                id: 'call-$turn',
                name: 'list_conversations',
                arguments: {'cursor': 'private-arg-$turn'},
              )
            else
              TextContent(text: text),
          ],
          api: bound.api,
          provider: bound.provider,
          model: bound.id,
          usage: Usage(
            input: total - 1,
            output: 1,
            totalTokens: total,
            cacheRead: 0,
            cacheWrite: 0,
            cost: const UsageCost(),
          ),
          stopReason: reason,
          timestamp: clock.now(),
        );
        final stream = AssistantMessageEventStream(traced: false)
          ..push(StartEvent(partial: message));
        if (!tool) {
          stream.push(
            TextDeltaEvent(contentIndex: 0, delta: text, partial: message),
          );
        }
        return stream
          ..push(DoneEvent(reason: reason, message: message))
          ..end();
      }

      final supervisor = AgentCoreSupervisor(
        workspaceRoot: directory,
        audit: audit,
        resolveModel: (_) async => AgentModelConnection(
          model: model,
          stream: respond,
          keyResolver: HostKeyResolver(envRead: (_) => null),
        ),
        wrapStream: (launch, inner) => AgentModelProxy(
          inner: inner,
          database: database,
          clock: clock,
          policyStore: policies,
          ownerId: launch.ownerId,
          ai: ai,
          runId: launch.id,
          startedAt: launch.startedAt,
        ).streamFunction,
        appTools: (_) => [
          AgentTool(
            name: 'list_conversations',
            description: 'controlled context',
            parameters: const {
              'type': 'object',
              'properties': {
                'cursor': {'type': 'string'},
              },
            },
            execute: (arguments, cancelToken, onUpdate) async {
              executions.add(arguments['cursor'] as String);
              // 9k, 9k and 8k estimated tokens. The last two requests reach
              // exactly 24576, then 24577. Keeping 16k retains only pair 3.
              final chars = turn == 3 ? 32000 : 36000;
              return ToolExecutionResult.text(
                'private-result-$turn'.padRight(chars, 'x'),
              );
            },
          ),
        ],
      );
      final session = await supervisor.create(
        AgentRunLaunch(
          id: 'run-compact',
          ownerId: 'owner',
          ai: ai,
          aiAccountId: 'ai-account',
          conversationId: 'direct',
          sourceMessageId: 'source',
          text: 'private-request',
          policy: policies.policy,
          startedAt: clock.now(),
          hooks: AgentRunHooks(
            emit: (type, data) async {
              if (type == 'text_delta') deltas.add(data['delta']);
            },
            requestApproval: (prompt) async {
              approvals.add(prompt.callId);
              return prompt.callId == 'call-4'
                  ? AgentApprovalDecision.deny
                  : AgentApprovalDecision.once;
            },
            readPolicy: () async => policies.policy,
            isSessionAllowed: (_) => false,
            isCancellationRequested: () => false,
          ),
        ),
      );
      return session.run();
    }

    test(
      'folds only above 75%, retains recent pairs and audits counts only',
      () async {
        final outcome = await run(maxSteps: 8);
        expect(outcome.answer, 'done');
        expect(calls, hasLength(6));
        expect(calls.every((c) => identical(c.$1, model)), isTrue);
        expect(calls[3].$2.systemPrompt, defaultCompactionPrompts.system);
        expect(calls[3].$2.tools, isNull);
        for (final (_, context) in calls.skip(4)) {
          final results = context.messages.whereType<ToolResultMessage>().map(
            (m) => m.toolCallId,
          );
          expect(results.first, 'call-3');
          expect(
            context.messages
                .whereType<UserMessage>()
                .map((m) => m.content.toString())
                .join(),
            contains('private-summary'),
          );
        }
        expect(approvals, ['call-1', 'call-2', 'call-3', 'call-4']);
        expect(executions, ['private-arg-1', 'private-arg-2', 'private-arg-3']);
        expect(deltas, ['done']);
        final rows = await audit.forTarget('agent_run', 'run-compact');
        expect(rows.map((e) => e.meta).join(), isNot(contains('private-')));
        final meta = rows
            .singleWhere((e) => e.action == 'agent.compaction')
            .meta;
        expect(meta.values.every((v) => v is int || v is bool), isTrue);
        expect(meta['tokensBefore'], 24577);
        expect(meta['tokensAfter'], lessThan(16384));
      },
    );

    test('keeps the full transcript at exactly the 75% trigger', () async {
      final outcome = await run(maxSteps: 3, stopAtThreshold: true);
      expect(outcome.answer, 'done');
      expect(calls, hasLength(3));
      expect(
        calls.last.$2.messages.whereType<ToolResultMessage>().map(
          (m) => m.toolCallId,
        ),
        ['call-1', 'call-2'],
      );
      expect(
        (await audit.forTarget(
          'agent_run',
          'run-compact',
        )).where((e) => e.action == 'agent.compaction'),
        isEmpty,
      );
    });

    test(
      'summary settles as a model step and exhausts the same run budget',
      () async {
        final outcome = await run(maxSteps: 4);
        expect(outcome.status, AgentRunStatus.failed);
        expect(calls, hasLength(4));
        expect(calls.last.$2.systemPrompt, defaultCompactionPrompts.system);
        expect(approvals, ['call-1', 'call-2', 'call-3']);
        final rows = await database.query(
          "SELECT total_tokens FROM usage_ledger WHERE layer='agent' AND source_usage_unknown=0 ORDER BY request_id",
        );
        expect(rows.map((row) => row['total_tokens']), [
          '3',
          '15576',
          '16577',
          '777',
        ]);
      },
    );
  });

  test('an interrupted Agent reservation stops blocking normal chat', () async {
    final meter = UsageMeter.forOwner(
      ownerId: 'owner',
      db: database,
      clock: clock,
      dayForClock: (clock) => BudgetDay.fromClock(clock, offsetMinutes: 0),
    );
    const layer = BudgetLayer.b2DeepChat;
    const capability = ProviderCapability.chat;
    await meter.configure(
      ai,
      UsageBudget(
        dailyTokens: 100,
        layerLimits: {for (final l in BudgetLayer.values) l: l == layer ? 100 : 0},
        capabilityLimits: {
          for (final c in ProviderCapability.values) c: c == capability ? 100 : 0,
        },
      ),
    );
    final interrupted = _ScriptedProvider([
      const _Reply('missing usage', input: 0, output: 0),
    ]);
    expect((await invoke(proxy(interrupted, runId: 'old'))).stopReason, StopReason.error);
    final unknown = (await database.query('SELECT * FROM usage_ledger')).single;
    final unknownCost = (await database.query('SELECT * FROM agent_model_usage')).single;
    expect(unknown['source_usage_unknown'], 1);
    expect(unknown['total_tokens'], isNull);
    expect(unknownCost['cost_micros'], isNull);

    Future<Result<UsageGate>> inspect() =>
        meter.inspect(ai, layer: layer, capability: capability);
    Future<Result<UsageRequest>> begin() => meter.beginRequest(
      ai,
      requestId: 'plain-chat',
      layer: layer,
      capability: capability,
    );
    clock.advance(const Duration(hours: 12)); // Midnight is not enough.
    expect((await inspect()).failureOrNull?.code, FailureCode.unavailable);
    expect((await begin()).failureOrNull?.code, FailureCode.unavailable);
    clock.advance(const Duration(days: 1));
    expect((await inspect()).isOk, isTrue);
    expect((await begin()).value.replayed, isFalse);
    expect(await database.query('SELECT * FROM usage_ledger WHERE request_id=?', ['old_model_1']), [unknown]);
    expect(await database.query('SELECT * FROM agent_model_usage'), [unknownCost]);

    // Unlike the Agent reservation, ordinary chat remains blocked across days.
    clock.advance(const Duration(days: 3));
    expect((await inspect()).failureOrNull?.code, FailureCode.unavailable);
  });

  test('Agent can call the provider again after an interrupted model call', () async {
    final provider = _ScriptedProvider([
      const _Reply('missing usage', input: 0, output: 0),
      const _Reply('recovered', input: 3, output: 2, cost: 0.00001),
    ]);
    expect((await invoke(proxy(provider, runId: 'old'))).stopReason, StopReason.error);
    clock.advance(const Duration(hours: 12));
    expect((await invoke(proxy(provider, runId: 'too-soon'))).stopReason, StopReason.error);
    expect(provider.calls, 1);
    clock.advance(const Duration(days: 1));
    final recovered = await invoke(proxy(provider, runId: 'new'));
    expect(recovered.stopReason, StopReason.stop);
    expect(provider.calls, 2);
    expect((await database.query(
      'SELECT source_usage_unknown,total_tokens FROM usage_ledger ORDER BY request_id',
    )), [
      {'source_usage_unknown': 0, 'total_tokens': '5'},
      {'source_usage_unknown': 1, 'total_tokens': null},
    ]);
  });

  test('a late same-day report settles before the duration hard stop', () async {
    policies.policy = policies.policy.copyWith(
      budgets: _budgets(maxDurationSeconds: 10),
    );
    final started = Completer<void>();
    final stream = AssistantMessageEventStream(traced: false);
    final service = AgentModelProxy(
      inner: (_, _, {cancelToken}) {
        started.complete();
        return stream;
      },
      database: database,
      clock: clock,
      policyStore: policies,
      ownerId: 'owner',
      ai: ai,
      runId: 'late-same-day',
      startedAt: clock.now(),
    );
    final pending = invoke(service);
    await started.future;
    clock.advance(const Duration(seconds: 20));
    stream
      ..push(
        DoneEvent(
          reason: StopReason.stop,
          message: AssistantMessage(
            content: const [],
            api: model.api,
            provider: model.provider,
            model: model.id,
            usage: const Usage(
              input: 3,
              output: 2,
              cacheRead: 0,
              cacheWrite: 0,
              totalTokens: 5,
              cost: UsageCost(total: 0.00001),
            ),
            stopReason: StopReason.stop,
            timestamp: clock.now(),
          ),
        ),
      )
      ..end();
    final late = await pending;
    // The run still hard-stops at its duration, but the provider's real report
    // is durable first: nothing is fabricated and no reservation is orphaned.
    expect(late.stopReason, StopReason.error);
    expect(late.errorMessage, 'Agent budget exhausted');
    expect(late.usage.totalTokens, 5);
    expect(
      (await database.query('SELECT * FROM usage_ledger')).single,
      containsPair('source_usage_unknown', 0),
    );
    expect(
      (await database.query(
        'SELECT total_tokens FROM usage_ledger',
      )).single['total_tokens'],
      '5',
    );
    expect(
      (await database.query(
        'SELECT cost_micros FROM agent_model_usage',
      )).single['cost_micros'],
      10,
    );
  });

  test('a terminal report after expiry still settles the original reservation', () async {
    final started = Completer<void>();
    final stream = AssistantMessageEventStream(traced: false);
    final old = AgentModelProxy(
      inner: (_, _, {cancelToken}) {
        started.complete();
        return stream;
      },
      database: database,
      clock: clock,
      policyStore: policies,
      ownerId: 'owner',
      ai: ai,
      runId: 'old',
      startedAt: clock.now(),
    );
    final pending = invoke(old);
    await started.future;
    clock.advance(const Duration(hours: 36));
    final provider = _ScriptedProvider([
      const _Reply('new', input: 1, output: 1),
    ]);
    final recovered = await invoke(proxy(provider, runId: 'new'));
    stream
      ..push(DoneEvent(
        reason: StopReason.stop,
        message: AssistantMessage(
          content: const [],
          api: model.api,
          provider: model.provider,
          model: model.id,
          usage: const Usage(input: 3, output: 2, cacheRead: 0, cacheWrite: 0, totalTokens: 5, cost: UsageCost(total: 0.00001)),
          stopReason: StopReason.stop,
          timestamp: clock.now(),
        ),
      ))
      ..end();
    final expired = await pending;
    expect(expired.stopReason, StopReason.error);
    expect(expired.errorMessage, 'Agent budget exhausted');
    expect((await database.query(
      'SELECT budget_day,source_usage_unknown,total_tokens FROM usage_ledger WHERE request_id=?', ['old_model_1'],
    )).single, {
      'budget_day': '2026-12-11', 'source_usage_unknown': 0, 'total_tokens': '5',
    });
    expect((await database.query(
      'SELECT cost_micros FROM agent_model_usage WHERE request_id=?', ['old_model_1'],
    )).single['cost_micros'], 10);
    expect(recovered.stopReason, StopReason.stop);
  });

  test('settles real usage under the distinct agent ledger layer', () async {
    final provider = _ScriptedProvider([
      const _Reply('answer', input: 3, output: 2, cost: 0.00001),
    ]);
    final message = await invoke(proxy(provider, runId: 'run-ledger'));
    expect(message.stopReason, StopReason.stop);
    expect(message.usage.totalTokens, 5);
    final rows = await database.query('SELECT * FROM usage_ledger');
    expect(rows, hasLength(1));
    expect(rows.single['request_id'], 'run-ledger_model_1');
    expect(rows.single['layer'], 'agent');
    expect(rows.single['capability'], 'chat');
    expect(rows.single['input_tokens'], '3');
    expect(rows.single['output_tokens'], '2');
    expect(rows.single['total_tokens'], '5');
    expect(rows.single['source_usage_unknown'], 0);
    final costs = await database.query('SELECT * FROM agent_model_usage');
    expect(costs, hasLength(1));
    expect(costs.single['cost_micros'], 10);
    expect(provider.calls, 1);
  });

  test('accepts provider usage whose total includes cache tokens', () async {
    final provider = _ScriptedProvider([
      const _Reply(
        'cached answer',
        input: 295,
        output: 199,
        cacheRead: 4096,
        cacheWrite: 0,
      ),
    ]);
    final message = await invoke(proxy(provider, runId: 'run-cache'));
    expect(message.stopReason, StopReason.stop);
    expect(message.usage.totalTokens, 4590);
    final row = (await database.query('SELECT * FROM usage_ledger')).single;
    expect(row['input_tokens'], '4391');
    expect(row['output_tokens'], '199');
    expect(row['total_tokens'], '4590');
    expect(row['source_usage_unknown'], 0);
  });

  test('normalizes cache reads and writes into ledger input', () async {
    final provider = _ScriptedProvider([
      const _Reply(
        'cache write answer',
        input: 10,
        output: 5,
        cacheRead: 2,
        cacheWrite: 3,
      ),
    ]);
    final message = await invoke(proxy(provider, runId: 'run-cache-write'));
    expect(message.stopReason, StopReason.stop);
    final row = (await database.query('SELECT * FROM usage_ledger')).single;
    expect(row['input_tokens'], '15');
    expect(row['output_tokens'], '5');
    expect(row['total_tokens'], '20');
    expect(row['source_usage_unknown'], 0);
  });

  test('cache tokens count toward the per-run token budget', () async {
    policies.policy = policies.policy.copyWith(
      budgets: _budgets(maxTokens: 1000, dailyTokens: 100000),
    );
    final provider = _ScriptedProvider([
      const _Reply(
        'cached overage',
        input: 295,
        output: 199,
        cacheRead: 4096,
        cacheWrite: 0,
      ),
    ]);
    final message = await invoke(proxy(provider, runId: 'run-cache-budget'));
    expect(message.stopReason, StopReason.error);
    expect(message.errorMessage, 'Agent budget exhausted');
    final row = (await database.query('SELECT * FROM usage_ledger')).single;
    expect(row['input_tokens'], '4391');
    expect(row['output_tokens'], '199');
    expect(row['total_tokens'], '4590');
    expect(row['source_usage_unknown'], 0);
  });

  test(
    'per-run token hard stop records overage and blocks another provider call',
    () async {
      policies.policy = policies.policy.copyWith(
        budgets: _budgets(maxTokens: 5, dailyTokens: 100),
      );
      final provider = _ScriptedProvider([
        const _Reply('too much', input: 4, output: 2),
        const _Reply('must not run', input: 1, output: 1),
      ]);
      final service = proxy(provider, runId: 'run-hard-stop');
      final first = await invoke(service);
      expect(first.stopReason, StopReason.error);
      expect(first.errorMessage, 'Agent budget exhausted');
      final second = await invoke(service);
      expect(second.stopReason, StopReason.error);
      expect(second.errorMessage, 'Agent budget exhausted');
      expect(provider.calls, 1);
      expect(
        (await database.query(
          'SELECT total_tokens FROM usage_ledger',
        )).single['total_tokens'],
        '6',
      );
    },
  );

  test(
    'daily token cap hard-stops an overage and pre-checks the next call',
    () async {
      policies.policy = policies.policy.copyWith(
        budgets: _budgets(maxTokens: 100, dailyTokens: 5),
      );
      final provider = _ScriptedProvider([
        const _Reply('first', input: 2, output: 2),
        const _Reply('over daily', input: 1, output: 1),
        const _Reply('must not run', input: 1, output: 1),
      ]);
      final service = proxy(provider, runId: 'run-daily');
      expect((await invoke(service)).stopReason, StopReason.stop);
      expect((await invoke(service)).stopReason, StopReason.error);
      expect((await invoke(service)).stopReason, StopReason.error);
      expect(provider.calls, 2);
      final rows = await database.query(
        'SELECT total_tokens FROM usage_ledger ORDER BY request_id',
      );
      expect(rows.map((row) => row['total_tokens']), ['4', '2']);
    },
  );

  test(
    'cost cap and duration pre-check fail closed without fabricated usage',
    () async {
      policies.policy = policies.policy.copyWith(
        budgets: _budgets(maxCostMicros: 5, dailyCostMicros: 100),
      );
      final provider = _ScriptedProvider([
        const _Reply('expensive', input: 1, output: 1, cost: 0.00001),
        const _Reply('must not run', input: 1, output: 1),
      ]);
      final service = proxy(provider, runId: 'run-cost');
      expect((await invoke(service)).errorMessage, 'Agent budget exhausted');
      expect((await invoke(service)).errorMessage, 'Agent budget exhausted');
      expect(provider.calls, 1);
      expect(
        (await database.query(
          'SELECT cost_micros FROM agent_model_usage',
        )).single['cost_micros'],
        10,
      );

      policies.policy = policies.policy.copyWith(
        budgets: _budgets(maxDurationSeconds: 1),
      );
      final delayed = _ScriptedProvider([
        const _Reply('late', input: 1, output: 1),
      ]);
      final durationService = proxy(delayed, runId: 'run-duration');
      clock.advance(const Duration(seconds: 2));
      expect(
        (await invoke(durationService)).errorMessage,
        'Agent budget exhausted',
      );
      expect(delayed.calls, 0);
      expect(
        await database.query(
          "SELECT * FROM usage_ledger WHERE request_id LIKE 'run-duration%'",
        ),
        isEmpty,
      );
    },
  );

  test(
    'policy revocation before dispatch prevents provider and ledger writes',
    () async {
      policies.policy = policies.policy.copyWith(enabled: false);
      final provider = _ScriptedProvider([
        const _Reply('no', input: 1, output: 1),
      ]);
      final message = await invoke(proxy(provider, runId: 'run-revoked'));
      expect(message.stopReason, StopReason.error);
      expect(message.errorMessage, 'Agent policy disabled');
      expect(provider.calls, 0);
      expect(await database.query('SELECT * FROM usage_ledger'), isEmpty);
    },
  );
}

AgentBudgets _budgets({
  int maxSteps = 8,
  int maxTokens = 100,
  int maxCostMicros = 1000000,
  int maxDurationSeconds = 600,
  int dailyTokens = 100,
  int dailyCostMicros = 1000000,
}) => AgentBudgets(
  maxSteps: maxSteps,
  maxToolCalls: 8,
  maxTokens: maxTokens,
  maxCostMicros: maxCostMicros,
  maxDurationSeconds: maxDurationSeconds,
  dailyTokens: dailyTokens,
  dailyCostMicros: dailyCostMicros,
  toolCountCap: 16,
);

final class _Reply {
  const _Reply(
    this.text, {
    required this.input,
    required this.output,
    this.cacheRead = 0,
    this.cacheWrite = 0,
    this.cost = 0,
  });
  final String text;
  final int input;
  final int output;
  final int cacheRead;
  final int cacheWrite;
  final double cost;
}

final class _ScriptedProvider {
  _ScriptedProvider(this.replies);
  final List<_Reply> replies;
  int calls = 0;

  AssistantMessageEventStream call(
    Model model,
    Context context, {
    CancelToken? cancelToken,
  }) {
    final reply = replies[calls++];
    final stream = AssistantMessageEventStream();
    AssistantMessage message(StopReason reason) => AssistantMessage(
      content: [TextContent(text: reply.text)],
      api: model.api,
      provider: model.provider,
      model: model.id,
      usage: Usage(
        input: reply.input,
        output: reply.output,
        cacheRead: reply.cacheRead,
        cacheWrite: reply.cacheWrite,
        totalTokens:
            reply.input + reply.output + reply.cacheRead + reply.cacheWrite,
        cost: UsageCost(total: reply.cost),
      ),
      stopReason: reason,
      timestamp: DateTime.utc(2026, 12, 11),
    );
    stream.push(StartEvent(partial: message(StopReason.stop)));
    stream.push(
      TextDeltaEvent(
        contentIndex: 0,
        delta: reply.text,
        partial: message(StopReason.stop),
      ),
    );
    stream.push(
      DoneEvent(reason: StopReason.stop, message: message(StopReason.stop)),
    );
    stream.end();
    return stream;
  }
}

final class _PolicyStore implements AgentPolicyStore {
  _PolicyStore(this.policy);
  AgentPolicy policy;

  @override
  Future<Result<AgentPolicy>> read({
    required String ownerId,
    required AiId ai,
  }) async => Ok(policy);

  @override
  Future<Result<AgentPolicy>> write({
    required String ownerId,
    required AiId ai,
    required int expectedRevision,
    required AgentPolicy policy,
  }) async => throw UnimplementedError();
}
