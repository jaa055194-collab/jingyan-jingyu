import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:jingyu_core/agent_model.dart';

/// Maximum size of one buffered SSE frame/event or one non-streaming response
/// body accepted by the online transport.
const int agentModelOnlineMaxBodyBytes = 1024 * 1024;

/// Canonical endpoint validation shared by the BYOK direct online adapter and
/// the private-chat model API.
///
/// A provider endpoint must be an exact canonical HTTPS URL, not a base URL to
/// be resolved later. Encoded path components, dot segments, queries, fragments,
/// user info and ambiguous authority syntax are deliberately not accepted. The
/// invalid input is never attached to the thrown [FormatException].
Uri parseAgentModelEndpoint(String value) {
  const invalid = FormatException('Invalid private model endpoint');
  const prefix = 'https://';
  if (value.length > 2048 ||
      !value.startsWith(prefix) ||
      value.codeUnits.any((unit) => unit < 0x21 || unit > 0x7e) ||
      value.contains(r'\') ||
      value.contains('%') ||
      value.contains('?') ||
      value.contains('#')) {
    throw invalid;
  }
  final slash = value.indexOf('/', prefix.length);
  if (slash <= prefix.length) throw invalid;
  final authority = value.substring(prefix.length, slash);
  final rawPath = value.substring(slash);
  if (authority.contains('@') ||
      !rawPath.endsWith('/chat/completions') ||
      rawPath
          .split('/')
          .skip(1)
          .any(
            (segment) => segment.isEmpty || segment == '.' || segment == '..',
          )) {
    throw invalid;
  }
  try {
    final uri = Uri.parse(value);
    if (uri.host.isEmpty ||
        uri.port < 1 ||
        uri.port > 65535 ||
        uri.toString() != value) {
      throw invalid;
    }
    return uri;
  } on FormatException {
    throw invalid;
  }
}

/// Incremental Server-Sent-Events framing: raw response bytes in, complete
/// `data:` payloads out.
///
/// Handles arbitrary chunk boundaries (including multi-byte UTF-8 sequences
/// split across reads), LF and CRLF line endings, multi-line `data:` fields,
/// blank-line event boundaries and a final event without a trailing newline.
/// Comment lines and `event:` / `id:` / `retry:` fields are ignored. The
/// pending line and the pending event payload are each bounded by [maxBytes].
///
/// The parser has no knowledge of the payload schema: the online adapter feeds
/// its payloads to the core [AgentModelSseDecoder], while the legacy private
/// text stream feeds them to its text-only decoder.
final class AgentModelSseFrameParser {
  AgentModelSseFrameParser({this.maxBytes = agentModelOnlineMaxBodyBytes});

  final int maxBytes;
  final List<int> _pending = <int>[];
  final List<String> _data = <String>[];
  int _dataBytes = 0;

  /// Consumes one raw byte chunk and returns the payloads of every event it
  /// completed, in arrival order.
  ///
  /// Throws [AgentModelException] (`invalidResponse`) when the pending line or
  /// event exceeds [maxBytes], and [FormatException] on invalid UTF-8.
  List<String> add(List<int> chunk) {
    final payloads = <String>[];
    var start = 0;
    for (var i = 0; i < chunk.length; i++) {
      if (chunk[i] != 0x0a) continue;
      _pending.addAll(chunk.getRange(start, i));
      start = i + 1;
      _consumeLine(payloads);
    }
    if (start < chunk.length) {
      _pending.addAll(chunk.getRange(start, chunk.length));
      if (_pending.length > maxBytes) throw _oversizeFrame();
    }
    return payloads;
  }

  /// Flushes a final line/event that was not terminated by a newline.
  List<String> finish() {
    final payloads = <String>[];
    if (_pending.isNotEmpty) {
      _consumeLine(payloads);
    }
    _dispatch(payloads);
    return payloads;
  }

  void _consumeLine(List<String> payloads) {
    var end = _pending.length;
    if (end > 0 && _pending[end - 1] == 0x0d) end--;
    final lineBytes = _pending.sublist(0, end);
    _pending.clear();
    if (lineBytes.isEmpty) {
      _dispatch(payloads);
      return;
    }
    if (lineBytes[0] == 0x3a) return; // ':' comment line.
    final line = utf8.decode(lineBytes);
    if (!line.startsWith('data:')) return; // event:/id:/retry:/unknown fields.
    var data = line.substring(5);
    if (data.startsWith(' ')) data = data.substring(1);
    _data.add(data);
    _dataBytes += utf8.encode(data).length;
    if (_dataBytes > maxBytes) throw _oversizeFrame();
  }

  void _dispatch(List<String> payloads) {
    if (_data.isEmpty) return;
    final payload = _data.join('\n');
    _data.clear();
    _dataBytes = 0;
    payloads.add(payload);
  }
}

Never _oversizeFrame() =>
    throw const AgentModelException(AgentModelFailure.invalidResponse);

/// One BYOK direct single-turn online adapter for the unified Agent model
/// protocol.
///
/// Every call performs exactly one `POST` to the caller-supplied canonical
/// endpoint: streaming calls force `stream: true`, buffered calls send
/// `stream: false`. There is no host client, gateway, ambient proxy, redirect,
/// retry, fallback provider or tool loop here; the official Agent runtime owns
/// the loop and feeds back tool results as the next turn's messages.
///
/// All credentials stay in memory for the lifetime of one call. Events, thrown
/// [AgentModelException]s and `toString()` never contain the endpoint, the API
/// key, prompts, tool arguments or provider bodies. Every failure is emitted as
/// exactly one terminal event and the stream never throws:
///
/// * [AgentModelFailed] with a sanitized [AgentModelFailure] (and optional
///   short `code`), or
/// * [AgentModelCancelled] when the adapter is closed while a call is active.
///
/// Cancelling the returned subscription aborts the in-flight request/response
/// and resets the transport without emitting a terminal event; a timeout aborts
/// and resets the transport, then emits [AgentModelFailed] with
/// [AgentModelFailure.timeout].
final class AgentModelOnlineAdapter {
  AgentModelOnlineAdapter({this.timeout = const Duration(seconds: 30)});

  static const int _maxBodyBytes = agentModelOnlineMaxBodyBytes;
  static const AgentModelException _invalidInput = AgentModelException(
    AgentModelFailure.invalidInput,
  );

  /// Default deadline covering connect, response headers and the whole body.
  final Duration timeout;

  final Set<_OnlineCall> _active = <_OnlineCall>{};
  HttpClient? _client;
  bool _closed = false;

  /// One direct client for the whole adapter lifetime so consecutive turns can
  /// reuse the pooled connection. Individual calls abort only their own
  /// request; an abort resets the transport (see [_resetTransport]).
  HttpClient _transport() => _client ??= HttpClient()
    ..findProxy = null
    ..autoUncompress = false;

  /// Drops the pooled connection after an aborted call. Closing a finished
  /// request alone does not make a keep-alive peer observe the disconnect, so
  /// a timed-out, cancelled or closed turn resets the transport instead of
  /// leaving a half-read response open. The next turn lazily opens a fresh
  /// client.
  void _resetTransport() {
    final client = _client;
    _client = null;
    client?.close(force: true);
  }

  /// Performs exactly one streaming turn (`stream: true`) and emits the model
  /// events as they arrive, ending with exactly one terminal event.
  ///
  /// A `text/event-stream` response is decoded incrementally by the core
  /// [AgentModelSseDecoder]. A non-SSE response (a provider that ignored
  /// `stream: true`) is read as one bounded body and decoded with
  /// [decodeAgentModelTurn]. Both paths emit [AgentModelCompleted] only after
  /// the core decoder accepted the complete turn.
  Stream<AgentModelEvent> stream({
    required Uri endpoint,
    required String apiKey,
    required AgentModelRequest request,
    Duration? timeout,
  }) => _events(
    endpoint: endpoint,
    apiKey: apiKey,
    request: request,
    timeout: timeout,
    forceStream: true,
  );

  /// Performs one single turn and returns its structured result.
  ///
  /// When [AgentModelRequest.stream] is true the streaming path is consumed and
  /// its terminal [AgentModelCompleted] result returned. Otherwise one
  /// `stream: false` POST is decoded with [decodeAgentModelTurn]. Any terminal
  /// failure or cancellation is rethrown as a sanitized [AgentModelException].
  Future<AgentModelTurnResult> complete({
    required Uri endpoint,
    required String apiKey,
    required AgentModelRequest request,
    Duration? timeout,
  }) async {
    final events = await _events(
      endpoint: endpoint,
      apiKey: apiKey,
      request: request,
      timeout: timeout,
      forceStream: request.stream,
    ).toList();
    for (final event in events) {
      switch (event) {
        case AgentModelCompleted(:final result):
          return result;
        case AgentModelFailed(:final failure, :final code):
          throw AgentModelException(failure, code: code);
        case AgentModelCancelled():
          throw const AgentModelException(AgentModelFailure.cancelled);
        default:
          break;
      }
    }
    // Defensive: the transport always ends with exactly one terminal event.
    throw const AgentModelException(AgentModelFailure.invalidResponse);
  }

  /// Aborts every active call (each emits exactly one [AgentModelCancelled])
  /// and closes the shared HTTP client. Later calls fail with
  /// [AgentModelFailure.unavailable].
  void close() {
    if (_closed) return;
    _closed = true;
    for (final call in _active.toList(growable: false)) {
      call.abort(_AbortReason.closed);
    }
    _client?.close(force: true);
    _client = null;
  }

  Stream<AgentModelEvent> _events({
    required Uri endpoint,
    required String apiKey,
    required AgentModelRequest request,
    required Duration? timeout,
    required bool forceStream,
  }) {
    late final StreamController<AgentModelEvent> controller;
    _OnlineCall? active;
    controller = StreamController<AgentModelEvent>(
      onListen: () {
        // The synchronous prologue of [_run] validates the input and registers
        // the active call before its first await, so [_active] is populated
        // before `listen` returns.
        unawaited(
          _run(
            controller: controller,
            endpoint: endpoint,
            apiKey: apiKey,
            request: request,
            timeout: timeout ?? this.timeout,
            forceStream: forceStream,
            onCall: (call) => active = call,
          ),
        );
      },
      onCancel: () {
        active?.abort(_AbortReason.cancelled);
      },
    );
    return controller.stream;
  }

  Future<void> _run({
    required StreamController<AgentModelEvent> controller,
    required Uri endpoint,
    required String apiKey,
    required AgentModelRequest request,
    required Duration timeout,
    required bool forceStream,
    required void Function(_OnlineCall call) onCall,
  }) async {
    var terminal = false;
    var abandoned = false;
    _OnlineCall? call;
    Timer? deadline;

    void emit(AgentModelEvent event) {
      if (abandoned || controller.isClosed) return;
      try {
        controller.add(event);
      } on StateError {
        // The listener cancelled concurrently; nothing can be delivered.
        abandoned = true;
      }
    }

    void terminate(AgentModelEvent event) {
      if (terminal) return;
      terminal = true;
      call?.markFinished();
      emit(event);
      if (!controller.isClosed) unawaited(controller.close());
    }

    void abandon() {
      if (terminal) return;
      terminal = true;
      abandoned = true;
      call?.markFinished();
      if (!controller.isClosed) unawaited(controller.close());
    }

    try {
      if (_closed) {
        terminate(
          const AgentModelFailed(AgentModelFailure.unavailable, code: 'closed'),
        );
        return;
      }
      _validateInputs(endpoint, apiKey, request);
      // dart:io's debug HTTP profiler records headers and bodies. Fail closed
      // when it is enabled rather than changing app-wide profiling state.
      if (HttpClient.enableTimelineLogging) {
        terminate(const AgentModelFailed(AgentModelFailure.unavailable));
        return;
      }
      // Encodes the wire body and enforces the request size cap; a request that
      // cannot be encoded fails closed before any connection is opened.
      final body = encodeAgentModelRequestJson(request, stream: forceStream);
      final active = _OnlineCall(_transport(), _resetTransport);
      call = active;
      onCall(active);
      _active.add(active);
      // One deadline covers connect, headers and the whole body.
      deadline = Timer(timeout, () => active.abort(_AbortReason.timeout));
      await _exchange(
        call: active,
        endpoint: endpoint,
        apiKey: apiKey,
        request: request,
        body: body,
        forceStream: forceStream,
        emit: emit,
        terminate: terminate,
      );
    } on Object catch (error) {
      final reason = call?.abortReason;
      if (reason != null) {
        switch (reason) {
          case _AbortReason.timeout:
            terminate(const AgentModelFailed(AgentModelFailure.timeout));
          case _AbortReason.closed:
            terminate(const AgentModelCancelled());
          case _AbortReason.cancelled:
            abandon();
        }
      } else if (error is AgentModelException) {
        terminate(AgentModelFailed(error.kind, code: error.code));
      } else if (error is FormatException) {
        // Invalid UTF-8 in a response body/frame.
        terminate(const AgentModelFailed(AgentModelFailure.invalidResponse));
      } else {
        // Transport/parser errors can include request URLs, headers and bodies:
        // normalize them to a sanitized category before they leave the adapter.
        terminate(const AgentModelFailed(AgentModelFailure.unavailable));
      }
    } finally {
      deadline?.cancel();
      if (call != null) {
        _active.remove(call);
        call.dispose();
      }
    }
  }

  Future<void> _exchange({
    required _OnlineCall call,
    required Uri endpoint,
    required String apiKey,
    required AgentModelRequest request,
    required List<int> body,
    required bool forceStream,
    required void Function(AgentModelEvent event) emit,
    required void Function(AgentModelEvent event) terminate,
  }) async {
    final response = await _open(call, endpoint, apiKey, body);
    final encoding = response.headers.value(HttpHeaders.contentEncodingHeader);
    if (encoding != null && encoding.toLowerCase() != 'identity') {
      throw const AgentModelException(AgentModelFailure.invalidResponse);
    }
    if (forceStream &&
        response.headers.contentType?.mimeType.toLowerCase() ==
            'text/event-stream') {
      final result = await _readEventStream(
        call: call,
        response: response,
        apiKey: apiKey,
        request: request,
        emit: emit,
      );
      if (call.isAborted) throw const _OnlineAborted();
      terminate(AgentModelCompleted(result));
      return;
    }
    // A server may ignore stream:true and answer with a one-shot body; accept
    // it through the exact same core validation as [complete].
    final bytes = await _raced(call, _boundedBody(response));
    // The body is complete: the pooled connection can be reused.
    call.request = null;
    final result = decodeAgentModelTurn(
      bytes,
      tools: request.tools,
      protectedSecret: apiKey,
    );
    if (call.isAborted) throw const _OnlineAborted();
    terminate(AgentModelCompleted(result));
  }

  Future<HttpClientResponse> _open(
    _OnlineCall call,
    Uri endpoint,
    String apiKey,
    List<int> body,
  ) async {
    final request = await _raced(call, call.client.postUrl(endpoint));
    call.request = request;
    if (call.isAborted) {
      _abortRequest(request);
      throw const _OnlineAborted();
    }
    request
      ..followRedirects = false
      ..maxRedirects = 0
      ..persistentConnection = true
      ..contentLength = body.length;
    request.headers
      ..contentType = ContentType.json
      ..set(HttpHeaders.acceptHeader, 'application/json, text/event-stream')
      ..set(HttpHeaders.acceptEncodingHeader, 'identity')
      ..set(HttpHeaders.authorizationHeader, 'Bearer $apiKey');
    request.add(body);
    final response = await _raced(call, request.close());
    if (response.statusCode != HttpStatus.ok) {
      throw const AgentModelException(AgentModelFailure.rejected);
    }
    return response;
  }

  Future<List<int>> _boundedBody(HttpClientResponse response) async {
    if (response.contentLength > _maxBodyBytes) {
      throw const AgentModelException(AgentModelFailure.invalidResponse);
    }
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in response) {
      if (bytes.length + chunk.length > _maxBodyBytes) {
        throw const AgentModelException(AgentModelFailure.invalidResponse);
      }
      bytes.add(chunk);
    }
    return bytes.takeBytes();
  }

  Future<AgentModelTurnResult> _readEventStream({
    required _OnlineCall call,
    required HttpClientResponse response,
    required String apiKey,
    required AgentModelRequest request,
    required void Function(AgentModelEvent event) emit,
  }) async {
    final decoder = AgentModelSseDecoder(
      tools: request.tools,
      protectedSecret: apiKey,
    );
    final parser = AgentModelSseFrameParser();
    final chunks = StreamIterator<List<int>>(response);
    try {
      while (await _raced(call, chunks.moveNext())) {
        for (final payload in parser.add(chunks.current)) {
          for (final event in decoder.accept(payload)) {
            emit(event);
          }
        }
      }
      // A final event that was not followed by a blank line still counts.
      for (final payload in parser.finish()) {
        for (final event in decoder.accept(payload)) {
          emit(event);
        }
      }
    } finally {
      try {
        await chunks.cancel();
      } on Object {
        // The sanitized outcome is decided by the caller; cancelling a broken
        // response is best-effort.
      }
    }
    // The body ended normally: keep the pooled connection for the next turn.
    call.request = null;
    if (call.isAborted) throw const _OnlineAborted();
    // `[DONE]` is only transport framing; [AgentModelSseDecoder.finish] still
    // requires a valid finish reason and complete, registered, schema-valid
    // tool calls.
    return decoder.finish();
  }

  /// Races a transport read against this call's abort: a stalled provider can
  /// never hold a turn past the deadline, a listener cancellation or [close].
  Future<T> _raced<T>(_OnlineCall call, Future<T> pending) {
    if (call.isAborted) return Future<T>.error(const _OnlineAborted());
    final guarded = pending.then<T>(
      (value) => value,
      onError: (Object error, StackTrace stack) {
        if (error is _OnlineAborted ||
            error is _AbortSignal ||
            call.isAborted) {
          throw const _OnlineAborted();
        }
        if (error is AgentModelException) throw error;
        // Socket errors carry request URLs and bodies: normalize them at the
        // read boundary, before they can reach a stream listener.
        throw const AgentModelException(AgentModelFailure.unavailable);
      },
    );
    // A late error on the losing branch must not become an unhandled
    // asynchronous error; the winning branch reports its own outcome.
    guarded.ignore();
    return Future.any<T>([
      guarded,
      call.aborted.then<T>((_) => throw const _OnlineAborted()),
    ]);
  }

  /// Validates the caller-controlled inputs before any connection is opened.
  /// The endpoint must already be canonical and no prompt, tool declaration or
  /// route field may echo the credential.
  void _validateInputs(Uri endpoint, String apiKey, AgentModelRequest request) {
    final endpointText = endpoint.toString();
    try {
      parseAgentModelEndpoint(endpointText);
    } on FormatException {
      throw _invalidInput;
    }
    if (apiKey.isEmpty ||
        apiKey.length > 4096 ||
        apiKey.codeUnits.any((unit) => unit < 0x21 || unit > 0x7e)) {
      throw _invalidInput;
    }
    bool echoes(String value) => value.contains(apiKey);
    if (echoes(endpointText) || echoes(request.model)) throw _invalidInput;
    for (final message in request.messages) {
      if (echoes(message.content)) throw _invalidInput;
      final toolCallId = message.toolCallId;
      if (toolCallId != null && echoes(toolCallId)) throw _invalidInput;
      final name = message.name;
      if (name != null && echoes(name)) throw _invalidInput;
      for (final call in message.toolCalls) {
        if (echoes(call.id) ||
            echoes(call.name) ||
            echoes(call.argumentsJson)) {
          throw _invalidInput;
        }
      }
    }
    for (final tool in request.tools) {
      if (echoes(tool.name)) throw _invalidInput;
      final description = tool.description;
      if (description != null && echoes(description)) throw _invalidInput;
      if (echoes(jsonEncode(tool.inputSchema))) throw _invalidInput;
    }
  }
}

