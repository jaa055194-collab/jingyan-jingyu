/// Bounded `dart:io` adapters for the pure-Dart MCP runtime.
///
/// Stdio uses real newline-delimited JSON-RPC processes without a shell or
/// parent environment. Streamable HTTP requires a guard before every POST and
/// DELETE, pins each socket to the guard's resolved address, disables proxies
/// and redirects, and preserves the original TLS hostname. No external network
/// access is implicit in these adapters.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'src/plugin_mcp.dart';

export 'src/plugin_mcp.dart';

final class McpIoLimits {
  const McpIoLimits({
    this.maxRequestBytes = 256 * 1024,
    this.maxResponseBytes = 1024 * 1024,
    this.maxStderrBytes = 64 * 1024,
    this.maxInFlight = 8,
    this.connectionTimeout = const Duration(seconds: 5),
    this.killGracePeriod = const Duration(seconds: 2),
    this.closeTimeout = const Duration(seconds: 2),
  });

  final int maxRequestBytes;
  final int maxResponseBytes;
  final int maxStderrBytes;
  final int maxInFlight;
  final Duration connectionTimeout;
  final Duration killGracePeriod;
  final Duration closeTimeout;
}

/// Guard input for one HTTP operation. Request bodies and tool content are not
/// exposed to diagnostics; the guard receives only routing/session metadata.
final class McpHttpRequest {
  const McpHttpRequest({
    required this.method,
    required this.uri,
    required this.sessionId,
  });

  final String method;
  final Uri uri;
  final String? sessionId;
}

/// A guard decision with an already resolved numeric IP address.
final class McpHttpAuthorization {
  const McpHttpAuthorization({required this.address});

  final InternetAddress address;
}

abstract interface class McpHttpGuard {
  Future<McpHttpAuthorization> authorize(McpHttpRequest request);
}

/// Injectable process creation boundary for deterministic lifecycle tests.
/// Production defaults to [Process.start] with no shell or parent environment.
typedef McpProcessFactory = Future<Process> Function(McpStdioConfig config);

final class IoMcpTransportFactory {
  const IoMcpTransportFactory({
    this.httpGuard,
    this.processFactory,
    this.limits = const McpIoLimits(),
    this.platformName,
  });

  final McpHttpGuard? httpGuard;
  final McpProcessFactory? processFactory;
  final McpIoLimits limits;
  final String? platformName;

  /// Creates a low-level transport. Normal callers should use [McpClient.connect]
  /// so declarative scopes and exact process policy are checked before this call.
  Future<McpTransport> call(McpServerConfig config) async {
    _validateLimits(limits);
    switch (config) {
      case McpStdioConfig():
        final platform = platformName ?? Platform.operatingSystem;
        if (platform.toLowerCase() == 'android') {
          throw const McpException(
            McpIssueCode.unsupportedPlatform,
            'Android does not support MCP stdio processes',
          );
        }
        return McpStdioTransport.start(
          config,
          limits,
          processFactory: processFactory,
        );
      case McpHttpConfig():
        final guard = httpGuard;
        if (guard == null) {
          throw const McpException(
            McpIssueCode.permissionDenied,
            'MCP HTTP requires an injected URL guard',
          );
        }
        return McpStreamableHttpTransport(config, guard, limits);
    }
  }
}

final class _PendingRequest {
  final Completer<Map<String, Object?>> completer =
      Completer<Map<String, Object?>>();
  Timer? timer;
}

final class _McpDeadline {
  _McpDeadline(this.timeout);

  final Duration timeout;
  final Stopwatch stopwatch = Stopwatch()..start();

  Duration remaining() {
    final left = timeout - stopwatch.elapsed;
    if (left <= Duration.zero) throw _stdioTimeout;
    return left;
  }
}

const McpException _stdioTimeout = McpException(
  McpIssueCode.timeout,
  'MCP stdio request timed out',
);

