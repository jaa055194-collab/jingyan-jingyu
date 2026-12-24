import 'dart:async';
import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';

import '../ai/context/completion_terminal.dart';
import '../security/guarded_http.dart';
import '../security/process_http.dart';
import 'binding_params.dart';

// 终止判定与适配器共同构成"可发布性"契约；调用方既可经本文件也可直接引用
// 共享路径 `ai/context/completion_terminal.dart`。
export '../ai/context/completion_terminal.dart';

/// Trusted injection boundary with exactly the guarded transport request shape.
/// Production callers should use [OpenAiCompatibleChatAdapter] with a transport.
typedef GuardedChatRequest =
    Future<Result<GuardedResponse>> Function(
      String method,
      Uri uri, {
      Map<String, String> headers,
      List<int>? body,
    });

/// Trusted streaming injection boundary. The head is validated before it is
/// returned; body bytes arrive incrementally and every transport, deadline or
/// protocol failure is delivered as an error on the returned body stream.
typedef GuardedChatStreamRequest =
    Future<Result<GuardedStreamResponse>> Function(
      String method,
      Uri uri, {
      Map<String, String> headers,
      List<int>? body,
    });

final class ChatTurn {
  const ChatTurn({required this.role, required this.content});

  final String role;
  final String content;
}

/// Internal response with validated usage, but not necessarily a usable reply.
sealed class MeteredChatResponse {
  const MeteredChatResponse({
    required this.inputTokens,
    required this.outputTokens,
    required this.totalTokens,
  });

  final int inputTokens;
  final int outputTokens;
  final int totalTokens;
}

/// Normalized completion only; no provider response or credential is retained.
final class ChatCompletion extends MeteredChatResponse {
  const ChatCompletion({
    required this.text,
    required super.inputTokens,
    required super.outputTokens,
    required super.totalTokens,
    this.finishReason = finishReasonStop,
  });

  final String text;

  /// Normalized provider terminal proof for this answer. Every adapter path
  /// sets it explicitly from the provider's `finish_reason`; the default only
  /// keeps deterministic test doubles meaningful. HTTP 200, a closed stream or
  /// partial text is never proof by itself: a missing or unrecognized terminal
  /// is [finishReasonUnknown], which the publish gate rejects.
  final String finishReason;
}

/// A blank assistant string conveys usage only and cannot be published.
final class BlankChatReply extends MeteredChatResponse {
  const BlankChatReply._({
    required super.inputTokens,
    required super.outputTokens,
    required super.totalTokens,
  });
}

/// Single OpenAI-compatible request, buffered or streamed. No retry, fallback,
/// binding selection (including chat.fast), or product budget policy belongs
/// here.
final class OpenAiCompatibleChatAdapter {
  OpenAiCompatibleChatAdapter(GuardedHttpTransport transport)
    : _request = transport.request,
      _streamRequest = null;

  /// Trusted dependency injection; the callback must enforce guarded transport
  /// policy. Intended for offline tests and trusted composition only.
  OpenAiCompatibleChatAdapter.withRequest(GuardedChatRequest request)
    : _request = request,
      _streamRequest = null;

  /// Trusted dependency injection for both shapes. [streamRequest] must enforce
  /// the same guarded transport policy as [request]; without it [streamChat]
  /// degrades to the buffered path and delivers one final delta.
  OpenAiCompatibleChatAdapter.withRequests({
    required GuardedChatRequest request,
    required GuardedChatStreamRequest streamRequest,
  }) : _request = request,
       _streamRequest = streamRequest;

  final GuardedChatRequest _request;
  final GuardedChatStreamRequest? _streamRequest;

