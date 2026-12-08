/// A bounded process boundary around one guarded outbound HTTP request.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';

import 'guarded_http.dart';

/// Streaming counterpart of [GuardedResponse].
///
/// The head (status code and headers) is validated before the caller sees it;
/// body bytes then arrive incrementally instead of being buffered. A deadline,
/// protocol violation, worker failure or oversized body is delivered as an
/// error on [body], never as a partial success.
final class GuardedStreamResponse {
  GuardedStreamResponse({
    required this.statusCode,
    required Map<String, List<String>> headers,
    required this.body,
  }) : headers = Map.unmodifiable(
         headers.map(
           (key, values) => MapEntry(key, List<String>.unmodifiable(values)),
         ),
       );

  final int statusCode;
  final Map<String, List<String>> headers;
  final Stream<List<int>> body;
}

/// [executable] and [workerPath] are trusted application configuration, never
/// request data. Both paths must be absolute; deployment supplies the Dart SDK
/// executable and its packaged worker source explicitly.
/// Each child receives secrets only through stdin and is reaped before returning.
final class ProcessHttpTransport {
  ProcessHttpTransport({
    required this.executable,
    required this.workerPath,
    this.timeout = const Duration(seconds: 15),
    this.maxResponseBytes = 4 * 1024 * 1024,
    this.autoUncompress = false,
  }) {
    if (!File(executable).isAbsolute || !File(workerPath).isAbsolute) {
      throw ArgumentError('出站进程启动路径必须是受信绝对路径');
    }
    if (timeout <= Duration.zero || maxResponseBytes <= 0) {
      throw ArgumentError('请求时限与响应体限额必须大于零');
    }
  }

  final String executable;
  final String workerPath;
  final Duration timeout;
  final int maxResponseBytes;

  /// Trusted startup option; the request envelope cannot enable decoding.
  final bool autoUncompress;

  static const _maxChildren = 4;
  static const _maxIpcBytes = 8 * 1024 * 1024;
  static const _maxStderrBytes = 64 * 1024;
  static int _activeChildren = 0;

