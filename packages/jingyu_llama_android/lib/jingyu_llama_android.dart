/// Small app-owned Android FFI bindings for the pinned llama.cpp runtime.
library;

import 'src/android_native.dart';
import 'src/core.dart';

export 'src/core.dart' show JingyuLlamaException;

/// One Android llama.cpp model owner with at most one active generation.
class JingyuLlama extends JingyuLlamaCore {
  JingyuLlama() : super(AndroidLlamaNative());

  @override
  Future<void> load({
    required String modelPath,
    int contextSize = 2048,
    int threads = 4,
  }) =>
      super.load(
          modelPath: modelPath, contextSize: contextSize, threads: threads);

  @override
  Future<String> generate({required String prompt, int maxTokens = 256}) =>
      super.generate(prompt: prompt, maxTokens: maxTokens);

  @override
  Stream<String> generateStream(
          {required String prompt, int maxTokens = 256}) =>
      super.generateStream(prompt: prompt, maxTokens: maxTokens);

  @override
  Future<void> stop() => super.stop();

  @override
  Future<void> dispose() => super.dispose();
}
