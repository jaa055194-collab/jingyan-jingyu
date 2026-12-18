/// R3/G3c OpenAI-compatible wire codec for the unified Agent model protocol.
///
/// The types live in `agent_model.dart`; this library turns one
/// [AgentModelRequest] into an OpenAI Chat Completions request body and turns a
/// non-streaming response body or a stream of `text/event-stream` `data:`
/// payloads into typed [AgentModelEvent]s / an [AgentModelTurnResult].
///
/// The codec is deliberately strict: a provider must not be able to smuggle an
/// incomplete tool call, an unregistered tool, a duplicate call id, a legacy
/// `function_call`, or an echoed API key past this layer. Every failure is an
/// [AgentModelException] with a sanitized [AgentModelFailure] category; no
/// exception message ever carries prompts, tool arguments, secrets or provider
/// bodies.
///
/// Termination contract:
///
/// * `stop`        -> final text answer; must not carry tool calls.
/// * `tool_calls`  -> at least one complete, registered, schema-valid call.
/// * `length`      -> incomplete answer; tool calls are dropped, never executed.
/// * `content_filter` / `refusal` -> [AgentModelFinishReason.contentFilter],
///   tool calls dropped.
/// * missing / unknown finish reason -> [AgentModelFailure.invalidResponse].
/// * a stream that ends without any finish reason -> [AgentModelFailure.truncated]
///   (even when `[DONE]` was observed). `[DONE]` is only transport framing; a
///   finish reason is the semantic end of the turn, so a transport that closes
///   after the finish reason chunk (without `[DONE]`) is still accepted.
library;

import 'dart:convert';

import 'agent_model.dart';

final RegExp _wireModelPattern = RegExp(r'^[A-Za-z0-9_.:/@+-]{1,256}$');

const Set<String> _wireFinishReasons = <String>{
  'stop',
  'tool_calls',
  'length',
  'content_filter',
  'refusal',
};

const AgentModelException _invalidInput = AgentModelException(
  AgentModelFailure.invalidInput,
);
const AgentModelException _invalidResponse = AgentModelException(
  AgentModelFailure.invalidResponse,
);
const AgentModelException _toolUnregistered = AgentModelException(
  AgentModelFailure.toolUnregistered,
);
const AgentModelException _toolArgumentsInvalid = AgentModelException(
  AgentModelFailure.toolArgumentsInvalid,
);

// ---------------------------------------------------------------------------
// Request encoding
// ---------------------------------------------------------------------------

/// Encodes one turn request as an OpenAI Chat Completions JSON object.
///
/// The optional [model] / [stream] overrides are used by a transport that must
/// pin the selected route's model id or force streaming; they never mutate
/// [request]. A [model] override must be non-empty safe text
/// (`[A-Za-z0-9_.:/@+-]{1,256}`). `tools` and `tool_choice` are omitted when
/// the request declares no tools. The UTF-8 JSON body must fit within
/// [agentModelMaxRequestBytes]; otherwise [AgentModelFailure.invalidInput] is
/// thrown.
Map<String, Object?> encodeAgentModelRequestMap(
  AgentModelRequest request, {
  String? model,
  bool? stream,
}) {
  final wire = _buildRequestMap(request, model: model, stream: stream);
  _checkRequestSize(wire);
  return wire;
}

/// Encodes one turn request as UTF-8 OpenAI Chat Completions JSON bytes.
///
/// See [encodeAgentModelRequestMap] for the wire shape and validation rules.
List<int> encodeAgentModelRequestJson(
  AgentModelRequest request, {
  String? model,
  bool? stream,
}) {
  final wire = _buildRequestMap(request, model: model, stream: stream);
  final bytes = utf8.encode(jsonEncode(wire));
  if (bytes.length > agentModelMaxRequestBytes) throw _invalidInput;
  return bytes;
}

