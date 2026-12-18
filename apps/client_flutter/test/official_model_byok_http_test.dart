// R3/G3c router + real BYOK direct HTTP/SSE through the production
// AgentModelOnlineAdapter: real loopback HttpServer + HttpOverrides transport,
// no host, no ambient proxy, no fallback. Covers success, tool-call fragments,
// tool-result back-fill (role=tool + tool_call_id), non-200, timeout, cancel,
// and revocation during an in-flight stream.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/features/official_agent/official_local_material.dart';
import 'package:client_flutter/features/official_agent/official_model_binding.dart';
import 'package:client_flutter/features/official_agent/official_model_online_port.dart';
import 'package:client_flutter/features/official_agent/official_model_router.dart';
import 'package:client_flutter/net/agent_model_online.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/agent_model.dart';

const _owner = 'owner-1';
const _ai = 'ai-1';
const _apiKey = 'byok-router-fixture-key';
const _endpointText = 'https://provider.example.test/v1/chat/completions';

AgentModelRoute _byokRoute() => AgentModelRoute.byok(
  providerId: 'openai-main',
  modelId: 'gpt-4o-mini',
  modelRevision: 1,
  capabilities: AgentModelCapabilities(
    text: true,
    streaming: true,
    toolCalls: true,
    contextTokens: 128000,
    maxOutputTokens: 4096,
    template: AgentModelCapabilities.openAiTemplate,
  ),
  credentialRef: 'provider-config:openai-main',
);

final _readTool = AgentModelTool(
  name: 'read_file',
  description: '读取受限目录文件',
  inputSchema: <String, Object?>{
    'type': 'object',
    'properties': <String, Object?>{
      'fileId': <String, Object?>{'type': 'string'},
    },
    'required': <Object?>['fileId'],
    'additionalProperties': false,
  },
);

final class _Resolver implements OfficialModelCredentialResolver {
  int calls = 0;

  @override
  Future<OfficialModelCredential?> resolve(AgentModelRoute route) async {
    calls++;
    return OfficialModelCredential(
      endpoint: Uri.parse(_endpointText),
      apiKey: _apiKey,
    );
  }
}

final class _NoopLocal implements OfficialLocalModelBackend {
  int calls = 0;

  @override
  Future<bool> isAvailable(AgentModelRoute route) async => true;

  @override
  Stream<AgentModelEvent> complete(
    AgentModelRequest request, {
    required AgentModelRoute route,
  }) {
    calls++;
    return const Stream<AgentModelEvent>.empty();
  }

  @override
  Future<void> cancel() async {}

  @override
  void close() {}
}

Future<HttpServer> _serve(Future<void> Function(HttpRequest) handler) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => server.close(force: true));
  server.listen(handler);
  return server;
}

Future<void> _sse(HttpResponse response, List<String> frames) async {
  response.headers.contentType = ContentType(
    'text',
    'event-stream',
    charset: 'utf-8',
  );
  for (final frame in frames) {
    response.write(frame);
    await response.flush();
  }
  await response.close();
}

String _delta(Map<String, Object?> delta, {String? finish}) =>
    'data: ${jsonEncode(<String, Object?>{
      'choices': <Object?>[
        <String, Object?>{'delta': delta, 'finish_reason': finish},
      ],
    })}\n\n';

final class _LoopbackTransport extends HttpOverrides {
  _LoopbackTransport(this.server);

  final HttpServer server;

  Future<T> run<T>(Future<T> Function() action) =>
      HttpOverrides.runWithHttpOverrides(action, this);

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)
        ..connectionFactory = (uri, proxyHost, proxyPort) {
          if (proxyHost != null || proxyPort != null) {
            throw StateError('Unexpected ambient proxy');
          }
          return Socket.startConnect(InternetAddress.loopbackIPv4, server.port);
        };

  @override
  String findProxyFromEnvironment(Uri url, Map<String, String>? environment) =>
      'PROXY 127.0.0.1:1';
}

final class _Harness {
  _Harness(this.router, this.store, this.local, this.resolver);

  final OfficialModelRouter router;
  final LocalAgentMaterialStore store;
  final _NoopLocal local;
  final _Resolver resolver;

