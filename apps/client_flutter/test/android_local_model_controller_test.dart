import 'dart:async';
import 'dart:io';

import 'package:client_flutter/features/model_center/android_local_model_controller.dart';
import 'package:client_flutter/features/model_center/android_local_model_engine.dart';
import 'package:client_flutter/features/model_center/local_model_catalog.dart';
import 'package:client_flutter/features/model_center/local_model_weights.dart';
import 'package:client_flutter/net/android_private_model_api.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const bytes = [71, 71, 85, 70, 3, 0, 0, 0, 42];
  late LocalModelSpec spec;
  late Directory root;
  late _FakeAdapter adapter;
  late LlamaLocalModelEngine engine;
  late GgufWeightStore store;
  late AndroidLocalModelController controller;

  setUp(() async {
    spec = LocalModelSpec(
      id: 'test-q4km',
      displayName: 'Test model',
      url: 'https://huggingface.co/test/model.gguf',
      sizeBytes: bytes.length,
      sha256: sha256.convert(bytes).toString(),
      license: 'apache-2.0',
      contextSize: 2048,
      recommendedThreads: 4,
    );
    root = await Directory.systemTemp.createTemp('jingyu-local-controller-');
    adapter = _FakeAdapter();
    engine = LlamaLocalModelEngine(root: root, adapterFactory: () => adapter);
    store = _RecordingStore(
      events: adapter.events,
      root: root,
      catalog: [spec],
      freeSpace: (_) async => 1024 * 1024 * 1024,
      fetch: (requested, {fromByte = 0}) async {
        expect(requested.id, spec.id);
        expect(fromByte, 0);
        return Stream<List<int>>.fromIterable(const [
          [71, 71, 85, 70],
          [3, 0, 0, 0, 42],
        ]);
      },
    );
    controller = AndroidLocalModelController(
      store: store,
      engine: engine,
      spec: spec,
      supported: true,
    );
  });

  tearDown(() async {
    await engine.dispose();
    if (await root.exists()) await root.delete(recursive: true);
  });

  test(
    'deferred resources open once on first use rather than at construction',
    () async {
      // Break caught: touching native storage during app/test construction or twice.
      var opens = 0;
      final lazy = AndroidLocalModelController.deferred(
        spec: spec,
        supported: true,
        resources: () async {
          opens++;
          return (store: store, engine: engine);
        },
      );

      expect(opens, 0);
      await lazy.initialize();
      await lazy.download();
      expect(opens, 1);
    },
  );

  test(
    'unsupported ABI blocks the large download before a store write',
    () async {
      // Break caught: downloading hundreds of MiB on an ABI with no native .so.
      final unsupported = AndroidLocalModelController(
        store: store,
        engine: engine,
        spec: spec,
        supported: false,
      );
      await unsupported.initialize();
      await unsupported.download();

      expect(unsupported.installed, isFalse);
      expect(unsupported.error, contains('ARM64'));
      expect(adapter.loads, 0);
    },
  );

  test('failed download clears active progress and does not select', () async {
    // Break caught: leaving a permanent progress bar and dead cancel button.
    final failingStore = GgufWeightStore(
      root: root,
      catalog: [spec],
      freeSpace: (_) async => 1024 * 1024 * 1024,
      fetch: (requested, {fromByte = 0}) async => Stream<List<int>>.value([0]),
    );
    final failing = AndroidLocalModelController(
      store: failingStore,
      engine: engine,
      spec: spec,
      supported: true,
    );

    await failing.download();

    expect(failing.downloadProgress, isNull);
    expect(failing.backend, DeviceLocalBackend.remote);
    expect(failing.error, isNotNull);
  });

  test(
    'download installs weights but does not select them before canary',
    () async {
      // Break caught: a completed HTTP download flipping the chat backend.
      await controller.initialize();
      expect(controller.backend, DeviceLocalBackend.remote);
      await controller.download();

      expect(controller.installed, isTrue);
      expect(controller.backend, DeviceLocalBackend.remote);
      expect(adapter.loads, 0);
      expect((await store.state(spec)).selected, isFalse);
    },
  );

  test('activation selects only after native load and a real canary', () async {
    // Break caught: selecting from filename/manifest alone without inference.
    await controller.initialize();
    await controller.download();
    await controller.activate();

    expect(controller.backend, DeviceLocalBackend.local);
    expect(adapter.loads, 1);
    expect(adapter.generatedPrompts, contains(contains('OK')));
    expect((await store.state(spec)).selected, isTrue);
  });

  test('failed canary leaves the previous remote selection intact', () async {
    // Break caught: committing selection even when native generation fails.
    adapter.tokens = const [];
    await controller.initialize();
    await controller.download();

    await controller.activate();

    expect(controller.backend, DeviceLocalBackend.remote);
    expect(controller.error, isNotNull);
    expect((await store.state(spec)).selected, isFalse);
  });

  test('local private reply carries persona and bounded history on device', () async {
    // Break caught: dropping context or sending an unselected backend locally.
    await controller.initialize();
    await controller.download();
    await controller.activate();

    final answer = await controller.replyIfLocal(
      persona: 'persona-marker',
      text: 'new-user',
      history: const [(user: 'old-user', assistant: 'old-assistant')],
    );

    expect(answer, 'OK');
    expect(adapter.lastMessages.map((m) => m.content), [
      'persona-marker',
      'old-user',
      'old-assistant',
      'new-user',
    ]);
    expect(
      await controller.replyIfLocal(persona: 'p', text: 't', history: const []),
      'OK',
    );
    expect(adapter.generatedPrompts, hasLength(3));
    await controller.deactivate();
    expect(
      await controller.replyIfLocal(persona: 'p', text: 't', history: const []),
      isNull,
    );
    expect(adapter.generatedPrompts, hasLength(3));
  });

  test('deleted selected weights fail closed instead of returning remote', () async {
    // Break caught: selected local state becoming a null cloud-routing result.
    await controller.initialize();
    await controller.download();
    await controller.activate();
    await (await store.state(spec)).file!.delete();

    await expectLater(
      controller.replyIfLocal(persona: 'p', text: 'private', history: const []),
      throwsA(isA<LocalModelChatUnavailable>()),
    );
  });

  test(
    'manifest failure after selection fails closed during restoration',
    () async {
      // Break caught: a storage error being interpreted as remote selection.
      await controller.initialize();
      await controller.download();
      await controller.activate();
      await engine.unload();
      final manifest = File(
        '${root.path}${Platform.pathSeparator}manifest.json',
      );
      await manifest.writeAsString('{not-json');

      final restored = AndroidLocalModelController(
        store: store,
        engine: engine,
        spec: spec,
        supported: true,
      );
      await expectLater(
        restored.replyIfLocal(persona: 'p', text: 'private', history: const []),
        throwsA(isA<LocalModelChatUnavailable>()),
      );

      var httpRequests = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final serving = server.listen((request) async {
        httpRequests++;
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          '{"choices":[{"message":{"role":"assistant","content":"remote"}}]}',
        );
        await request.response.close();
      });
      addTearDown(() async {
        await serving.cancel();
        await server.close(force: true);
      });
      final transport = _LoopbackTransport(server);
      final api = AndroidPrivateModelApi(localBackend: restored);
      await transport.run(
        () => expectLater(
          api.reply(
            endpoint: 'https://127.0.0.1:${server.port}/chat/completions',
            model: 'remote',
            apiKey: 'remote-key',
            persona: 'p',
            text: 'private',
          ),
          throwsA(isA<AndroidPrivateModelException>()),
        ),
      );
      expect(httpRequests, 0);
      expect(transport.clients, 0);
      api.close();
    },
  );

  test(
    'removing selected weights switches off local before deleting',
    () async {
      // Break caught: deleting a selected file while native inference still uses it.
      await controller.initialize();
      await controller.download();
      await controller.activate();
      final events = adapter.events;

      await controller.remove();

      expect(controller.backend, DeviceLocalBackend.remote);
      expect(controller.installed, isFalse);
      expect(
        events.indexOf('clear-selection'),
        lessThan(events.indexOf('remove')),
      );
      expect((await store.state(spec)).file, isNull);
    },
  );

  test(
    'selection survives reconstruction and lazily reloads for a reply',
    () async {
      // Break caught: restart silently forgetting local selection or requiring UI.
      await controller.initialize();
      await controller.download();
      await controller.activate();
      await engine.unload();

      final replacementAdapter = _FakeAdapter();
      final replacementEngine = LlamaLocalModelEngine(
        root: root,
        adapterFactory: () => replacementAdapter,
      );
      final restored = AndroidLocalModelController(
        store: store,
        engine: replacementEngine,
        spec: spec,
        supported: true,
      );

      final answer = await restored.replyIfLocal(
        persona: 'persona',
        text: 'after-restart',
        history: const [],
      );

      expect(answer, 'OK');
      expect(replacementAdapter.loads, 1);
      expect(replacementAdapter.lastMessages.last.content, 'after-restart');
      await replacementEngine.dispose();
    },
  );
}

