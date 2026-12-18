import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:jingyu_core/agent_model.dart';

import '../features/model_center/android_local_model_controller.dart';
import 'agent_model_online.dart';

enum AndroidPrivateModelFailure {
  invalidInput,
  closed,
  timeout,
  rejected,
  invalidResponse,
  unavailable,
}

/// A safe failure category; never includes the endpoint, credential or body.
class AndroidPrivateModelException implements Exception {
  const AndroidPrivateModelException(this.kind);

  final AndroidPrivateModelFailure kind;

  @override
  String toString() => 'AndroidPrivateModelException(${kind.name})';
}

/// A trusted, already-activated tool projected to an OpenAI-compatible model.
/// The schema is untrusted plugin metadata, never an authorization grant.
final class AgentToolSpec {
  const AgentToolSpec({
    required this.name,
    this.description,
    this.inputSchema = const <String, Object?>{},
  });

  final String name;
  final String? description;
  final Map<String, Object?> inputSchema;
}

/// Executes one tool that was present in the current trusted tool snapshot.
typedef AgentToolInvoker = Future<Object?> Function(
  String name,
  Map<String, Object?> arguments,
);

/// One explicit provider request per call: [reply] waits for the whole
/// completion, [replyStream] yields its deltas as they arrive. Neither uses the
/// host client, host credentials, an ambient proxy, redirects, retries, or
/// fallback models.
///
/// [streamAgentTurn] and [completeAgentTurn] are the single-turn online entry
/// points for the official Agent runtime (no tool loop, no local fallback, no
/// host); [replyAgent]/[replyAgentStream] keep the private chat's bounded tool
/// loop on top of the same single-turn transport.
class AndroidPrivateModelApi {
  AndroidPrivateModelApi({
    this.timeout = const Duration(seconds: 30),
    DeviceLocalChatBackend? localBackend,
  }) : _localBackend = localBackend ?? defaultDeviceLocalBackend();

  static const _maxBytes = 1024 * 1024;
  static const _maxContentUnits = 256 * 1024;
  static const _maxTurns = 64;
  static const _invalidInput = AndroidPrivateModelException(
    AndroidPrivateModelFailure.invalidInput,
  );
  static const _invalidResponse = AndroidPrivateModelException(
    AndroidPrivateModelFailure.invalidResponse,
  );
  static const _closedError = AndroidPrivateModelException(
    AndroidPrivateModelFailure.closed,
  );
  static const _timeoutError = AndroidPrivateModelException(
    AndroidPrivateModelFailure.timeout,
  );
  static const _unavailable = AndroidPrivateModelException(
    AndroidPrivateModelFailure.unavailable,
  );

  final Duration timeout;
  final DeviceLocalChatBackend _localBackend;

  /// The single-turn BYOK transport shared with the official Agent runtime.
  /// The private agent loop below is the only caller that adds a tool loop on
  /// top of it; plain [reply]/[replyStream] keep their text-only transport.
  final AgentModelOnlineAdapter _online = AgentModelOnlineAdapter();
  final _active = <_ProviderCall>{};
  bool _closed = false;
  HttpClient? _client;

  /// One direct client for the whole session: a fresh client per turn would pay
  /// TCP/TLS setup again on every message. Individual calls still abort only
  /// their own request, and [close] tears the shared client down.
  HttpClient _transport() => _client ??= HttpClient()
    ..findProxy = null
    ..autoUncompress = false;

  /// Drops the pooled connection of an aborted call. Closing a finished
  /// request alone does not make a keep-alive peer observe the disconnect, so
  /// a timed-out or cancelled turn resets the transport instead of leaving a
  /// half-read response open. The next turn lazily opens a fresh client.
  void _resetTransport() {
    final client = _client;
    _client = null;
    client?.close(force: true);
  }

  /// Require an exact canonical HTTPS URL, not a base URL to be resolved later.
  /// Encoded path components, dot segments and ambiguous authority syntax are
  /// deliberately not accepted. Invalid input is not attached to the exception.
  /// The rules live in [parseAgentModelEndpoint] so the online adapter and the
  /// private chat share one endpoint contract.
  static Uri parseEndpoint(String value) => parseAgentModelEndpoint(value);