  Future<Result<GuardedResponse>> request(
    String method,
    Uri uri, {
    Map<String, String> headers = const {},
    List<int>? body,
  }) async {
    if (_activeChildren >= _maxChildren) {
      return err(FailureCode.unavailable, '出站进程容量已满');
    }
    _activeChildren++;
    Process? child;
    StreamSubscription<List<int>>? outSubscription;
    StreamSubscription<List<int>>? errSubscription;
    var exited = false;
    var releaseSlot = true;
    final stopped = Completer<void>();
    final timer = Timer(timeout, () {
      if (!stopped.isCompleted) stopped.complete();
    });
    void stop() {
      if (!stopped.isCompleted) stopped.complete();
    }

    try {
      // Base64 keeps binary bodies lossless. No request material appears in argv,
      // an environment override, exception messages or child diagnostic output.
      if ((body?.length ?? 0) > _maxIpcBytes ~/ 2) {
        return err(FailureCode.unavailable, '请求超过进程通信限额');
      }
      final input = utf8.encode(
        '${jsonEncode({'method': method, 'url': uri.toString(), 'headers': headers, 'body': body == null ? null : base64Encode(body), 'timeout': timeout.inMicroseconds, 'maxResponseBytes': maxResponseBytes})}\n',
      );
      if (input.length > _maxIpcBytes) {
        return err(FailureCode.unavailable, '请求超过进程通信限额');
      }
      // Keep deployment credentials out of the child's ambient environment.
      // Windows still needs SystemRoot when the Dart executable starts a script.
      child = await Process.start(
        executable,
        [workerPath, if (autoUncompress) '--decode-gzip'],
        environment: {
          if (Platform.isWindows && Platform.environment['SystemRoot'] != null)
            'SystemRoot': Platform.environment['SystemRoot']!,
        },
        includeParentEnvironment: false,
      );
      final process = child;
      final exit = process.exitCode.then((code) {
        exited = true;
        return code;
      });
      final output = <int>[];
      var stderrBytes = 0;
      final outDone = Completer<void>();
      final errDone = Completer<void>();
      outSubscription = process.stdout.listen(
        (chunk) {
          if (chunk.length > _maxIpcBytes - output.length) {
            stop();
          } else if (!stopped.isCompleted) {
            output.addAll(chunk);
          }
        },
        onError: (Object _) {
          stop();
        },
        onDone: () => outDone.complete(),
      );
      errSubscription = process.stderr.listen(
        (chunk) {
          // Discard diagnostics entirely; keep only a bounded byte counter.
          stderrBytes += chunk.length;
          if (stderrBytes > _maxStderrBytes) stop();
        },
        onError: (Object _) {
          stop();
        },
        onDone: () => errDone.complete(),
      );
      unawaited(() async {
        try {
          if (stopped.isCompleted) return;
          process.stdin.add(input);
          await process.stdin.close();
        } catch (_) {
          stop();
        }
      }());
      final finished = () async {
        final code = await exit;
        await Future.wait([outDone.future, errDone.future]);
        return code;
      }();
      final code = await Future.any<int?>([
        finished,
        stopped.future.then<int?>((_) => null),
      ]);
      if (code == null) {
        // Windows requires sigkill here: Dart's default signal did not terminate
        // a child blocked inside a native TLS handshake in the lifecycle test.
        if (!exited) process.kill(ProcessSignal.sigkill);
        try {
          await exit.timeout(const Duration(seconds: 3));
        } catch (_) {
          // Retain capacity until exit is actually observed. Never report that
          // resources were reclaimed merely because kill() was attempted.
          releaseSlot = false;
          unawaited(exit.then((_) => _activeChildren--));
          return err(FailureCode.unavailable, '无法确认出站进程已退出');
        }
        return err(FailureCode.unavailable, '出站进程请求失败或超时');
      }
      if (code != 0) return err(FailureCode.unavailable, '出站进程请求失败');
      return _decode(output);
    } catch (_) {
      if (child != null && !exited) {
        child.kill(ProcessSignal.sigkill);
        try {
          await child.exitCode.timeout(const Duration(seconds: 3));
        } catch (_) {
          releaseSlot = false;
          unawaited(child.exitCode.then((_) => _activeChildren--));
          return err(FailureCode.unavailable, '无法确认出站进程已退出');
        }
      }
      return err(FailureCode.unavailable, '出站进程请求失败');
    } finally {
      timer.cancel();
      await outSubscription?.cancel();
      await errSubscription?.cancel();
      if (child != null) {
        unawaited(
          child.stdin.close().then<void>((_) {}, onError: (Object _) {}),
        );
      }
      if (releaseSlot) _activeChildren--;
    }
  }

  /// Streaming counterpart of [request]: the worker relays provider bytes frame
  /// by frame instead of buffering them, so the head is returned as soon as it
  /// arrives and the body streams afterwards.
  ///
  /// The same guards apply: the request envelope is unchanged, the child is
  /// launched with the trusted `--stream` option only, redirects stay off and
  /// per-frame plus total response sizes are bounded. Cancelling the returned
  /// body stream, a deadline or any protocol violation kills and reaps the
  /// child before the shared capacity slot is released.
  Future<Result<GuardedStreamResponse>> streamRequest(
    String method,
    Uri uri, {
    Map<String, String> headers = const {},
    List<int>? body,
  }) async {
    if (_activeChildren >= _maxChildren) {
      return err(FailureCode.unavailable, '出站进程容量已满');
    }
    // Base64 keeps binary bodies lossless. No request material appears in argv,
    // an environment override, exception messages or child diagnostic output.
    if ((body?.length ?? 0) > _maxIpcBytes ~/ 2) {
      return err(FailureCode.unavailable, '请求超过进程通信限额');
    }
    final input = utf8.encode(
      '${jsonEncode({'method': method, 'url': uri.toString(), 'headers': headers, 'body': body == null ? null : base64Encode(body), 'timeout': timeout.inMicroseconds, 'maxResponseBytes': maxResponseBytes})}\n',
    );
    if (input.length > _maxIpcBytes) {
      return err(FailureCode.unavailable, '请求超过进程通信限额');
    }
    _activeChildren++;
    return _StreamingChild(
      executable: executable,
      workerPath: workerPath,
      autoUncompress: autoUncompress,
      timeout: timeout,
      maxResponseBytes: maxResponseBytes,
      input: input,
    ).start();
  }

