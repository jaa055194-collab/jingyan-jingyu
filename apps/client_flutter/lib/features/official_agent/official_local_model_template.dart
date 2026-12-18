/// R3/G3c local model template adapter for `qwen2.5-0.5b-q4km`
/// (Qwen2.5-0.5B-Instruct, ChatML + Hermes-style tool markup).
///
/// This library is the pure-Dart half of the on-device model path:
/// * [Qwen25HermesTemplate] renders a typed [AgentModelRequest] into the
///   ChatML/Hermes prompt used by the model's official `chat_template`
///   (`tokenizer_config.json`, SHA-256 [qwen25OfficialChatTemplateSha256]).
///   It emits `LocalModelMessage`s so the existing
///   `formatLocalChatMl`/`LlamaLocalModelEngine.streamChat` path adds the
///   ChatML framing; [Qwen25HermesTemplate.renderPrompt] returns the exact
///   prompt string the engine sends.
/// * [Qwen25HermesOutputFilter] scans streamed model output, emits only safe
///   visible text outside `<tool_call>` blocks (tolerating tags split across
///   chunks) and buffers complete tool-call blocks.
/// * [finalizeQwen25HermesTurn] validates the buffered blocks against the
///   registered tools/JSON Schema, assigns stable call IDs through
///   [OfficialLocalToolCallLedger] and decides `stop` / `tool_calls` /
///   `length` / explicit failure.
///
/// Deviations from the raw Jinja template (deliberate, security):
/// * The official template interpolates persona/user/tool text verbatim. Here
///   untrusted content is neutralised so it cannot break out of its role:
///   every `<|` ChatML special-token prefix becomes `< |` and the literal tool
///   markup tags (`<tool_call>`, `</tool_call>`, `<tool_response>`,
///   `</tool_response>`, `<tools>`, `</tools>`) get a space after `<`. Braces
///   and JSON stay literal. Normal content renders byte-identically to the
///   official template rendered by transformers (whose `tojson` filter is
///   Python `json.dumps(ensure_ascii=False)` with insertion order and default
///   `, ` / `: ` separators).
/// * `arguments` in `<tool_call>` blocks must be a JSON object and the call
///   envelope must carry a registered tool name; truncated or malformed markup
///   never becomes an [AgentToolCall].
library;

import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/agent_model.dart';

import '../model_center/android_local_model_engine.dart'
    show LocalModelMessage, formatLocalChatMl;

/// Template id declared on the local route's capabilities.
const String qwen25HermesTemplateId = AgentModelCapabilities.qwenToolTemplate;

/// SHA-256 of the official `chat_template` string from the
/// Qwen2.5-0.5B-Instruct `tokenizer_config.json` (the pinned model revision in
/// `local_model_catalog.dart`). Evidence records this digest; the raw template
/// is not copied into the repository.
const String qwen25OfficialChatTemplateSha256 =
    'cd8e9439f0570856fd70470bf8889ebd8b5d1107207f67a5efb46e342330527f';

/// Fallback system prompt used by the official Qwen2.5 template when the
/// conversation has no leading system message.
const String qwen25DefaultSystemPrompt =
    'You are Qwen, created by Alibaba Cloud. You are a helpful assistant.';

/// Instruction paragraph of the official `# Tools` system block.
const String qwen25ToolsInstruction =
    'You may call one or more functions to assist with the user query.\n\n'
    'You are provided with function signatures within <tools></tools> XML '
    'tags:';

/// Format reminder appended after the `<tools>` block.
const String qwen25ToolCallReminder =
    'For each function call, return a json object with function name and '
    'arguments within <tool_call></tool_call> XML tags:\n'
    '<tool_call>\n'
    '{"name": <function-name>, "arguments": <args-json-object>}\n'
    '</tool_call>';

/// Stop markers honoured in model output. EOS of Qwen2.5 is `<|im_end|>`;
/// `<|endoftext|>` is accepted as the base-model EOS.
const List<String> qwen25StopMarkers = <String>['<|im_end|>', '<|endoftext|>'];

/// Literal tool markup tags neutralised inside untrusted text.
const List<String> _neutralisedTags = <String>[
  'tool_call',
  '/tool_call',
  'tool_response',
  '/tool_response',
  'tools',
  '/tools',
];

/// Neutralises untrusted text (persona/system, user, assistant text, tool
/// results and tool schemas) so it cannot open/close a ChatML role or forge
/// Hermes tool markup. Braces and JSON remain literal.
///
/// The `<|` replacement matches `formatLocalChatMl`'s own invariant, so the
/// rendered prompt is identical whether or not the engine repeats it.
String qwen25NeutraliseText(String text) {
  var out = text.replaceAll('<|', '< |');
  for (final tag in _neutralisedTags) {
    out = out.replaceAll('<$tag>', '< $tag>');
  }
  return out;
}