  /// Strict chat entry point: a reply is required even if usage is known.
  /// Shares the guarded request and parsing path with [chatWithUsage].
  Future<Result<ChatCompletion>> chat({
    required Uri baseUrl,
    required String apiKey,
    required String model,
    required List<ChatTurn> messages,
    int? maxTokens,
    BindingParams? params,
    Duration? timeout,
  }) async {
    final result = await chatWithUsage(
      baseUrl: baseUrl,
      apiKey: apiKey,
      model: model,
      messages: messages,
      maxTokens: maxTokens,
      params: params,
      timeout: timeout,
    );
    if (result case Err<MeteredChatResponse>(:final failure)) {
      return Err(failure);
    }
    return switch (result.value) {
      ChatCompletion completion => Ok(completion),
      BlankChatReply() => _unavailable(),
    };
  }

  /// Internal trusted gateway entry point. The caller must authenticate owner
  /// access and retrieve the enabled provider credential before calling this.
  /// A successful outcome includes validated usage and may have no reply.
  /// [maxTokens] is an optional explicit request limit, never a default budget.
  /// [params] carries the persisted binding parameters (temperature, top_p,
  /// thinking, JSON mode, max_tokens). An explicit [maxTokens] argument wins
  /// over `params.maxTokens`; [timeout] bounds the whole guarded request and
  /// comes from the binding's timeout_ms. Usage and failure semantics are
  /// unchanged: invalid input performs no request and transport failures never
  /// expose their original message or details.
  Future<Result<MeteredChatResponse>> chatWithUsage({
    required Uri baseUrl,
    required String apiKey,
    required String model,
    required List<ChatTurn> messages,
    int? maxTokens,
    BindingParams? params,
    Duration? timeout,
  }) async {
    final effectiveMaxTokens = maxTokens ?? params?.maxTokens;
    if (_invalid(
      baseUrl: baseUrl,
      apiKey: apiKey,
      model: model,
      messages: messages,
      effectiveMaxTokens: effectiveMaxTokens,
      params: params,
      timeout: timeout,
    )) {
      return err(FailureCode.invalidArgument, 'Invalid chat request');
    }

    try {
      final path = baseUrl.path.replaceFirst(RegExp(r'/+$'), '');
      final endpoint = baseUrl.replace(path: '$path/chat/completions');
      final body = _requestBody(
        model: model,
        messages: messages,
        maxTokens: effectiveMaxTokens,
        params: params,
        stream: false,
      );
      final pending = _request(
        'POST',
        endpoint,
        headers: {
          'content-type': 'application/json',
          'authorization': 'Bearer $apiKey',
        },
        body: utf8.encode(jsonEncode(body)),
      );
      final result = timeout == null
          ? await pending
          : await pending.timeout(timeout);
      if (result case Err<GuardedResponse>(:final failure)) {
        return failure.code == FailureCode.forbidden
            ? err(FailureCode.forbidden, 'Provider request blocked')
            : _unavailable();
      }
      final response = result.value;
      if (response.statusCode == 401 || response.statusCode == 403) {
        return err(FailureCode.forbidden, 'Provider authorization failed');
      }
      if (response.statusCode == 429) {
        return err(FailureCode.rateLimited, 'Provider rate limit reached');
      }
      if (response.statusCode != 200) return _unavailable();

      return _parseCompletion(jsonDecode(utf8.decode(response.body)));
    } catch (_) {
      // Exceptions, JSON fragments, URLs, and upstream error bodies may contain
      // credentials or prompts. Never interpolate or retain them in a Failure.
      return _unavailable();
    }
  }

