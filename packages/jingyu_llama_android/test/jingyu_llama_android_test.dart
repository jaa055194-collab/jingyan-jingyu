import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_llama_android/jingyu_llama_android.dart';
import 'package:jingyu_llama_android/src/android_native.dart';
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

  group('JingyuLlamaCore streaming', () {
    test('emits decoded chunks in order across split UTF-8 byte boundaries',
        () async {
      final native = FakeNative();
      final llama = JingyuLlamaCore(native);
      await llama.load(
        modelPath: 'model.gguf',
        contextSize: 2048,
        threads: 4,
      );
      final events = <String>[];
      final errors = <Object>[];
      final done = Completer<void>();
      final subscription =
          llama.generateStream(prompt: 'secret prompt', maxTokens: 16).listen(
                events.add,
                onError: (Object error) => errors.add(error),
                onDone: () {
                  if (!done.isCompleted) done.complete();
                },
              );
      await _flushMicrotasks();
      expect(native.streamPrompts, [('secret prompt', 16)]);

      // "你好世界" in UTF-8: e4 bd a0 | e5 a5 bd | e4 b8 96 | e7 95 8c.
      // Every chunk boundary splits a multi-byte character.
      native.emitStream(const [0xe4]);
      await _flushMicrotasks();
      expect(events, isEmpty);

      native.emitStream(const [0xbd, 0xa0, 0xe5]);
      await _flushMicrotasks();
      expect(events, ['你']);

      native.emitStream(const [0xa5, 0xbd, 0xe4, 0xb8]);
      await _flushMicrotasks();
      expect(events, ['你', '好']);

      native.emitStream(const [0x96, 0xe7, 0x95, 0x8c]);
      await _flushMicrotasks();
      // The decoder emits every complete character from this chunk at once.
      expect(events, ['你', '好', '世界']);

      native.finishStream();
      await done.future;
      expect(errors, isEmpty);
      expect(events.join(), '你好世界');
      expect(events.any((chunk) => chunk.contains('\uFFFD')), isFalse);
      await subscription.cancel();
    });

    test('emits chunks before completion and closes on empty output', () async {
      final native = FakeNative();
      final llama = JingyuLlamaCore(native);
      await llama.load(modelPath: 'model.gguf');

      final events = <String>[];
      final errors = <Object>[];
      final done = Completer<void>();
      llama.generateStream(prompt: 'prompt', maxTokens: 8).listen(
            events.add,
            onError: (Object error) => errors.add(error),
            onDone: () {
              if (!done.isCompleted) done.complete();
            },
          );
      await _flushMicrotasks();
      native.emitStream(utf8.encode('first '));
      await _flushMicrotasks();
      expect(events, ['first ']);
      expect(done.isCompleted, isFalse);
      native.emitStream(utf8.encode('second'));
      await _flushMicrotasks();
      native.finishStream();
      await done.future;
      expect(events, ['first ', 'second']);
      expect(errors, isEmpty);

      final emptyEvents = <String>[];
      final emptyErrors = <Object>[];
      final emptyDone = Completer<void>();
      llama.generateStream(prompt: 'empty', maxTokens: 8).listen(
            emptyEvents.add,
            onError: (Object error) => emptyErrors.add(error),
            onDone: () {
              if (!emptyDone.isCompleted) emptyDone.complete();
            },
          );
      await _flushMicrotasks();
      native.finishStream();
      await emptyDone.future;
      expect(emptyEvents, isEmpty);
      expect(emptyErrors, isEmpty);
    });

    for (final code in [1, 2, 4, 5]) {
      test('reports native stream status $code sanitarily', () async {
        final native = FakeNative();
        final llama = JingyuLlamaCore(native);
        await llama.load(modelPath: 'model.gguf');
        final errors = <Object>[];
        final done = Completer<void>();
        llama
            .generateStream(prompt: 'private-prompt-marker', maxTokens: 8)
            .listen(
              (_) {},
              onError: (Object error) => errors.add(error),
              onDone: () {
                if (!done.isCompleted) done.complete();
              },
            );
        await _flushMicrotasks();
        native.failStream(code);
        await done.future;

        expect(errors, hasLength(1));
        final failure = errors.single;
        expect(failure, isA<JingyuLlamaException>());
        expect((failure as JingyuLlamaException).code, code);
        expect(failure.toString(), isNot(contains('private-prompt-marker')));
        expect(failure.toString(), isNot(contains('model.gguf')));
      });
    }

    test('sanitizes an unclassified native stream error to code 1', () async {
      final native = FakeNative();
      final llama = JingyuLlamaCore(native);
      await llama.load(modelPath: 'model.gguf');
      final errors = <Object>[];
      final done = Completer<void>();
      llama
          .generateStream(prompt: 'private-prompt-marker', maxTokens: 8)
          .listen(
            (_) {},
            onError: (Object error) => errors.add(error),
            onDone: () {
              if (!done.isCompleted) done.complete();
            },
          );
      await _flushMicrotasks();
      native.failStreamWith(StateError('sensitive native detail'));
      await done.future;

      expect(errors, hasLength(1));
      final failure = errors.single;
      expect(failure, isA<JingyuLlamaException>());
      expect((failure as JingyuLlamaException).code, 1);
      expect(failure.toString(), isNot(contains('sensitive native detail')));
      expect(failure.toString(), isNot(contains('private-prompt-marker')));
    });

    test('sanitizes a synchronous native stream failure to code 1', () async {
      final native = FakeNative()
        ..streamError = StateError('sensitive native stream detail');
      final llama = JingyuLlamaCore(native);
      await llama.load(modelPath: 'model.gguf');
      final errors = <Object>[];
      final done = Completer<void>();
      llama
          .generateStream(prompt: 'private-prompt-marker', maxTokens: 8)
          .listen(
            (_) {},
            onError: (Object error) => errors.add(error),
            onDone: () {
              if (!done.isCompleted) done.complete();
            },
          );
      await done.future;

      expect(errors, hasLength(1));
      final failure = errors.single;
      expect(failure, isA<JingyuLlamaException>());
      expect((failure as JingyuLlamaException).code, 1);
      expect(failure.toString(), isNot(contains('sensitive native stream')));
      // A failed start never leaves the instance busy.
      final retry = llama.generate(prompt: 'retry');
      native.finishGenerate(const LlamaGenerationResult(0, 'recovered'));
      expect(await retry, 'recovered');
    });

    test('invalid UTF-8 mid-stream aborts with code 1 and no replacement',
        () async {
      final native = FakeNative();
      final llama = JingyuLlamaCore(native);
      await llama.load(modelPath: 'model.gguf');
      final events = <String>[];
      final errors = <Object>[];
      final done = Completer<void>();
      llama.generateStream(prompt: 'prompt', maxTokens: 8).listen(
            events.add,
            onError: (Object error) => errors.add(error),
            onDone: () {
              if (!done.isCompleted) done.complete();
            },
          );
      await _flushMicrotasks();
      native.emitStream(const [0xe4, 0xbd, 0xa0]);
      await _flushMicrotasks();
      native.emitStream(const [0xff, 0xfe]);
      await done.future;

      expect(events, ['你']);
      expect(events.join().contains('\uFFFD'), isFalse);
      expect(errors, hasLength(1));
      expect((errors.single as JingyuLlamaException).code, 1);
      // The malformed stream must not leave native work active.
      final retry = llama.generate(prompt: 'retry');
      native.finishGenerate(const LlamaGenerationResult(0, 'recovered'));
      expect(await retry, 'recovered');
    });

    test('truncated trailing UTF-8 aborts with code 1', () async {
      final native = FakeNative();
      final llama = JingyuLlamaCore(native);
      await llama.load(modelPath: 'model.gguf');
      final events = <String>[];
      final errors = <Object>[];
      final done = Completer<void>();
      llama.generateStream(prompt: 'prompt', maxTokens: 8).listen(
            events.add,
            onError: (Object error) => errors.add(error),
            onDone: () {
              if (!done.isCompleted) done.complete();
            },
          );
      await _flushMicrotasks();
      native.emitStream(const [0xe4, 0xbd]);
      await _flushMicrotasks();
      expect(events, isEmpty);
      native.finishStream();
      await done.future;

      expect(events, isEmpty);
      expect(errors, hasLength(1));
      expect((errors.single as JingyuLlamaException).code, 1);
    });

    test('stop during a stream signals native, joins, and reports code 3',
        () async {
      final native = FakeNative();
      final llama = JingyuLlamaCore(native);
      await llama.load(modelPath: 'model.gguf');
      final events = <String>[];
      Object? error;
      final done = Completer<void>();
      llama.generateStream(prompt: 'secret prompt', maxTokens: 16).listen(
            events.add,
            onError: (Object caught) => error = caught,
            onDone: () {
              if (!done.isCompleted) done.complete();
            },
          );
      await _flushMicrotasks();
      native.emitStream(utf8.encode('partial'));
      await _flushMicrotasks();
      expect(events, ['partial']);

      var stopped = false;
      final stopping = llama.stop().then((_) => stopped = true);
      await _flushMicrotasks();
      expect(native.calls.last, 'stop');
      expect(stopped, isFalse);

      // The native generation is still running until it observes the stop.
      native.failStream(3);
      await stopping;
      await done.future;
      expect(stopped, isTrue);
      expect((error! as JingyuLlamaException).code, 3);
      expect(error.toString(), isNot(contains('secret prompt')));
      // No unload happens as part of a stop.
      expect(native.unloadCount, 0);
    });

    test('stop right after listening cancels before the first chunk', () async {
      final native = FakeNative();
      final llama = JingyuLlamaCore(native);
      await llama.load(modelPath: 'model.gguf');
      final events = <String>[];
      Object? error;
      final done = Completer<void>();
      llama.generateStream(prompt: 'prompt', maxTokens: 8).listen(
            events.add,
            onError: (Object caught) => error = caught,
            onDone: () {
              if (!done.isCompleted) done.complete();
            },
          );
      await _flushMicrotasks();

      final stopping = llama.stop();
      await _flushMicrotasks();
      expect(native.calls.last, 'stop');
      native.failStream(3);
      await stopping;
      await done.future;
      expect(events, isEmpty);
      expect((error! as JingyuLlamaException).code, 3);
    });

    test('cancelling the subscription aborts, joins, and allows a retry',
        () async {
      final native = FakeNative();
      final llama = JingyuLlamaCore(native);
      await llama.load(modelPath: 'model.gguf');
      final gate = Completer<void>();
      native.streamCancelGate = gate;
      final events = <String>[];
      final subscription = llama
          .generateStream(prompt: 'first', maxTokens: 8)
          .listen(events.add);
      await _flushMicrotasks();
      native.emitStream(utf8.encode('ab'));
      await _flushMicrotasks();
      expect(events, ['ab']);

      var cancelled = false;
      final cancelling = subscription.cancel().then((_) => cancelled = true);
      await _flushMicrotasks();
      expect(native.rawCancelCount, 1);
      expect(cancelled, isFalse);
      // The old generation still owns the instance until it has exited.
      await expectLater(
        llama.generate(prompt: 'second'),
        throwsA(
          isA<JingyuLlamaException>().having((error) => error.code, 'code', 5),
        ),
      );

      gate.complete();
      await cancelling;
      expect(cancelled, isTrue);

      final retry = llama.generate(prompt: 'retry');
      native.finishGenerate(const LlamaGenerationResult(0, 'recovered'));
      expect(await retry, 'recovered');
    });

    test('cancelled stream followed by a fresh stream works', () async {
      final native = FakeNative();
      final llama = JingyuLlamaCore(native);
      await llama.load(modelPath: 'model.gguf');
      final firstEvents = <String>[];
      final firstSubscription = llama
          .generateStream(prompt: 'first', maxTokens: 8)
          .listen(firstEvents.add);
      await _flushMicrotasks();
      native.emitStream(utf8.encode('old'));
      await _flushMicrotasks();
      await firstSubscription.cancel();
      expect(firstEvents, ['old']);

      final secondEvents = <String>[];
      final secondErrors = <Object>[];
      final done = Completer<void>();
      llama.generateStream(prompt: 'second', maxTokens: 8).listen(
            secondEvents.add,
            onError: (Object error) => secondErrors.add(error),
            onDone: () {
              if (!done.isCompleted) done.complete();
            },
          );
      await _flushMicrotasks();
      native.emitStream(utf8.encode('新的'));
      await _flushMicrotasks();
      native.finishStream();
      await done.future;
      expect(secondEvents.join(), '新的');
      expect(secondErrors, isEmpty);
    });

    test('dispose during a stream stops, joins, and only then unloads',
        () async {
      final native = FakeNative();
      final llama = JingyuLlamaCore(native);
      await llama.load(modelPath: 'model.gguf');
      final events = <String>[];
      Object? error;
      final done = Completer<void>();
      llama.generateStream(prompt: 'prompt', maxTokens: 8).listen(
            events.add,
            onError: (Object caught) => error = caught,
            onDone: () {
              if (!done.isCompleted) done.complete();
            },
          );
      await _flushMicrotasks();
      native.emitStream(utf8.encode('partial'));
      await _flushMicrotasks();

      var disposed = false;
      final disposing = llama.dispose().then((_) => disposed = true);
      await _flushMicrotasks();
      expect(native.unloadCount, 0);
      expect(disposed, isFalse);

      native.failStream(3);
      await disposing;
      await done.future;
      expect(disposed, isTrue);
      expect(events, ['partial']);
      expect((error! as JingyuLlamaException).code, 3);
      expect(
        native.calls.sublist(native.calls.length - 2),
        <Object>['stop', 'unload'],
      );
      expect(native.loadCount, 1);
    });

    test('late and idle stops cannot poison the next generation', () async {
      final native = FakeNative();
      final llama = JingyuLlamaCore(native);
      await llama.load(modelPath: 'model.gguf');

      final idleStopsBefore =
          native.calls.where((call) => call == 'stop').length;
      await llama.stop();
      expect(
        native.calls.where((call) => call == 'stop').length,
        idleStopsBefore,
      );

      Object? error;
      final firstDone = Completer<void>();
      llama.generateStream(prompt: 'first', maxTokens: 8).listen(
            (_) {},
            onError: (Object caught) => error = caught,
            onDone: () {
              if (!firstDone.isCompleted) firstDone.complete();
            },
          );
      await _flushMicrotasks();
      final stopping = llama.stop();
      await _flushMicrotasks();
      native.failStream(3);
      await stopping;
      await firstDone.future;
      expect((error! as JingyuLlamaException).code, 3);

      // A second stop after cancellation is idle and must not reach native.
      final stopsAfterCancel =
          native.calls.where((call) => call == 'stop').length;
      await llama.stop();
      expect(
        native.calls.where((call) => call == 'stop').length,
        stopsAfterCancel,
      );

      final retryEvents = <String>[];
      final retryErrors = <Object>[];
      final retryDone = Completer<void>();
      llama.generateStream(prompt: 'retry', maxTokens: 8).listen(
            retryEvents.add,
            onError: (Object caught) => retryErrors.add(caught),
            onDone: () {
              if (!retryDone.isCompleted) retryDone.complete();
            },
          );
      await _flushMicrotasks();
      native.emitStream(utf8.encode('恢复'));
      await _flushMicrotasks();
      native.finishStream();
      await retryDone.future;
      expect(retryEvents.join(), '恢复');
      expect(retryErrors, isEmpty);

      // The one-shot entry is usable again as well.
      final sync = llama.generate(prompt: 'sync');
      native.finishGenerate(const LlamaGenerationResult(0, 'sync ok'));
      expect(await sync, 'sync ok');
    });

    test('only one stream or one-shot generation may be active', () async {
      final native = FakeNative();
      final llama = JingyuLlamaCore(native);
      await llama.load(modelPath: 'model.gguf');
      final done = Completer<void>();
      llama.generateStream(prompt: 'first', maxTokens: 8).listen(
        (_) {},
        onDone: () {
          if (!done.isCompleted) done.complete();
        },
      );
      await _flushMicrotasks();

      await expectLater(
        llama.generateStream(prompt: 'second', maxTokens: 8),
        emitsError(
          isA<JingyuLlamaException>().having((error) => error.code, 'code', 5),
        ),
      );
      await expectLater(
        llama.generate(prompt: 'sync'),
        throwsA(
          isA<JingyuLlamaException>().having((error) => error.code, 'code', 5),
        ),
      );
      expect(native.streamCount, 1);
      expect(native.generateCount, 0);

      native.finishStream();
      await done.future;

      // A running one-shot generation also rejects a stream.
      final sync = llama.generate(prompt: 'sync');
      await expectLater(
        llama.generateStream(prompt: 'stream', maxTokens: 8),
        emitsError(
          isA<JingyuLlamaException>().having((error) => error.code, 'code', 5),
        ),
      );
      native.finishGenerate(const LlamaGenerationResult(0, 'sync ok'));
      expect(await sync, 'sync ok');
    });

    test('load during a stream stops and joins it before replacing the model',
        () async {
      final native = FakeNative();
      final llama = JingyuLlamaCore(native);
      await llama.load(modelPath: 'old.gguf');
      Object? error;
      final done = Completer<void>();
      llama.generateStream(prompt: 'prompt', maxTokens: 8).listen(
            (_) {},
            onError: (Object caught) => error = caught,
            onDone: () {
              if (!done.isCompleted) done.complete();
            },
          );
      await _flushMicrotasks();

      final loading = llama.load(modelPath: 'new.gguf');
      await _flushMicrotasks();
      expect(native.loadCount, 1);
      expect(native.calls.last, 'stop');

      native.failStream(3);
      await loading;
      await done.future;
      expect((error! as JingyuLlamaException).code, 3);
      expect(native.loadCount, 2);
      expect(native.calls.last, const LoadCall('new.gguf', 2048, 4));
    });

    test('a second load while one is in progress is rejected with code 5',
        () async {
      final native = FakeNative()..loadGate = Completer<void>();
      final llama = JingyuLlamaCore(native);
      final loading = llama.load(modelPath: 'model.gguf');
      await _flushMicrotasks();

      await expectLater(
        llama.load(modelPath: 'second.gguf'),
        throwsA(
          isA<JingyuLlamaException>().having((error) => error.code, 'code', 5),
        ),
      );
      native.loadGate!.complete();
      await loading;
      expect(native.loadCount, 1);
    });

    test('a cancelled stream cannot leave unload running beyond dispose',
        () async {
      final native = FakeNative();
      final llama = JingyuLlamaCore(native);
      await llama.load(modelPath: 'model.gguf');
      final subscription =
          llama.generateStream(prompt: 'prompt', maxTokens: 8).listen((_) {});
      await _flushMicrotasks();
      await subscription.cancel();
      await llama.dispose();
      expect(native.calls.last, 'unload');
      expect(native.unloadCount, 1);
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
    // Streaming is rejected before any native call: the model never loaded.
    await expectLater(
      llama.generateStream(prompt: 'never-open-this', maxTokens: 8),
      emitsError(
        isA<JingyuLlamaException>().having((error) => error.code, 'code', 2),
      ),
    );
    // The FFI seam rejects non-Android platforms before opening the library.
    expect(
      () => AndroidLlamaNative().generateRawStream('never-open-this', 8),
      throwsA(
        isA<JingyuLlamaException>().having((error) => error.code, 'code', 1),
      ),
    );
  });

  test('public contract can be implemented by an app fake', () async {
    final JingyuLlama llama = FakePublicJingyuLlama();

    expect(await llama.generate(prompt: 'ignored'), 'fake reply');
    expect(
      await llama.generateStream(prompt: 'ignored').join(),
      'fake stream',
    );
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
  Stream<String> generateStream({
    required String prompt,
    int maxTokens = 256,
  }) =>
      Stream<String>.fromIterable(const ['fake ', 'stream']);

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
  final streamPrompts = <(String, int)>[];
  Object? loadError;
  Object? streamError;
  Completer<void>? loadGate;
  Completer<void>? streamCancelGate;
  int loadCount = 0;
  int generateCount = 0;
  int streamCount = 0;
  int unloadCount = 0;
  int rawCancelCount = 0;
  StreamController<List<int>>? activeStream;

  @override
  Future<int> load(String modelPath, int contextSize, int threads) async {
    loadCount += 1;
    calls.add(LoadCall(modelPath, contextSize, threads));
    if (loadError case final error?) throw error;
    await loadGate?.future;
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
  Stream<List<int>> generateRawStream(String prompt, int maxTokens) {
    streamCount += 1;
    streamPrompts.add((prompt, maxTokens));
    if (streamError case final error?) throw error;
    // Closed by the test through activeStream/finishStream/failStream.
    // ignore: close_sinks
    late final StreamController<List<int>> controller;
    controller = StreamController<List<int>>(
      onCancel: () async {
        rawCancelCount += 1;
        final gate = streamCancelGate;
        if (gate != null) await gate.future;
        final active = activeStream;
        activeStream = null;
        if (active != null && !active.isClosed) {
          unawaited(active.close());
        }
      },
    );
    activeStream = controller;
    return controller.stream;
  }

  void emitStream(List<int> bytes) {
    final controller = activeStream;
    if (controller != null && !controller.isClosed) controller.add(bytes);
  }

  void failStream(int code) => failStreamWith(JingyuLlamaException(code));

  void failStreamWith(Object error) {
    final controller = activeStream;
    activeStream = null;
    if (controller == null || controller.isClosed) return;
    controller.addError(error);
    unawaited(controller.close());
  }

  void finishStream() {
    final controller = activeStream;
    activeStream = null;
    if (controller == null || controller.isClosed) return;
    unawaited(controller.close());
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
