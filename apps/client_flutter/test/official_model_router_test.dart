// R3/G3c official model router: model binding, authorization/revision fences,
// model switching, revocation during execution, BYOK/local routing,
// termination/degradation and cancellation. Pure Dart + fake ports; the real
// BYOK HTTP adapter is covered by agent_model_online_test.dart.
import 'dart:async';

import 'package:client_flutter/features/official_agent/official_local_material.dart';
import 'package:client_flutter/features/official_agent/official_model_binding.dart';
import 'package:client_flutter/features/official_agent/official_model_router.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/agent_model.dart';

const _owner = 'owner-1';
const _ai = 'ai-1';
const _endpoint = 'https://api.example.test/v1/chat/completions';
const _apiKey = 'router-fixture-key';

AgentModelCapabilities _localCaps({bool toolCalls = true}) =>
    AgentModelCapabilities(
      text: true,
      streaming: true,
      toolCalls: toolCalls,
      contextTokens: 2048,
      maxOutputTokens: 512,
      template: AgentModelCapabilities.qwenToolTemplate,
    );

AgentModelCapabilities _onlineCaps() => AgentModelCapabilities(
  text: true,
  streaming: true,
  toolCalls: true,
  contextTokens: 128000,
  maxOutputTokens: 4096,
  template: AgentModelCapabilities.openAiTemplate,
);

AgentModelRoute _localRoute({bool toolCalls = true, int revision = 1}) =>
    AgentModelRoute.local(
      modelId: 'qwen2.5-0.5b-q4km',
      modelRevision: revision,
      capabilities: _localCaps(toolCalls: toolCalls),
    );

AgentModelRoute _byokRoute({int revision = 1}) => AgentModelRoute.byok(
  providerId: 'openai-main',
  modelId: 'gpt-4o-mini',
  modelRevision: revision,
  capabilities: _onlineCaps(),
  credentialRef: 'provider-config:openai-main',
);

final _tool = _readFileTool;

AgentModelTool get _readFileTool => AgentModelTool(
  name: 'read_file',
  description: '只读读取受限目录中的文件',
  inputSchema: <String, Object?>{
    'type': 'object',
    'properties': <String, Object?>{
      'fileId': <String, Object?>{'type': 'string'},
    },
    'required': <Object?>['fileId'],
    'additionalProperties': false,
  },
);

AgentModelRequest _request({
  String model = 'qwen2.5-0.5b-q4km',
  List<AgentModelTool> tools = const <AgentModelTool>[],
  List<AgentModelMessage>? messages,
  bool stream = true,
  int maxOutputTokens = 128,
}) => AgentModelRequest(
  model: model,
  messages:
      messages ??
      <AgentModelMessage>[
        AgentModelMessage.system('你是助手'),
        AgentModelMessage.user('读取 fixture-note-01'),
      ],
  tools: tools,
  maxOutputTokens: maxOutputTokens,
  stream: stream,
);

final class _FakeLocalBackend implements OfficialLocalModelBackend {
  bool available = true;
  bool closed = false;
  bool cancelCalled = false;
  final requests = <AgentModelRequest>[];
  final routes = <AgentModelRoute>[];
  StreamController<AgentModelEvent>? controller;

  @override
  Future<bool> isAvailable(AgentModelRoute route) async => available;

  @override
  Stream<AgentModelEvent> complete(
    AgentModelRequest request, {
    required AgentModelRoute route,
  }) {
    requests.add(request);
    routes.add(route);
    controller = StreamController<AgentModelEvent>();
    return controller!.stream;
  }

  void emit(AgentModelEvent event) => controller!.add(event);

  Future<void> end() => controller!.close();

  @override
  Future<void> cancel() async {
    cancelCalled = true;
  }

  @override
  void close() {
    closed = true;
  }
}

final class _FakeOnline implements OfficialModelOnlinePort {
  bool closed = false;
  final streamCalls =
      <({Uri endpoint, String apiKey, AgentModelRequest request})>[];
  final completeCalls =
      <({Uri endpoint, String apiKey, AgentModelRequest request})>[];
  StreamController<AgentModelEvent>? controller;

  @override
  Stream<AgentModelEvent> stream({
    required Uri endpoint,
    required String apiKey,
    required AgentModelRequest request,
  }) {
    streamCalls.add((endpoint: endpoint, apiKey: apiKey, request: request));
    controller = StreamController<AgentModelEvent>();
    return controller!.stream;
  }

  @override
  Future<AgentModelTurnResult> complete({
    required Uri endpoint,
    required String apiKey,
    required AgentModelRequest request,
  }) async {
    completeCalls.add((endpoint: endpoint, apiKey: apiKey, request: request));
    return AgentModelTurnResult(
      text: 'ok',
      finishReason: AgentModelFinishReason.stop,
    );
  }

  void emit(AgentModelEvent event) => controller!.add(event);

  Future<void> end() => controller!.close();

  @override
  void close() {
    closed = true;
  }
}

final class _FakeCredentials implements OfficialModelCredentialResolver {
  bool available = true;
  final calls = <AgentModelRoute>[];

  @override
  Future<OfficialModelCredential?> resolve(AgentModelRoute route) async {
    calls.add(route);
    if (!available) return null;
    return OfficialModelCredential(
      endpoint: Uri.parse(_endpoint),
      apiKey: _apiKey,
    );
  }
}

final class _Harness {
  _Harness({
    required this.store,
    required this.local,
    required this.online,
    required this.credentials,
    required this.router,
  });

  final LocalAgentMaterialStore store;
  final _FakeLocalBackend local;
  final _FakeOnline online;
  final _FakeCredentials credentials;
  final OfficialModelRouter router;
}