  Future<String> reply({
    required String endpoint,
    required String model,
    required String apiKey,
    required String persona,
    required String text,
    List<({String user, String assistant})> history = const [],
  }) async {
    if (_closed) throw _closedError;
    final Uri uri;
    try {
      uri = parseEndpoint(endpoint);
    } on FormatException {
      throw _invalidInput;
    }
    final localAnswer = await _tryLocal(persona, text, history);
    if (localAnswer != null) return localAnswer;
    final body = _requestBody(
      endpoint: endpoint,
      model: model,
      apiKey: apiKey,
      persona: persona,
      text: text,
      history: history,
      stream: false,
    );

    // dart:io's debug HTTP profiler records headers and bodies. Fail closed
    // when it is enabled rather than changing app-wide profiling state.
    if (HttpClient.enableTimelineLogging) throw _unavailable;

    _ProviderCall? call;
    try {
      final active = _ProviderCall(_transport(), _resetTransport);
      call = active;
      _active.add(active);
      final result = await Future.any<Object>([
        _send(active, uri, apiKey, body),
        active.closed.future,
      ]).timeout(timeout, onTimeout: () => throw _timeoutError);
      if (active.closed.isCompleted) throw _closedError;
      return result as String;
    } on AndroidPrivateModelException {
      rethrow;
    } on Object {
      // Transport/parser errors can include request URLs, headers and bodies.
      throw _unavailable;
    } finally {
      if (call != null) {
        _active.remove(call);
        call.dispose();
      }
    }
  }

  /// Streaming variant of [reply]. Yields answer-text deltas as the provider
  /// produces them, so the first token can be shown before the whole reply is
  /// finished; the returned text is not persisted here, and the caller still
  /// validates the accumulated reply before storing it. A device-local backend
  /// answers in one delta. The same timeout bounds the whole exchange, and a
  /// stream that ends without a provider termination (`[DONE]` or a
  /// `finish_reason`) is rejected instead of accepting a truncated answer.
  Stream<String> replyStream({
    required String endpoint,
    required String model,
    required String apiKey,
    required String persona,
    required String text,
    List<({String user, String assistant})> history = const [],
  }) async* {
    if (_closed) throw _closedError;
    final Uri uri;
    try {
      uri = parseEndpoint(endpoint);
    } on FormatException {
      throw _invalidInput;
    }
    final localAnswer = await _tryLocal(persona, text, history);
    if (localAnswer != null) {
      yield localAnswer;
      return;
    }
    final body = _requestBody(
      endpoint: endpoint,
      model: model,
      apiKey: apiKey,
      persona: persona,
      text: text,
      history: history,
      stream: true,
    );
    // dart:io's debug HTTP profiler records headers and bodies. Fail closed
    // when it is enabled rather than changing app-wide profiling state.
    if (HttpClient.enableTimelineLogging) throw _unavailable;

    final call = _ProviderCall(_transport(), _resetTransport);
    _active.add(call);
    final deadline = Timer(timeout, () => call.abort(_timeoutError));
    try {
      final response = await _open(call, uri, apiKey, body);
      final mediaType = response.headers.contentType?.mimeType.toLowerCase();
      if (mediaType == 'text/event-stream') {
        // await-for (not yield*) keeps transport failures inside this
        // try/onError, so only sanitized failure categories reach the listener.
        await for (final delta in _eventDeltas(call, response, apiKey)) {
          yield delta;
        }
      } else {
        // A server may ignore stream:true and answer with a one-shot body;
        // accept it through the exact same validation as [reply].
        final bytes = await _raced(call, _boundedBody(response));
        call.request = null;
        yield _decodeCompletion(bytes, apiKey);
      }
      if (call.failure != null) throw call.failure!;
    } on AndroidPrivateModelException {
      rethrow;
    } on Object {
      // Transport/parser errors can include request URLs, headers and bodies.
      throw call.failure ?? _unavailable;
    } finally {
      deadline.cancel();
      _active.remove(call);
      call.dispose();
    }
  }

