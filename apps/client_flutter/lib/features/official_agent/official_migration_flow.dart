/// R3/G7 PR1: production orchestration for the device-migration bundle.
///
/// [OfficialMigrationFlow] wires the real client stores to the pure bundle
/// codec and restore service:
///
/// * **export**: real mapping store (`exportMigration`), on-device task
///   checkpoints (bridge `exportCheckpoints`), the unresolved-operation
///   registry, and injected providers for approved memories, file/model
///   indexes and private-runtime session archives. Missing ports/providers are
///   reported in [OfficialMigrationExportResult.skipped] — never fabricated.
///   The bundle is encoded and zipped into one portable archive (`bytes`).
/// * **restore**: unzip (bounded, path-safe) → bundle validation → restore
///   service; the binding rebuilder is built from the E1 frozen mapping
///   (`ImportMappingResponse`) plus the real local material ledger (or an
///   injected rebuilder); the archive importer is the injected private-runtime
///   port (absent → mappings stay `needs_rebuild`); task checkpoints go through
///   the bridge port; unresolved operations stay read-only.
///
/// The caller decides the owner: `local_<device-local-id>` in local-only mode,
/// the signed-in account in host-bound mode. Never carries device credentials,
/// execution leases, pending approvals or outbound queues.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';

import '../../net/lifecycle_api.dart' show ImportMappingResponse;
import 'official_local_material.dart';
import 'official_migration_bundle.dart';
import 'official_migration_restore.dart';
import 'official_session_mapping.dart';
import 'official_task_recovery.dart';

/// Export bytes of one DSH session archive (private runtime driver). Returning
/// null means the session is not migratable right now.
typedef OfficialMigrationArchiveExporter =
    Future<Uint8List?> Function({
      required String ownerAccountId,
      required String aiProfileId,
      required String sessionId,
    });

/// Export failure (invalid arguments / encoding / archiving). Restore never
/// throws for bad archives — it returns a rejected result instead.
final class OfficialMigrationFlowException implements Exception {
  const OfficialMigrationFlowException(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => 'OfficialMigrationFlowException($code): $message';
}

/// Result of one export. [bytes] is the portable zip archive to save/share;
/// [manifest] is its manifest summary (no content); [skipped] explains every
/// domain that could not be included.
final class OfficialMigrationExportResult {
  const OfficialMigrationExportResult({
    required this.ownerAccountId,
    required this.mode,
    required this.bundleDigest,
    required this.bytes,
    required this.manifest,
    required this.counts,
    required this.skipped,
    required this.archiveFileCount,
    required this.missingModels,
  });

  final String ownerAccountId;
  final String mode;
  final String bundleDigest;
  final Uint8List bytes;

  /// Manifest summary (format/version/domains/counts/excluded), never content.
  final Map<String, Object?> manifest;

  /// Item counts per carried domain (`mappings`, `taskCheckpoints`, ...).
  final Map<String, int> counts;
  final List<Map<String, Object?>> skipped;
  final int archiveFileCount;

  /// Model asset ids flagged missing in the bundle's model index.
  final List<String> missingModels;

  Map<String, Object?> summaryJson() => <String, Object?>{
    'ownerAccountId': ownerAccountId,
    'mode': mode,
    'bundleDigest': bundleDigest,
    'bytes': bytes.length,
    'counts': counts,
    'skipped': skipped,
    'missingModels': missingModels,
  };
}

/// Result of one restore (flow level): the restore service result plus the
/// decoded bundle digest, or a rejection for an invalid/old/tampered archive.
final class OfficialMigrationRestoreFlowResult {
  const OfficialMigrationRestoreFlowResult({
    required this.outcome,
    this.receipt,
    this.code,
    this.message,
    this.bundleDigest,
    this.batchId,
  });

  final OfficialMigrationRestoreOutcome outcome;
  final OfficialMigrationRestoreReceipt? receipt;
  final String? code;
  final String? message;
  final String? bundleDigest;
  final String? batchId;

  bool get ok =>
      outcome == OfficialMigrationRestoreOutcome.published ||
      outcome == OfficialMigrationRestoreOutcome.alreadyPublished;

  /// Missing model asset ids the UI must turn into a clear configuration
  /// prompt (fallback to the default persona).
  List<String> get missingModels =>
      receipt?.missingModels ?? const <String>[];

