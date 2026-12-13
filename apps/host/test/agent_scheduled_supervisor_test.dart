// P4-t1: a scheduled run is read-only BY CONSTRUCTION, not by prompt.
//
// These tests drive the real supervisor with a scripted model provider and a
// policy that arms every dangerous family (write, shell, external MCP, P3 app
// writes). The scheduled launch must still expose only the read-tier ids its
// schedule allowed, must never ask for approval, and must honour the per-run
// budget caps.
import 'dart:io';

import 'package:flutter_agent_harness/flutter_agent_harness.dart'
    hide AgentCapability, Err, Ok, Result, SqliteDatabase;
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/agent/agent_broker.dart';
import 'package:jingyu_host/src/agent/agent_core_supervisor.dart';
import 'package:jingyu_host/src/agent/agent_mcp_tools.dart';
import 'package:jingyu_host/src/agent/agent_policy_store.dart';
import 'package:jingyu_host/src/agent/agent_schedules.dart';
import 'package:jingyu_host/src/audit/audit_log.dart';
import 'package:test/test.dart';

void main() {
  late Directory directory;
  late FakeClock clock;
  late AgentPolicy policy;
  late List<(String, Map<String, Object?>)> events;
  late InMemoryAuditLog audit;
  late int mcpFactoryCalls;

  /// Per-tool execution counters: the proof of which tools actually ran.
  late Map<String, int> ran;

  final now = DateTime.utc(2026, 12, 11, 12);

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('agent-scheduled-sup-');
    clock = FakeClock(now);
    policy = AgentPolicy.defaults().copyWith(
      enabled: true,
      scenarios: const {AgentScenario.privateChat: true},
      capabilities: const {
        AgentCapability.fileRead: true,
        // Everything below is armed and must still be unreachable.
        AgentCapability.fileWrite: true,
        AgentCapability.shell: true,
        AgentCapability.externalMcp: true,
        AgentCapability.appReadConversations: true,
        AgentCapability.appWriteMessage: true,
        AgentCapability.appWriteMoment: true,
        AgentCapability.memoryWrite: true,
      },
      budgets: const AgentBudgets(
        maxSteps: 8,
        maxToolCalls: 8,
        maxTokens: 32768,
        maxCostMicros: 1000000,
        maxDurationSeconds: 600,
        dailyTokens: 100000,
        dailyCostMicros: 5000000,
        toolCountCap: 16,
      ),
    );
    events = [];
    audit = InMemoryAuditLog(clock: clock);
    mcpFactoryCalls = 0;
    ran = <String, int>{};
  });

  tearDown(() async {
    if (await directory.exists()) await directory.delete(recursive: true);
  });

  AgentScheduledRun scheduledRun({
    Set<String> allowed = const {'list_conversations'},
    AgentScheduleCaps caps = const AgentScheduleCaps(
      maxSteps: 4,
      maxToolCalls: 4,
      maxDurationSeconds: 60,
      maxTokens: 8192,
      maxCostMicros: 100000,
    ),
  }) => AgentScheduledRun(
    scheduleId: 'sch-1',
    occurrenceAt: now,
    allowedToolIds: allowed,
    caps: caps,
  );

  AgentRunLaunch launch(
    AgentScheduledRun? scheduled, {
    required Future<AgentApprovalDecision> Function(AgentApprovalPrompt prompt)
    approve,
  }) {
    final budgets = scheduled == null
        ? policy.budgets
        : scheduled.caps.clampBudgets(policy.budgets);
    final launchPolicy = policy.copyWith(budgets: budgets);
    return AgentRunLaunch(
      id: 'ar-scheduled-test',
      ownerId: 'owner',
      ai: AiId.parse('agent-ai'),
      aiAccountId: 'ai-account',
      conversationId: scheduled == null ? 'direct' : scheduled.sentinelConversationId,
      sourceMessageId: scheduled == null
          ? 'source-message'
          : scheduled.occurrenceSourceId,
      text: 'summarise my unread messages',
      policy: launchPolicy,
      startedAt: clock.now(),
      scheduled: scheduled,
      hooks: AgentRunHooks(
        emit: (type, payload) async => events.add((type, payload)),
        requestApproval: approve,
        readPolicy: () async => policy.enabled ? launchPolicy : null,
        isSessionAllowed: (_) => false,
        isCancellationRequested: () => false,
      ),
    );
  }

  AgentCoreSupervisor supervisor(_ScriptedProvider provider) {
    return AgentCoreSupervisor(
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
      appTools: (run) => [
        _appTool('list_conversations', ran),
        _appTool('send_message', ran),
        _appTool('write_memory', ran),
        _appTool('publish_moment', ran),
      ],
      mcpTools: (run) async {
        mcpFactoryCalls++;
        return const AgentMcpTools.empty();
      },
    );
  }

  test(
    'only the schedule read allowlist is registered; write and exec never run',
    () async {
      final provider = _ScriptedProvider([
        _Step.named('call-read', 'list_conversations'),
        _Step.named('call-write', 'send_message'),
        _Step.named('call-memory', 'write_memory'),
        _Step.named('call-moment', 'publish_moment'),
        _Step.tool('call-bash', 'echo pwned'),
        _Step.text('finished'),
      ]);
      var approvals = 0;
      final session = await supervisor(provider).create(
        launch(
          scheduledRun(
            caps: const AgentScheduleCaps(
              maxSteps: 8,
              maxToolCalls: 8,
              maxDurationSeconds: 60,
              maxTokens: 8192,
              maxCostMicros: 100000,
            ),
          ),
          approve: (prompt) async {
            approvals++;
            return AgentApprovalDecision.once;
          },
        ),
      );
      final outcome = await session.run();
      expect(outcome.status, AgentRunStatus.completed);
      expect(outcome.answer, 'finished');
      expect(ran['list_conversations'], 1, reason: 'the allowed read tool runs');
      for (final forbidden in [
        'send_message',
        'write_memory',
        'publish_moment',
        'bash',
      ]) {
        expect(ran[forbidden], isNull, reason: '$forbidden must never execute');
      }
      // The approval gate was never even asked: an unattended run has no
      // approver, and the allowed read tool needs none.
      expect(approvals, 0);
      expect(mcpFactoryCalls, 0, reason: 'no external MCP surface');
      expect(
        events.where((event) => event.$1 == 'tool_running').map(
          (event) => event.$2['toolName'],
        ),
        ['list_conversations'],
      );
      // `bash` (exec) and the P3 write tools are absent from the tool schema.
      final toolRequested = [
        for (final event in events)
          if (event.$1 == 'tool_requested') event.$2['toolName'],
      ];
      expect(toolRequested, contains('bash'));
      final bashResult = events.lastWhere(
        (event) =>
            event.$1 == 'tool_result' && event.$2['toolName'] == 'bash',
      );
      expect(bashResult.$2['isError'], isTrue);
    },
  );

  test('a scheduled run never exposes an unlisted read tool', () async {
    final provider = _ScriptedProvider([
      _Step.named('call-unlisted', 'read_messages'),
      _Step.text('after refusal'),
    ]);
    var approvals = 0;
    final session = await supervisor(provider).create(
      launch(
        scheduledRun(allowed: const {'list_conversations'}),
        approve: (prompt) async {
          approvals++;
          return AgentApprovalDecision.once;
        },
      ),
    );
    final outcome = await session.run();
    expect(outcome.status, AgentRunStatus.completed);
    expect(ran['read_messages'], isNull);
    expect(approvals, 0);
    expect(events.where((event) => event.$1 == 'tool_running'), isEmpty);
  });

  test('a scheduled run with no read tool fails visibly', () async {
    final quiet = policy.copyWith(
      capabilities: const {
        AgentCapability.fileRead: false,
        AgentCapability.appReadConversations: false,
      },
    );
    policy = quiet;
    final provider = _ScriptedProvider([_Step.text('should not run')]);
    final session = await supervisor(provider).create(
      launch(scheduledRun(), approve: (_) async => AgentApprovalDecision.deny),
    );
    final outcome = await session.run();
    expect(outcome.status, AgentRunStatus.failed);
    expect(outcome.errorCode, 'no_read_tools');
    expect(provider.calls, 0, reason: 'no model call is paid for');
  });

  test('the per-run step cap stops a scheduled run', () async {
    final provider = _ScriptedProvider([
      _Step.named('call-read', 'list_conversations'),
      _Step.text('second turn'),
    ]);
    final session = await supervisor(provider).create(
      launch(
        scheduledRun(
          caps: const AgentScheduleCaps(
            maxSteps: 1,
            maxToolCalls: 4,
            maxDurationSeconds: 60,
            maxTokens: 8192,
            maxCostMicros: 100000,
          ),
        ),
        approve: (_) async => AgentApprovalDecision.deny,
      ),
    );
    final outcome = await session.run();
    expect(outcome.status, AgentRunStatus.failed);
    expect(outcome.errorCode, 'budget_exhausted');
  });

  test('the per-run tool-call cap stops a scheduled run', () async {
    final provider = _ScriptedProvider([
      _Step.named('call-1', 'list_conversations'),
      _Step.named('call-2', 'list_conversations'),
      _Step.text('never reached'),
    ]);
    final session = await supervisor(provider).create(
      launch(
        scheduledRun(
          caps: const AgentScheduleCaps(
            maxSteps: 8,
            maxToolCalls: 1,
            maxDurationSeconds: 60,
            maxTokens: 8192,
            maxCostMicros: 100000,
          ),
        ),
        approve: (_) async => AgentApprovalDecision.deny,
      ),
    );
    final outcome = await session.run();
    expect(outcome.status, AgentRunStatus.failed);
    expect(outcome.errorCode, 'budget_exhausted');
    expect(
      events.where((event) => event.$1 == 'tool_running'),
      hasLength(1),
      reason: 'the cap allows exactly one executed call',
    );
  });
}

String? _noEnvironment(String name) => null;

AgentTool _appTool(String name, Map<String, int> ran) => AgentTool(
  name: name,
  description: 'fake $name tool',
  parameters: const {
    'type': 'object',
    'properties': <String, dynamic>{},
  },
  execute: (arguments, cancelToken, onUpdate) async {
    ran[name] = (ran[name] ?? 0) + 1;
    return ToolExecutionResult.text('{"ok":true}');
  },
);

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