Map<String, Object?> _buildRequestMap(
  AgentModelRequest request, {
  String? model,
  bool? stream,
}) {
  final wireModel = model ?? request.model;
  if (!_wireModelPattern.hasMatch(wireModel)) throw _invalidInput;
  final hasTools = request.tools.isNotEmpty;
  return <String, Object?>{
    'model': wireModel,
    'stream': stream ?? request.stream,
    'messages': <Object?>[
      for (final message in request.messages) message.toJson(),
    ],
    if (hasTools)
      'tools': <Object?>[for (final tool in request.tools) tool.toWire()],
    if (hasTools) 'tool_choice': request.toolChoice,
    'max_tokens': request.maxOutputTokens,
    'temperature': request.temperature,
  };
}

void _checkRequestSize(Map<String, Object?> wire) {
  if (utf8.encode(jsonEncode(wire)).length > agentModelMaxRequestBytes) {
    throw _invalidInput;
  }
}

// ---------------------------------------------------------------------------
// Non-streaming response decoding
// ---------------------------------------------------------------------------

/// Decodes one non-streaming OpenAI Chat Completions response body.
///
/// [decoded] is the already JSON-decoded body (`Map`). [tools] is the exact
/// set of tools registered for this turn; a call to any other tool fails with
/// [AgentModelFailure.toolUnregistered]. When [protectedSecret] is non-empty,
/// the response text and every tool-call argument string must not contain it
/// ([AgentModelFailure.invalidResponse]).
AgentModelTurnResult decodeAgentModelTurnJson(
  Object? decoded, {
  required List<AgentModelTool> tools,
  String? protectedSecret,
}) {
  final registry = _ToolRegistry(tools);
  final secret = _normalizeSecret(protectedSecret);
  final root = _tryStringMap(decoded);
  if (root == null) throw _invalidResponse;
  final choices = root['choices'];
  if (choices is! List || choices.isEmpty) throw _invalidResponse;
  final choice = _tryStringMap(choices.first);
  if (choice == null) throw _invalidResponse;
  final message = _tryStringMap(choice['message']);
  if (message == null) throw _invalidResponse;
  final role = message['role'];
  if (role != null && role != 'assistant') throw _invalidResponse;
  // Legacy `function_call` responses are never accepted: only structured
  // `tool_calls` with stable ids may reach the Agent loop.
  if (message['function_call'] != null) throw _invalidResponse;
  final content = message['content'];
  if (content != null && content is! String) throw _invalidResponse;
  final text = content as String? ?? '';
  _checkText(text, secret);
  final finish = choice['finish_reason'];
  if (finish is! String || !_wireFinishReasons.contains(finish)) {
    throw _invalidResponse;
  }
  final rawCalls = message['tool_calls'];
  final usage = _parseUsage(root['usage']);
  switch (finish) {
    case 'stop':
      if (rawCalls != null) throw _invalidResponse;
      if (text.trim().isEmpty) throw _invalidResponse;
      return AgentModelTurnResult(
        text: text,
        finishReason: AgentModelFinishReason.stop,
        usage: usage,
      );
    case 'tool_calls':
      final calls = _decodeToolCalls(rawCalls, registry, secret);
      return AgentModelTurnResult(
        text: text,
        toolCalls: calls,
        finishReason: AgentModelFinishReason.toolCalls,
        usage: usage,
      );
    case 'length':
      // Truncated output: tool calls (even complete-looking ones) are dropped
      // and never executed. Only a secret echo is still rejected.
      _rejectSecretInRawToolCalls(rawCalls, secret);
      return AgentModelTurnResult(
        text: text,
        finishReason: AgentModelFinishReason.length,
        usage: usage,
      );
    case 'content_filter':
    case 'refusal':
      _rejectSecretInRawToolCalls(rawCalls, secret);
      return AgentModelTurnResult(
        text: text,
        finishReason: AgentModelFinishReason.contentFilter,
        usage: usage,
      );
  }
  throw _invalidResponse;
}

/// Decodes one non-streaming OpenAI Chat Completions response from UTF-8 JSON
/// bytes. Invalid UTF-8 or invalid JSON is [AgentModelFailure.invalidResponse].
AgentModelTurnResult decodeAgentModelTurn(
  List<int> bytes, {
  required List<AgentModelTool> tools,
  String? protectedSecret,
}) {
  final Object? decoded;
  try {
    decoded = jsonDecode(utf8.decode(bytes));
  } on FormatException {
    throw _invalidResponse;
  }
  return decodeAgentModelTurnJson(
    decoded,
    tools: tools,
    protectedSecret: protectedSecret,
  );
}

