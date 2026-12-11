import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../features/model_center/android_local_model_controller.dart';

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
  static Uri parseEndpoint(String value) {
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
  /// With no tools this delegates to the unchanged text-only [reply] path. Any
  /// malformed tool response, invocation failure, timeout or exhausted step
  /// budget falls back to one ordinary text-only request. Intermediate assistant
  /// text is never returned as the final answer.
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

  /// Streaming sibling of [replyAgent]. Tool-call deltas are aggregated across
  /// SSE frames. Agent turns are buffered until their final answer is known so
  /// intermediate text accompanying a tool call cannot leak into the chat; the
  /// validated final answer is emitted as one delta. With no tools, the existing
  /// incremental [replyStream] behavior is preserved exactly.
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
    final initial = jsonDecode(
      utf8.decode(
        _requestBody(
          endpoint: endpoint,
          model: model,
          apiKey: apiKey,
          persona: persona,
          text: text,
          history: history,
          stream: stream,
        ),
      ),
    ) as Map<String, dynamic>;
    final messages = <Map<String, Object?>>[
      for (final message in initial['messages'] as List)
        (message as Map).cast<String, Object?>(),
    ];
    final toolMap = _validatedTools(tools, apiKey);
    for (var step = 0; step < maxSteps; step++) {
      final body = _agentRequestBody(
        model: model,
        messages: messages,
        tools: tools,
        stream: stream,
        apiKey: apiKey,
      );
      final completion = stream
          ? await _agentStreamRound(uri, apiKey, body)
          : await _agentBufferedRound(uri, apiKey, body);
      if (completion.calls.isEmpty) {
        if (completion.text.trim().isEmpty ||
            completion.text.contains(apiKey)) {
          throw _invalidResponse;
        }
        return completion.text;
      }

      // No later model step means any tool result would be discarded. Stop
      // before invocation so an exhausted budget can never cause side effects.
      if (step + 1 >= maxSteps) break;
      final toolMessages = <Map<String, Object?>>[];
      for (final call in completion.calls) {
        final tool = toolMap[call.name];
        if (tool == null) throw _invalidResponse;
        final arguments = call.arguments();
        _validateToolArguments(tool.inputSchema, arguments);
        final value = await callTool(call.name, arguments).timeout(toolTimeout);
        final content = _toolResultContent(value, apiKey);
        toolMessages.add(<String, Object?>{
          'role': 'tool',
          'tool_call_id': call.id,
          'content': content,
        });
      }
      messages.add(completion.assistantMessage());
      messages.addAll(toolMessages);
    }
    throw _invalidResponse;
  }

  Map<String, AgentToolSpec> _validatedTools(
    List<AgentToolSpec> tools,
    String apiKey,
  ) {
    if (tools.length > 32) throw _invalidInput;
    final result = <String, AgentToolSpec>{};
    final folded = <String>{};
    for (final tool in tools) {
      final name = tool.name;
      if (!RegExp(r'^[A-Za-z0-9_.-]{1,128}$').hasMatch(name) ||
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
      _validateToolSchema(tool.inputSchema, 0);
      result[name] = tool;
    }
    return result;
  }

  List<int> _agentRequestBody({
    required String model,
    required List<Map<String, Object?>> messages,
    required List<AgentToolSpec> tools,
    required bool stream,
    required String apiKey,
  }) {
    final body = utf8.encode(
      jsonEncode(<String, Object?>{
        'model': model,
        'stream': stream,
        'messages': messages,
        'tools': <Object?>[
          for (final tool in tools)
            <String, Object?>{
              'type': 'function',
              'function': <String, Object?>{
                'name': tool.name,
                if (tool.description != null) 'description': tool.description,
                'parameters': tool.inputSchema,
              },
            },
        ],
        'tool_choice': 'auto',
      }),
    );
    if (body.length > _maxBytes) throw _invalidInput;
    return body;
  }

  String _toolResultContent(Object? value, String apiKey) {
    final content = value is String ? value : jsonEncode(value);
    if (utf8.encode(content).length > 64 * 1024 || content.contains(apiKey)) {
      throw _invalidResponse;
    }
    return content;
  }

  Future<_AgentCompletion> _agentBufferedRound(
    Uri uri,
    String apiKey,
    List<int> body,
  ) async {
    if (HttpClient.enableTimelineLogging) throw _unavailable;
    _ProviderCall? call;
    try {
      final active = _ProviderCall(_transport(), _resetTransport);
      call = active;
      _active.add(active);
      final result = await Future.any<Object>([
        _sendAgent(active, uri, apiKey, body),
        active.closed.future,
      ]).timeout(timeout, onTimeout: () => throw _timeoutError);
      if (active.closed.isCompleted) throw _closedError;
      return result as _AgentCompletion;
    } on AndroidPrivateModelException {
      rethrow;
    } on Object {
      throw _unavailable;
    } finally {
      if (call != null) {
        _active.remove(call);
        call.dispose();
      }
    }
  }

  Future<_AgentCompletion> _sendAgent(
    _ProviderCall call,
    Uri endpoint,
    String apiKey,
    List<int> body,
  ) async {
    final response = await _open(call, endpoint, apiKey, body);
    final bytes = await _boundedBody(response);
    call.request = null;
    return _decodeAgentCompletion(bytes, apiKey);
  }

  Future<_AgentCompletion> _agentStreamRound(
    Uri uri,
    String apiKey,
    List<int> body,
  ) async {
    if (HttpClient.enableTimelineLogging) throw _unavailable;
    final call = _ProviderCall(_transport(), _resetTransport);
    _active.add(call);
    final deadline = Timer(timeout, () => call.abort(_timeoutError));
    try {
      final response = await _open(call, uri, apiKey, body);
      final mediaType = response.headers.contentType?.mimeType.toLowerCase();
      final completion = mediaType == 'text/event-stream'
          ? await _readAgentEventStream(call, response, apiKey)
          : await _raced(
              call,
              _boundedBody(response),
            ).then((bytes) => _decodeAgentCompletion(bytes, apiKey));
      call.request = null;
      if (call.failure != null) throw call.failure!;
      return completion;
    } on AndroidPrivateModelException {
      rethrow;
    } on Object {
      throw call.failure ?? _unavailable;
    } finally {
      deadline.cancel();
      _active.remove(call);
      call.dispose();
    }
  }

  Future<_AgentCompletion> _readAgentEventStream(
    _ProviderCall call,
    HttpClientResponse response,
    String apiKey,
  ) async {
    final encoding = response.headers.value(HttpHeaders.contentEncodingHeader);
    if (encoding != null && encoding.toLowerCase() != 'identity') {
      throw _invalidResponse;
    }
    final decoder = _AgentSseDecoder(apiKey);
    var pending = '';
    final dataLines = <String>[];
    final chunks = StreamIterator<String>(utf8.decoder.bind(response));
    void dispatch() {
      if (dataLines.isEmpty) return;
      final payload = dataLines.join('\n');
      dataLines.clear();
      decoder.accept(payload);
    }

    try {
      while (await _raced(call, chunks.moveNext())) {
        pending += chunks.current;
        var newline = pending.indexOf('\n');
        while (newline >= 0) {
          var value = pending.substring(0, newline);
          pending = pending.substring(newline + 1);
          if (value.endsWith('\r')) {
            value = value.substring(0, value.length - 1);
          }
          if (value.isEmpty) {
            dispatch();
          } else if (!value.startsWith(':') && value.startsWith('data:')) {
            var data = value.substring(5);
            if (data.startsWith(' ')) data = data.substring(1);
            dataLines.add(data);
          }
          newline = pending.indexOf('\n');
        }
        if (pending.length > _maxBytes) throw _invalidResponse;
      }
    } finally {
      try {
        await chunks.cancel();
      } on Object {
        // Preserve the sanitized completion/timeout outcome.
      }
    }
    call.request = null;
    if (pending.isNotEmpty && !pending.startsWith(':')) {
      if (pending.startsWith('data:')) {
        var data = pending.substring(5);
        if (data.startsWith(' ')) data = data.substring(1);
        dataLines.add(data);
      }
    }
    dispatch();
    if (call.failure != null) throw call.failure!;
    return decoder.finish();
  }

  _AgentCompletion _decodeAgentCompletion(List<int> bytes, String apiKey) {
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
        message['function_call'] != null) {
      throw _invalidResponse;
    }
    final rawContent = message['content'];
    if (rawContent != null && rawContent is! String) throw _invalidResponse;
    final content = rawContent as String? ?? '';
    if (content.length > _maxContentUnits || content.contains(apiKey)) {
      throw _invalidResponse;
    }
    final rawCalls = message['tool_calls'];
    if (rawCalls == null) {
      if (content.trim().isEmpty) throw _invalidResponse;
      return _AgentCompletion(text: content, calls: const []);
    }
    if (rawCalls is! List<Object?> ||
        rawCalls.isEmpty ||
        rawCalls.length > 16) {
      throw _invalidResponse;
    }
    final calls = <_AgentToolCall>[];
    final ids = <String>{};
    for (final raw in rawCalls) {
      final call = _parseAgentToolCall(raw);
      if (!ids.add(call.id)) throw _invalidResponse;
      calls.add(call);
    }
    return _AgentCompletion(text: content, calls: calls);
  }

  _AgentToolCall _parseAgentToolCall(Object? raw) {
    if (raw is! Map<String, Object?> || raw['type'] != 'function') {
      throw _invalidResponse;
    }
    final id = raw['id'];
    final function = raw['function'];
    if (id is! String ||
        id.isEmpty ||
        id.length > 256 ||
        function is! Map<String, Object?>) {
      throw _invalidResponse;
    }
    final name = function['name'];
    final arguments = function['arguments'];
    if (name is! String ||
        name.isEmpty ||
        name.length > 128 ||
        arguments is! String ||
        utf8.encode(arguments).length > 64 * 1024) {
      throw _invalidResponse;
    }
    return _AgentToolCall(id: id, name: name, argumentsJson: arguments);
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

  /// Reads `text/event-stream` frames. Only `data:` payloads carry content;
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
    var pending = '';
    final dataLines = <String>[];
    final chunks = StreamIterator<String>(utf8.decoder.bind(response));

    String? dispatch() {
      if (dataLines.isEmpty) return null;
      final payload = dataLines.join('\n');
      dataLines.clear();
      return decoder.accept(payload);
    }

    try {
      // Blank-line boundaries are processed inline so each delta is yielded as
      // soon as its frame completes, including frames split across TCP chunks.
      while (await _raced(call, chunks.moveNext())) {
        pending += chunks.current;
        var newline = pending.indexOf('\n');
        while (newline >= 0) {
          var value = pending.substring(0, newline);
          pending = pending.substring(newline + 1);
          if (value.endsWith('\r')) {
            value = value.substring(0, value.length - 1);
          }
          if (value.isEmpty) {
            final delta = dispatch();
            if (delta != null) yield delta;
          } else if (!value.startsWith(':')) {
            if (value.startsWith('data:')) {
              var data = value.substring(5);
              if (data.startsWith(' ')) data = data.substring(1);
              dataLines.add(data);
            }
            // event:/id:/retry: and unknown fields carry no answer text.
          }
          newline = pending.indexOf('\n');
        }
        if (pending.length > _maxBytes) throw _invalidResponse;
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
    if (pending.isNotEmpty && !pending.startsWith(':')) {
      if (pending.startsWith('data:')) {
        var data = pending.substring(5);
        if (data.startsWith(' ')) data = data.substring(1);
        dataLines.add(data);
      }
    }
    final last = dispatch();
    if (last != null) yield last;
    if (call.failure != null) throw call.failure!;
    decoder.finish();
  }

  /// Aborts local transport; a provider may already have processed a POST.
  void close() {
    if (_closed) return;
    _closed = true;
    unawaited(_cancelLocal());
    for (final call in _active) {
      call.closed.complete(_closedError);
      call.dispose();
    }
    _client?.close(force: true);
  }
}

const _supportedSchemaKeys = <String>{
  'type',
  'properties',
  'required',
  'additionalProperties',
  'items',
  'description',
  'title',
};
const _supportedSchemaTypes = <String>{
  'object',
  'array',
  'string',
  'number',
  'integer',
  'boolean',
  'null',
};

Never _invalidSchema() => throw AndroidPrivateModelApi._invalidResponse;

/// Validates only a deliberately small, deterministic JSON Schema subset.
/// Unknown validation keywords are rejected rather than silently ignored.
void _validateToolSchema(Map<String, Object?> schema, int depth) {
  if (depth > 16) _invalidSchema();
  for (final key in schema.keys) {
    if (!_supportedSchemaKeys.contains(key)) _invalidSchema();
  }
  final type = schema['type'];
  if (type != null &&
      (type is! String || !_supportedSchemaTypes.contains(type))) {
    _invalidSchema();
  }
  for (final key in const ['description', 'title']) {
    final value = schema[key];
    if (value != null && (value is! String || value.length > 4096)) {
      _invalidSchema();
    }
  }
  final properties = schema['properties'];
  final required = schema['required'];
  final additional = schema['additionalProperties'];
  final items = schema['items'];
  if (properties != null) {
    if (type != null && type != 'object') _invalidSchema();
    if (properties is! Map<String, Object?>) _invalidSchema();
    if (properties.length > 128) _invalidSchema();
    for (final entry in properties.entries) {
      if (entry.key.isEmpty || entry.key.length > 256) _invalidSchema();
      final child = entry.value;
      if (child is! Map<String, Object?>) _invalidSchema();
      _validateToolSchema(child, depth + 1);
    }
  }
  if (required != null) {
    if (type != null && type != 'object') _invalidSchema();
    if (required is! List<Object?> || required.length > 128) _invalidSchema();
    final names = <String>{};
    for (final name in required) {
      if (name is! String || !names.add(name)) _invalidSchema();
      if (properties is Map<String, Object?> && !properties.containsKey(name)) {
        _invalidSchema();
      }
    }
  }
  if (additional != null) {
    if ((type != null && type != 'object') || additional is! bool) {
      _invalidSchema();
    }
  }
  if (items != null) {
    if (type != 'array' || items is! Map<String, Object?>) _invalidSchema();
    _validateToolSchema(items, depth + 1);
  }
}

void _validateToolArguments(
  Map<String, Object?> schema,
  Map<String, Object?> arguments,
) {
  _validateSchemaValue(schema, arguments, 0);
}

void _validateSchemaValue(
  Map<String, Object?> schema,
  Object? value,
  int depth,
) {
  if (depth > 16) _invalidSchema();
  final type = schema['type'] as String?;
  if (type == null) {
    // An empty schema accepts any JSON value. A schema with object keywords but
    // no explicit type still receives deterministic object validation below.
    if (!schema.keys.any(
      const ['properties', 'required', 'additionalProperties'].contains,
    )) {
      return;
    }
  }
  final effectiveType = type ?? 'object';
  switch (effectiveType) {
    case 'object':
      if (value is! Map<String, Object?>) _invalidSchema();
      final properties =
          schema['properties'] as Map<String, Object?>? ??
          const <String, Object?>{};
      final required = schema['required'] as List<Object?>? ?? const [];
      for (final name in required) {
        if (!value.containsKey(name)) _invalidSchema();
      }
      for (final entry in value.entries) {
        final property = properties[entry.key];
        if (property != null) {
          _validateSchemaValue(
            property as Map<String, Object?>,
            entry.value,
            depth + 1,
          );
        } else if (schema['additionalProperties'] == false) {
          _invalidSchema();
        }
      }
    case 'array':
      if (value is! List<Object?>) _invalidSchema();
      final items = schema['items'] as Map<String, Object?>?;
      if (items != null) {
        for (final item in value) {
          _validateSchemaValue(items, item, depth + 1);
        }
      }
    case 'string':
      if (value is! String) _invalidSchema();
    case 'number':
      if (value is! num || value is double && !value.isFinite) {
        _invalidSchema();
      }
    case 'integer':
      if (value is! int) _invalidSchema();
    case 'boolean':
      if (value is! bool) _invalidSchema();
    case 'null':
      if (value != null) _invalidSchema();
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

final class _AgentCompletion {
  const _AgentCompletion({required this.text, required this.calls});

  final String text;
  final List<_AgentToolCall> calls;

  Map<String, Object?> assistantMessage() => <String, Object?>{
    'role': 'assistant',
    'content': text.isEmpty ? null : text,
    'tool_calls': <Object?>[
      for (final call in calls)
        <String, Object?>{
          'id': call.id,
          'type': 'function',
          'function': <String, Object?>{
            'name': call.name,
            'arguments': call.argumentsJson,
          },
        },
    ],
  };
}

final class _AgentToolCall {
  const _AgentToolCall({
    required this.id,
    required this.name,
    required this.argumentsJson,
  });

  final String id;
  final String name;
  final String argumentsJson;

  Map<String, Object?> arguments() {
    final Object? decoded;
    try {
      decoded = jsonDecode(argumentsJson);
    } on FormatException {
      throw AndroidPrivateModelApi._invalidResponse;
    }
    if (decoded is! Map<String, dynamic>) {
      throw AndroidPrivateModelApi._invalidResponse;
    }
    return decoded;
  }
}

final class _AgentToolCallAccumulator {
  int? index;
  String? id;
  String? type;
  final name = StringBuffer();
  final arguments = StringBuffer();
}

/// Agent-only SSE decoder. It never emits intermediate text and joins function
/// name/argument fragments by the provider's tool-call index.
final class _AgentSseDecoder {
  _AgentSseDecoder(this._apiKey);

  final String _apiKey;
  final _answer = StringBuffer();
  final _calls = <int, _AgentToolCallAccumulator>{};
  bool _terminated = false;
  bool _finished = false;

  void accept(String payload) {
    if (_finished) return;
    if (payload.trim() == '[DONE]') {
      _terminated = true;
      return;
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
    if (choices.isEmpty) return; // Optional usage-only frame.
    final choice = choices.first;
    if (choice is! Map<String, Object?>) {
      throw AndroidPrivateModelApi._invalidResponse;
    }
    final finish = choice['finish_reason'];
    if (finish is String && finish.isNotEmpty) _terminated = true;
    final delta = choice['delta'];
    if (delta == null) return;
    if (delta is! Map<String, Object?> || delta['function_call'] != null) {
      throw AndroidPrivateModelApi._invalidResponse;
    }
    final content = delta['content'];
    if (content != null) {
      if (content is! String) throw AndroidPrivateModelApi._invalidResponse;
      _answer.write(content);
      if (_answer.length > AndroidPrivateModelApi._maxContentUnits ||
          _answer.toString().contains(_apiKey)) {
        throw AndroidPrivateModelApi._invalidResponse;
      }
    }
    final rawCalls = delta['tool_calls'];
    if (rawCalls == null) return;
    if (rawCalls is! List<Object?> || rawCalls.isEmpty) {
      throw AndroidPrivateModelApi._invalidResponse;
    }
    for (final raw in rawCalls) {
      if (raw is! Map<String, Object?>) {
        throw AndroidPrivateModelApi._invalidResponse;
      }
      final index = raw['index'];
      if (index is! int || index < 0 || index >= 16) {
        throw AndroidPrivateModelApi._invalidResponse;
      }
      final call = _calls.putIfAbsent(index, _AgentToolCallAccumulator.new);
      call.index = index;
      final id = raw['id'];
      if (id != null) {
        if (id is! String || id.isEmpty || id.length > 256) {
          throw AndroidPrivateModelApi._invalidResponse;
        }
        if (call.id != null && call.id != id) {
          throw AndroidPrivateModelApi._invalidResponse;
        }
        call.id = id;
      }
      final type = raw['type'];
      if (type != null) {
        if (type is! String || type != 'function') {
          throw AndroidPrivateModelApi._invalidResponse;
        }
        call.type = type;
      }
      final function = raw['function'];
      if (function == null) continue;
      if (function is! Map<String, Object?>) {
        throw AndroidPrivateModelApi._invalidResponse;
      }
      final name = function['name'];
      if (name != null) {
        if (name is! String) throw AndroidPrivateModelApi._invalidResponse;
        call.name.write(name);
        if (call.name.length > 128) {
          throw AndroidPrivateModelApi._invalidResponse;
        }
      }
      final arguments = function['arguments'];
      if (arguments != null) {
        if (arguments is! String) {
          throw AndroidPrivateModelApi._invalidResponse;
        }
        call.arguments.write(arguments);
        if (utf8.encode(call.arguments.toString()).length > 64 * 1024) {
          throw AndroidPrivateModelApi._invalidResponse;
        }
      }
    }
  }

  _AgentCompletion finish() {
    _finished = true;
    if (!_terminated) throw AndroidPrivateModelApi._invalidResponse;
    final text = _answer.toString();
    if (_calls.isEmpty) {
      if (text.trim().isEmpty) throw AndroidPrivateModelApi._invalidResponse;
      return _AgentCompletion(text: text, calls: const []);
    }
    final indexes = _calls.keys.toList()..sort();
    final ids = <String>{};
    final calls = <_AgentToolCall>[
      for (final index in indexes) _completeCall(_calls[index]!, ids),
    ];
    return _AgentCompletion(text: text, calls: calls);
  }

  _AgentToolCall _completeCall(
    _AgentToolCallAccumulator call,
    Set<String> ids,
  ) {
    final id = call.id;
    final name = call.name.toString();
    if (id == null || name.isEmpty || call.type != 'function' || !ids.add(id)) {
      throw AndroidPrivateModelApi._invalidResponse;
    }
    return _AgentToolCall(
      id: id,
      name: name,
      argumentsJson: call.arguments.toString(),
    );
  }
}