  /// Bounded tool-calling loop for an explicitly enabled Agent session.
  ///
  /// Each model step is one single-turn request through the shared
  /// [AgentModelOnlineAdapter]; this method is the only tool loop, and the
  /// official runtime uses [streamAgentTurn]/[completeAgentTurn] instead. Tool
  /// calls are validated by the core decoder (registered tool, complete JSON
  /// arguments, JSON-schema match) before this loop may invoke one, and
  /// `finish_reason` follows the core termination contract: `stop` and
  /// `tool_calls` are the only complete outcomes, `length`/`content_filter`
  /// never report or execute tool calls, and an unknown/missing finish reason,
  /// a truncated stream or malformed arguments fail the step.
  ///
  /// With no tools (or with the device-local backend selected) this delegates
  /// to the unchanged text-only [reply] path. Any agent failure, invocation
  /// failure, timeout or exhausted step budget falls back to one ordinary
  /// text-only request. Intermediate assistant text is never returned as the
  /// final answer.
  Future<String> replyAgent({
    required String endpoint,
    required String model,
    required String apiKey,
    required String persona,
    required String text,
    List<({String user, String assistant})> history = const [],
    required List<AgentToolSpec> tools,
    required AgentToolInvoker callTool,
    int maxSteps = 4,
    Duration toolTimeout = const Duration(seconds: 10),
  }) async {
    if (tools.isEmpty || _localBackend.isSelected) {
      return reply(
        endpoint: endpoint,
        model: model,
        apiKey: apiKey,
        persona: persona,
        text: text,
        history: history,
      );
    }
    try {
      return await _runAgent(
        endpoint: endpoint,
        model: model,
        apiKey: apiKey,
        persona: persona,
        text: text,
        history: history,
        tools: tools,
        callTool: callTool,
        maxSteps: maxSteps,
        toolTimeout: toolTimeout,
        stream: false,
      );
    } on Object {
      // Tool/provider exceptions may contain credentials or plugin payloads.
      // Never forward them; the established text path owns sanitized failures.
      return reply(
        endpoint: endpoint,
        model: model,
        apiKey: apiKey,
        persona: persona,
        text: text,
        history: history,
      );
    }
  }

  /// Streaming sibling of [replyAgent]. Tool-call deltas are aggregated by the
  /// core [AgentModelSseDecoder] across SSE frames. Agent turns are buffered
  /// until their final answer is known so intermediate text accompanying a tool
  /// call cannot leak into the chat; the validated final answer is emitted as
  /// one delta. With no tools, the existing incremental [replyStream] behavior
  /// is preserved exactly.
  Stream<String> replyAgentStream({
    required String endpoint,
    required String model,
    required String apiKey,
    required String persona,
    required String text,
    List<({String user, String assistant})> history = const [],
    required List<AgentToolSpec> tools,
    required AgentToolInvoker callTool,
    int maxSteps = 4,
    Duration toolTimeout = const Duration(seconds: 10),
  }) async* {
    if (tools.isEmpty || _localBackend.isSelected) {
      await for (final delta in replyStream(
        endpoint: endpoint,
        model: model,
        apiKey: apiKey,
        persona: persona,
        text: text,
        history: history,
      )) {
        yield delta;
      }
      return;
    }
    try {
      final answer = await _runAgent(
        endpoint: endpoint,
        model: model,
        apiKey: apiKey,
        persona: persona,
        text: text,
        history: history,
        tools: tools,
        callTool: callTool,
        maxSteps: maxSteps,
        toolTimeout: toolTimeout,
        stream: true,
      );
      yield answer;
    } on Object {
      await for (final delta in replyStream(
        endpoint: endpoint,
        model: model,
        apiKey: apiKey,
        persona: persona,
        text: text,
        history: history,
      )) {
        yield delta;
      }
    }
  }

  /// Performs one single streaming model turn for the official Agent runtime
  /// and delegates the whole online exchange to [AgentModelOnlineAdapter].
  ///
  /// There is no tool loop here, no local-model fallback, no host client and no
  /// retry: the official runtime owns the loop and sends tool results back as
  /// the next turn's messages. The stream emits text/tool-call deltas and ends
  /// with exactly one terminal [AgentModelEvent]; it never throws. Invalid
  /// input (endpoint, closed adapter, model mismatch) is reported as
  /// [AgentModelFailed] with [AgentModelFailure.invalidInput] or
  /// [AgentModelFailure.unavailable].
  Stream<AgentModelEvent> streamAgentTurn({
    required String endpoint,
    required String model,
    required String apiKey,
    required AgentModelRequest request,
  }) {
    final Uri uri;
    try {
      uri = _agentTurnEndpoint(endpoint, model, request);
    } on AgentModelException catch (error) {
      return Stream<AgentModelEvent>.value(
        AgentModelFailed(error.kind, code: error.code),
      );
    }
    return _online.stream(
      endpoint: uri,
      apiKey: apiKey,
      request: request,
      timeout: timeout,
    );
  }