List<AgentToolCall> _decodeToolCalls(
  Object? rawCalls,
  _ToolRegistry registry,
  String? secret,
) {
  if (rawCalls is! List ||
      rawCalls.isEmpty ||
      rawCalls.length > agentModelMaxToolCalls) {
    throw _invalidResponse;
  }
  final calls = <AgentToolCall>[];
  final ids = <String>{};
  for (final rawCall in rawCalls) {
    final call = _tryStringMap(rawCall);
    if (call == null) throw _invalidResponse;
    if (call['type'] != 'function') throw _invalidResponse;
    final id = call['id'];
    if (id is! String || !_isValidToolCallId(id) || !ids.add(id)) {
      throw _invalidResponse;
    }
    final function = _tryStringMap(call['function']);
    if (function == null) throw _invalidResponse;
    final name = function['name'];
    if (name is! String || !_isValidToolName(name)) throw _invalidResponse;
    final arguments = function['arguments'];
    if (arguments is! String) throw _invalidResponse;
    calls.add(
      _completeToolCall(
        id: id,
        name: name,
        argumentsJson: arguments,
        registry: registry,
        secret: secret,
      ),
    );
  }
  return calls;
}

/// Validates one fully assembled tool call. Structural checks (id, name, type)
/// happen before this helper; the order here is: secret echo -> registration ->
/// complete JSON object -> schema -> construct.
AgentToolCall _completeToolCall({
  required String id,
  required String name,
  required String argumentsJson,
  required _ToolRegistry registry,
  required String? secret,
  int? index,
}) {
  if (secret != null && argumentsJson.contains(secret)) throw _invalidResponse;
  final tool = registry.lookup(name);
  if (tool == null) throw _toolUnregistered;
  if (utf8.encode(argumentsJson).length > agentModelMaxToolResultBytes) {
    throw _toolArgumentsInvalid;
  }
  final Object? decoded;
  try {
    decoded = jsonDecode(argumentsJson);
  } on FormatException {
    throw _toolArgumentsInvalid;
  }
  final arguments = _jsonObject(decoded);
  if (arguments == null) throw _toolArgumentsInvalid;
  try {
    validateAgentModelToolArguments(tool.inputSchema, arguments);
  } on FormatException {
    throw _toolArgumentsInvalid;
  }
  try {
    return AgentToolCall(
      id: id,
      name: name,
      argumentsJson: argumentsJson,
      index: index,
    );
  } on FormatException {
    // Defensive: every constructor invariant was checked above.
    throw _invalidResponse;
  }
}

void _rejectSecretInRawToolCalls(Object? rawCalls, String? secret) {
  if (secret == null || rawCalls is! List) return;
  for (final rawCall in rawCalls) {
    final call = _tryStringMap(rawCall);
    if (call == null) continue;
    final function = _tryStringMap(call['function']);
    if (function == null) continue;
    final arguments = function['arguments'];
    if (arguments is String && arguments.contains(secret)) {
      throw _invalidResponse;
    }
  }
}

// ---------------------------------------------------------------------------
// Streaming (text/event-stream) decoding
// ---------------------------------------------------------------------------

/// Incremental decoder for one streaming OpenAI-compatible model turn.
///
/// The transport owns SSE framing: it strips the `data:` prefix, joins
/// multi-line data payloads with `\n`, and passes one payload string per event
/// to [accept]. This decoder never emits terminal
/// [AgentModelCompleted]/[AgentModelFailed]/[AgentModelCancelled] events; the
/// caller emits those from [finish] and its own cancellation/transport state.
///
/// Behaviour:
///
/// * `[DONE]` only marks transport end ([transportEnded]); it never completes
///   the turn by itself.
/// * Text and tool-call fragments are aggregated per tool `index`. Every
///   `tool_calls` entry yields one [AgentModelToolCallDelta] carrying only the
///   fragments received in that entry (`id` / `name` may be null, and repeated
///   identical ids are allowed).
/// * A `choices: []` frame is accepted only as a usage-only frame; it yields an
///   [AgentModelUsageEvent] when `usage` is present, otherwise nothing.
/// * A finish reason is recorded when observed. A conflicting finish reason, a
///   content/tool delta after a finish reason, or any payload after `[DONE]`
///   fails with [AgentModelFailure.invalidResponse].
/// * [finish] requires a finish reason (otherwise
///   [AgentModelFailure.truncated]) and applies the same completion rules as
///   [decodeAgentModelTurnJson]. Calling [finish] again returns the same cached
///   result (or throws the same failure); calling [accept] after [finish]
///   succeeded throws [StateError].
final class AgentModelSseDecoder {
  AgentModelSseDecoder({
    required List<AgentModelTool> tools,
    String? protectedSecret,
  }) : _registry = _ToolRegistry(tools),
       _secret = _normalizeSecret(protectedSecret);