  /// Shared completion/usage validation. The buffered path, the streamed path
  /// and the non-SSE fallback of a provider that ignored `stream: true` all go
  /// through this one implementation, so blank text, tool calls, finish reason
  /// and usage rules can never drift apart.
  Result<MeteredChatResponse> _parseCompletion(Object? payload) {
    if (payload is! Map<String, dynamic>) return _unavailable();
    final choices = payload['choices'];
    final usage = payload['usage'];
    if (choices is! List || choices.isEmpty || usage is! Map) {
      return _unavailable();
    }
    final choice = choices.first;
    if (choice is! Map) return _unavailable();
    final message = choice['message'];
    if (message is! Map || message['role'] != 'assistant') {
      return _unavailable();
    }
    final text = message['content'];
    final input = usage['prompt_tokens'];
    final output = usage['completion_tokens'];
    final total = usage['total_tokens'];
    if (text is! String ||
        input is! int ||
        input < 0 ||
        output is! int ||
        output < 0 ||
        total is! int ||
        total < 0) {
      return _unavailable();
    }
    // BigInt prevents native integer overflow from validating a false total.
    if (BigInt.from(input) + BigInt.from(output) != BigInt.from(total)) {
      return _unavailable();
    }
    if (text.trim().isEmpty) {
      // Non-text outputs and malformed envelopes are not blank text replies.
      final toolCalls = message['tool_calls'];
      final finishReason = choice['finish_reason'];
      if ((toolCalls != null && (toolCalls is! List || toolCalls.isNotEmpty)) ||
          message['function_call'] != null ||
          message['audio'] != null ||
          (finishReason != null &&
              (finishReason is! String ||
                  finishReason.isEmpty ||
                  finishReason.trim() != finishReason ||
                  finishReason == 'tool_calls' ||
                  finishReason == 'function_call'))) {
        return _unavailable();
      }
      return Ok(
        BlankChatReply._(
          inputTokens: input,
          outputTokens: output,
          totalTokens: total,
        ),
      );
    }
    return Ok(
      ChatCompletion(
        text: text,
        inputTokens: input,
        outputTokens: output,
        totalTokens: total,
        // Explicit and normalized: a missing or malformed terminal is unknown,
        // never an implicit stop. Only the publish gate may accept it.
        finishReason: normalizeFinishReason(choice['finish_reason']),
      ),
    );
  }

  /// Streaming sibling of [chatWithUsage] with the same validation contract.
  ///
  /// The request adds `"stream": true` and, when the provider accepts it,
  /// `stream_options: {"include_usage": true}`. A provider that rejects the
  /// option with a 4xx is retried exactly once without it. Deltas are
  /// incremental assistant text only and are an ephemeral preview: they may be
  /// delivered before the final validation, and the returned [Result] is the
  /// only publishable outcome. Usage is never invented: a stream that ends
  /// without validated provider usage fails as modelUnavailable so the gateway
  /// keeps its unknown-usage settlement semantics.
  ///
  /// When no streaming transport is injected the buffered path stays
  /// authoritative and the final text is delivered as one delta.
  ///
  /// A provider (or worker) that ignores `stream: true` and answers HTTP 200
  /// with one complete non-SSE JSON completion is tolerated: the bounded body
  /// is parsed by the same [_parseCompletion] rules and the validated text is
  /// delivered as a single final delta, without a `stream_options` retry.
  Future<Result<MeteredChatResponse>> streamChat({
    required Uri baseUrl,
    required String apiKey,
    required String model,
    required List<ChatTurn> messages,
    int? maxTokens,
    BindingParams? params,
    Duration? timeout,
    required void Function(String delta) onDelta,
  }) async {
    final effectiveMaxTokens = maxTokens ?? params?.maxTokens;
    if (_invalid(
      baseUrl: baseUrl,
      apiKey: apiKey,
      model: model,
      messages: messages,
      effectiveMaxTokens: effectiveMaxTokens,
      params: params,
      timeout: timeout,
    )) {
      return err(FailureCode.invalidArgument, 'Invalid chat request');
    }
    final streamRequest = _streamRequest;
    if (streamRequest == null) {
      final buffered = await chatWithUsage(
        baseUrl: baseUrl,
        apiKey: apiKey,
        model: model,
        messages: messages,
        maxTokens: maxTokens,
        params: params,
        timeout: timeout,
      );
      if (buffered case Ok<MeteredChatResponse>(:final value)) {
        if (value is ChatCompletion) onDelta(value.text);
      }
      return buffered;
    }
    try {
      final path = baseUrl.path.replaceFirst(RegExp(r'/+$'), '');
      final endpoint = baseUrl.replace(path: '$path/chat/completions');
      final headers = {
        'content-type': 'application/json',
        'authorization': 'Bearer $apiKey',
      };
      final attempt = await _streamOnce(
        request: streamRequest,
        endpoint: endpoint,
        headers: headers,
        body: _requestBody(
          model: model,
          messages: messages,
          maxTokens: effectiveMaxTokens,
          params: params,
          stream: true,
          includeStreamUsage: true,
        ),
        timeout: timeout,
        onDelta: onDelta,
      );
      if (!attempt.retryWithoutStreamOptions) return attempt.result;
      return (await _streamOnce(
        request: streamRequest,
        endpoint: endpoint,
        headers: headers,
        body: _requestBody(
          model: model,
          messages: messages,
          maxTokens: effectiveMaxTokens,
          params: params,
          stream: true,
        ),
        timeout: timeout,
        onDelta: onDelta,
      )).result;
    } catch (_) {
      // Exceptions, JSON fragments, URLs, and upstream error bodies may contain
      // credentials or prompts. Never interpolate or retain them in a Failure.
      return _unavailable();
    }
  }

