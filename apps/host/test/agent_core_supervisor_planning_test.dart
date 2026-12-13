import 'dart:io';

import 'package:flutter_agent_harness/flutter_agent_harness.dart'
    hide AgentCapability, Err, Ok, Result, SqliteDatabase;
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/agent/agent_broker.dart';
import 'package:jingyu_host/src/agent/agent_core_supervisor.dart';
import 'package:jingyu_host/src/agent/agent_policy_store.dart';
import 'package:jingyu_host/src/audit/audit_log.dart';
import 'package:test/test.dart';

void main() {
  late Directory directory;
  late FakeClock clock;
  late AgentPolicy policy;
  late List<(String, Map<String, Object?>)> events;
  late InMemoryAuditLog audit;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('agent-planning-');
    clock = FakeClock(DateTime.utc(2026, 12, 11, 12));
    policy = AgentPolicy.defaults().copyWith(
      enabled: true,
      scenarios: const {AgentScenario.privateChat: true},
    );
    events = [];
    audit = InMemoryAuditLog(clock: clock);
  });

  tearDown(() async {
    if (await directory.exists()) await directory.delete(recursive: true);
  });

  AgentRunLaunch launch(
    String runId,
    Future<AgentApprovalDecision> Function(AgentApprovalPrompt prompt) approve,
  ) => AgentRunLaunch(
    id: runId,
    ownerId: 'owner',
    ai: AiId.parse('agent-ai'),
    aiAccountId: 'ai-account',
    conversationId: 'direct',
    sourceMessageId: 'source-message',
    text: 'run the scripted tools',
    policy: policy,
    startedAt: clock.now(),
    hooks: AgentRunHooks(
      emit: (type, payload) async => events.add((type, payload)),
      requestApproval: approve,
      readPolicy: () async => policy.enabled ? policy : null,
      isSessionAllowed: (_) => false,
      isCancellationRequested: () => false,
    ),
  );

  AgentCoreSupervisor supervisor(
    _RecordingProvider provider, {
    AgentStreamBudgetWrapper? wrapStream,
  }) => AgentCoreSupervisor(
    workspaceRoot: directory,
    resolveModel: (run) async => AgentModelConnection(
      model: _model,
      stream: provider.call,
      keyResolver: const HostKeyResolver(envRead: _noEnvironment),
    ),
    wrapStream: wrapStream,
    audit: audit,
  );

  List<String> deltas() => [
    for (final (type, payload) in events)
      if (type == 'text_delta') payload['delta']! as String,
  ];

  /// Every string-typed user message the provider saw, in order.
  List<String> userTexts(Context context) => [
    for (final message in context.messages)
      if (message is UserMessage && message.content is String)
        message.content as String,
  ];

  void enablePlanning({AgentBudgets? budgets}) {
    policy = policy.copyWith(
      capabilities: const {AgentCapability.planning: true},
      budgets: budgets,
    );
  }

  test('planning off: one model call and no plan steps', () async {
    final provider = _RecordingProvider([_Step.text('finished')]);
    final session = await supervisor(
      provider,
    ).create(launch('run-plan-off', (_) async => AgentApprovalDecision.once));
    final outcome = await session.run();

    expect(outcome.status, AgentRunStatus.completed);
    expect(outcome.answer, 'finished');
    expect(provider.calls, 1);
    expect(provider.contexts.single.systemPrompt, isNot(planSystemPrompt));
    // The answering turn keeps its armed tool surface; no plan role ran.
    expect(provider.contexts.single.tools ?? const <Tool>[], isNotEmpty);
    expect(deltas(), ['finished']);
  });

  test(
    'planning on: the plan role runs first and its steps are events',
    () async {
      enablePlanning();
      final provider = _RecordingProvider([
        _Step.text(
          '1. Read the request\n2. Check the budget\n3. Answer briefly',
        ),
        _Step.text('finished'),
      ]);
      final session = await supervisor(
        provider,
      ).create(launch('run-plan-on', (_) async => AgentApprovalDecision.once));
      final outcome = await session.run();

      expect(provider.calls, 2);
      // The plan role is the harness definition, and it runs with no tools so it
      // can never reach a tool outside the approval path.
      final plan = provider.contexts.first;
      expect(plan.systemPrompt, planSystemPrompt);
      expect(plan.tools ?? const <Tool>[], isEmpty);
      expect(
        (plan.messages.single as UserMessage).content,
        'run the scripted tools',
      );
      // The answering turn keeps the host prompt and receives the bounded plan.
      final answer = provider.contexts.last;
      expect(answer.systemPrompt, isNot(planSystemPrompt));
      final prompt = userTexts(
        answer,
      ).singleWhere((text) => text.contains('run the scripted tools'));
      expect(prompt, contains('1. Read the request'));
      expect(prompt, startsWith('Plan (internal, bounded):'));
      expect(deltas(), [
        'Read the request\n',
        'Check the budget\n',
        'Answer briefly\n',
        'finished',
      ]);
      expect(outcome.answer, 'finished');
    },
  );

  test('the plan call runs through the same budget wrapper', () async {
    enablePlanning();
    final provider = _RecordingProvider([
      _Step.text('1. only step'),
      _Step.text('finished'),
    ]);
    final wrapped = <Context>[];
    final session =
        await supervisor(
          provider,
          wrapStream: (run, inner) => (model, context, {cancelToken}) {
            wrapped.add(context);
            expect(model.id, _model.id);
            return inner(model, context, cancelToken: cancelToken);
          },
        ).create(
          launch('run-plan-wrapped', (_) async => AgentApprovalDecision.once),
        );
    await session.run();

    expect(wrapped, hasLength(2));
    expect(wrapped.first.systemPrompt, planSystemPrompt);
    expect(wrapped.first.tools ?? const <Tool>[], isEmpty);
    expect(wrapped.last.systemPrompt, isNot(planSystemPrompt));
  });

  test(
    'planning leaves the main tool surface and approvals unchanged',
    () async {
      Future<(List<String>, int, List<(String, Map<String, Object?>)>)> run(
        String runId,
        bool planning,
      ) async {
        events = [];
        if (planning) enablePlanning();
        final provider = _RecordingProvider([
          if (planning) _Step.text('1. plan then call the tool'),
          _Step.tool('call-$runId', 'echo hello'),
          _Step.text('finished'),
        ]);
        var approvals = 0;
        final session = await supervisor(provider).create(
          launch(runId, (_) async {
            approvals++;
            return AgentApprovalDecision.once;
          }),
        );
        final outcome = await session.run();
        expect(outcome.status, AgentRunStatus.completed);
        final tools = [
          for (final tool in provider.contexts.last.tools ?? const <Tool>[])
            tool.name,
        ];
        return (tools, approvals, List.of(events));
      }

      final (offTools, offApprovals, _) = await run('run-parity-off', false);
      final (onTools, onApprovals, onEvents) = await run('run-parity-on', true);

      expect(onTools, isNotEmpty);
      expect(onTools, offTools);
      expect(onApprovals, 1);
      expect(onApprovals, offApprovals);
      expect(
        onEvents
            .where((event) => event.$1 == 'tool_running')
            .single
            .$2['toolName'],
        'bash',
      );
    },
  );

  test('a plan reply that asks for a tool never reaches approval', () async {
    enablePlanning();
    final provider = _RecordingProvider([
      _Step.tool('plan-call', 'echo plan'),
      _Step.text('finished'),
    ]);
    var approvals = 0;
    final session = await supervisor(provider).create(
      launch('run-plan-tool', (_) async {
        approvals++;
        return AgentApprovalDecision.once;
      }),
    );
    final outcome = await session.run();

    expect(outcome.status, AgentRunStatus.completed);
    expect(provider.calls, 2);
    expect(approvals, 0);
    expect(events.where((event) => event.$1 == 'tool_requested'), isEmpty);
    expect(deltas(), ['finished']);
  });

  test('an unusable plan reply never fails the run', () async {
    enablePlanning();
    final provider = _RecordingProvider([
      _Step.failure(),
      _Step.text('finished'),
    ]);
    final session = await supervisor(
      provider,
    ).create(launch('run-plan-fail', (_) async => AgentApprovalDecision.once));
    final outcome = await session.run();

    expect(outcome.status, AgentRunStatus.completed);
    expect(outcome.answer, 'finished');
    expect(provider.calls, 2);
    expect(deltas(), ['finished']);
  });

  test('a prose plan reply emits no plan steps and is not injected', () async {
    enablePlanning();
    final provider = _RecordingProvider([
      _Step.text('I would look at the scripted tools first.'),
      _Step.text('finished'),
    ]);
    final session = await supervisor(
      provider,
    ).create(launch('run-plan-prose', (_) async => AgentApprovalDecision.once));
    await session.run();

    expect(deltas(), ['finished']);
    final request = userTexts(provider.contexts.last);
    expect(request, contains('run the scripted tools'));
    expect(
      request.where((text) => text.startsWith('Plan (internal, bounded):')),
      isEmpty,
    );
  });

  test('the plan call is one step of the run step budget', () async {
    enablePlanning(
      budgets: const AgentBudgets(
        maxSteps: 2,
        maxToolCalls: 8,
        maxTokens: 32768,
        maxCostMicros: 1000000,
        maxDurationSeconds: 600,
        dailyTokens: 100000,
        dailyCostMicros: 5000000,
        toolCountCap: 16,
      ),
    );
    final provider = _RecordingProvider([
      _Step.text('1. only step'),
      _Step.text('finished'),
    ]);
    final session = await supervisor(provider).create(
      launch('run-plan-budget-ok', (_) async => AgentApprovalDecision.once),
    );
    final outcome = await session.run();

    expect(outcome.status, AgentRunStatus.completed);
    expect(provider.calls, 2);

    // One step smaller: the plan consumes the only step, so the answering turn
    // is refused by the same cap instead of silently getting an extra turn.
    events = [];
    enablePlanning(
      budgets: const AgentBudgets(
        maxSteps: 1,
        maxToolCalls: 8,
        maxTokens: 32768,
        maxCostMicros: 1000000,
        maxDurationSeconds: 600,
        dailyTokens: 100000,
        dailyCostMicros: 5000000,
        toolCountCap: 16,
      ),
    );
    final tight = _RecordingProvider([
      _Step.text('1. only step'),
      _Step.text('finished'),
    ]);
    final tightSession = await supervisor(tight).create(
      launch('run-plan-budget-tight', (_) async => AgentApprovalDecision.once),
    );
    final tightOutcome = await tightSession.run();

    expect(tightOutcome.status, AgentRunStatus.failed);
    expect(tightOutcome.errorCode, 'budget_exhausted');
    expect(tight.calls, 1);
  });

  test('a revoked planning switch never starts the plan role', () async {
    enablePlanning();
    final provider = _RecordingProvider([_Step.text('finished')]);
    final session = await supervisor(provider).create(
      launch('run-plan-revoked', (_) async => AgentApprovalDecision.once),
    );
    policy = policy.copyWith(
      capabilities: const {AgentCapability.planning: false},
    );
    final outcome = await session.run();

    expect(outcome.status, AgentRunStatus.completed);
    expect(provider.calls, 1);
    expect(deltas(), ['finished']);
  });

  test('plan text, bodies and tool arguments never reach audit rows', () async {
    enablePlanning();
    final provider = _RecordingProvider([
      _Step.text('1. Set token={{SECRET_2r2ssgrj}} then reload'),
      _Step.tool('call-audit', 'echo audit-body'),
      _Step.text('finished'),
    ]);
    final session = await supervisor(
      provider,
    ).create(launch('run-audit', (_) async => AgentApprovalDecision.once));
    await session.run();

    expect(audit.entries, isNotEmpty);
    for (final entry in audit.entries) {
      for (final value in entry.meta.values) {
        if (value is! String) continue;
        expect(value, isNot(contains('Set token')));
        expect(value, isNot(contains('SECRET')));
        expect(value, isNot(contains('echo audit-body')));
        expect(value, isNot(contains('run the scripted tools')));
      }
    }
  });
}

