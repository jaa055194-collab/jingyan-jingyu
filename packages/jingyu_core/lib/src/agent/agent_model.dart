/// R3/G3c unified Agent model protocol types.
///
/// These types are the shared vocabulary between the official DSH Agent loop,
/// the local llama inference adapter and the BYOK direct online adapter. The
/// official runtime owns the Agent loop (planning, tool execution, approvals,
/// write-back); this layer only carries one model turn: a typed request in,
/// typed text/tool-call events or a structured turn result out.
///
/// Wire contract for the OpenAI-compatible online path (JSON shape):
///
/// ```json
/// {
///   "model": "…",
///   "stream": true,
///   "messages": [{"role": "system", "content": "…"}, …],
///   "tools": [{"type": "function", "function": {"name": "…", "parameters": {…}}}],
///   "tool_choice": "auto"
/// }
/// ```
///
/// The protocol codec (request encoding, response decoding, SSE aggregation and
/// tool-schema validation) lives in `agent_model_protocol.dart` and is exported
/// from `package:jingyu_core/agent_model.dart`.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'agent_preset_binding.dart' show AgentModelScope;

/// Which backend answers one model turn.
enum AgentModelBackend {
  local('local'),
  byok('byok');

  const AgentModelBackend(this.wire);

  final String wire;

  static AgentModelBackend parse(Object? value) {
    for (final backend in values) {
      if (backend.wire == value) return backend;
    }
    throw const FormatException('invalid_field: backend');
  }
}

/// Declared capabilities of one model route. A caller must never assume a
/// capability that is not explicitly declared here: the local 0.5B model, for
/// example, only supports greedy decoding with the Qwen Hermes tool template.
final class AgentModelCapabilities {
  AgentModelCapabilities({
    required this.text,
    required this.streaming,
    required this.toolCalls,
    required this.contextTokens,
    required this.maxOutputTokens,
    required this.template,
  }) {
    if (!text) throw const FormatException('invalid_field: capabilities.text');
    if (contextTokens < 256 || contextTokens > 262144) {
      throw const FormatException('invalid_field: capabilities.contextTokens');
    }
    if (maxOutputTokens < 1 || maxOutputTokens > contextTokens) {
      throw const FormatException(
        'invalid_field: capabilities.maxOutputTokens',
      );
    }
    if (!supportedTemplates.contains(template)) {
      throw const FormatException('invalid_field: capabilities.template');
    }
  }

  static const String openAiTemplate = 'openai-chat';
  static const String qwenToolTemplate = 'qwen25-hermes';
  static const Set<String> supportedTemplates = {
    openAiTemplate,
    qwenToolTemplate,
  };

  /// Whether the model can produce plain text.
  final bool text;

  /// Whether the model supports incremental output (native stream).
  final bool streaming;

  /// Whether the model supports structured tool calls and result back-fill.
  final bool toolCalls;

  /// Total model context window in tokens.
  final int contextTokens;

  /// Maximum output tokens for one turn.
  final int maxOutputTokens;

  /// Prompt/tool template id (`openai-chat` or `qwen25-hermes`).
  final String template;

  AgentModelCapabilities copyWith({
    bool? text,
    bool? streaming,
    bool? toolCalls,
    int? contextTokens,
    int? maxOutputTokens,
    String? template,
  }) => AgentModelCapabilities(
    text: text ?? this.text,
    streaming: streaming ?? this.streaming,
    toolCalls: toolCalls ?? this.toolCalls,
    contextTokens: contextTokens ?? this.contextTokens,
    maxOutputTokens: maxOutputTokens ?? this.maxOutputTokens,
    template: template ?? this.template,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'text': text,
    'streaming': streaming,
    'toolCalls': toolCalls,
    'contextTokens': contextTokens,
    'maxOutputTokens': maxOutputTokens,
    'template': template,
  };

