import 'dart:async';
import 'dart:convert';

/// A sanitized native status. Native details, prompts, and paths are excluded.
final class JingyuLlamaException implements Exception {
  const JingyuLlamaException(this.code);

  /// 1 generic/native, 2 invalid argument/load, 3 cancelled, 4 overflow, 5 busy.
  final int code;

  @override
  String toString() => 'JingyuLlamaException($code)';
}

/// The complete result of one synchronous native generation.
final class LlamaGenerationResult {
  const LlamaGenerationResult(this.code, this.text);

  final int code;
  final String text;
}

/// Internal native seam. Production uses Android FFI; tests use a fake.
abstract interface class LlamaNative {
  Future<int> load(String modelPath, int contextSize, int threads);

  Future<LlamaGenerationResult> generate(String prompt, int maxTokens);

  /// Pull-style streaming generation returning raw UTF-8 bytes.
  ///
  /// Chunks are emitted in native order and may split a multi-byte character.
  /// A terminal non-zero native status is delivered as a [JingyuLlamaException]
  /// carrying that sanitized code (1..5), followed by the stream closing; a
  /// successful generation closes without an error.
  ///
  /// Cancelling the returned subscription aborts the native generation if one
  /// has begun and completes only after native work has exited. Cancelling a
  /// stream whose native generation has not begun must not leave a stop armed
  /// that could cancel a later generation.
  Stream<List<int>> generateRawStream(String prompt, int maxTokens);

  /// Arms cancellation for active native work. Must be safe from another
  /// thread/isolate and must not block until the generation has finished.
  void stop();

  Future<int> unload();
}

/// Sink receiving complete decoded strings from the incremental UTF-8 decoder.
final class _StringChunkSink implements Sink<String> {
  _StringChunkSink(this._onChunk);

  final void Function(String chunk) _onChunk;

  @override
  void add(String data) {
    if (data.isNotEmpty) _onChunk(data);
  }

  @override
  void close() {}
}

/// Bookkeeping for one in-flight [JingyuLlamaCore.generateStream] call.
final class _StreamJob {
  final Completer<int> done = Completer<int>();
  bool malformed = false;
  bool cancelled = false;
}

/// Shared lifecycle implementation used by the public Android entry point.
class JingyuLlamaCore {
  JingyuLlamaCore(this._native);

  final LlamaNative _native;
  Future<LlamaGenerationResult>? _active;
  _StreamJob? _streamJob;
  Future<int>? _loadOperation;
  Future<void>? _disposeOperation;
  bool _loaded = false;
  bool _disposed = false;

  Future<void> load({
    required String modelPath,
    int contextSize = 2048,
    int threads = 4,
  }) {
    if (_disposed || contextSize <= 0 || threads <= 0) {
      return Future<void>.error(const JingyuLlamaException(2));
    }
    if (_loadOperation != null) {
      return Future<void>.error(const JingyuLlamaException(5));
    }

    _loaded = false;
    try {
      final operation = _loadAfterJoin(modelPath, contextSize, threads);
      _loadOperation = operation;
      return _finishLoad(operation);
    } on Object catch (error) {
      return Future<void>.error(_sanitize(error));
    }
  }

  Future<int> _loadAfterJoin(
    String modelPath,
    int contextSize,
    int threads,
  ) async {
    await stop();
    return _native.load(modelPath, contextSize, threads);
  }

  Future<void> _finishLoad(Future<int> operation) async {
    try {
      _checkCode(await operation);
      _loaded = true;
    } on Object catch (error) {
      throw _sanitize(error);
    } finally {
      if (identical(_loadOperation, operation)) _loadOperation = null;
    }
  }

  Future<String> generate({required String prompt, int maxTokens = 256}) {
    if (_disposed || !_loaded || maxTokens <= 0) {
      return Future<String>.error(const JingyuLlamaException(2));
    }
    if (_active != null || _streamJob != null || _loadOperation != null) {
      return Future<String>.error(const JingyuLlamaException(5));
    }

    try {
      final operation = _native.generate(prompt, maxTokens);
      _active = operation;
      return _finishGenerate(operation);
    } on Object catch (error) {
      return Future<String>.error(_sanitize(error));
    }
  }

  Future<String> _finishGenerate(
    Future<LlamaGenerationResult> operation,
  ) async {
    try {
      final result = await operation;
      _checkCode(result.code);
      return result.text;
    } on Object catch (error) {
      throw _sanitize(error);
    } finally {
      if (identical(_active, operation)) _active = null;
    }
  }

