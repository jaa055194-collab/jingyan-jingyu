// Public constructor names map to separately owned private native resources.
// ignore_for_file: prefer_initializing_formals

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;

import 'package:jingyu_llama_android/jingyu_llama_android.dart';

/// A sanitized chat message accepted by the device-local llama.cpp engine.
final class LocalModelMessage {
  const LocalModelMessage({required this.role, required this.content});

  final String role;
  final String content;
}

/// A complete, freshly allocated prompt for one native context. Special tokens
/// inside content cannot escape into another ChatML role.
String formatLocalChatMl(List<LocalModelMessage> messages) {
  final buffer = StringBuffer();
  for (final message in messages) {
    final content = message.content.replaceAll('<|', '< |');
    buffer.write('<|im_start|>${message.role}\n$content<|im_end|>\n');
  }
  buffer.write('<|im_start|>assistant\n');
  return buffer.toString();
}

enum LocalModelEngineFailure {
  invalidModel,
  invalidInput,
  notLoaded,
  busy,
  timeout,
  cancelled,
  invalidResponse,
  unavailable,
  disposed,
}

/// Errors deliberately exclude prompts, paths and native error bodies.
final class LocalModelEngineException implements Exception {
  const LocalModelEngineException(this.kind);

  final LocalModelEngineFailure kind;

  @override
  String toString() => 'LocalModelEngineException(${kind.name})';
}

/// The small seam that makes the native plugin replaceable in Dart tests.
/// Implementations must run native work off Flutter's UI thread.
abstract interface class LocalLlamaAdapter {
  Future<void> load(String path, int contextSize, int threads);

  Stream<String> generate(
    List<LocalModelMessage> messages, {
    required int maxTokens,
    required double temperature,
  });

  Future<void> stop();

  Future<void> dispose();
}

/// Production adapter: app-owned FFI bindings build llama.cpp from the pinned
/// source archive for Android ARM64. Each reply gets a fresh native context.
final class PluginLlamaAdapter implements LocalLlamaAdapter {
  PluginLlamaAdapter() : _native = JingyuLlama();

  final JingyuLlama _native;

  @override
  Future<void> load(String path, int contextSize, int threads) =>
      _native.load(modelPath: path, contextSize: contextSize, threads: threads);

  @override
  Stream<String> generate(
    List<LocalModelMessage> messages, {
    required int maxTokens,
    required double temperature,
  }) {
    if (temperature != 0) {
      return Stream<String>.error(
        StateError('Only greedy local sampling is enabled'),
      );
    }
    // The native plugin streams decoded chunks as tokens are produced; the
    // engine's one-shot completeChat still collects the same stream.
    return _native.generateStream(
      prompt: formatLocalChatMl(messages),
      maxTokens: maxTokens,
    );
  }

  @override
  Future<void> stop() => _native.stop();

  @override
  Future<void> dispose() => _native.dispose();
}

/// Bookkeeping for one in-flight [LlamaLocalModelEngine.streamChat] call.
final class _ChatStream {
  final Completer<void> done = Completer<void>();
  StreamSubscription<String>? subscription;
  Timer? timer;
  bool terminal = false;
  bool consumerCancelled = false;
  int bytes = 0;
}

/// One loaded model and at most one active generation. It never starts an
/// OpenAI-compatible service, emits audio, retries silently or falls back to a
/// cloud provider.
final class LlamaLocalModelEngine {
  LlamaLocalModelEngine({
    required Directory root,
    LocalLlamaAdapter Function()? adapterFactory,
  }) : _root = root,
       _adapterFactory = adapterFactory ?? PluginLlamaAdapter.new;

  final Directory _root;
  final LocalLlamaAdapter Function() _adapterFactory;

  LocalLlamaAdapter? _adapter;
  LocalLlamaAdapter? _pendingAdapter;
  File? _loaded;
  bool _busy = false;
  bool _generating = false;
  bool _cancelRequested = false;
  int _cancelEpoch = 0;
  bool _disposed = false;
  _ChatStream? _activeStream;