  Future<_StreamOutcome> _streamOnce({
    required GuardedChatStreamRequest request,
    required Uri endpoint,
    required Map<String, String> headers,
    required Map<String, Object?> body,
    required Duration? timeout,
    required void Function(String delta) onDelta,
  }) async {
    final pending = request(
      'POST',
      endpoint,
      headers: headers,
      body: utf8.encode(jsonEncode(body)),
    );
    final head = timeout == null ? await pending : await pending.timeout(timeout);
    if (head case Err<GuardedStreamResponse>(:final failure)) {
      return _StreamOutcome(
        failure.code == FailureCode.forbidden
            ? err(FailureCode.forbidden, 'Provider request blocked')
            : _unavailable(),
      );
    }
    final response = head.value;
    final status = response.statusCode;
    if (status != 200) {
      // The error body is never parsed, logged or retained; stop the worker.
      await _discard(response.body);
      if (status == 401 || status == 403) {
        return _StreamOutcome(
          err(FailureCode.forbidden, 'Provider authorization failed'),
        );
      }
      if (status == 429) {
        return _StreamOutcome(
          err(FailureCode.rateLimited, 'Provider rate limit reached'),
        );
      }
      return _StreamOutcome(
        _unavailable(),
        retryWithoutStreamOptions: status >= 400 && status < 500,
      );
    }
    final reader = _SseReader(onDelta: onDelta);
    final finished = Completer<void>();
    var aborted = false;
    var rawBytes = 0;
    var skipLeadingLf = false;
    // 0 = still sniffing the body shape, 1 = SSE frames, 2 = a provider that
    // ignored `stream: true` and answered with one complete JSON completion.
    var mode = 0;
    final line = <int>[];
    final buffered = <int>[];
    void abort() {
      aborted = true;
      if (!finished.isCompleted) finished.complete();
    }

    void emitLine() {
      final bytes = List<int>.of(line);
      line.clear();
      if (bytes.isEmpty) {
        reader.addLine('');
        return;
      }
      // A line never splits a UTF-8 sequence: LF and CR are ASCII.
      reader.addLine(utf8.decode(bytes));
    }

    void feedSse(List<int> chunk) {
      for (final unit in chunk) {
        if (skipLeadingLf) {
          skipLeadingLf = false;
          if (unit == 0x0a) continue;
        }
        if (unit == 0x0d || unit == 0x0a) {
          if (unit == 0x0d) skipLeadingLf = true;
          try {
            emitLine();
          } catch (_) {
            abort();
            return;
          }
          continue;
        }
        line.add(unit);
        if (line.length > _SseReader.maxLineBytes) {
          abort();
          return;
        }
      }
    }

    final subscription = response.body.listen(
      (chunk) {
        if (finished.isCompleted) return;
        rawBytes += chunk.length;
        if (rawBytes > _SseReader.maxRawBytes) {
          abort();
          return;
        }
        if (mode == 0) {
          // The first non-whitespace byte decides the body shape. A JSON
          // document cannot be an SSE frame, and an SSE stream never starts
          // with `{` or `[`, so real streaming behaviour is unchanged.
          var index = 0;
          while (index < chunk.length &&
              (chunk[index] == 0x20 ||
                  chunk[index] == 0x09 ||
                  chunk[index] == 0x0a ||
                  chunk[index] == 0x0d)) {
            index++;
          }
          if (index == chunk.length) return;
          if (chunk[index] == 0x7b || chunk[index] == 0x5b) {
            mode = 2;
            buffered.addAll(chunk);
            return;
          }
          mode = 1;
          feedSse(chunk);
          return;
        }
        if (mode == 2) {
          buffered.addAll(chunk);
          return;
        }
        feedSse(chunk);
      },
      onError: (Object _) => abort(),
      onDone: () {
        if (finished.isCompleted) return;
        if (mode != 2) {
          try {
            if (line.isNotEmpty) emitLine();
          } catch (_) {
            abort();
            return;
          }
        }
        if (!finished.isCompleted) finished.complete();
      },
    );
    Timer? deadline;
    if (timeout != null) {
      deadline = Timer(timeout, abort);
    }
    try {
      await finished.future;
    } finally {
      deadline?.cancel();
      // Cancelling the relay kills the worker when the stream stopped early.
      await subscription.cancel();
    }
    if (aborted) return _StreamOutcome(_unavailable());
    if (mode == 2) {
      // No retry: a provider that ignored `stream_options` answered here.
      return _StreamOutcome(_bufferedCompletion(buffered, onDelta));
    }
    return _StreamOutcome(reader.finish());
  }