  final _ToolRegistry _registry;
  final String? _secret;
  final StringBuffer _text = StringBuffer();
  final Map<int, _StreamingToolCall> _calls = <int, _StreamingToolCall>{};
  String? _finishWire;
  AgentModelUsage? _usage;
  bool _doneSeen = false;
  bool _finalized = false;
  AgentModelTurnResult? _result;
  AgentModelException? _failure;

  /// True once `[DONE]` was observed or a finish reason was recorded.
  bool get transportEnded => _doneSeen || _finishWire != null;

  /// Feeds one SSE `data:` payload and returns the events it produced.
  ///
  /// Throws [AgentModelException] on protocol violations; the decoder stays
  /// failed and later [accept]/[finish] calls rethrow the same failure.
  List<AgentModelEvent> accept(String payload) {
    if (_finalized) {
      throw StateError('AgentModelSseDecoder is already finalized');
    }
    final failure = _failure;
    if (failure != null) throw failure;
    try {
      return _accept(payload);
    } on AgentModelException catch (error) {
      _failure = error;
      rethrow;
    } on FormatException {
      _failure = _invalidResponse;
      throw _invalidResponse;
    }
  }

  /// Finalizes the turn. Requires an observed finish reason.
  ///
  /// Returns the same [AgentModelTurnResult] instance on repeated calls after
  /// success, and throws the same [AgentModelException] on repeated calls
  /// after a failure.
  AgentModelTurnResult finish() {
    if (_finalized) return _result!;
    final failure = _failure;
    if (failure != null) throw failure;
    try {
      final result = _finalize();
      _result = result;
      _finalized = true;
      return result;
    } on AgentModelException catch (error) {
      _failure = error;
      rethrow;
    } on FormatException {
      _failure = _invalidResponse;
      throw _invalidResponse;
    }
  }

  List<AgentModelEvent> _accept(String payload) {
    if (_doneSeen) throw _invalidResponse;
    if (payload.trim() == '[DONE]') {
      _doneSeen = true;
      return const <AgentModelEvent>[];
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(payload);
    } on FormatException {
      throw _invalidResponse;
    }
    final root = _tryStringMap(decoded);
    if (root == null) throw _invalidResponse;
    final choices = root['choices'];
    if (choices is! List) throw _invalidResponse;
    final usage = _parseUsage(root['usage']);
    final events = <AgentModelEvent>[];
    if (choices.isEmpty) {
      // Usage-only frame: allowed with or without a usage object.
      if (usage != null) {
        _usage = usage;
        events.add(AgentModelUsageEvent(usage));
      }
      return events;
    }
    final choice = _tryStringMap(choices.first);
    if (choice == null) throw _invalidResponse;
    final rawFinish = choice['finish_reason'];
    if (rawFinish != null && rawFinish is! String) throw _invalidResponse;
    String? finishWire;
    if (rawFinish is String && rawFinish.isNotEmpty) {
      if (!_wireFinishReasons.contains(rawFinish)) throw _invalidResponse;
      finishWire = rawFinish;
    }
    final rawDelta = choice['delta'];
    if (rawDelta != null) {
      final delta = _tryStringMap(rawDelta);
      if (delta == null) throw _invalidResponse;
      if (delta['function_call'] != null) throw _invalidResponse;
      if (_finishWire != null &&
          (delta['content'] != null || delta['tool_calls'] != null)) {
        throw _invalidResponse;
      }
      _acceptDelta(delta, events);
    }
    if (usage != null) {
      _usage = usage;
      events.add(AgentModelUsageEvent(usage));
    }
    if (finishWire != null) {
      if (_finishWire != null && _finishWire != finishWire) {
        throw _invalidResponse;
      }
      _finishWire = finishWire;
    }
    return events;
  }