  bool get isLoaded => !_disposed && _loaded != null;
  bool get isGenerating => !_disposed && _generating;
  String? get loadedPath => _disposed ? null : _loaded?.absolute.path;

  Future<void> load(
    File model, {
    required int contextSize,
    required int threads,
  }) async {
    if (_disposed) {
      throw const LocalModelEngineException(LocalModelEngineFailure.disposed);
    }
    if (_busy) {
      throw const LocalModelEngineException(LocalModelEngineFailure.busy);
    }
    if (contextSize < 256 || contextSize > 8192 || threads < 1 || threads > 8) {
      throw const LocalModelEngineException(
        LocalModelEngineFailure.invalidInput,
      );
    }
    if (_loaded?.absolute.path == model.absolute.path) return;
    _busy = true;
    final epoch = _cancelEpoch;
    LocalLlamaAdapter? next;
    try {
      await _validateModel(model);
      if (epoch != _cancelEpoch) {
        throw const LocalModelEngineException(
          LocalModelEngineFailure.cancelled,
        );
      }
      final previous = _adapter;
      _adapter = null;
      _loaded = null;
      if (previous != null) await previous.dispose();
      if (epoch != _cancelEpoch) {
        throw const LocalModelEngineException(
          LocalModelEngineFailure.cancelled,
        );
      }
      next = _adapterFactory();
      _pendingAdapter = next;
      await next
          .load(model.absolute.path, contextSize, threads)
          .timeout(
            const Duration(minutes: 2),
            onTimeout: () => throw const LocalModelEngineException(
              LocalModelEngineFailure.timeout,
            ),
          );
      if (epoch != _cancelEpoch) {
        throw const LocalModelEngineException(
          LocalModelEngineFailure.cancelled,
        );
      }
      _adapter = next;
      _loaded = model.absolute;
    } on LocalModelEngineException {
      if (next != null) await next.dispose();
      rethrow;
    } on Object {
      if (next != null) {
        try {
          await next.dispose();
        } on Object {
          // Preserve the sanitized load failure rather than a native message.
        }
      }
      throw const LocalModelEngineException(
        LocalModelEngineFailure.unavailable,
      );
    } finally {
      _pendingAdapter = null;
      _busy = false;
    }
  }

  Future<void> _validateModel(File model) async {
    final rootPath = _root.absolute.path;
    final modelPath = model.absolute.path;
    final separator = Platform.pathSeparator;
    if (!modelPath.startsWith('$rootPath$separator') ||
        modelPath.contains('\u0000')) {
      throw const LocalModelEngineException(
        LocalModelEngineFailure.invalidModel,
      );
    }
    try {
      final length = await model.length();
      if (length < 8) throw const FormatException();
      final reader = await model.open();
      try {
        final magic = await reader.read(4);
        if (!_bytesEqual(magic, const [71, 71, 85, 70])) {
          throw const FormatException();
        }
      } finally {
        await reader.close();
      }
    } on LocalModelEngineException {
      rethrow;
    } on Object {
      throw const LocalModelEngineException(
        LocalModelEngineFailure.invalidModel,
      );
    }
  }

  static bool _bytesEqual(List<int> left, List<int> right) {
    if (left.length != right.length) return false;
    for (var index = 0; index < left.length; index++) {
      if (left[index] != right[index]) return false;
    }
    return true;
  }

