import 'dart:async';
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
    directory = await Directory.systemTemp.createTemp('agent-supervisor-');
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
    _ScriptedProvider provider, {
    AgentRunToolFactory? toolFactory,
  }) => AgentCoreSupervisor(
    workspaceRoot: directory,
    resolveModel: (run) async => AgentModelConnection(
      model: const Model(
        id: 'fake-model',
        api: 'openai-completions',
        provider: 'fake',
        baseUrl: 'https://models.example/v1',
        contextWindow: 32768,
        maxTokens: 1024,
      ),
      stream: provider.call,
      keyResolver: const HostKeyResolver(envRead: _noEnvironment),
    ),
    toolFactory: toolFactory,
    audit: audit,
  );

  test(
    'fake provider drives two approved tool steps and a final answer',
    () async {
      final provider = _ScriptedProvider([
        _Step.tool('call-1', 'echo first>first.txt'),
        _Step.tool('call-2', 'echo second>second.txt'),
        _Step.text('finished'),
      ]);
      final approvals = <String>[];
      final session = await supervisor(provider).create(
        launch('run-allow', (prompt) async {
          approvals.add('${prompt.callId}:${prompt.toolName}');
          return AgentApprovalDecision.once;
        }),
      );
      final outcome = await session.run();
      expect(outcome.status, AgentRunStatus.completed);
      expect(outcome.answer, 'finished');
      expect(provider.calls, 3);
      expect(approvals, ['call-1:bash', 'call-2:bash']);
      expect(
        await File('${directory.path}/run-allow/first.txt').readAsString(),
        'first${Platform.lineTerminator}',
      );
      expect(
        await File('${directory.path}/run-allow/second.txt').readAsString(),
        'second${Platform.lineTerminator}',
      );
      expect(
        events.map((event) => event.$1),
        containsAll([
          'tool_requested',
          'tool_running',
          'tool_result',
          'text_delta',
        ]),
      );
      expect(events.where((event) => event.$1 == 'tool_running'), hasLength(2));
      expect(
        await Directory(
          '${directory.path}/run-allow/.ephemeral-session',
        ).exists(),
        isFalse,
      );
    },
  );

  test(
    'denied tool returns an error result to the model without execution',
    () async {
      final provider = _ScriptedProvider([
        _Step.tool('call-deny', 'echo denied>denied.txt'),
        _Step.text('after denial'),
      ]);
      final session = await supervisor(provider).create(
        launch('run-deny', (prompt) async {
          return AgentApprovalDecision.deny;
        }),
      );
      final outcome = await session.run();
      expect(outcome.status, AgentRunStatus.completed);
      expect(outcome.answer, 'after denial');
      expect(
        await File('${directory.path}/run-deny/denied.txt').exists(),
        isFalse,
      );
      expect(provider.calls, 2);
      final result = events.lastWhere((event) => event.$1 == 'tool_result');
      expect(result.$2['isError'], isTrue);
    },
  );

  test('approval timeout denial never executes the delayed tool', () async {
    final provider = _ScriptedProvider([
      _Step.tool('call-timeout', 'echo timeout>timeout.txt'),
      _Step.text('after timeout'),
    ]);
    var expired = false;
    final session = await supervisor(provider).create(
      launch('run-timeout', (prompt) async {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expired = true;
        return AgentApprovalDecision.deny;
      }),
    );
    final outcome = await session.run();
    expect(expired, isTrue);
    expect(outcome.status, AgentRunStatus.completed);
    expect(
      await File('${directory.path}/run-timeout/timeout.txt').exists(),
      isFalse,
    );
    expect(provider.calls, 2);
  });

  test(
    'policy revocation after approval is rechecked before execution',
    () async {
      final provider = _ScriptedProvider([
        _Step.tool('call-revoke', 'echo revoke>revoke.txt'),
        _Step.text('after revocation'),
      ]);
      final session = await supervisor(provider).create(
        launch('run-revoke', (prompt) async {
          policy = policy.copyWith(enabled: false);
          return AgentApprovalDecision.once;
        }),
      );
      await session.run();
      expect(
        await File('${directory.path}/run-revoke/revoke.txt').exists(),
        isFalse,
      );
      final running = events.where((event) => event.$1 == 'tool_running');
      expect(running, isEmpty);
    },
  );

  test('app tools are not created or exposed while the capability is off', () async {
    final spy = _AppToolSpy(['app_search']);
    final provider = _ScriptedProvider([
      _Step.app('call-app', 'app_search', const {'query': 'osmanthus'}),
      _Step.text('no app tools'),
    ]);
    var approvals = 0;
    final session = await supervisor(provider, toolFactory: spy.build).create(
      launch('run-app-off', (prompt) async {
        approvals++;
        return AgentApprovalDecision.once;
      }),
    );
    final outcome = await session.run();
    expect(spy.factoryCalls, 0);
    expect(spy.executions, isEmpty);
    expect(approvals, 0);
    expect(outcome.status, AgentRunStatus.completed);
    expect(outcome.answer, 'no app tools');
    expect(
      provider.exposedTools.every(
        (names) => !names.any((name) => name.startsWith('app_')),
      ),
      isTrue,
    );
    expect(events.where((event) => event.$1 == 'tool_running'), isEmpty);
    final result = events.lastWhere((event) => event.$1 == 'tool_result');
    expect(result.$2['isError'], isTrue);
  });

  test(
    'app tool is exposed and executed after a read-tier approval',
    () async {
      policy = policy.copyWith(
        capabilities: const {AgentCapability.appRead: true},
      );
      final spy = _AppToolSpy(['app_search']);
      final provider = _ScriptedProvider([
        _Step.app('call-app', 'app_search', const {'query': 'osmanthus'}),
        _Step.text('done'),
      ]);
      final prompts = <AgentApprovalPrompt>[];
      final session = await supervisor(provider, toolFactory: spy.build).create(
        launch('run-app-on', (prompt) async {
          prompts.add(prompt);
          return AgentApprovalDecision.once;
        }),
      );
      final outcome = await session.run();
      expect(spy.factoryCalls, 1);
      expect(spy.executions, [
        {'query': 'osmanthus'},
      ]);
      expect(prompts.single.toolName, 'app_search');
      expect(prompts.single.tier, 'read');
      expect(provider.exposedTools.first, contains('app_search'));
      expect(outcome.status, AgentRunStatus.completed);
      expect(outcome.answer, 'done');
      final result = events.lastWhere((event) => event.$1 == 'tool_result');
      expect(result.$2['isError'], isFalse);
    },
  );

  test('denied app tool call never executes', () async {
    policy = policy.copyWith(
      capabilities: const {AgentCapability.appRead: true},
    );
    final spy = _AppToolSpy(['app_search']);
    final provider = _ScriptedProvider([
      _Step.app('call-app', 'app_search', const {'query': 'osmanthus'}),
      _Step.text('after denial'),
    ]);
    final session = await supervisor(provider, toolFactory: spy.build).create(
      launch('run-app-deny', (prompt) async => AgentApprovalDecision.deny),
    );
    final outcome = await session.run();
    expect(spy.executions, isEmpty);
    expect(outcome.status, AgentRunStatus.completed);
    expect(outcome.answer, 'after denial');
    expect(events.where((event) => event.$1 == 'tool_running'), isEmpty);
    final result = events.lastWhere((event) => event.$1 == 'tool_result');
    expect(result.$2['isError'], isTrue);
  });

  test(
    'app capability revoked during approval blocks execution and fails the run',
    () async {
      policy = policy.copyWith(
        capabilities: const {AgentCapability.appRead: true},
      );
      final spy = _AppToolSpy(['app_search']);
      final provider = _ScriptedProvider([
        _Step.app('call-app', 'app_search', const {'query': 'osmanthus'}),
        _Step.text('unreachable'),
      ]);
      final session = await supervisor(provider, toolFactory: spy.build).create(
        launch('run-app-revoke', (prompt) async {
          policy = policy.copyWith(
            capabilities: const {AgentCapability.appRead: false},
          );
          return AgentApprovalDecision.once;
        }),
      );
      final outcome = await session.run();
      expect(spy.executions, isEmpty);
      expect(outcome.status, AgentRunStatus.failed);
      expect(outcome.errorCode, 'policy_revoked');
      expect(events.where((event) => event.$1 == 'tool_running'), isEmpty);
    },
  );

  test('tools outside the P2a read-only set are never exposed', () async {
    policy = policy.copyWith(
      capabilities: const {AgentCapability.appRead: true},
    );
    final spy = _AppToolSpy(['app_search', 'app_write', 'mcp__server__call']);
    final provider = _ScriptedProvider([
      _Step.app('call-write', 'app_write', const {'text': 'x'}),
      _Step.app('call-mcp', 'mcp__server__call', const {}),
      _Step.text('unknown tools refused'),
    ]);
    var approvals = 0;
    final session = await supervisor(provider, toolFactory: spy.build).create(
      launch('run-app-unknown', (prompt) async {
        approvals++;
        return AgentApprovalDecision.once;
      }),
    );
    final outcome = await session.run();
    expect(approvals, 0);
    expect(spy.executions, isEmpty);
    expect(
      provider.exposedTools.first.where(
        (name) => name.startsWith('app_') || name.startsWith('mcp'),
      ),
      ['app_search'],
    );
    expect(outcome.status, AgentRunStatus.completed);
    expect(outcome.answer, 'unknown tools refused');
  });

  test('tool-call budget stops the second app tool call', () async {
    policy = policy.copyWith(
      capabilities: const {AgentCapability.appRead: true},
      budgets: const AgentBudgets(
        maxSteps: 8,
        maxToolCalls: 1,
        maxTokens: 32768,
        maxCostMicros: 1000000,
        maxDurationSeconds: 600,
        dailyTokens: 100000,
        dailyCostMicros: 5000000,
        toolCountCap: 16,
      ),
    );
    final spy = _AppToolSpy(['app_search']);
    final provider = _ScriptedProvider([
      _Step.app('call-app-1', 'app_search', const {'query': 'one'}),
      _Step.app('call-app-2', 'app_search', const {'query': 'two'}),
      _Step.text('unreachable'),
    ]);
    final session = await supervisor(provider, toolFactory: spy.build).create(
      launch('run-app-budget', (prompt) async => AgentApprovalDecision.once),
    );
    final outcome = await session.run();
    expect(spy.executions, hasLength(1));
    expect(outcome.status, AgentRunStatus.failed);
    expect(outcome.errorCode, 'budget_exhausted');
  });

  test('app capability alone does not expose the memory tool', () async {
    policy = policy.copyWith(
      capabilities: const {
        AgentCapability.appRead: true,
        AgentCapability.memoryRead: false,
      },
    );
    final spy = _AppToolSpy(['app_search', 'app_memory_read']);
    final provider = _ScriptedProvider([
      _Step.app('call-memory', 'app_memory_read', const {'query': 'osmanthus'}),
      _Step.text('memory is off'),
    ]);
    var approvals = 0;
    final session = await supervisor(provider, toolFactory: spy.build).create(
      launch('run-memory-off', (prompt) async {
        approvals++;
        return AgentApprovalDecision.once;
      }),
    );
    final outcome = await session.run();
    expect(approvals, 0);
    expect(spy.executions, isEmpty);
    expect(
      provider.exposedTools.first.where((name) => name.startsWith('app_')),
      ['app_search'],
    );
    expect(outcome.status, AgentRunStatus.completed);
    expect(outcome.answer, 'memory is off');
  });

  test('memory capability alone exposes only the memory tool', () async {
    policy = policy.copyWith(
      capabilities: const {
        AgentCapability.appRead: false,
        AgentCapability.memoryRead: true,
      },
    );
    final spy = _AppToolSpy(['app_search', 'app_memory_read']);
    final provider = _ScriptedProvider([
      _Step.app('call-search', 'app_search', const {'query': 'osmanthus'}),
      _Step.app('call-memory', 'app_memory_read', const {'query': 'osmanthus'}),
      _Step.text('memory only'),
    ]);
    final prompts = <AgentApprovalPrompt>[];
    final session = await supervisor(provider, toolFactory: spy.build).create(
      launch('run-memory-on', (prompt) async {
        prompts.add(prompt);
        return AgentApprovalDecision.once;
      }),
    );
    final outcome = await session.run();
    expect(
      provider.exposedTools.first.where((name) => name.startsWith('app_')),
      ['app_memory_read'],
    );
    expect(spy.executions, [
      {'query': 'osmanthus'},
    ]);
    expect(prompts.single.toolName, 'app_memory_read');
    expect(prompts.single.tier, 'read');
    expect(outcome.status, AgentRunStatus.completed);
    expect(outcome.answer, 'memory only');
  });

  test('tool count cap bounds the exposed app tools', () async {
    policy = policy.copyWith(
      capabilities: const {
        AgentCapability.appRead: true,
        AgentCapability.shell: false,
      },
      budgets: const AgentBudgets(
        maxSteps: 8,
        maxToolCalls: 8,
        maxTokens: 32768,
        maxCostMicros: 1000000,
        maxDurationSeconds: 600,
        dailyTokens: 100000,
        dailyCostMicros: 5000000,
        toolCountCap: 2,
      ),
    );
    final spy = _AppToolSpy([
      'app_search',
      'app_favorites',
      'app_schedule',
      'app_moments',
      'app_memory_read',
      'app_persona_read',
    ]);
    final provider = _ScriptedProvider([
      _Step.app('call-app', 'app_search', const {'query': 'osmanthus'}),
      _Step.text('capped'),
    ]);
    var approvals = 0;
    final session = await supervisor(provider, toolFactory: spy.build).create(
      launch('run-app-cap', (prompt) async {
        approvals++;
        return AgentApprovalDecision.once;
      }),
    );
    final outcome = await session.run();
    expect(provider.exposedTools.first, ['app_favorites', 'app_moments']);
    expect(approvals, 0);
    expect(spy.executions, isEmpty);
    expect(outcome.status, AgentRunStatus.completed);
    expect(outcome.answer, 'capped');
  });
}