/// Python `json.dumps(value, ensure_ascii=False)`-compatible JSON rendering
/// (insertion order, default `, ` and `: ` separators, non-ASCII kept raw).
/// This mirrors the `tojson` filter transformers installs for chat templates,
/// which is what the Qwen2.5 template uses for tool definitions and call
/// arguments.
String qwen25JsonDumps(Object? value) {
  final out = StringBuffer();
  _writeQwenJson(out, value);
  return out.toString();
}

void _writeQwenJson(StringBuffer out, Object? value) {
  if (value == null) {
    out.write('null');
    return;
  }
  if (value is bool) {
    out.write(value ? 'true' : 'false');
    return;
  }
  if (value is int) {
    out.write(value);
    return;
  }
  if (value is double) {
    if (!value.isFinite) {
      throw const FormatException('non-finite number');
    }
    out.write(value.toString());
    return;
  }
  if (value is String) {
    _writeQwenJsonString(out, value);
    return;
  }
  if (value is List) {
    out.write('[');
    for (var i = 0; i < value.length; i++) {
      if (i > 0) out.write(', ');
      _writeQwenJson(out, value[i]);
    }
    out.write(']');
    return;
  }
  if (value is Map) {
    out.write('{');
    var first = true;
    for (final entry in value.entries) {
      final key = entry.key;
      if (key is! String) {
        throw const FormatException('non-string json key');
      }
      if (!first) out.write(', ');
      first = false;
      _writeQwenJsonString(out, key);
      out.write(': ');
      _writeQwenJson(out, entry.value);
    }
    out.write('}');
    return;
  }
  throw const FormatException('unsupported json value');
}

void _writeQwenJsonString(StringBuffer out, String value) {
  out.write('"');
  for (final unit in value.codeUnits) {
    switch (unit) {
      case 0x22:
        out.write(r'\"');
      case 0x5c:
        out.write(r'\\');
      case 0x08:
        out.write(r'\b');
      case 0x0c:
        out.write(r'\f');
      case 0x0a:
        out.write(r'\n');
      case 0x0d:
        out.write(r'\r');
      case 0x09:
        out.write(r'\t');
      default:
        if (unit < 0x20) {
          out.write('\\u${unit.toRadixString(16).padLeft(4, '0')}');
        } else {
          out.writeCharCode(unit);
        }
    }
  }
  out.write('"');
}

/// Qwen2.5-0.5B-Instruct ChatML/Hermes renderer.
///
/// The rendered message list is designed to be passed to
/// `LlamaLocalModelEngine.streamChat`; the engine's `formatLocalChatMl` adds
/// the `<|im_start|>role\n…<|im_end|>\n` framing, so
/// `renderPrompt(request) == formatLocalChatMl(renderEngineMessages(request))`.
final class Qwen25HermesTemplate {
  const Qwen25HermesTemplate({
    this.defaultSystemPrompt = qwen25DefaultSystemPrompt,
  });

  final String defaultSystemPrompt;

  /// Renders one tool definition exactly as the official template's
  /// `tool | tojson` would render `{name, description?, parameters}`.
  String toolDeclarationJson(AgentModelTool tool) => qwen25NeutraliseText(
    qwen25JsonDumps(<String, Object?>{
      'name': tool.name,
      if (tool.description != null) 'description': tool.description,
      'parameters': tool.inputSchema,
    }),
  );

  /// Full ChatML prompt for [request], including the generation prompt.
  String renderPrompt(AgentModelRequest request) =>
      formatLocalChatMl(renderEngineMessages(request));