  Future<String> completeChat(
    List<LocalModelMessage> messages, {
    required int maxTokens,
    double temperature = 0,
    Duration timeout = const Duration(seconds: 60),
    int maxReplyBytes = 64 * 1024,
  }) async {
    if (_disposed) {
      throw const LocalModelEngineException(LocalModelEngineFailure.disposed);
    }
    if (_loaded == null || _adapter == null) {
      throw const LocalModelEngineException(LocalModelEngineFailure.notLoaded);
    }
    if (_busy) {
      throw const LocalModelEngineException(LocalModelEngineFailure.busy);
    }
    if (maxTokens < 1 ||
        maxTokens > 512 ||
        timeout <= Duration.zero ||
        timeout > const Duration(minutes: 5) ||
        maxReplyBytes < 1 ||
        maxReplyBytes > 64 * 1024 ||
        messages.isEmpty ||
        messages.length > 65) {
      throw const LocalModelEngineException(
        LocalModelEngineFailure.invalidInput,
      );
    }
    var inputBytes = 0;
    for (final message in messages) {
      if (!const {'system', 'user', 'assistant'}.contains(message.role) ||
          message.content.trim().isEmpty ||
          message.content.contains('\u0000')) {
        throw const LocalModelEngineException(
          LocalModelEngineFailure.invalidInput,
        );
      }
      inputBytes += utf8.encode(message.content).length;
      if (inputBytes > 256 * 1024) {
        throw const LocalModelEngineException(
          LocalModelEngineFailure.invalidInput,
        );
      }
    }

    _busy = true;
    _generating = true;
    _cancelRequested = false;
    final adapter = _adapter!;
    final output = BytesBuilder(copy: false);
    final done = Completer<void>();
    StreamSubscription<String>? subscription;
    var failed = false;
    try {
      final stream = adapter.generate(
        List.unmodifiable(messages),
        maxTokens: maxTokens,
        temperature: temperature,
      );
      subscription = stream.listen(
        (token) {
          if (done.isCompleted) return;
          final bytes = utf8.encode(token);
          if (output.length + bytes.length > maxReplyBytes) {
            failed = true;
            done.completeError(
              const LocalModelEngineException(
                LocalModelEngineFailure.invalidResponse,
              ),
            );
            return;
          }
          output.add(bytes);
        },
        onError: (Object _) {
          failed = true;
          if (!done.isCompleted) {
            done.completeError(
              const LocalModelEngineException(
                LocalModelEngineFailure.unavailable,
              ),
            );
          }
        },
        onDone: () {
          if (!done.isCompleted) done.complete();
        },
        cancelOnError: false,
      );
      await done.future.timeout(timeout);
      if (_cancelRequested) {
        throw const LocalModelEngineException(
          LocalModelEngineFailure.cancelled,
        );
      }
      final text = utf8.decode(output.takeBytes()).trim();
      if (text.isEmpty || text.contains('\u0000')) {
        throw const LocalModelEngineException(
          LocalModelEngineFailure.invalidResponse,
        );
      }
      return text;
    } on TimeoutException {
      failed = true;
      throw const LocalModelEngineException(LocalModelEngineFailure.timeout);
    } on LocalModelEngineException {
      failed = true;
      rethrow;
    } on Object {
      failed = true;
      throw const LocalModelEngineException(
        LocalModelEngineFailure.unavailable,
      );
    } finally {
      if (failed) {
        try {
          await adapter.stop();
        } on Object {
          // Sanitize native failures; cancellation remains best-effort here.
        }
      }
      await subscription?.cancel();
      _generating = false;
      _cancelRequested = false;
      _busy = false;
    }
  }