  /// A provider that ignored `stream: true` answered with one complete JSON
  /// completion. It is validated by exactly the buffered rules and the
  /// validated text is delivered as a single final delta.
  Result<MeteredChatResponse> _bufferedCompletion(
    List<int> bytes,
    void Function(String delta) onDelta,
  ) {
    try {
      final result = _parseCompletion(jsonDecode(utf8.decode(bytes)));
      if (result case Ok<MeteredChatResponse>(:final value)) {
        if (value is ChatCompletion) onDelta(value.text);
      }
      return result;
    } catch (_) {
      // Exceptions, JSON fragments, URLs, and upstream error bodies may contain
      // credentials or prompts. Never interpolate or retain them in a Failure.
      return _unavailable();
    }
  }

  static Future<void> _discard(Stream<List<int>> body) async {
    final subscription = body.listen((_) {}, onError: (Object _) {});
    await subscription.cancel();
  }

  bool _invalid({
    required Uri baseUrl,
    required String apiKey,
    required String model,
    required List<ChatTurn> messages,
    required int? effectiveMaxTokens,
    required BindingParams? params,
    required Duration? timeout,
  }) =>
      (baseUrl.scheme != 'https' && baseUrl.scheme != 'http') ||
      baseUrl.host.isEmpty ||
      baseUrl.userInfo.isNotEmpty ||
      baseUrl.authority.contains('@') ||
      baseUrl.hasQuery ||
      baseUrl.hasFragment ||
      apiKey.isEmpty ||
      RegExp(r'[\x00-\x20\x7f]').hasMatch(apiKey) ||
      model.trim().isEmpty ||
      model.trim() != model ||
      RegExp(r'[\x00-\x1f\x7f]').hasMatch(model) ||
      messages.isEmpty ||
      messages.any(
        (turn) =>
            !const {'system', 'user', 'assistant'}.contains(turn.role) ||
            turn.content.trim().isEmpty,
      ) ||
      (params != null && !params.isWithinBounds) ||
      (timeout != null && timeout <= Duration.zero) ||
      (effectiveMaxTokens != null && effectiveMaxTokens <= 0);

