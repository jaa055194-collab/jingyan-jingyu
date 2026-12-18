/// Thin adapter from the BYOK single-turn `AgentModelOnlineAdapter` to the
/// router's [OfficialModelOnlinePort].
library;

import 'package:jingyu_core/agent_model.dart';

import '../../net/agent_model_online.dart';
import 'official_model_ports.dart';

/// Production BYOK direct online port. The adapter performs one HTTP request
/// per turn with the resolved endpoint/credential; it never uses the host,
/// ambient proxy, redirects, retries or a fallback provider.
final class OfficialModelOnlineAdapter implements OfficialModelOnlinePort {
  OfficialModelOnlineAdapter({AgentModelOnlineAdapter? adapter})
    : _adapter = adapter ?? AgentModelOnlineAdapter();

  final AgentModelOnlineAdapter _adapter;

  @override
  Stream<AgentModelEvent> stream({
    required Uri endpoint,
    required String apiKey,
    required AgentModelRequest request,
  }) => _adapter.stream(endpoint: endpoint, apiKey: apiKey, request: request);

  @override
  Future<AgentModelTurnResult> complete({
    required Uri endpoint,
    required String apiKey,
    required AgentModelRequest request,
  }) => _adapter.complete(endpoint: endpoint, apiKey: apiKey, request: request);

  @override
  void close() => _adapter.close();
}