  /// Engine messages whose `formatLocalChatMl` output is the exact prompt.
  ///
  /// Throws [AgentModelException] (`invalidInput`) for back-fill that cannot be
  /// paired by `tool_call_id` (`tool_result_unpaired`,
  /// `tool_result_duplicate`, `tool_result_name_mismatch`) or for an empty
  /// user/system message the engine would reject (`empty_message_content`).
  List<LocalModelMessage> renderEngineMessages(AgentModelRequest request) {
    final messages = request.messages;
    final first = messages.first;
    final hasTools = request.tools.isNotEmpty;
    final out = <LocalModelMessage>[];

    if (hasTools) {
      final block = StringBuffer();
      block.write(
        qwen25NeutraliseText(
          first.role == 'system' ? first.content : defaultSystemPrompt,
        ),
      );
      block.write('\n\n# Tools\n\n');
      block.write(qwen25ToolsInstruction);
      block.write('\n<tools>');
      for (final tool in request.tools) {
        block.write('\n');
        block.write(toolDeclarationJson(tool));
      }
      block.write('\n</tools>\n\n');
      block.write(qwen25ToolCallReminder);
      out.add(LocalModelMessage(role: 'system', content: block.toString()));
    } else {
      final system = qwen25NeutraliseText(
        first.role == 'system' ? first.content : defaultSystemPrompt,
      );
      if (system.trim().isEmpty) {
        throw const AgentModelException(
          AgentModelFailure.invalidInput,
          code: 'empty_message_content',
        );
      }
      out.add(LocalModelMessage(role: 'system', content: system));
    }

    var index = first.role == 'system' ? 1 : 0;
    while (index < messages.length) {
      final message = messages[index];
      switch (message.role) {
        case 'system':
        case 'user':
          final content = qwen25NeutraliseText(message.content);
          if (content.trim().isEmpty) {
            throw const AgentModelException(
              AgentModelFailure.invalidInput,
              code: 'empty_message_content',
            );
          }
          out.add(LocalModelMessage(role: message.role, content: content));
          index += 1;
        case 'assistant':
          final content = _renderAssistant(message);
          out.add(LocalModelMessage(role: 'assistant', content: content));
          var next = index + 1;
          while (next < messages.length && messages[next].role == 'tool') {
            next += 1;
          }
          if (next > index + 1) {
            final toolBlock = _renderToolResults(
              message,
              messages.sublist(index + 1, next),
            );
            if (toolBlock != null) {
              out.add(LocalModelMessage(role: 'user', content: toolBlock));
            }
          }
          index = next;
        case 'tool':
          // A tool result that is not directly after its assistant call.
          throw const AgentModelException(
            AgentModelFailure.invalidInput,
            code: 'tool_result_unpaired',
          );
        default:
          throw const AgentModelException(
            AgentModelFailure.invalidInput,
            code: 'message_role_invalid',
          );
      }
    }
    return out;
  }

  String _renderAssistant(AgentModelMessage message) {
    final parts = <String>[];
    if (message.content.isNotEmpty) {
      parts.add(qwen25NeutraliseText(message.content));
    }
    final calls = message.toolCalls;
    if (calls.isEmpty) {
      // Plain assistant text: the official template has no special handling.
      final content = parts.isEmpty ? '' : parts.single;
      if (content.trim().isEmpty) {
        throw const AgentModelException(
          AgentModelFailure.invalidInput,
          code: 'empty_message_content',
        );
      }
      return content;
    }
    for (final call in calls) {
      final Object? decoded;
      try {
        decoded = jsonDecode(call.argumentsJson);
      } on FormatException {
        throw const AgentModelException(
          AgentModelFailure.invalidInput,
          code: 'tool_call_arguments_invalid',
        );
      }
      if (decoded is! Map) {
        throw const AgentModelException(
          AgentModelFailure.invalidInput,
          code: 'tool_call_arguments_invalid',
        );
      }
      final arguments = qwen25NeutraliseText(qwen25JsonDumps(decoded));
      parts.add(
        '<tool_call>\n'
        '{"name": "${call.name}", "arguments": $arguments}\n'
        '</tool_call>',
      );
    }
    return parts.join('\n');
  }

  /// Groups consecutive `role: tool` messages into one `<tool_response>` user
  /// block, ordered by the assistant call order and paired by `tool_call_id`.
  /// Missing results are tolerated (only present results are back-filled);
  /// results that do not pair with a call in the preceding assistant message
  /// are rejected explicitly.
  String? _renderToolResults(
    AgentModelMessage assistant,
    List<AgentModelMessage> toolMessages,
  ) {
    final calls = assistant.toolCalls;
    if (calls.isEmpty) {
      throw const AgentModelException(
        AgentModelFailure.invalidInput,
        code: 'tool_result_unpaired',
      );
    }
    final order = <String, int>{};
    for (var i = 0; i < calls.length; i++) {
      order[calls[i].id] = i;
    }
    final byIndex = <int, String>{};
    final names = <String, String>{};
    for (final tool in toolMessages) {
      final id = tool.toolCallId;
      if (id == null || !order.containsKey(id)) {
        throw const AgentModelException(
          AgentModelFailure.invalidInput,
          code: 'tool_result_unpaired',
        );
      }
      final position = order[id]!;
      if (byIndex.containsKey(position)) {
        throw const AgentModelException(
          AgentModelFailure.invalidInput,
          code: 'tool_result_duplicate',
        );
      }
      final call = calls[position];
      if (tool.name != null && tool.name != call.name) {
        throw const AgentModelException(
          AgentModelFailure.invalidInput,
          code: 'tool_result_name_mismatch',
        );
      }
      byIndex[position] = qwen25NeutraliseText(tool.content);
      names[id] = call.name;
    }
    if (byIndex.isEmpty) return null;
    final ordered = byIndex.keys.toList()..sort();
    return ordered
        .map(
          (position) =>
              '<tool_response>\n${byIndex[position]}\n</tool_response>',
        )
        .join('\n');
  }
}