  Map<String, Object?> toJson() => <String, Object?>{
    'outcome': outcome.name,
    if (code != null) 'code': code,
    if (message != null) 'message': message,
    if (bundleDigest != null) 'bundleDigest': bundleDigest,
    if (batchId != null) 'batchId': batchId,
    if (receipt != null) 'receipt': receipt!.toJson(),
    'missingModels': missingModels,
  };
}

/// One E1 frozen mapping entry: source AI profile → target AI profile (+ the
/// created target account when E1 created it).
final class OfficialE1TargetProfile {
  const OfficialE1TargetProfile({
    required this.sourceAiProfileId,
    required this.targetAiProfileId,
    this.targetAiAccountId,
  });

  final String sourceAiProfileId;
  final String targetAiProfileId;
  final String? targetAiAccountId;
}

/// Adapts the E1 frozen mapping response to per-source-AI targets:
/// `targetProfiles` maps every source profile to its target profile, and
/// `createdProfiles` additionally carries the new target account id. Existing
/// targets keep a null account id here; the local material ledger supplies it.
List<OfficialE1TargetProfile> officialE1TargetProfiles(
  ImportMappingResponse response,
) {
  final bySource = <String, OfficialE1TargetProfile>{};
  for (final entry in response.targetProfiles.entries) {
    bySource[entry.key] = OfficialE1TargetProfile(
      sourceAiProfileId: entry.key,
      targetAiProfileId: entry.value,
    );
  }
  for (final created in response.createdProfiles) {
    bySource[created.sourceAiProfileId] = OfficialE1TargetProfile(
      sourceAiProfileId: created.sourceAiProfileId,
      targetAiProfileId: created.targetAiProfileId,
      targetAiAccountId: created.targetAiAccountId,
    );
  }
  return bySource.values.toList()
    ..sort((a, b) => a.sourceAiProfileId.compareTo(b.sourceAiProfileId));
}

/// Production binding rebuilder backed by the real local material ledger
/// (`LocalAgentMaterialStore`).
///
/// For every source AI profile of the bundle:
///  * with [e1Targets] (E1 frozen mapping): the target profile id is the E1
///    target; the active local material binding for that profile on
///    [LocalAgentMaterialStore.activeBindingsForOwner] supplies
///    `authGeneration`/`bindingDigest`/`personaVersion` and the target account;
///  * without E1 targets (local-only): [localAiProfileId] selects the local
///    profile, or a single active local binding is used as the fallback;
///  * when no real active binding exists the source AI is omitted, so the
///    restore reports `missing_ai_binding` instead of inventing a digest.
OfficialMigrationBindingRebuilder officialLocalBindingRebuilder({
  required LocalAgentMaterialStore materialStore,
  List<OfficialE1TargetProfile> e1Targets = const <OfficialE1TargetProfile>[],
  String? localAiProfileId,
}) {
  final targets = <String, OfficialE1TargetProfile>{
    for (final target in e1Targets) target.sourceAiProfileId: target,
  };
  return (OfficialMigrationBindingRequest request) async {
    final active = materialStore.activeBindingsForOwner(
      request.targetOwnerAccountId,
    );
    final out = <OfficialMigrationAiBinding>[];
    for (final source in request.sourceAiProfiles) {
      final e1 = targets[source.sourceAiProfileId];
      LocalAgentBinding? binding;
      if (e1 != null) {
        for (final candidate in active) {
          if (candidate.aiProfileId == e1.targetAiProfileId) {
            binding = candidate;
            break;
          }
        }
      } else if (localAiProfileId != null) {
        for (final candidate in active) {
          if (candidate.aiProfileId == localAiProfileId) {
            binding = candidate;
            break;
          }
        }
      } else if (active.length == 1) {
        binding = active.single;
      }
      if (binding == null) continue;
      final profile = materialStore.profile(
        request.targetOwnerAccountId,
        binding.aiAccountId,
      );
      out.add(
        OfficialMigrationAiBinding(
          sourceAiProfileId: source.sourceAiProfileId,
          targetOwnerAccountId: request.targetOwnerAccountId,
          targetAiProfileId: binding.aiProfileId,
          targetAiAccountId: binding.aiAccountId,
          targetAiDisplayName:
              profile?.aiDisplayName ??
              source.displayName ??
              binding.aiProfileId,
          personaVersion: binding.personaVersion,
          authGeneration: binding.authGeneration,
          bindingDigest: binding.bindingDigest,
        ),
      );
    }
    return out;
  };
}

/// Production export/restore orchestration (no UI, no platform channels of its
/// own — every platform/runtime edge is an injected port).
final class OfficialMigrationFlow {
  OfficialMigrationFlow({
    required this.mappingStore,
    required this.journal,
    required this.unresolvedOperationStore,
    this.taskCheckpointPort,
    this.archiveExporter,
    this.archiveImporter,
    this.bindingRebuilder,
    this.approvedMemoriesProvider,
    this.fileIndexProvider,
    this.modelIndexProvider,
    int Function()? clock,
    this.limits = OfficialMigrationBundleLimits.defaults,
    this.maxArchiveBytes = 64 * 1024 * 1024,
  }) : _clock = clock ?? (() => DateTime.now().millisecondsSinceEpoch);

