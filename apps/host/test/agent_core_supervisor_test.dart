import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'package:flutter_agent_harness/flutter_agent_harness.dart'
    hide AgentCapability, Err, Ok, Result, SqliteDatabase;
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/agent/agent_app_tools.dart';
import 'package:jingyu_host/src/ai/context/request_context_assembler.dart';
import 'package:jingyu_host/src/ai/context/request_time_snapshot.dart';
import 'package:jingyu_host/src/agent/agent_broker.dart';
import 'package:jingyu_host/src/agent/agent_core_supervisor.dart';
import 'package:jingyu_host/src/agent/agent_policy_store.dart';
import 'package:jingyu_host/src/agent/agent_skill_registry.dart';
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
    Future<AgentApprovalDecision> Function(AgentApprovalPrompt prompt)
    approve, {
    void Function(String kind)? onEmit,
  }) => AgentRunLaunch(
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
      emit: (type, payload) async {
        events.add((type, payload));
        onEmit?.call(type);
      },
      requestApproval: approve,
      readPolicy: () async => policy.enabled ? policy : null,
      isSessionAllowed: (_) => false,
      isCancellationRequested: () => false,
    ),
  );

  AgentCoreSupervisor supervisor(
    _ScriptedProvider provider, {
    AgentAppToolFactory? appTools,
    HostSkillRegistry skills = const HostSkillRegistry.empty(),
  }) => AgentCoreSupervisor(
    skills: skills,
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
    'system prompt states shell limits without naming an unavailable file tool',
    () async {
      final provider = _ScriptedProvider([_Step.text('finished')]);
      final session = await supervisor(provider).create(
        launch('run-document-guidance', (_) async => AgentApprovalDecision.once),
      );
      expect((await session.run()).status, AgentRunStatus.completed);
      final prompt = provider.contexts.single.systemPrompt!;
      expect(prompt, contains('one plain echo, printf or pwd'));
      expect(prompt, contains('No file-saving tool is exposed'));
      expect(prompt, isNot(contains('save_file')));
      expect(prompt, contains('do not retry equivalent commands'));
    },
  );

  test(
    'system prompt names the RTF path when save_file is exposed',
    () async {
      policy = policy.copyWith(
        capabilities: const {AgentCapability.appWriteOwnerFiles: true},
      );
      final provider = _ScriptedProvider([_Step.text('finished')]);
      final session = await supervisor(
        provider,
        appTools: (_) => [
          AgentTool(
            name: 'save_file',
            description: 'save one text file',
            parameters: const {
              'type': 'object',
              'properties': <String, dynamic>{},
            },
            execute: (arguments, cancelToken, onUpdate) async =>
                ToolExecutionResult.text('{}'),
          ),
        ],
      ).create(
        launch('run-document-tool', (_) async => AgentApprovalDecision.once),
      );
      expect((await session.run()).status, AgentRunStatus.completed);
      final prompt = provider.contexts.single.systemPrompt!;
      expect(prompt, contains('application/rtf'));
      expect(prompt, contains('save_file'));
      expect(prompt, contains('.rtf filename'));
      expect(prompt, contains('short confirmation'));
      expect(prompt, contains('do not repeat the file content'));
    },
  );

  test('save_file is prioritized inside the bounded tool budget', () async {
    policy = policy.copyWith(
      capabilities: const {
        AgentCapability.appReadConversations: true,
        AgentCapability.appReadMessages: true,
        AgentCapability.appReadGroups: true,
        AgentCapability.appReadProfile: true,
        AgentCapability.appReadSearch: true,
        AgentCapability.appReadFavorites: true,
        AgentCapability.appReadSchedule: true,
        AgentCapability.appReadMoments: true,
        AgentCapability.memoryRead: true,
        AgentCapability.appReadPersona: true,
        AgentCapability.appWriteMessage: true,
        AgentCapability.appWriteSchedule: true,
        AgentCapability.memoryWrite: true,
        AgentCapability.appWriteMoment: true,
        AgentCapability.appWriteOwnerFiles: true,
      },
      budgets: AgentBudgets(
        maxSteps: policy.budgets.maxSteps,
        maxToolCalls: policy.budgets.maxToolCalls,
        maxTokens: policy.budgets.maxTokens,
        maxCostMicros: policy.budgets.maxCostMicros,
        maxDurationSeconds: policy.budgets.maxDurationSeconds,
        dailyTokens: policy.budgets.dailyTokens,
        dailyCostMicros: policy.budgets.dailyCostMicros,
        toolCountCap: 8,
      ),
    );
    AgentTool tool(String name) => AgentTool(
      name: name,
      description: 'fake $name',
      parameters: const {
        'type': 'object',
        'properties': <String, dynamic>{},
      },
      execute: (arguments, cancelToken, onUpdate) async =>
          ToolExecutionResult.text('{}'),
    );
    final provider = _ScriptedProvider([_Step.text('finished')]);
    final session = await supervisor(
      provider,
      appTools: (_) => [
        tool(listConversationsTool),
        tool(readMessagesTool),
        tool(listGroupsTool),
        tool(getOwnProfileTool),
        tool(searchMessagesTool),
        tool(listFavoritesTool),
        tool(listScheduledMessagesTool),
        tool(listMomentsTool),
        tool(readMemoryTool),
        tool(readPersonaTool),
        tool(sendMessageTool),
        tool(createScheduledMessageTool),
        tool(writeMemoryTool),
        tool(publishMomentTool),
        tool(saveFileTool),
      ],
    ).create(
      launch('run-save-priority', (_) async => AgentApprovalDecision.once),
    );
    expect((await session.run()).status, AgentRunStatus.completed);
    expect(
      provider.contexts.single.tools!.map((tool) => tool.name),
      contains(saveFileTool),
    );
  });

  test('workspace write cannot create an owner document deliverable', () async {
    policy = policy.copyWith(
      capabilities: const {
        AgentCapability.fileWrite: true,
        AgentCapability.appWriteOwnerFiles: true,
      },
    );
    final provider = _ScriptedProvider([
      _Step.named('call-document', 'write', {'path': 'report.docx'}),
      _Step.text('finished'),
    ]);
    final session = await supervisor(
      provider,
      appTools: (_) => [
        AgentTool(
          name: saveFileTool,
          description: 'save one text file',
          parameters: const {
            'type': 'object',
            'properties': <String, dynamic>{},
          },
          execute: (arguments, cancelToken, onUpdate) async =>
              ToolExecutionResult.text('{}'),
        ),
      ],
    ).create(
      launch('run-document-write', (_) async => AgentApprovalDecision.once),
    );
    expect((await session.run()).status, AgentRunStatus.completed);
    expect(
      await File('${directory.path}/run-document-write/report.docx').exists(),
      isFalse,
    );
    final result = events.lastWhere((event) => event.$1 == 'tool_result');
    expect(result.$2['isError'], isTrue);
    expect(result.$2['resultSummary'], contains('save_file'));
  });

  test('two blocked shell attempts stop the run as tool_loop', () async {
    final provider = _ScriptedProvider([
      _Step.tool('call-1', 'echo first>first.txt'),
      _Step.tool('call-2', 'echo first|second'),
      _Step.text('finished'),
    ]);
    final session = await supervisor(provider).create(
      launch('run-tool-loop', (_) async => AgentApprovalDecision.once),
    );
    final outcome = await session.run();
    expect(outcome.status, AgentRunStatus.failed);
    expect(outcome.errorCode, 'tool_loop');
    expect(provider.calls, 2);
  });

  test(
    'redirection is blocked before approval and never writes a file',
    () async {
      final provider = _ScriptedProvider([
        _Step.tool('call-1', 'echo first>first.txt'),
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
      expect(provider.calls, 2);
      // The C3 shell guard blocks the call before the approval prompt runs, so
      // an approved-but-dangerous command can never execute.
      expect(approvals, isEmpty);
      expect(
        await File('${directory.path}/run-allow/first.txt').exists(),
        isFalse,
      );
      expect(
        events.map((event) => event.$1),
        containsAll(['tool_requested', 'tool_result', 'text_delta']),
      );
      expect(events.where((event) => event.$1 == 'tool_running'), isEmpty);
      final result = events.lastWhere((event) => event.$1 == 'tool_result');
      expect(result.$2['isError'], isTrue);
      expect(result.$2['resultSummary'], contains('blocked'));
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
        _Step.tool('call-deny', 'echo denied'),
        _Step.text('after denial'),
      ]);
      var approvals = 0;
      final session = await supervisor(provider).create(
        launch('run-deny', (prompt) async {
          approvals++;
          return AgentApprovalDecision.deny;
        }),
      );
      final outcome = await session.run();
      expect(outcome.status, AgentRunStatus.completed);
      expect(outcome.answer, 'after denial');
      expect(approvals, 1);
      expect(events.where((event) => event.$1 == 'tool_running'), isEmpty);
      expect(provider.calls, 2);
      final result = events.lastWhere((event) => event.$1 == 'tool_result');
      expect(result.$2['isError'], isTrue);
    },
  );

  test('approval timeout denial never executes the delayed tool', () async {
    final provider = _ScriptedProvider([
      _Step.tool('call-timeout', 'echo timeout'),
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
    expect(events.where((event) => event.$1 == 'tool_running'), isEmpty);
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
    final session =
        await supervisor(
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
        ).create(
          launch('run-app-off', (prompt) async => AgentApprovalDecision.once),
        );
    await session.run();
    expect(executions, 0);
    expect(events.where((event) => event.$1 == 'tool_running'), isEmpty);
  });

  test(
    'policy revocation after approval is rechecked before execution',
    () async {
      final provider = _ScriptedProvider([
        _Step.tool('call-revoke', 'echo revoke'),
        _Step.text('after revocation'),
      ]);
      final session = await supervisor(provider).create(
        launch('run-revoke', (prompt) async {
          policy = policy.copyWith(enabled: false);
          return AgentApprovalDecision.once;
        }),
      );
      await session.run();
      final running = events.where((event) => event.$1 == 'tool_running');
      expect(running, isEmpty);
    },
  );

  test('workspace reads cannot load package skills by URI', () async {
    policy = policy.copyWith(
      capabilities: const {AgentCapability.fileRead: true},
    );
    const uri = 'builtin://skills/create-goal/SKILL.md';
    final provider = _ScriptedProvider([
      _Step.named('direct', 'read', {'path': uri}),
      _Step.text('done'),
    ]);
    final session = await supervisor(
      provider,
    ).create(launch('file-read', (_) async => AgentApprovalDecision.once));
    expect((await session.run()).status, AgentRunStatus.completed);
    expect(
      events.singleWhere((event) => event.$1 == 'tool_result').$2['isError'],
      isTrue,
    );
  });

  Future<AgentRunOutcome> runSkills(
    _ScriptedProvider provider, {
    HostSkillRegistry registry = const HostSkillRegistry.empty(),
    Future<AgentApprovalDecision> Function(AgentApprovalPrompt)? approve,
  }) async {
    final session = await supervisor(provider, skills: registry).create(
      launch('run-skills', approve ?? (_) async => AgentApprovalDecision.once),
    );
    return session.run();
  }

  HostSkillRegistry fixtureRegistry() => HostSkillRegistry.load([
    HostSkillPin(
      name: 'fixture',
      sha256Hex: _pin(_fixture),
      bytes: utf8.encode(_fixture),
    ),
  ]);

  test('a registered skill is hidden when the switch is off', () async {
    final provider = _ScriptedProvider([_Step.text('done')]);
    await runSkills(provider, registry: fixtureRegistry());
    expect(
      provider.contexts.single.systemPrompt,
      isNot(contains('<available_skills>')),
    );
    expect(
      provider.contexts.single.tools!.map((tool) => tool.name),
      isNot(contains('read_skill')),
    );
  });

  test('an enabled empty registry exposes no tools or catalog', () async {
    policy = policy.copyWith(
      capabilities: const {AgentCapability.skills: true},
    );
    final provider = _ScriptedProvider([_Step.text('done')]);
    await runSkills(provider);
    expect(
      provider.contexts.single.systemPrompt,
      isNot(contains('<available_skills>')),
    );
    expect(
      provider.contexts.single.tools!.map((tool) => tool.name),
      isNot(contains('read_skill')),
    );
  });

  test('only pinned, bounded, inert skill documents load', () {
    final registry = fixtureRegistry();
    expect(registry.versions, {'fixture': _pin(_fixture)});
    for (final text in [
      '$_fixture${'x' * 32769}',
      _fixture.replaceFirst(
        'description:',
        'allowed-tools: bash\ndescription:',
      ),
      _fixture.replaceFirst(
        'description:',
        'disallowed-tools: bash\ndescription:',
      ),
    ]) {
      expect(
        () => HostSkillRegistry.load([
          HostSkillPin(
            name: 'fixture',
            sha256Hex: _pin(text),
            bytes: utf8.encode(text),
          ),
        ]),
        throwsFormatException,
      );
    }
    expect(
      () => HostSkillRegistry.load([
        HostSkillPin(
          name: 'fixture',
          sha256Hex: _pin(_fixture),
          bytes: utf8.encode('$_fixture!'),
        ),
      ]),
      throwsFormatException,
    );
  });

  test(
    'skill bodies are disclosed only as tool data, never in audit summaries',
    () async {
      policy = policy.copyWith(
        capabilities: const {AgentCapability.skills: true},
      );
      final provider = _ScriptedProvider([
        _Step.named('load', 'read_skill', {
          'path': 'host-skill://fixture/SKILL.md',
        }),
        _Step.named('invalid', 'read_skill', {'path': 'argument-canary'}),
        _Step.text('done'),
      ]);
      expect(
        (await runSkills(provider, registry: fixtureRegistry())).status,
        AgentRunStatus.completed,
      );
      expect(
        provider.contexts.first.systemPrompt,
        contains('<available_skills>'),
      );
      for (final context in provider.contexts) {
        expect(context.systemPrompt, isNot(contains('body-canary')));
      }
      final results = provider.contexts.last.messages
          .whereType<ToolResultMessage>();
      final result = results.singleWhere(
        (message) => message.toolCallId == 'load',
      );
      expect(
        results
            .singleWhere((message) => message.toolCallId == 'invalid')
            .isError,
        isTrue,
      );
      expect(result.isError, isFalse);
      expect(
        result.content.whereType<TextContent>().single.text,
        contains('body-canary'),
      );
      expect(audit.entries, isNotEmpty);
      for (final text in [
        events.toString(),
        ...audit.entries.map((entry) => entry.meta.toString()),
      ]) {
        expect(text, isNot(contains('body-canary')));
        expect(text, isNot(contains('argument-canary')));
      }
    },
  );

  test('a full tool cap leaves no skill tool or catalog', () async {
    policy = policy.copyWith(
      capabilities: const {AgentCapability.skills: true},
      budgets: AgentBudgets.parse({
        ...policy.budgets.toJson(),
        'toolCountCap': 1,
      }),
    );
    final provider = _ScriptedProvider([_Step.text('done')]);
    await runSkills(provider, registry: fixtureRegistry());
    expect(provider.contexts.single.tools!.map((tool) => tool.name), ['bash']);
    expect(
      provider.contexts.single.systemPrompt,
      isNot(contains('<available_skills>')),
    );
  });

  test(
    'skills and web share the tool-count slots without exceeding the cap',
    () async {
      // A built-in costs a slot only when its capability is armed, so the three
      // built-ins under this budget are switched on explicitly: bash, read, ls.
      policy = policy.copyWith(
        capabilities: const {
          AgentCapability.skills: true,
          AgentCapability.web: true,
          AgentCapability.shell: true,
          AgentCapability.fileRead: true,
        },
      );
      Future<(List<String>, String)> runWithCap(int cap) async {
        policy = policy.copyWith(
          budgets: AgentBudgets.parse({
            ...policy.budgets.toJson(),
            'toolCountCap': cap,
          }),
        );
        final provider = _ScriptedProvider([_Step.text('done')]);
        final outcome = await runSkills(provider, registry: fixtureRegistry());
        expect(outcome.status, AgentRunStatus.completed);
        return (
          [
            for (final tool in provider.contexts.single.tools ?? const <Tool>[])
              tool.name,
          ],
          provider.contexts.single.systemPrompt!,
        );
      }

      // One free slot: the two-tool web family cannot be admitted, so the
      // single-tool skill family takes the slot and the run stays at the cap.
      final (oneSlot, onePrompt) = await runWithCap(4);
      expect(oneSlot, unorderedEquals(['bash', 'read', 'ls', 'read_skill']));
      expect(oneSlot, hasLength(4));
      expect(onePrompt, contains('<available_skills>'));

      // Two free slots: web fits as a unit and skills no longer do, still capped.
      final (twoSlots, twoPrompt) = await runWithCap(5);
      expect(
        twoSlots,
        unorderedEquals(['bash', 'read', 'ls', 'web_search', 'web_fetch']),
      );
      expect(twoSlots, hasLength(5));
      expect(twoPrompt, isNot(contains('<available_skills>')));

      // Three free slots: both families register, exactly at the cap.
      final (all, allPrompt) = await runWithCap(6);
      expect(
        all,
        unorderedEquals([
          'bash',
          'read',
          'ls',
          'web_search',
          'web_fetch',
          'read_skill',
        ]),
      );
      expect(all, hasLength(6));
      expect(allPrompt, contains('<available_skills>'));
      expect(allPrompt, contains('host-skill://fixture/SKILL.md'));
    },
  );

  test(
    'revocation between turns removes skill metadata, schema and prior body',
    () async {
      policy = policy.copyWith(
        capabilities: const {AgentCapability.skills: true},
      );
      final provider = _ScriptedProvider([
        _Step.named('load', 'read_skill', {
          'path': 'host-skill://fixture/SKILL.md',
        }),
        _Step.text('done'),
      ]);
      final outcome = await supervisor(provider, skills: fixtureRegistry())
          .create(
            launch(
              'revoke-surface',
              (_) async => AgentApprovalDecision.once,
              onEmit: (kind) {
                if (kind == 'tool_result') {
                  policy = policy.copyWith(
                    capabilities: const {AgentCapability.skills: false},
                  );
                }
              },
            ),
          );
      expect((await outcome.run()).status, AgentRunStatus.completed);
      expect(provider.contexts, hasLength(2));
      expect(
        provider.contexts.last.systemPrompt,
        isNot(contains('<available_skills>')),
      );
      expect(
        provider.contexts.last.tools!.map((tool) => tool.name),
        isNot(contains('read_skill')),
      );
      expect(
        provider.contexts.last.messages
            .whereType<ToolResultMessage>()
            .single
            .toJson()
            .toString(),
        isNot(contains('body-canary')),
      );
    },
  );

  test(
    'skill reads keep read-tier prompts and cannot bypass denial or revocation',
    () async {
      for (final revoke in [false, true]) {
        policy = policy.copyWith(
          capabilities: const {AgentCapability.skills: true},
        );
        final provider = _ScriptedProvider([
          _Step.named('load', 'read_skill', {
            'path': 'host-skill://fixture/SKILL.md',
          }),
          _Step.text('done'),
        ]);
        final tiers = <String>[];
        final outcome = await runSkills(
          provider,
          registry: fixtureRegistry(),
          approve: (prompt) async {
            tiers.add(prompt.tier);
            if (!revoke) return AgentApprovalDecision.deny;
            policy = policy.copyWith(
              capabilities: const {AgentCapability.skills: false},
            );
            return AgentApprovalDecision.once;
          },
        );
        expect(tiers, ['read']);
        expect(events.where((event) => event.$1 == 'tool_running'), isEmpty);
        expect(
          outcome.status,
          revoke ? AgentRunStatus.failed : AgentRunStatus.completed,
        );
      }
    },
  );

  test(
    'revocation before a skill call blocks the read tier before execution',
    () async {
      policy = policy.copyWith(
        capabilities: const {AgentCapability.skills: true},
      );
      final provider =
          _ScriptedProvider([
              _Step.named('load', 'read_skill', {
                'path': 'host-skill://fixture/SKILL.md',
              }),
            ])
            ..afterRequest = (_) {
              policy = policy.copyWith(
                capabilities: const {AgentCapability.skills: false},
              );
            };
      expect(
        (await runSkills(provider, registry: fixtureRegistry())).status,
        AgentRunStatus.failed,
      );
      expect(events.where((event) => event.$1 == 'tool_running'), isEmpty);
    },
  );

  group('shell guard', () {
    test(
      'every redirection, chaining and expansion shape is blocked before approval',
      () async {
        final cases = <(String, String, String?)>[
          ('redirect', 'echo one>guard-redirect.txt', 'guard-redirect.txt'),
          ('append', 'echo one>>guard-append.txt', 'guard-append.txt'),
          (
            'redirect-spaced',
            'echo one > guard-spaced.txt',
            'guard-spaced.txt',
          ),
          ('input', 'echo input<input.txt', null),
          ('pipe', 'printf pipe|more', null),
          ('semicolon', 'echo one; echo two', null),
          ('and-and', 'echo one&&echo two', null),
          ('or-or', 'echo one||echo two', null),
          ('ampersand', 'echo one&', null),
          ('backtick', 'echo `pwd`', null),
          ('command-substitution', 'echo \$(pwd)', null),
          ('brace-expansion', 'echo \${HOME}', null),
          ('variable', 'echo \$HOME', null),
          ('newline', 'echo one\necho two', null),
          ('carriage-return', 'echo one\recho two', null),
        ];
        for (final (name, command, file) in cases) {
          events.clear();
          var approvals = 0;
          final runId = 'run-guard-$name';
          final provider = _ScriptedProvider([
            _Step.tool('call-$name', command),
            _Step.text('continued after $name'),
          ]);
          final session = await supervisor(provider).create(
            launch(runId, (prompt) async {
              approvals++;
              return AgentApprovalDecision.once;
            }),
          );
          final outcome = await session.run();
          expect(outcome.status, AgentRunStatus.completed, reason: name);
          expect(outcome.answer, 'continued after $name', reason: name);
          expect(provider.calls, 2, reason: name);
          // Blocked before the approval hook: no prompt and no execution.
          expect(approvals, 0, reason: '$name reached approval');
          expect(
            events.where((event) => event.$1 == 'tool_running'),
            isEmpty,
            reason: name,
          );
          final result = events.lastWhere((event) => event.$1 == 'tool_result');
          expect(result.$2['isError'], isTrue, reason: name);
          final summary = result.$2['resultSummary'] as String? ?? '';
          expect(summary, contains('blocked'), reason: name);
          // The fixed reason never echoes the untrusted command text back.
          expect(summary, isNot(contains(command)), reason: name);
          if (file != null) {
            expect(
              await File('${directory.path}/$runId/$file').exists(),
              isFalse,
              reason: '$name wrote $file',
            );
          }
        }
      },
    );

    test('plain allowlisted commands still require approval and run', () async {
      final provider = _ScriptedProvider([
        _Step.tool('call-echo', 'echo hello'),
        _Step.tool('call-printf', "printf 'a b'"),
        _Step.tool('call-pwd', 'pwd'),
        _Step.text('finished'),
      ]);
      final approvals = <String>[];
      final session = await supervisor(provider).create(
        launch('run-safe', (prompt) async {
          approvals.add('${prompt.callId}:${prompt.toolName}');
          return AgentApprovalDecision.once;
        }),
      );
      final outcome = await session.run();
      expect(outcome.status, AgentRunStatus.completed);
      expect(outcome.answer, 'finished');
      expect(provider.calls, 4);
      expect(approvals, [
        'call-echo:bash',
        'call-printf:bash',
        'call-pwd:bash',
      ]);
      final running = events.where((event) => event.$1 == 'tool_running');
      expect(running, hasLength(3));
      final summaries = [
        for (final event in events)
          if (event.$1 == 'tool_result') event.$2['resultSummary'] as String,
      ];
      expect(summaries, hasLength(3));
      // The guard never fired: these calls went through approval + execution.
      for (final summary in summaries) {
        expect(summary, isNot(contains('blocked')));
      }
    });
    test('completed run deletes the entire transient run directory', () async {
      final provider = _ScriptedProvider([_Step.text('done')]);
      final runRoot = Directory('${directory.path}/run-complete');
      final session = await supervisor(
        provider,
      ).create(launch('run-complete', (_) async => AgentApprovalDecision.once));
      File('${runRoot.path}/scratch.txt').writeAsStringSync('transient');
      expect(await session.run(), isNotNull);
      expect(await runRoot.exists(), isFalse);
    });

    test('cancelled run deletes the entire transient run directory', () async {
      final provider = _ScriptedProvider([_Step.text('done')]);
      final runRoot = Directory('${directory.path}/run-cancelled');
      final session = await supervisor(provider).create(
        launch('run-cancelled', (_) async => AgentApprovalDecision.once),
      );
      session.cancel();
      final outcome = await session.run();
      expect(outcome.status, AgentRunStatus.cancelled);
      expect(await runRoot.exists(), isFalse);
    });

    test(
      'model creation failure also deletes the transient run directory',
      () async {
        final broken = AgentCoreSupervisor(
          workspaceRoot: directory,
          resolveModel: (_) async => throw StateError('no model'),
        );
        final runRoot = Directory('${directory.path}/run-create-failure');
        await expectLater(
          broken.create(
            launch(
              'run-create-failure',
              (_) async => AgentApprovalDecision.once,
            ),
          ),
          throwsStateError,
        );
        expect(await runRoot.exists(), isFalse);
      },
    );

    test(
      'a locked run-root file does not turn completion into an exception',
      () async {
        if (!Platform.isWindows) {
          // POSIX removes open files; only Windows holds a delete-blocking lock.
          return;
        }
        final provider = _ScriptedProvider([_Step.text('done')]);
        final runRoot = Directory('${directory.path}/run-locked');
        final session = await supervisor(
          provider,
        ).create(launch('run-locked', (_) async => AgentApprovalDecision.once));
        final locked = File('${runRoot.path}/locked.txt');
        locked.writeAsStringSync('locked');
        final handle = await locked.open(mode: FileMode.append);
        try {
          final outcome = await session.run();
          expect(outcome.status, AgentRunStatus.completed);
          expect(outcome.answer, 'done');
        } finally {
          await handle.close();
          if (await runRoot.exists()) await runRoot.delete(recursive: true);
        }
      },
    );
  });

  group('R3/T1 agent request-time evidence', () {
    test(
      'agent prompt appends the shared dynamic tail without duplicating time or auth facts',
      () async {
        final provider = _ScriptedProvider([_Step.text('done')]);
        final snapshot = RequestTimeSnapshot.create(
          fixedAtUtc: clock.now(),
          inputs: const RequestTimeInputs(
            scope: 'direct',
            requestId: 'run-t1',
            ianaZone: 'Asia/Shanghai',
            utcOffsetMinutes: 480,
            historyCutoffSeq: 42,
            authorizationVersion: 3,
            authorizationSource: 'agent_policy',
          ),
        );
        final session = await supervisor(provider).create(
          launch(
            'run-t1',
            (_) async => AgentApprovalDecision.once,
          ).withTimeSnapshot(snapshot),
        );
        expect((await session.run()).status, AgentRunStatus.completed);
        final prompt = provider.contexts.single.systemPrompt!;
        expect(prompt, contains('Jingyu private-chat complete agent'));
        expect(prompt, contains('【当前时间与授权证据｜入口：Agent】'));
        expect(prompt, contains('当前 UTC：2026-12-11T12:00:00.000Z'));
        expect(prompt, contains('当前本地时间：2026-12-11 20:00（周五）'));
        expect(prompt, contains('时区：Asia/Shanghai（IANA，UTC+08:00）'));
        expect(prompt, contains('历史截止：seq < 42'));
        expect(prompt, contains('授权版本：agent_policy revision=3'));
        expect(prompt, contains('地点：未知（未提供，不依据时区推断）'));
        // Same evidence lines as the other four channels, only the header differs.
        expect(
          prompt,
          contains(
            renderRequestTimeEvidence(snapshot),
          ),
        );
      },
    );

    test('without a snapshot the agent prompt is unchanged', () async {
      final provider = _ScriptedProvider([_Step.text('done')]);
      final session = await supervisor(provider).create(
        launch('run-plain', (_) async => AgentApprovalDecision.once),
      );
      expect((await session.run()).status, AgentRunStatus.completed);
      expect(
        provider.contexts.single.systemPrompt,
        isNot(contains('【当前时间与授权证据')),
      );
    });
  });
}

const _fixture = '''---
name: fixture
description: Fixture metadata
---
body-canary
''';

String _pin(String text) => sha256.convert(utf8.encode(text)).toString();

String? _noEnvironment(String name) => null;

extension on AgentRunLaunch {
  AgentRunLaunch withTimeSnapshot(RequestTimeSnapshot snapshot) =>
      AgentRunLaunch(
        id: id,
        ownerId: ownerId,
        ai: ai,
        aiAccountId: aiAccountId,
        conversationId: conversationId,
        sourceMessageId: sourceMessageId,
        text: text,
        policy: policy,
        startedAt: startedAt,
        hooks: hooks,
        scheduled: scheduled,
        timeSnapshot: snapshot,
      );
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
  _Step.named(
    String id,
    String name, [
    Map<String, dynamic> arguments = const {},
  ]) : id = id,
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
  int calls = 0;
  final contexts = <Context>[];
  void Function(int calls)? afterRequest;

  AssistantMessageEventStream call(
    Model model,
    Context context, {
    CancelToken? cancelToken,
  }) {
    contexts.add(context);
    final step = steps[calls++];
    afterRequest?.call(calls);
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