  factory AgentModelCapabilities.fromJson(Object? raw) {
    if (raw is! Map) {
      throw const FormatException('invalid_field: capabilities');
    }
    final json = raw.cast<String, Object?>();
    _checkKeys(json, const {
      'text',
      'streaming',
      'toolCalls',
      'contextTokens',
      'maxOutputTokens',
      'template',
    }, 'capabilities');
    return AgentModelCapabilities(
      text: _requireBool(json['text'], 'capabilities.text'),
      streaming: _requireBool(json['streaming'], 'capabilities.streaming'),
      toolCalls: _requireBool(json['toolCalls'], 'capabilities.toolCalls'),
      contextTokens: _requireInt(
        json['contextTokens'],
        'capabilities.contextTokens',
      ),
      maxOutputTokens: _requireInt(
        json['maxOutputTokens'],
        'capabilities.maxOutputTokens',
      ),
      template: _requireString(json['template'], 'capabilities.template'),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is AgentModelCapabilities &&
      other.text == text &&
      other.streaming == streaming &&
      other.toolCalls == toolCalls &&
      other.contextTokens == contextTokens &&
      other.maxOutputTokens == maxOutputTokens &&
      other.template == template;

  @override
  int get hashCode => Object.hash(
    text,
    streaming,
    toolCalls,
    contextTokens,
    maxOutputTokens,
    template,
  );

  @override
  String toString() =>
      'AgentModelCapabilities(text: $text, streaming: $streaming, '
      'toolCalls: $toolCalls, contextTokens: $contextTokens, '
      'maxOutputTokens: $maxOutputTokens, template: $template)';
}

final RegExp _providerIdPattern = RegExp(r'^[A-Za-z0-9_.:-]{1,128}$');
final RegExp _modelIdPattern = RegExp(r'^[A-Za-z0-9_.:/@+-]{1,256}$');
final RegExp _credentialRefPattern = RegExp(
  r'^(ref|credential|provider-config):[A-Za-z0-9_.:/@+-]{1,200}$',
);

/// The selected model route for one `(owner, AI)` pair.
///
/// A route names the backend, the stable provider id, the model id, the
/// monotonically increasing [modelRevision] and the declared capabilities. For
/// an online (BYOK) route [credentialRef] is a controlled reference (for
/// example `provider-config:openai-main`); the plaintext credential is never
/// part of this record, the binding evidence, logs or exports, and is resolved
/// only inside the trusted on-device execution layer.
final class AgentModelRoute {
  AgentModelRoute({
    required this.backend,
    required this.providerId,
    required this.modelId,
    required this.modelRevision,
    required this.capabilities,
    this.credentialRef,
  }) {
    if (!_providerIdPattern.hasMatch(providerId)) {
      throw const FormatException('invalid_field: route.providerId');
    }
    if (!_modelIdPattern.hasMatch(modelId)) {
      throw const FormatException('invalid_field: route.modelId');
    }
    if (modelRevision < 1) {
      throw const FormatException('invalid_field: route.modelRevision');
    }
    switch (backend) {
      case AgentModelBackend.local:
        if (providerId != localProviderId) {
          throw const FormatException('invalid_field: route.providerId');
        }
        if (credentialRef != null) {
          throw const FormatException('invalid_field: route.credentialRef');
        }
      case AgentModelBackend.byok:
        if (credentialRef == null ||
            !_credentialRefPattern.hasMatch(credentialRef!)) {
          throw const FormatException('invalid_field: route.credentialRef');
        }
    }
  }

  /// Stable provider id of the on-device llama runtime.
  static const String localProviderId = 'local';

  /// Convenience constructor for an on-device llama route.
  factory AgentModelRoute.local({
    required String modelId,
    required int modelRevision,
    required AgentModelCapabilities capabilities,
  }) => AgentModelRoute(
    backend: AgentModelBackend.local,
    providerId: localProviderId,
    modelId: modelId,
    modelRevision: modelRevision,
    capabilities: capabilities,
  );

  /// Convenience constructor for an authorized online (BYOK) route.
  factory AgentModelRoute.byok({
    required String providerId,
    required String modelId,
    required int modelRevision,
    required AgentModelCapabilities capabilities,
    required String credentialRef,
  }) => AgentModelRoute(
    backend: AgentModelBackend.byok,
    providerId: providerId,
    modelId: modelId,
    modelRevision: modelRevision,
    capabilities: capabilities,
    credentialRef: credentialRef,
  );

  final AgentModelBackend backend;
  final String providerId;
  final String modelId;
  final int modelRevision;
  final AgentModelCapabilities capabilities;

  /// Controlled credential reference for [AgentModelBackend.byok]; always null
  /// for the on-device local backend.
  final String? credentialRef;

  bool get isLocal => backend == AgentModelBackend.local;

  AgentModelRoute copyWith({
    int? modelRevision,
    AgentModelCapabilities? capabilities,
    String? credentialRef,
    bool clearCredentialRef = false,
  }) => AgentModelRoute(
    backend: backend,
    providerId: providerId,
    modelId: modelId,
    modelRevision: modelRevision ?? this.modelRevision,
    capabilities: capabilities ?? this.capabilities,
    credentialRef: clearCredentialRef
        ? null
        : (credentialRef ?? this.credentialRef),
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'backend': backend.wire,
    'providerId': providerId,
    'modelId': modelId,
    'modelRevision': modelRevision,
    'capabilities': capabilities.toJson(),
    if (credentialRef != null) 'credentialRef': credentialRef,
  };

  factory AgentModelRoute.fromJson(Object? raw) {
    if (raw is! Map) {
      throw const FormatException('invalid_field: route');
    }
    final json = raw.cast<String, Object?>();
    _checkKeys(json, const {
      'backend',
      'providerId',
      'modelId',
      'modelRevision',
      'capabilities',
      'credentialRef',
    }, 'route');
    return AgentModelRoute(
      backend: AgentModelBackend.parse(json['backend']),
      providerId: _requireString(json['providerId'], 'route.providerId'),
      modelId: _requireString(json['modelId'], 'route.modelId'),
      modelRevision: _requireInt(json['modelRevision'], 'route.modelRevision'),
      capabilities: AgentModelCapabilities.fromJson(json['capabilities']),
      credentialRef: json['credentialRef'] == null
          ? null
          : _requireString(json['credentialRef'], 'route.credentialRef'),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is AgentModelRoute &&
      other.backend == backend &&
      other.providerId == providerId &&
      other.modelId == modelId &&
      other.modelRevision == modelRevision &&
      other.capabilities == capabilities &&
      other.credentialRef == credentialRef;

  @override
  int get hashCode => Object.hash(
    backend,
    providerId,
    modelId,
    modelRevision,
    capabilities,
    credentialRef,
  );

  @override
  String toString() =>
      'AgentModelRoute(${backend.wire}: $providerId/$modelId@$modelRevision)';
}

/// One authorized `(providerId, modelId)` pair.
typedef AgentModelPair = ({String providerId, String modelId});

/// The explicit `(providerId, modelId)` pairs carried by a restricted scope.
///
/// The wire `modelScope` carries two parallel lists; a pair is authorized only
/// when `providers[i]` and `models[i]` appear at the same index. Two
/// independent lists must never multiply into extra provider × model
/// combinations. A mismatched length yields no pairs (fail closed).
List<AgentModelPair> agentModelScopePairs(AgentModelScope scope) {
  if (scope.providers.length != scope.models.length) {
    return const <AgentModelPair>[];
  }
  return <AgentModelPair>[
    for (var i = 0; i < scope.providers.length; i++)
      (providerId: scope.providers[i], modelId: scope.models[i]),
  ];
}

/// Whether [scope] names at least one explicit authorized pair. An empty (or
/// malformed) restricted scope means "no model selected/authorized yet".
bool agentModelScopeHasExplicitAuthorization(AgentModelScope scope) =>
    agentModelScopePairs(scope).isNotEmpty;

/// Whether the exact route pair is authorized by [scope].
bool agentModelScopeAuthorizes(AgentModelScope scope, AgentModelRoute route) {
  for (final pair in agentModelScopePairs(scope)) {
    if (pair.providerId == route.providerId && pair.modelId == route.modelId) {
      return true;
    }
  }
  return false;
}

/// Canonical digest of the normalized model authorization scope: sorted,
/// de-duplicated `(providerId, modelId)` pairs plus `restricted: true`.
///
/// G3a's binding evidence includes this digest, so changing the authorized
/// pairs retires the old binding and allocates a new `authGeneration`. An empty
/// scope is still a stable digest (the pending-selection state).
String agentModelAuthorizationDigest(AgentModelScope scope) {
  final pairs = agentModelScopePairs(scope).toSet().toList()
    ..sort((a, b) {
      final provider = a.providerId.compareTo(b.providerId);
      return provider != 0 ? provider : a.modelId.compareTo(b.modelId);
    });
  final canonical = jsonEncode(<String, Object?>{
    'pairs': <Object?>[
      for (final pair in pairs) <String>[pair.providerId, pair.modelId],
    ],
    'restricted': true,
  });
  return sha256.convert(utf8.encode(canonical)).toString();
}

/// Tool schema validation keyword subset. Unknown keywords are rejected rather
/// than silently ignored so a plugin cannot smuggle unchecked constraints.
const Set<String> agentToolSchemaKeys = {
  'type',
  'properties',
  'required',
  'additionalProperties',
  'items',
  'description',
  'title',
};

const Set<String> agentToolSchemaTypes = {
  'object',
  'array',
  'string',
  'number',
  'integer',
  'boolean',
  'null',
};

/// Validates a deliberately small, deterministic JSON Schema subset.
/// Throws [FormatException] on any unsupported or malformed construct.
void validateAgentModelToolSchema(Map<String, Object?> schema) {
  _validateSchema(schema, 0);
}

void _validateSchema(Map<String, Object?> schema, int depth) {
  if (depth > 16) throw const FormatException('invalid tool schema depth');
  for (final key in schema.keys) {
    if (!agentToolSchemaKeys.contains(key)) {
      throw const FormatException('unsupported tool schema keyword');
    }
  }
  final type = schema['type'];
  if (type != null &&
      (type is! String || !agentToolSchemaTypes.contains(type))) {
    throw const FormatException('invalid tool schema type');
  }
  for (final key in const ['description', 'title']) {
    final value = schema[key];
    if (value != null && (value is! String || value.length > 4096)) {
      throw const FormatException('invalid tool schema annotation');
    }
  }
  final properties = schema['properties'];
  final required = schema['required'];
  final additional = schema['additionalProperties'];
  final items = schema['items'];
  if (properties != null) {
    if (type != null && type != 'object') {
      throw const FormatException('invalid tool schema properties');
    }
    if (properties is! Map<String, Object?>) {
      throw const FormatException('invalid tool schema properties');
    }
    if (properties.length > 128) {
      throw const FormatException('invalid tool schema properties');
    }
    for (final entry in properties.entries) {
      if (entry.key.isEmpty || entry.key.length > 256) {
        throw const FormatException('invalid tool schema property name');
      }
      final child = entry.value;
      if (child is! Map<String, Object?>) {
        throw const FormatException('invalid tool schema property');
      }
      _validateSchema(child, depth + 1);
    }
  }
  if (required != null) {
    if (type != null && type != 'object') {
      throw const FormatException('invalid tool schema required');
    }
    if (required is! List<Object?> || required.length > 128) {
      throw const FormatException('invalid tool schema required');
    }
    final names = <String>{};
    for (final name in required) {
      if (name is! String || !names.add(name)) {
        throw const FormatException('invalid tool schema required');
      }
      if (properties is Map<String, Object?> && !properties.containsKey(name)) {
        throw const FormatException('invalid tool schema required');
      }
    }
  }
  if (additional != null) {
    if ((type != null && type != 'object') || additional is! bool) {
      throw const FormatException('invalid tool schema additionalProperties');
    }
  }
  if (items != null) {
    if (type != 'array' || items is! Map<String, Object?>) {
      throw const FormatException('invalid tool schema items');
    }
    _validateSchema(items, depth + 1);
  }
}

/// Validates decoded tool arguments against a schema accepted by
/// [validateAgentModelToolSchema]. Throws [FormatException] on mismatch.
void validateAgentModelToolArguments(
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
  if (depth > 16) throw const FormatException('tool arguments too deep');
  final type = schema['type'] as String?;
  if (type == null) {
    // An empty schema accepts any JSON value. A schema with object keywords
    // but no explicit type still receives deterministic object validation.
    if (!schema.keys.any(
      const ['properties', 'required', 'additionalProperties'].contains,
    )) {
      return;
    }
  }
  final effectiveType = type ?? 'object';
  switch (effectiveType) {
    case 'object':
      if (value is! Map<String, Object?>) {
        throw const FormatException('tool arguments must be an object');
      }
      final properties =
          schema['properties'] as Map<String, Object?>? ??
          const <String, Object?>{};
      final required = schema['required'] as List<Object?>? ?? const [];
      for (final name in required) {
        if (!value.containsKey(name)) {
          throw const FormatException('tool arguments missing required field');
        }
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
          throw const FormatException('tool arguments have unknown field');
        }
      }
    case 'array':
      if (value is! List<Object?>) {
        throw const FormatException('tool arguments must be an array');
      }
      final items = schema['items'] as Map<String, Object?>?;
      if (items != null) {
        for (final item in value) {
          _validateSchemaValue(items, item, depth + 1);
        }
      }
    case 'string':
      if (value is! String) {
        throw const FormatException('tool arguments must be a string');
      }
    case 'number':
      if (value is! num || value is double && !value.isFinite) {
        throw const FormatException('tool arguments must be a number');
      }
    case 'integer':
      if (value is! int) {
        throw const FormatException('tool arguments must be an integer');
      }
    case 'boolean':
      if (value is! bool) {
        throw const FormatException('tool arguments must be a boolean');
      }
    case 'null':
      if (value != null) {
        throw const FormatException('tool arguments must be null');
      }
  }
}

/// One message in an Agent model request.
///
/// * `system` / `user`: plain text.
/// * `assistant`: text and/or structured [toolCalls].
/// * `tool`: the result of one tool call, paired by [toolCallId].
final class AgentModelMessage {
  AgentModelMessage._({
    required this.role,
    required this.content,
    List<AgentToolCall>? toolCalls,
    this.toolCallId,
    this.name,
  }) : toolCalls = List<AgentToolCall>.unmodifiable(
         toolCalls ?? const <AgentToolCall>[],
       ) {
    final callId = toolCallId;
    if (content.contains('\u0000')) {
      throw const FormatException('invalid_field: message.content');
    }
    if (utf8.encode(content).length > agentModelMaxToolResultBytes &&
        role == 'tool') {
      throw const FormatException('invalid_field: message.content');
    }
    switch (role) {
      case 'system':
      case 'user':
        if (this.toolCalls.isNotEmpty || callId != null || name != null) {
          throw const FormatException('invalid_field: message');
        }
      case 'assistant':
        if (callId != null || name != null) {
          throw const FormatException('invalid_field: message');
        }
        if (this.toolCalls.isEmpty && content.trim().isEmpty) {
          throw const FormatException('invalid_field: message.content');
        }
        if (this.toolCalls.length > agentModelMaxToolCalls) {
          throw const FormatException('invalid_field: message.toolCalls');
        }
        final ids = <String>{};
        for (final call in this.toolCalls) {
          if (!ids.add(call.id)) {
            throw const FormatException('invalid_field: message.toolCalls');
          }
        }
      case 'tool':
        if (callId == null || callId.isEmpty) {
          throw const FormatException('invalid_field: message.toolCallId');
        }
        if (this.toolCalls.isNotEmpty) {
          throw const FormatException('invalid_field: message');
        }
        if (name != null && !agentToolNamePattern.hasMatch(name!)) {
          throw const FormatException('invalid_field: message.name');
        }
      default:
        throw const FormatException('invalid_field: message.role');
    }
  }

  factory AgentModelMessage.system(String content) =>
      AgentModelMessage._(role: 'system', content: content);

  factory AgentModelMessage.user(String content) =>
      AgentModelMessage._(role: 'user', content: content);

  factory AgentModelMessage.assistant(
    String content, {
    List<AgentToolCall> toolCalls = const <AgentToolCall>[],
  }) => AgentModelMessage._(
    role: 'assistant',
    content: content,
    toolCalls: toolCalls,
  );

  factory AgentModelMessage.tool({
    required String toolCallId,
    required String content,
    String? name,
  }) => AgentModelMessage._(
    role: 'tool',
    content: content,
    toolCallId: toolCallId,
    name: name,
  );

  final String role;
  final String content;
  final List<AgentToolCall> toolCalls;
  final String? toolCallId;
  final String? name;

  bool get isTool => role == 'tool';

  Map<String, Object?> toJson() => <String, Object?>{
    'role': role,
    'content': content,
    if (toolCalls.isNotEmpty)
      'tool_calls': <Object?>[for (final call in toolCalls) call.toWire()],
    if (toolCallId != null) 'tool_call_id': toolCallId,
    if (name != null) 'name': name,
  };

  @override
  bool operator ==(Object other) =>
      other is AgentModelMessage &&
      other.role == role &&
      other.content == content &&
      _listEquals(other.toolCalls, toolCalls) &&
      other.toolCallId == toolCallId &&
      other.name == name;

  @override
  int get hashCode =>
      Object.hash(role, content, Object.hashAll(toolCalls), toolCallId, name);
}

final RegExp agentToolNamePattern = RegExp(r'^[A-Za-z0-9_.-]{1,128}$');

/// A trusted tool declaration projected to the model as an OpenAI function.
/// The schema is untrusted plugin metadata, never an authorization grant.
final class AgentModelTool {
  AgentModelTool({
    required this.name,
    this.description,
    Map<String, Object?> inputSchema = const <String, Object?>{},
  }) : inputSchema = Map<String, Object?>.unmodifiable(inputSchema) {
    if (!agentToolNamePattern.hasMatch(name)) {
      throw const FormatException('invalid_field: tool.name');
    }
    if (description != null &&
        (description!.length > 4096 || description!.contains('\u0000'))) {
      throw const FormatException('invalid_field: tool.description');
    }
    validateAgentModelToolSchema(this.inputSchema);
    final encoded = jsonEncode(this.inputSchema);
    if (utf8.encode(encoded).length > 64 * 1024) {
      throw const FormatException('invalid_field: tool.inputSchema');
    }
  }

  final String name;
  final String? description;
  final Map<String, Object?> inputSchema;

  Map<String, Object?> toWire() => <String, Object?>{
    'type': 'function',
    'function': <String, Object?>{
      'name': name,
      if (description != null) 'description': description,
      'parameters': inputSchema,
    },
  };

  @override
  bool operator ==(Object other) =>
      other is AgentModelTool &&
      other.name == name &&
      other.description == description &&
      _deepEquals(other.inputSchema, inputSchema);

  @override
  int get hashCode => Object.hash(name, description);
}

/// One completed model tool call. [argumentsJson] is always a complete JSON
/// object: truncated fragments never become an [AgentToolCall].
final class AgentToolCall {
  AgentToolCall({
    required this.id,
    required this.name,
    required this.argumentsJson,
    this.index,
  }) {
    if (id.isEmpty ||
        id.length > 256 ||
        id.codeUnits.any((unit) => unit < 0x20 || unit == 0x7f)) {
      throw const FormatException('invalid_field: toolCall.id');
    }
    if (!agentToolNamePattern.hasMatch(name)) {
      throw const FormatException('invalid_field: toolCall.name');
    }
    if (utf8.encode(argumentsJson).length > agentModelMaxToolResultBytes) {
      throw const FormatException('invalid_field: toolCall.arguments');
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(argumentsJson);
    } on FormatException {
      throw const FormatException('invalid_field: toolCall.arguments');
    }
    if (decoded is! Map) {
      throw const FormatException('invalid_field: toolCall.arguments');
    }
    if (index != null && (index! < 0 || index! >= agentModelMaxToolCalls)) {
      throw const FormatException('invalid_field: toolCall.index');
    }
  }

  final String id;
  final String name;
  final String argumentsJson;

  /// Stream aggregation index when produced from a streaming response.
  final int? index;

  Map<String, Object?> arguments() {
    final decoded = jsonDecode(argumentsJson);
    if (decoded is! Map) {
      throw const FormatException('invalid_field: toolCall.arguments');
    }
    return decoded.cast<String, Object?>();
  }

  Map<String, Object?> toWire() => <String, Object?>{
    'id': id,
    'type': 'function',
    'function': <String, Object?>{'name': name, 'arguments': argumentsJson},
  };

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'name': name,
    'argumentsJson': argumentsJson,
    if (index != null) 'index': index,
  };

  factory AgentToolCall.fromJson(Object? raw) {
    if (raw is! Map) {
      throw const FormatException('invalid_field: toolCall');
    }
    final json = raw.cast<String, Object?>();
    _checkKeys(json, const {
      'id',
      'name',
      'argumentsJson',
      'index',
    }, 'toolCall');
    return AgentToolCall(
      id: _requireString(json['id'], 'toolCall.id'),
      name: _requireString(json['name'], 'toolCall.name'),
      argumentsJson: _requireString(
        json['argumentsJson'],
        'toolCall.argumentsJson',
      ),
      index: json['index'] == null
          ? null
          : _requireInt(json['index'], 'toolCall.index'),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is AgentToolCall &&
      other.id == id &&
      other.name == name &&
      other.argumentsJson == argumentsJson &&
      other.index == index;

  @override
  int get hashCode => Object.hash(id, name, argumentsJson, index);

  @override
  String toString() =>
      'AgentToolCall($name#${id.length > 8 ? id.substring(0, 8) : id})';
}

/// A structured tool result ready for back-fill as a `role: tool` message.
///
/// [executionKind] separates real tool executions (`real`) from test/fixture
/// receipts (`synthetic`); synthetic receipts must never be presented as real
/// execution evidence.
final class AgentToolResult {
  AgentToolResult({
    required this.toolCallId,
    required this.content,
    this.name,
    this.executionKind = executionKindReal,
    this.isError = false,
  }) {
    if (toolCallId.isEmpty ||
        toolCallId.length > 256 ||
        toolCallId.codeUnits.any((unit) => unit < 0x20 || unit == 0x7f)) {
      throw const FormatException('invalid_field: toolResult.toolCallId');
    }
    if (name != null && !agentToolNamePattern.hasMatch(name!)) {
      throw const FormatException('invalid_field: toolResult.name');
    }
    if (content.contains('\u0000') ||
        utf8.encode(content).length > agentModelMaxToolResultBytes) {
      throw const FormatException('invalid_field: toolResult.content');
    }
    if (executionKind != executionKindReal &&
        executionKind != executionKindSynthetic) {
      throw const FormatException('invalid_field: toolResult.executionKind');
    }
  }

  static const String executionKindReal = 'real';
  static const String executionKindSynthetic = 'synthetic';

  final String toolCallId;
  final String? name;
  final String content;
  final String executionKind;
  final bool isError;

  bool get isSynthetic => executionKind == executionKindSynthetic;

  /// Back-fills as a `role: tool` message paired by [toolCallId]. [name] is
  /// carried as optional metadata (see the tool-result back-fill protocol
  /// sample in `packages/jingyu_core/test/fixtures/agent_model/`).
  AgentModelMessage toMessage() => AgentModelMessage.tool(
    toolCallId: toolCallId,
    content: content,
    name: name,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'toolCallId': toolCallId,
    if (name != null) 'name': name,
    'content': content,
    'executionKind': executionKind,
    'isError': isError,
  };

  factory AgentToolResult.fromJson(Object? raw) {
    if (raw is! Map) {
      throw const FormatException('invalid_field: toolResult');
    }
    final json = raw.cast<String, Object?>();
    _checkKeys(json, const {
      'toolCallId',
      'name',
      'content',
      'executionKind',
      'isError',
    }, 'toolResult');
    return AgentToolResult(
      toolCallId: _requireString(json['toolCallId'], 'toolResult.toolCallId'),
      name: json['name'] == null
          ? null
          : _requireString(json['name'], 'toolResult.name'),
      content: _requireString(json['content'], 'toolResult.content'),
      executionKind: json['executionKind'] == null
          ? executionKindReal
          : _requireString(json['executionKind'], 'toolResult.executionKind'),
      isError: json['isError'] == null
          ? false
          : _requireBool(json['isError'], 'toolResult.isError'),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is AgentToolResult &&
      other.toolCallId == toolCallId &&
      other.name == name &&
      other.content == content &&
      other.executionKind == executionKind &&
      other.isError == isError;

  @override
  int get hashCode =>
      Object.hash(toolCallId, name, content, executionKind, isError);
}

/// One typed turn request to a model backend.
final class AgentModelRequest {
  AgentModelRequest({
    required this.model,
    required List<AgentModelMessage> messages,
    List<AgentModelTool> tools = const <AgentModelTool>[],
    this.toolChoice = 'auto',
    this.maxOutputTokens = 512,
    this.stream = false,
    this.temperature = 0,
  }) : messages = List<AgentModelMessage>.unmodifiable(messages),
       tools = List<AgentModelTool>.unmodifiable(tools) {
    if (!_modelIdPattern.hasMatch(model)) {
      throw const FormatException('invalid_field: request.model');
    }
    if (this.messages.isEmpty || this.messages.length > agentModelMaxTurns) {
      throw const FormatException('invalid_field: request.messages');
    }
    if (this.tools.length > agentModelMaxTools) {
      throw const FormatException('invalid_field: request.tools');
    }
    final names = <String>{};
    for (final tool in this.tools) {
      if (!names.add(tool.name.toLowerCase())) {
        throw const FormatException('invalid_field: request.tools');
      }
    }
    if (!const {'auto', 'none', 'required'}.contains(toolChoice)) {
      throw const FormatException('invalid_field: request.toolChoice');
    }
    if (maxOutputTokens < 1 || maxOutputTokens > 8192) {
      throw const FormatException('invalid_field: request.maxOutputTokens');
    }
    if (temperature.isNaN ||
        temperature.isInfinite ||
        temperature < 0 ||
        temperature > 2) {
      throw const FormatException('invalid_field: request.temperature');
    }
    var units = 0;
    for (final message in this.messages) {
      units += message.content.length;
      for (final call in message.toolCalls) {
        units += call.argumentsJson.length;
      }
      if (units > agentModelMaxContentUnits) {
        throw const FormatException('invalid_field: request.messages');
      }
    }
  }

  final String model;
  final List<AgentModelMessage> messages;
  final List<AgentModelTool> tools;
  final String toolChoice;
  final int maxOutputTokens;
  final bool stream;
  final double temperature;

  AgentModelRequest copyWith({
    String? model,
    List<AgentModelMessage>? messages,
    List<AgentModelTool>? tools,
    String? toolChoice,
    int? maxOutputTokens,
    bool? stream,
    double? temperature,
  }) => AgentModelRequest(
    model: model ?? this.model,
    messages: messages ?? this.messages,
    tools: tools ?? this.tools,
    toolChoice: toolChoice ?? this.toolChoice,
    maxOutputTokens: maxOutputTokens ?? this.maxOutputTokens,
    stream: stream ?? this.stream,
    temperature: temperature ?? this.temperature,
  );
}

final class AgentModelUsage {
  AgentModelUsage({
    this.promptTokens,
    this.completionTokens,
    this.totalTokens,
  }) {
    for (final value in [promptTokens, completionTokens, totalTokens]) {
      if (value != null && value < 0) {
        throw const FormatException('invalid_field: usage');
      }
    }
  }

  final int? promptTokens;
  final int? completionTokens;
  final int? totalTokens;

  Map<String, Object?> toJson() => <String, Object?>{
    if (promptTokens != null) 'promptTokens': promptTokens,
    if (completionTokens != null) 'completionTokens': completionTokens,
    if (totalTokens != null) 'totalTokens': totalTokens,
  };

  factory AgentModelUsage.fromJson(Object? raw) {
    if (raw is! Map) {
      throw const FormatException('invalid_field: usage');
    }
    final json = raw.cast<String, Object?>();
    _checkKeys(json, const {
      'promptTokens',
      'completionTokens',
      'totalTokens',
    }, 'usage');
    int? read(Object? value) {
      if (value == null) return null;
      if (value is! int || value < 0) {
        throw const FormatException('invalid_field: usage');
      }
      return value;
    }

    return AgentModelUsage(
      promptTokens: read(json['promptTokens']),
      completionTokens: read(json['completionTokens']),
      totalTokens: read(json['totalTokens']),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is AgentModelUsage &&
      other.promptTokens == promptTokens &&
      other.completionTokens == completionTokens &&
      other.totalTokens == totalTokens;

  @override
  int get hashCode => Object.hash(promptTokens, completionTokens, totalTokens);
}

/// Why one model turn ended. `stop` and `toolCalls` are the only complete
/// success outcomes; `length` and `contentFilter` are explicit incomplete
/// outcomes; `cancelled`/`error` are explicit failures.
enum AgentModelFinishReason {
  stop('stop'),
  toolCalls('tool_calls'),
  length('length'),
  contentFilter('content_filter'),
  cancelled('cancelled'),
  error('error');

  const AgentModelFinishReason(this.wire);

  final String wire;
}

/// Sanitized failure category. Details never carry prompts, credentials,
/// tool arguments or transport bodies.
enum AgentModelFailure {
  invalidInput,
  invalidResponse,
  truncated,
  cancelled,
  timeout,
  rejected,
  unavailable,
  unsupported,
  staleAuthorization,
  staleModelRevision,
  staleRuntimeGeneration,
  modelNotAuthorized,
  budgetExceeded,
  toolUnregistered,
  toolArgumentsInvalid,
  toolFailed,
  revoked,
}

/// Sanitized model-layer exception. [code] is a short machine-readable token;
/// [message] must never contain prompts, secrets or provider bodies.
final class AgentModelException implements Exception {
  const AgentModelException(this.kind, {this.code});

  final AgentModelFailure kind;
  final String? code;

  @override
  String toString() =>
      'AgentModelException(${kind.name}${code == null ? '' : ':$code'})';
}

/// Result of one completed model turn.
final class AgentModelTurnResult {
  AgentModelTurnResult({
    required this.text,
    List<AgentToolCall> toolCalls = const <AgentToolCall>[],
    required this.finishReason,
    this.usage,
  }) : toolCalls = List<AgentToolCall>.unmodifiable(toolCalls) {
    if (text.contains('\u0000') || text.length > agentModelMaxContentUnits) {
      throw const FormatException('invalid_field: result.text');
    }
    if (toolCalls.length > agentModelMaxToolCalls) {
      throw const FormatException('invalid_field: result.toolCalls');
    }
    final ids = <String>{};
    for (final call in this.toolCalls) {
      if (!ids.add(call.id)) {
        throw const FormatException('invalid_field: result.toolCalls');
      }
    }
    if (finishReason == AgentModelFinishReason.stop &&
        this.toolCalls.isNotEmpty) {
      throw const FormatException('invalid_field: result.finishReason');
    }
    if (finishReason == AgentModelFinishReason.toolCalls &&
        this.toolCalls.isEmpty) {
      throw const FormatException('invalid_field: result.finishReason');
    }
    if ((finishReason == AgentModelFinishReason.length ||
            finishReason == AgentModelFinishReason.contentFilter ||
            finishReason == AgentModelFinishReason.cancelled ||
            finishReason == AgentModelFinishReason.error) &&
        this.toolCalls.isNotEmpty) {
      throw const FormatException('invalid_field: result.finishReason');
    }
  }

  final String text;
  final List<AgentToolCall> toolCalls;
  final AgentModelFinishReason finishReason;
  final AgentModelUsage? usage;

  bool get hasToolCalls => toolCalls.isNotEmpty;

  /// True only for a complete final answer or a complete tool-call request.
  bool get isComplete =>
      finishReason == AgentModelFinishReason.stop ||
      finishReason == AgentModelFinishReason.toolCalls;

  Map<String, Object?> toJson() => <String, Object?>{
    'text': text,
    'toolCalls': <Object?>[for (final call in toolCalls) call.toJson()],
    'finishReason': finishReason.wire,
    if (usage != null) 'usage': usage!.toJson(),
  };
}

/// One event emitted by a streaming model turn.
sealed class AgentModelEvent {
  const AgentModelEvent();
}

final class AgentModelTextDelta extends AgentModelEvent {
  const AgentModelTextDelta(this.delta);

  final String delta;
}

final class AgentModelToolCallDelta extends AgentModelEvent {
  const AgentModelToolCallDelta({
    required this.index,
    this.id,
    this.name,
    this.argumentsDelta = '',
  });

  final int index;
  final String? id;
  final String? name;
  final String argumentsDelta;
}

final class AgentModelUsageEvent extends AgentModelEvent {
  const AgentModelUsageEvent(this.usage);

  final AgentModelUsage usage;
}

/// Terminal success event emitted after a complete turn.
final class AgentModelCompleted extends AgentModelEvent {
  const AgentModelCompleted(this.result);

  final AgentModelTurnResult result;
}

/// Terminal failure event with a sanitized category.
final class AgentModelFailed extends AgentModelEvent {
  const AgentModelFailed(this.failure, {this.finishReason, this.code});

  final AgentModelFailure failure;
  final AgentModelFinishReason? finishReason;
  final String? code;
}

/// Terminal cancellation event. A cancelled turn never produces
/// [AgentModelCompleted].
final class AgentModelCancelled extends AgentModelEvent {
  const AgentModelCancelled();
}

// ---------------------------------------------------------------------------
// Shared limits
// ---------------------------------------------------------------------------

const int agentModelMaxRequestBytes = 1024 * 1024;
const int agentModelMaxContentUnits = 256 * 1024;
const int agentModelMaxTurns = 128;
const int agentModelMaxTools = 32;
const int agentModelMaxToolCalls = 16;
const int agentModelMaxToolResultBytes = 64 * 1024;

// ---------------------------------------------------------------------------
// Small strict-JSON helpers (kept local so this library has no extra imports)
// ---------------------------------------------------------------------------

void _checkKeys(Map<String, Object?> json, Set<String> allowed, String field) {
  for (final key in json.keys) {
    if (!allowed.contains(key)) {
      throw FormatException('invalid_field: $field.$key');
    }
  }
}

bool _requireBool(Object? value, String field) {
  if (value is! bool) throw FormatException('invalid_field: $field');
  return value;
}

int _requireInt(Object? value, String field) {
  if (value is! int) throw FormatException('invalid_field: $field');
  return value;
}

String _requireString(Object? value, String field) {
  if (value is! String) throw FormatException('invalid_field: $field');
  return value;
}

bool _listEquals<T>(List<T> a, List<T> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

bool _deepEquals(Object? a, Object? b) {
  if (identical(a, b)) return true;
  if (a is Map && b is Map) {
    if (a.length != b.length) return false;
    for (final key in a.keys) {
      if (!b.containsKey(key) || !_deepEquals(a[key], b[key])) return false;
    }
    return true;
  }
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!_deepEquals(a[i], b[i])) return false;
    }
    return true;
  }
  return a == b;
}