  void _acceptDelta(Map<String, Object?> delta, List<AgentModelEvent> events) {
    final content = delta['content'];
    if (content != null) {
      if (content is! String) throw _invalidResponse;
      if (content.isNotEmpty) {
        if (content.contains('\u0000')) throw _invalidResponse;
        _text.write(content);
        final text = _text.toString();
        if (text.length > agentModelMaxContentUnits) throw _invalidResponse;
        if (_secret != null && text.contains(_secret)) throw _invalidResponse;
        events.add(AgentModelTextDelta(content));
      }
    }
    final rawCalls = delta['tool_calls'];
    if (rawCalls == null) return;
    if (rawCalls is! List ||
        rawCalls.isEmpty ||
        rawCalls.length > agentModelMaxToolCalls) {
      throw _invalidResponse;
    }
    for (final rawCall in rawCalls) {
      final call = _tryStringMap(rawCall);
      if (call == null) throw _invalidResponse;
      final index = call['index'];
      if (index is! int || index < 0 || index >= agentModelMaxToolCalls) {
        throw _invalidResponse;
      }
      final accumulator = _calls.putIfAbsent(index, _StreamingToolCall.new);
      String? idFragment;
      final rawId = call['id'];
      if (rawId != null) {
        if (rawId is! String || !_isValidToolCallId(rawId)) {
          throw _invalidResponse;
        }
        if (accumulator.id != null && accumulator.id != rawId) {
          throw _invalidResponse;
        }
        for (final entry in _calls.entries) {
          if (entry.key != index && entry.value.id == rawId) {
            throw _invalidResponse;
          }
        }
        accumulator.id = rawId;
        idFragment = rawId;
      }
      final rawType = call['type'];
      if (rawType != null) {
        if (rawType is! String || rawType != 'function') {
          throw _invalidResponse;
        }
        accumulator.type = rawType;
      }
      String? nameFragment;
      var argumentsFragment = '';
      final rawFunction = call['function'];
      if (rawFunction != null) {
        final function = _tryStringMap(rawFunction);
        if (function == null) throw _invalidResponse;
        final rawName = function['name'];
        if (rawName != null) {
          if (rawName is! String) throw _invalidResponse;
          if (rawName.isNotEmpty) {
            accumulator.name.write(rawName);
            if (accumulator.name.length > 128) throw _invalidResponse;
            nameFragment = rawName;
          }
        }
        final rawArguments = function['arguments'];
        if (rawArguments != null) {
          if (rawArguments is! String) throw _invalidResponse;
          if (rawArguments.isNotEmpty) {
            accumulator.arguments.write(rawArguments);
            final arguments = accumulator.arguments.toString();
            if (utf8.encode(arguments).length > agentModelMaxToolResultBytes) {
              throw _toolArgumentsInvalid;
            }
            if (_secret != null && arguments.contains(_secret)) {
              throw _invalidResponse;
            }
            argumentsFragment = rawArguments;
          }
        }
      }
      events.add(
        AgentModelToolCallDelta(
          index: index,
          id: idFragment,
          name: nameFragment,
          argumentsDelta: argumentsFragment,
        ),
      );
    }
  }

  AgentModelTurnResult _finalize() {
    final finishWire = _finishWire;
    if (finishWire == null) {
      // `[DONE]` is only transport framing; without a finish reason the turn
      // was cut off and the partial text/tool calls must not be committed.
      throw const AgentModelException(AgentModelFailure.truncated);
    }
    final text = _text.toString();
    final usage = _usage;
    switch (finishWire) {
      case 'stop':
        if (_calls.isNotEmpty || text.trim().isEmpty) throw _invalidResponse;
        return AgentModelTurnResult(
          text: text,
          finishReason: AgentModelFinishReason.stop,
          usage: usage,
        );
      case 'tool_calls':
        final calls = _completeStreamingCalls();
        return AgentModelTurnResult(
          text: text,
          toolCalls: calls,
          finishReason: AgentModelFinishReason.toolCalls,
          usage: usage,
        );
      case 'length':
        return AgentModelTurnResult(
          text: text,
          finishReason: AgentModelFinishReason.length,
          usage: usage,
        );
      case 'content_filter':
      case 'refusal':
        return AgentModelTurnResult(
          text: text,
          finishReason: AgentModelFinishReason.contentFilter,
          usage: usage,
        );
    }
    throw _invalidResponse;
  }

