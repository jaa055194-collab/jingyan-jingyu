import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'core.dart';

const _outputCapacity = 1024 * 1024;
const _streamChunkCapacity = 4096;

/// Android FFI implementation of [LlamaNative].
///
/// One-shot work runs in short-lived `Isolate.run` workers, exactly as before.
/// Pull-style streaming runs in one long-lived worker isolate so a generation
/// can be cancelled and joined from the UI isolate while it is in flight, and
/// the same worker can then run the next generation without a new isolate.
final class AndroidLlamaNative implements LlamaNative {
  _StreamWorker? _worker;
  Future<_StreamWorker>? _workerStarting;
  _NativeStreamJob? _job;
  int _nextJobId = 1;
  // Set when stop() is called while a stream job is still tracked. If the
  // worker had already finished that job (its terminal event is merely queued),
  // jy_generate_end() must clear the otherwise-unconsumed native stop flag in
  // _completeJob so it cannot cancel the next begin().
  bool _streamStopArmed = false;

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
      if (_job != null) _streamStopArmed = true;
      _NativeBindings.open().stop();
    } on Object {
      throw const JingyuLlamaException(1);
    }
  }

  @override
  Future<int> unload() async {
    _requireAndroid();
    final code = await Isolate.run(_nativeUnload);
    await _shutdownWorker();
    return code;
  }

  @override
  Stream<List<int>> generateRawStream(String prompt, int maxTokens) {
    _requireAndroid();
    late final StreamController<List<int>> controller;
    _NativeStreamJob? job;
    controller = StreamController<List<int>>(
      onListen: () {
        if (_job != null) {
          // Only one pull-style generation may be active at a time.
          controller.addError(const JingyuLlamaException(5));
          controller.close();
          return;
        }
        final current = _NativeStreamJob(_nextJobId++, controller);
        job = current;
        _job = current;
        unawaited(_dispatchJob(current, utf8.encode(prompt), maxTokens));
      },
      onCancel: () async {
        final current = job;
        if (current == null || current.finished) return;
        current.cancelled = true;
        // Arm native cancellation only when the worker actually began this
        // job. A stop armed before begin would be consumed by the next begin;
        // skipping it here keeps a cancelled-before-start stream from
        // poisoning the following generation.
        if (current.dispatched) {
          try {
            _NativeBindings.open().stop();
          } on Object {
            // Cancellation is best effort; the worker still has to join.
          }
        }
        await current.done.future;
      },
    );
    return controller.stream;
  }

  Future<void> _dispatchJob(
    _NativeStreamJob job,
    List<int> promptBytes,
    int maxTokens,
  ) async {
    try {
      final worker = await _ensureWorker();
      if (!identical(_job, job)) return;
      if (job.cancelled) {
        // Cancelled before the worker was asked to begin: nothing native ran.
        _completeJob(job, 3);
        return;
      }
      final commandPort = worker.commandPort;
      if (commandPort == null) {
        _completeJob(job, 1);
        return;
      }
      job.dispatched = true;
      commandPort.send(
        _StreamStart(job.id, Uint8List.fromList(promptBytes), maxTokens),
      );
    } on Object {
      _completeJob(job, 1);
    }
  }

  void _handleWorkerEvent(Object? message) {
    if (message is _StreamChunk) {
      final job = _job;
      if (job == null || job.id != message.jobId) return;
      job.addBytes(message.bytes);
      return;
    }
    if (message is _StreamEnd) {
      final job = _job;
      if (job == null || job.id != message.jobId) return;
      _completeJob(job, message.code);
    }
  }

  void _completeJob(
    _NativeStreamJob job,
    int code, {
    bool clearNativeStop = true,
  }) {
    if (job.finished) return;
    job.finished = true;
    if (identical(_job, job)) _job = null;
    final sanitized = _normalizeStreamCode(code);
    if (!job.controller.isClosed) {
      if (sanitized != 0 && !job.cancelled) {
        job.controller.addError(JingyuLlamaException(sanitized));
      }
      job.controller.close();
    }
    if (clearNativeStop && _streamStopArmed) {
      _streamStopArmed = false;
      try {
        // Idempotent: the worker is idle here, so this only clears a stop that
        // was armed after the worker's own jy_generate_end(). Without this, a
        // stop issued against an already-finished generation would cancel the
        // next begin().
        _NativeBindings.open().generateEnd();
      } on Object {
        // Best effort; a following begin() still consumes one stale stop.
      }
    }
    if (!job.done.isCompleted) job.done.complete();
  }

  Future<_StreamWorker> _ensureWorker() async {
    final existing = _worker;
    if (existing != null) return existing;
    final pending = _workerStarting;
    if (pending != null) return pending;
    final future = _spawnWorker();
    _workerStarting = future;
    try {
      return await future;
    } finally {
      if (identical(_workerStarting, future)) _workerStarting = null;
    }
  }

  Future<_StreamWorker> _spawnWorker() async {
    final worker = _StreamWorker();
    worker.events.listen((Object? message) {
      if (message is _WorkerReady) {
        if (!worker.commands.isCompleted) {
          worker.commands.complete(message.commands);
        }
        return;
      }
      _handleWorkerEvent(message);
    });
    worker.errors.listen((Object? _) => _handleWorkerLost(worker));
    worker.exits.listen((Object? _) => _handleWorkerLost(worker));
    try {
      worker.isolate = await Isolate.spawn(
        _streamWorkerMain,
        worker.events.sendPort,
        onError: worker.errors.sendPort,
        onExit: worker.exits.sendPort,
        errorsAreFatal: true,
        debugName: 'jingyu-llama-stream',
      );
    } on Object {
      worker.closePorts();
      rethrow;
    }
    final commands = await Future.any<SendPort?>([
      worker.commands.future,
      worker.exited.future.then<SendPort?>((void _) => null),
    ]);
    if (commands == null || worker.lost) {
      worker.closePorts();
      throw StateError('stream worker unavailable');
    }
    worker.commandPort = commands;
    _worker = worker;
    return worker;
  }

  void _handleWorkerLost(_StreamWorker worker) {
    if (!worker.exited.isCompleted) worker.exited.complete();
    if (worker.lost) return;
    worker.lost = true;
    if (identical(_worker, worker)) _worker = null;
    final job = _job;
    // A dead worker may have died inside a native call; do not touch the
    // native runtime from here.
    if (job != null) _completeJob(job, 1, clearNativeStop: false);
    if (!worker.shuttingDown) worker.closePorts();
  }

  Future<void> _shutdownWorker() async {
    final starting = _workerStarting;
    if (starting != null) {
      try {
        await starting;
      } on Object {
        // No worker to shut down.
      }
    }
    var worker = _worker;
    if (worker == null) return;
    final job = _job;
    if (job != null) {
      if (job.dispatched) {
        _streamStopArmed = true;
        try {
          _NativeBindings.open().stop();
        } on Object {
          // Best effort; the worker still has to exit the job.
        }
      }
      await job.done.future;
    }
    worker = _worker;
    if (worker == null) return;
    _worker = null;
    worker.shuttingDown = true;
    worker.commandPort?.send(const _WorkerShutdown());
    try {
      await worker.exited.future.timeout(const Duration(seconds: 2));
    } on Object {
      worker.isolate?.kill(priority: Isolate.immediate);
    }
    worker.closePorts();
  }

  static void _requireAndroid() {
    if (!Platform.isAndroid) throw const JingyuLlamaException(1);
  }
}