  final OfficialSessionMappingStore mappingStore;
  final OfficialMigrationRestoreJournal journal;
  final OfficialUnresolvedOperationStore unresolvedOperationStore;

  /// On-device checkpoint port (`MethodChannelOfficialTaskRecoveryBridge`).
  /// Null / throwing → checkpoints are reported skipped on export and the
  /// checkpoint domain is reported skipped on restore.
  final OfficialTaskCheckpointPort? taskCheckpointPort;

  /// Private-runtime archive export (`exportSessionArchive`). Null → active
  /// mappings are exported without archives (restore marks them needs_rebuild).
  final OfficialMigrationArchiveExporter? archiveExporter;

  /// Private-runtime archive import (`importSessionArchive`). Null → no
  /// mapping is activated with an old session id.
  final OfficialMigrationArchiveImporter? archiveImporter;

  /// Binding rebuilder (see [officialLocalBindingRebuilder] / E1 adapter).
  final OfficialMigrationBindingRebuilder? bindingRebuilder;

  final Future<List<OfficialMigrationApprovedMemory>> Function(
    String ownerAccountId,
  )? approvedMemoriesProvider;
  final Future<List<OfficialMigrationFileIndexEntry>> Function(
    String ownerAccountId,
  )? fileIndexProvider;
  final Future<List<OfficialMigrationModelIndexEntry>> Function(
    String ownerAccountId,
  )? modelIndexProvider;

  final int Function() _clock;
  final OfficialMigrationBundleLimits limits;

  /// Upper bound for the compressed archive accepted on restore. The `archive`
  /// package inflates the archive in memory before the per-entry checks, so
  /// the caller must also bound the picked file; entries are still checked
  /// against [limits] after decoding.
  final int maxArchiveBytes;

  // -------------------------------------------------------------------------
  // Export
  // -------------------------------------------------------------------------