  Result<GuardedResponse> _decode(List<int> bytes) {
    try {
      final text = utf8.decode(bytes);
      if (!text.endsWith('\n') || '\n'.allMatches(text).length != 1) {
        throw const FormatException();
      }
      final value = jsonDecode(text);
      if (value is! Map<String, dynamic>) throw const FormatException();
      return decodeEnvelope(value, maxResponseBytes: maxResponseBytes);
    } catch (_) {
      return err(FailureCode.unavailable, '出站进程协议无效');
    }
  }

  /// Validates one buffered worker envelope. Shared by the buffered path and by
  /// a streaming child that does not implement the frame protocol, so both
  /// accept exactly the same worker output and reject exactly the same bytes.
  static Result<GuardedResponse> decodeEnvelope(
    Map<String, dynamic> value, {
    required int maxResponseBytes,
  }) {
    try {
      if (value['ok'] == false &&
          value.length == 2 &&
          (value['code'] == 'forbidden' || value['code'] == 'unavailable')) {
        return err(
          value['code'] == 'forbidden'
              ? FailureCode.forbidden
              : FailureCode.unavailable,
          '出站请求被拒绝或失败',
        );
      }
      if (value.length != 4 ||
          value['ok'] != true ||
          value['statusCode'] is! int ||
          (value['statusCode'] as int) < 100 ||
          (value['statusCode'] as int) > 599 ||
          value['headers'] is! Map<String, dynamic> ||
          value['body'] is! String) {
        throw const FormatException();
      }
      final headers = <String, List<String>>{};
      for (final entry in (value['headers'] as Map<String, dynamic>).entries) {
        if (entry.value is! List ||
            !(entry.value as List).every((v) => v is String)) {
          throw const FormatException();
        }
        headers[entry.key] = List<String>.from(entry.value as List);
      }
      final body = base64Decode(value['body'] as String);
      if (body.length > maxResponseBytes) throw const FormatException();
      return Ok(
        GuardedResponse(
          statusCode: value['statusCode'] as int,
          headers: headers,
          body: body,
        ),
      );
    } catch (_) {
      return err(FailureCode.unavailable, '出站进程协议无效');
    }
  }
}

/// One streaming child process: a validated head frame, then bounded data
/// frames, then an explicit end or failure frame.
///
/// Every terminal path (end frame, worker failure, protocol violation,
/// deadline, consumer cancellation, unexpected exit) reaps the child and only
/// then releases the shared capacity slot, exactly like the buffered path.
final class _StreamingChild {
  _StreamingChild({
    required this.executable,
    required this.workerPath,
    required this.autoUncompress,
    required this.timeout,
    required this.maxResponseBytes,
    required this.input,
  });

  final String executable;
  final String workerPath;
  final bool autoUncompress;
  final Duration timeout;
  final int maxResponseBytes;
  final List<int> input;

  /// A single stdout line, including its JSON envelope, must stay bounded.
  static const _maxFrameLineBytes = 512 * 1024;
  static const _maxFrameDataBytes = 256 * 1024;
  static const _reapTimeout = Duration(seconds: 3);

  final _head = Completer<Result<GuardedStreamResponse>>();
  final _body = StreamController<List<int>>();
  final _pending = <int>[];
  Process? _process;
  StreamSubscription<List<int>>? _outSubscription;
  StreamSubscription<List<int>>? _errSubscription;
  Timer? _deadline;
  Future<void>? _reap;
  var _stderrBytes = 0;
  var _delivered = 0;
  var _terminal = false;
  var _exited = false;
  var _released = false;
  var _bodyClosed = false;