/// Real newline-delimited JSON-RPC over a directly spawned child process.
final class McpStdioTransport implements McpTransport {
  McpStdioTransport._(this._process, this.limits) {
    _stdoutSubscription = _process.stdout.listen(
      _onStdout,
      onError: (Object _) => _fail(_transportFailure),
      onDone: () {
        if (!_closed) _fail(_transportFailure);
      },
      cancelOnError: false,
    );
    _stderrSubscription = _process.stderr.listen(
      _onStderr,
      onError: (Object _) => _fail(_transportFailure),
      onDone: () {},
      cancelOnError: false,
    );
    unawaited(
      _process.exitCode.then<void>((_) {
        if (!_closed) _fail(_transportFailure);
      }),
    );
  }

  final Process _process;
  final McpIoLimits limits;
  final Map<int, _PendingRequest> _pending = <int, _PendingRequest>{};
  final List<int> _stdoutLine = <int>[];
  late final StreamSubscription<List<int>> _stdoutSubscription;
  late final StreamSubscription<List<int>> _stderrSubscription;
  Future<void> _writeTail = Future<void>.value();
  McpException? _failure;
  var _stderrBytes = 0;
  var _nextId = 1;
  var _closed = false;
  Future<void>? _closeFuture;
  Timer? _killEscalation;

  static Future<McpStdioTransport> start(
    McpStdioConfig config,
    McpIoLimits limits, {
    McpProcessFactory? processFactory,
  }) async {
    try {
      final factory = processFactory;
      final process = factory == null
          ? await Process.start(
              config.executable,
              config.arguments,
              workingDirectory: config.workingDirectory,
              environment: config.environment,
              includeParentEnvironment: false,
              runInShell: false,
            )
          : await factory(config);
      return McpStdioTransport._(process, limits);
    } on McpException {
      rethrow;
    } on Object {
      throw const McpException(
        McpIssueCode.transport,
        'Unable to start MCP stdio process',
      );
    }
  }

  @override
  Future<Map<String, Object?>> request(
    String method,
    Map<String, Object?> params, {
    required Duration timeout,
  }) async {
    _ensureWritable(timeout);
    final deadline = _McpDeadline(timeout);
    if (_pending.length >= limits.maxInFlight) {
      throw const McpException(
        McpIssueCode.limitExceeded,
        'MCP stdio in-flight limit exceeded',
      );
    }
    final id = _nextId++;
    final pending = _PendingRequest();
    _pending[id] = pending;
    pending.timer = Timer(deadline.remaining(), () {
      final current = _pending.remove(id);
      if (current == null || current.completer.isCompleted) return;
      current.completer.completeError(_stdioTimeout);
    });
    final response = pending.completer.future;
    // Mark the inner future handled before any queued write can block. Awaiting
    // [response] later still delivers the same error to the caller.
    unawaited(
      response.then<void>((_) {}, onError: (Object _, StackTrace _) {}),
    );
    try {
      await _write(
        <String, Object?>{
          'jsonrpc': '2.0',
          'id': id,
          'method': method,
          'params': params,
        },
        deadline,
        isValid: () => _pending.containsKey(id),
      );
      return await response;
    } on Object {
      final current = _pending.remove(id);
      current?.timer?.cancel();
      rethrow;
    }
  }

  @override
  Future<void> notify(
    String method,
    Map<String, Object?> params, {
    required Duration timeout,
  }) async {
    _ensureWritable(timeout);
    final deadline = _McpDeadline(timeout);
    await _write(<String, Object?>{
      'jsonrpc': '2.0',
      'method': method,
      'params': params,
    }, deadline);
  }