// ---------------------------------------------------------------------------
// Streaming output filter
// ---------------------------------------------------------------------------

final class _MarkerMatch {
  const _MarkerMatch(this.marker, this.partial);

  final String? marker;
  final bool partial;
}

_MarkerMatch _matchMarker(String pending, List<String> markers) {
  String? best;
  for (final marker in markers) {
    if (pending.startsWith(marker)) {
      if (best == null || marker.length > best.length) best = marker;
    }
  }
  if (best != null) return _MarkerMatch(best, false);
  for (final marker in markers) {
    if (marker.startsWith(pending)) return const _MarkerMatch(null, true);
  }
  return const _MarkerMatch(null, false);
}

bool _isQwenWhitespace(int unit) {
  if (unit <= 0x20) return true;
  if (unit < 0x7f) return false;
  if (unit <= 0xa0) return true; // NBSP and C1 separators
  return String.fromCharCode(unit).trim().isEmpty;
}

/// Incrementally scans one Qwen output stream.
///
/// * Text outside `<tool_call>…</tool_call>` blocks is emitted as visible text
///   deltas (leading/trailing whitespace of each text segment is dropped and
///   non-empty segments are joined with `\n`, so the concatenated deltas equal
///   the final `text` exactly). `<tool_call>` markup and JSON are never emitted
///   as text.
/// * `<tool_call>` blocks are buffered verbatim (tag content only).
/// * A stop marker (`<|im_end|>`, `<|endoftext|>`) ends scanning; everything
///   after it is ignored.
/// * Tags split across chunks are held until resolved (`<tool_c` + `all>`).
///   A pending prefix that is not completed at end of stream is flushed as
///   literal text; only a complete `<tool_call>` without a closing tag is an
///   unclosed call (truncated).
final class Qwen25HermesOutputFilter {
  final StringBuffer _finalText = StringBuffer();
  final List<String> _deltas = <String>[];
  final List<String> _blocks = <String>[];
  final StringBuffer _heldWhitespace = StringBuffer();
  final StringBuffer _rawOutput = StringBuffer();

  String _pending = '';
  StringBuffer? _block;
  bool _inToolCall = false;
  bool _scanStopped = false;
  bool _unclosedToolCall = false;
  bool _stopMarkerSeen = false;
  bool _strayToolClose = false;
  bool _atSegmentStart = true;
  bool _hasVisibleSegment = false;
  bool _finished = false;

  /// Whether scanning has stopped (stop marker or stray closing tag).
  bool get stopped => _scanStopped;

  /// Feeds one decoded chunk and returns the safe text deltas to emit now.
  List<String> add(String chunk) {
    if (_finished) throw StateError('output filter already finished');
    final deltas = <String>[];
    if (chunk.isEmpty || _scanStopped) return deltas;
    _rawOutput.write(chunk);
    _pending += chunk;
    _drain(deltas);
    return deltas;
  }

  /// Ends the stream and returns the complete filter state.
  Qwen25HermesFilterResult finish() {
    if (_finished) throw StateError('output filter already finished');
    _finished = true;
    final finalDeltas = <String>[];
    if (!_scanStopped) {
      if (_inToolCall) {
        _block!.write(_pending);
        _pending = '';
        _unclosedToolCall = true;
      } else if (_pending.isNotEmpty) {
        _emitText(_pending, finalDeltas);
        _pending = '';
      }
    }
    _pending = '';
    _heldWhitespace.clear();
    _deltas.addAll(finalDeltas);
    return Qwen25HermesFilterResult(
      text: _finalText.toString(),
      textDeltas: List<String>.unmodifiable(_deltas),
      finalDeltas: List<String>.unmodifiable(finalDeltas),
      toolCallBlocks: List<String>.unmodifiable(_blocks),
      unclosedToolCall: _unclosedToolCall,
      stopMarked: _stopMarkerSeen,
      strayToolClose: _strayToolClose,
      rawOutput: _rawOutput.toString(),
    );
  }