  OfficialModelBinding ready() {
    final pairs = <AgentModelPair>[
      (providerId: 'openai-main', modelId: 'gpt-4o-mini'),
    ];
    router.authorizeModels(
      ownerAccountId: _owner,
      aiAccountId: _ai,
      pairs: pairs,
    );
    return router.selectModel(
      ownerAccountId: _owner,
      aiAccountId: _ai,
      route: _byokRoute(),
    );
  }
}

Future<_Harness> _harness({
  AgentModelOnlineAdapter? adapter,
  bool useDefaultAdapter = true,
}) async {
  final store = await LocalAgentMaterialStore.load(
    InMemoryLocalAgentMaterialPersistence(),
  );
  store.upsertProfile(
    LocalAgentProfile.local(
      ownerAccountId: _owner,
      aiAccountId: _ai,
      aiDisplayName: '小鲸',
      persona: LocalPersonaSnapshot.fromText(version: 1, text: 'P0：测试'),
    ),
    nowMs: 1000,
  );
  store.setAuthorization(
    LocalAgentAuthorization.local(
      ownerAccountId: _owner,
      aiAccountId: _ai,
      conversationId: 'conv-1',
      grantEnabled: true,
      grantRevision: 1,
    ),
    nowMs: 1000,
  );
  final local = _NoopLocal();
  final resolver = _Resolver();
  final router = OfficialModelRouter(
    store: store,
    localBackend: local,
    credentials: resolver,
    online: useDefaultAdapter
        ? OfficialModelOnlineAdapter(adapter: adapter)
        : null,
    runtimeGeneration: 1,
    now: () => DateTime.fromMillisecondsSinceEpoch(2000, isUtc: true),
  );
  return _Harness(router, store, local, resolver);
}

AgentModelRequest _request({
  List<AgentModelMessage>? messages,
  List<AgentModelTool> tools = const <AgentModelTool>[],
  bool stream = true,
}) => AgentModelRequest(
  model: 'gpt-4o-mini',
  messages:
      messages ??
      <AgentModelMessage>[
        AgentModelMessage.system('你是助手'),
        AgentModelMessage.user('读一下 fixture-note-01'),
      ],
  tools: tools,
  maxOutputTokens: 256,
  stream: stream,
);