  Future<void> _write(
    Map<String, Object?> message,
    _McpDeadline deadline, {
    bool Function()? isValid,
  }) {
    final queued = _writeTail.then<void>((_) async {
      _ensureWritable(deadline.timeout);
      deadline.remaining();
      if (isValid != null && !isValid()) throw _stdioTimeout;
      final List<int> bytes;
      try {
        bytes = utf8.encode(jsonEncode(message));
      } on Object {
        throw const McpException(
          McpIssueCode.invalidParams,
          'MCP request is not valid JSON',
        );
      }
      if (bytes.length + 1 > limits.maxRequestBytes) {
        throw const McpException(
          McpIssueCode.tooLarge,
          'MCP request exceeds its byte limit',
        );
      }
      deadline.remaining();
      if (isValid != null && !isValid()) throw _stdioTimeout;
      try {
        _process.stdin.add(bytes);
        _process.stdin.add(<int>[10]);
        await _process.stdin.flush().timeout(deadline.remaining());
      } on TimeoutException {
        _fail(_stdioTimeout);
        throw _stdioTimeout;
      } on McpException {
        rethrow;
      } on Object {
        throw _transportFailure;
      }
    });
    final operation = queued.timeout(
      deadline.remaining(),
      onTimeout: () => throw _stdioTimeout,
    );
    _writeTail = queued.catchError((Object _) {});
    return operation;
  }

  void _onStdout(List<int> chunk) {
    if (_closed || _failure != null) return;
    for (final byte in chunk) {
      if (byte == 10) {
        if (_stdoutLine.isNotEmpty && _stdoutLine.last == 13) {
          _stdoutLine.removeLast();
        }
        if (_stdoutLine.isNotEmpty) {
          final bytes = Uint8List.fromList(_stdoutLine);
          _stdoutLine.clear();
          _onMessage(bytes);
        } else {
          _stdoutLine.clear();
        }
        if (_failure != null) return;
      } else {
        if (_stdoutLine.length >= limits.maxResponseBytes) {
          _fail(
            const McpException(
              McpIssueCode.tooLarge,
              'MCP stdio response exceeds its byte limit',
            ),
          );
          return;
        }
        _stdoutLine.add(byte);
      }
    }
  }

  void _onMessage(List<int> bytes) {
    final Object? decoded;
    try {
      decoded = _decodeTransportJson(bytes);
    } on McpException catch (error) {
      _fail(error);
      return;
    }
    if (decoded is! Map<Object?, Object?> ||
        decoded['jsonrpc'] != '2.0' ||
        decoded['id'] is! int) {
      // Valid server notifications are not responses to this client's pending
      // requests. Malformed response-shaped messages fail the affected stream.
      if (decoded is Map<Object?, Object?> && decoded['method'] is String) {
        return;
      }
      _fail(_malformedIoResponse);
      return;
    }
    final id = decoded['id']! as int;
    final pending = _pending[id];
    if (pending == null || pending.completer.isCompleted) return;
    try {
      final result = _decodeRpcResult(decoded, id);
      _pending.remove(id);
      pending.timer?.cancel();
      pending.completer.complete(result);
    } on McpException catch (error) {
      _pending.remove(id);
      pending.timer?.cancel();
      pending.completer.completeError(error);
    }
  }

  void _onStderr(List<int> chunk) {
    if (_closed || _failure != null) return;
    if (chunk.length > limits.maxStderrBytes - _stderrBytes) {
      _fail(
        const McpException(
          McpIssueCode.tooLarge,
          'MCP stdio stderr exceeds its byte limit',
        ),
      );
      return;
    }
    _stderrBytes += chunk.length;
  }

  void _ensureWritable(Duration timeout) {
    if (timeout <= Duration.zero) {
      throw const McpException(
        McpIssueCode.invalidParams,
        'MCP timeout must be positive',
      );
    }
    if (_closed) {
      throw const McpException(
        McpIssueCode.closed,
        'MCP stdio transport is closed',
      );
    }
    final failure = _failure;
    if (failure != null) throw failure;
  }

  void _fail(McpException error) {
    if (_closed || _failure != null) return;
    _failure = error;
    for (final pending in _pending.values) {
      pending.timer?.cancel();
      if (!pending.completer.isCompleted) {
        pending.completer.completeError(error);
      }
    }
    _pending.clear();
    unawaited(_process.stdin.close().catchError((Object _) {}));
    _process.kill();
    _escalateKill();
  }

  void _escalateKill() {
    if (Platform.isWindows || _killEscalation != null) return;
    var exited = false;
    unawaited(
      _process.exitCode.then<void>((_) {
        exited = true;
        _killEscalation?.cancel();
      }),
    );
    _killEscalation = Timer(limits.killGracePeriod, () {
      if (!exited) _process.kill(ProcessSignal.sigkill);
    });
  }

