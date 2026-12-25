import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_document_pipeline/jingyu_document_pipeline.dart';

import '../../message_event_publisher.dart';
import '../agent/agent_app_tools.dart';
import '../agent/agent_broker.dart';
import '../agent/agent_core_supervisor.dart';
import '../agent/agent_event_bus.dart';
import '../agent/agent_execution_lease.dart';
import '../agent/agent_mcp_allowlist.dart';
import '../agent/agent_owner_files.dart';
import '../agent/agent_mcp_tools.dart';
import '../agent/agent_mcp_transport.dart';
import '../agent/agent_model_access.dart';
import '../agent/agent_model_proxy.dart';
import '../agent/agent_module.dart';
import '../agent/agent_policy_store.dart';
import '../agent/agent_scheduler.dart';
import '../agent/agent_schedules.dart';
import '../agent/agent_usage_report.dart';
import '../ai/memory/kurolace_runtime.dart';
import '../ai/memory/local_kurolace_embedder.dart';
import '../ai/memory/memory_embedding_store.dart';
import '../ai/memory/memory_recall_indexer.dart';
import '../ai/memory/memory_recall_log.dart';
import '../ai/memory/memory_recall_maintenance.dart';
import '../ai/memory/memory_recall_ports.dart';
import '../ai/memory/memory_recall_service.dart';
import '../ai/memory/memory_recall_types.dart';
import '../ai/memory/memory_store.dart';
import '../ai/memory/owner_memory_authorization.dart';
import '../ai/memory/owner_recall_authorization.dart';
import 'memory_recall_adapter.dart';
import '../messages/blind_index.dart';
import '../messages/favorites.dart';
import '../messages/attachments.dart';
import '../messages/scheduled.dart';
import '../messages/search.dart';
import '../moments/moments_service.dart';
import '../messages/messages_module.dart';
import '../messages/sqlite_message_store.dart';
import '../messages/message_store.dart';
import '../references/content_references.dart';
import '../social/conversation_service.dart';
import '../social/owner_ai_direct_consent.dart';
import '../social/private_conversations.dart';
import '../storage/database.dart';
import '../documents/document_persistence.dart';
import '../documents/document_temp_area.dart';
import 'agent_owner_file_ports.dart';
import 'agent_read_tools.dart';
import 'agent_scheduled_delivery_sqlite.dart';
import 'agent_write_tools.dart';
import 'composition_inputs.dart';
import 'document_admission.dart';

typedef AgentInputs = ({
  StoragePorts storage,
  Clock clock,
  String dataDir,
  AuthPorts auth,
  SqliteMessageStore messages,
  PrivateConversations direct,
  ConversationService conversations,
  HistoryMembershipCheck membership,
  MessageSearchService search,
  FavoritesService favorites,
  ScheduledMessageService scheduled,
  MomentService moments,
  AttachmentService attachments,
  ContentReferenceService references,
  MessageEventPublisher? publisher,
  String? workerExecutable,
  String? workerPath,
  AgentMcpAllowlist mcpAllowlist,
  AgentMcpHttp mcpHttp,

  /// 本地 Kurolace 运行时（由组合根共享）；null 表示本机模型不可用，语义通道
  /// 按既有行为保持关闭，仍不接远程 Provider。
  KurolaceRuntime? kurolaceRuntime,
});

