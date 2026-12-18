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

  // Pull-style streaming: chunks arrive while native tokens are produced.
  await for (final chunk in llama.generateStream(
    prompt: completePrompt,
    maxTokens: 256,
  )) {
    // Render chunk. A chunk can end mid-sentence, but never mid-UTF-8
    // character; concatenating every chunk yields the complete reply text.
  }
} finally {
  await llama.dispose();
}
```

```dart
class JingyuLlama {
  Future<void> load({required String modelPath, int contextSize = 2048, int threads = 4});
  Future<String> generate({required String prompt, int maxTokens = 256});
  Stream<String> generateStream({required String prompt, int maxTokens = 256});
  Future<void> stop();
  Future<void> dispose();
}
```

`load`, one-shot `generate`, and native unload run synchronously inside
`Isolate.run`. `generate` returns one complete UTF-8 string. Only one generation
can be active per instance; the native operation lock also rejects cross-instance
concurrency. `stop` sets the native atomic stop flag only when a load or generation
is active, then awaits the tracked native future. Idle stop is a no-op, so closing a
private chat route cannot poison the next reply. It swallows only sanitized
cancellation code 3. `dispose` performs the same stop/join and unloads only after
native generation has terminated.

### Streaming (`generateStream`)

`generateStream` is a single-subscription, lazy stream: native work starts when
the stream is listened to, runs in a long-lived stream worker isolate (one
worker per `JingyuLlama` instance, reused by later generations), and emits
decoded text chunks on the caller's isolate as native token bytes arrive. The
worker calls `jy_generate_begin` once, then `jy_generate_next` in a loop until
`*done`, sends each raw byte chunk to the caller, and always finishes with
`jy_generate_end`. `jy_stop` is called directly from the caller's isolate, so
cancellation does not wait for the worker to notice a message.

- **Incremental UTF-8**: native chunks are raw token bytes and may split a
  multi-byte UTF-8 character anywhere. Dart feeds them through a chunked
  `utf8.decoder`; an incomplete trailing sequence is buffered until the rest
  arrives, so no replacement characters are emitted. Invalid or truncated
  UTF-8 fails the stream with `JingyuLlamaException(1)`.
- **Errors**: a non-zero native status is delivered as
  `JingyuLlamaException(code)` and then the stream closes. A generation that
  produces no tokens closes normally with no chunks. Prompt, path, and token
  text never appear in exceptions or logs.
- **`stop()` during a stream**: arms native cancellation and waits until the
  worker has exited and called `jy_generate_end`; the listener then receives
  `JingyuLlamaException(3)`. `dispose()` does the same and only then unloads.
- **Cancelling the subscription**: aborts the native generation (only if it has
  actually begun) and completes only after it has exited; no error is delivered
  to a cancelled listener. A stream cancelled before its native `begin` is
  dispatched never arms a stop, so the following generation starts clean.
- **Single active generation**: a second `generateStream` listener or a
  `generate` call while a stream is active fails with code 5. `load` stops and
  joins an active stream before replacing the model.
- **Late or idle `stop()`**: a no-op that never reaches native code and cannot
  cancel the next generation. Native `jy_generate_begin` additionally consumes a
  stop armed before it, and `jy_generate_end` clears cancellation, so the next
  generation starts clean even after an error or cancel. The Android adapter
  also clears (with an idempotent `jy_generate_end` call) a stop that raced in
  after the worker finished its job but before its terminal event was
  delivered, so that ordering cannot cancel the next `begin` either.

One-shot `generate`, `stop`, and `dispose` keep their earlier behavior;
`dispose` also joins an active stream.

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
  model operations and generation; one-shot `jy_generate`, `jy_generate_begin`,
  and `jy_generate_next` use `try_lock` and return 5 rather than waiting behind
  another operation. The lock is held for each individual pull call and never
  across pull calls; `jy_stop()` never takes it.
- Every generation creates and destroys its own `llama_context` and greedy
  `llama_sampler`. No context, sampler, KV position, or `g_n_past` survives a
  generation.
- The complete prompt is tokenized once with explicit byte lengths. Requests are
  rejected with code 2 unless `promptTokens + maxTokens <= contextSize`. Prompt
  decoding and every generated-token iteration check the return status and
  cancellation state. The context abort callback observes the same atomic flag.
- Pull-style streaming (`jy_generate_begin` / `jy_generate_next` /
  `jy_generate_end`) keeps the context, sampler, token counter, and pending raw
  bytes in one heap-allocated stream state. Each `jy_generate_next` emits one
  token piece, or the next slice of a piece larger than the caller's capacity;
  the remainder is retained and flushed by later calls, so bytes are never
  dropped or split at an arbitrary UTF-8 boundary. `*done` is set only after all
  pending bytes have been delivered, or on a terminal error/cancel. Raw token
  bytes may include NUL; there is no NUL terminator and `*written` is the only
  length.
- RAII (`unique_ptr`) destroys the sampler, context, and stream state on every
  return or C++ exception. A failed begin leaves no state behind; a failed next
  records a sticky terminal code that later calls keep reporting with `*done=1`.
- `jy_stop()` is lock-free and may be called from any thread while
  begin/next/load runs; it only stores the atomic stop flag, which llama.cpp's
  abort callback observes during prompt and token decode, so a running call
  returns 3 promptly. A stop armed while nothing is active is consumed by the
  next `jy_generate_begin`, which returns 3 and clears it; `jy_generate_end`
  also clears cancellation, so an idle or late stop cannot poison the next
  generation.
- `jy_generate_end` cancels/joins an in-flight begin/next and releases stream
  state; it is safe and idempotent after success, error, cancel, preemption, or
  no begin at all. `jy_load` and `jy_unload` arm stop, wait for an in-flight call
  to leave, release any active stream state, and only then free the model; they
  never free the model while begin/next is executing. A later `jy_generate_next`
  then reports 2 (no active stream) until a new begin. Loading or unloading while
  a stream is active preempts that stream instead of waiting for the caller to
  end it.
- `begin`/`next`/`end` may be called from different threads but must not run
  concurrently with each other; only `jy_stop` is meant to run concurrently with
  them. A second `begin` while a stream is active returns 5 and leaves the
  active stream untouched.
- `llama_log_set` installs a no-op callback once. The wrapper has no Android
  logging, `printf`, prompt, path, or token logging.
- Model parameters use `n_gpu_layers = 0`; context GPU offload and Vulkan are
  disabled. The build is CPU-only and ARM64-only.

The C ABI is declared in `android/src/main/cpp/jingyu_llama.h` (see the header
for the full status-code and thread-safety contract):

| Symbol | Purpose |
| --- | --- |
| `jy_alloc`, `jy_free` | Caller-owned native buffers |
| `jy_load`, `jy_unload` | Load/replace or release the model (serialized; preempts a stream) |
| `jy_generate` | One-shot generation, unchanged compatibility entry; overflow returns 4 |
| `jy_generate_begin` | Validate, tokenize the prompt once, check the context budget, decode the prompt, hold stream state |
| `jy_generate_next` | Emit the next bounded raw-byte chunk; `*written` is 0..capacity and `*done` is 1 on EOG, token limit, error, or cancel |
| `jy_generate_end` | Cancel/join and release stream state (idempotent) |
| `jy_stop` | Lock-free cancellation usable from any thread |

Status codes: 0 ok, 1 generic, 2 invalid argument/no loaded model/no active
stream, 3 cancelled, 4 one-shot output overflow, 5 busy.

Windows cannot load the ARM64 `.so`; Dart tests exercise the streaming,
cancellation, and error paths through the fake `LlamaNative` seam. For R3/G3c
the ARM64 NDK compile, link, and exported-symbol check is recorded in
`apps/client_flutter/evidence/r3/batch1/G3c/native-build.json`; real-device
inference stays integration-pending.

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
installed Android NDK. Ninja ships next to CMake in the Android SDK, so put
that directory on `PATH` first (CMake cannot find `Ninja` otherwise):

```powershell
$cmake = "$env:LOCALAPPDATA\Android\Sdk\cmake\3.22.1\bin\cmake.exe"
$env:PATH = "$env:LOCALAPPDATA\Android\Sdk\cmake\3.22.1\bin;$env:PATH"
& $cmake -S android/src/main/cpp -B build/native-check -G Ninja `
  -DCMAKE_TOOLCHAIN_FILE="$env:LOCALAPPDATA\Android\Sdk\ndk\28.2.13676358\build\cmake\android.toolchain.cmake" `
  -DANDROID_ABI=arm64-v8a -DANDROID_PLATFORM=android-26 `
  -DANDROID_STL=c++_shared -DCMAKE_BUILD_TYPE=Release
& $cmake --build build/native-check --target jingyu_llama

# Verify the exported C ABI (expect jy_alloc, jy_free, jy_load, jy_generate,
# jy_generate_begin, jy_generate_next, jy_generate_end, jy_stop, jy_unload):
& "$env:LOCALAPPDATA\Android\Sdk\ndk\28.2.13676358\toolchains\llvm\prebuilt\windows-x86_64\bin\llvm-readelf.exe" `
  --dyn-syms --wide build/native-check/libjingyu_llama.so | Select-String 'jy_'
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
