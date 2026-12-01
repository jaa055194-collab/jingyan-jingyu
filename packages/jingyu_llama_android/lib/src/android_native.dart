import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'core.dart';

const _outputCapacity = 1024 * 1024;

final class AndroidLlamaNative implements LlamaNative {
  const AndroidLlamaNative();

  @override
  Future<int> load(String modelPath, int contextSize, int threads) {
    _requireAndroid();
    final bytes = utf8.encode(modelPath);
    return Isolate.run(() => _nativeLoad(bytes, contextSize, threads));
  }

  @override
  Future<LlamaGenerationResult> generate(String prompt, int maxTokens) {
    _requireAndroid();
    final bytes = utf8.encode(prompt);
    return Isolate.run(() => _nativeGenerate(bytes, maxTokens));
  }

  @override
  void stop() {
    _requireAndroid();
    try {
      _NativeBindings.open().stop();
    } on Object {
      throw const JingyuLlamaException(1);
    }
  }

  @override
  Future<int> unload() {
    _requireAndroid();
    return Isolate.run(_nativeUnload);
  }

  static void _requireAndroid() {
    if (!Platform.isAndroid) throw const JingyuLlamaException(1);
  }
}

int _nativeLoad(List<int> path, int contextSize, int threads) {
  _NativeBindings? bindings;
  var input = nullptr.cast<Uint8>();
  try {
    bindings = _NativeBindings.open();
    input = bindings.allocate(path.isEmpty ? 1 : path.length);
    if (input == nullptr) return 1;
    if (path.isNotEmpty) input.asTypedList(path.length).setAll(0, path);
    return bindings.load(input, path.length, contextSize, threads);
  } on Object {
    return 1;
  } finally {
    if (input != nullptr) bindings?.free(input);
  }
}

LlamaGenerationResult _nativeGenerate(List<int> prompt, int maxTokens) {
  _NativeBindings? bindings;
  var input = nullptr.cast<Uint8>();
  var output = nullptr.cast<Uint8>();
  var written = nullptr.cast<IntPtr>();
  try {
    bindings = _NativeBindings.open();
    input = bindings.allocate(prompt.isEmpty ? 1 : prompt.length);
    output = bindings.allocate(_outputCapacity);
    written = bindings.allocate(sizeOf<IntPtr>()).cast<IntPtr>();
    if (input == nullptr || output == nullptr || written == nullptr) {
      return const LlamaGenerationResult(1, '');
    }
    if (prompt.isNotEmpty) input.asTypedList(prompt.length).setAll(0, prompt);
    written.value = 0;
    final code = bindings.generate(
      input,
      prompt.length,
      maxTokens,
      output,
      _outputCapacity,
      written,
    );
    if (code != 0) return LlamaGenerationResult(code, '');
    final length = written.value;
    if (length < 0 || length > _outputCapacity) {
      return const LlamaGenerationResult(1, '');
    }
    final text = utf8.decode(output.asTypedList(length));
    return LlamaGenerationResult(0, text);
  } on Object {
    return const LlamaGenerationResult(1, '');
  } finally {
    if (bindings != null) {
      if (input != nullptr) bindings.free(input);
      if (output != nullptr) bindings.free(output);
      if (written != nullptr) bindings.free(written.cast<Uint8>());
    }
  }
}

int _nativeUnload() {
  try {
    return _NativeBindings.open().unload();
  } on Object {
    return 1;
  }
}

typedef _AllocNative = Pointer<Uint8> Function(IntPtr);
typedef _Alloc = Pointer<Uint8> Function(int);
typedef _FreeNative = Void Function(Pointer<Uint8>);
typedef _Free = void Function(Pointer<Uint8>);
typedef _LoadNative = Int32 Function(Pointer<Uint8>, IntPtr, Int32, Int32);
typedef _Load = int Function(Pointer<Uint8>, int, int, int);
typedef _GenerateNative = Int32 Function(
  Pointer<Uint8>,
  IntPtr,
  Int32,
  Pointer<Uint8>,
  IntPtr,
  Pointer<IntPtr>,
);
typedef _Generate = int Function(
    Pointer<Uint8>, int, int, Pointer<Uint8>, int, Pointer<IntPtr>);
typedef _StopNative = Void Function();
typedef _Stop = void Function();
typedef _UnloadNative = Int32 Function();
typedef _Unload = int Function();

final class _NativeBindings {
  factory _NativeBindings.open() =>
      _NativeBindings._(DynamicLibrary.open('libjingyu_llama.so'));

  _NativeBindings._(DynamicLibrary library)
      : _alloc = library.lookupFunction<_AllocNative, _Alloc>('jy_alloc'),
        _free = library.lookupFunction<_FreeNative, _Free>('jy_free'),
        _load = library.lookupFunction<_LoadNative, _Load>('jy_load'),
        _generate = library.lookupFunction<_GenerateNative, _Generate>(
          'jy_generate',
        ),
        _stop = library.lookupFunction<_StopNative, _Stop>('jy_stop'),
        _unload = library.lookupFunction<_UnloadNative, _Unload>('jy_unload');

  final _Alloc _alloc;
  final _Free _free;
  final _Load _load;
  final _Generate _generate;
  final _Stop _stop;
  final _Unload _unload;

  Pointer<Uint8> allocate(int size) => _alloc(size);

  void free(Pointer<Uint8> pointer) => _free(pointer);

  int load(Pointer<Uint8> path, int length, int contextSize, int threads) =>
      _load(path, length, contextSize, threads);

  int generate(
    Pointer<Uint8> prompt,
    int length,
    int maxTokens,
    Pointer<Uint8> output,
    int capacity,
    Pointer<IntPtr> written,
  ) =>
      _generate(prompt, length, maxTokens, output, capacity, written);

  void stop() => _stop();

  int unload() => _unload();
}