enum _AbortReason { timeout, cancelled, closed }

final class _AbortSignal implements Exception {
  const _AbortSignal(this.reason);

  final _AbortReason reason;
}

final class _OnlineAborted implements Exception {
  const _OnlineAborted();
}

/// One in-flight online call. It owns the abort state that turns a transport
/// error after abort into the caller's timeout/cancel/close outcome, and the
/// reset of the shared transport.
final class _OnlineCall {
  _OnlineCall(this.client, this.onAbort);

  final HttpClient client;
  final void Function() onAbort;
  final Completer<_AbortReason> _aborted = Completer<_AbortReason>();
  HttpClientRequest? request;
  _AbortReason? abortReason;
  bool _finished = false;
  bool _disposed = false;

  bool get isAborted => abortReason != null;

  Future<_AbortReason> get aborted => _aborted.future;

  /// The run reached a terminal outcome; later listener cancels are no-ops.
  void markFinished() {
    _finished = true;
  }

  void abort(_AbortReason reason) {
    if (_finished || _disposed || abortReason != null) return;
    abortReason = reason;
    final pending = request;
    if (pending != null) _abortRequest(pending, _AbortSignal(reason));
    onAbort();
    if (!_aborted.isCompleted) _aborted.complete(reason);
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    final pending = request;
    request = null;
    if (pending != null && abortReason == null) {
      // The response was not fully consumed (rejected status or a protocol
      // failure): tear the exchange down instead of leaving it unread.
      _abortRequest(pending);
    }
  }
}

void _abortRequest(HttpClientRequest request, [Object? error]) {
  try {
    request.abort(error);
  } on Object {
    // The request may already be closed; the transport reset is the
    // authoritative teardown.
  }
}
