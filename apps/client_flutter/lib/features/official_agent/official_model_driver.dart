/// R3/G3c official Agent model driver: the injection point through which the
/// private DSH host / trusted provider adapter performs model turns.
///
/// The official DSH runtime owns the Agent loop (planning, tool execution,
/// approvals, write-back). This driver only selects the authorized route and
/// runs single model turns; it never executes tools and never retries or
/// silently falls back to a different backend/provider.
library;

import 'package:jingyu_core/agent_model.dart';

import 'official_model_binding.dart';

/// Injection point for the official runtime.
///
/// Every turn carries the caller's `authGeneration` (G3a ledger), `modelRevision`
/// (selected route), `runtimeGeneration` (G1 runtime) and `requestId`. A call
/// with a stale generation/revision is rejected before any request is opened or
/// reported as success; revoking authorization or switching models blocks
/// in-flight results from being submitted. The returned stream always ends
/// with exactly one terminal event: [AgentModelCompleted], [AgentModelFailed]
/// or [AgentModelCancelled].
abstract interface class OfficialModelDriver {
  /// Current model binding for one `(owner, AI)` pair, or null when no local
  /// profile exists. Performs no inference and no network access.
  OfficialModelBinding? bindingFor({
    required String ownerAccountId,
    required String aiAccountId,
  });

  /// Runs exactly one model turn (text and/or structured tool calls). The
  /// runtime executes tools itself and calls [complete] again with the tool
  /// results back-filled as `role: tool` messages.
  Stream<AgentModelEvent> complete({
    required String ownerAccountId,
    required String aiAccountId,
    required int authGeneration,
    required int modelRevision,
    required int runtimeGeneration,
    required String requestId,
    required AgentModelRequest request,
  });

  /// Cancels an in-flight turn; its stream ends with [AgentModelCancelled]
  /// (if it has not already terminated) and no late completion is emitted.
  Future<void> cancel(String requestId);
}