  /// Performs one single buffered or streamed model turn for the official
  /// Agent runtime; see [streamAgentTurn]. Throws a sanitized
  /// [AgentModelException] on any terminal failure or cancellation.
  Future<AgentModelTurnResult> completeAgentTurn({
    required String endpoint,
    required String model,
    required String apiKey,
    required AgentModelRequest request,
  }) async {
    final Uri uri = _agentTurnEndpoint(endpoint, model, request);
    return _online.complete(
      endpoint: uri,
      apiKey: apiKey,
      request: request,
      timeout: timeout,
    );
  }

  /// Shared pre-flight for the official single-turn methods: the endpoint must
  /// be canonical and the route's selected [model] must match the typed
  /// request. Nothing is looped, retried or redirected.
  Uri _agentTurnEndpoint(
    String endpoint,
    String model,
    AgentModelRequest request,
  ) {
    final Uri uri;
    try {
      uri = parseEndpoint(endpoint);
    } on FormatException {
      throw const AgentModelException(AgentModelFailure.invalidInput);
    }
    if (request.model != model) {
      throw const AgentModelException(
        AgentModelFailure.invalidInput,
        code: 'model_mismatch',
      );
    }
    return uri;
  }

  Future<String> _runAgent({
    required String endpoint,
    required String model,
    required String apiKey,
    required String persona,
    required String text,
    required List<({String user, String assistant})> history,
    required List<AgentToolSpec> tools,
    required AgentToolInvoker callTool,
    required int maxSteps,
    required Duration toolTimeout,
    required bool stream,
  }) async {
    if (_closed) throw _closedError;
    final Uri uri;
    try {
      uri = parseEndpoint(endpoint);
    } on FormatException {
      throw _invalidInput;
    }
    if (maxSteps <= 0 || toolTimeout <= Duration.zero) throw _invalidInput;
    // Reuse the text request validator and byte cap for the caller-controlled
    // persona/history/current input before adding any plugin metadata.
    _requestBody(
      endpoint: endpoint,
      model: model,
      apiKey: apiKey,
      persona: persona,
      text: text,
      history: history,
      stream: stream,
    );
    final modelTools = _agentModelTools(tools, apiKey);
    final messages = <AgentModelMessage>[
      if (persona.trim().isNotEmpty) AgentModelMessage.system(persona),
      for (final turn in history) ...[
        AgentModelMessage.user(turn.user),
        AgentModelMessage.assistant(turn.assistant),
      ],
      AgentModelMessage.user(text),
    ];
    for (var step = 0; step < maxSteps; step++) {
      final AgentModelRequest request;
      try {
        request = AgentModelRequest(
          model: model,
          messages: messages,
          tools: modelTools,
          toolChoice: 'auto',
          stream: stream,
        );
      } on FormatException {
        throw _invalidInput;
      }
      // The single-turn adapter sends exactly one request for this step. When
      // it fails, the turn fails: the fallback to one plain text-only request is
      // owned by replyAgent/replyAgentStream, never by the adapter.
      final result = await _online.complete(
        endpoint: uri,
        apiKey: apiKey,
        request: request,
        timeout: timeout,
      );
      // `length` and `content_filter` are incomplete outcomes: partial text or
      // truncated tool calls must never be reported as a final answer.
      if (!result.isComplete) throw _invalidResponse;
      if (result.toolCalls.isEmpty) return result.text;

      // No later model step means any tool result would be discarded. Stop
      // before invocation so an exhausted budget can never cause side effects.
      if (step + 1 >= maxSteps) break;
      final toolMessages = <AgentModelMessage>[];
      for (final call in result.toolCalls) {
        // Registered-tool membership, complete JSON arguments and JSON-schema
        // validation already happened in the core decoder before this loop.
        final arguments = call.arguments();
        final value = await callTool(call.name, arguments).timeout(toolTimeout);
        final content = _toolResultContent(value, apiKey);
        toolMessages.add(
          AgentModelMessage.tool(toolCallId: call.id, content: content),
        );
      }
      messages.add(
        AgentModelMessage.assistant(result.text, toolCalls: result.toolCalls),
      );
      messages.addAll(toolMessages);
    }
    throw _invalidResponse;
  }

