import 'dart:async';
import 'dart:io';

import 'package:flutter_agent_harness/flutter_agent_harness.dart'
    hide Err, Ok, Result, SqliteDatabase;
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/agent/agent_migrations.dart';
import 'package:jingyu_host/src/agent/agent_model_proxy.dart';
import 'package:jingyu_host/src/agent/agent_policy_store.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/models/budget_timezone_migration.dart';
import 'package:jingyu_host/src/models/models_migrations.dart';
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
      expect(rows.map((row) => row['total_tokens']), ['4', '6']);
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
    this.cost = 0,
  });
  final String text;
  final int input;
  final int output;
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
        cacheRead: 0,
        cacheWrite: 0,
        totalTokens: reply.input + reply.output,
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