  @override
  Future<void> close() => _closeFuture ??= _close();

  Future<void> _close() async {
    _closed = true;
    for (final pending in _pending.values) {
      pending.timer?.cancel();
      if (!pending.completer.isCompleted) {
        pending.completer.completeError(
          const McpException(McpIssueCode.closed, 'MCP stdio transport closed'),
        );
      }
    }
    _pending.clear();
    try {
      await _process.stdin.close().timeout(limits.killGracePeriod);
    } on Object {
      // Continue to process termination and stream cleanup.
    }
    var exited = false;
    unawaited(
      _process.exitCode.then<void>((_) {
        exited = true;
        _killEscalation?.cancel();
      }),
    );
    try {
      await _process.exitCode.timeout(limits.killGracePeriod);
      exited = true;
    } on Object {
      _process.kill();
      _escalateKill();
      try {
        await _process.exitCode.timeout(limits.killGracePeriod);
        exited = true;
      } on Object {
        // The operation remains bounded even if the OS cannot report exit yet.
      }
    }
    if (exited) _killEscalation?.cancel();
    try {
      await Future.wait<void>(<Future<void>>[
        _stdoutSubscription.cancel(),
        _stderrSubscription.cancel(),
      ]).timeout(limits.killGracePeriod);
    } on Object {
      // Stream cancellation is best-effort after the process is terminated.
    }
  }
}

final class _ActiveHttpOperation {
  final Completer<void> done = Completer<void>();
  HttpClient? client;
}

/// Streamable HTTP with a mandatory guard and a per-operation pinned client.
final class McpStreamableHttpTransport implements McpTransport {
  McpStreamableHttpTransport(this._config, this._guard, this.limits);

  final McpHttpConfig _config;
  final McpHttpGuard _guard;
  final McpIoLimits limits;
  final Set<_ActiveHttpOperation> _activeOperations = <_ActiveHttpOperation>{};
  var _nextId = 1;
  var _inFlight = 0;
  var _closed = false;
  String? _sessionId;
  Future<void>? _closeFuture;

  @override
  Future<Map<String, Object?>> request(
    String method,
    Map<String, Object?> params, {
    required Duration timeout,
  }) async {
    _ensureOpen(timeout);
    if (_inFlight >= limits.maxInFlight) {
      throw const McpException(
        McpIssueCode.limitExceeded,
        'MCP HTTP in-flight limit exceeded',
      );
    }
    _inFlight++;
    try {
      final id = _nextId++;
      return await _send(
            'POST',
            <String, Object?>{
              'jsonrpc': '2.0',
              'id': id,
              'method': method,
              'params': params,
            },
            timeout,
            expectedId: id,
          )
          as Map<String, Object?>;
    } finally {
      _inFlight--;
    }
  }

  @override
  Future<void> notify(
    String method,
    Map<String, Object?> params, {
    required Duration timeout,
  }) async {
    _ensureOpen(timeout);
    if (_inFlight >= limits.maxInFlight) {
      throw const McpException(
        McpIssueCode.limitExceeded,
        'MCP HTTP in-flight limit exceeded',
      );
    }
    _inFlight++;
    try {
      await _send('POST', <String, Object?>{
        'jsonrpc': '2.0',
        'method': method,
        'params': params,
      }, timeout);
    } finally {
      _inFlight--;
    }
  }