  /// Exports the current owner's migratable state into one zip archive.
  ///
  /// [localOnly] selects the bundle mode (`localOnly`/`hostBound`);
  /// [ownerAccountId] is the synthetic `local_<device-local-id>` in local mode
  /// or the signed-in account otherwise. Never carries forbidden domains.
  Future<OfficialMigrationExportResult> exportBundle({
    required String ownerAccountId,
    required bool localOnly,
  }) async {
    if (ownerAccountId.trim().isEmpty || ownerAccountId.length > 256) {
      throw const OfficialMigrationFlowException(
        'invalid_owner',
        '迁移导出归属无效',
      );
    }
    final now = _clock();
    final skipped = <Map<String, Object?>>[];
    final mappingExport = await mappingStore.exportMigration(
      ownerAccountId: ownerAccountId,
      nowMs: now,
    );

    final profileById = <String, OfficialMigrationAiProfileRef>{};
    for (final mapping in mappingExport.mappings) {
      profileById.putIfAbsent(
        mapping.aiProfileId,
        () => OfficialMigrationAiProfileRef(
          sourceAiProfileId: mapping.aiProfileId,
          sourceAiAccountId: mapping.aiAccountId,
          displayName: mapping.aiDisplayName,
        ),
      );
    }
    final aiProfiles = profileById.values.toList()
      ..sort((a, b) => a.sourceAiProfileId.compareTo(b.sourceAiProfileId));

    // Task checkpoints: bridge export, honest skip when native lacks it.
    var checkpoints = const <OfficialTaskCheckpoint>[];
    final checkpointPort = taskCheckpointPort;
    if (checkpointPort == null) {
      skipped.add(<String, Object?>{
        'domain': 'taskCheckpoints',
        'reason': 'port_unavailable',
      });
    } else {
      try {
        final exported = await checkpointPort.exportTaskCheckpoints(
          ownerAccountId: ownerAccountId,
        );
        checkpoints = <OfficialTaskCheckpoint>[
          for (final checkpoint in exported)
            if (checkpoint.accountId == ownerAccountId) checkpoint,
        ];
      } catch (_) {
        skipped.add(<String, Object?>{
          'domain': 'taskCheckpoints',
          'reason': 'port_unavailable',
        });
      }
    }

    // Unresolved external operations: stable operationKey + verification state.
    final unresolved = <OfficialUnresolvedOperation>[
      for (final record in unresolvedOperationStore.all)
        OfficialUnresolvedOperation(
          operationKey: record.operationKey,
          kind: record.kind,
          verificationState: record.verificationState,
          sideEffect: record.sideEffect,
          source: record.source,
          sourceGeneration: record.sourceGeneration,
          updatedAtMs: record.updatedAtMs,
        ),
    ];

    Future<List<T>> provide<T>(
      Future<List<T>> Function(String ownerAccountId)? provider,
      String domain,
    ) async {
      if (provider == null) {
        skipped.add(<String, Object?>{
          'domain': domain,
          'reason': 'provider_unavailable',
        });
        return <T>[];
      }
      try {
        return await provider(ownerAccountId);
      } catch (_) {
        skipped.add(<String, Object?>{'domain': domain, 'reason': 'provider_failed'});
        return <T>[];
      }
    }

    final approvedMemories =
        await provide<OfficialMigrationApprovedMemory>(
          approvedMemoriesProvider,
          'approvedMemories',
        );
    final fileIndex = await provide<OfficialMigrationFileIndexEntry>(
      fileIndexProvider,
      'fileIndex',
    );
    final modelIndex = await provide<OfficialMigrationModelIndexEntry>(
      modelIndexProvider,
      'modelIndex',
    );

    // Session archives for active mappings only; retired/revoked rows never
    // resume and need no archive bytes.
    final archives = <OfficialMigrationArchiveEntry>[];
    final exporter = archiveExporter;
    if (exporter == null) {
      skipped.add(<String, Object?>{
        'domain': 'sessionArchives',
        'reason': 'archive_exporter_unavailable',
      });
    } else {
      final seenSessions = <String>{};
      for (final mapping in mappingExport.mappings) {
        if (!mapping.isActive) continue;
        if (!seenSessions.add(mapping.sessionId)) continue;
        Uint8List? bytes;
        try {
          bytes = await exporter(
            ownerAccountId: ownerAccountId,
            aiProfileId: mapping.aiProfileId,
            sessionId: mapping.sessionId,
          );
        } catch (_) {
          bytes = null;
        }
        if (bytes == null || bytes.isEmpty) {
          skipped.add(<String, Object?>{
            'domain': 'sessionArchives',
            'reason': 'session_unavailable',
            'sessionId': mapping.sessionId,
          });
          continue;
        }
        final archiveId =
            'a-${sha256Hex(utf8.encode('g7-archive|${mapping.sessionId}')).substring(0, 24)}';
        archives.add(
          OfficialMigrationArchiveEntry(
            archiveId: archiveId,
            sessionId: mapping.sessionId,
            aiProfileId: mapping.aiProfileId,
            ownerAccountId: ownerAccountId,
            bytes: bytes,
          ),
        );
      }
    }

    final bundle = OfficialMigrationBundle(
      createdAtMs: now,
      mode: localOnly
          ? OfficialMigrationModes.localOnly
          : OfficialMigrationModes.hostBound,
      sourceOwnerAccountId: ownerAccountId,
      aiProfiles: aiProfiles,
      mappingExport: mappingExport,
      taskCheckpoints: checkpoints,
      unresolvedOperations: unresolved,
      approvedMemories: approvedMemories,
      fileIndex: fileIndex,
      modelIndex: modelIndex,
      sessionArchives: archives,
    );

    final Map<String, List<int>> files;
    try {
      files = OfficialMigrationBundleCodec.encode(bundle);
    } on OfficialMigrationBundleException catch (error) {
      throw OfficialMigrationFlowException(error.code, error.message);
    }
    final zipped = <String, Object?>{};
    final archive = Archive();
    final names = files.keys.toList()..sort();
    for (final name in names) {
      final bytes = Uint8List.fromList(files[name]!);
      archive.addFile(ArchiveFile(name, bytes.length, bytes));
      zipped[name] = bytes.length;
    }
    final encoded = ZipEncoder().encode(archive);
    if (encoded == null || encoded.isEmpty) {
      throw const OfficialMigrationFlowException('zip_failed', '迁移包归档失败');
    }
    final manifest = _decodeManifest(files[officialMigrationManifestFile]!);
    final missingModels = <String>[
      for (final model in modelIndex)
        if (model.missing) model.assetId,
    ];
    final counts = <String, int>{
      'mappings': mappingExport.mappings.length,
      if (checkpoints.isNotEmpty) 'taskCheckpoints': checkpoints.length,
      if (unresolved.isNotEmpty) 'unresolvedOperations': unresolved.length,
      if (approvedMemories.isNotEmpty) 'approvedMemories': approvedMemories.length,
      if (fileIndex.isNotEmpty) 'fileIndex': fileIndex.length,
      if (modelIndex.isNotEmpty) 'modelIndex': modelIndex.length,
      if (archives.isNotEmpty) 'sessionArchives': archives.length,
    };
    final digest =
        OfficialMigrationBundleCodec.digestOf(bundle);
    return OfficialMigrationExportResult(
      ownerAccountId: ownerAccountId,
      mode: bundle.mode,
      bundleDigest: digest,
      bytes: Uint8List.fromList(encoded),
      manifest: manifest,
      counts: counts,
      skipped: skipped,
      archiveFileCount: files.length,
      missingModels: missingModels,
    );
  }

