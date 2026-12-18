// Public constructor parameter names stay public while the backing fields are
// private; each field is captured once at construction.
// ignore_for_file: prefer_initializing_formals

/// R3/G3c local model budget and termination accounting for the 2048-token
/// context / ≤512-token output Qwen2.5-0.5B-Instruct runtime.
///
/// The budget is deliberately approximate and honest: the pinned Qwen
/// tokenizer is not available in pure Dart on the build host, so the amount of
/// prompt text is estimated by an injectable [LocalTokenCounter] (default:
/// UTF-8 bytes / 4, rounded up). Exact tokenizer counts and the native
/// context-overflow check remain part of the on-device integration; the native
/// runtime rejects a real overflow, it is never assumed away here.
///
/// Trimming order while `prompt + output reserve + framing > contextTokens`:
/// 1. drop "unrelated" tools — tool declarations not referenced by the latest
///    assistant message with `toolCalls`, from the end of the tool list;
/// 2. drop the oldest complete history units (an assistant message together
///    with its tool results is one unit), never dropping system/persona
///    messages, the latest assistant tool-call/result pair nor the last
///    remaining unit;
/// 3. if it still does not fit, fail explicitly with
///    `budgetExceeded/context_budget_exceeded` (the turn never opens a native
///    generation).
///
/// The output reserve is the request's `maxOutputTokens`; it must not exceed
/// the route capability (`budgetExceeded/max_output_tokens_exceeded`).
library;

import 'dart:convert';

import 'package:jingyu_core/agent_model.dart';

import '../model_center/android_local_model_engine.dart' show LocalModelMessage;
import 'official_local_model_template.dart';

/// Injectable approximate token counter.
abstract interface class LocalTokenCounter {
  /// Estimated token count of [text] (prompt markup included when passed the
  /// rendered prompt).
  int count(String text);
}

/// Default heuristic: `ceil(UTF-8 bytes / 4)`.
///
/// This is an approximation, not the Qwen tokenizer. Tests may inject a
/// deterministic counter (for example one token per rune) to exercise the
/// trimming and length rules independent of the heuristic.
final class ApproximateLocalTokenCounter implements LocalTokenCounter {
  const ApproximateLocalTokenCounter({this.bytesPerToken = 4});

  final int bytesPerToken;

  @override
  int count(String text) {
    if (bytesPerToken < 1) {
      throw ArgumentError.value(bytesPerToken, 'bytesPerToken');
    }
    final bytes = utf8.encode(text).length;
    return (bytes + bytesPerToken - 1) ~/ bytesPerToken;
  }
}

/// Result of fitting one request into the local context budget.
final class OfficialLocalModelBudgetPlan {
  const OfficialLocalModelBudgetPlan({
    required this.request,
    required this.engineMessages,
    required this.promptTokens,
    required this.outputReserveTokens,
    required this.contextTokens,
    required this.framingReserveTokens,
    required this.droppedTurns,
    required this.droppedTools,
  });

  /// The request after trimming (same model/options; subset of messages/tools).
  final AgentModelRequest request;

  /// Messages ready for `LlamaLocalModelEngine.streamChat`.
  final List<LocalModelMessage> engineMessages;

  /// Estimated prompt tokens + framing reserve.
  final int promptTokens;

  /// Requested `maxOutputTokens` held back for generation.
  final int outputReserveTokens;

  final int contextTokens;

  /// Conservative margin for ChatML framing/special tokens not seen by the
  /// byte heuristic.
  final int framingReserveTokens;

  /// Number of history units dropped to fit.
  final int droppedTurns;

  /// Tool declarations dropped as unrelated to the latest tool-call pair.
  final List<String> droppedTools;

  bool get trimmed => droppedTurns > 0 || droppedTools.isNotEmpty;

  /// Estimated total context usage (prompt + output reserve).
  int get reservedTokens => promptTokens + outputReserveTokens;