int _normalizeStreamCode(int code) => code >= 1 && code <= 5 ? code : 1;

final class _NativeStreamJob {
  _NativeStreamJob(this.id, this.controller);

  final int id;
  final StreamController<List<int>> controller;
  final Completer<void> done = Completer<void>();
  bool cancelled = false;
  bool dispatched = false;
  bool finished = false;

  void addBytes(List<int> bytes) {
    if (finished || cancelled || controller.isClosed) return;
    controller.add(bytes);
  }
}

final class _StreamWorker {
  final ReceivePort events = ReceivePort();
  final ReceivePort errors = ReceivePort();
  final ReceivePort exits = ReceivePort();
  final Completer<SendPort> commands = Completer<SendPort>();
  final Completer<void> exited = Completer<void>();
  Isolate? isolate;
  SendPort? commandPort;
  bool lost = false;
  bool shuttingDown = false;
  bool _portsClosed = false;

  void closePorts() {
    if (_portsClosed) return;
    _portsClosed = true;
    events.close();
    errors.close();
    exits.close();
  }
}

final class _WorkerReady {
  const _WorkerReady(this.commands);

  final SendPort commands;
}

final class _StreamStart {
  const _StreamStart(this.jobId, this.prompt, this.maxTokens);

  final int jobId;
  final Uint8List prompt;
  final int maxTokens;
}

final class _StreamChunk {
  const _StreamChunk(this.jobId, this.bytes);

  final int jobId;
  final Uint8List bytes;
}

final class _StreamEnd {
  const _StreamEnd(this.jobId, this.code);

  final int jobId;
  final int code;
}

final class _WorkerShutdown {
  const _WorkerShutdown();
}

/// Long-lived streaming worker. It opens the native library once and runs
/// native pull-style generations one after another on the same isolate.
void _streamWorkerMain(SendPort mainEvents) {
  final commands = ReceivePort();
  mainEvents.send(_WorkerReady(commands.sendPort));
  _NativeBindings? bindings;
  commands.listen((Object? message) {
    if (message is _StreamStart) {
      if (bindings == null) {
        try {
          bindings = _NativeBindings.open();
        } on Object {
          bindings = null;
        }
      }
      final active = bindings;
      if (active == null) {
        mainEvents.send(_StreamEnd(message.jobId, 1));
        return;
      }
      _runStreamJob(active, message, mainEvents);
      return;
    }
    if (message is _WorkerShutdown) {
      commands.close();
    }
  });
}