  /// Streams one greedy generation as decoded text chunks.
  ///
  /// The stream is single-subscription and starts native work when listened
  /// to. It emits decoded UTF-8 as soon as native token bytes arrive and
  /// buffers incomplete multi-byte sequences across chunk boundaries, so a
  /// character split between two native chunks is never replaced. Only one
  /// generation (streaming or [generate]) may be active per instance; a
  /// concurrent attempt fails with code 5.
  ///
  /// Cancelling the subscription aborts the native generation and completes
  /// only after native work has exited. Calling [stop] or [dispose] while the
  /// stream is active aborts the generation as well; the listener then
  /// receives [JingyuLlamaException] with code 3 (or the sanitized native
  /// error) before the stream closes. Invalid or truncated UTF-8 is reported
  /// as code 1. A later generation works after cancellation because every
  /// terminal path resets native cancellation state.
  Stream<String> generateStream({required String prompt, int maxTokens = 256}) {
    late final StreamController<String> controller;
    _StreamJob? job;
    // Cancelled in onCancel and in the malformed-input abort path below.
    // ignore: cancel_subscriptions
    StreamSubscription<List<int>>? rawSubscription;
    ByteConversionSink? decoder;
    var outputClosed = false;

    void closeOutput() {
      if (outputClosed) return;
      outputClosed = true;
      if (!controller.isClosed) controller.close();
    }

    void completeJob(_StreamJob current, int code) {
      if (!identical(job, current)) return;
      job = null;
      if (identical(_streamJob, current)) _streamJob = null;
      if (!current.done.isCompleted) {
        current.done.complete(_validCode(code) || code == 0 ? code : 1);
      }
    }

    void finish(_StreamJob current, int code, {bool emitError = true}) {
      if (!identical(job, current)) return;
      if (emitError && code != 0 && !outputClosed && !controller.isClosed) {
        controller.addError(JingyuLlamaException(_validCode(code) ? code : 1));
      }
      closeOutput();
      completeJob(current, code);
    }

    final chunkSink = _StringChunkSink((String chunk) {
      if (!outputClosed && !controller.isClosed) controller.add(chunk);
    });

    Future<void> abortMalformed(_StreamJob current) async {
      final subscription = rawSubscription;
      if (subscription != null) {
        try {
          await subscription.cancel();
        } on Object {
          // Sanitized below regardless.
        }
      }
      finish(current, 1);
    }

    void onListen() {
      if (_disposed || !_loaded || maxTokens <= 0) {
        controller.addError(const JingyuLlamaException(2));
        closeOutput();
        return;
      }
      if (_active != null || _streamJob != null || _loadOperation != null) {
        controller.addError(const JingyuLlamaException(5));
        closeOutput();
        return;
      }
      final current = _StreamJob();
      job = current;
      _streamJob = current;
      try {
        final raw = _native.generateRawStream(prompt, maxTokens);
        // Closed in the stream's onDone handler below.
        // ignore: close_sinks
        final sink = utf8.decoder.startChunkedConversion(chunkSink);
        decoder = sink;
        rawSubscription = raw.listen(
          (List<int> bytes) {
            if (!identical(job, current) || decoder == null) return;
            try {
              sink.add(bytes);
            } on Object {
              // Invalid UTF-8: abort native work, wait for it to exit, then
              // report a sanitized generic failure.
              current.malformed = true;
              decoder = null;
              unawaited(abortMalformed(current));
            }
          },
          onError: (Object error, StackTrace stackTrace) {
            if (!identical(job, current) || current.malformed) return;
            finish(current, _codeOf(error));
          },
          onDone: () {
            if (!identical(job, current) || current.malformed) return;
            final sink = decoder;
            decoder = null;
            if (sink != null) {
              try {
                sink.close();
              } on Object {
                // Incomplete trailing UTF-8 sequence.
                current.malformed = true;
                unawaited(abortMalformed(current));
                return;
              }
            }
            finish(current, 0);
          },
          cancelOnError: false,
        );
      } on Object {
        current.malformed = true;
        decoder = null;
        finish(current, 1);
      }
    }

    Future<void> onCancel() async {
      final current = job;
      if (current == null) return;
      current.cancelled = true;
      final subscription = rawSubscription;
      if (subscription != null) {
        try {
          // The raw stream's cancel contract aborts native work and completes
          // only after it has exited.
          await subscription.cancel();
        } on Object {
          // Cancellation is still reported as done; details stay sanitized.
        }
      }
      decoder = null;
      finish(current, 3, emitError: false);
    }

    controller = StreamController<String>(
      onListen: onListen,
      onCancel: onCancel,
    );
    return controller.stream;
  }

  Future<void> stop() async {
    final active = _active;
    final loading = _loadOperation;
    final streaming = _streamJob;
    // An idle close is a no-op: never arm native cancellation for the next job.
    if (active == null && loading == null && streaming == null) return;

    JingyuLlamaException? signalFailure;
    try {
      _native.stop();
    } on Object catch (error) {
      signalFailure = _sanitize(error);
    }

    JingyuLlamaException? joinFailure;
    if (active != null) {
      try {
        _checkCode((await active).code);
      } on Object catch (error) {
        final sanitized = _sanitize(error);
        if (sanitized.code != 3) joinFailure = sanitized;
      }
    }
    if (streaming != null) {
      try {
        _checkCode(await streaming.done.future);
      } on Object catch (error) {
        final sanitized = _sanitize(error);
        if (sanitized.code != 3) joinFailure ??= sanitized;
      }
    }
    if (loading != null) {
      try {
        _checkCode(await loading);
      } on Object catch (error) {
        final sanitized = _sanitize(error);
        if (sanitized.code != 3) joinFailure ??= sanitized;
      }
    }

    if (signalFailure != null) throw signalFailure;
    if (joinFailure != null) throw joinFailure;
  }

  Future<void> dispose() {
    _disposed = true;
    return _disposeOperation ??= _dispose();
  }

  Future<void> _dispose() async {
    JingyuLlamaException? failure;
    try {
      await stop();
    } on Object catch (error) {
      failure = _sanitize(error);
    }

    final loading = _loadOperation;
    if (loading != null) {
      try {
        await loading;
      } on Object catch (error) {
        failure ??= _sanitize(error);
      }
    }

    try {
      _checkCode(await _native.unload());
    } on Object catch (error) {
      failure ??= _sanitize(error);
    } finally {
      _loaded = false;
    }

    if (failure != null) throw failure;
  }

  static int _codeOf(Object error) {
    if (error is JingyuLlamaException && _validCode(error.code)) {
      return error.code;
    }
    return 1;
  }

  static void _checkCode(int code) {
    if (code == 0) return;
    throw JingyuLlamaException(_validCode(code) ? code : 1);
  }

  static JingyuLlamaException _sanitize(Object error) {
    if (error is JingyuLlamaException && _validCode(error.code)) return error;
    return const JingyuLlamaException(1);
  }

  static bool _validCode(int code) => code >= 1 && code <= 5;
}
