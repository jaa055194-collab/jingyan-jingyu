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
    return Stream<String>.fromFuture(
      _native.generate(
        prompt: formatLocalChatMl(messages),
        maxTokens: maxTokens,
      ),
    );
  }

  @override
  Future<void> stop() => _native.stop();

  @override
  Future<void> dispose() => _native.dispose();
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
  }
}