Future<_Harness> _harness({
  LocalModelScope? initialScope,
  InMemoryLocalAgentMaterialPersistence? persistence,
}) async {
  final persistenceStore =
      persistence ?? InMemoryLocalAgentMaterialPersistence();
  final store = await LocalAgentMaterialStore.load(persistenceStore);
  final profile = LocalAgentProfile.local(
    ownerAccountId: _owner,
    aiAccountId: _ai,
    aiDisplayName: '小鲸',
    persona: LocalPersonaSnapshot.fromText(version: 1, text: 'P0：测试人格'),
    modelScope: initialScope,
  );
  store.upsertProfile(profile, nowMs: 1000);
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
  final local = _FakeLocalBackend();
  final online = _FakeOnline();
  final credentials = _FakeCredentials();
  final router = OfficialModelRouter(
    store: store,
    localBackend: local,
    online: online,
    credentials: credentials,
    runtimeGeneration: 1,
    now: () => DateTime.fromMillisecondsSinceEpoch(2000, isUtc: true),
  );
  return _Harness(
    store: store,
    local: local,
    online: online,
    credentials: credentials,
    router: router,
  );
}

Future<AgentModelEvent> _terminal(
  Stream<AgentModelEvent> stream, {
  void Function(AgentModelEvent event)? onEvent,
}) async {
  final events = <AgentModelEvent>[];
  await for (final event in stream) {
    events.add(event);
    onEvent?.call(event);
  }
  return events.last;
}