  Future<Object?> _send(
    String httpMethod,
    Map<String, Object?>? body,
    Duration timeout, {
    int? expectedId,
    bool closing = false,
  }) async {
    if (timeout <= Duration.zero) {
      throw const McpException(
        McpIssueCode.invalidParams,
        'MCP timeout must be positive',
      );
    }
    _ActiveHttpOperation? operation;
    if (!closing) {
      operation = _ActiveHttpOperation();
      _activeOperations.add(operation);
    }
    HttpClient? client;
    var stage = 'authorization';
    final stopwatch = Stopwatch()..start();
    Duration remaining() {
      final left = timeout - stopwatch.elapsed;
      if (left <= Duration.zero) throw TimeoutException('MCP deadline');
      return left;
    }

    void checkOpen() {
      if (!closing && _closed) {
        throw const McpException(
          McpIssueCode.closed,
          'MCP HTTP transport closed during an operation',
        );
      }
    }

    Future<T> bounded<T>(Future<T> future) => future.timeout(
      remaining(),
      onTimeout: () {
        client?.close(force: true);
        operation?.client?.close(force: true);
        throw TimeoutException('MCP deadline');
      },
    );

    try {
      final authorization = await bounded(
        _guard.authorize(
          McpHttpRequest(
            method: httpMethod,
            uri: _config.uri,
            sessionId: _sessionId,
          ),
        ),
      );
      checkOpen();
      if (authorization.address.type == InternetAddressType.unix) {
        throw const McpException(
          McpIssueCode.permissionDenied,
          'MCP HTTP guard must return a numeric IP address',
        );
      }
      final uri = _config.uri;
      final httpClient = HttpClient()..autoUncompress = false;
      httpClient.findProxy = (_) => 'DIRECT';
      httpClient.connectionTimeout = limits.connectionTimeout;
      httpClient.maxConnectionsPerHost = 1;
      httpClient.connectionFactory = (url, proxyHost, proxyPort) async {
        if (url != uri || proxyHost != null || proxyPort != null) {
          throw const McpException(
            McpIssueCode.permissionDenied,
            'MCP HTTP connection escaped its direct pinned route',
          );
        }
        final rawTask = await Socket.startConnect(
          authorization.address,
          url.port,
        );
        if (url.scheme == 'http') return rawTask;
        Socket? rawSocket;
        final secure = rawTask.socket.then<SecureSocket>((socket) {
          rawSocket = socket;
          return SecureSocket.secure(
            socket,
            host: uri.host,
            supportedProtocols: const <String>['http/1.1'],
          );
        });
        return ConnectionTask.fromSocket<Socket>(secure, () {
          rawTask.cancel();
          rawSocket?.destroy();
        });
      };
      client = httpClient;
      operation?.client = httpClient;
      stage = 'request';
      final request = await bounded(httpClient.openUrl(httpMethod, uri));
      checkOpen();
      request
        ..followRedirects = false
        ..maxRedirects = 0
        ..persistentConnection = false;
      request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      request.headers.set('MCP-Protocol-Version', mcpProtocolVersion);
      final sessionId = _sessionId;
      if (sessionId != null) {
        request.headers.set('Mcp-Session-Id', sessionId);
      }
      if (body != null) {
        final List<int> bytes;
        try {
          bytes = utf8.encode(jsonEncode(body));
        } on Object {
          throw const McpException(
            McpIssueCode.invalidParams,
            'MCP request is not valid JSON',
          );
        }
        if (bytes.length > limits.maxRequestBytes) {
          throw const McpException(
            McpIssueCode.tooLarge,
            'MCP request exceeds its byte limit',
          );
        }
        request.headers.contentType = ContentType.json;
        request.headers.set(
          HttpHeaders.acceptHeader,
          'application/json, text/event-stream',
        );
        request.add(bytes);
      }
      stage = 'response-headers';
      final response = await bounded(request.close());
      checkOpen();
      if (_isRedirect(response.statusCode)) {
        throw const McpException(
          McpIssueCode.httpFailure,
          'MCP HTTP redirects are not allowed',
        );
      }
      if (response.statusCode == HttpStatus.notFound &&
          httpMethod != 'DELETE' &&
          _sessionId != null) {
        _expireRoute();
        throw const McpException(
          McpIssueCode.httpFailure,
          'MCP HTTP session is no longer valid',
        );
      }
      _captureSession(
        response.headers.value('Mcp-Session-Id'),
        allowAssignment:
            httpMethod == 'POST' && body?['method'] == 'initialize',
      );
      if (response.contentLength > limits.maxResponseBytes) {
        throw const McpException(
          McpIssueCode.tooLarge,
          'MCP HTTP response exceeds its byte limit',
        );
      }
      stage = 'response-body';
      if (httpMethod == 'DELETE') {
        if (response.statusCode == HttpStatus.ok ||
            response.statusCode == HttpStatus.accepted ||
            response.statusCode == HttpStatus.noContent ||
            response.statusCode == HttpStatus.notFound ||
            response.statusCode == HttpStatus.methodNotAllowed) {
          await bounded(_drainBounded(response, limits.maxResponseBytes));
          checkOpen();
          return null;
        }
        throw const McpException(
          McpIssueCode.httpFailure,
          'MCP HTTP session termination failed',
        );
      }
      if (expectedId == null) {
        if (response.statusCode == HttpStatus.accepted ||
            response.statusCode == HttpStatus.noContent ||
            response.statusCode == HttpStatus.ok) {
          await bounded(_drainBounded(response, limits.maxResponseBytes));
          checkOpen();
          return null;
        }
        throw const McpException(
          McpIssueCode.httpFailure,
          'MCP HTTP notification failed',
        );
      }
      if (response.statusCode != HttpStatus.ok) {
        throw const McpException(
          McpIssueCode.httpFailure,
          'MCP HTTP request returned an unsuccessful status',
        );
      }
      final mime = response.headers.contentType?.mimeType.toLowerCase();
      if (mime == 'application/json') {
        final bytes = await bounded(
          _readBounded(response, limits.maxResponseBytes),
        );
        checkOpen();
        return _decodeRpcResult(_decodeTransportJson(bytes), expectedId);
      }
      if (mime == 'text/event-stream') {
        final result = await bounded(
          _readSseResponse(response, expectedId, limits.maxResponseBytes),
        );
        checkOpen();
        return result;
      }
      throw _malformedIoResponse;
    } on TimeoutException {
      if (!closing && _closed) {
        throw const McpException(
          McpIssueCode.closed,
          'MCP HTTP transport closed during an operation',
        );
      }
      throw McpException(
        McpIssueCode.timeout,
        'MCP HTTP operation timed out during $stage',
      );
    } on McpException {
      rethrow;
    } on Object {
      if (!closing && _closed) {
        throw const McpException(
          McpIssueCode.closed,
          'MCP HTTP transport closed during an operation',
        );
      }
      throw const McpException(
        McpIssueCode.httpFailure,
        'MCP HTTP operation failed',
      );
    } finally {
      client?.close(force: true);
      final current = operation;
      if (current != null) {
        current.client = null;
        _activeOperations.remove(current);
        if (!current.done.isCompleted) current.done.complete();
      }
    }
  }

