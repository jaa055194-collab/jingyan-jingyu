import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_llama_android/jingyu_llama_android.dart';
import 'package:jingyu_llama_android/src/core.dart';

void main() {
  group('JingyuLlamaCore', () {
    test('loads with the requested configuration and generates once', () async {
      final native = FakeNative();
      final llama = JingyuLlamaCore(native);

      await llama.load(modelPath: 'model.gguf', contextSize: 4096, threads: 6);
      final generated =
          llama.generate(prompt: 'complete prompt', maxTokens: 42);
      native.finishGenerate(const LlamaGenerationResult(0, 'generated text'));

      expect(await generated, 'generated text');
      expect(native.calls, <Object>[
        const LoadCall('model.gguf', 4096, 6),
        const GenerateCall('complete prompt', 42),
      ]);
    });

    test('rejects a second generate while the first is active', () async {
      final native = FakeNative();
      final llama = JingyuLlamaCore(native);
      await llama.load(modelPath: 'model.gguf');
      final first = llama.generate(prompt: 'first');

      await expectLater(
        llama.generate(prompt: 'second'),
        throwsA(isA<JingyuLlamaException>()
            .having((error) => error.code, 'code', 5)),
      );
      expect(native.generateCount, 1);

      native.finishGenerate(const LlamaGenerationResult(0, 'done'));
      expect(await first, 'done');
    });

    test('stop signals first, joins, and swallows only cancellation', () async {
      final native = FakeNative();
      final llama = JingyuLlamaCore(native);
      await llama.load(modelPath: 'model.gguf');
      final generated = llama.generate(prompt: 'secret prompt');
      final generatedError = expectLater(
        generated,
        throwsA(isA<JingyuLlamaException>()
            .having((error) => error.code, 'code', 3)),
      );

      var stopped = false;
      final stopping = llama.stop().then((_) => stopped = true);
      await _flushMicrotasks();
      expect(native.calls.last, 'stop');
      expect(stopped, isFalse);

      native.finishGenerate(const LlamaGenerationResult(3, ''));
      await stopping;
      await generatedError;
      expect(stopped, isTrue);
      expect(native.unloadCount, 0);
    });

    test('idle stop is a no-op and cannot poison a later generation', () async {
      final native = FakeNative();
      final llama = JingyuLlamaCore(native);
      await llama.load(modelPath: 'model.gguf');
      final initialStops = native.calls.where((call) => call == 'stop').length;

      await llama.stop();
      expect(native.calls.where((call) => call == 'stop').length, initialStops);

      final generated = llama.generate(prompt: 'after idle close');
      native.finishGenerate(const LlamaGenerationResult(0, 'ok'));
      expect(await generated, 'ok');
    });

    test('a second idle stop after cancellation cannot poison retry', () async {
      final native = FakeNative();
      final llama = JingyuLlamaCore(native);
      await llama.load(modelPath: 'model.gguf');
      final first = llama.generate(prompt: 'first');
      final firstError = expectLater(
        first,
        throwsA(isA<JingyuLlamaException>()
            .having((error) => error.code, 'code', 3)),
      );
      final stopping = llama.stop();
      native.finishGenerate(const LlamaGenerationResult(3, ''));
      await stopping;
      await firstError;

      final stopsBeforeIdle =
          native.calls.where((call) => call == 'stop').length;
      await llama.stop();
      expect(
        native.calls.where((call) => call == 'stop').length,
        stopsBeforeIdle,
      );

      final retry = llama.generate(prompt: 'retry');
      native.finishGenerate(const LlamaGenerationResult(0, 'recovered'));
      expect(await retry, 'recovered');
    });

    test('stop joins but does not hide a non-cancellation failure', () async {
      final native = FakeNative();
      final llama = JingyuLlamaCore(native);
      await llama.load(modelPath: 'model.gguf');
      final generated = llama.generate(prompt: 'prompt');
      final generatedError = expectLater(
        generated,
        throwsA(isA<JingyuLlamaException>()
            .having((error) => error.code, 'code', 1)),
      );

      var stopped = false;
      final stopping = llama.stop().then((_) => stopped = true);
      await _flushMicrotasks();
      expect(stopped, isFalse);
      native.finishGenerate(const LlamaGenerationResult(1, ''));

      await expectLater(
        stopping,
        throwsA(isA<JingyuLlamaException>()
            .having((error) => error.code, 'code', 1)),
      );
      await generatedError;
    });

    test('load stops and joins old generation before replacing the model',
        () async {
      final native = FakeNative();
      final llama = JingyuLlamaCore(native);
      await llama.load(modelPath: 'old.gguf');
      final generated = llama.generate(prompt: 'prompt');
      final generatedError = expectLater(
        generated,
        throwsA(isA<JingyuLlamaException>()
            .having((error) => error.code, 'code', 3)),
      );

      final loading = llama.load(modelPath: 'new.gguf');
      await _flushMicrotasks();
      expect(native.loadCount, 1);
      expect(native.calls.last, 'stop');

      native.finishGenerate(const LlamaGenerationResult(3, ''));
      await loading;
      await generatedError;
      expect(native.loadCount, 2);
      expect(native.calls.last, const LoadCall('new.gguf', 2048, 4));
    });

    test('dispose stops, joins, and only then unloads', () async {
      final native = FakeNative();
      final llama = JingyuLlamaCore(native);
      await llama.load(modelPath: 'model.gguf');
      final generated = llama.generate(prompt: 'prompt');
      final generatedError = expectLater(
        generated,
        throwsA(isA<JingyuLlamaException>()
            .having((error) => error.code, 'code', 3)),
      );

      var disposed = false;
      final disposing = llama.dispose().then((_) => disposed = true);
      await _flushMicrotasks();
      expect(native.unloadCount, 0);
      expect(disposed, isFalse);

      native.finishGenerate(const LlamaGenerationResult(3, ''));
      await disposing;
      await generatedError;
      expect(native.calls.sublist(native.calls.length - 2),
          <Object>['stop', 'unload']);
      expect(native.loadCount, 1);
    });

    test('dispose is idempotent and later operations fail sanitarily',
        () async {
      final native = FakeNative();
      final llama = JingyuLlamaCore(native);
      await llama.load(modelPath: 'model.gguf');
      await llama.dispose();
      await llama.dispose();

      expect(native.unloadCount, 1);
      await expectLater(
        llama.generate(prompt: 'prompt'),
        throwsA(isA<JingyuLlamaException>()
            .having((error) => error.code, 'code', 2)),
      );
      await expectLater(
        llama.load(modelPath: 'other.gguf'),
        throwsA(isA<JingyuLlamaException>()
            .having((error) => error.code, 'code', 2)),
      );
    });

    test('a failed replacement load cannot use the unloaded model', () async {
      final native = FakeNative();
      final llama = JingyuLlamaCore(native);
      await llama.load(modelPath: 'old.gguf');
      native.loadError = StateError('replacement failed');
      await expectLater(
        llama.load(modelPath: 'new.gguf'),
        throwsA(isA<JingyuLlamaException>()
            .having((error) => error.code, 'code', 1)),
      );
      native.loadError = null;

      final generated = llama.generate(prompt: 'must not start');
      expect(native.generateCount, 0);
      await expectLater(
        generated,
        throwsA(isA<JingyuLlamaException>()
            .having((error) => error.code, 'code', 2)),
      );
    });

    test('sanitizes unexpected errors without exposing prompt or path text',
        () async {
      final native = FakeNative()
        ..loadError = StateError('sensitive model path');
      final llama = JingyuLlamaCore(native);

      Object? failure;
      try {
        await llama.load(modelPath: 'sensitive model path');
      } on Object catch (error) {
        failure = error;
      }

      expect(failure, isA<JingyuLlamaException>());
      expect((failure! as JingyuLlamaException).code, 1);
      expect(failure.toString(), isNot(contains('sensitive model path')));
    });
  });

  test('public Windows calls fail without opening the Android library',
      () async {
    if (Platform.isAndroid) return;
    final llama = JingyuLlama();

    await expectLater(
      llama.load(modelPath: 'never-open-this.gguf'),
      throwsA(
          isA<JingyuLlamaException>().having((error) => error.code, 'code', 1)),
    );
  });

  test('public contract can be implemented by an app fake', () async {
    final JingyuLlama llama = FakePublicJingyuLlama();

    expect(await llama.generate(prompt: 'ignored'), 'fake reply');
  });
}