String? _noEnvironment(String name) => null;

final class _AppToolSpy {
  _AppToolSpy(this.names);
  final List<String> names;
  final List<Map<String, dynamic>> executions = [];
  int factoryCalls = 0;

  List<AgentTool> build(AgentRunLaunch launch) {
    factoryCalls++;
    return [
      for (final name in names)
        AgentTool(
          name: name,
          description: 'test app tool $name',
          parameters: const <String, dynamic>{},
          tier: ApprovalTier.read,
          execute: (arguments, cancelToken, onUpdate) async {
            executions.add(arguments);
            return ToolExecutionResult.text('{"ok":true}');
          },
        ),
    ];
  }
}

final class _Step {
  _Step.tool(String id, String command)
    : id = id,
      toolCall = ToolCall(
        id: id,
        name: 'bash',
        arguments: {'command': command},
      ),
      text = null;
  _Step.app(String id, String name, Map<String, dynamic> arguments)
    : id = id,
      toolCall = ToolCall(id: id, name: name, arguments: arguments),
      text = null;
  _Step.text(this.text) : id = null, toolCall = null;

  final String? id;
  final ToolCall? toolCall;
  final String? text;
}

final class _ScriptedProvider {
  _ScriptedProvider(this.steps);
  final List<_Step> steps;
  final List<List<String>> exposedTools = [];
  int calls = 0;

  AssistantMessageEventStream call(
    Model model,
    Context context, {
    CancelToken? cancelToken,
  }) {
    final step = steps[calls++];
    exposedTools.add([
      for (final tool in context.tools ?? const <Tool>[]) tool.name,
    ]);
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
    final reason = step.toolCall == null ? StopReason.stop : StopReason.toolUse;
    stream.push(StartEvent(partial: message(reason)));
    if (step.toolCall case final call?) {
      stream.push(
        ToolCallStartEvent(contentIndex: 0, partial: message(reason)),
      );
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