  /// Projects trusted [AgentToolSpec]s to the core [AgentModelTool]s that are
  /// sent to the provider and against which the core decoder validates tool
  /// calls. Invalid or duplicate declarations fail closed before any request.
  List<AgentModelTool> _agentModelTools(
    List<AgentToolSpec> tools,
    String apiKey,
  ) {
    if (tools.length > agentModelMaxTools) throw _invalidInput;
    final result = <AgentModelTool>[];
    final folded = <String>{};
    for (final tool in tools) {
      final name = tool.name;
      if (!agentToolNamePattern.hasMatch(name) ||
          !folded.add(name.toLowerCase()) ||
          (tool.description != null &&
              (tool.description!.length > 4096 ||
                  tool.description!.contains(apiKey)))) {
        throw _invalidInput;
      }
      // Round-trip plugin metadata now, before any provider request. This also
      // detaches mutable plugin-owned maps from the immutable request snapshot.
      final schema = jsonEncode(tool.inputSchema);
      if (utf8.encode(schema).length > 64 * 1024 || schema.contains(apiKey)) {
        throw _invalidInput;
      }
      try {
        result.add(
          AgentModelTool(
            name: name,
            description: tool.description,
            inputSchema: tool.inputSchema,
          ),
        );
      } on FormatException {
        // Malformed or unsupported JSON-schema keywords fail closed.
        throw _invalidInput;
      }
    }
    return result;
  }

  String _toolResultContent(Object? value, String apiKey) {
    final content = value is String ? value : jsonEncode(value);
    if (utf8.encode(content).length > 64 * 1024 || content.contains(apiKey)) {
      throw _invalidResponse;
    }
    return content;
  }

  /// Races a read against this call's cancellation: a stalled provider can
  /// never hold the turn past [timeout] or a route [close].
  Future<T> _raced<T>(_ProviderCall call, Future<T> pending) {
    // Socket errors carry request URLs and bodies: normalize them at the read
    // boundary, before they can reach a stream listener.
    final guarded = pending.then<T>(
      (value) => value,
      onError: (Object error) {
        if (error is AndroidPrivateModelException) throw error;
        throw call.failure ?? _unavailable;
      },
    );
    // A late error on the losing branch must not become an unhandled
    // asynchronous error; the winning branch still reports its own outcome.
    guarded.ignore();
    return Future.any<T>([
      guarded,
      call.closed.future.then((error) => throw error),
    ]);
  }

  List<int> _requestBody({
    required String endpoint,
    required String model,
    required String apiKey,
    required String persona,
    required String text,
    required List<({String user, String assistant})> history,
    required bool stream,
  }) {
    if (apiKey.isEmpty ||
        apiKey.length > 4096 ||
        apiKey.codeUnits.any((unit) => unit < 0x21 || unit > 0x7e) ||
        model.length > 256 ||
        model.trim().isEmpty ||
        model.codeUnits.any((unit) => unit < 0x20 || unit == 0x7f) ||
        endpoint.contains(apiKey) ||
        model.contains(apiKey) ||
        history.length > _maxTurns) {
      throw _invalidInput;
    }

    var remainingContentUnits = _maxContentUnits;
    void checkText(String value, {bool allowEmpty = false}) {
      remainingContentUnits -= value.length;
      if (remainingContentUnits < 0 ||
          (!allowEmpty && value.trim().isEmpty) ||
          value.contains(apiKey)) {
        throw _invalidInput;
      }
    }

    checkText(persona, allowEmpty: true);
    checkText(text);
    for (final turn in history) {
      checkText(turn.user);
      checkText(turn.assistant);
    }
    final body = utf8.encode(
      jsonEncode({
        'model': model,
        'stream': stream,
        'messages': [
          if (persona.trim().isNotEmpty) {'role': 'system', 'content': persona},
          for (final turn in history) ...[
            {'role': 'user', 'content': turn.user},
            {'role': 'assistant', 'content': turn.assistant},
          ],
          {'role': 'user', 'content': text},
        ],
      }),
    );
    if (body.length > _maxBytes) throw _invalidInput;
    return body;
  }

