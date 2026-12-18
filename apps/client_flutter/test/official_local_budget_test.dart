// R3/G3c local model budget: 2048-token context, <=512 output reserve,
// injectable token counter, trimming order (unrelated tools, then oldest
// history units while keeping persona + latest tool-call/result pair) and
// explicit budgetExceeded failures.
import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/features/model_center/android_local_model_engine.dart'
    show LocalModelMessage;
import 'package:client_flutter/features/official_agent/official_local_model_backend.dart'
    show localOfficialModelRoute;
import 'package:client_flutter/features/official_agent/official_local_model_budget.dart';
import 'package:client_flutter/features/official_agent/official_local_model_template.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/agent_model.dart';

const String _fixtureDir = 'test/fixtures/agent_model/qwen25';
const String _model = 'qwen2.5-0.5b-q4km';

final class _CharCounter implements LocalTokenCounter {
  const _CharCounter();

  @override
  int count(String text) => text.runes.length;
}

String _repeat(String value, int times) =>
    List<String>.filled(times, value).join();

Map<String, AgentModelTool> _loadTools() {
  final raw = jsonDecode(
    File('$_fixtureDir/tools.json').readAsStringSync(),
  ) as Map<String, Object?>;
  final out = <String, AgentModelTool>{};
  for (final entry in raw['tools']! as List<Object?>) {
    final map = (entry! as Map).cast<String, Object?>();
    out[map['name']! as String] = AgentModelTool(
      name: map['name']! as String,
      description: map['description'] as String?,
      inputSchema: (map['inputSchema']! as Map).cast<String, Object?>(),
    );
  }
  return out;
}

List<String> _messageJson(List<LocalModelMessage> messages) => <String>[
  for (final message in messages) '${message.role}\u0000${message.content}',
];

AgentModelRequest _request({
  required List<AgentModelMessage> messages,
  List<AgentModelTool> tools = const <AgentModelTool>[],
  int maxOutputTokens = 64,
}) => AgentModelRequest(
  model: _model,
  messages: messages,
  tools: tools,
  maxOutputTokens: maxOutputTokens,
  stream: true,
);

AgentToolCall _call({
  required String id,
  required String name,
  required String argumentsJson,
}) => AgentToolCall(id: id, name: name, argumentsJson: argumentsJson);