  void _captureSession(String? value, {required bool allowAssignment}) {
    if (value == null) return;
    final valid =
        value.isNotEmpty &&
        value.length <= 256 &&
        value.codeUnits.every((code) => code >= 0x21 && code <= 0x7e);
    if (!valid ||
        (value != _sessionId && (_sessionId != null || !allowAssignment))) {
      _expireRoute();
      throw _malformedIoResponse;
    }
    _sessionId = value;
  }

  void _expireRoute() {
    _closed = true;
    _sessionId = null;
    for (final operation in _activeOperations) {
      operation.client?.close(force: true);
    }
  }

  void _ensureOpen(Duration timeout) {
    if (timeout <= Duration.zero) {
      throw const McpException(
        McpIssueCode.invalidParams,
        'MCP timeout must be positive',
      );
    }
    if (_closed) {
      throw const McpException(
        McpIssueCode.closed,
        'MCP HTTP transport is closed',
      );
    }
  }

  @override
  Future<void> close() => _closeFuture ??= _close();

  Future<void> _close() async {
    _closed = true;
    final operations = _activeOperations.toList();
    for (final operation in operations) {
      operation.client?.close(force: true);
    }
    if (operations.isNotEmpty) {
      try {
        await Future.wait<void>(
          operations.map((operation) => operation.done.future),
        ).timeout(limits.closeTimeout);
      } on TimeoutException {
        throw const McpException(
          McpIssueCode.timeout,
          'MCP HTTP close timed out while cancelling active requests',
        );
      }
    }
    if (_sessionId == null) return;
    try {
      await _send('DELETE', null, limits.closeTimeout, closing: true);
    } finally {
      _sessionId = null;
    }
  }
}

