// R3/G3c local llama backend: availability/capability detection, Qwen prompt
// rendering through the runtime seam, streaming text deltas, generated call
// IDs, error mapping, budget preflight, cancellation and close semantics.
// Native code is never touched: the local engine is replaced by a scripted
// `LocalOfficialModelRuntime` fake (fixture output).
import 'dart:async';
import 'dart:convert';

import 'package:client_flutter/features/model_center/android_local_model_engine.dart'
    show
        LocalModelEngineException,
        LocalModelEngineFailure,
        LocalModelMessage,
        formatLocalChatMl;
import 'package:client_flutter/features/model_center/local_model_catalog.dart'
    show LocalModelSpec, localModelCatalog;
import 'package:client_flutter/features/official_agent/official_local_model_backend.dart';
import 'package:client_flutter/features/official_agent/official_local_model_budget.dart';
import 'package:client_flutter/features/official_agent/official_local_model_template.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/agent_model.dart';

const String _model = 'qwen2.5-0.5b-q4km';
const String _persona = '你是鲸言助手，回答简洁、可靠。';

AgentModelTool _readFileTool() => AgentModelTool(
  name: 'read_file',
  description: '只读读取受限目录中的文件',
  inputSchema: <String, Object?>{
    'type': 'object',
    'properties': <String, Object?>{
      'fileId': <String, Object?>{'type': 'string'},
      'maxBytes': <String, Object?>{'type': 'integer'},
    },
    'required': <Object?>['fileId'],
    'additionalProperties': false,
  },
);

AgentModelTool _createDocumentTool() => AgentModelTool(
  name: 'create_document',
  description: '在测试夹具中创建文档并返回合成回执',
  inputSchema: <String, Object?>{
    'type': 'object',
    'properties': <String, Object?>{
      'title': <String, Object?>{'type': 'string'},
      'paragraphs': <String, Object?>{
        'type': 'array',
        'items': <String, Object?>{
          'type': 'object',
          'properties': <String, Object?>{
            'text': <String, Object?>{'type': 'string'},
            'style': <String, Object?>{'type': 'string'},
          },
          'required': <Object?>['text'],
          'additionalProperties': false,
        },
      },
    },
    'required': <Object?>['title', 'paragraphs'],
    'additionalProperties': false,
  },
);

String _repeat(String value, int times) =>
    List<String>.filled(times, value).join();

final class _ScriptedTurn {
  _ScriptedTurn({this.chunks = const <String>[], this.error, this.hold});

  final List<String> chunks;
  final Object? error;
  final Completer<void>? hold;
}

final class _FakeRuntime implements LocalOfficialModelRuntime {
  _FakeRuntime({LocalModelSpec? spec})
    : spec = spec ?? localModelCatalog.single;

  @override
  LocalModelSpec spec;

  @override
  bool supported = true;

  @override
  bool installed = true;

  @override
  bool selected = true;

  bool ensureReadyThrows = false;
  bool streamChatThrows = false;

  final scripted = <_ScriptedTurn>[];
  final calls =
      <
        ({
          List<LocalModelMessage> messages,
          int maxTokens,
          double temperature,
          Duration timeout,
          int maxReplyBytes,
        })
      >[];
  int ensureReadyCalls = 0;
  int cancelCalls = 0;
  int closeCalls = 0;
  StreamController<String>? active;
  bool activeConsumerCancelled = false;

  void enqueue(
    String output, {
    int chunkSize = 0,
    Object? error,
    Completer<void>? hold,
  }) {
    final runes = output.runes.toList(growable: false);
    final chunks = <String>[];
    if (chunkSize <= 0) {
      chunks.add(output);
    } else {
      for (var i = 0; i < runes.length; i += chunkSize) {
        final end = i + chunkSize > runes.length ? runes.length : i + chunkSize;
        chunks.add(String.fromCharCodes(runes.sublist(i, end)));
      }
    }
    scripted.add(_ScriptedTurn(chunks: chunks, error: error, hold: hold));
  }

  void enqueueChunks(
    List<String> chunks, {
    Object? error,
    Completer<void>? hold,
  }) {
    scripted.add(_ScriptedTurn(chunks: chunks, error: error, hold: hold));
  }

  @override
  Future<void> ensureReady() async {
    ensureReadyCalls += 1;
    if (ensureReadyThrows) throw StateError('not ready');
  }

