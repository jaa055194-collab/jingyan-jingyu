/// R3/G3c official model backend ports. Kept in a small file so the router and
/// the production adapter wrappers can depend on the interfaces without a
/// circular import.
library;

import 'package:jingyu_core/agent_model.dart';

/// Single-turn online port implemented by the thin wrapper around
/// `AgentModelOnlineAdapter` in `net/agent_model_online.dart`.
abstract interface class OfficialModelOnlinePort {
  Stream<AgentModelEvent> stream({
    required Uri endpoint,
    required String apiKey,
    required AgentModelRequest request,
  });

  Future<AgentModelTurnResult> complete({
    required Uri endpoint,
    required String apiKey,
    required AgentModelRequest request,
  });

  void close();
}

/// On-device llama backend port. PR1 routes to an injected implementation;
/// PR2 wires the native streaming / Qwen template / tool-call implementation.
abstract interface class OfficialLocalModelBackend {
  /// Whether the selected local route can serve a turn right now (weights
  /// installed, runtime loadable). Never falls back to an online model.
  Future<bool> isAvailable(AgentModelRoute route);

  /// Emits one single-turn event stream ending in exactly one terminal event.
  Stream<AgentModelEvent> complete(
    AgentModelRequest request, {
    required AgentModelRoute route,
  });

  /// Cancels the active local generation (best-effort).
  Future<void> cancel();

  void close();
}

/// Default local backend for builds without a wired on-device runtime: every
/// local turn fails explicitly with `local_model_unavailable`.
final class UnavailableOfficialLocalModelBackend
    implements OfficialLocalModelBackend {
  const UnavailableOfficialLocalModelBackend();

  @override
  Future<bool> isAvailable(AgentModelRoute route) async => false;

  @override
  Stream<AgentModelEvent> complete(
    AgentModelRequest request, {
    required AgentModelRoute route,
  }) async* {
    yield const AgentModelFailed(
      AgentModelFailure.unsupported,
      finishReason: AgentModelFinishReason.error,
      code: 'local_model_unavailable',
    );
  }

  @override
  Future<void> cancel() async {}

  @override
  void close() {}
}