final class _SseEvent {
  final StringBuffer data = StringBuffer();
}

Future<Map<String, Object?>> _readSseResponse(
  HttpClientResponse response,
  int expectedId,
  int maxBytes,
) {
  final completer = Completer<Map<String, Object?>>();
  final line = <int>[];
  var event = _SseEvent();
  var total = 0;
  var finished = false;
  late final StreamSubscription<List<int>> subscription;

  void dispatch() {
    if (finished) return;
    if (event.data.isEmpty) {
      event = _SseEvent();
      return;
    }
    final Object? decoded;
    try {
      decoded = _decodeTransportJsonText(event.data.toString());
    } on McpException catch (error) {
      finished = true;
      completer.completeError(error);
      unawaited(subscription.cancel());
      return;
    } on Object {
      finished = true;
      completer.completeError(_malformedIoResponse);
      unawaited(subscription.cancel());
      return;
    }
    event = _SseEvent();
    if (decoded is Map<Object?, Object?> && decoded['id'] != expectedId) {
      return;
    }
    try {
      final result = _decodeRpcResult(decoded, expectedId);
      finished = true;
      completer.complete(result);
      unawaited(subscription.cancel());
    } on McpException catch (error) {
      finished = true;
      completer.completeError(error);
      unawaited(subscription.cancel());
    }
  }

  void processLine() {
    if (finished) return;
    final String text;
    try {
      text = utf8.decode(line);
    } on Object {
      finished = true;
      completer.completeError(_malformedIoResponse);
      unawaited(subscription.cancel());
      return;
    }
    line.clear();
    if (text.isEmpty) {
      dispatch();
      return;
    }
    if (text.startsWith(':')) return;
    final colon = text.indexOf(':');
    final field = colon < 0 ? text : text.substring(0, colon);
    var value = colon < 0 ? '' : text.substring(colon + 1);
    if (value.startsWith(' ')) value = value.substring(1);
    if (field == 'data') {
      if (event.data.isNotEmpty) event.data.write('\n');
      event.data.write(value);
    }
  }

  subscription = response.listen(
    (chunk) {
      if (finished) return;
      total += chunk.length;
      if (total > maxBytes) {
        finished = true;
        completer.completeError(
          const McpException(
            McpIssueCode.tooLarge,
            'MCP SSE response exceeds its byte limit',
          ),
        );
        unawaited(subscription.cancel());
        return;
      }
      for (final byte in chunk) {
        if (finished) return;
        if (byte == 10) {
          if (line.isNotEmpty && line.last == 13) line.removeLast();
          processLine();
        } else {
          if (line.length >= maxBytes) {
            finished = true;
            completer.completeError(
              const McpException(
                McpIssueCode.tooLarge,
                'MCP SSE line exceeds its byte limit',
              ),
            );
            unawaited(subscription.cancel());
            return;
          }
          line.add(byte);
        }
      }
    },
    onError: (Object _) {
      if (finished) return;
      finished = true;
      completer.completeError(_malformedIoResponse);
    },
    onDone: () {
      if (finished) return;
      if (line.isNotEmpty) processLine();
      if (!finished && event.data.isNotEmpty) dispatch();
      if (!finished) {
        finished = true;
        completer.completeError(_malformedIoResponse);
      }
    },
    cancelOnError: false,
  );
  return completer.future;
}

Object? _decodeTransportJson(List<int> bytes) {
  final String source;
  try {
    source = utf8.decode(bytes);
  } on Object {
    throw _malformedIoResponse;
  }
  return _decodeTransportJsonText(source);
}

Object? _decodeTransportJsonText(String source) {
  _checkTransportNesting(source);
  try {
    return jsonDecode(source);
  } on Object {
    throw _malformedIoResponse;
  }
}

