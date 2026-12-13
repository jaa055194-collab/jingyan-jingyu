import 'dart:async';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';

/// Upper bound on the plan steps one run may surface.
///
/// The plan is internal orchestration, not a second answer: six bounded steps
/// are enough to steer the run and keep every plan event small.
const int agentPlanMaxSteps = 6;

/// Upper bound, in runes, of one plan step (event payload and prompt line).
const int agentPlanMaxStepRunes = 160;

/// Wall-clock safety bound on the single planning turn.
///
/// This is not a policy knob: it only guarantees that a silent provider cannot
/// hold the run past its own deadline, so planning stays best-effort.
const Duration agentPlanTurnTimeout = Duration(seconds: 30);

/// One host-owned planning turn over the harness plan role.
///
/// The pinned harness exposes its planning surface as [builtinPlanAgent] — a
/// read-only [TaskAgentDefinition] whose `systemPrompt` is the plan-role
/// prompt (`taskAgentPlanPrompt`) and whose `modelRole` is `plan`. The host
/// deliberately does NOT resolve that role through `ModelRolesResolver`: doing
/// so would need a second provider/model/key path, while the run must plan on
/// the same host-resolved, user-bound connection it executes on. So this
/// planner is constructed with the run's own [Model] and budget-wrapped
/// [StreamFunction], and the harness's `modelRole`/`readOnly` contract is
/// honored by construction: the same model, and NO tools at all.
///
/// A tool-free turn is what keeps planning inside the existing guard rails: a
/// plan reply physically cannot produce a tool call that skips the
/// approval path, the per-run budgets or the policy re-checks. Anything the
/// plan model returns other than text is ignored, and any failure (provider
/// error, cancellation, unusable reply) degrades to "no plan" — planning can
/// never fail the run.
final class AgentPlanner {
  /// Creates a planner over the run's resolved connection.
  const AgentPlanner({
    required this.model,
    required this.stream,
    this.timeout = agentPlanTurnTimeout,
  });

  /// The run's host-resolved, user-bound model.
  final Model model;

  /// The run's budget-wrapped stream function (the same one the agent uses).
  final StreamFunction stream;

  /// The planning turn's wall-clock safety bound.
  final Duration timeout;

  /// Runs one planning turn for [request] and returns bounded, redacted steps.
  ///
  /// Returns an empty list when the plan role fails, is cancelled, or returns
  /// no usable numbered/bulleted steps.
  Future<List<String>> plan(String request, {CancelToken? cancelToken}) async {
    if (cancelToken?.isCancelled ?? false) return const <String>[];
    // The harness exposes cancellation only on the writable side, so the turn
    // gets its own source, cancelled by the caller's token or by [timeout].
    final source = CancelTokenSource();
    final caller = cancelToken;
    if (caller != null) {
      unawaited(caller.onCancel.then((_) => source.cancel('plan_cancelled')));
    }
    final timer = Timer(timeout, () => source.cancel('plan_turn_timeout'));
    try {
      final message = await stream(
        model,
        Context(
          systemPrompt: builtinPlanAgent.systemPrompt,
          messages: [UserMessage.text(request)],
          // Read-only planning: no tool surface is offered at all.
          tools: const <Tool>[],
        ),
        cancelToken: source.token,
      ).result.timeout(timeout);
      if (message.stopReason != StopReason.stop) return const <String>[];
      return agentPlanSteps(
        [
          for (final block in message.content)
            if (block is TextContent) block.text,
        ].join('\n'),
      );
    } catch (_) {
      // Provider, cancellation and timeout details must never fail the run.
      return const <String>[];
    } finally {
      timer.cancel();
    }
  }
}

/// Extracts the bounded, redacted plan steps from a plan-role reply.
///
/// Only explicit step lines (`1.`, `1)`, `-`, `*`, `•`) count, matching the
/// plan prompt's numbered-steps contract; prose is dropped instead of being
/// guessed into a step.
List<String> agentPlanSteps(String text) {
  final steps = <String>[];
  for (final line in text.split(RegExp(r'[\r\n]+'))) {
    final match = _stepMarker.firstMatch(line.trim());
    if (match == null) continue;
    final step = _planLine(line.trim().substring(match.end));
    if (step.isEmpty) continue;
    steps.add(step);
    if (steps.length == agentPlanMaxSteps) break;
  }
  return steps;
}

/// Matches one list marker at the start of a plan line.
final RegExp _stepMarker = RegExp(r'^(?:[-*\u2022]|\d{1,2}[.)])\s+');

/// Redacts secret-shaped material from plan text.
///
/// Plan text is model output derived from the owner's request, so it can
/// quote a credential the owner pasted. Key/value assignments and bearer
/// credentials are masked before a step reaches an event or the run prompt.
String agentPlanRedact(String text) => text
    // Bearer credentials first: the assignment rule below must not consume the
    // `Bearer` keyword and leave the token itself in place.
    .replaceAll(
      RegExp(r'bearer\s+\S+', caseSensitive: false),
      'Bearer [REDACTED]',
    )
    .replaceAllMapped(
      RegExp(
        r'\b(api[_-]?key|token|secret|password|authorization)\b(\s*[:=]\s*)(?!(?:bearer)\b)(\S+)',
        caseSensitive: false,
      ),
      (match) => '${match[1]}${match[2]}[REDACTED]',
    );

/// Collapses one plan line to a single bounded, redacted line of text.
String _planLine(String text) {
  final collapsed = agentPlanRedact(
    text.replaceAll(RegExp(r'\s+'), ' '),
  ).trim();
  final runes = collapsed.runes.toList();
  return runes.length <= agentPlanMaxStepRunes
      ? collapsed
      : String.fromCharCodes(runes.take(agentPlanMaxStepRunes));
}

/// Builds the internal plan preamble the answering turn receives.
///
/// Returns [request] untouched when no step survived, so a plan-less run sees
/// exactly the owner's message.
String agentPlanRequest(String request, List<String> steps) {
  if (steps.isEmpty) return request;
  final buffer = StringBuffer('Plan (internal, bounded):');
  for (var index = 0; index < steps.length; index++) {
    buffer.write('\n${index + 1}. ${steps[index]}');
  }
  buffer.write('\n\nRequest:\n$request');
  return buffer.toString();
}