void main() {
  final localRoute = _localRoute();
  final byokRoute = _byokRoute();
  const localPair = (providerId: 'local', modelId: 'qwen2.5-0.5b-q4km');
  const byokPair = (providerId: 'openai-main', modelId: 'gpt-4o-mini');

  group('binding and authorization', () {
    test('empty scope starts pending; explicit pairs allow selection', () async {
      final h = await _harness();
      addTearDown(h.router.close);
      final initial = h.router.bindingFor(
        ownerAccountId: _owner,
        aiAccountId: _ai,
      )!;
      expect(initial.state, OfficialModelBindingState.pendingSelection);
      expect(initial.reason, OfficialModelBindingReason.noAuthorization);
      expect(initial.authGeneration, 0);
      expect(initial.modelRevision, 0);

      // Explicit authorization without a selected model still needs selection.
      final authorized = h.router.authorizeModels(
        ownerAccountId: _owner,
        aiAccountId: _ai,
        pairs: const [localPair, byokPair],
      );
      expect(authorized.state, OfficialModelBindingState.pendingSelection);
      expect(authorized.reason, OfficialModelBindingReason.noModelSelected);
      expect(authorized.authGeneration, 1);

      // Unauthorized model selection is refused and changes nothing.
      final outsider = AgentModelRoute.byok(
        providerId: 'openai-main',
        modelId: 'qwen2.5-0.5b-q4km',
        modelRevision: 1,
        capabilities: _onlineCaps(),
        credentialRef: 'provider-config:openai-main',
      );
      expect(
        () => h.router.selectModel(
          ownerAccountId: _owner,
          aiAccountId: _ai,
          route: outsider,
        ),
        throwsA(
          isA<AgentModelException>().having(
            (e) => e.kind,
            'kind',
            AgentModelFailure.modelNotAuthorized,
          ),
        ),
      );

      final bound = h.router.selectModel(
        ownerAccountId: _owner,
        aiAccountId: _ai,
        route: localRoute,
      );
      expect(bound.state, OfficialModelBindingState.ready);
      expect(bound.route?.modelId, 'qwen2.5-0.5b-q4km');
      expect(bound.modelRevision, 1);
      expect(bound.authGeneration, 1);
      expect(bound.reason, isNull);
    });

    test('legacy empty scope stays pending; selected route outside pairs is denied', () async {
      final h = await _harness(
        initialScope: LocalModelScope(
          providers: const <String>[],
          models: const <String>[],
          selected: byokRoute,
        ),
      );
      addTearDown(h.router.close);
      final binding = h.router.bindingFor(
        ownerAccountId: _owner,
        aiAccountId: _ai,
      )!;
      expect(binding.state, OfficialModelBindingState.denied);
      expect(binding.reason, OfficialModelBindingReason.noAuthorization);

      final h2 = await _harness(
        initialScope: LocalModelScope(
          providers: const <String>['local'],
          models: const <String>['qwen2.5-0.5b-q4km'],
          selected: byokRoute,
        ),
      );
      addTearDown(h2.router.close);
      final denied = h2.router.bindingFor(
        ownerAccountId: _owner,
        aiAccountId: _ai,
      )!;
      expect(denied.state, OfficialModelBindingState.denied);
      expect(denied.reason, OfficialModelBindingReason.modelNotAuthorized);
    });

    test('mismatched pair lists fail closed (no cross product)', () async {
      final h = await _harness(
        initialScope: LocalModelScope(
          providers: const <String>['local', 'openai-main'],
          models: const <String>['qwen2.5-0.5b-q4km'],
          selected: localRoute,
        ),
      );
      addTearDown(h.router.close);
      final binding = h.router.bindingFor(
        ownerAccountId: _owner,
        aiAccountId: _ai,
      )!;
      expect(binding.state, OfficialModelBindingState.denied);
      expect(binding.reason, OfficialModelBindingReason.noAuthorization);
    });

    test('re-selecting the identical route is idempotent', () async {
      final h = await _harness();
      addTearDown(h.router.close);
      h.router.authorizeModels(
        ownerAccountId: _owner,
        aiAccountId: _ai,
        pairs: const [localPair, byokPair],
      );
      final first = h.router.selectModel(
        ownerAccountId: _owner,
        aiAccountId: _ai,
        route: localRoute,
      );
      final again = h.router.selectModel(
        ownerAccountId: _owner,
        aiAccountId: _ai,
        route: localRoute.copyWith(modelRevision: 99),
      );
      expect(again.modelRevision, first.modelRevision);
      expect(again.authGeneration, first.authGeneration);
      expect(again.route, first.route);
    });
  });

  group('model switching and authorization fences', () {
    test(
      'switching within the authorized scope bumps modelRevision only',
      () async {
        final h = await _harness();
        addTearDown(h.router.close);
        h.router.authorizeModels(
          ownerAccountId: _owner,
          aiAccountId: _ai,
          pairs: const [localPair, byokPair],
        );
        final local = h.router.selectModel(
          ownerAccountId: _owner,
          aiAccountId: _ai,
          route: localRoute,
        );
        final switched = h.router.selectModel(
          ownerAccountId: _owner,
          aiAccountId: _ai,
          route: byokRoute,
        );
        expect(switched.state, OfficialModelBindingState.ready);
        expect(switched.authGeneration, local.authGeneration);
        expect(switched.modelRevision, local.modelRevision + 1);
        expect(switched.route?.backend, AgentModelBackend.byok);

        // Switching back also bumps monotonically.
        final back = h.router.selectModel(
          ownerAccountId: _owner,
          aiAccountId: _ai,
          route: localRoute,
        );
        expect(back.authGeneration, local.authGeneration);
        expect(back.modelRevision, switched.modelRevision + 1);

        // Stale revisions are rejected before any backend call.
        final stale = await _terminal(
          h.router.complete(
            ownerAccountId: _owner,
            aiAccountId: _ai,
            authGeneration: local.authGeneration,
            modelRevision: local.modelRevision,
            runtimeGeneration: 1,
            requestId: 'req-stale-rev',
            request: _request(),
          ),
        );
        expect(stale, isA<AgentModelFailed>());
        expect(
          (stale as AgentModelFailed).failure,
          AgentModelFailure.staleModelRevision,
        );
        expect(h.local.requests, isEmpty);
        expect(h.online.streamCalls, isEmpty);
      },
    );

    test(
      'authorization scope change retires the binding and bumps authGeneration',
      () async {
        final h = await _harness();
        addTearDown(h.router.close);
        h.router.authorizeModels(
          ownerAccountId: _owner,
          aiAccountId: _ai,
          pairs: const [localPair, byokPair],
        );
        final first = h.router.selectModel(
          ownerAccountId: _owner,
          aiAccountId: _ai,
          route: localRoute,
        );
        expect(first.authGeneration, 1);

        // Narrow the authorized pairs: local only; selected local is kept.
        final narrowed = h.router.authorizeModels(
          ownerAccountId: _owner,
          aiAccountId: _ai,
          pairs: const [localPair],
        );
        expect(narrowed.state, OfficialModelBindingState.ready);
        expect(narrowed.authGeneration, greaterThan(first.authGeneration));
        expect(narrowed.modelRevision, first.modelRevision);
        expect(narrowed.route?.providerId, 'local');

        // The old generation cannot be used any more.
        final stale = await _terminal(
          h.router.complete(
            ownerAccountId: _owner,
            aiAccountId: _ai,
            authGeneration: first.authGeneration,
            modelRevision: first.modelRevision,
            runtimeGeneration: 1,
            requestId: 'req-old-auth',
            request: _request(),
          ),
        );
        expect(
          (stale as AgentModelFailed).failure,
          AgentModelFailure.staleAuthorization,
        );
        expect(h.local.requests, isEmpty);

        // The former BYOK route is no longer authorized.
        expect(
          () => h.router.selectModel(
            ownerAccountId: _owner,
            aiAccountId: _ai,
            route: byokRoute,
          ),
          throwsA(
            isA<AgentModelException>().having(
              (e) => e.kind,
              'kind',
              AgentModelFailure.modelNotAuthorized,
            ),
          ),
        );

        // A new generation works.
        final ok = h.router.complete(
          ownerAccountId: _owner,
          aiAccountId: _ai,
          authGeneration: narrowed.authGeneration,
          modelRevision: narrowed.modelRevision,
          runtimeGeneration: 1,
          requestId: 'req-new-auth',
          request: _request(),
        );
        await pumpEventQueue();
        h.local.emit(const AgentModelTextDelta('你好'));
        h.local.emit(
          AgentModelCompleted(
            AgentModelTurnResult(
              text: '你好',
              finishReason: AgentModelFinishReason.stop,
            ),
          ),
        );
        await h.local.end();
        final terminal = await _terminal(ok);
        expect(terminal, isA<AgentModelCompleted>());
      },
    );

    test('in-flight turn is cancelled on model switch; its result is never delivered', () async {
      final h = await _harness();
      addTearDown(h.router.close);
      h.router.authorizeModels(
        ownerAccountId: _owner,
        aiAccountId: _ai,
        pairs: const [localPair, byokPair],
      );
      final binding = h.router.selectModel(
        ownerAccountId: _owner,
        aiAccountId: _ai,
        route: localRoute,
      );
      final events = <AgentModelEvent>[];
      final done = Completer<void>();
      h.router
          .complete(
            ownerAccountId: _owner,
            aiAccountId: _ai,
            authGeneration: binding.authGeneration,
            modelRevision: binding.modelRevision,
            runtimeGeneration: 1,
            requestId: 'req-in-flight',
            request: _request(),
          )
          .listen(events.add, onDone: done.complete);
      await pumpEventQueue();
      expect(h.local.requests, hasLength(1));
      h.local.emit(const AgentModelTextDelta('部分'));
      await pumpEventQueue();

      final switched = h.router.selectModel(
        ownerAccountId: _owner,
        aiAccountId: _ai,
        route: byokRoute,
      );
      await done.future.timeout(const Duration(seconds: 2));
      expect(events.whereType<AgentModelTextDelta>(), hasLength(1));
      final terminal = events.last;
      expect(terminal, isA<AgentModelFailed>());
      expect(
        (terminal as AgentModelFailed).failure,
        AgentModelFailure.staleModelRevision,
      );
      expect(terminal.code, 'model_switched');
      expect(events.whereType<AgentModelCompleted>(), isEmpty);

      // A late backend event cannot resurrect the old request.
      h.local.emit(
        AgentModelCompleted(
          AgentModelTurnResult(
            text: '迟到',
            finishReason: AgentModelFinishReason.stop,
          ),
        ),
      );
      await pumpEventQueue();
      expect(events.whereType<AgentModelCompleted>(), isEmpty);

      // The new revision routes to BYOK only (no local call).
      final localCount = h.local.requests.length;
      final next = h.router.complete(
        ownerAccountId: _owner,
        aiAccountId: _ai,
        authGeneration: switched.authGeneration,
        modelRevision: switched.modelRevision,
        runtimeGeneration: 1,
        requestId: 'req-after-switch',
        request: _request(model: 'gpt-4o-mini'),
      );
      await pumpEventQueue();
      expect(h.online.streamCalls, hasLength(1));
      expect(h.local.requests.length, localCount);
      expect(h.online.streamCalls.single.apiKey, _apiKey);
      expect(h.online.streamCalls.single.endpoint.toString(), _endpoint);
      expect(h.online.streamCalls.single.request.model, 'gpt-4o-mini');
      h.online.emit(
        AgentModelCompleted(
          AgentModelTurnResult(
            text: 'ok',
            finishReason: AgentModelFinishReason.stop,
          ),
        ),
      );
      await h.online.end();
      expect(await _terminal(next), isA<AgentModelCompleted>());
    });

    test('revocation during execution fails the in-flight turn and blocks later calls', () async {
      final h = await _harness();
      addTearDown(h.router.close);
      h.router.authorizeModels(
        ownerAccountId: _owner,
        aiAccountId: _ai,
        pairs: const [localPair, byokPair],
      );
      final binding = h.router.selectModel(
        ownerAccountId: _owner,
        aiAccountId: _ai,
        route: localRoute,
      );
      final events = <AgentModelEvent>[];
      final done = Completer<void>();
      h.router
          .complete(
            ownerAccountId: _owner,
            aiAccountId: _ai,
            authGeneration: binding.authGeneration,
            modelRevision: binding.modelRevision,
            runtimeGeneration: 1,
            requestId: 'req-revoke',
            request: _request(),
          )
          .listen(events.add, onDone: done.complete);
      await pumpEventQueue();
      h.local.emit(const AgentModelTextDelta('部分'));

      // Revoke through the G3a ledger while the model turn is in flight.
      final auth = h.store.authorization(_owner, _ai)!;
      h.store.setAuthorization(
        auth.copyWith(grantEnabled: false, grantRevision: 2),
        nowMs: 3000,
      );
      h.local.emit(
        AgentModelCompleted(
          AgentModelTurnResult(
            text: '不该成功',
            finishReason: AgentModelFinishReason.stop,
          ),
        ),
      );
      await done.future.timeout(const Duration(seconds: 2));
      final terminal = events.last;
      expect(terminal, isA<AgentModelFailed>());
      expect((terminal as AgentModelFailed).failure, AgentModelFailure.revoked);
      expect(events.whereType<AgentModelCompleted>(), isEmpty);

      // New calls with the revoked generation are rejected; the revoked state
      // is visible on the binding.
      final bindingAfter = h.router.bindingFor(
        ownerAccountId: _owner,
        aiAccountId: _ai,
      )!;
      expect(bindingAfter.state, OfficialModelBindingState.denied);
      expect(bindingAfter.reason, OfficialModelBindingReason.revoked);
      final rejected = await _terminal(
        h.router.complete(
          ownerAccountId: _owner,
          aiAccountId: _ai,
          authGeneration: binding.authGeneration,
          modelRevision: binding.modelRevision,
          runtimeGeneration: 1,
          requestId: 'req-after-revoke',
          request: _request(),
        ),
      );
      expect((rejected as AgentModelFailed).failure, AgentModelFailure.revoked);
      expect(h.local.requests, hasLength(1));
    });
  });

  group('routing and explicit degradation', () {
    test(
      'local route never touches online and BYOK route never touches local',
      () async {
        final h = await _harness();
        addTearDown(h.router.close);
        h.router.authorizeModels(
          ownerAccountId: _owner,
          aiAccountId: _ai,
          pairs: const [localPair, byokPair],
        );
        final local = h.router.selectModel(
          ownerAccountId: _owner,
          aiAccountId: _ai,
          route: localRoute,
        );
        final localStream = h.router.complete(
          ownerAccountId: _owner,
          aiAccountId: _ai,
          authGeneration: local.authGeneration,
          modelRevision: local.modelRevision,
          runtimeGeneration: 1,
          requestId: 'req-local',
          request: _request(),
        );
        await pumpEventQueue();
        expect(h.local.requests, hasLength(1));
        expect(h.local.routes.single.modelId, 'qwen2.5-0.5b-q4km');
        expect(h.online.streamCalls, isEmpty);
        expect(h.online.completeCalls, isEmpty);
        expect(h.credentials.calls, isEmpty);
        h.local.emit(
          AgentModelCompleted(
            AgentModelTurnResult(
              text: '本机回答',
              finishReason: AgentModelFinishReason.stop,
            ),
          ),
        );
        await h.local.end();
        expect(await _terminal(localStream), isA<AgentModelCompleted>());

        final byok = h.router.selectModel(
          ownerAccountId: _owner,
          aiAccountId: _ai,
          route: byokRoute,
        );
        final byokStream = h.router.complete(
          ownerAccountId: _owner,
          aiAccountId: _ai,
          authGeneration: byok.authGeneration,
          modelRevision: byok.modelRevision,
          runtimeGeneration: 1,
          requestId: 'req-byok',
          request: _request(model: 'gpt-4o-mini'),
        );
        await pumpEventQueue();
        expect(h.online.streamCalls, hasLength(1));
        expect(h.local.requests, hasLength(1));
        expect(h.credentials.calls, hasLength(1));
        h.online.emit(
          AgentModelCompleted(
            AgentModelTurnResult(
              text: '联网回答',
              finishReason: AgentModelFinishReason.stop,
            ),
          ),
        );
        await h.online.end();
        expect(await _terminal(byokStream), isA<AgentModelCompleted>());
      },
    );

    test(
      'local unavailable / missing tools fail explicitly with no fallback',
      () async {
        final h = await _harness();
        addTearDown(h.router.close);
        h.router.authorizeModels(
          ownerAccountId: _owner,
          aiAccountId: _ai,
          pairs: const [localPair, byokPair],
        );
        final binding = h.router.selectModel(
          ownerAccountId: _owner,
          aiAccountId: _ai,
          route: localRoute,
        );

        // Tools requested but local route lacks tool capability.
        final textOnly = await _harness();
        addTearDown(textOnly.router.close);
        textOnly.router.authorizeModels(
          ownerAccountId: _owner,
          aiAccountId: _ai,
          pairs: const [localPair],
        );
        final textOnlyBinding = textOnly.router.selectModel(
          ownerAccountId: _owner,
          aiAccountId: _ai,
          route: _localRoute(toolCalls: false),
        );
        final noTools = await _terminal(
          textOnly.router.complete(
            ownerAccountId: _owner,
            aiAccountId: _ai,
            authGeneration: textOnlyBinding.authGeneration,
            modelRevision: textOnlyBinding.modelRevision,
            runtimeGeneration: 1,
            requestId: 'req-tools',
            request: _request(tools: [_tool]),
          ),
        );
        expect(noTools, isA<AgentModelFailed>());
        expect(
          (noTools as AgentModelFailed).failure,
          AgentModelFailure.unsupported,
        );
        expect(noTools.code, 'tool_calls_unsupported');
        expect(textOnly.local.requests, isEmpty);
        expect(textOnly.online.streamCalls, isEmpty);

        // Local runtime unavailable: explicit failure; never sent online.
        h.local.available = false;
        final unavailable = await _terminal(
          h.router.complete(
            ownerAccountId: _owner,
            aiAccountId: _ai,
            authGeneration: binding.authGeneration,
            modelRevision: binding.modelRevision,
            runtimeGeneration: 1,
            requestId: 'req-local-missing',
            request: _request(),
          ),
        );
        expect(unavailable, isA<AgentModelFailed>());
        expect(
          (unavailable as AgentModelFailed).failure,
          AgentModelFailure.unsupported,
        );
        expect(unavailable.code, 'local_model_unavailable');
        expect(h.online.streamCalls, isEmpty);
        expect(h.online.completeCalls, isEmpty);
      },
    );

    test(
      'missing BYOK credential fails explicitly; host is never used',
      () async {
        final h = await _harness();
        addTearDown(h.router.close);
        h.router.authorizeModels(
          ownerAccountId: _owner,
          aiAccountId: _ai,
          pairs: const [byokPair],
        );
        final binding = h.router.selectModel(
          ownerAccountId: _owner,
          aiAccountId: _ai,
          route: byokRoute,
        );
        h.credentials.available = false;
        final failed = await _terminal(
          h.router.complete(
            ownerAccountId: _owner,
            aiAccountId: _ai,
            authGeneration: binding.authGeneration,
            modelRevision: binding.modelRevision,
            runtimeGeneration: 1,
            requestId: 'req-no-cred',
            request: _request(model: 'gpt-4o-mini'),
          ),
        );
        expect(failed, isA<AgentModelFailed>());
        expect(
          (failed as AgentModelFailed).failure,
          AgentModelFailure.unavailable,
        );
        expect(failed.code, 'credential_unavailable');
        expect(h.online.streamCalls, isEmpty);
        expect(h.local.requests, isEmpty);
      },
    );

    test(
      'budget and model mismatch are rejected before opening a request',
      () async {
        final h = await _harness();
        addTearDown(h.router.close);
        h.router.authorizeModels(
          ownerAccountId: _owner,
          aiAccountId: _ai,
          pairs: const [localPair],
        );
        final binding = h.router.selectModel(
          ownerAccountId: _owner,
          aiAccountId: _ai,
          route: localRoute,
        );
        final overBudget = await _terminal(
          h.router.complete(
            ownerAccountId: _owner,
            aiAccountId: _ai,
            authGeneration: binding.authGeneration,
            modelRevision: binding.modelRevision,
            runtimeGeneration: 1,
            requestId: 'req-budget',
            request: _request(maxOutputTokens: 513),
          ),
        );
        expect(
          (overBudget as AgentModelFailed).failure,
          AgentModelFailure.budgetExceeded,
        );
        expect(overBudget.code, 'max_output_tokens_exceeded');

        final wrongModel = await _terminal(
          h.router.complete(
            ownerAccountId: _owner,
            aiAccountId: _ai,
            authGeneration: binding.authGeneration,
            modelRevision: binding.modelRevision,
            runtimeGeneration: 1,
            requestId: 'req-model',
            request: _request(model: 'gpt-4o-mini'),
          ),
        );
        expect(
          (wrongModel as AgentModelFailed).failure,
          AgentModelFailure.invalidInput,
        );
        expect(wrongModel.code, 'model_mismatch');
        expect(h.local.requests, isEmpty);
      },
    );

    test('runtime generation fences stale turns and in-flight work', () async {
      final h = await _harness();
      addTearDown(h.router.close);
      h.router.authorizeModels(
        ownerAccountId: _owner,
        aiAccountId: _ai,
        pairs: const [localPair],
      );
      final binding = h.router.selectModel(
        ownerAccountId: _owner,
        aiAccountId: _ai,
        route: localRoute,
      );
      final stale = await _terminal(
        h.router.complete(
          ownerAccountId: _owner,
          aiAccountId: _ai,
          authGeneration: binding.authGeneration,
          modelRevision: binding.modelRevision,
          runtimeGeneration: 0,
          requestId: 'req-runtime-stale',
          request: _request(),
        ),
      );
      expect(
        (stale as AgentModelFailed).failure,
        AgentModelFailure.staleRuntimeGeneration,
      );
      expect(h.local.requests, isEmpty);

      final stream = h.router.complete(
        ownerAccountId: _owner,
        aiAccountId: _ai,
        authGeneration: binding.authGeneration,
        modelRevision: binding.modelRevision,
        runtimeGeneration: 1,
        requestId: 'req-runtime-active',
        request: _request(),
      );
      await pumpEventQueue();
      h.router.setRuntimeGeneration(2);
      final terminal = await _terminal(stream);
      expect(terminal, isA<AgentModelFailed>());
      expect(
        (terminal as AgentModelFailed).failure,
        AgentModelFailure.staleRuntimeGeneration,
      );

      // New runtime generation is accepted.
      final next = h.router.complete(
        ownerAccountId: _owner,
        aiAccountId: _ai,
        authGeneration: binding.authGeneration,
        modelRevision: binding.modelRevision,
        runtimeGeneration: 2,
        requestId: 'req-runtime-2',
        request: _request(),
      );
      await pumpEventQueue();
      h.local.emit(
        AgentModelCompleted(
          AgentModelTurnResult(
            text: 'ok',
            finishReason: AgentModelFinishReason.stop,
          ),
        ),
      );
      await h.local.end();
      expect(await _terminal(next), isA<AgentModelCompleted>());
    });
  });

  group('single-turn tool loop, termination and cancellation', () {
    test(
      'one turn returns tool calls; runtime back-fills results as role=tool',
      () async {
        final h = await _harness();
        addTearDown(h.router.close);
        h.router.authorizeModels(
          ownerAccountId: _owner,
          aiAccountId: _ai,
          pairs: const [localPair],
        );
        final binding = h.router.selectModel(
          ownerAccountId: _owner,
          aiAccountId: _ai,
          route: localRoute,
        );

        // Round 1: model requests a read-only tool call.
        final round1 = <AgentModelEvent>[];
        final done1 = Completer<void>();
        h.router
            .complete(
              ownerAccountId: _owner,
              aiAccountId: _ai,
              authGeneration: binding.authGeneration,
              modelRevision: binding.modelRevision,
              runtimeGeneration: 1,
              requestId: 'req-tool-1',
              request: _request(tools: [_tool]),
            )
            .listen(round1.add, onDone: done1.complete);
        await pumpEventQueue();
        expect(h.local.requests.single.tools.single.name, 'read_file');
        h.local.emit(
          AgentModelToolCallDelta(
            index: 0,
            id: 'call_1',
            name: 'read_file',
            argumentsDelta: '{"fileId":"fixture-note-01"}',
          ),
        );
        final call = AgentToolCall(
          id: 'call_1',
          name: 'read_file',
          argumentsJson: '{"fileId":"fixture-note-01"}',
        );
        h.local.emit(
          AgentModelCompleted(
            AgentModelTurnResult(
              text: '',
              toolCalls: [call],
              finishReason: AgentModelFinishReason.toolCalls,
            ),
          ),
        );
        await h.local.end();
        await done1.future;
        final result1 = round1.whereType<AgentModelCompleted>().single.result;
        expect(result1.finishReason, AgentModelFinishReason.toolCalls);
        expect(result1.toolCalls.single.id, 'call_1');

        // Runtime executes the tool and back-fills the real result.
        final executed = <String>[];
        final resultMessage = AgentToolResult(
          toolCallId: result1.toolCalls.single.id,
          name: 'read_file',
          content: '{"text":"hello"}',
        ).toMessage();
        executed.add(resultMessage.toolCallId!);

        // Round 2: next request carries assistant tool_calls + role=tool.
        final round2 = <AgentModelEvent>[];
        final done2 = Completer<void>();
        h.router
            .complete(
              ownerAccountId: _owner,
              aiAccountId: _ai,
              authGeneration: binding.authGeneration,
              modelRevision: binding.modelRevision,
              runtimeGeneration: 1,
              requestId: 'req-tool-2',
              request: _request(
                tools: [_tool],
                messages: [
                  AgentModelMessage.system('你是助手'),
                  AgentModelMessage.user('读取 fixture-note-01'),
                  AgentModelMessage.assistant('', toolCalls: result1.toolCalls),
                  resultMessage,
                ],
              ),
            )
            .listen(round2.add, onDone: done2.complete);
        await pumpEventQueue();
        final secondRequest = h.local.requests.last;
        expect(secondRequest.messages.last.role, 'tool');
        expect(secondRequest.messages.last.toolCallId, 'call_1');
        expect(secondRequest.messages.last.content, '{"text":"hello"}');
        expect(secondRequest.messages[2].toolCalls.single.id, 'call_1');
        h.local.emit(
          AgentModelCompleted(
            AgentModelTurnResult(
              text: '文件内容是 hello。',
              finishReason: AgentModelFinishReason.stop,
            ),
          ),
        );
        await h.local.end();
        await done2.future;
        expect(
          round2.whereType<AgentModelCompleted>().single.result.text,
          '文件内容是 hello。',
        );
        expect(executed, ['call_1']);
      },
    );

    test(
      'length and content_filter outcomes are explicit failures, not success',
      () async {
        final h = await _harness();
        addTearDown(h.router.close);
        h.router.authorizeModels(
          ownerAccountId: _owner,
          aiAccountId: _ai,
          pairs: const [localPair],
        );
        final binding = h.router.selectModel(
          ownerAccountId: _owner,
          aiAccountId: _ai,
          route: localRoute,
        );
        for (final entry
            in <(String, AgentModelFinishReason, AgentModelFailure)>[
              (
                'length',
                AgentModelFinishReason.length,
                AgentModelFailure.truncated,
              ),
              (
                'filter',
                AgentModelFinishReason.contentFilter,
                AgentModelFailure.rejected,
              ),
            ]) {
          final stream = h.router.complete(
            ownerAccountId: _owner,
            aiAccountId: _ai,
            authGeneration: binding.authGeneration,
            modelRevision: binding.modelRevision,
            runtimeGeneration: 1,
            requestId: 'req-${entry.$1}',
            request: _request(),
          );
          await pumpEventQueue();
          h.local.emit(
            AgentModelCompleted(
              AgentModelTurnResult(
                text: entry.$2 == AgentModelFinishReason.length ? '半截' : '',
                finishReason: entry.$2,
              ),
            ),
          );
          await h.local.end();
          final terminal = await _terminal(stream);
          expect(terminal, isA<AgentModelFailed>());
          expect((terminal as AgentModelFailed).failure, entry.$3);
          expect(terminal.finishReason, entry.$2);
        }
      },
    );

    test(
      'backend stream without a terminal event is an explicit failure',
      () async {
        final h = await _harness();
        addTearDown(h.router.close);
        h.router.authorizeModels(
          ownerAccountId: _owner,
          aiAccountId: _ai,
          pairs: const [localPair],
        );
        final binding = h.router.selectModel(
          ownerAccountId: _owner,
          aiAccountId: _ai,
          route: localRoute,
        );
        final stream = h.router.complete(
          ownerAccountId: _owner,
          aiAccountId: _ai,
          authGeneration: binding.authGeneration,
          modelRevision: binding.modelRevision,
          runtimeGeneration: 1,
          requestId: 'req-no-terminal',
          request: _request(),
        );
        await pumpEventQueue();
        h.local.emit(const AgentModelTextDelta('partial'));
        await h.local.end();
        final terminal = await _terminal(stream);
        expect(terminal, isA<AgentModelFailed>());
        expect(
          (terminal as AgentModelFailed).failure,
          AgentModelFailure.invalidResponse,
        );
        expect(terminal.code, 'missing_terminal_event');
      },
    );

    test(
      'cancel ends the stream with AgentModelCancelled and ignores late events',
      () async {
        final h = await _harness();
        addTearDown(h.router.close);
        h.router.authorizeModels(
          ownerAccountId: _owner,
          aiAccountId: _ai,
          pairs: const [localPair],
        );
        final binding = h.router.selectModel(
          ownerAccountId: _owner,
          aiAccountId: _ai,
          route: localRoute,
        );
        final events = <AgentModelEvent>[];
        final done = Completer<void>();
        h.router
            .complete(
              ownerAccountId: _owner,
              aiAccountId: _ai,
              authGeneration: binding.authGeneration,
              modelRevision: binding.modelRevision,
              runtimeGeneration: 1,
              requestId: 'req-cancel',
              request: _request(),
            )
            .listen(events.add, onDone: done.complete);
        await pumpEventQueue();
        await h.router.cancel('req-cancel');
        await done.future.timeout(const Duration(seconds: 2));
        expect(events.last, isA<AgentModelCancelled>());
        expect(h.local.cancelCalled, isTrue);
        h.local.emit(
          AgentModelCompleted(
            AgentModelTurnResult(
              text: 'late',
              finishReason: AgentModelFinishReason.stop,
            ),
          ),
        );
        await pumpEventQueue();
        expect(events.whereType<AgentModelCompleted>(), isEmpty);
        expect(events.whereType<AgentModelCancelled>(), hasLength(1));

        // Cancelling an unknown/finished request is a no-op.
        await h.router.cancel('req-cancel');
        await h.router.cancel('req-unknown');
      },
    );

    test(
      'duplicate active request id and closed router fail explicitly',
      () async {
        final h = await _harness();
        addTearDown(h.router.close);
        h.router.authorizeModels(
          ownerAccountId: _owner,
          aiAccountId: _ai,
          pairs: const [localPair],
        );
        final binding = h.router.selectModel(
          ownerAccountId: _owner,
          aiAccountId: _ai,
          route: localRoute,
        );
        final first = h.router
            .complete(
              ownerAccountId: _owner,
              aiAccountId: _ai,
              authGeneration: binding.authGeneration,
              modelRevision: binding.modelRevision,
              runtimeGeneration: 1,
              requestId: 'req-dup',
              request: _request(),
            )
            .listen((_) {});
        await pumpEventQueue();
        final duplicate = await _terminal(
          h.router.complete(
            ownerAccountId: _owner,
            aiAccountId: _ai,
            authGeneration: binding.authGeneration,
            modelRevision: binding.modelRevision,
            runtimeGeneration: 1,
            requestId: 'req-dup',
            request: _request(),
          ),
        );
        expect(
          (duplicate as AgentModelFailed).failure,
          AgentModelFailure.invalidInput,
        );
        expect(duplicate.code, 'duplicate_request_id');
        await first.cancel();
        h.router.close();
        final closed = await _terminal(
          h.router.complete(
            ownerAccountId: _owner,
            aiAccountId: _ai,
            authGeneration: binding.authGeneration,
            modelRevision: binding.modelRevision,
            runtimeGeneration: 1,
            requestId: 'req-closed',
            request: _request(),
          ),
        );
        expect((closed as AgentModelFailed).code, 'router_closed');
      },
    );

    test(
      'non-streaming turn uses complete() and emits one completed event',
      () async {
        final h = await _harness();
        addTearDown(h.router.close);
        h.router.authorizeModels(
          ownerAccountId: _owner,
          aiAccountId: _ai,
          pairs: const [localPair, byokPair],
        );
        final binding = h.router.selectModel(
          ownerAccountId: _owner,
          aiAccountId: _ai,
          route: byokRoute,
        );
        final terminal = await _terminal(
          h.router.complete(
            ownerAccountId: _owner,
            aiAccountId: _ai,
            authGeneration: binding.authGeneration,
            modelRevision: binding.modelRevision,
            runtimeGeneration: 1,
            requestId: 'req-nonstream',
            request: _request(model: 'gpt-4o-mini', stream: false),
          ),
        );
        expect(terminal, isA<AgentModelCompleted>());
        expect(h.online.completeCalls, hasLength(1));
        expect(h.online.streamCalls, isEmpty);
        expect(h.online.completeCalls.single.request.stream, isFalse);
      },
    );
  });

  group('persistence and evidence', () {
    test('selected route and modelRevision survive reload while auth digest stays stable', () async {
      final persistence = InMemoryLocalAgentMaterialPersistence();
      final h = await _harness(persistence: persistence);
      final first = h.router.authorizeModels(
        ownerAccountId: _owner,
        aiAccountId: _ai,
        pairs: const [localPair, byokPair],
      );
      final selected = h.router.selectModel(
        ownerAccountId: _owner,
        aiAccountId: _ai,
        route: localRoute,
      );
      await h.store.flush();
      final evidenceBefore = h.store.activeBinding(_owner, _ai)!.bindingDigest;

      final reloaded = await LocalAgentMaterialStore.load(persistence);
      final profile = reloaded.profile(_owner, _ai)!;
      expect(profile.modelScope?.selected, localRoute);
      final binding = reloaded.activeBinding(_owner, _ai)!;
      expect(binding.authGeneration, selected.authGeneration);
      expect(binding.bindingDigest, evidenceBefore);
      final router2 = OfficialModelRouter(
        store: reloaded,
        localBackend: _FakeLocalBackend(),
        credentials: _FakeCredentials(),
        runtimeGeneration: 1,
      );
      addTearDown(router2.close);
      final after = router2.bindingFor(
        ownerAccountId: _owner,
        aiAccountId: _ai,
      )!;
      expect(after.state, OfficialModelBindingState.ready);
      expect(after.route?.modelId, 'qwen2.5-0.5b-q4km');
      expect(after.modelRevision, 1);
      expect(after.authGeneration, first.authGeneration);
    });

    test('model authorization scope changes evidence digest; selected route does not', () async {
      final h = await _harness();
      addTearDown(h.router.close);
      final profile = h.store.profile(_owner, _ai)!;
      final auth = h.store.authorization(_owner, _ai)!;

      LocalBindingEvidence evidence(LocalAgentProfile p) =>
          LocalBindingEvidence.fromAuthorization(
            profile: p,
            authorization: auth,
          );

      final empty = evidence(profile);
      final withLocal = evidence(
        profile.copyWith(
          modelScope: LocalModelScope(
            providers: const <String>['local'],
            models: const <String>['qwen2.5-0.5b-q4km'],
          ),
        ),
      );
      expect(withLocal.bindingDigest, isNot(empty.bindingDigest));
      expect(
        withLocal.modelAuthorizationDigest,
        isNot(empty.modelAuthorizationDigest),
      );

      // Order/duplicates do not change the normalized digest.
      final reordered = evidence(
        profile.copyWith(
          modelScope: LocalModelScope(
            providers: const <String>['openai-main', 'local', 'local'],
            models: const <String>[
              'gpt-4o-mini',
              'qwen2.5-0.5b-q4km',
              'qwen2.5-0.5b-q4km',
            ],
          ),
        ),
      );
      final sorted = evidence(
        profile.copyWith(
          modelScope: LocalModelScope(
            providers: const <String>['local', 'openai-main'],
            models: const <String>['qwen2.5-0.5b-q4km', 'gpt-4o-mini'],
          ),
        ),
      );
      expect(
        reordered.modelAuthorizationDigest,
        sorted.modelAuthorizationDigest,
      );
      expect(reordered.bindingDigest, sorted.bindingDigest);

      // Selecting/switching routes within the same pairs does not change the
      // evidence digest.
      final selected = evidence(
        profile.copyWith(
          modelScope: LocalModelScope(
            providers: const <String>['local', 'openai-main'],
            models: const <String>['qwen2.5-0.5b-q4km', 'gpt-4o-mini'],
            selected: _byokRoute(),
          ),
        ),
      );
      expect(selected.bindingDigest, sorted.bindingDigest);
    });

    test('a changed model authorization retires only the active binding of that AI', () async {
      final h = await _harness();
      addTearDown(h.router.close);
      final first = h.router.authorizeModels(
        ownerAccountId: _owner,
        aiAccountId: _ai,
        pairs: const [localPair, byokPair],
      );
      final profile = h.store.profile(_owner, _ai)!;
      // Same pairs, different selected route: binding stays active.
      h.store.upsertProfile(
        profile.copyWith(
          modelScope: LocalModelScope(
            providers: const <String>['local', 'openai-main'],
            models: const <String>['qwen2.5-0.5b-q4km', 'gpt-4o-mini'],
            selected: localRoute,
          ),
        ),
        nowMs: 1500,
      );
      expect(
        h.store.activeBinding(_owner, _ai)!.authGeneration,
        first.authGeneration,
      );

      // Changed pairs: active binding retires immediately.
      final changed = h.store
          .profile(_owner, _ai)!
          .copyWith(
            modelScope: LocalModelScope(
              providers: const <String>['openai-main'],
              models: const <String>['gpt-4o-mini'],
            ),
          );
      h.store.upsertProfile(changed, nowMs: 1600);
      expect(h.store.activeBinding(_owner, _ai), isNull);
    });
  });
}
