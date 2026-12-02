import 'dart:async';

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

  void stop();

  Future<int> unload();
}

/// Shared lifecycle implementation used by the public Android entry point.
class JingyuLlamaCore {
  JingyuLlamaCore(this._native);

  final LlamaNative _native;
  Future<LlamaGenerationResult>? _active;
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
    if (_active != null || _loadOperation != null) {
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

  Future<void> stop() async {
    final active = _active;
    final loading = _loadOperation;
    // An idle close is a no-op: never arm native cancellation for the next job.
    if (active == null && loading == null) return;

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