void _checkTransportNesting(String source) {
  var depth = 0;
  var inString = false;
  var escaped = false;
  for (final code in source.codeUnits) {
    if (inString) {
      if (escaped) {
        escaped = false;
      } else if (code == 0x5c) {
        escaped = true;
      } else if (code == 0x22) {
        inString = false;
      }
      continue;
    }
    if (code == 0x22) {
      inString = true;
    } else if (code == 0x7b || code == 0x5b) {
      depth++;
      if (depth > 32) {
        throw const McpException(
          McpIssueCode.tooLarge,
          'MCP response exceeds its JSON nesting limit',
        );
      }
    } else if ((code == 0x7d || code == 0x5d) && depth > 0) {
      depth--;
    }
  }
}

Map<String, Object?> _decodeRpcResult(Object? decoded, int expectedId) {
  if (decoded is! Map<Object?, Object?> ||
      decoded['jsonrpc'] != '2.0' ||
      decoded['id'] != expectedId ||
      (decoded.containsKey('result') == decoded.containsKey('error'))) {
    throw _malformedIoResponse;
  }
  _validateJson(decoded, 0);
  if (decoded.containsKey('error')) {
    final error = decoded['error'];
    if (error is! Map<Object?, Object?> ||
        error['code'] is! int ||
        error['message'] is! String) {
      throw _malformedIoResponse;
    }
    throw const McpException(
      McpIssueCode.remoteError,
      'MCP server returned a JSON-RPC error',
    );
  }
  final result = decoded['result'];
  if (result is! Map<Object?, Object?>) throw _malformedIoResponse;
  final output = <String, Object?>{};
  for (final entry in result.entries) {
    final key = entry.key;
    if (key is! String) throw _malformedIoResponse;
    output[key] = entry.value;
  }
  return output;
}

void _validateJson(Object? value, int depth) {
  if (depth > 32) throw _malformedIoResponse;
  if (value == null || value is bool) return;
  if (value is String) {
    if (value.length > 64 * 1024) throw _malformedIoResponse;
    return;
  }
  if (value is num) {
    if (!value.isFinite) throw _malformedIoResponse;
    return;
  }
  if (value is List<Object?>) {
    for (final item in value) {
      _validateJson(item, depth + 1);
    }
    return;
  }
  if (value is Map<Object?, Object?>) {
    for (final entry in value.entries) {
      if (entry.key is! String) throw _malformedIoResponse;
      _validateJson(entry.value, depth + 1);
    }
    return;
  }
  throw _malformedIoResponse;
}

Future<Uint8List> _readBounded(Stream<List<int>> stream, int maxBytes) async {
  final builder = BytesBuilder(copy: false);
  await for (final chunk in stream) {
    if (chunk.length > maxBytes - builder.length) {
      throw const McpException(
        McpIssueCode.tooLarge,
        'MCP HTTP response exceeds its byte limit',
      );
    }
    builder.add(chunk);
  }
  return Uint8List.fromList(builder.takeBytes());
}

Future<void> _drainBounded(Stream<List<int>> stream, int maxBytes) async {
  await _readBounded(stream, maxBytes);
}

void _validateLimits(McpIoLimits limits) {
  if (limits.maxRequestBytes <= 0 ||
      limits.maxResponseBytes <= 0 ||
      limits.maxStderrBytes < 0 ||
      limits.maxInFlight <= 0 ||
      limits.connectionTimeout <= Duration.zero ||
      limits.killGracePeriod <= Duration.zero ||
      limits.closeTimeout <= Duration.zero) {
    throw const McpException(
      McpIssueCode.invalidParams,
      'MCP IO limits must be positive',
    );
  }
}

bool _isRedirect(int statusCode) =>
    statusCode == HttpStatus.movedPermanently ||
    statusCode == HttpStatus.found ||
    statusCode == HttpStatus.seeOther ||
    statusCode == HttpStatus.temporaryRedirect ||
    statusCode == HttpStatus.permanentRedirect;

const McpException _transportFailure = McpException(
  McpIssueCode.transport,
  'MCP stdio process failed',
);
const McpException _malformedIoResponse = McpException(
  McpIssueCode.malformedResponse,
  'MCP transport received an invalid response',
);