  // -------------------------------------------------------------------------
  // Restore
  // -------------------------------------------------------------------------

  /// Unzips and validates [archiveBytes] and runs the restore service.
  ///
  /// [ownerAccountId] is the target owner (synthetic local id in local mode,
  /// the signed-in account in host-bound mode) and [localOnly] the target mode.
  /// A repeated import of the same bundle returns the original receipt; an old
  /// or tampered bundle is returned as `rejected` with the codec's code and
  /// changes nothing.
  Future<OfficialMigrationRestoreFlowResult> restoreArchive({
    required List<int> archiveBytes,
    required String ownerAccountId,
    required bool localOnly,
    List<OfficialE1ObjectMapEntry> e1ObjectMap = const <OfficialE1ObjectMapEntry>[],
    OfficialMigrationRestoreOptions options =
        const OfficialMigrationRestoreOptions(),
    OfficialMigrationBindingRebuilder? bindingRebuilder,
    OfficialMigrationArchiveImporter? archiveImporter,
  }) async {
    OfficialMigrationRestoreFlowResult rejected(String code, String message) =>
        OfficialMigrationRestoreFlowResult(
          outcome: OfficialMigrationRestoreOutcome.rejected,
          code: code,
          message: message,
        );
    if (archiveBytes.isEmpty) {
      return rejected('archive_invalid', '迁移包为空');
    }
    if (archiveBytes.length > maxArchiveBytes) {
      return rejected('archive_too_large', '迁移包超过大小上限');
    }
    final Map<String, List<int>> files;
    try {
      files = _unzipArchive(archiveBytes, limits);
    } on _ArchiveRejection catch (error) {
      return rejected(error.code, error.message);
    }
    final OfficialMigrationBundle bundle;
    try {
      bundle = OfficialMigrationBundleCodec.decode(files, limits: limits);
    } on OfficialMigrationBundleException catch (error) {
      return rejected(error.code, error.message);
    }
    final target = OfficialMigrationRestoreTarget(
      ownerAccountId: ownerAccountId,
      mode: localOnly
          ? OfficialMigrationModes.localOnly
          : OfficialMigrationModes.hostBound,
    );
    final service = OfficialMigrationRestoreService(
      mappingStore: mappingStore,
      journal: journal,
      bindingRebuilder: bindingRebuilder ?? this.bindingRebuilder,
      archiveImporter: archiveImporter ?? this.archiveImporter,
      taskCheckpointPort: taskCheckpointPort,
      unresolvedOperationStore: unresolvedOperationStore,
      clock: _clock,
    );
    final result = await service.restore(
      bundle,
      target: target,
      e1ObjectMap: e1ObjectMap,
      options: options,
    );
    return OfficialMigrationRestoreFlowResult(
      outcome: result.outcome,
      receipt: result.receipt,
      code: result.code,
      message: result.message,
      bundleDigest: result.bundleDigest,
      batchId: result.batchId,
    );
  }
}

// ---------------------------------------------------------------------------
// Archive helpers
// ---------------------------------------------------------------------------

final class _ArchiveRejection implements Exception {
  const _ArchiveRejection(this.code, this.message);
  final String code;
  final String message;
}

Map<String, Object?> _decodeManifest(List<int> bytes) {
  final decoded = jsonDecode(utf8.decode(bytes));
  if (decoded is! Map) {
    throw const OfficialMigrationFlowException('manifest_invalid', '迁移包 manifest 无效');
  }
  return <String, Object?>{
    for (final entry in decoded.entries)
      if (entry.key is String) entry.key as String: entry.value,
  };
}

/// Bounded, path-safe unzip. Pre-scans the central directory (declared sizes
/// and names) before inflating anything, then verifies per-entry size/name on
/// the decoded files.
Map<String, List<int>> _unzipArchive(
  List<int> bytes,
  OfficialMigrationBundleLimits limits,
) {
  final ZipDirectory directory;
  try {
    directory = ZipDirectory.read(InputStream(bytes));
  } catch (_) {
    throw const _ArchiveRejection('archive_invalid', '迁移包不是有效的归档文件');
  }
  final headers = directory.fileHeaders;
  if (headers.length > limits.maxFiles) {
    throw const _ArchiveRejection('limit_exceeded', '迁移包文件数超过上限');
  }
  final declaredNames = <String>{};
  var declaredTotal = 0;
  for (final header in headers) {
    final name = header.filename;
    if (name.endsWith('/')) continue;
    _validateArchivePath(name);
    if (!declaredNames.add(name)) {
      throw const _ArchiveRejection('duplicate_file', '迁移包文件重复');
    }
    final size = header.uncompressedSize ?? 0;
    if (size < 0 || size > limits.maxFileBytes) {
      throw const _ArchiveRejection('limit_exceeded', '迁移包单文件超过上限');
    }
    declaredTotal += size;
    if (declaredTotal > limits.maxBundleBytes) {
      throw const _ArchiveRejection('limit_exceeded', '迁移包总大小超过上限');
    }
  }
  final Archive archive;
  try {
    archive = ZipDecoder().decodeBytes(bytes, verify: true);
  } catch (_) {
    throw const _ArchiveRejection('archive_invalid', '迁移包不是有效的归档文件');
  }
  final out = <String, List<int>>{};
  var total = 0;
  for (final file in archive) {
    if (!file.isFile) {
      if (file.name.endsWith('/')) continue;
      throw const _ArchiveRejection('archive_invalid', '迁移包含非普通文件条目');
    }
    final name = file.name;
    _validateArchivePath(name);
    if (out.containsKey(name)) {
      throw const _ArchiveRejection('duplicate_file', '迁移包文件重复');
    }
    final dynamic content = file.content;
    if (content is! List<int>) {
      throw const _ArchiveRejection('archive_invalid', '迁移包文件内容无效');
    }
    if (content.length > limits.maxFileBytes) {
      throw const _ArchiveRejection('limit_exceeded', '迁移包单文件超过上限');
    }
    total += content.length;
    if (total > limits.maxBundleBytes) {
      throw const _ArchiveRejection('limit_exceeded', '迁移包总大小超过上限');
    }
    out[name] = Uint8List.fromList(content);
  }
  return out;
}

void _validateArchivePath(String path) {
  if (path.isEmpty ||
      path.length > 256 ||
      path.startsWith('/') ||
      path.contains('\\') ||
      path.contains('..') ||
      path.contains('//')) {
    throw const _ArchiveRejection('path_invalid', '迁移包文件路径无效');
  }
}
