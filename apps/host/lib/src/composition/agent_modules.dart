import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';

import '../../message_event_publisher.dart';
import '../agent/agent_broker.dart';
import '../agent/agent_core_supervisor.dart';
import '../agent/agent_event_bus.dart';
import '../agent/agent_model_access.dart';
import '../agent/agent_model_proxy.dart';
import '../agent/agent_module.dart';
import '../agent/agent_policy_store.dart';
import '../ai/memory/memory_store.dart';
import '../ai/memory/owner_memory_authorization.dart';
import '../messages/favorites.dart';
import '../messages/messages_module.dart';
import '../messages/scheduled.dart';
import '../messages/search.dart';
import '../messages/sqlite_message_store.dart';
import '../messages/message_store.dart';
import '../moments/moments_service.dart';
import 'agent_app_tools.dart';
import 'composition_inputs.dart';

typedef AgentInputs = ({
  StoragePorts storage,
  Clock clock,
  String dataDir,
  AuthPorts auth,
  SqliteMessageStore messages,
  MessageEventPublisher? publisher,
  String? workerExecutable,
  String? workerPath,
  // P2a application read-only tools reuse the conversation domain instances.
  MessageSearchService search,
  FavoritesService favorites,
  ScheduledMessageService scheduled,
  MomentService moments,
  HistoryMembershipCheck membership,
});

typedef AgentComposition = ({
  AgentModule module,
  AgentBroker broker,
  AgentPolicyStore policies,
  AgentEventBus events,
  AgentPlainReplyFallbackSlot fallbackSlot,
});

final class AgentPlainReplyFallbackSlot {
  AgentPlainReplyFallback? delegate;

  Future<void> call(StoredMessage message, String notice) async {
    final delegate = this.delegate;
    if (delegate == null) {
      throw StateError('Plain agent reply fallback is unavailable');
    }
    await delegate(message, notice);
  }
}

/// Composes the complete-agent control plane. No app tool is registered; only
/// the harness built-ins narrowed by switches are available.
AgentComposition composeAgent(AgentInputs inputs) {
  final access =
      (inputs.workerExecutable == null) != (inputs.workerPath == null)
      ? throw ArgumentError(
          'Both model worker executable and path are required',
        )
      : (inputs.workerExecutable == null
            ? null
            : AgentModelAccess(
                database: inputs.storage.database,
                cipher: inputs.storage.cipher,
                urlGuard: inputs.storage.urlGuard,
                clock: inputs.clock,
                workerExecutable: inputs.workerExecutable!,
                workerPath: inputs.workerPath!,
              ));
  final policies = SqliteAgentPolicyStore(
    database: inputs.storage.database,
    cipher: inputs.storage.cipher,
    clock: inputs.clock,
  );
  final fallbackSlot = AgentPlainReplyFallbackSlot();
  final supervisor = AgentCoreSupervisor(
    workspaceRoot: Directory('${inputs.dataDir}/agent-workspaces'),
    resolveModel: access == null
        ? (_) async => throw StateError('Agent model runtime unavailable')
        : access.resolve,
    wrapStream: (launch, inner) => AgentModelProxy(
      inner: inner,
      database: inputs.storage.database,
      clock: inputs.clock,
      policyStore: policies,
      ownerId: launch.ownerId,
      ai: launch.ai,
      runId: launch.id,
      startedAt: launch.startedAt,
    ).streamFunction,
    // P2a: the supervisor creates the app tools only while app-read is enabled
    // and the memory tool only while memory-read is enabled, and rechecks the
    // same capability before every call.
    toolFactory: agentAppToolFactory((
      database: inputs.storage.database,
      cipher: inputs.storage.cipher,
      clock: inputs.clock,
      messages: inputs.messages,
      search: inputs.search,
      favorites: inputs.favorites,
      scheduled: inputs.scheduled,
      moments: inputs.moments,
      membership: inputs.membership,
      memory: MemoryStore(
        database: inputs.storage.database,
        cipher: inputs.storage.cipher,
        clock: inputs.clock,
        authorizer: const OwnerPrivateMemoryAuthorization(),
      ),
    )),
    audit: inputs.storage.auditLog,
  );
  final broker = AgentBroker(
    database: inputs.storage.database,
    cipher: inputs.storage.cipher,
    clock: inputs.clock,
    policyStore: policies,
    messages: inputs.messages,
    sessionFactory: supervisor.create,
    approvalTtl: const Duration(minutes: 2),
    fallback: fallbackSlot.call,
    publisher: inputs.publisher,
  );
  final events = AgentEventBus(
    runs: broker,
    policies: policies,
    authenticate: inputs.auth.authenticate,
  );
  final module = AgentModule(
    broker: broker,
    policies: policies,
    events: events,
  );
  return (
    module: module,
    broker: broker,
    policies: policies,
    events: events,
    fallbackSlot: fallbackSlot,
  );
}