typedef AgentComposition = ({
  AgentModule module,
  AgentBroker broker,
  AgentPolicyStore policies,
  AgentEventBus events,
  AgentScheduleStore schedules,
  AgentScheduler scheduler,
  AgentPlainReplyFallbackSlot fallbackSlot,
  MemoryRecallIndexer recallIndexer,
  MemoryRecallMaintenance recallMaintenance,
  HostDocumentPersistence documents,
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

/// Composes the complete-agent control plane.
///
/// P2 registers the read-only, owner-scoped app tools through the supervisor's
/// `additionalTools` seam. The tools reuse the very same conversation, group,
/// membership and account services the app's own routes authorize with; the
/// supervisor registers only the families armed in the launch policy, and each
/// execution re-reads the live policy and writes one bounded audit entry.
///
/// P3a registers the owner-on-behalf write tools through the same seam: every
/// call is write-tier (so the approval gate asks), acts as the launch owner,
/// reuses the existing domain authorization and writes the same bounded audit
/// row. They stay default-off until a trusted save arms their family.
///
/// The same seam also exposes the operator-allowlisted external MCP tools; an
/// empty allowlist or a disabled capability registers none of them.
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
  final schedules = SqliteAgentScheduleStore(
    database: inputs.storage.database,
    cipher: inputs.storage.cipher,
    clock: inputs.clock,
    audit: inputs.storage.auditLog,
  );
  final memory = MemoryStore(
    database: inputs.storage.database,
    cipher: inputs.storage.cipher,
    clock: inputs.clock,
    authorizer: const OwnerPrivateMemoryAuthorization(),
  );
  final blindIndex = BlindIndexService(
    database: inputs.storage.database,
    cipher: inputs.storage.cipher,
  );
  final recallAuthorization = OwnerRecallAuthorization(
    database: inputs.storage.database,
    clock: inputs.clock,
  );
  // Local Kurolace 512-dim embeddings, shared with the companion semantic
  // memory at the composition root. Missing/unusable model => null embedder,
  // semantic channels stay off exactly as before; no remote provider is used.
  final embedder =
      localKurolaceEmbedderFor(inputs.kurolaceRuntime) ??
      (String _) async => null;
  final embeddings = MemoryEmbeddingStore(
    database: inputs.storage.database,
    cipher: inputs.storage.cipher,
    modelKey: 'kurolace:embed-small-zh-v1.1:512:v1',
    clock: inputs.clock,
  );
  // Raw reranker logits keep their absolute relevance scale: the recall gate
  // uses them as support for semantic-only evidence (never the z-score blend).
  final rawReranker = inputs.kurolaceRuntime == null
      ? null
      : (String query, List<String> texts) async {
          if (texts.isEmpty) return null;
          try {
            return inputs.kurolaceRuntime!.rerankScores(query, texts);
          } on Object {
            return null;
          }
        };
  final recallService = MemoryRecallService(
    database: inputs.storage.database,
    cipher: inputs.storage.cipher,
    tokenizer: BlindIndexService.tokensFor,
    tokenHasher: blindIndex.tokenHmacs,
    embeddings: embeddings,
    embedder: embedder,
    rerankerRawLogits: rawReranker,
    grantVerifier: agentRecallGrantVerifier,
    // Per-AI recall authorization: the owner must have explicitly enabled it for
    // this AI. The live grant, recipient and revision are re-checked by the
    // recall service's own grant verifier.
    authorizer: (tx, request) => recallAuthorization.isAuthorizedInTx(
      tx,
      ownerAccountId: request.ownerAccountId,
      aiProfileId: request.aiProfileId,
    ),
    log: MemoryRecallLog(
      database: inputs.storage.database,
      clock: inputs.clock,
    ),
  );
  final recallIndexer = MemoryRecallIndexer(
    database: inputs.storage.database,
    cipher: inputs.storage.cipher,
    embeddings: embeddings,
    embedder: embedder,
  );
  final recallMaintenance = MemoryRecallMaintenance(
    indexer: recallIndexer,
  );
  final recall = composeAgentMemoryRecall(
    database: inputs.storage.database,
    clock: inputs.clock,
    service: recallService,
    authorization: recallAuthorization
  );
  final ownerFiles = AgentOwnerFileService(
    database: inputs.storage.database,
    cipher: inputs.storage.cipher,
    clock: inputs.clock,
    attachments: agentOwnerFileAttachmentPort(inputs.attachments),
    references: inputs.references,
  );
  // R3/D2: the real SQLite document library + PR1 executor. Binary documents
  // are owner `file` attachments (never the 256 KiB save_file text path), so
  // the same AttachmentService/owner_files/A2 reference stack is reused.
  final documents = HostDocumentPersistence(
    database: inputs.storage.database,
    cipher: inputs.storage.cipher,
    clock: inputs.clock,
    attachments: (
      initiateUpload: inputs.attachments.initiateUpload,
      uploadChunk: inputs.attachments.uploadChunk,
      completeUpload: inputs.attachments.completeUpload,
      abortUpload: inputs.attachments.abortUpload,
      deleteAttachment: inputs.attachments.deleteAttachment,
    ),
    references: inputs.references,
  );
  final documentPipeline = DocumentPipeline(
    persistence: documents,
    tempArea: HostDocumentTempArea(
      rootDir: '${inputs.dataDir}/document-temp',
    ),
    admission: HostDocumentAdmission(
      database: inputs.storage.database,
      policies: policies,
    ),
    clock: inputs.clock,
  );
  final readPorts = (
    database: inputs.storage.database,
    cipher: inputs.storage.cipher,
    messages: inputs.messages,
    search: inputs.search,
    favorites: inputs.favorites,
    scheduled: inputs.scheduled,
    moments: inputs.moments,
    membership: inputs.membership,
    memory: memory,
    recall: recall,
    ownerFiles: ownerFiles,
  );
  final writePorts = (
    database: inputs.storage.database,
    store: inputs.messages,
    membership: inputs.membership,
    scheduled: inputs.scheduled,
    moments: inputs.moments,
    memory: memory,
    publisher: inputs.publisher,
    ownerFiles: ownerFiles,
  );
  final fallbackSlot = AgentPlainReplyFallbackSlot();
  // P4-t2 answer delivery is a cross-module adapter (agent port ← messages
  // kernel + social consent grant), so it is composed here and injected as the
  // broker's narrow `AgentScheduledAnswerDelivery` port. The agent module never
  // imports the message store or the consent service.
  final scheduledDelivery = SqliteAgentScheduledDelivery(
    database: inputs.storage.database,
    messages: inputs.messages,
    clock: inputs.clock,
  );
  final supervisor = AgentCoreSupervisor(
    workspaceRoot: Directory('${inputs.dataDir}/agent-workspaces'),
    resolveModel: access == null
        ? (_) async => throw StateError('Agent model runtime unavailable')
        : access.resolve,
    wrapStream: (launch, inner) => AgentModelProxy(
      inner: inner,
      database: inputs.storage.database,
      clock: inputs.clock,
      // P4: a scheduled run re-reads its policy through a capping decorator, so
      // the per-schedule token/cost/duration caps hold at every model call.
      policyStore: launch.scheduled == null
          ? policies
          : AgentCappedPolicyStore(
              inner: policies,
              caps: launch.scheduled!.caps,
            ),
      ownerId: launch.ownerId,
      ai: launch.ai,
      runId: launch.id,
      startedAt: launch.startedAt,
    ).streamFunction,
    audit: inputs.storage.auditLog,
    appTools: (launch) => [
      ...AgentAppTools(
        launch: launch,
        direct: inputs.direct,
        groups: inputs.conversations,
        membership: inputs.membership,
        messages: inputs.messages,
        accounts: inputs.auth.accounts,
        clock: inputs.clock,
        audit: inputs.storage.auditLog,
      ).tools(),
      ...AgentReadTools(
        ports: readPorts,
        launch: launch,
        clock: inputs.clock,
        audit: inputs.storage.auditLog,
      ).tools(),
      ...AgentWriteTools(
        ports: writePorts,
        launch: launch,
        clock: inputs.clock,
        audit: inputs.storage.auditLog,
        documents: documentPipeline,
      ).tools(),
    ],
    mcpTools: AgentMcpToolProvider(
      allowlist: inputs.mcpAllowlist,
      http: inputs.mcpHttp,
      audit: inputs.storage.auditLog,
      clock: inputs.clock,
    ).call,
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
    schedules: schedules,
    delivery: scheduledDelivery,
    executionLease: AgentExecutionLease(database: inputs.storage.database),
  );
  final scheduler = AgentScheduler(
    schedules: schedules,
    fire: broker.admitScheduled,
    clock: inputs.clock,
    audit: inputs.storage.auditLog,
  );
  final events = AgentEventBus(
    runs: broker,
    policies: policies,
    ownerFiles: ownerFiles,
    usage: SqliteAgentUsageReport(
      database: inputs.storage.database,
      clock: inputs.clock,
    ),
    authenticate: inputs.auth.authenticate,
    schedules: schedules,
    database: inputs.storage.database,
    clock: inputs.clock,
    executionLease: AgentExecutionLease(database: inputs.storage.database),
  );
  final module = AgentModule(
    broker: broker,
    policies: policies,
    events: events,
    scheduler: scheduler,
  );
  return (
    module: module,
    broker: broker,
    policies: policies,
    events: events,
    schedules: schedules,
    scheduler: scheduler,
    fallbackSlot: fallbackSlot,
    recallIndexer: recallIndexer,
    recallMaintenance: recallMaintenance,
    documents: documents,
  );
}

/// Re-checks the live owner↔AI grant inside the recall transaction. The
/// service compares the snapshot revision, so a rebind or revoke is detected
/// before any evidence leaves.
Future<RecallGrantCheck> agentRecallGrantVerifier(
  Tx tx,
  RecallRequest request,
) async {
  final grant = await OwnerAiDirectConsent.resolveInTx(
    tx,
    ownerAccountId: request.ownerAccountId,
    conversationId: request.conversationId,
  );
  if (grant == null ||
      grant.aiProfileId != request.aiProfileId ||
      grant.aiAccountId != request.aiAccountId ||
      grant.revision != request.grantRevision) {
    return RecallGrantCheck.stale;
  }
  return RecallGrantCheck.allowed;
}

/// Resolves the current grant revision for an agent tool call and runs one
/// recall under `purpose=agentRecall`. An absent or mismatched grant returns
/// `blockedStale` without touching any evidence.
AgentMemoryRecall composeAgentMemoryRecall({
  required Database database,
  required Clock clock,
  required MemoryRecallService service,
  OwnerRecallAuthorization? authorization,
}) {
  return ({
    required String ownerAccountId,
    required String aiProfileId,
    required String aiAccountId,
    required String conversationId,
    required String query,
    required int limit,
  }) async {
    final grant = await database.transaction(
      (tx) => OwnerAiDirectConsent.resolveInTx(
        tx,
        ownerAccountId: ownerAccountId,
        conversationId: conversationId,
      ),
    );
    if (grant == null ||
        grant.aiProfileId != aiProfileId ||
        grant.aiAccountId != aiAccountId) {
      return const RecallOutcome(
        status: RecallStatus.blockedStale,
        items: [],
        omitted: [],
        requestId: 'agent-recall',
        latencyMs: 0,
        channelCounts: {},
      );
    }
    return service.recall(
      RecallRequest(
        ownerAccountId: ownerAccountId,
        aiProfileId: aiProfileId,
        aiAccountId: aiAccountId,
        conversationId: conversationId,
        grantRevision: grant.revision,
        purpose: RecallPurpose.agentRecall,
        currentText: query,
        requestId: 'agent-recall',
        now: clock.now(),
        limits: recallLimitsForPreset(
          await _presetFor(authorization, ownerAccountId, aiProfileId),
          maxSelectedMemories: limit,
          maxSelectedMessages: limit,
        ),
      ),
    );
  };
}

/// The stored tier for this owner+AI. Any read problem falls back to `safe`,
/// the most conservative tier, so a settings failure can never widen a gate.
Future<RecallPreset> _presetFor(
  OwnerRecallAuthorization? authorization,
  String owner,
  String profile,
) async {
  if (authorization == null) return RecallPreset.safe;
  try {
    return await authorization.presetFor(owner: owner, aiId: profile);
  } catch (_) {
    return RecallPreset.safe;
  }
}