void main() {
  final tools = _loadTools();
  final readFile = tools['read_file']!;
  final createDocument = tools['create_document']!;
  final modifyDocument = tools['modify_document']!;
  const counter = ApproximateLocalTokenCounter();
  const charCounter = _CharCounter();
  const template = Qwen25HermesTemplate();
  const budget = OfficialLocalModelBudget();

  group('budget planning', () {
    test(
      'fits persona + user + tool schema and reserves the requested output',
      () {
        final route = localOfficialModelRoute();
        final request = _request(
          messages: <AgentModelMessage>[
            AgentModelMessage.system('你是鲸言助手，回答简洁。'),
            AgentModelMessage.user('读取 note-01 的内容。'),
          ],
          tools: <AgentModelTool>[readFile],
          maxOutputTokens: 128,
        );
        final plan = budget.plan(
          request: request,
          route: route,
          tokenCounter: charCounter,
        );
        expect(plan.trimmed, isFalse);
        expect(plan.droppedTurns, 0);
        expect(plan.droppedTools, isEmpty);
        expect(plan.contextTokens, 2048);
        expect(plan.outputReserveTokens, 128);
        expect(plan.framingReserveTokens, 8);
        expect(plan.reservedTokens, plan.promptTokens + 128);
        expect(plan.reservedTokens, lessThanOrEqualTo(2048));
        expect(
          plan.promptTokens,
          charCounter.count(template.renderPrompt(plan.request)) + 8,
        );
        expect(plan.request.messages, request.messages);
        expect(plan.request.tools, request.tools);
        expect(plan.request.maxOutputTokens, 128);
        expect(
          _messageJson(plan.engineMessages),
          _messageJson(template.renderEngineMessages(plan.request)),
        );
        expect(plan.toJson()['trimmed'], isFalse);
        expect(plan.toJson()['engineMessages'], plan.engineMessages.length);
      },
    );

    test('drops tools unrelated to the latest tool-call pair before history', () {
      // Persona + all three tool schemas exceed the budget; the latest call is
      // read_file, so create_document/modify_document are unrelated and are
      // dropped first while every history message stays.
      final request = _request(
        messages: <AgentModelMessage>[
          AgentModelMessage.system('人格：${_repeat('鲸', 180)}'),
          AgentModelMessage.user('读取 note-01。'),
          AgentModelMessage.assistant(
            '',
            toolCalls: <AgentToolCall>[
              _call(
                id: 'call_fixture_0',
                name: 'read_file',
                argumentsJson: '{"fileId":"note-01"}',
              ),
            ],
          ),
          AgentModelMessage.tool(
            toolCallId: 'call_fixture_0',
            name: 'read_file',
            content: '会议纪要：周五 18:00 发布 G3c 公开层验收。',
          ),
        ],
        tools: <AgentModelTool>[readFile, createDocument, modifyDocument],
        maxOutputTokens: 64,
      );
      final plan = budget.plan(
        request: request,
        route: localOfficialModelRoute(),
        tokenCounter: charCounter,
      );
      expect(plan.trimmed, isTrue);
      expect(plan.droppedTurns, 0);
      expect(plan.request.messages, request.messages);
      expect(plan.droppedTools, isNotEmpty);
      expect(plan.droppedTools, everyElement(isNot('read_file')));
      expect(
        plan.request.tools.map((tool) => tool.name),
        contains('read_file'),
      );
      expect(
        plan.request.tools.map((tool) => tool.name),
        isNot(contains('modify_document')),
      );
      expect(plan.reservedTokens, lessThanOrEqualTo(2048));
      expect(
        plan.promptTokens,
        charCounter.count(template.renderPrompt(plan.request)) + 8,
      );
    });

    test('drops oldest history units but keeps persona, current ask and the latest tool pair', () {
      final longAnswer = _repeat('旧回答内容。', 150);
      final toolResult = _repeat('旧文件内容。', 100);
      final request = _request(
        messages: <AgentModelMessage>[
          AgentModelMessage.system('人格约束：简洁。'),
          AgentModelMessage.user('第一轮旧问题。'),
          AgentModelMessage.assistant(longAnswer),
          AgentModelMessage.user('当前任务：读取 note-01。'),
          AgentModelMessage.assistant(
            '',
            toolCalls: <AgentToolCall>[
              _call(
                id: 'call_fixture_0',
                name: 'read_file',
                argumentsJson: '{"fileId":"note-01"}',
              ),
            ],
          ),
          AgentModelMessage.tool(
            toolCallId: 'call_fixture_0',
            name: 'read_file',
            content: toolResult,
          ),
        ],
        tools: <AgentModelTool>[readFile],
        maxOutputTokens: 64,
      );
      final plan = budget.plan(
        request: request,
        route: localOfficialModelRoute(),
        tokenCounter: charCounter,
      );
      expect(plan.trimmed, isTrue);
      expect(plan.droppedTurns, 2);
      expect(plan.droppedTools, isEmpty);
      expect(
        plan.request.messages.map((message) => message.role).toList(),
        <String>['system', 'user', 'assistant', 'tool'],
      );
      expect(plan.request.messages[0].content, '人格约束：简洁。');
      expect(plan.request.messages[1].content, '当前任务：读取 note-01。');
      expect(plan.request.messages[2].toolCalls.single.name, 'read_file');
      expect(plan.request.messages[3].content, toolResult);
      for (final message in plan.request.messages) {
        expect(message.content, isNot(contains('旧回答内容。')));
      }
      expect(plan.reservedTokens, lessThanOrEqualTo(2048));
      // The latest tool pair is rendered as an assistant call + user
      // <tool_response> block; the system persona and current ask survive.
      expect(
        plan.engineMessages.map((message) => message.role).toList(),
        <String>['system', 'user', 'assistant', 'user'],
      );
      expect(plan.engineMessages[2].content, contains('<tool_call>'));
      expect(
        plan.engineMessages[3].content,
        '<tool_response>\n$toolResult\n</tool_response>',
      );
    });

    test('fails budgetExceeded when persona + latest pair + output reserve cannot fit', () {
      final request = _request(
        messages: <AgentModelMessage>[
          AgentModelMessage.system(_repeat('P', 1700)),
          AgentModelMessage.user('继续。'),
          AgentModelMessage.assistant(
            '',
            toolCalls: <AgentToolCall>[
              _call(
                id: 'call_fixture_0',
                name: 'read_file',
                argumentsJson: '{"fileId":"note-01"}',
              ),
            ],
          ),
          AgentModelMessage.tool(
            toolCallId: 'call_fixture_0',
            name: 'read_file',
            content: _repeat('结', 300),
          ),
        ],
        maxOutputTokens: 64,
      );
      expect(
        () => budget.plan(
          request: request,
          route: localOfficialModelRoute(),
          tokenCounter: charCounter,
        ),
        throwsA(
          isA<AgentModelException>()
              .having((e) => e.kind, 'kind', AgentModelFailure.budgetExceeded)
              .having((e) => e.code, 'code', 'context_budget_exceeded'),
        ),
      );
    });

    test('keeps all declared tools while no tool-call pair exists', () {
      // With no assistant tool call yet every tool is relevant for the first
      // call, so a request whose persona + tool schemas alone overflow fails
      // explicitly instead of silently dropping tools.
      final request = _request(
        messages: <AgentModelMessage>[
          AgentModelMessage.system('人格：${_repeat('鲸', 300)}'),
          AgentModelMessage.user('请先读取文件，再创建文档。'),
        ],
        tools: <AgentModelTool>[readFile, createDocument, modifyDocument],
        maxOutputTokens: 64,
      );
      expect(
        () => budget.plan(
          request: request,
          route: localOfficialModelRoute(),
          tokenCounter: charCounter,
        ),
        throwsA(
          isA<AgentModelException>()
              .having((e) => e.kind, 'kind', AgentModelFailure.budgetExceeded)
              .having((e) => e.code, 'code', 'context_budget_exceeded'),
        ),
      );
    });

    test('requested output tokens above the route capability are rejected', () {
      final request = _request(
        messages: <AgentModelMessage>[AgentModelMessage.user('你好')],
        maxOutputTokens: 513,
      );
      expect(
        () => budget.plan(
          request: request,
          route: localOfficialModelRoute(),
          tokenCounter: counter,
        ),
        throwsA(
          isA<AgentModelException>()
              .having((e) => e.kind, 'kind', AgentModelFailure.budgetExceeded)
              .having((e) => e.code, 'code', 'max_output_tokens_exceeded'),
        ),
      );
      // A full 512-token reserve still fits a short prompt in the 2048 window.
      final plan = budget.plan(
        request: _request(
          messages: <AgentModelMessage>[
            AgentModelMessage.system('你是鲸言助手。'),
            AgentModelMessage.user('你好。'),
          ],
          maxOutputTokens: 512,
        ),
        route: localOfficialModelRoute(),
        tokenCounter: counter,
      );
      expect(plan.outputReserveTokens, 512);
      expect(plan.reservedTokens, lessThanOrEqualTo(2048));
    });

    test(
      'injectable token counter changes the outcome for the same request',
      () {
        // 1700 ASCII characters: the default UTF-8 bytes/4 estimate fits with a
        // 512-token output reserve, while the one-token-per-character counter
        // (and the protected single unit) overflows explicitly.
        final request = _request(
          messages: <AgentModelMessage>[
            AgentModelMessage.system(_repeat('P', 1700)),
            AgentModelMessage.user('你好。'),
          ],
          maxOutputTokens: 512,
        );
        final byBytes = budget.plan(
          request: request,
          route: localOfficialModelRoute(),
          tokenCounter: counter,
        );
        expect(byBytes.trimmed, isFalse);
        expect(byBytes.outputReserveTokens, 512);
        expect(byBytes.reservedTokens, lessThanOrEqualTo(2048));
        expect(
          byBytes.promptTokens,
          counter.count(template.renderPrompt(byBytes.request)) + 8,
        );
        expect(
          () => budget.plan(
            request: request,
            route: localOfficialModelRoute(),
            tokenCounter: charCounter,
          ),
          throwsA(
            isA<AgentModelException>()
                .having((e) => e.kind, 'kind', AgentModelFailure.budgetExceeded)
                .having((e) => e.code, 'code', 'context_budget_exceeded'),
          ),
        );
      },
    );

    test('trims oldest units to satisfy the engine message-count limit', () {
      final request = _request(
        messages: <AgentModelMessage>[
          AgentModelMessage.system('系统'),
          for (var i = 0; i < 70; i++) AgentModelMessage.user('消息 $i 内容'),
        ],
        maxOutputTokens: 64,
      );
      final plan = budget.plan(
        request: request,
        route: localOfficialModelRoute(),
        tokenCounter: counter,
      );
      expect(plan.trimmed, isTrue);
      expect(plan.droppedTurns, 6);
      expect(plan.engineMessages, hasLength(65));
      expect(plan.request.messages, hasLength(65));
      expect(plan.request.messages.first.role, 'system');
      expect(plan.request.messages[1].content, '消息 6 内容');
      expect(plan.request.messages.last.content, '消息 69 内容');
      expect(plan.reservedTokens, lessThanOrEqualTo(2048));
    });
  });
}
