import 'package:jingyu_host_kit/jingyu_host_kit.dart';

import 'agent_broker.dart';
import 'agent_event_bus.dart';
import 'agent_policy_store.dart';

/// Default control-plane assembly for complete-agent runs.
final class AgentModule extends HostModule {
  AgentModule({
    required this.broker,
    required this.policies,
    required this.events,
  });

  final AgentBroker broker;
  final AgentPolicyStore policies;
  final AgentEventBus events;

  @override
  String get name => 'agent';

  @override
  List<String> get dependsOn => const ['storage', 'accounts', 'models'];

  @override
  Future<void> configure(HostServices services) async {
    services.provide<AgentBroker>(broker, owner: name);
    services.provide<AgentPolicyStore>(policies, owner: name);
    services.provide<AgentEventBus>(events, owner: name);
  }

  @override
  void mount(Router router) => events.mount(router);

  @override
  Future<void> start() async {
    // The queue is server-side durable state: rebuild it once storage is up
    // and before the first message can arrive, failing any run that had
    // already started closed. configure() must stay IO-free.
    await broker.recover();
  }

  @override
  Future<void> stop() async {
    await events.close();
    await broker.close();
  }
}