  @override
  Stream<String> streamChat(
    List<LocalModelMessage> messages, {
    required int maxTokens,
    double temperature = 0,
    Duration timeout = const Duration(seconds: 60),
    int maxReplyBytes = 64 * 1024,
  }) {
    calls.add((
      messages: messages,
      maxTokens: maxTokens,
      temperature: temperature,
      timeout: timeout,
      maxReplyBytes: maxReplyBytes,
    ));
    if (streamChatThrows) {
      throw const LocalModelEngineException(
        LocalModelEngineFailure.unavailable,
      );
    }
    final turn = scripted.isEmpty ? _ScriptedTurn() : scripted.removeAt(0);
    late final StreamController<String> controller;
    var consumerCancelled = false;
    controller = StreamController<String>();
    active = controller;
    controller.onCancel = () {
      consumerCancelled = true;
      activeConsumerCancelled = true;
      if (identical(active, controller)) active = null;
    };
    scheduleMicrotask(() async {
      for (final chunk in turn.chunks) {
        if (consumerCancelled || controller.isClosed) return;
        controller.add(chunk);
        await Future<void>.delayed(Duration.zero);
      }
      final hold = turn.hold;
      if (hold != null) await hold.future;
      if (consumerCancelled || controller.isClosed) return;
      final error = turn.error;
      if (error != null) {
        controller.addError(error);
        await Future<void>.delayed(Duration.zero);
      }
      if (!controller.isClosed) await controller.close();
    });
    return controller.stream;
  }

  @override
  Future<void> cancel() async {
    cancelCalls += 1;
    final current = active;
    active = null;
    if (current != null && !current.isClosed) {
      current.addError(
        const LocalModelEngineException(LocalModelEngineFailure.cancelled),
      );
      await current.close();
    }
  }

  @override
  Future<void> close() async {
    closeCalls += 1;
    final current = active;
    active = null;
    if (current != null && !current.isClosed) await current.close();
  }
}

AgentModelRequest _request({
  List<AgentModelTool> tools = const <AgentModelTool>[],
  List<AgentModelMessage>? messages,
  int maxOutputTokens = 64,
  double temperature = 0,
  String model = _model,
  bool stream = true,
}) => AgentModelRequest(
  model: model,
  messages:
      messages ??
      <AgentModelMessage>[
        AgentModelMessage.system(_persona),
        AgentModelMessage.user('读取 note-01 并告诉我要点。'),
      ],
  tools: tools,
  maxOutputTokens: maxOutputTokens,
  stream: stream,
  temperature: temperature,
);

bool _isTerminal(AgentModelEvent event) =>
    event is AgentModelCompleted ||
    event is AgentModelFailed ||
    event is AgentModelCancelled;

List<String> _deltas(List<AgentModelEvent> events) => <String>[
  for (final event in events)
    if (event is AgentModelTextDelta) event.delta,
];

Future<List<AgentModelEvent>> _collect(Stream<AgentModelEvent> stream) =>
    stream.toList();

void _expectSingleTerminal(List<AgentModelEvent> events) {
  expect(events.where(_isTerminal).length, 1);
  expect(_isTerminal(events.last), isTrue);
}

