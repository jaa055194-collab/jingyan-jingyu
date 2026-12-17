import 'package:jingyu_host_kit/jingyu_host_kit.dart';

import 'agent_broker.dart';
import 'agent_event_bus.dart';
import 'agent_policy_store.dart';
import 'agent_scheduler.dart';

/// Default control-plane assembly for complete-agent runs.
final class AgentModule extends HostModule {
  AgentModule({
    required this.broker,
    required this.policies,
    required this.events,
    this.scheduler,
    this.executionEnabled = true,
  });

  final AgentBroker broker;
  final AgentPolicyStore policies;
  final AgentEventBus events;

  /// Present when the host assembled the schedule surface. Its periodic scan is
  /// started only once storage is up (see [start]).
  final AgentScheduler? scheduler;

  /// Static deployment switch. Disabled execution keeps routes and history
  /// available but never recovers a queue or starts the periodic scheduler.
  final bool executionEnabled;

  @override
  String get name => 'agent';

  @override
  List<String> get dependsOn => const ['storage', 'accounts', 'models'];

  @override
  Future<void> configure(HostServices services) async {
    services.provide<AgentBroker>(broker, owner: name);
    services.provide<AgentPolicyStore>(policies, owner: name);
    services.provide<AgentEventBus>(events, owner: name);
    final scheduler = this.scheduler;
    if (scheduler != null) services.provide<AgentScheduler>(scheduler, owner: name);
  }

  @override
  void mount(Router router) => events.mount(router);

  @override
  Future<void> start() async {
    if (!executionEnabled) return;
    // The queue is server-side durable state: rebuild it once storage is up
    // and before the first message can arrive, failing any run that had
    // already started closed. configure() must stay IO-free.
    await broker.recover();
    // Unattended schedules are default-off and only fire once storage is ready.
    await scheduler?.start();
  }

  @override
  Future<void> stop() async {
    await scheduler?.stop();
    await events.close();
    await broker.close();
  }
}