  Future<Result<GuardedStreamResponse>> start() async {
    final Process process;
    try {
      // Keep deployment credentials out of the child's ambient environment.
      // Windows still needs SystemRoot when the Dart executable starts a script.
      process = await Process.start(
        executable,
        [workerPath, if (autoUncompress) '--decode-gzip', '--stream'],
        environment: {
          if (Platform.isWindows && Platform.environment['SystemRoot'] != null)
            'SystemRoot': Platform.environment['SystemRoot']!,
        },
        includeParentEnvironment: false,
      );
    } catch (_) {
      _release();
      return err(FailureCode.unavailable, '出站进程请求失败');
    }
    _process = process;
    _body.onCancel = () => _shutdown(force: true);
    unawaited(process.exitCode.then((_) => _onExit()));
    _outSubscription = process.stdout.listen(
      _onStdout,
      onError: (Object _) => _fail(),
      onDone: () {},
    );
    _errSubscription = process.stderr.listen(
      (chunk) {
        // Discard diagnostics entirely; keep only a bounded byte counter.
        _stderrBytes += chunk.length;
        if (_stderrBytes > ProcessHttpTransport._maxStderrBytes) _fail();
      },
      onError: (Object _) => _fail(),
      onDone: () {},
    );
    _deadline = Timer(timeout, _fail);
    try {
      process.stdin.add(input);
      await process.stdin.close();
    } catch (_) {
      _fail();
    }
    return _head.future;
  }

  void _onStdout(List<int> chunk) {
    if (_terminal) return;
    _pending.addAll(chunk);
    var start = 0;
    for (var index = 0; index < _pending.length; index++) {
      if (_pending[index] != 0x0a) continue;
      final line = _pending.sublist(start, index);
      start = index + 1;
      _onLine(line);
      if (_terminal) break;
    }
    if (start > 0) _pending.removeRange(0, start);
    if (!_terminal && _pending.length > _maxFrameLineBytes) _fail();
  }

  void _onLine(List<int> bytes) {
    var end = bytes.length;
    if (end > 0 && bytes[end - 1] == 0x0d) end--;
    if (end == 0) return;
    final Object? frame;
    try {
      frame = jsonDecode(utf8.decode(bytes.sublist(0, end)));
    } catch (_) {
      _fail();
      return;
    }
    if (frame is! Map<String, dynamic>) {
      _fail();
      return;
    }
    // A worker that does not implement the frame protocol (an older deployment
    // or a fixture worker) answers a streaming request with the buffered
    // envelope. It is validated exactly like the buffered path and exposed as
    // one bounded body chunk, so the caller still sees head-then-body.
    if (!_head.isCompleted && frame.containsKey('ok')) {
      _onLegacyEnvelope(frame);
      return;
    }
    switch (frame['t']) {
      case 'head':
        _onHead(frame);
      case 'data':
        _onData(frame);
      case 'end':
        _onEnd();
      case 'fail':
        _onWorkerFailure(frame);
      default:
        _fail();
    }
  }

  void _onLegacyEnvelope(Map<String, dynamic> frame) {
    final decoded = ProcessHttpTransport.decodeEnvelope(
      frame,
      maxResponseBytes: maxResponseBytes,
    );
    _terminal = true;
    _deadline?.cancel();
    unawaited(_closeBody());
    // Reported after the reap, like every other pre-head terminal state.
    unawaited(
      _shutdown(force: false).then((_) {
        if (decoded case Err<GuardedResponse>(:final failure)) {
          _completeHead(Err(failure));
        } else {
          final value = decoded.value;
          _completeHead(
            Ok(
              GuardedStreamResponse(
                statusCode: value.statusCode,
                headers: value.headers,
                body: Stream<List<int>>.value(value.body),
              ),
            ),
          );
        }
      }),
    );
  }

  void _onHead(Map<String, dynamic> frame) {
    final statusCode = frame['statusCode'];
    final headers = frame['headers'];
    if (_head.isCompleted ||
        frame.length != 3 ||
        statusCode is! int ||
        statusCode < 100 ||
        statusCode > 599 ||
        headers is! Map<String, dynamic>) {
      _fail();
      return;
    }
    final parsed = <String, List<String>>{};
    for (final entry in headers.entries) {
      final values = entry.value;
      if (values is! List || !values.every((value) => value is String)) {
        _fail();
        return;
      }
      parsed[entry.key] = List<String>.from(values);
    }
    _head.complete(
      Ok(
        GuardedStreamResponse(
          statusCode: statusCode,
          headers: parsed,
          body: _body.stream,
        ),
      ),
    );
  }

  void _onData(Map<String, dynamic> frame) {
    final encoded = frame['b'];
    if (!_head.isCompleted || frame.length != 2 || encoded is! String) {
      _fail();
      return;
    }
    final List<int> bytes;
    try {
      bytes = base64Decode(encoded);
    } catch (_) {
      _fail();
      return;
    }
    if (bytes.length > _maxFrameDataBytes ||
        bytes.length > maxResponseBytes - _delivered) {
      _fail();
      return;
    }
    _delivered += bytes.length;
    _body.add(bytes);
  }