  Map<String, Object?> _requestBody({
    required String model,
    required List<ChatTurn> messages,
    required int? maxTokens,
    required BindingParams? params,
    required bool stream,
    bool includeStreamUsage = false,
  }) {
    final requestMessages = [
      for (final turn in messages) {'role': turn.role, 'content': turn.content},
    ];
    final body = <String, Object?>{
      'model': model,
      'messages': requestMessages,
      'stream': stream,
      'max_tokens': ?maxTokens,
      'temperature': ?params?.temperature,
      'top_p': ?params?.topP,
    };
    if (stream && includeStreamUsage) {
      body['stream_options'] = {'include_usage': true};
    }
    if (params?.jsonMode == true) {
      body['response_format'] = {'type': 'json_object'};
    }
    if (params?.thinking == false) {
      // DeepSeek's documented hard switch; other OpenAI-compatible local
      // servers (Qwen/llama.cpp) use enable_thinking:false. Qwen also honors
      // the /no_think soft switch appended to the last user turn below.
      if (model.toLowerCase().contains('deepseek')) {
        body['thinking'] = {'type': 'disabled'};
      } else {
        body['enable_thinking'] = false;
        if (model.toLowerCase().contains('qwen')) {
          final lastUser = requestMessages.lastIndexWhere(
            (message) => message['role'] == 'user',
          );
          if (lastUser >= 0) {
            final content = requestMessages[lastUser]['content'] as String;
            if (!content.trimRight().endsWith('/no_think')) {
              requestMessages[lastUser]['content'] = '$content /no_think';
            }
          }
        }
      }
    }
    return body;
  }

  Result<T> _unavailable<T>() =>
      err(FailureCode.modelUnavailable, 'Provider chat unavailable');
}

final class _StreamOutcome {
  const _StreamOutcome(this.result, {this.retryWithoutStreamOptions = false});

  final Result<MeteredChatResponse> result;
  final bool retryWithoutStreamOptions;
}

final class _StreamInvalid implements Exception {
  const _StreamInvalid();
}

/// Incremental SSE reader for one OpenAI-compatible streamed completion.
///
/// It assembles assistant text, the last finish reason, tool/audio markers and
/// the final usage chunk, then applies exactly the buffered validation rules:
/// blank text with tool calls or a tool finish reason is unavailable, blank
/// text otherwise conveys usage only, and missing or malformed usage never
/// becomes an answer. The normalized terminal is carried on the completion so
/// the publish gate can reject a missing/unknown or incomplete answer; a
/// stream close or `[DONE]` alone is never terminal proof.
final class _SseReader {
  _SseReader({required void Function(String delta) onDelta})
    : _onDelta = onDelta;

  static const maxTextBytes = 1 << 20;
  static const maxLineBytes = 1 << 18;
  static const maxRawBytes = 8 << 20;

  final void Function(String delta) _onDelta;
  final _text = StringBuffer();
  final _data = <String>[];
  var _textBytes = 0;
  var _done = false;
  var _toolCalls = false;
  var _functionCall = false;
  var _audio = false;
  Object? _finishReason;
  int? _input;
  int? _output;
  int? _total;

  void addLine(String line) {
    if (line.length > maxLineBytes) throw const _StreamInvalid();
    if (line.isEmpty) {
      _dispatch();
      return;
    }
    if (line.startsWith(':')) return; // comment or keep-alive
    final separator = line.indexOf(':');
    final field = separator < 0 ? line : line.substring(0, separator);
    var value = separator < 0 ? '' : line.substring(separator + 1);
    if (value.startsWith(' ')) value = value.substring(1);
    // event:, id: and retry: carry no assistant content on this endpoint.
    if (field == 'data') _data.add(value);
  }