  void _drain(List<String> deltas) {
    while (true) {
      if (_scanStopped) {
        _pending = '';
        break;
      }
      if (!_inToolCall) {
        final lt = _pending.indexOf('<');
        if (lt < 0) {
          _emitText(_pending, deltas);
          _pending = '';
          break;
        }
        if (lt > 0) {
          _emitText(_pending.substring(0, lt), deltas);
          _pending = _pending.substring(lt);
        }
        final match = _matchMarker(_pending, const <String>[
          '<tool_call>',
          '</tool_call>',
          ...qwen25StopMarkers,
        ]);
        if (match.partial) break;
        final marker = match.marker;
        if (marker == null) {
          _emitText('<', deltas);
          _pending = _pending.substring(1);
          continue;
        }
        _pending = _pending.substring(marker.length);
        if (marker == '<tool_call>') {
          _endSegment();
          _inToolCall = true;
          _block = StringBuffer();
        } else if (marker == '</tool_call>') {
          _strayToolClose = true;
          _scanStopped = true;
        } else {
          _endSegment();
          _stopMarkerSeen = true;
          _scanStopped = true;
        }
        continue;
      }
      // Inside a <tool_call> block.
      final lt = _pending.indexOf('<');
      if (lt < 0) {
        _block!.write(_pending);
        _pending = '';
        break;
      }
      if (lt > 0) {
        _block!.write(_pending.substring(0, lt));
        _pending = _pending.substring(lt);
      }
      final match = _matchMarker(_pending, const <String>[
        '</tool_call>',
        ...qwen25StopMarkers,
      ]);
      if (match.partial) break;
      final marker = match.marker;
      if (marker == null) {
        _block!.write('<');
        _pending = _pending.substring(1);
        continue;
      }
      _pending = _pending.substring(marker.length);
      if (marker == '</tool_call>') {
        _blocks.add(_block!.toString());
        _block = null;
        _inToolCall = false;
      } else {
        // A stop marker inside an unclosed block: the call is truncated and
        // must never be executed.
        _unclosedToolCall = true;
        _block = null;
        _inToolCall = false;
        _stopMarkerSeen = true;
        _scanStopped = true;
      }
    }
  }

  void _endSegment() {
    _heldWhitespace.clear();
    _atSegmentStart = true;
  }

  void _emit(String text, List<String> deltas) {
    if (text.isEmpty) return;
    _finalText.write(text);
    _deltas.add(text);
    deltas.add(text);
  }

  void _emitText(String raw, List<String> deltas) {
    var i = 0;
    while (i < raw.length) {
      if (_atSegmentStart) {
        while (i < raw.length && _isQwenWhitespace(raw.codeUnitAt(i))) {
          i += 1;
        }
        if (i >= raw.length) return;
        if (_hasVisibleSegment) _emit('\n', deltas);
        _hasVisibleSegment = true;
        _atSegmentStart = false;
      }
      var end = raw.length;
      while (end > i && _isQwenWhitespace(raw.codeUnitAt(end - 1))) {
        end -= 1;
      }
      if (end == i) {
        _heldWhitespace.write(raw.substring(i));
        return;
      }
      if (_heldWhitespace.isNotEmpty) {
        _emit(_heldWhitespace.toString(), deltas);
        _heldWhitespace.clear();
      }
      _emit(raw.substring(i, end), deltas);
      _heldWhitespace.write(raw.substring(end));
      return;
    }
  }
}

/// Result of scanning one complete model output.
final class Qwen25HermesFilterResult {
  const Qwen25HermesFilterResult({
    required this.text,
    required this.textDeltas,
    required this.finalDeltas,
    required this.toolCallBlocks,
    required this.unclosedToolCall,
    required this.stopMarked,
    required this.strayToolClose,
    required this.rawOutput,
  });

  /// Visible text outside tool blocks (segments trimmed, joined by `\n`).
  final String text;

  /// Every visible text delta emitted during the whole stream.
  final List<String> textDeltas;

  /// Text deltas emitted by [Qwen25HermesOutputFilter.finish] only.
  final List<String> finalDeltas;

  /// Raw contents of complete `<tool_call>` blocks, in block order.
  final List<String> toolCallBlocks;

  /// A `<tool_call>` was opened but never closed before the stream ended or a
  /// stop marker appeared.
  final bool unclosedToolCall;

  final bool stopMarked;

  /// A `</tool_call>` appeared outside a block.
  final bool strayToolClose;

  /// Output text received before scanning stopped (for token accounting).
  final String rawOutput;
}

/// Finalized result of one local model turn (text and/or validated calls).
final class Qwen25HermesTurnOutcome {
  const Qwen25HermesTurnOutcome({
    required this.text,
    required this.toolCalls,
    required this.finishReason,
    required this.stopMarked,
    required this.outputTokens,
  });

  final String text;
  final List<AgentToolCall> toolCalls;
  final AgentModelFinishReason finishReason;
  final bool stopMarked;

  /// Approximate output token count from the injected token counter.
  final int outputTokens;
}