void main() {
  test('streams text and tool calls over real HTTP/SSE, then back-fills results', () async {
    final bodies = <Map<String, Object?>>[];
    final headers = <HttpHeaders>[];
    final server = await _serve((request) async {
      headers.add(request.headers);
      final body = jsonDecode(
        await utf8.decoder.bind(request).join(),
      ) as Map<String, Object?>;
      bodies.add(body);
      if (bodies.length == 1) {
        await _sse(request.response, <String>[
          _delta(<String, Object?>{'role': 'assistant', 'content': '先读文件。'}),
          _delta(<String, Object?>{
            'tool_calls': <Object?>[
              <String, Object?>{
                'index': 0,
                'id': 'call_http_1',
                'type': 'function',
                'function': <String, Object?>{
                  'name': 'read_',
                  'arguments': '{"fileId":',
                },
              },
            ],
          }),
          _delta(<String, Object?>{
            'tool_calls': <Object?>[
              <String, Object?>{
                'index': 0,
                'function': <String, Object?>{
                  'name': 'file',
                  'arguments': '"fixture-note-01"}',
                },
              },
            ],
          }),
          _delta(<String, Object?>{}, finish: 'tool_calls'),
          'data: [DONE]\n\n',
        ]);
      } else {
        await _sse(request.response, <String>[
          _delta(<String, Object?>{'role': 'assistant', 'content': '笔记说：'}),
          _delta(<String, Object?>{'content': '今天晴。'}),
          _delta(<String, Object?>{}, finish: 'stop'),
          'data: [DONE]\n\n',
        ]);
      }
    });
    final transport = _LoopbackTransport(server);
    await transport.run(() async {
      final h = await _harness();
      addTearDown(h.router.close);
      final binding = h.ready();

      // Round 1: single turn, tool call fragments are aggregated.
      final round1 = await h.router
          .complete(
            ownerAccountId: _owner,
            aiAccountId: _ai,
            authGeneration: binding.authGeneration,
            modelRevision: binding.modelRevision,
            runtimeGeneration: 1,
            requestId: 'req-http-1',
            request: _request(tools: [_readTool]),
          )
          .toList();
      final completed1 = round1.whereType<AgentModelCompleted>().single.result;
      expect(completed1.finishReason, AgentModelFinishReason.toolCalls);
      expect(completed1.toolCalls.single.id, 'call_http_1');
      expect(completed1.toolCalls.single.name, 'read_file');
      expect(
        completed1.toolCalls.single.argumentsJson,
        '{"fileId":"fixture-note-01"}',
      );
      // Intermediate text accompanying tool calls is surfaced as deltas but is
      // not a final answer; the runtime decides the next step.
      expect(completed1.text, '先读文件。');
      expect(
        round1.whereType<AgentModelTextDelta>().map((e) => e.delta).join(),
        '先读文件。',
      );

      // Runtime executes the tool and back-fills the result as role=tool.
      final toolMessage = AgentToolResult(
        toolCallId: completed1.toolCalls.single.id,
        name: 'read_file',
        content: '{"text":"今天晴。"}',
      ).toMessage();

      // Round 2: final answer with the tool result in the request.
      final round2 = await h.router
          .complete(
            ownerAccountId: _owner,
            aiAccountId: _ai,
            authGeneration: binding.authGeneration,
            modelRevision: binding.modelRevision,
            runtimeGeneration: 1,
            requestId: 'req-http-2',
            request: _request(
              tools: [_readTool],
              messages: <AgentModelMessage>[
                AgentModelMessage.system('你是助手'),
                AgentModelMessage.user('读一下 fixture-note-01'),
                AgentModelMessage.assistant(
                  completed1.text,
                  toolCalls: completed1.toolCalls,
                ),
                toolMessage,
              ],
            ),
          )
          .toList();
      final completed2 = round2.whereType<AgentModelCompleted>().single.result;
      expect(completed2.finishReason, AgentModelFinishReason.stop);
      expect(completed2.text, '笔记说：今天晴。');
      final text = round2
          .whereType<AgentModelTextDelta>()
          .map((e) => e.delta)
          .join();
      expect(text, '笔记说：今天晴。');

      // Both requests were real HTTPS-shaped POSTs to the single loopback
      // provider endpoint with the resolved BYOK credential.
      expect(bodies, hasLength(2));
      expect(bodies.every((b) => b['model'] == 'gpt-4o-mini'), isTrue);
      expect(bodies.every((b) => b['stream'] == true), isTrue);
      expect(bodies.first['tool_choice'], 'auto');
      expect(bodies.first.containsKey('tools'), isTrue);
      expect(
        headers.every((h) => h.value('authorization') == 'Bearer $_apiKey'),
        isTrue,
      );
      final secondMessages = bodies.last['messages']! as List<Object?>;
      expect(secondMessages[2], <String, Object?>{
        'role': 'assistant',
        'content': '先读文件。',
        'tool_calls': <Object?>[
          <String, Object?>{
            'id': 'call_http_1',
            'type': 'function',
            'function': <String, Object?>{
              'name': 'read_file',
              'arguments': '{"fileId":"fixture-note-01"}',
            },
          },
        ],
      });
      expect(secondMessages.last, <String, Object?>{
        'role': 'tool',
        'content': '{"text":"今天晴。"}',
        'tool_call_id': 'call_http_1',
        'name': 'read_file',
      });
      expect(h.local.calls, 0);
      expect(h.resolver.calls, 2);
    });
  });

  test('non-200 fails explicitly through the router', () async {
    final server = await _serve((request) async {
      await utf8.decoder.bind(request).join();
      request.response.statusCode = 500;
      await request.response.close();
    });
    final transport = _LoopbackTransport(server);
    await transport.run(() async {
      final h = await _harness();
      addTearDown(h.router.close);
      final binding = h.ready();
      final rejected = await h.router
          .complete(
            ownerAccountId: _owner,
            aiAccountId: _ai,
            authGeneration: binding.authGeneration,
            modelRevision: binding.modelRevision,
            runtimeGeneration: 1,
            requestId: 'req-http-reject',
            request: _request(),
          )
          .toList();
      final failure = rejected.whereType<AgentModelFailed>().single;
      expect(failure.failure, AgentModelFailure.rejected);
      expect(h.local.calls, 0);
    });
  });

  test(
    'timeout aborts the request and fails explicitly through the router',
    () async {
      final release = Completer<void>();
      final server = await _serve((request) async {
        await utf8.decoder.bind(request).join();
        await release.future;
        try {
          request.response.statusCode = 200;
          await request.response.close();
        } on Object {
          // The client already aborted the timed-out request.
        }
      });
      final transport = _LoopbackTransport(server);
      await transport.run(() async {
        final h = await _harness(
          adapter: AgentModelOnlineAdapter(
            timeout: const Duration(milliseconds: 250),
          ),
        );
        addTearDown(h.router.close);
        final binding = h.ready();
        final events = await h.router
            .complete(
              ownerAccountId: _owner,
              aiAccountId: _ai,
              authGeneration: binding.authGeneration,
              modelRevision: binding.modelRevision,
              runtimeGeneration: 1,
              requestId: 'req-http-timeout',
              request: _request(),
            )
            .toList()
            .timeout(const Duration(seconds: 5));
        final failure = events.whereType<AgentModelFailed>().single;
        expect(failure.failure, AgentModelFailure.timeout);
        expect(events.whereType<AgentModelCompleted>(), isEmpty);
        expect(h.local.calls, 0);
      });
      release.complete();
    },
  );

  test('cancel and revocation abort an in-flight HTTP stream', () async {
    final hold = Completer<void>();
    final server = await _serve((request) async {
      await utf8.decoder.bind(request).join();
      // Unbuffered output so the first SSE frame reaches the client while the
      // response stays open (default buffering only flushes on close).
      request.response.bufferOutput = false;
      request.response.headers.contentType = ContentType(
        'text',
        'event-stream',
        charset: 'utf-8',
      );
      request.response.add(
        utf8.encode(_delta(<String, Object?>{'content': '第一段'})),
      );
      await request.response.flush();
      await hold.future.timeout(const Duration(seconds: 5), onTimeout: () {});
      try {
        request.response.write(_delta(<String, Object?>{'content': '迟到内容'}));
        request.response.write(_delta(<String, Object?>{}, finish: 'stop'));
        request.response.write('data: [DONE]\n\n');
        await request.response.close();
      } on Object {
        // The client aborted the connection.
      }
    });
    final transport = _LoopbackTransport(server);
    await transport.run(() async {
      final h = await _harness();
      addTearDown(h.router.close);
      final binding = h.ready();

      // Cancel path.
      final events = <AgentModelEvent>[];
      final done = Completer<void>();
      h.router
          .complete(
            ownerAccountId: _owner,
            aiAccountId: _ai,
            authGeneration: binding.authGeneration,
            modelRevision: binding.modelRevision,
            runtimeGeneration: 1,
            requestId: 'req-http-cancel',
            request: _request(),
          )
          .listen(events.add, onDone: done.complete);
      // Wait until the first delta arrived from the real server.
      for (var i = 0; i < 200 && events.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(events.whereType<AgentModelTextDelta>().single.delta, '第一段');
      await h.router.cancel('req-http-cancel');
      await done.future.timeout(const Duration(seconds: 2));
      expect(events.last, isA<AgentModelCancelled>());
      expect(events.whereType<AgentModelCompleted>(), isEmpty);

      // Revocation during an in-flight stream: the late completion is refused.
      final events2 = <AgentModelEvent>[];
      final done2 = Completer<void>();
      h.router
          .complete(
            ownerAccountId: _owner,
            aiAccountId: _ai,
            authGeneration: binding.authGeneration,
            modelRevision: binding.modelRevision,
            runtimeGeneration: 1,
            requestId: 'req-http-revoke',
            request: _request(),
          )
          .listen(events2.add, onDone: done2.complete);
      for (var i = 0; i < 200 && events2.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(events2.whereType<AgentModelTextDelta>(), hasLength(1));
      final auth = h.store.authorization(_owner, _ai)!;
      h.store.setAuthorization(
        auth.copyWith(grantEnabled: false, grantRevision: 2),
        nowMs: 3000,
      );
      hold.complete();
      await done2.future.timeout(const Duration(seconds: 5));
      final terminal = events2.last;
      expect(terminal, isA<AgentModelFailed>());
      expect((terminal as AgentModelFailed).failure, AgentModelFailure.revoked);
      expect(events2.whereType<AgentModelCompleted>(), isEmpty);
    });
  });
}