  /// Streams one bounded chat completion as decoded text chunks.
  ///
  /// The returned stream is single-subscription and starts native work when
  /// listened to. It keeps [completeChat]'s guarantees for the streaming path:
  /// the same input validation, a single active generation at a time
  /// ([LocalModelEngineFailure.busy]), a deadline over the whole generation
  /// ([LocalModelEngineFailure.timeout]), a cumulative UTF-8 reply-byte cap
  /// ([LocalModelEngineFailure.invalidResponse]), an empty/NUL reply rejected
  /// as [LocalModelEngineFailure.invalidResponse], and sanitized exceptions
  /// that never carry prompts, paths or native details.
  ///
  /// [cancel] aborts an active stream with [LocalModelEngineFailure.cancelled]
  /// and returns only after the native generation has exited; [dispose] aborts
  /// it with [LocalModelEngineFailure.disposed]; a late or idle [cancel]
  /// cannot poison the next generation. Cancelling the subscription directly
  /// aborts native work and waits for it to exit without delivering an error.
  /// Partial text already emitted before a failure or cancellation is not
  /// retracted and must not be treated as a complete reply.
  Stream<String> streamChat(
    List<LocalModelMessage> messages, {
    required int maxTokens,
    double temperature = 0,
    Duration timeout = const Duration(seconds: 60),
    int maxReplyBytes = 64 * 1024,
  }) {
    late final StreamController<String> controller;
    _ChatStream? state;

    void release(_ChatStream current) {
      current.timer?.cancel();
      current.timer = null;
      if (identical(_activeStream, current)) _activeStream = null;
      _generating = false;
      _cancelRequested = false;
      _busy = false;
      if (!controller.isClosed) controller.close();
      if (!current.done.isCompleted) current.done.complete();
    }

    void finish(_ChatStream current, {LocalModelEngineFailure? failure}) {
      if (current.terminal) return;
      current.terminal = true;
      if (!current.consumerCancelled &&
          failure != null &&
          !controller.isClosed) {
        controller.addError(LocalModelEngineException(failure));
      }
      release(current);
    }

    Future<void> fail(
      _ChatStream current,
      LocalModelEngineFailure failure, {
      required bool stopNative,
    }) async {
      if (current.terminal) return;
      current.terminal = true;
      current.timer?.cancel();
      current.timer = null;
      if (stopNative) {
        try {
          await _adapter?.stop();
        } on Object {
          // The sanitized failure below is reported regardless.
        }
      }
      final subscription = current.subscription;
      current.subscription = null;
      if (subscription != null) {
        try {
          await subscription.cancel();
        } on Object {
          // The sanitized failure below is reported regardless.
        }
      }
      if (!current.consumerCancelled && !controller.isClosed) {
        controller.addError(LocalModelEngineException(failure));
      }
      release(current);
    }

    Future<void> onCancel() async {
      final current = state;
      if (current == null) return;
      current.consumerCancelled = true;
      if (current.terminal) {
        // A timeout, overflow or disposal is already stopping native work.
        await current.done.future;
        return;
      }
      current.terminal = true;
      current.timer?.cancel();
      current.timer = null;
      try {
        await _adapter?.stop();
      } on Object {
        // Consumer cancellation never exposes native implementation details.
      }
      final subscription = current.subscription;
      current.subscription = null;
      if (subscription != null) {
        try {
          await subscription.cancel();
        } on Object {
          // Consumer cancellation never exposes native implementation details.
        }
      }
      release(current);
    }

    void reject(LocalModelEngineFailure failure) {
      if (!controller.isClosed) {
        controller.addError(LocalModelEngineException(failure));
        controller.close();
      }
    }

    void onListen() {
      if (_disposed) {
        reject(LocalModelEngineFailure.disposed);
        return;
      }
      if (_loaded == null || _adapter == null) {
        reject(LocalModelEngineFailure.notLoaded);
        return;
      }
      if (_busy) {
        reject(LocalModelEngineFailure.busy);
        return;
      }
      if (maxTokens < 1 ||
          maxTokens > 512 ||
          timeout <= Duration.zero ||
          timeout > const Duration(minutes: 5) ||
          maxReplyBytes < 1 ||
          maxReplyBytes > 64 * 1024 ||
          messages.isEmpty ||
          messages.length > 65) {
        reject(LocalModelEngineFailure.invalidInput);
        return;
      }
      var inputBytes = 0;
      for (final message in messages) {
        if (!const {'system', 'user', 'assistant'}.contains(message.role) ||
            message.content.trim().isEmpty ||
            message.content.contains('\u0000')) {
          reject(LocalModelEngineFailure.invalidInput);
          return;
        }
        inputBytes += utf8.encode(message.content).length;
        if (inputBytes > 256 * 1024) {
          reject(LocalModelEngineFailure.invalidInput);
          return;
        }
      }

      final adapter = _adapter!;
      final current = _ChatStream();
      state = current;
      _activeStream = current;
      _busy = true;
      _generating = true;
      _cancelRequested = false;
      current.timer = Timer(timeout, () {
        unawaited(
          fail(current, LocalModelEngineFailure.timeout, stopNative: true),
        );
      });
      try {
        final stream = adapter.generate(
          List.unmodifiable(messages),
          maxTokens: maxTokens,
          temperature: temperature,
        );
        current.subscription = stream.listen(
          (String chunk) {
            if (current.terminal || current.consumerCancelled) return;
            if (chunk.isEmpty) return;
            if (chunk.contains('\u0000')) {
              unawaited(
                fail(
                  current,
                  LocalModelEngineFailure.invalidResponse,
                  stopNative: true,
                ),
              );
              return;
            }
            final length = utf8.encode(chunk).length;
            if (current.bytes + length > maxReplyBytes) {
              unawaited(
                fail(
                  current,
                  LocalModelEngineFailure.invalidResponse,
                  stopNative: true,
                ),
              );
              return;
            }
            current.bytes += length;
            if (!controller.isClosed) controller.add(chunk);
          },
          onError: (Object error, StackTrace stackTrace) {
            if (current.terminal || current.consumerCancelled) return;
            final failure = _cancelRequested
                ? LocalModelEngineFailure.cancelled
                : (_disposed
                      ? LocalModelEngineFailure.disposed
                      : LocalModelEngineFailure.unavailable);
            finish(current, failure: failure);
          },
          onDone: () {
            if (current.terminal || current.consumerCancelled) return;
            if (_cancelRequested) {
              finish(current, failure: LocalModelEngineFailure.cancelled);
              return;
            }
            if (_disposed) {
              finish(current, failure: LocalModelEngineFailure.disposed);
              return;
            }
            if (current.bytes == 0) {
              finish(current, failure: LocalModelEngineFailure.invalidResponse);
              return;
            }
            finish(current);
          },
          cancelOnError: false,
        );
      } on Object {
        finish(current, failure: LocalModelEngineFailure.unavailable);
      }
    }

    controller = StreamController<String>(
      onListen: onListen,
      onCancel: onCancel,
    );
    return controller.stream;
  }