/// Validates a scanned output and builds the structured turn.
///
/// * `toolCallBlocks` are decoded/validated against the registered tools and
///   JSON schemas before any call ID is allocated.
/// * If the output reached the requested output limit without a stop marker
///   (`!stopMarked && outputTokens >= maxOutputTokens`), the outcome is
///   `length` and **no** tool calls are returned (truncated parameters never
///   execute), matching the protocol's `length` semantics.
/// * Unclosed `<tool_call>` markup throws `truncated`; malformed JSON or a
///   non-object `arguments` throws `toolArgumentsInvalid`; unknown tools throw
///   `toolUnregistered`; broken call envelopes/stray closing tags throw
///   `invalidResponse`; empty output throws `invalidResponse`.
Future<Qwen25HermesTurnOutcome> finalizeQwen25HermesTurn({
  required Qwen25HermesFilterResult filter,
  required AgentModelRequest request,
  required String taskId,
  required int turnIndex,
  required int outputTokens,
  required int maxOutputTokens,
  required OfficialLocalToolCallLedger ledger,
}) async {
  if (filter.strayToolClose) {
    throw const AgentModelException(
      AgentModelFailure.invalidResponse,
      code: 'stray_tool_close',
    );
  }
  if (filter.unclosedToolCall) {
    throw const AgentModelException(
      AgentModelFailure.truncated,
      code: 'unclosed_tool_call',
    );
  }
  final hitLimit = !filter.stopMarked && outputTokens >= maxOutputTokens;

  if (filter.toolCallBlocks.isNotEmpty) {
    if (request.toolChoice == 'none') {
      throw const AgentModelException(
        AgentModelFailure.invalidResponse,
        code: 'tool_choice_none',
      );
    }
    if (filter.toolCallBlocks.length > agentModelMaxToolCalls) {
      throw const AgentModelException(
        AgentModelFailure.invalidResponse,
        code: 'too_many_tool_calls',
      );
    }
    final registry = <String, AgentModelTool>{
      for (final tool in request.tools) tool.name: tool,
    };
    final parsed = <({String name, String argumentsJson})>[];
    for (final block in filter.toolCallBlocks) {
      final Object? decoded;
      try {
        decoded = jsonDecode(block.trim());
      } on FormatException {
        throw const AgentModelException(
          AgentModelFailure.toolArgumentsInvalid,
          code: 'tool_arguments_malformed',
        );
      }
      if (decoded is! Map) {
        throw const AgentModelException(
          AgentModelFailure.toolArgumentsInvalid,
          code: 'tool_arguments_malformed',
        );
      }
      final envelope = decoded.cast<String, Object?>();
      final name = envelope['name'];
      if (name is! String || !agentToolNamePattern.hasMatch(name)) {
        throw const AgentModelException(
          AgentModelFailure.invalidResponse,
          code: 'tool_call_malformed',
        );
      }
      final rawArguments = envelope['arguments'];
      if (rawArguments is! Map) {
        throw const AgentModelException(
          AgentModelFailure.toolArgumentsInvalid,
          code: 'arguments_not_object',
        );
      }
      final arguments = rawArguments.cast<String, Object?>();
      final tool = registry[name];
      if (tool == null) {
        throw const AgentModelException(
          AgentModelFailure.toolUnregistered,
          code: 'tool_unregistered',
        );
      }
      try {
        validateAgentModelToolArguments(tool.inputSchema, arguments);
      } on FormatException {
        throw const AgentModelException(
          AgentModelFailure.toolArgumentsInvalid,
          code: 'tool_arguments_schema',
        );
      }
      final argumentsJson = jsonEncode(arguments);
      if (utf8.encode(argumentsJson).length > agentModelMaxToolResultBytes) {
        throw const AgentModelException(
          AgentModelFailure.toolArgumentsInvalid,
          code: 'tool_arguments_too_large',
        );
      }
      parsed.add((name: name, argumentsJson: argumentsJson));
    }
    if (hitLimit) {
      return Qwen25HermesTurnOutcome(
        text: filter.text,
        toolCalls: const <AgentToolCall>[],
        finishReason: AgentModelFinishReason.length,
        stopMarked: false,
        outputTokens: outputTokens,
      );
    }
    final calls = <AgentToolCall>[];
    for (var i = 0; i < parsed.length; i++) {
      final callId = await ledger.allocate(
        taskId: taskId,
        turnIndex: turnIndex,
        callIndex: i,
        toolName: parsed[i].name,
      );
      calls.add(
        AgentToolCall(
          id: callId,
          name: parsed[i].name,
          argumentsJson: parsed[i].argumentsJson,
        ),
      );
    }
    return Qwen25HermesTurnOutcome(
      text: filter.text,
      toolCalls: List<AgentToolCall>.unmodifiable(calls),
      finishReason: AgentModelFinishReason.toolCalls,
      stopMarked: filter.stopMarked,
      outputTokens: outputTokens,
    );
  }

  final text = filter.text;
  if (text.isEmpty) {
    if (hitLimit) {
      return Qwen25HermesTurnOutcome(
        text: '',
        toolCalls: const <AgentToolCall>[],
        finishReason: AgentModelFinishReason.length,
        stopMarked: false,
        outputTokens: outputTokens,
      );
    }
    throw const AgentModelException(
      AgentModelFailure.invalidResponse,
      code: 'empty_output',
    );
  }
  return Qwen25HermesTurnOutcome(
    text: text,
    toolCalls: const <AgentToolCall>[],
    finishReason: hitLimit
        ? AgentModelFinishReason.length
        : AgentModelFinishReason.stop,
    stopMarked: filter.stopMarked,
    outputTokens: outputTokens,
  );
}