  Map<String, Object?> toJson() => <String, Object?>{
    'promptTokens': promptTokens,
    'outputReserveTokens': outputReserveTokens,
    'contextTokens': contextTokens,
    'framingReserveTokens': framingReserveTokens,
    'reservedTokens': reservedTokens,
    'engineMessages': engineMessages.length,
    'messages': request.messages.length,
    'tools': request.tools.length,
    'droppedTurns': droppedTurns,
    'droppedTools': droppedTools,
    'trimmed': trimmed,
  };
}

/// Fits a typed request into the local model's context/output budget.
final class OfficialLocalModelBudget {
  const OfficialLocalModelBudget({
    Qwen25HermesTemplate template = const Qwen25HermesTemplate(),
    int framingReserveTokens = 8,
    int maxEngineMessages = 65,
    int maxEngineInputBytes = 256 * 1024,
  }) : _template = template,
       _framingReserveTokens = framingReserveTokens,
       _maxEngineMessages = maxEngineMessages,
       _maxEngineInputBytes = maxEngineInputBytes;

  final Qwen25HermesTemplate _template;
  final int _framingReserveTokens;
  final int _maxEngineMessages;
  final int _maxEngineInputBytes;

  /// Fits [request] into [route]'s declared capabilities using [tokenCounter].
  ///
  /// Throws [AgentModelException] with:
  /// * `invalidInput/request_messages_empty` when there is nothing to send;
  /// * `budgetExceeded/max_output_tokens_exceeded` when the requested output
  ///   tokens exceed `route.capabilities.maxOutputTokens`;
  /// * `budgetExceeded/context_budget_exceeded` when persona/system, the
  ///   protected latest unit/pair and the output reserve alone do not fit;
  /// * the renderer's `invalidInput` errors for malformed back-fill.
  OfficialLocalModelBudgetPlan plan({
    required AgentModelRequest request,
    required AgentModelRoute route,
    required LocalTokenCounter tokenCounter,
  }) {
    if (request.messages.isEmpty) {
      throw const AgentModelException(
        AgentModelFailure.invalidInput,
        code: 'request_messages_empty',
      );
    }
    final capabilities = route.capabilities;
    final contextTokens = capabilities.contextTokens;
    final outputReserve = request.maxOutputTokens;
    if (outputReserve > capabilities.maxOutputTokens) {
      throw const AgentModelException(
        AgentModelFailure.budgetExceeded,
        code: 'max_output_tokens_exceeded',
      );
    }

    // Non-system messages grouped into units; system messages are never
    // dropped. An assistant message and its following tool results are one
    // unit so trimming never orphans a tool result from its call.
    final units = <List<AgentModelMessage>>[];
    final systemMessages = <int, AgentModelMessage>{};
    final unitIndexByMessage = <int>[];
    for (var i = 0; i < request.messages.length; i++) {
      final message = request.messages[i];
      if (message.role == 'system') {
        systemMessages[i] = message;
        unitIndexByMessage.add(-1);
        continue;
      }
      if (message.role == 'tool' &&
          units.isNotEmpty &&
          (request.messages[i - 1].role == 'assistant' ||
              request.messages[i - 1].role == 'tool')) {
        units.last.add(message);
        unitIndexByMessage.add(units.length - 1);
        continue;
      }
      units.add(<AgentModelMessage>[message]);
      unitIndexByMessage.add(units.length - 1);
    }

    var tools = List<AgentModelTool>.of(request.tools);
    final droppedTools = <String>[];
    final keptUnits = List<int>.generate(units.length, (index) => index);
    var droppedTurns = 0;

    AgentModelRequest buildRequest() {
      final kept = keptUnits.toSet();
      final messages = <AgentModelMessage>[];
      for (var i = 0; i < request.messages.length; i++) {
        final system = systemMessages[i];
        if (system != null) {
          messages.add(system);
          continue;
        }
        final unit = unitIndexByMessage[i];
        if (unit >= 0 && kept.contains(unit)) messages.add(request.messages[i]);
      }
      return AgentModelRequest(
        model: request.model,
        messages: messages,
        tools: tools,
        toolChoice: request.toolChoice,
        maxOutputTokens: request.maxOutputTokens,
        stream: request.stream,
        temperature: request.temperature,
      );
    }

    ({
      AgentModelRequest request,
      List<LocalModelMessage> engineMessages,
      int promptTokens,
      bool fits,
      String? problem,
    })
    measure(AgentModelRequest candidate) {
      final engineMessages = _template.renderEngineMessages(candidate);
      final prompt = _template.renderPrompt(candidate);
      var promptBytes = 0;
      for (final message in engineMessages) {
        promptBytes += utf8.encode(message.content).length;
      }
      final promptTokens = tokenCounter.count(prompt) + _framingReserveTokens;
      final fits =
          promptTokens + outputReserve <= contextTokens &&
          engineMessages.length <= _maxEngineMessages &&
          promptBytes <= _maxEngineInputBytes;
      String? problem;
      if (!fits) {
        if (engineMessages.length > _maxEngineMessages) {
          problem = 'engine_message_limit_exceeded';
        } else if (promptBytes > _maxEngineInputBytes) {
          problem = 'engine_input_limit_exceeded';
        } else {
          problem = 'context_budget_exceeded';
        }
      }
      return (
        request: candidate,
        engineMessages: engineMessages,
        promptTokens: promptTokens,
        fits: fits,
        problem: problem,
      );
    }

    // Tools referenced by the latest assistant message with tool calls are
    // "related"; every other registered tool may be dropped first. Without a
    // tool-call pair yet, every tool is needed for the first call.
    List<String>? latestCallNames;
    for (var i = request.messages.length - 1; i >= 0; i--) {
      final message = request.messages[i];
      if (message.role == 'assistant' && message.toolCalls.isNotEmpty) {
        latestCallNames = <String>[
          for (final call in message.toolCalls) call.name,
        ];
        break;
      }
    }

    var current = measure(buildRequest());
    var guard = 0;
    while (!current.fits) {
      guard += 1;
      if (guard > 512) {
        throw const AgentModelException(
          AgentModelFailure.budgetExceeded,
          code: 'context_budget_exceeded',
        );
      }
      // 1. Drop unrelated tools from the end of the declaration list.
      var droppedTool = false;
      if (latestCallNames != null) {
        for (var i = tools.length - 1; i >= 0; i--) {
          if (latestCallNames.contains(tools[i].name)) continue;
          droppedTools.add(tools[i].name);
          tools = <AgentModelTool>[...tools]..removeAt(i);
          droppedTool = true;
          break;
        }
      }
      if (droppedTool) {
        current = measure(buildRequest());
        continue;
      }
      // 2. Drop the oldest droppable history unit. Keep the last unit and the
      //    latest assistant tool-call/result pair.
      var lastCallUnit = -1;
      for (final unit in keptUnits) {
        if (units[unit].first.role == 'assistant' &&
            units[unit].first.toolCalls.isNotEmpty) {
          lastCallUnit = unit;
        }
      }
      final protectedUnits = <int>{
        if (keptUnits.isNotEmpty) keptUnits.last,
        if (lastCallUnit >= 0) lastCallUnit,
      };
      final droppable = keptUnits.where(
        (unit) => !protectedUnits.contains(unit),
      );
      if (droppable.isEmpty) {
        throw AgentModelException(
          AgentModelFailure.budgetExceeded,
          code: current.problem ?? 'context_budget_exceeded',
        );
      }
      keptUnits.remove(droppable.first);
      droppedTurns += 1;
      current = measure(buildRequest());
    }

    return OfficialLocalModelBudgetPlan(
      request: current.request,
      engineMessages: current.engineMessages,
      promptTokens: current.promptTokens,
      outputReserveTokens: outputReserve,
      contextTokens: contextTokens,
      framingReserveTokens: _framingReserveTokens,
      droppedTurns: droppedTurns,
      droppedTools: List<String>.unmodifiable(droppedTools),
    );
  }
}
