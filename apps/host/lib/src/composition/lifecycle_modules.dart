import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:jingyu_core/jingyu_core.dart';

import '../http_server.dart' show maxJsonBodyBytes;
import '../lifecycle/attachment_reclaim.dart';
import '../lifecycle/chat_history_export_source.dart';
import '../lifecycle/backup_config.dart';
import '../lifecycle/backup_encryptor.dart';
import '../lifecycle/backup_media_manifest.dart';
import '../lifecycle/backup_remote_sink.dart';
import '../lifecycle/backup_rotation.dart';
import '../lifecycle/backup_snapshot_service.dart';
import '../lifecycle/cleanup.dart';
import '../lifecycle/departure.dart';
import '../lifecycle/evidence_log.dart';
import '../lifecycle/export.dart';
import '../lifecycle/export_package.dart';
import '../lifecycle/import.dart';
import '../lifecycle/import_package.dart';
import '../lifecycle/lifecycle_module.dart';
import '../lifecycle/owner_ai_config_export_source.dart';
import '../lifecycle/owner_data_export_source.dart';
import '../lifecycle/quota_ledger.dart';
import '../lifecycle/quota_service.dart';
import '../lifecycle/sqlite_cleanup_store.dart';
import '../lifecycle/sqlite_departure_store.dart';
import '../lifecycle/sqlite_import_package_publisher.dart';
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
  Map<String, String> environment,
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
  // R3/E1：v1/v2 导入共用同一 SQLite 落点；v2 发布在同一落点的事务内完成。
  final sqliteImportSink = SqliteImportSink(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
    mediaDir: mediaDir,
  );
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
  // R3/E2：备份默认不启用（未配置第二磁盘/age 时不产生任何明文或伪备份）。
  // 生产验证需要操作者经 stdin 提供 age 身份，宿主配置不持有身份；因此默认
  // 装配只注入加密/证据同步/持有/远端端口，快照保持 `created` 并等待注入
  // `RestoreVerifyService` 的验证端口（真实 age 加解密为本 PR 未验证边界）。
  final backupConfig = BackupConfig.fromEnvironment(
    inputs.environment,
    // 备份配置要求绝对路径（第二磁盘/证据目录安全校验）；宿主 dataDir 允许相对。
    dataDir: Directory(inputs.dataDir).absolute.path,
  );
  BackupSnapshotService? backupSnapshots;
  BackupRotationService? backupRotations;
  if (backupConfig.enabled && backupConfig.problems().isEmpty) {
    final remote = backupConfig.remoteRoot == null
        ? null
        : DirectoryRemoteSink(rootDirectory: backupConfig.remoteRoot!);
    final evidenceSync = EvidenceSyncService(
      liveDatabasePath: backupConfig.resolvedDatabasePath,
      evidenceDir: backupConfig.resolvedEvidenceDir,
    );
    final evidencePrune = EvidencePruneService(
      evidenceDir: backupConfig.resolvedEvidenceDir,
    );
    backupSnapshots = BackupSnapshotService(
      database: storage.database,
      config: backupConfig,
      clock: clock,
      encryptor: BackupAgeEncryptor(
        agePath: backupConfig.agePath!,
        recipientPublicKey: backupConfig.recipientPublicKey!,
      ),
      holds: AttachmentHoldRegistryBackupHold(reclaim),
      remote: remote,
      evidenceSync: evidenceSync,
    );
    backupRotations = BackupRotationService(
      database: storage.database,
      config: backupConfig,
      clock: clock,
      remote: remote,
      evidencePrune: evidencePrune,
    );
  }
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
    importSink: sqliteImportSink,
    // R3/E1 PR2：v2 导入包闭环（批次表 + 暂存目录 + 同事务发布）。
    importPackageService: ImportPackageService(
      database: storage.database,
      stagingRoot: Directory('${inputs.dataDir}/import_batches'),
      clock: clock,
      publisher: SqliteImportPackagePublisher(
        database: storage.database,
        cipher: storage.cipher,
        clock: clock,
        sink: sqliteImportSink,
        // VRM 恢复经 W7 服务层（与上传共用配额/串行裁决），composition 适配。
        models: VrmImportModelAssetSink(inputs.vrm),
      ),
    ),
    departure: DepartureService(
      store: SqliteDepartureStore(
        database: storage.database,
        mediaDir: '${inputs.dataDir}/media',
      ),
      clock: clock,
      audit: storage.auditLog,
    ),
    backupSnapshots: backupSnapshots,
    backupRotations: backupRotations,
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

/// R3/E1 PR2：把 W7 的 `VrmAssetService` 适配为导入侧模型资产恢复端口。
///
/// 与导出侧端口一样放在 composition，避免 lifecycle → world 跨模块依赖；
/// 全部操作经服务层（create/uploadChunk/complete/delete 共用配额与同 owner
/// 串行裁决），不直接读写存储层。
final class VrmImportModelAssetSink implements ImportModelAssetSink {
  VrmImportModelAssetSink(this.service);

  final VrmAssetService service;

  @override
  Future<ImportModelAssetRef?> find(
    String ownerAccountId,
    String assetId,
  ) async {
    final listed = await service.list(ownerAccountId);
    if (listed.isErr) throw const ImportModelFailure('modelUnavailable');
    for (final meta in listed.value) {
      if (meta.assetId != assetId) continue;
      return ImportModelAssetRef(
        assetId: meta.assetId,
        sha256: meta.sha256,
        sizeBytes: meta.sizeBytes,
        isDraft: meta.isDraft,
      );
    }
    return null;
  }

  @override
  Future<void> create(
    String ownerAccountId,
    String assetId, {
    String? displayName,
  }) async {
    final created = await service.create(
      ownerId: ownerAccountId,
      assetId: assetId,
      displayName: displayName,
    );
    if (created.isErr) throw ImportModelFailure('modelCreate');
  }

  @override
  Future<void> write(
    String ownerAccountId,
    String assetId,
    List<int> bytes,
  ) async {
    if (bytes.isEmpty) throw const ImportModelFailure('modelBytes');
    for (
      var offset = 0;
      offset < bytes.length;
      offset += VrmAssetLimits.chunkBytes
    ) {
      final end = offset + VrmAssetLimits.chunkBytes > bytes.length
          ? bytes.length
          : offset + VrmAssetLimits.chunkBytes;
      final chunk = await service.uploadChunk(
        ownerId: ownerAccountId,
        assetId: assetId,
        index: offset ~/ VrmAssetLimits.chunkBytes,
        bytes: bytes.sublist(offset, end),
      );
      if (chunk.isErr) throw ImportModelFailure('modelWrite');
    }
  }

  @override
  Future<void> complete(
    String ownerAccountId,
    String assetId,
    String sha256,
    int sizeBytes,
  ) async {
    final completed = await service.complete(
      ownerId: ownerAccountId,
      assetId: assetId,
      sha256: sha256,
      sizeBytes: sizeBytes,
    );
    if (completed.isErr) throw ImportModelFailure('modelComplete');
    // R3/E1 PR2：普通上传默认「好友可见」，导入恢复的模型默认私有（用户可再改）。
    final visibility = await service.setVisibility(
      ownerAccountId,
      assetId,
      VrmVisibility.private,
    );
    if (visibility.isErr) throw const ImportModelFailure('modelVisibility');
  }

  @override
  Future<void> delete(String ownerAccountId, String assetId) async {
    await service.delete(ownerAccountId, assetId);
  }
}