const _model = Model(
  id: 'fake-model',
  api: 'openai-completions',
  provider: 'fake',
  baseUrl: 'https://models.example/v1',
  contextWindow: 32768,
  maxTokens: 1024,
);

String? _noEnvironment(String name) => null;

/// The harness plan role's own system prompt — the assertion is that the plan
/// turn uses the package definition rather than a host-invented prompt.
final String planSystemPrompt = builtinPlanAgent.systemPrompt;

final class _Step {
  _Step.text(this.text) : toolCall = null, fail = false;
  _Step.tool(String id, String command)
    : text = null,
      toolCall = ToolCall(
        id: id,
        name: 'bash',
        arguments: {'command': command},
      ),
      fail = false;
  _Step.failure() : text = null, toolCall = null, fail = true;

  final String? text;
  final ToolCall? toolCall;
  final bool fail;
}

final class _RecordingProvider {
  _RecordingProvider(this.steps);

  final List<_Step> steps;
  final List<Context> contexts = [];

  int get calls => contexts.length;

  AssistantMessageEventStream call(
    Model model,
    Context context, {
    CancelToken? cancelToken,
  }) {
    contexts.add(context);
    final step = steps[calls - 1];
    final stream = AssistantMessageEventStream();
    const usage = Usage(
      input: 2,
      output: 1,
      cacheRead: 0,
      cacheWrite: 0,
      totalTokens: 3,
      cost: UsageCost(),
    );
    AssistantMessage message(StopReason reason) => AssistantMessage(
      content: [
        if (step.toolCall != null) step.toolCall!,
        if (step.text != null) TextContent(text: step.text!),
      ],
      api: model.api,
      provider: model.provider,
      model: model.id,
      usage: usage,
      stopReason: reason,
      timestamp: DateTime.utc(2026, 12, 11),
    );
    if (step.fail) {
      stream.push(
        ErrorEvent(
          reason: StopReason.error,
          error: AssistantMessage(
            content: const [],
            api: model.api,
            provider: model.provider,
            model: model.id,
            usage: usage,
            stopReason: StopReason.error,
            errorMessage: 'provider failed',
            timestamp: DateTime.utc(2026, 12, 11),
          ),
        ),
      );
      stream.end();
      return stream;
    }
    final reason = step.toolCall == null ? StopReason.stop : StopReason.toolUse;
    stream.push(StartEvent(partial: message(reason)));
    if (step.toolCall case final call?) {
      stream.push(
        ToolCallEndEvent(
          contentIndex: 0,
          toolCall: call,
          partial: message(reason),
        ),
      );
    } else {
      stream.push(
        TextDeltaEvent(
          contentIndex: 0,
          delta: step.text!,
          partial: message(reason),
        ),
      );
    }
    stream.push(DoneEvent(reason: reason, message: message(reason)));
    stream.end();
    return stream;
  }
}