  void _dispatch() {
    if (_data.isEmpty) return;
    final payload = _data.join('\n');
    _data.clear();
    if (payload.trim() == '[DONE]') {
      _done = true;
      return;
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(payload);
    } on FormatException {
      throw const _StreamInvalid();
    }
    if (decoded is! Map<String, dynamic>) throw const _StreamInvalid();
    final usage = decoded['usage'];
    if (usage != null) _readUsage(usage);
    final choices = decoded['choices'];
    // A frame that carries neither a choice nor usage is not a completion
    // chunk at all; a usage-only frame is the documented final chunk.
    if (choices == null) {
      if (usage == null) throw const _StreamInvalid();
      return;
    }
    if (choices is! List) throw const _StreamInvalid();
    if (choices.isEmpty) return;
    final choice = choices.first;
    if (choice is! Map) throw const _StreamInvalid();
    final finishReason = choice['finish_reason'];
    if (finishReason != null) _finishReason = finishReason;
    // Nothing after [DONE] may extend the answer, but a late usage frame is
    // still the provider's own settlement and is honoured.
    if (_done) return;
    final delta = choice['delta'];
    if (delta == null) return;
    if (delta is! Map) throw const _StreamInvalid();
    final role = delta['role'];
    if (role != null && role != 'assistant') throw const _StreamInvalid();
    final content = delta['content'];
    if (content != null) {
      if (content is! String) throw const _StreamInvalid();
      if (content.isNotEmpty) {
        _textBytes += utf8.encode(content).length;
        if (_textBytes > maxTextBytes) throw const _StreamInvalid();
        _text.write(content);
        _onDelta(content);
      }
    }
    final toolCalls = delta['tool_calls'];
    if (toolCalls != null && (toolCalls is! List || toolCalls.isNotEmpty)) {
      _toolCalls = true;
    }
    if (delta['function_call'] != null) _functionCall = true;
    if (delta['audio'] != null) _audio = true;
  }

  void _readUsage(Object? usage) {
    if (usage is! Map) throw const _StreamInvalid();
    final input = usage['prompt_tokens'];
    final output = usage['completion_tokens'];
    final total = usage['total_tokens'];
    if (input is! int ||
        input < 0 ||
        output is! int ||
        output < 0 ||
        total is! int ||
        total < 0) {
      throw const _StreamInvalid();
    }
    // BigInt prevents native integer overflow from validating a false total.
    if (BigInt.from(input) + BigInt.from(output) != BigInt.from(total)) {
      throw const _StreamInvalid();
    }
    _input = input;
    _output = output;
    _total = total;
  }

  Result<MeteredChatResponse> finish() {
    Result<T> unavailable<T>() =>
        err(FailureCode.modelUnavailable, 'Provider chat unavailable');
    try {
      // A final event without its terminating blank line still counts.
      _dispatch();
    } on _StreamInvalid {
      return unavailable();
    }
    final input = _input;
    final output = _output;
    final total = _total;
    // Never settle invented usage for a stream that reported none.
    if (input == null || output == null || total == null) return unavailable();
    final text = _text.toString();
    if (text.trim().isEmpty) {
      final finishReason = _finishReason;
      if (_toolCalls ||
          _functionCall ||
          _audio ||
          (finishReason != null &&
              (finishReason is! String ||
                  finishReason.isEmpty ||
                  finishReason.trim() != finishReason ||
                  finishReason == 'tool_calls' ||
                  finishReason == 'function_call'))) {
        return unavailable();
      }
      return Ok(
        BlankChatReply._(
          inputTokens: input,
          outputTokens: output,
          totalTokens: total,
        ),
      );
    }
    return Ok(
      ChatCompletion(
        text: text,
        inputTokens: input,
        outputTokens: output,
        totalTokens: total,
        // A stream that closes with text and usage but no explicit terminal
        // proof stays unknown; neither [DONE] nor the socket close completes it.
        finishReason: normalizeFinishReason(_finishReason),
      ),
    );
  }
}