// ---------------------------------------------------------------------------
// Call ID ledger
// ---------------------------------------------------------------------------

/// One persisted `(taskId, turnIndex, callIndex) -> callId` mapping.
final class OfficialLocalToolCallRecord {
  const OfficialLocalToolCallRecord({
    required this.taskId,
    required this.turnIndex,
    required this.callIndex,
    required this.callId,
    required this.toolName,
  });

  final String taskId;
  final int turnIndex;
  final int callIndex;
  final String callId;
  final String toolName;

  Map<String, Object?> toJson() => <String, Object?>{
    'taskId': taskId,
    'turnIndex': turnIndex,
    'callIndex': callIndex,
    'callId': callId,
    'toolName': toolName,
  };

  factory OfficialLocalToolCallRecord.fromJson(Object? raw) {
    if (raw is! Map) {
      throw const FormatException('invalid tool call ledger record');
    }
    final json = raw.cast<String, Object?>();
    final taskId = json['taskId'];
    final turnIndex = json['turnIndex'];
    final callIndex = json['callIndex'];
    final callId = json['callId'];
    final toolName = json['toolName'];
    if (json.length != 5 ||
        taskId is! String ||
        turnIndex is! int ||
        callIndex is! int ||
        callId is! String ||
        toolName is! String) {
      throw const FormatException('invalid tool call ledger record');
    }
    return OfficialLocalToolCallRecord(
      taskId: taskId,
      turnIndex: turnIndex,
      callIndex: callIndex,
      callId: callId,
      toolName: toolName,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is OfficialLocalToolCallRecord &&
      other.taskId == taskId &&
      other.turnIndex == turnIndex &&
      other.callIndex == callIndex &&
      other.callId == callId &&
      other.toolName == toolName;

  @override
  int get hashCode =>
      Object.hash(taskId, turnIndex, callIndex, callId, toolName);
}

/// Persistence seam for [OfficialLocalToolCallLedger]. Production wiring picks
/// an app-private store; tests use [InMemoryOfficialLocalToolCallLedgerPersistence].
abstract interface class OfficialLocalToolCallLedgerPersistence {
  Future<List<OfficialLocalToolCallRecord>> load();

  Future<void> save(List<OfficialLocalToolCallRecord> records);
}

/// In-memory persistence for tests and single-process use.
final class InMemoryOfficialLocalToolCallLedgerPersistence
    implements OfficialLocalToolCallLedgerPersistence {
  List<OfficialLocalToolCallRecord> _records =
      const <OfficialLocalToolCallRecord>[];

  int loadCalls = 0;
  int saveCalls = 0;

  @override
  Future<List<OfficialLocalToolCallRecord>> load() async {
    loadCalls += 1;
    return List<OfficialLocalToolCallRecord>.of(_records);
  }

  @override
  Future<void> save(List<OfficialLocalToolCallRecord> records) async {
    saveCalls += 1;
    _records = List<OfficialLocalToolCallRecord>.of(records);
  }
}

/// Small ledger that maps a logical `(taskId, turnIndex, callIndex)` to a
/// stable Qwen call ID.
///
/// Qwen output carries no call IDs, so the adapter generates
/// `call_qwen_<8hex>_t<turn>_<index>` where `<8hex>` is the first 8 hex digits
/// of SHA-256(taskId) (extended on a cross-task collision). The mapping is
/// persisted through [OfficialLocalToolCallLedgerPersistence], so re-rendering
/// or retrying the same turn reuses the same IDs and later turns get new IDs.
/// [lookupById] pairs back-filled results by ID even when tool executions
/// complete out of order; [lookup] recovers the logical position of a call.
final class OfficialLocalToolCallLedger {
  OfficialLocalToolCallLedger._(this._persistence, this._records, this._byKey);

  final OfficialLocalToolCallLedgerPersistence _persistence;
  final List<OfficialLocalToolCallRecord> _records;
  final Map<String, OfficialLocalToolCallRecord> _byKey;

  /// Loads the persisted mapping. Corrupt or conflicting records fail closed.
  static Future<OfficialLocalToolCallLedger> load(
    OfficialLocalToolCallLedgerPersistence persistence,
  ) async {
    final ledger = OfficialLocalToolCallLedger._(
      persistence,
      <OfficialLocalToolCallRecord>[],
      <String, OfficialLocalToolCallRecord>{},
    );
    final stored = await persistence.load();
    for (final record in stored) {
      ledger._index(record);
    }
    return ledger;
  }

  /// Ledger backed by the in-memory persistence.
  static OfficialLocalToolCallLedger inMemory() =>
      OfficialLocalToolCallLedger._(
        InMemoryOfficialLocalToolCallLedgerPersistence(),
        <OfficialLocalToolCallRecord>[],
        <String, OfficialLocalToolCallRecord>{},
      );

  static String _key(String taskId, int turnIndex, int callIndex) =>
      '$taskId\u0000$turnIndex\u0000$callIndex';

  void _index(OfficialLocalToolCallRecord record) {
    if (record.callId.isEmpty || record.callId.length > 256) {
      throw const FormatException('invalid tool call ledger record');
    }
    final key = _key(record.taskId, record.turnIndex, record.callIndex);
    if (_byKey.containsKey(key)) {
      throw const FormatException('duplicate tool call ledger key');
    }
    for (final existing in _records) {
      if (existing.callId == record.callId) {
        throw const FormatException('duplicate tool call ledger id');
      }
    }
    _byKey[key] = record;
    _records.add(record);
  }

  /// Returns the stable call ID for the logical position, allocating and
  /// persisting it on first use and reusing it on every retry.
  Future<String> allocate({
    required String taskId,
    required int turnIndex,
    required int callIndex,
    required String toolName,
  }) async {
    if (taskId.isEmpty ||
        taskId.length > 256 ||
        taskId.contains('\u0000') ||
        taskId.contains('\n')) {
      throw const AgentModelException(
        AgentModelFailure.invalidInput,
        code: 'task_id_invalid',
      );
    }
    if (turnIndex < 0 || callIndex < 0 || callIndex >= agentModelMaxToolCalls) {
      throw const AgentModelException(
        AgentModelFailure.invalidInput,
        code: 'tool_call_position_invalid',
      );
    }
    if (!agentToolNamePattern.hasMatch(toolName)) {
      throw const AgentModelException(
        AgentModelFailure.invalidInput,
        code: 'tool_name_invalid',
      );
    }
    final key = _key(taskId, turnIndex, callIndex);
    final existing = _byKey[key];
    if (existing != null) return existing.callId;
    final taskHash = sha256.convert(utf8.encode(taskId)).toString();
    var hashLength = 8;
    late String callId;
    while (true) {
      callId =
          'call_qwen_${taskHash.substring(0, hashLength)}'
          '_t${turnIndex}_$callIndex';
      final taken = _records.any((record) => record.callId == callId);
      if (!taken) break;
      hashLength += 4;
      if (hashLength > taskHash.length) {
        callId = '${callId}_${_records.length}';
        break;
      }
    }
    final record = OfficialLocalToolCallRecord(
      taskId: taskId,
      turnIndex: turnIndex,
      callIndex: callIndex,
      callId: callId,
      toolName: toolName,
    );
    _index(record);
    await _persistence.save(
      List<OfficialLocalToolCallRecord>.unmodifiable(_records),
    );
    return callId;
  }

  /// Pairs a back-filled tool result by its generated call ID.
  OfficialLocalToolCallRecord? lookupById(String callId) {
    for (final record in _records) {
      if (record.callId == callId) return record;
    }
    return null;
  }

  /// Recovers the logical position of a call.
  OfficialLocalToolCallRecord? lookup({
    required String taskId,
    required int turnIndex,
    required int callIndex,
  }) => _byKey[_key(taskId, turnIndex, callIndex)];

  /// All persisted mappings in allocation order.
  List<OfficialLocalToolCallRecord> get records =>
      List<OfficialLocalToolCallRecord>.unmodifiable(_records);
}

/// Turn index derived from the typed conversation: the number of assistant
/// messages already present. Retrying the same request yields the same index;
/// each new assistant turn advances it, so call IDs never repeat across turns.
int qwen25TurnIndexFor(AgentModelRequest request) =>
    request.messages.where((message) => message.role == 'assistant').length;

/// Fallback logical task/session id derived from the leading system persona and
/// the first user message when the runtime has not bound an explicit task id.
/// Identical openings yield the same fallback id (and therefore the same call
/// IDs for the same turn), so callers that need cross-session uniqueness
/// should bind a real task/session id with
/// `LocalEngineOfficialModelBackend.bindTask`.
String qwen25FallbackTaskId(AgentModelRequest request) {
  final first = request.messages.first;
  var firstUser = '';
  for (final message in request.messages) {
    if (message.role == 'user') {
      firstUser = message.content;
      break;
    }
  }
  final digest = sha256
      .convert(
        utf8.encode('${first.role}\u0000${first.content}\u0000$firstUser'),
      )
      .toString();
  return 'local_${digest.substring(0, 16)}';
}