  List<AgentToolCall> _completeStreamingCalls() {
    if (_calls.isEmpty) throw _invalidResponse;
    final indexes = _calls.keys.toList()..sort();
    final ids = <String>{};
    final calls = <AgentToolCall>[];
    for (final index in indexes) {
      final accumulator = _calls[index]!;
      final id = accumulator.id;
      if (id == null || !ids.add(id)) throw _invalidResponse;
      if (accumulator.type != 'function') throw _invalidResponse;
      final name = accumulator.name.toString();
      if (!_isValidToolName(name)) throw _invalidResponse;
      calls.add(
        _completeToolCall(
          id: id,
          name: name,
          argumentsJson: accumulator.arguments.toString(),
          registry: _registry,
          secret: _secret,
          index: index,
        ),
      );
    }
    return calls;
  }
}

final class _StreamingToolCall {
  String? id;
  String? type;
  final StringBuffer name = StringBuffer();
  final StringBuffer arguments = StringBuffer();
}

// ---------------------------------------------------------------------------
// Shared helpers
// ---------------------------------------------------------------------------

final class _ToolRegistry {
  _ToolRegistry(List<AgentModelTool> tools) {
    final folded = <String>{};
    for (final tool in tools) {
      if (!folded.add(tool.name.toLowerCase())) throw _invalidInput;
      _byName[tool.name] = tool;
    }
  }

  final Map<String, AgentModelTool> _byName = <String, AgentModelTool>{};

  AgentModelTool? lookup(String name) => _byName[name];
}

String? _normalizeSecret(String? protectedSecret) {
  if (protectedSecret == null || protectedSecret.isEmpty) return null;
  return protectedSecret;
}

void _checkText(String text, String? secret) {
  if (text.contains('\u0000') || text.length > agentModelMaxContentUnits) {
    throw _invalidResponse;
  }
  if (secret != null && text.contains(secret)) throw _invalidResponse;
}

bool _isValidToolCallId(String id) =>
    id.isNotEmpty &&
    id.length <= 256 &&
    !id.codeUnits.any((unit) => unit < 0x20 || unit == 0x7f);

bool _isValidToolName(String name) =>
    name.isNotEmpty &&
    name.length <= 128 &&
    agentToolNamePattern.hasMatch(name);

AgentModelUsage? _parseUsage(Object? raw) {
  if (raw == null) return null;
  final map = _tryStringMap(raw);
  if (map == null) throw _invalidResponse;
  int? read(String key) {
    final value = map[key];
    if (value == null) return null;
    if (value is! int || value < 0) throw _invalidResponse;
    return value;
  }

  return AgentModelUsage(
    promptTokens: read('prompt_tokens'),
    completionTokens: read('completion_tokens'),
    totalTokens: read('total_tokens'),
  );
}

Map<String, Object?>? _tryStringMap(Object? value) {
  if (value is! Map) return null;
  final result = <String, Object?>{};
  for (final entry in value.entries) {
    final key = entry.key;
    if (key is! String) return null;
    result[key] = entry.value;
  }
  return result;
}

/// Converts a JSON-decoded value into `Map<String, Object?>` / `List<Object?>`
/// form so the schema validator can consume it without implicit casts.
Map<String, Object?>? _jsonObject(Object? value) {
  if (value is! Map) return null;
  final result = <String, Object?>{};
  for (final entry in value.entries) {
    final key = entry.key;
    if (key is! String) return null;
    result[key] = _jsonValue(entry.value);
  }
  return result;
}

Object? _jsonValue(Object? value) {
  if (value is Map) return _jsonObject(value);
  if (value is List) {
    return <Object?>[for (final item in value) _jsonValue(item)];
  }
  return value;
}
