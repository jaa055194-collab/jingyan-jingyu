import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:jingyu_core/jingyu_core.dart';

import '../http_server.dart' show maxJsonBodyBytes;
import '../lifecycle/attachment_reclaim.dart';
import '../lifecycle/chat_history_export_source.dart';
import '../lifecycle/cleanup.dart';
import '../lifecycle/departure.dart';
import '../lifecycle/export.dart';
import '../lifecycle/export_package.dart';
import '../lifecycle/import.dart';
import '../lifecycle/lifecycle_module.dart';
import '../lifecycle/owner_ai_config_export_source.dart';
import '../lifecycle/owner_data_export_source.dart';
import '../lifecycle/quota_ledger.dart';
import '../lifecycle/quota_service.dart';
import '../lifecycle/sqlite_cleanup_store.dart';
import '../lifecycle/sqlite_departure_store.dart';
import '../lifecycle/sqlite_import_sink.dart';
import '../lifecycle/sqlite_quota_store.dart';
import '../lifecycle/volume_disk_probe.dart';
import '../messages/attachments.dart';
import '../storage/message_seq_deletions.dart';
import '../messages/sqlite_message_store.dart';
import '../references/content_download.dart';
import '../references/content_references.dart';
import '../social/combined_membership.dart';
import '../social/conversation_service.dart';
import '../social/private_conversations.dart';
import '../world/vrm_assets.dart';
import 'composition_inputs.dart';

typedef LifecycleInputs = ({
  StoragePorts storage,
  Clock clock,
  String dataDir,
  SqliteMessageStore messages,
  ConversationService conversations,
  PrivateConversations direct,
  CombinedMembership membership,
  ContentReferenceService references,
  AttachmentService attachments,
  ContentDownloadService downloads,
  VrmAssetService vrm,
});

LifecycleModule composeLifecycle(LifecycleInputs inputs) {
  final storage = inputs.storage;
  final clock = inputs.clock;
  final mediaDir = '${inputs.dataDir}/media';
  // R3/A4: one SQLite quota ledger shared by real attachment uploads and the
  // legacy lifecycle upload preview/commit routes. The disk probe reads the
  // real volume hosting mediaDir so the <10% stop-upload gate is not simulated.
  final quotaLedger = QuotaLedger(
    database: storage.database,
    clock: clock,
    diskProbe: volumeDiskProbe(mediaDir),
  );
  inputs.attachments.quota = quotaLedger;
  final quota = QuotaService(
    store: SqliteQuotaStore(database: storage.database, clock: clock),
    ledger: quotaLedger,
  );
  // R3/A4-2: expiry, holds, reclaim claims and physical deletion. The same
  // instance is the A1 read/bind gate, the A2 download hold registry and the
  // daily cleanup queue's reclaim step.
  final reclaim = AttachmentReclaimService(
    database: storage.database,
    mediaDir: mediaDir,
    clock: clock,
    audit: storage.auditLog,
    quota: quotaLedger,
  );
  inputs.references.lifecycleGate = reclaim;
  inputs.downloads.holds = reclaim;
  final chatSource = ChatHistoryExportSource(
    listConversationIds: (owner) async {
      final groups = (await inputs.conversations.list(owner)).value;
      final directs = (await inputs.direct.list(owner)).value;
      return [
        for (final group in groups) group.id,
        for (final conversation in directs) conversation.id,
      ];
    },
    firstVisibleSeq: inputs.membership.firstVisibleSeq,
    readVisibilitySnapshot: inputs.membership.historySnapshot,
    headSeq: inputs.messages.headSeq,
    readPage: inputs.messages.since,
    deletions: SqliteMessageDeletionLog(database: storage.database),
  );
  final ownerExportSource = OwnerDataExportSource(
    chat: chatSource,
    database: storage.database,
    cipher: storage.cipher,
    mediaDir: '${inputs.dataDir}/media',
    references: inputs.references,
    reclaim: reclaim,
  );
  final chatExport = ExportService(
    clock: clock,
    maxImportRequestBytes: maxJsonBodyBytes,
    source: ownerExportSource,
  );
  return LifecycleModule(
    clock: clock,
    audit: storage.auditLog,
    exportService: chatExport,
    // R3/E1：v2 二进制导出包与 v1 JSON 导出共用同一 owner 数据源；模型资产走
    // W7 的 VrmAssetService（与普通上传共用配额/串行裁决），AI 配置走白名单。
    exportPackageService: ExportPackageService(
      source: ownerExportSource,
      clock: clock,
      store: DiskExportPackageStore(
        rootDirectory: Directory('${inputs.dataDir}/export_packages'),
      ),
      models: VrmExportModelAssetSource(inputs.vrm),
      aiConfig: OwnerAiConfigExportSource(database: storage.database),
    ),
    quota: quota,
    cleanup: CleanupService(
      store: SqliteCleanupStore(database: storage.database, clock: clock),
      clock: clock,
      audit: storage.auditLog,
      reclaim: reclaim,
    ),
    importService: ImportService(newId: _randomImportId),
    importSink: SqliteImportSink(
      database: storage.database,
      cipher: storage.cipher,
      clock: clock,
      mediaDir: '${inputs.dataDir}/media',
    ),
    departure: DepartureService(
      store: SqliteDepartureStore(
        database: storage.database,
        mediaDir: '${inputs.dataDir}/media',
      ),
      clock: clock,
      audit: storage.auditLog,
    ),
  );
}

/// Import conflicts receive cryptographically random IDs so restarts do not
/// reuse a process-local counter and collide with existing primary keys.
String _randomImportId(String kind) {
  final random = Random.secure();
  final bytes = List<int>.generate(12, (_) => random.nextInt(256));
  return '$kind-${base64UrlEncode(bytes).replaceAll('=', '')}';
}

/// R3/E1：把 W7 的 `VrmAssetService` 适配为导出侧模型资产端口。
///
/// 装配层放在 composition，避免 lifecycle → world 的跨模块依赖（导入门禁）。
/// 导出只读取本人已完成资产，字节经服务层授权与摘要复核，不直接读存储层。
final class VrmExportModelAssetSource implements ExportModelAssetSource {
  VrmExportModelAssetSource(this.service);

  final VrmAssetService service;

  @override
  Future<List<ExportModelAsset>> listCompleted(String ownerAccountId) async {
    final listed = await service.list(ownerAccountId);
    if (listed.isErr) throw StateError('model assets unavailable');
    return [
      for (final meta in listed.value)
        if (!meta.isDraft)
          ExportModelAsset(
            assetId: meta.assetId,
            displayName: meta.displayName,
            sha256: meta.sha256,
            sizeBytes: meta.sizeBytes,
            visibility: meta.visibility.wire,
            createdAt: meta.createdAt,
            updatedAt: meta.updatedAt,
          ),
    ];
  }

  @override
  Future<Uint8List?> readBytes(
    String ownerAccountId,
    ExportModelAsset asset,
  ) async {
    final result = await service.download(
      viewerId: ownerAccountId,
      ownerId: ownerAccountId,
      assetId: asset.assetId,
    );
    final bytes = result.valueOrNull;
    return bytes == null ? null : Uint8List.fromList(bytes);
  }
}