final class FakePublicJingyuLlama implements JingyuLlama {
  @override
  Future<void> load({
    required String modelPath,
    int contextSize = 2048,
    int threads = 4,
  }) async {}

  @override
  Future<String> generate(
          {required String prompt, int maxTokens = 256}) async =>
      'fake reply';

  @override
  Future<void> stop() async {}

  @override
  Future<void> dispose() async {}
}

final class LoadCall {
  const LoadCall(this.path, this.contextSize, this.threads);

  final String path;
  final int contextSize;
  final int threads;

  @override
  bool operator ==(Object other) =>
      other is LoadCall &&
      other.path == path &&
      other.contextSize == contextSize &&
      other.threads == threads;

  @override
  int get hashCode => Object.hash(path, contextSize, threads);

  @override
  String toString() => 'load';
}

final class GenerateCall {
  const GenerateCall(this.prompt, this.maxTokens);

  final String prompt;
  final int maxTokens;

  @override
  bool operator ==(Object other) =>
      other is GenerateCall &&
      other.prompt == prompt &&
      other.maxTokens == maxTokens;

  @override
  int get hashCode => Object.hash(prompt, maxTokens);

  @override
  String toString() => 'generate';
}

final class FakeNative implements LlamaNative {
  final calls = <Object>[];
  final pending = <Completer<LlamaGenerationResult>>[];
  Object? loadError;
  int loadCount = 0;
  int generateCount = 0;
  int unloadCount = 0;

  @override
  Future<int> load(String modelPath, int contextSize, int threads) async {
    loadCount += 1;
    calls.add(LoadCall(modelPath, contextSize, threads));
    if (loadError case final error?) throw error;
    return 0;
  }

  @override
  Future<LlamaGenerationResult> generate(String prompt, int maxTokens) {
    generateCount += 1;
    calls.add(GenerateCall(prompt, maxTokens));
    final completer = Completer<LlamaGenerationResult>();
    pending.add(completer);
    return completer.future;
  }

  @override
  void stop() {
    calls.add('stop');
  }

  @override
  Future<int> unload() async {
    unloadCount += 1;
    calls.add('unload');
    return 0;
  }

  void finishGenerate(LlamaGenerationResult result) {
    pending.removeAt(0).complete(result);
  }
}

Future<void> _flushMicrotasks() => Future<void>.delayed(Duration.zero);