  Future<void> cancel() async {
    if (_disposed) return;
    _cancelEpoch++;
    _cancelRequested = true;
    try {
      await (_pendingAdapter ?? _adapter)?.stop();
    } on Object {
      throw const LocalModelEngineException(
        LocalModelEngineFailure.unavailable,
      );
    }
    final streaming = _activeStream;
    if (streaming != null) await streaming.done.future;
  }

  Future<void> unload() async {
    if (_disposed) return;
    if (_busy) {
      throw const LocalModelEngineException(LocalModelEngineFailure.busy);
    }
    if (_loaded == null) return;
    _busy = true;
    try {
      await _adapter?.dispose();
      _adapter = null;
      _loaded = null;
    } on Object {
      throw const LocalModelEngineException(
        LocalModelEngineFailure.unavailable,
      );
    } finally {
      _busy = false;
    }
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _cancelEpoch++;
    final streaming = _activeStream;
    try {
      await (_pendingAdapter ?? _adapter)?.dispose();
    } on Object {
      // Disposal is idempotent and never exposes native implementation errors.
    } finally {
      _adapter = null;
      _loaded = null;
      _generating = false;
      _busy = false;
    }
    if (streaming != null) {
      try {
        // Native disposal already joined the generation; wait for the public
        // stream's terminal handling so state is released before returning.
        await streaming.done.future.timeout(const Duration(seconds: 5));
      } on Object {
        // The stream's own terminal path still releases the remaining state.
      }
    }
  }
}