  Future<String?> _tryLocal(
    String persona,
    String text,
    List<({String user, String assistant})> history,
  ) async {
    try {
      final answer = await _localBackend
          .replyIfLocal(persona: persona, text: text, history: history)
          .timeout(timeout);
      if (answer == null) return null;
      if (_closed) throw _closedError;
      if (answer.trim().isEmpty || utf8.encode(answer).length > 8192) {
        throw _invalidResponse;
      }
      return answer;
    } on AndroidPrivateModelException {
      rethrow;
    } on TimeoutException {
      await _cancelLocal();
      throw _timeoutError;
    } on Object {
      // A selected device backend is explicit: never retry privately via HTTPS.
      throw _unavailable;
    }
  }

  Future<void> _cancelLocal() async {
    try {
      await _localBackend.cancelLocalReply();
    } on Object {
      // Cancellation is best-effort; the caller still sees a sanitized timeout.
    }
  }

  Future<String> _send(
    _ProviderCall call,
    Uri endpoint,
    String apiKey,
    List<int> body,
  ) async {
    final response = await _open(call, endpoint, apiKey, body);
    final bytes = await _boundedBody(response);
    // The body is complete: disposing this call no longer needs to abort the
    // request, which keeps the shared connection reusable for the next turn.
    call.request = null;
    return _decodeCompletion(bytes, apiKey);
  }

  Future<HttpClientResponse> _open(
    _ProviderCall call,
    Uri endpoint,
    String apiKey,
    List<int> body,
  ) async {
    final request = await call.client.postUrl(endpoint);
    call.request = request;
    if (call.disposed) {
      request.abort(_closedError);
      // A connection finishing after cancellation must never carry a key.
      throw _closedError;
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
    final response = await request.close();
    if (response.statusCode != HttpStatus.ok) {
      throw const AndroidPrivateModelException(
        AndroidPrivateModelFailure.rejected,
      );
    }
    return response;
  }

  Future<List<int>> _boundedBody(HttpClientResponse response) async {
    final encoding = response.headers.value(HttpHeaders.contentEncodingHeader);
    if ((encoding != null && encoding.toLowerCase() != 'identity') ||
        response.contentLength > _maxBytes) {
      throw _invalidResponse;
    }
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in response) {
      if (bytes.length + chunk.length > _maxBytes) throw _invalidResponse;
      bytes.add(chunk);
    }
    return bytes.takeBytes();
  }

  String _decodeCompletion(List<int> bytes, String apiKey) {
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(bytes));
    } on FormatException {
      throw _invalidResponse;
    }
    final choices = decoded is Map<String, Object?> ? decoded['choices'] : null;
    if (choices is! List<Object?> || choices.isEmpty) throw _invalidResponse;
    final choice = choices.first;
    final message = choice is Map<String, Object?> ? choice['message'] : null;
    if (message is! Map<String, Object?> ||
        (message['role'] != null && message['role'] != 'assistant') ||
        message['function_call'] != null ||
        message['tool_calls'] != null) {
      throw _invalidResponse;
    }
    final content = message['content'];
    if (content is! String ||
        content.trim().isEmpty ||
        content.contains(apiKey)) {
      throw _invalidResponse;
    }
    return content;
  }

  /// Reads `text/event-stream` frames through the same incremental framing as
  /// the single-turn online adapter. Only `data:` payloads carry content;
  /// comments, event names and ids are ignored. A final empty-choices usage
  /// frame is valid, tool calls are not text replies, and an answer that never
  /// terminates or echoes the credential is rejected rather than displayed.
  Stream<String> _eventDeltas(
    _ProviderCall call,
    HttpClientResponse response,
    String apiKey,
  ) async* {
    final encoding = response.headers.value(HttpHeaders.contentEncodingHeader);
    if (encoding != null && encoding.toLowerCase() != 'identity') {
      throw _invalidResponse;
    }
    final decoder = _SseDecoder(apiKey);
    final parser = AgentModelSseFrameParser();
    final chunks = StreamIterator<List<int>>(response);
    try {
      // Frame boundaries are processed inline so each delta is yielded as soon
      // as its frame completes, including frames split across TCP chunks.
      while (await _raced(call, chunks.moveNext())) {
        for (final payload in _framedPayloads(
          () => parser.add(chunks.current),
        )) {
          final delta = decoder.accept(payload);
          if (delta != null) yield delta;
        }
      }
    } finally {
      try {
        await chunks.cancel();
      } on Object {
        // Cancelling a broken response is best-effort; the original outcome
        // (completed answer, timeout or close) is reported by the caller.
      }
    }
    // The response ended normally, so disposing this call keeps the pooled
    // connection instead of resetting the shared transport.
    call.request = null;
    // Tolerate a final frame without a trailing newline, then require a real
    // provider termination; a dropped connection must not look like a reply.
    for (final payload in _framedPayloads(parser.finish)) {
      final delta = decoder.accept(payload);
      if (delta != null) yield delta;
    }
    if (call.failure != null) throw call.failure!;
    decoder.finish();
  }

  /// Aborts local transport and every online call; a provider may already have
  /// processed a POST.
  void close() {
    if (_closed) return;
    _closed = true;
    unawaited(_cancelLocal());
    _online.close();
    for (final call in _active) {
      call.closed.complete(_closedError);
      call.dispose();
    }
    _client?.close(force: true);
  }
}

