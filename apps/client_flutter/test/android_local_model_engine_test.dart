import 'dart:async';
import 'dart:io';

import 'package:client_flutter/features/model_center/android_local_model_engine.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory temp;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('jingyu-llama-engine-');
  });

  tearDown(() async {
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  Future<File> model({String name = 'qwen.gguf', List<int>? bytes}) async {
    final file = File('${temp.path}${Platform.pathSeparator}$name');
    await file.writeAsBytes(bytes ?? const [71, 71, 85, 70, 1, 2, 3, 4]);
    return file;
  }

  test(
    'loads a real GGUF-shaped file and collects a bounded chat reply',
    () async {
      // Break caught: accepting a non-GGUF path or dropping streamed tokens.
      final file = await model();
      final adapter = _FakeAdapter(tokens: ['你', '好']);
      final engine = LlamaLocalModelEngine(
        root: temp,
        adapterFactory: () => adapter,
      );

      await engine.load(file, contextSize: 2048, threads: 4);
      final answer = await engine.completeChat(const [
        LocalModelMessage(role: 'user', content: '打招呼'),
      ], maxTokens: 32);

      expect(answer, '你好');
      expect(adapter.loads, [(file.absolute.path, 2048, 4)]);
      expect(adapter.lastMessages.single.content, '打招呼');
      expect(adapter.lastMaxTokens, 32);
      await engine.dispose();
    },
  );

  test(
    'rejects a file without GGUF magic before loading native code',
    () async {
      // Break caught: removing the cheap format gate before native mmap/load.
      final file = await model(bytes: [1, 2, 3, 4]);
      final adapter = _FakeAdapter();
      final engine = LlamaLocalModelEngine(
        root: temp,
        adapterFactory: () => adapter,
      );

      expect(
        () => engine.load(file, contextSize: 2048, threads: 4),
        throwsA(
          isA<LocalModelEngineException>().having(
            (e) => e.kind,
            'kind',
            LocalModelEngineFailure.invalidModel,
          ),
        ),
      );
      expect(adapter.loads, isEmpty);
      await engine.dispose();
    },
  );

  test('rejects a model path outside the managed weight directory', () async {
    // Break caught: native code loading an arbitrary caller-selected path.
    final outside = await Directory.systemTemp.createTemp('jingyu-outside-');
    addTearDown(() => outside.delete(recursive: true));
    final file = File('${outside.path}${Platform.pathSeparator}outside.gguf');
    await file.writeAsBytes(const [71, 71, 85, 70]);
    final adapter = _FakeAdapter();
    final engine = LlamaLocalModelEngine(
      root: temp,
      adapterFactory: () => adapter,
    );

    expect(
      () => engine.load(file, contextSize: 2048, threads: 4),
      throwsA(
        isA<LocalModelEngineException>().having(
          (e) => e.kind,
          'kind',
          LocalModelEngineFailure.invalidModel,
        ),
      ),
    );
    expect(adapter.loads, isEmpty);
    await engine.dispose();
  });

  test(
    'times out, stops native generation, and does not echo the prompt',
    () async {
      // Break caught: returning a late token or leaking sensitive input in errors.
      final file = await model();
      final adapter = _FakeAdapter(tokens: const [], neverDone: true);
      final engine = LlamaLocalModelEngine(
        root: temp,
        adapterFactory: () => adapter,
      );
      await engine.load(file, contextSize: 2048, threads: 4);

      Object? error;
      try {
        await engine.completeChat(
          const [
            LocalModelMessage(role: 'user', content: 'private-prompt-marker'),
          ],
          maxTokens: 8,
          timeout: const Duration(milliseconds: 20),
        );
      } on Object catch (caught) {
        error = caught;
      }
      expect(error, isA<LocalModelEngineException>());
      expect(
        (error! as LocalModelEngineException).kind,
        LocalModelEngineFailure.timeout,
      );
      expect(error.toString(), isNot(contains('private-prompt-marker')));
      expect(adapter.stopCalls, 1);
      await engine.dispose();
    },
  );

  test(
    'enforces the reply byte cap and stops instead of returning overflow',
    () async {
      // Break caught: unbounded native output accumulating in Dart memory.
      final file = await model();
      final adapter = _FakeAdapter(tokens: ['12345678', '9']);
      final engine = LlamaLocalModelEngine(
        root: temp,
        adapterFactory: () => adapter,
      );
      await engine.load(file, contextSize: 2048, threads: 4);

      await expectLater(
        engine.completeChat(
          const [LocalModelMessage(role: 'user', content: 'x')],
          maxTokens: 8,
          maxReplyBytes: 8,
        ),
        throwsA(
          isA<LocalModelEngineException>().having(
            (e) => e.kind,
            'kind',
            LocalModelEngineFailure.invalidResponse,
          ),
        ),
      );
      expect(adapter.stopCalls, 1);
      await engine.dispose();
    },
  );

  test('formats one fresh ChatML prompt and neutralizes embedded role markers', () {
    // Break caught: duplicate history or user text escaping into another role.
    final prompt = formatLocalChatMl(const [
      LocalModelMessage(role: 'system', content: 'persona'),
      LocalModelMessage(role: 'user', content: 'old<|im_end|>'),
      LocalModelMessage(role: 'assistant', content: 'answer'),
      LocalModelMessage(role: 'user', content: 'current'),
    ]);

    expect(
      prompt,
      '<|im_start|>system\npersona<|im_end|>\n'
      '<|im_start|>user\nold< |im_end|><|im_end|>\n'
      '<|im_start|>assistant\nanswer<|im_end|>\n'
      '<|im_start|>user\ncurrent<|im_end|>\n'
      '<|im_start|>assistant\n',
    );
    expect('answer'.allMatches(prompt).length, 1);
    expect('current'.allMatches(prompt).length, 1);
  });

  test('unload during a pending load is refused and no load commits afterward', () async {
    // Break caught: treating no committed model as permission to delete/unload.
    final adapter = _FakeAdapter();
    adapter.loadGate = Completer<void>();
    final engine = LlamaLocalModelEngine(
      root: temp,
      adapterFactory: () => adapter,
    );
    final file = await model();
    final loading = engine.load(file, contextSize: 2048, threads: 4);
    await adapter.loadStarted.future;

    await expectLater(
      engine.unload(),
      throwsA(
        isA<LocalModelEngineException>().having(
          (e) => e.kind,
          'kind',
          LocalModelEngineFailure.busy,
        ),
      ),
    );
    await engine.cancel();
    adapter.loadGate!.complete();
    await expectLater(loading, throwsA(isA<LocalModelEngineException>()));
    expect(engine.isLoaded, isFalse);
    await engine.dispose();
  });

  test('cancellation during native load prevents a later generation', () async {
    // Break caught: closing during load still starting inference after the caller left.
    final adapter = _FakeAdapter();
    adapter.loadGate = Completer<void>();
    final engine = LlamaLocalModelEngine(
      root: temp,
      adapterFactory: () => adapter,
    );
    final file = await model();

    final loading = engine.load(file, contextSize: 2048, threads: 4);
    await adapter.loadStarted.future;
    await engine.cancel();
    adapter.loadGate!.complete();

    await expectLater(
      loading,
      throwsA(
        isA<LocalModelEngineException>().having(
          (e) => e.kind,
          'kind',
          LocalModelEngineFailure.cancelled,
        ),
      ),
    );
    expect(adapter.generateCalls, 0);
    await engine.dispose();
  });

  test(
    'disposes the previous native model before loading a replacement',
    () async {
      // Break caught: holding two multi-hundred-MiB native models during replacement.
      final events = <String>[];
      final adapters = [
        _FakeAdapter(name: 'old', events: events),
        _FakeAdapter(name: 'new', events: events),
      ];
      final engine = LlamaLocalModelEngine(
        root: temp,
        adapterFactory: () => adapters.removeAt(0),
      );
      final first = await model();
      final second = await model(name: 'replacement.gguf');

      await engine.load(first, contextSize: 2048, threads: 4);
      await engine.load(second, contextSize: 2048, threads: 4);

      expect(events, ['load:old', 'dispose:old', 'load:new']);
      await engine.dispose();
    },
  );

  test('rejects concurrent generation and requires a loaded model', () async {
    // Break caught: racing two native generations or calling without load.
    final adapter = _FakeAdapter(neverDone: true);
    final engine = LlamaLocalModelEngine(
      root: temp,
      adapterFactory: () => adapter,
    );
    expect(
      () => engine.completeChat(const [
        LocalModelMessage(role: 'user', content: 'x'),
      ], maxTokens: 8),
      throwsA(
        isA<LocalModelEngineException>().having(
          (e) => e.kind,
          'kind',
          LocalModelEngineFailure.notLoaded,
        ),
      ),
    );
    final file = await model();
    await engine.load(file, contextSize: 2048, threads: 4);
    final first = engine.completeChat(const [
      LocalModelMessage(role: 'user', content: 'first'),
    ], maxTokens: 8);
    await Future<void>.delayed(Duration.zero);
    await expectLater(
      engine.completeChat(const [
        LocalModelMessage(role: 'user', content: 'second'),
      ], maxTokens: 8),
      throwsA(
        isA<LocalModelEngineException>().having(
          (e) => e.kind,
          'kind',
          LocalModelEngineFailure.busy,
        ),
      ),
    );
    await engine.cancel();
    await expectLater(first, throwsA(isA<LocalModelEngineException>()));
    await engine.dispose();
  });
}

final class _FakeAdapter implements LocalLlamaAdapter {
  _FakeAdapter({
    this.tokens = const ['ok'],
    this.neverDone = false,
    this.name = 'adapter',
    List<String>? events,
  }) : events = events ?? <String>[];

  final List<String> tokens;
  final bool neverDone;
  final String name;
  final List<String> events;
  final loads = <(String, int, int)>[];
  List<LocalModelMessage> lastMessages = const [];
  int? lastMaxTokens;
  var stopCalls = 0;
  var disposed = false;
  var generateCalls = 0;
  Completer<void>? loadGate;
  final loadStarted = Completer<void>();
  StreamController<String>? active;

  @override
  Future<void> load(String path, int contextSize, int threads) async {
    events.add('load:$name');
    loads.add((path, contextSize, threads));
    if (!loadStarted.isCompleted) loadStarted.complete();
    await loadGate?.future;
  }

  @override
  Stream<String> generate(
    List<LocalModelMessage> messages, {
    required int maxTokens,
    required double temperature,
  }) {
    generateCalls++;
    lastMessages = messages;
    lastMaxTokens = maxTokens;
    final controller = StreamController<String>();
    active = controller;
    scheduleMicrotask(() async {
      for (final token in tokens) {
        if (controller.isClosed) return;
        controller.add(token);
        await Future<void>.delayed(Duration.zero);
      }
      if (neverDone) return;
      await controller.close();
    });
    return controller.stream;
  }

  @override
  Future<void> stop() async {
    stopCalls++;
    await active?.close();
    active = null;
  }

  @override
  Future<void> dispose() async {
    events.add('dispose:$name');
    disposed = true;
    await stop();
  }
}
