/// R3/G8 — the G7 execution-right lease and operation ledger stay mounted
/// independently of the retired Agent runtime and event bus.
///
/// Routes:
/// * `GET /api/v1/agent-execution/lease?aiId=`
/// * `GET /api/v1/agent-execution/operations?aiId=`
/// * `POST /api/v1/agent-execution/{claim,renew,freeze,reconcile,switch,release,revoke}`
/// * `POST /api/v1/agent-execution/operations/{operationKey}/late-receipt`
///
/// A late receipt is evidence-only and never reopens execution or billing.
library;

import 'package:jingyu_host_kit/jingyu_host_kit.dart';

import 'agent_execution_lease.dart';
import 'agent_execution_routes.dart';

final class AgentExecutionModule extends HostModule {
  AgentExecutionModule({
    required this.lease,
    required this.authenticate,
  });

  final AgentExecutionLease lease;
  final Authenticator authenticate;

  @override
  String get name => 'agent_execution';

  @override
  List<String> get dependsOn => const ['storage', 'accounts'];

  @override
  Future<void> configure(HostServices services) async {
    services.provide<AgentExecutionLease>(lease, owner: name);
  }

  @override
  void mount(Router router) {
    mountAgentExecutionRoutes(
      router,
      lease: lease,
      authenticate: authenticate,
    );
  }
}
