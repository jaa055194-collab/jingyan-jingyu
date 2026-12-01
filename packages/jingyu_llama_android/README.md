# jingyu_llama_android

A small app-owned Flutter FFI plugin for Android. It uses `dart:ffi` directly,
opens `libjingyu_llama.so` only when an Android operation is invoked, and has no
third-party Dart package dependencies (`flutter_test` is an SDK-only dev
dependency). It does not use the `llama_flutter_android` JNI wrapper.

## Dart API

```dart
import 'package:jingyu_llama_android/jingyu_llama_android.dart';

final llama = JingyuLlama();
await llama.load(modelPath: modelPath, contextSize: 2048, threads: 4);
try {
  final reply = await llama.generate(prompt: completePrompt, maxTokens: 256);
  // An adapter that must expose a stream can use Stream.fromFuture(replyFuture).
} finally {
  await llama.dispose();
}
```

```dart
class JingyuLlama {
  Future<void> load({required String modelPath, int contextSize = 2048, int threads = 4});
  Future<String> generate({required String prompt, int maxTokens = 256});
  Future<void> stop();
  Future<void> dispose();
}
```

`load`, `generate`, and native unload run synchronously inside `Isolate.run`.
`generate` returns one complete UTF-8 string. Only one generation can be active
per instance; the native operation lock also rejects cross-instance concurrency.
`stop` sets the native atomic stop flag only when a load or generation is active,
then awaits the tracked native future. Idle stop is a no-op, so closing a private
chat route cannot poison the next reply. It swallows only sanitized cancellation
code 3. `dispose` performs the same stop/join and unloads only after native
generation has terminated.

Failures throw `JingyuLlamaException`, whose `code` is the only detail:

| Code | Meaning |
| --- | --- |
| 1 | Generic native, allocation, decoding, library-open, or non-Android failure |
| 2 | Invalid argument, model load, no loaded model, or use after dispose |
| 3 | Cancelled |
| 4 | Reply exceeds the fixed 1 MiB native output buffer |
| 5 | Another generation or load is active |

Prompts, model paths, token text, native error bodies, and library exception
messages are never included in Dart exceptions or logs. Non-Android calls fail
with code 1 before `DynamicLibrary.open`; importing the library has no native
side effects. This keeps Windows Flutter tests and app-level fakes compilable.

## Native ownership and safety

- One immutable `llama_model` may remain loaded globally. A mutex serializes
  model operations and generation; generation uses `try_lock` and returns 5
  rather than waiting behind another generation.
- Every `generate` creates and destroys its own `llama_context` and greedy
  `llama_sampler`. No context, sampler, KV position, or `g_n_past` survives a
  call.
- The complete prompt is tokenized once with explicit byte lengths. Requests are
  rejected with code 2 unless `promptTokens + maxTokens <= contextSize`. Prompt
  decoding and every generated-token iteration check the return status and
  cancellation state. The context abort callback observes the same atomic flag.
- Output is bounds-checked before every token piece is emitted. `written` stays
  zero unless the complete call succeeds.
- RAII destroys the sampler and context on every return or C++ exception.
- `load` and `unload` first signal stop and acquire the operation lock, which
  joins old native work before any old model is freed.
- `llama_log_set` installs a no-op callback once. The wrapper has no Android
  logging, `printf`, prompt, path, or token logging.
- Model parameters use `n_gpu_layers = 0`; context GPU offload and Vulkan are
  disabled. The build is CPU-only and ARM64-only.

The C ABI is declared in `android/src/main/cpp/jingyu_llama.h`: `jy_alloc`,
`jy_free`, `jy_load`, `jy_generate`, `jy_stop`, and `jy_unload`.

## Android integration and build

The pubspec declares an Android `ffiPlugin: true`. The Android library module
uses CMake 3.22.1, `minSdk 26`, and only `arm64-v8a`; no Kotlin or Java plugin
class is needed. Consume it as a path dependency from the app when the app owner
updates its pubspec (this package does not make that app edit).

At configure time, CMake hashes `llama.cpp-b8201.tar.gz`, refuses a mismatch,
extracts it under the CMake binary directory, and calls `add_subdirectory` on
that extracted source. llama.cpp tests, examples, tools, server, UI, OpenSSL,
OpenMP, llamafile, Vulkan, dynamic backends, host-native targeting, and the
network-fetched KleidiAI backend are disabled. `BUILD_SHARED_LIBS=OFF` builds
static llama/ggml archives, which are linked into the single shared
`libjingyu_llama.so`.

A standalone ARM64 compile check (not a full app build) can be run with an
installed Android NDK:

```powershell
$cmake = "$env:LOCALAPPDATA\Android\Sdk\cmake\3.22.1\bin\cmake.exe"
& $cmake -S android/src/main/cpp -B build/native-check -G Ninja `
  -DCMAKE_TOOLCHAIN_FILE="$env:LOCALAPPDATA\Android\Sdk\ndk\28.2.13676358\build\cmake\android.toolchain.cmake" `
  -DANDROID_ABI=arm64-v8a -DANDROID_PLATFORM=android-26 `
  -DANDROID_STL=c++_shared -DCMAKE_BUILD_TYPE=Release
& $cmake --build build/native-check --target jingyu_llama
```

Dart checks:

```powershell
flutter pub get
dart format --output=none --set-exit-if-changed lib test
flutter analyze
flutter test
```

## Provenance

The archive is the unmodified `llama.cpp` directory shipped in pub.dev package
`llama_flutter_android` 0.2.6 at
`android/src/main/cpp/llama.cpp`; the unsafe sibling `jni_wrapper.cpp` is not in
the archive or build. The vendor identifies this snapshot as llama.cpp `b8201`.
No separate upstream commit hash was present or inferred.

- Archive bytes: **3,775,390**
- SHA-256: **`fd691e5ff562d7200480c56d181894b31aea5e7a11342b8513e2cc81e6dd03d7`**
- License: **MIT**, included as `llama.cpp/LICENSE` inside the archive and
  reproduced in `THIRD_PARTY_NOTICES.md`.

See `THIRD_PARTY_NOTICES.md` for the provenance handoff and license text.
