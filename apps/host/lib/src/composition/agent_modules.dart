import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';

import '../agent_execution/agent_execution_lease.dart';
import '../agent_execution/agent_execution_module.dart';
import '../agent_history/agent_history_module.dart';
import '../agent_history/agent_usage_report.dart';
import '../ai/memory/kurolace_runtime.dart';
import '../ai/memory/local_kurolace_embedder.dart';
import '../ai/memory/memory_embedding_store.dart';
import '../ai/memory/memory_recall_indexer.dart';
import '../ai/memory/memory_recall_maintenance.dart';
import '../documents/document_persistence.dart';
import '../messages/attachments.dart';
import 'agent_owner_file_ports.dart';
import '../owner_files/agent_owner_files.dart';
import '../owner_files/owner_files_module.dart';
import '../references/content_references.dart';
import 'composition_inputs.dart';

typedef AgentInputs = ({
  StoragePorts storage,
  Clock clock,
  AuthPorts auth,
  AttachmentService attachments,
  ContentReferenceService references,

  /// 本地 Kurolace 运行时（由组合根共享）；null 表示本机模型不可用，语义通道
  /// 按既有行为保持关闭，仍不接远程 Provider。
  KurolaceRuntime? kurolaceRuntime,
});

typedef AgentComposition = ({
  List<HostModule> modules,
  AgentExecutionLease executionLease,
  AgentOwnerFileService ownerFiles,
  MemoryRecallIndexer recallIndexer,
  MemoryRecallMaintenance recallMaintenance,
  HostDocumentPersistence documents,
});

/// Shared, non-executing assembly retained after R3/G8 retired the server-Agent.
///
/// What stays:
/// * normal owner_files business (`OwnerFilesModule`), including A2 references;
/// * the D2 document library persistence used by card reads and delivery;
/// * local semantic-memory index maintenance;
/// * read-only Agent history/usage (`AgentHistoryModule`);
/// * G7 execution lease/operations routes (`AgentExecutionModule`).
///
/// What is deliberately gone: policy store, schedules/scheduler, supervisor,
/// broker, event bus, MCP/model proxy, tool adapters and startup recovery.
AgentComposition composeAgent(AgentInputs inputs) {
  final embedder =
      localKurolaceEmbedderFor(inputs.kurolaceRuntime) ??
      (String _) async => null;
  final embeddings = MemoryEmbeddingStore(
    database: inputs.storage.database,
    cipher: inputs.storage.cipher,
    modelKey: 'kurolace:embed-small-zh-v1.1:512:v1',
    clock: inputs.clock,
  );
  final recallIndexer = MemoryRecallIndexer(
    database: inputs.storage.database,
    cipher: inputs.storage.cipher,
    embeddings: embeddings,
    embedder: embedder,
  );
  final recallMaintenance = MemoryRecallMaintenance(indexer: recallIndexer);
  final ownerFiles = AgentOwnerFileService(
    database: inputs.storage.database,
    cipher: inputs.storage.cipher,
    clock: inputs.clock,
    attachments: agentOwnerFileAttachmentPort(inputs.attachments),
    references: inputs.references,
  );
  // R3/D2: the real SQLite document library. Binary documents are owner `file`
  // attachments (never the 256 KiB save_file text path), so the same
  // AttachmentService/owner_files/A2 reference stack is reused.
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
  final executionLease = AgentExecutionLease(
    database: inputs.storage.database,
  );
  final authenticate = inputs.auth.authenticate;
  final modules = <HostModule>[
    OwnerFilesModule(service: ownerFiles, authenticate: authenticate),
    AgentHistoryModule(
      database: inputs.storage.database,
      cipher: inputs.storage.cipher,
      usage: SqliteAgentUsageReport(
        database: inputs.storage.database,
        clock: inputs.clock,
      ),
      authenticate: authenticate,
    ),
    AgentExecutionModule(lease: executionLease, authenticate: authenticate),
  ];
  return (
    modules: modules,
    executionLease: executionLease,
    ownerFiles: ownerFiles,
    recallIndexer: recallIndexer,
    recallMaintenance: recallMaintenance,
    documents: documents,
  );
}