/// Test-only plain loopback sockets preserve production HTTPS validation while
/// proving whether an accidental remote fallback creates a real HTTP request.
final class _LoopbackTransport extends HttpOverrides {
  _LoopbackTransport(this.server);

  final HttpServer server;
  var clients = 0;

  Future<T> run<T>(Future<T> Function() action) =>
      HttpOverrides.runWithHttpOverrides(action, this);

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    clients++;
    return super.createHttpClient(context)
      ..connectionFactory = (uri, proxyHost, proxyPort) =>
          Socket.startConnect(InternetAddress.loopbackIPv4, server.port);
  }
}

final class _RecordingStore extends GgufWeightStore {
  _RecordingStore({
    required this.events,
    required super.root,
    required super.fetch,
    required super.freeSpace,
    required super.catalog,
  });

  final List<String> events;

  @override
  Future<void> clearSelection() async {
    events.add('clear-selection');
    await super.clearSelection();
  }

  @override
  Future<void> remove(String id) async {
    events.add('remove');
    await super.remove(id);
  }
}

final class _FakeAdapter implements LocalLlamaAdapter {
  List<String> tokens = ['OK'];
  final generatedPrompts = <String>[];
  final events = <String>[];
  List<LocalModelMessage> lastMessages = const [];
  var loads = 0;
  StreamController<String>? active;

  @override
  Future<void> load(String path, int contextSize, int threads) async {
    loads++;
    events.add('load');
  }

  @override
  Stream<String> generate(
    List<LocalModelMessage> messages, {
    required int maxTokens,
    required double temperature,
  }) {
    lastMessages = messages;
    generatedPrompts.add(messages.map((message) => message.content).join('\n'));
    final controller = StreamController<String>();
    active = controller;
    scheduleMicrotask(() async {
      for (final token in tokens) {
        controller.add(token);
      }
      await controller.close();
    });
    return controller.stream;
  }

  @override
  Future<void> stop() async {
    await active?.close();
    active = null;
  }

  @override
  Future<void> dispose() async {
    events.add('dispose');
    await stop();
  }
}
