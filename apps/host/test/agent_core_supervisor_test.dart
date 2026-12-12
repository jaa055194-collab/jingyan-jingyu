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
    AgentAppToolFactory? appTools,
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
    audit: audit,
    appTools: appTools,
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

  test('an armed app capability makes the app tool callable', () async {
    policy = policy.copyWith(
      capabilities: const {AgentCapability.appReadConversations: true},
    );
    var executions = 0;
    final provider = _ScriptedProvider([
      _Step.named('call-app', 'list_conversations'),
      _Step.text('app tool answered'),
    ]);
    final session = await supervisor(
      provider,
      appTools: (run) => [
        AgentTool(
          name: 'list_conversations',
          description: 'fake read-only app tool',
          parameters: const {
            'type': 'object',
            'properties': <String, dynamic>{},
          },
          execute: (arguments, cancelToken, onUpdate) async {
            executions++;
            return ToolExecutionResult.text('{"conversations": []}');
          },
        ),
      ],
    ).create(launch('run-app', (prompt) async => AgentApprovalDecision.once));
    final outcome = await session.run();
    expect(outcome.status, AgentRunStatus.completed);
    expect(outcome.answer, 'app tool answered');
    expect(executions, 1);
    expect(
      events.where((event) => event.$1 == 'tool_running').single.$2['toolName'],
      'list_conversations',
    );
  });

  test('a default-off app capability never executes the app tool', () async {
    var executions = 0;
    final provider = _ScriptedProvider([
      _Step.named('call-app-off', 'list_conversations'),
      _Step.text('after refusal'),
    ]);
    final session = await supervisor(
      provider,
      appTools: (run) => [
        AgentTool(
          name: 'list_conversations',
          description: 'fake read-only app tool',
          parameters: const {
            'type': 'object',
            'properties': <String, dynamic>{},
          },
          execute: (arguments, cancelToken, onUpdate) async {
            executions++;
            return ToolExecutionResult.text('{"conversations": []}');
          },
        ),
      ],
    ).create(launch('run-app-off', (prompt) async => AgentApprovalDecision.once));
    await session.run();
    expect(executions, 0);
    expect(events.where((event) => event.$1 == 'tool_running'), isEmpty);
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
}

String? _noEnvironment(String name) => null;

final class _Step {
  _Step.tool(String id, String command)
    : id = id,
      toolCall = ToolCall(
        id: id,
        name: 'bash',
        arguments: {'command': command},
      ),
      text = null;
  _Step.named(String id, String name)
    : id = id,
      toolCall = ToolCall(id: id, name: name, arguments: const {}),
      text = null;
  _Step.text(this.text) : id = null, toolCall = null;

  final String? id;
  final ToolCall? toolCall;
  final String? text;
}

final class _ScriptedProvider {
  _ScriptedProvider(this.steps);
  final List<_Step> steps;
  int calls = 0;

  AssistantMessageEventStream call(
    Model model,
    Context context, {
    CancelToken? cancelToken,
  }) {
    final step = steps[calls++];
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