  void _onEnd() {
    if (!_head.isCompleted) {
      _fail();
      return;
    }
    if (_terminal) return;
    _terminal = true;
    _deadline?.cancel();
    unawaited(_closeBody());
    unawaited(_shutdown(force: false));
  }

  void _onWorkerFailure(Map<String, dynamic> frame) {
    final code = frame['code'];
    if (_head.isCompleted ||
        frame.length != 2 ||
        (code != 'forbidden' && code != 'unavailable')) {
      _fail();
      return;
    }
    _terminal = true;
    _deadline?.cancel();
    unawaited(_closeBody());
    // The caller must never observe a released capacity slot that the child
    // still occupies, so a pre-head failure is reported after the reap.
    unawaited(
      _shutdown(force: true).then(
        (_) => _completeHead(
          err(
            code == 'forbidden'
                ? FailureCode.forbidden
                : FailureCode.unavailable,
            '出站请求被拒绝或失败',
          ),
        ),
      ),
    );
  }

  void _fail() {
    if (_terminal) return;
    _terminal = true;
    _deadline?.cancel();
    if (_head.isCompleted) {
      _addBodyError();
      unawaited(_closeBody());
      unawaited(_shutdown(force: true));
      return;
    }
    unawaited(_closeBody());
    unawaited(
      _shutdown(force: true).then(
        (_) => _completeHead(
          err(FailureCode.unavailable, '出站进程请求失败或超时'),
        ),
      ),
    );
  }

  void _onExit() {
    _exited = true;
    if (_terminal) return;
    _terminal = true;
    _deadline?.cancel();
    if (_head.isCompleted) {
      _addBodyError();
      unawaited(_closeBody());
      unawaited(_shutdown(force: false));
      return;
    }
    unawaited(_closeBody());
    unawaited(
      _shutdown(force: false).then(
        (_) => _completeHead(err(FailureCode.unavailable, '出站进程请求失败')),
      ),
    );
  }

  void _completeHead(Result<GuardedStreamResponse> value) {
    if (!_head.isCompleted) _head.complete(value);
  }

  void _addBodyError() {
    if (_bodyClosed) return;
    _body.addError(const _StreamAborted());
  }

  Future<void> _closeBody() {
    if (_bodyClosed) return Future<void>.value();
    _bodyClosed = true;
    return _body.close();
  }

  Future<void> _shutdown({required bool force}) {
    final process = _process;
    _deadline?.cancel();
    if (process == null) {
      _release();
      return Future<void>.value();
    }
    if (force && !_exited) {
      // Windows requires sigkill here: Dart's default signal did not terminate
      // a child blocked inside a native TLS handshake in the lifecycle test.
      try {
        process.kill(ProcessSignal.sigkill);
      } catch (_) {
        // The child may already be gone; observed exit below decides.
      }
    }
    return _reap ??= _awaitExit(process);
  }

  Future<void> _awaitExit(Process process) async {
    try {
      await process.exitCode.timeout(_reapTimeout);
    } catch (_) {
      try {
        if (!_exited) process.kill(ProcessSignal.sigkill);
      } catch (_) {
        // Observed exit below decides.
      }
      try {
        await process.exitCode.timeout(_reapTimeout);
      } catch (_) {
        // Retain capacity until exit is actually observed. Never report that
        // resources were reclaimed merely because kill() was attempted.
        unawaited(process.exitCode.then((_) => _release()));
        return;
      }
    }
    _release();
  }

  void _release() {
    if (_released) return;
    _released = true;
    unawaited(_outSubscription?.cancel() ?? Future<void>.value());
    unawaited(_errSubscription?.cancel() ?? Future<void>.value());
    final process = _process;
    if (process != null) {
      unawaited(
        process.stdin.close().then<void>((_) {}, onError: (Object _) {}),
      );
    }
    ProcessHttpTransport._activeChildren--;
  }
}

/// In-band body failure. Deliberately opaque: it must never carry provider
/// bytes, a URL or a credential.
final class _StreamAborted implements Exception {
  const _StreamAborted();

  @override
  String toString() => 'StreamAborted';
}