/// Maps the shared SSE framer's oversize/frame failure to the private chat's
/// sanitized invalid-response category. Invalid UTF-8 stays a [FormatException]
/// so the legacy text stream keeps its established unavailable outcome.
List<String> _framedPayloads(List<String> Function() frames) {
  try {
    return frames();
  } on AgentModelException {
    throw AndroidPrivateModelApi._invalidResponse;
  }
}

class _ProviderCall {
  _ProviderCall(this.client, this.onAbort);

  final HttpClient client;
  final void Function() onAbort;
  final closed = Completer<AndroidPrivateModelException>();
  HttpClientRequest? request;
  AndroidPrivateModelException? failure;
  bool disposed = false;

  void abort(AndroidPrivateModelException error) {
    failure ??= error;
    if (!closed.isCompleted) closed.complete(error);
    final pending = request;
    if (pending != null) {
      pending.abort(error);
      onAbort();
    }
  }

  void dispose() {
    if (disposed) return;
    disposed = true;
    abort(AndroidPrivateModelApi._closedError);
  }
}

/// Incremental OpenAI-compatible SSE payload decoder. It never retains anything
/// beyond the answer text itself, and every failure is the shared sanitized
/// invalid-response category.
class _SseDecoder {
  _SseDecoder(this._apiKey);

  final String _apiKey;
  final _answer = StringBuffer();
  bool _terminated = false;
  bool _finished = false;

  String? accept(String payload) {
    if (_finished) return null;
    if (payload.trim() == '[DONE]') {
      _terminated = true;
      return null;
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(payload);
    } on FormatException {
      throw AndroidPrivateModelApi._invalidResponse;
    }
    final choices = decoded is Map<String, Object?> ? decoded['choices'] : null;
    if (choices is! List<Object?>) {
      throw AndroidPrivateModelApi._invalidResponse;
    }
    if (choices.isEmpty) {
      // Optional usage-only frames carry no choices and no answer text.
      return null;
    }
    final choice = choices.first;
    if (choice is! Map<String, Object?>) {
      throw AndroidPrivateModelApi._invalidResponse;
    }
    final finish = choice['finish_reason'];
    if (finish is String && finish.isNotEmpty) {
      if (finish == 'tool_calls' || finish == 'function_call') {
        throw AndroidPrivateModelApi._invalidResponse;
      }
      _terminated = true;
    }
    final delta = choice['delta'];
    if (delta == null) return null;
    if (delta is! Map<String, Object?> ||
        delta['tool_calls'] != null ||
        delta['function_call'] != null) {
      throw AndroidPrivateModelApi._invalidResponse;
    }
    final content = delta['content'];
    if (content == null) return null;
    if (content is! String) throw AndroidPrivateModelApi._invalidResponse;
    if (content.isEmpty) return null;
    _answer.write(content);
    final text = _answer.toString();
    if (text.length > AndroidPrivateModelApi._maxContentUnits ||
        text.contains(_apiKey)) {
      throw AndroidPrivateModelApi._invalidResponse;
    }
    return content;
  }

  /// Validates the completed answer: every delta was already emitted, so this
  /// only enforces a real provider termination and non-blank text.
  void finish() {
    _finished = true;
    if (!_terminated) throw AndroidPrivateModelApi._invalidResponse;
    if (_answer.toString().trim().isEmpty) {
      throw AndroidPrivateModelApi._invalidResponse;
    }
  }
}