void main() {
  group('route, capabilities and availability', () {
    test('route helper matches the pinned catalog model', () {
      final route = localOfficialModelRoute(modelRevision: 3);
      expect(route.backend, AgentModelBackend.local);
      expect(route.providerId, 'local');
      expect(route.modelId, 'qwen2.5-0.5b-q4km');
      expect(route.modelRevision, 3);
      expect(route.credentialRef, isNull);
      expect(route.capabilities.text, isTrue);
      expect(route.capabilities.streaming, isTrue);
      expect(route.capabilities.toolCalls, isTrue);
      expect(route.capabilities.contextTokens, 2048);
      expect(route.capabilities.maxOutputTokens, 512);
      expect(
        route.capabilities.template,
        AgentModelCapabilities.qwenToolTemplate,
      );
      final catalog = localModelCatalog.single;
      expect(catalog.id, localOfficialModelId);
      expect(catalog.contextSize, localOfficialModelContextTokens);
      expect(catalog.id, route.modelId);
      expect(localOfficialModelSpec.id, catalog.id);
      expect(localOfficialModelSpec.sha256, catalog.sha256);
    });

    test('isAvailable requires local route, qwen template, catalog model and selected/installed/supported runtime', () async {
      final runtime = _FakeRuntime();
      final backend = LocalEngineOfficialModelBackend(runtime: runtime);
      addTearDown(backend.close);
      expect(await backend.isAvailable(localOfficialModelRoute()), isTrue);
      expect(runtime.ensureReadyCalls, 1);

      final byok = AgentModelRoute.byok(
        providerId: 'openai-main',
        modelId: 'gpt-4o-mini',
        modelRevision: 1,
        capabilities: localOfficialModelCapabilities(),
        credentialRef: 'provider-config:openai-main',
      );
      expect(await backend.isAvailable(byok), isFalse);

      final otherModel = localOfficialModelRoute(modelId: 'other-local-model');
      expect(await backend.isAvailable(otherModel), isFalse);

      final openAiTemplate = AgentModelRoute.local(
        modelId: _model,
        modelRevision: 1,
        capabilities: localOfficialModelCapabilities().copyWith(
          template: AgentModelCapabilities.openAiTemplate,
        ),
      );
      expect(await backend.isAvailable(openAiTemplate), isFalse);

      runtime.selected = false;
      expect(await backend.isAvailable(localOfficialModelRoute()), isFalse);
      runtime.selected = true;
      runtime.installed = false;
      expect(await backend.isAvailable(localOfficialModelRoute()), isFalse);
      runtime.installed = true;
      runtime.supported = false;
      expect(await backend.isAvailable(localOfficialModelRoute()), isFalse);
      runtime.supported = true;
      runtime.ensureReadyThrows = true;
      expect(await backend.isAvailable(localOfficialModelRoute()), isFalse);
      runtime.ensureReadyThrows = false;
      expect(await backend.isAvailable(localOfficialModelRoute()), isTrue);

      backend.close();
      expect(await backend.isAvailable(localOfficialModelRoute()), isFalse);
    });
  });

  group('streaming turns', () {
    test(
      'streams Chinese deltas split across chunks then one Completed(stop)',
      () async {
        final runtime = _FakeRuntime();
        final backend = LocalEngineOfficialModelBackend(runtime: runtime);
        addTearDown(backend.close);
        runtime.enqueueChunks(<String>['你好', '，', '世界', '！']);
        final request = _request();
        final events = await _collect(
          backend.complete(request, route: localOfficialModelRoute()),
        );
        _expectSingleTerminal(events);
        expect(_deltas(events).join(), '你好，世界！');
        expect(events.whereType<AgentModelTextDelta>(), hasLength(4));
        final completed = events.last as AgentModelCompleted;
        expect(completed.result.text, '你好，世界！');
        expect(completed.result.toolCalls, isEmpty);
        expect(completed.result.finishReason, AgentModelFinishReason.stop);
        expect(completed.result.usage, isNotNull);

        final call = runtime.calls.single;
        const template = Qwen25HermesTemplate();
        expect(
          formatLocalChatMl(call.messages),
          template.renderPrompt(request),
        );
        expect(call.maxTokens, 64);
        expect(call.temperature, 0);
        expect(call.timeout, const Duration(seconds: 60));
        expect(call.maxReplyBytes, 64 * 1024);
        // Usage is the documented approximate estimate from the injected
        // counter (UTF-8 bytes / 4), not a Qwen tokenizer count.
        const counter = ApproximateLocalTokenCounter();
        final prompt = template.renderPrompt(request);
        expect(completed.result.usage!.promptTokens, counter.count(prompt) + 8);
        expect(
          completed.result.usage!.completionTokens,
          counter.count('你好，世界！'),
        );
        expect(
          completed.result.usage!.totalTokens,
          completed.result.usage!.promptTokens! +
              completed.result.usage!.completionTokens!,
        );
      },
    );

    test(
      'tool call output yields a generated stable ID and no markup text',
      () async {
        final runtime = _FakeRuntime();
        final persistence = InMemoryOfficialLocalToolCallLedgerPersistence();
        final ledger = await OfficialLocalToolCallLedger.load(persistence);
        final backend = LocalEngineOfficialModelBackend(
          runtime: runtime,
          ledger: ledger,
          taskId: 'task-backend-01',
        );
        addTearDown(backend.close);
        runtime.enqueue(
          '<tool_call>\n'
          '{"name": "read_file", "arguments": {"fileId": "note-01"}}\n'
          '</tool_call>',
          chunkSize: 9,
        );
        final events = await _collect(
          backend.complete(
            _request(tools: <AgentModelTool>[_readFileTool()]),
            route: localOfficialModelRoute(),
          ),
        );
        _expectSingleTerminal(events);
        expect(_deltas(events), isEmpty);
        final completed = events.last as AgentModelCompleted;
        expect(completed.result.finishReason, AgentModelFinishReason.toolCalls);
        expect(completed.result.text, '');
        final call = completed.result.toolCalls.single;
        final hash = sha256
            .convert(utf8.encode('task-backend-01'))
            .toString()
            .substring(0, 8);
        expect(call.id, 'call_qwen_${hash}_t0_0');
        expect(call.name, 'read_file');
        expect(call.argumentsJson, '{"fileId":"note-01"}');
        final record = ledger.lookupById(call.id)!;
        expect(record.taskId, 'task-backend-01');
        expect(record.turnIndex, 0);
        expect(record.callIndex, 0);
        expect(record.toolName, 'read_file');
        expect(persistence.saveCalls, 1);

        // A retry of the same logical turn reuses the same ID.
        backend.bindTask('task-backend-01');
        runtime.enqueue(
          '<tool_call>\n'
          '{"name": "read_file", "arguments": {"fileId": "note-01"}}\n'
          '</tool_call>',
        );
        final retry = await _collect(
          backend.complete(
            _request(tools: <AgentModelTool>[_readFileTool()]),
            route: localOfficialModelRoute(),
          ),
        );
        expect(
          (retry.last as AgentModelCompleted).result.toolCalls.single.id,
          call.id,
        );
        expect(
          persistence.saveCalls,
          1,
          reason: 'reused mapping is not re-saved',
        );
      },
    );

    test(
      'intermediate text and multiple calls stream only text outside blocks',
      () async {
        final runtime = _FakeRuntime();
        final backend = LocalEngineOfficialModelBackend(
          runtime: runtime,
          taskId: 'task-backend-02',
        );
        addTearDown(backend.close);
        runtime.enqueue(
          '好的，先读取。\n'
          '<tool_call>\n{"name": "read_file", "arguments": {"fileId": "note-01"}}\n</tool_call>\n'
          '然后创建文档。\n'
          '<tool_call>\n{"name": "create_document", "arguments": {"title": "周报", "paragraphs": [{"text": "内容", "style": "body"}]}}\n</tool_call>',
          chunkSize: 5,
        );
        final events = await _collect(
          backend.complete(
            _request(
              tools: <AgentModelTool>[_readFileTool(), _createDocumentTool()],
              maxOutputTokens: 256,
            ),
            route: localOfficialModelRoute(),
          ),
        );
        _expectSingleTerminal(events);
        expect(_deltas(events).join(), '好的，先读取。\n然后创建文档。');
        for (final delta in _deltas(events)) {
          expect(delta, isNot(contains('<tool_call>')));
          expect(delta, isNot(contains('</tool_call>')));
          expect(delta, isNot(contains('"name"')));
        }
        final completed = events.last as AgentModelCompleted;
        expect(completed.result.text, '好的，先读取。\n然后创建文档。');
        expect(completed.result.finishReason, AgentModelFinishReason.toolCalls);
        expect(
          completed.result.toolCalls.map((call) => call.name).toList(),
          <String>['read_file', 'create_document'],
        );
        expect(completed.result.toolCalls[0].id, endsWith('_t0_0'));
        expect(completed.result.toolCalls[1].id, endsWith('_t0_1'));
        expect(
          completed.result.toolCalls[0].id,
          isNot(completed.result.toolCalls[1].id),
        );
      },
    );

    test(
      'trims history to fit the budget before rendering the prompt',
      () async {
        final runtime = _FakeRuntime();
        final backend = LocalEngineOfficialModelBackend(
          runtime: runtime,
          taskId: 'task-backend-trim',
        );
        addTearDown(backend.close);
        runtime.enqueue('好<|im_end|>');
        final request = _request(
          tools: <AgentModelTool>[_readFileTool()],
          messages: <AgentModelMessage>[
            AgentModelMessage.system(_persona),
            AgentModelMessage.user('旧问题。'),
            AgentModelMessage.assistant(_repeat('旧回答。', 800)),
            AgentModelMessage.user('当前任务：读取 note-01。'),
            AgentModelMessage.assistant(
              '',
              toolCalls: <AgentToolCall>[
                AgentToolCall(
                  id: 'call_fixture_0',
                  name: 'read_file',
                  argumentsJson: '{"fileId":"note-01"}',
                ),
              ],
            ),
            AgentModelMessage.tool(
              toolCallId: 'call_fixture_0',
              name: 'read_file',
              content: '会议纪要：周五发布。',
            ),
          ],
        );
        final events = await _collect(
          backend.complete(request, route: localOfficialModelRoute()),
        );
        final completed = events.last as AgentModelCompleted;
        expect(completed.result.text, '好');
        final sent = runtime.calls.single.messages;
        expect(sent.map((message) => message.role).toList(), <String>[
          'system',
          'user',
          'assistant',
          'user',
        ]);
        final prompt = formatLocalChatMl(sent);
        expect(prompt, isNot(contains('旧回答。')));
        expect(prompt, contains('当前任务：读取 note-01。'));
        expect(
          prompt,
          contains('<tool_response>\n会议纪要：周五发布。\n</tool_response>'),
        );
        expect(prompt, contains('<tool_call>'));
        expect(prompt.endsWith('<|im_start|>assistant\n'), isTrue);
        expect(
          completed.result.usage!.promptTokens,
          lessThanOrEqualTo(2048 - 64),
        );
      },
    );
  });

  group('error mapping and degradation', () {
    test('engine failure kinds map to sanitized terminal events', () async {
      final cases = <(LocalModelEngineFailure, AgentModelFailure?, String?)>[
        (
          LocalModelEngineFailure.notLoaded,
          AgentModelFailure.unsupported,
          'local_model_unavailable',
        ),
        (
          LocalModelEngineFailure.unavailable,
          AgentModelFailure.unsupported,
          'local_model_unavailable',
        ),
        (
          LocalModelEngineFailure.disposed,
          AgentModelFailure.unavailable,
          'local_model_disposed',
        ),
        (
          LocalModelEngineFailure.busy,
          AgentModelFailure.unavailable,
          'local_model_busy',
        ),
        (
          LocalModelEngineFailure.invalidModel,
          AgentModelFailure.unsupported,
          'local_model_invalid',
        ),
        (
          LocalModelEngineFailure.invalidInput,
          AgentModelFailure.invalidInput,
          'local_invalid_input',
        ),
        (
          LocalModelEngineFailure.timeout,
          AgentModelFailure.timeout,
          'local_timeout',
        ),
        (
          LocalModelEngineFailure.invalidResponse,
          AgentModelFailure.invalidResponse,
          'local_invalid_response',
        ),
        (LocalModelEngineFailure.cancelled, null, null),
      ];
      for (final entry in cases) {
        final runtime = _FakeRuntime();
        final backend = LocalEngineOfficialModelBackend(runtime: runtime);
        addTearDown(backend.close);
        runtime.enqueue('', error: LocalModelEngineException(entry.$1));
        final events = await _collect(
          backend.complete(_request(), route: localOfficialModelRoute()),
        );
        _expectSingleTerminal(events);
        if (entry.$2 == null) {
          expect(
            events.last,
            isA<AgentModelCancelled>(),
            reason: '${entry.$1}',
          );
        } else {
          final failed = events.last as AgentModelFailed;
          expect(failed.failure, entry.$2, reason: '${entry.$1}');
          expect(failed.code, entry.$3, reason: '${entry.$1}');
          expect(failed.toString(), isNot(contains(_persona)));
        }
      }
    });

    test('malformed or unclosed tool calls are explicit and never complete', () async {
      final cases = <(String, AgentModelFailure?, String?)>[
        (
          '<tool_call>{"name": "read_file", "arguments": {"fileId": "note-01"}}',
          AgentModelFailure.truncated,
          'unclosed_tool_call',
        ),
        (
          '<tool_call>\n{"name": "read_file", "arguments": {"fileId": "note-01"}\n</tool_call>',
          AgentModelFailure.toolArgumentsInvalid,
          'tool_arguments_malformed',
        ),
        (
          '<tool_call>\n{"name": "delete_file", "arguments": {}}\n</tool_call>',
          AgentModelFailure.toolUnregistered,
          'tool_unregistered',
        ),
        (
          '<tool_call>\n{"name": "read_file", "arguments": {"fileId": 42}}\n</tool_call>',
          AgentModelFailure.toolArgumentsInvalid,
          'tool_arguments_schema',
        ),
        (
          '<tool_call>\n{"name": "read_file", "arguments": {"fileId": "note-01"}}\n</tool_call>\n</tool_call>',
          AgentModelFailure.invalidResponse,
          'stray_tool_close',
        ),
        ('<|im_end|>', AgentModelFailure.invalidResponse, 'empty_output'),
      ];
      for (final entry in cases) {
        final runtime = _FakeRuntime();
        final backend = LocalEngineOfficialModelBackend(
          runtime: runtime,
          taskId: 'task-failure',
        );
        addTearDown(backend.close);
        runtime.enqueue(entry.$1, chunkSize: 7);
        final events = await _collect(
          backend.complete(
            _request(tools: <AgentModelTool>[_readFileTool()]),
            route: localOfficialModelRoute(),
          ),
        );
        _expectSingleTerminal(events);
        final failed = events.last as AgentModelFailed;
        expect(failed.failure, entry.$2, reason: entry.$1);
        expect(failed.code, entry.$3, reason: entry.$1);
        expect(
          failed.finishReason,
          entry.$2 == AgentModelFailure.truncated
              ? AgentModelFinishReason.length
              : null,
        );
        expect(
          backend.ledger.records,
          isEmpty,
          reason: 'no ID allocated on failure',
        );
      }
    });

    test('runtime unavailability is explicit local_model_unavailable without opening the engine', () async {
      for (final mutate in <void Function(_FakeRuntime)>[
        (runtime) => runtime.selected = false,
        (runtime) => runtime.installed = false,
        (runtime) => runtime.supported = false,
      ]) {
        final runtime = _FakeRuntime();
        mutate(runtime);
        final backend = LocalEngineOfficialModelBackend(runtime: runtime);
        addTearDown(backend.close);
        final events = await _collect(
          backend.complete(_request(), route: localOfficialModelRoute()),
        );
        _expectSingleTerminal(events);
        final failed = events.last as AgentModelFailed;
        expect(failed.failure, AgentModelFailure.unsupported);
        expect(failed.code, 'local_model_unavailable');
        expect(runtime.calls, isEmpty);
      }
    });

    test(
      'budget and output-cap violations fail before opening the engine',
      () async {
        final runtime = _FakeRuntime();
        final backend = LocalEngineOfficialModelBackend(runtime: runtime);
        addTearDown(backend.close);
        final overContext = await _collect(
          backend.complete(
            _request(
              messages: <AgentModelMessage>[
                AgentModelMessage.system(_repeat('P', 8000)),
                AgentModelMessage.user('你好。'),
              ],
            ),
            route: localOfficialModelRoute(),
          ),
        );
        _expectSingleTerminal(overContext);
        final failed = overContext.last as AgentModelFailed;
        expect(failed.failure, AgentModelFailure.budgetExceeded);
        expect(failed.code, 'context_budget_exceeded');
        expect(runtime.calls, isEmpty);

        final overOutput = await _collect(
          backend.complete(
            _request(maxOutputTokens: 513),
            route: localOfficialModelRoute(),
          ),
        );
        _expectSingleTerminal(overOutput);
        final cap = overOutput.last as AgentModelFailed;
        expect(cap.failure, AgentModelFailure.budgetExceeded);
        expect(cap.code, 'max_output_tokens_exceeded');
        expect(runtime.calls, isEmpty);
      },
    );

    test(
      'route/model/temperature/tool-capability mismatches fail explicitly',
      () async {
        final runtime = _FakeRuntime();
        final backend = LocalEngineOfficialModelBackend(runtime: runtime);
        addTearDown(backend.close);

        final wrongModel = await _collect(
          backend.complete(
            _request(model: 'other-model'),
            route: localOfficialModelRoute(),
          ),
        );
        var failed = wrongModel.last as AgentModelFailed;
        expect(failed.failure, AgentModelFailure.invalidInput);
        expect(failed.code, 'model_mismatch');

        final warm = await _collect(
          backend.complete(
            _request(temperature: 0.7),
            route: localOfficialModelRoute(),
          ),
        );
        failed = warm.last as AgentModelFailed;
        expect(failed.failure, AgentModelFailure.unsupported);
        expect(failed.code, 'temperature_unsupported');

        final noToolsRoute = localOfficialModelRoute(toolCalls: false);
        final tools = await _collect(
          backend.complete(
            _request(tools: <AgentModelTool>[_readFileTool()]),
            route: noToolsRoute,
          ),
        );
        failed = tools.last as AgentModelFailed;
        expect(failed.failure, AgentModelFailure.unsupported);
        expect(failed.code, 'tool_calls_unsupported');

        final openAiTemplateRoute = localOfficialModelRoute().copyWith(
          capabilities: localOfficialModelCapabilities().copyWith(
            template: AgentModelCapabilities.openAiTemplate,
          ),
        );
        final templateMismatch = await _collect(
          backend.complete(_request(), route: openAiTemplateRoute),
        );
        failed = templateMismatch.last as AgentModelFailed;
        expect(failed.failure, AgentModelFailure.unsupported);
        expect(failed.code, 'local_template_unsupported');

        final byok = AgentModelRoute.byok(
          providerId: 'openai-main',
          modelId: 'gpt-4o-mini',
          modelRevision: 1,
          capabilities: localOfficialModelCapabilities(),
          credentialRef: 'provider-config:openai-main',
        );
        final byokRoute = await _collect(
          backend.complete(_request(model: 'gpt-4o-mini'), route: byok),
        );
        failed = byokRoute.last as AgentModelFailed;
        expect(failed.failure, AgentModelFailure.unsupported);
        expect(failed.code, 'local_route_required');
        expect(runtime.calls, isEmpty);
      },
    );

    test(
      'a runtime that throws before streaming maps to an explicit failure',
      () async {
        final runtime = _FakeRuntime()..streamChatThrows = true;
        final backend = LocalEngineOfficialModelBackend(runtime: runtime);
        addTearDown(backend.close);
        final events = await _collect(
          backend.complete(_request(), route: localOfficialModelRoute()),
        );
        _expectSingleTerminal(events);
        final failed = events.last as AgentModelFailed;
        expect(failed.failure, AgentModelFailure.unsupported);
        expect(failed.code, 'local_model_unavailable');
      },
    );
  });

  group('cancellation, busy and close', () {
    test(
      'cancel mid-stream ends with AgentModelCancelled and a fresh turn works',
      () async {
        final runtime = _FakeRuntime();
        final backend = LocalEngineOfficialModelBackend(
          runtime: runtime,
          taskId: 'task-cancel',
        );
        addTearDown(backend.close);
        final hold = Completer<void>();
        runtime.enqueueChunks(<String>['部分输出'], hold: hold);
        final events = <AgentModelEvent>[];
        final done = Completer<void>();
        backend
            .complete(_request(), route: localOfficialModelRoute())
            .listen(events.add, onDone: done.complete);
        await pumpEventQueue();
        expect(_deltas(events).join(), '部分输出');
        await backend.cancel();
        await done.future.timeout(const Duration(seconds: 5));
        _expectSingleTerminal(events);
        expect(events.last, isA<AgentModelCancelled>());
        expect(events.whereType<AgentModelCompleted>(), isEmpty);
        expect(runtime.cancelCalls, greaterThanOrEqualTo(1));

        // A late completion from the old generation must not surface.
        hold.complete();
        await pumpEventQueue();
        expect(events.last, isA<AgentModelCancelled>());

        // A fresh turn after cancellation works end to end.
        runtime.enqueue('重新开始<|im_end|>');
        final fresh = await _collect(
          backend.complete(_request(), route: localOfficialModelRoute()),
        );
        _expectSingleTerminal(fresh);
        final completed = fresh.last as AgentModelCompleted;
        expect(completed.result.text, '重新开始');
        expect(completed.result.finishReason, AgentModelFinishReason.stop);
      },
    );

    test(
      'consumer cancellation aborts the engine and leaves the backend reusable',
      () async {
        final runtime = _FakeRuntime();
        final backend = LocalEngineOfficialModelBackend(runtime: runtime);
        addTearDown(backend.close);
        final hold = Completer<void>();
        runtime.enqueueChunks(<String>['半截'], hold: hold);
        final events = <AgentModelEvent>[];
        final subscription = backend
            .complete(_request(), route: localOfficialModelRoute())
            .listen(events.add);
        await pumpEventQueue();
        expect(_deltas(events).join(), '半截');
        await subscription.cancel();
        await pumpEventQueue();
        expect(runtime.cancelCalls, greaterThanOrEqualTo(1));
        expect(events.whereType<AgentModelCompleted>(), isEmpty);
        hold.complete();
        await pumpEventQueue();

        runtime.enqueue('第二次<|im_end|>');
        final fresh = await _collect(
          backend.complete(_request(), route: localOfficialModelRoute()),
        );
        expect((fresh.last as AgentModelCompleted).result.text, '第二次');
      },
    );

    test('a concurrent turn is rejected as busy; close terminates and rejects later turns', () async {
      final runtime = _FakeRuntime();
      final backend = LocalEngineOfficialModelBackend(
        runtime: runtime,
        taskId: 'task-busy',
      );
      final hold = Completer<void>();
      runtime.enqueueChunks(<String>['第一轮'], hold: hold);
      final events = <AgentModelEvent>[];
      final done = Completer<void>();
      backend
          .complete(_request(), route: localOfficialModelRoute())
          .listen(events.add, onDone: done.complete);
      await pumpEventQueue();
      final busy = await _collect(
        backend.complete(_request(), route: localOfficialModelRoute()),
      );
      _expectSingleTerminal(busy);
      final busyFailed = busy.last as AgentModelFailed;
      expect(busyFailed.failure, AgentModelFailure.unavailable);
      expect(busyFailed.code, 'local_model_busy');
      expect(runtime.calls, hasLength(1));
      await backend.cancel();
      await done.future.timeout(const Duration(seconds: 5));
      expect(events.last, isA<AgentModelCancelled>());

      final hold2 = Completer<void>();
      runtime.enqueueChunks(<String>['第二轮'], hold: hold2);
      final events2 = <AgentModelEvent>[];
      final done2 = Completer<void>();
      backend
          .complete(_request(), route: localOfficialModelRoute())
          .listen(events2.add, onDone: done2.complete);
      await pumpEventQueue();
      backend.close();
      await done2.future.timeout(const Duration(seconds: 5));
      _expectSingleTerminal(events2);
      expect(events2.last, isA<AgentModelCancelled>());
      await pumpEventQueue();
      expect(runtime.cancelCalls, greaterThanOrEqualTo(1));
      expect(runtime.closeCalls, 1);

      final afterClose = await _collect(
        backend.complete(_request(), route: localOfficialModelRoute()),
      );
      _expectSingleTerminal(afterClose);
      final closed = afterClose.last as AgentModelFailed;
      expect(closed.failure, AgentModelFailure.unavailable);
      expect(closed.code, 'backend_closed');
    });
  });

  group('task ids and usage', () {
    test('explicit task override and fallback task id drive call IDs', () async {
      final runtime = _FakeRuntime();
      final backend = LocalEngineOfficialModelBackend(runtime: runtime);
      addTearDown(backend.close);
      final request = _request(tools: <AgentModelTool>[_readFileTool()]);
      final fallback = qwen25FallbackTaskId(request);
      final fallbackHash = sha256
          .convert(utf8.encode(fallback))
          .toString()
          .substring(0, 8);
      final output =
          '<tool_call>\n{"name": "read_file", "arguments": {"fileId": "note-01"}}\n</tool_call>';
      runtime.enqueue(output);
      final byFallback = await _collect(
        backend.complete(request, route: localOfficialModelRoute()),
      );
      expect(
        (byFallback.last as AgentModelCompleted).result.toolCalls.single.id,
        'call_qwen_${fallbackHash}_t0_0',
      );
      runtime.enqueue(output);
      final explicit = await _collect(
        backend.completeForTask(
          request,
          route: localOfficialModelRoute(),
          taskId: 'task-explicit-9',
          turnIndex: 4,
        ),
      );
      final explicitHash = sha256
          .convert(utf8.encode('task-explicit-9'))
          .toString()
          .substring(0, 8);
      expect(
        (explicit.last as AgentModelCompleted).result.toolCalls.single.id,
        'call_qwen_${explicitHash}_t4_0',
      );
      // Two calls in the same turn get distinct indexes and unique IDs.
      runtime.enqueue(
        '<tool_call>\n{"name": "read_file", "arguments": {"fileId": "note-01"}}\n</tool_call>\n'
        '<tool_call>\n{"name": "read_file", "arguments": {"fileId": "note-02"}}\n</tool_call>',
      );
      final pair = await _collect(
        backend.completeForTask(
          request,
          route: localOfficialModelRoute(),
          taskId: 'task-explicit-9',
          turnIndex: 5,
        ),
      );
      final ids = (pair.last as AgentModelCompleted).result.toolCalls
          .map((call) => call.id)
          .toList();
      expect(ids, <String>[
        'call_qwen_${explicitHash}_t5_0',
        'call_qwen_${explicitHash}_t5_1',
      ]);
      expect(backend.ledger.records, hasLength(4));
      expect(backend.ledger.lookupById(ids[1])?.toolName, 'read_file');
    });

    test(
      'invalid explicit task ids and turn indexes fail explicitly',
      () async {
        final runtime = _FakeRuntime();
        final backend = LocalEngineOfficialModelBackend(runtime: runtime);
        addTearDown(backend.close);
        final request = _request();
        final badTask = await _collect(
          backend.completeForTask(
            request,
            route: localOfficialModelRoute(),
            taskId: 'bad\ntask',
          ),
        );
        var failed = badTask.last as AgentModelFailed;
        expect(failed.failure, AgentModelFailure.invalidInput);
        expect(failed.code, 'task_id_invalid');
        final badTurn = await _collect(
          backend.completeForTask(
            request,
            route: localOfficialModelRoute(),
            taskId: 'task-ok',
            turnIndex: -1,
          ),
        );
        failed = badTurn.last as AgentModelFailed;
        expect(failed.failure, AgentModelFailure.invalidInput);
        expect(failed.code, 'turn_index_invalid');
        expect(runtime.calls, isEmpty);
        expect(() => backend.bindTask(''), throwsA(isA<ArgumentError>()));
        expect(backend.taskId, isNull);
      },
    );
  });
}