void _runStreamJob(
  _NativeBindings bindings,
  _StreamStart start,
  SendPort mainEvents,
) {
  var input = nullptr.cast<Uint8>();
  var output = nullptr.cast<Uint8>();
  var written = nullptr.cast<IntPtr>();
  var done = nullptr.cast<Int32>();
  var begun = false;
  var terminalCode = 0;
  var endCode = 0;
  try {
    try {
      input = bindings.allocate(start.prompt.isEmpty ? 1 : start.prompt.length);
      output = bindings.allocate(_streamChunkCapacity);
      written = bindings.allocate(sizeOf<IntPtr>()).cast<IntPtr>();
      done = bindings.allocate(sizeOf<Int32>()).cast<Int32>();
      if (input == nullptr ||
          output == nullptr ||
          written == nullptr ||
          done == nullptr) {
        terminalCode = 1;
      } else {
        if (start.prompt.isNotEmpty) {
          input.asTypedList(start.prompt.length).setAll(0, start.prompt);
        }
        terminalCode = bindings.generateBegin(
          input,
          start.prompt.length,
          start.maxTokens,
        );
        if (terminalCode == 0) {
          begun = true;
          while (true) {
            written.value = 0;
            done.value = 0;
            final code = bindings.generateNext(
              output,
              _streamChunkCapacity,
              written,
              done,
            );
            if (code != 0) {
              terminalCode = code;
              break;
            }
            final length = written.value;
            if (length < 0 || length > _streamChunkCapacity) {
              terminalCode = 1;
              break;
            }
            if (length > 0) {
              // Copy out of the reusable native buffer before sending.
              final chunk = Uint8List.fromList(output.asTypedList(length));
              mainEvents.send(_StreamChunk(start.jobId, chunk));
            }
            if (done.value != 0) {
              terminalCode = 0;
              break;
            }
          }
        }
      }
    } on Object {
      terminalCode = 1;
    } finally {
      if (begun) {
        try {
          endCode = bindings.generateEnd();
        } on Object {
          endCode = 1;
        }
      }
      if (input != nullptr) bindings.free(input);
      if (output != nullptr) bindings.free(output);
      if (written != nullptr) bindings.free(written.cast<Uint8>());
      if (done != nullptr) bindings.free(done.cast<Uint8>());
    }
  } on Object {
    terminalCode = 1;
  }
  // A cleanup failure is reported as-is; otherwise the generation's own
  // terminal status (0, cancelled, or an error) is reported.
  mainEvents
      .send(_StreamEnd(start.jobId, endCode != 0 ? endCode : terminalCode));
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
typedef _GenerateBeginNative = Int32 Function(Pointer<Uint8>, IntPtr, Int32);
typedef _GenerateBegin = int Function(Pointer<Uint8>, int, int);
typedef _GenerateNextNative = Int32 Function(
  Pointer<Uint8>,
  IntPtr,
  Pointer<IntPtr>,
  Pointer<Int32>,
);
typedef _GenerateNext = int Function(
    Pointer<Uint8>, int, Pointer<IntPtr>, Pointer<Int32>);
typedef _GenerateEndNative = Int32 Function();
typedef _GenerateEnd = int Function();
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
        _generateBegin =
            library.lookupFunction<_GenerateBeginNative, _GenerateBegin>(
                'jy_generate_begin'),
        _generateNext =
            library.lookupFunction<_GenerateNextNative, _GenerateNext>(
                'jy_generate_next'),
        _generateEnd = library.lookupFunction<_GenerateEndNative, _GenerateEnd>(
            'jy_generate_end'),
        _stop = library.lookupFunction<_StopNative, _Stop>('jy_stop'),
        _unload = library.lookupFunction<_UnloadNative, _Unload>('jy_unload');

  final _Alloc _alloc;
  final _Free _free;
  final _Load _load;
  final _Generate _generate;
  final _GenerateBegin _generateBegin;
  final _GenerateNext _generateNext;
  final _GenerateEnd _generateEnd;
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

  int generateBegin(Pointer<Uint8> prompt, int length, int maxTokens) =>
      _generateBegin(prompt, length, maxTokens);

  int generateNext(
    Pointer<Uint8> output,
    int capacity,
    Pointer<IntPtr> written,
    Pointer<Int32> done,
  ) =>
      _generateNext(output, capacity, written, done);

  int generateEnd() => _generateEnd();

  void stop() => _stop();

  int unload() => _unload();
}
