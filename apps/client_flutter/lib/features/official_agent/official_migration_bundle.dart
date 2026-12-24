/// R3/G7 PR1: device-migration bundle format, validation and codec.
///
/// Pure Dart (no Flutter/platform imports). A migration bundle is a map of
/// relative file paths to bytes that is normally stored in an archive/zip by
/// the caller; this library only builds and validates that file map:
///
/// * `manifest.json` — format/version, local mode, source owner, source AI
///   profiles, per-domain counts and file sizes/digests, excluded domains;
/// * `SHA256SUMS` — `<sha256>  <path>` for every payload file (canonical order);
/// * payload — logical mappings, task checkpoints, unresolved operations
///   (operationKey + verification state, read-only), approved memory refs, file
///   and model indexes, and migratable session archives.
///
/// Security rules (fail closed):
/// * only [officialMigrationAllowedDomains] may appear; any forbidden domain
///   (device credentials/bindings, execution leases, pending approvals,
///   outbound queues, tokens/keys/PIN) is refused by name;
/// * the manifest must declare the required exclusions;
/// * every payload file must be listed once with matching size + SHA-256, and
///   `SHA256SUMS` must cover exactly the payload;
/// * paths are fixed/relative (no traversal, no absolute path, no backslash);
/// * bundle version must be exactly [officialMigrationBundleVersion] (an old
///   or unknown bundle is refused, never best-effort read);
/// * size/count limits bound memory and unpack work.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'official_session_mapping.dart';
import 'official_task_recovery.dart';

/// Manifest `format` marker.
const String officialMigrationFormat = 'jingyu.official.migration';

/// Supported migration bundle version. Older/unknown versions are refused.
const int officialMigrationBundleVersion = 1;

/// Local/production mode of the bundle (owner identity kind).
abstract final class OfficialMigrationModes {
  static const localOnly = 'localOnly';
  static const hostBound = 'hostBound';
  static const all = <String>{localOnly, hostBound};
}

/// Domains a migration bundle may carry.
const List<String> officialMigrationAllowedDomains = <String>[
  'mappings',
  'taskCheckpoints',
  'unresolvedOperations',
  'approvedMemories',
  'fileIndex',
  'modelIndex',
  'sessionArchives',
];

/// Domains that must NEVER be carried by a migration bundle. A bundle that
/// names any of them as a domain is refused, even if its version is valid.
const List<String> officialMigrationForbiddenDomains = <String>[
  'deviceCredentials',
  'deviceBindings',
  'executionLeases',
  'pendingApprovals',
  'outboundQueues',
  'credentials',
  'authTokens',
  'refreshTokens',
  'vaultKeys',
  'pin',
  'hostSession',
  'deviceTokens',
];

/// Exclusions the manifest must declare (self-description of what is not
/// migrated). Informational for the reader; enforcement is the domain allow
/// list above.
const List<String> officialMigrationRequiredExcludedDomains = <String>[
  'deviceCredentials',
  'executionLeases',
  'pendingApprovals',
  'outboundQueues',
];

const String officialMigrationManifestFile = 'manifest.json';
const String officialMigrationSumsFile = 'SHA256SUMS';

/// Fixed payload paths per text domain.
const Map<String, String> officialMigrationDomainPaths = <String, String>{
  'mappings': 'mappings/mappings.json',
  'taskCheckpoints': 'tasks/checkpoints.json',
  'unresolvedOperations': 'tasks/unresolved_operations.json',
  'approvedMemories': 'memories/approved.json',
  'fileIndex': 'indexes/files.json',
  'modelIndex': 'indexes/models.json',
};

const String officialMigrationArchiveIndexPath = 'archives/index.json';
const String officialMigrationArchiveDir = 'archives/';

/// Stable error codes of [OfficialMigrationBundleException].
abstract final class OfficialMigrationBundleCodes {
  static const manifestMissing = 'manifest_missing';
  static const manifestInvalid = 'manifest_invalid';
  static const manifestTooLarge = 'manifest_too_large';
  static const sumsMissing = 'sha256_missing';
  static const sumsInvalid = 'sha256_invalid';
  static const bundleVersionUnsupported = 'bundle_version_unsupported';
  static const forbiddenDomain = 'forbidden_domain';
  static const unknownDomain = 'unknown_domain';
  static const duplicateFile = 'duplicate_file';
  static const missingFile = 'missing_file';
  static const unlistedFile = 'unlisted_file';
  static const digestMismatch = 'digest_mismatch';
  static const sizeMismatch = 'size_mismatch';
  static const pathInvalid = 'path_invalid';
  static const limitExceeded = 'limit_exceeded';
  static const domainCountMismatch = 'domain_count_mismatch';
  static const domainInvalid = 'domain_invalid';
  static const archiveInvalid = 'archive_invalid';
}

/// Raised for any malformed/tampered/unsupported bundle. Messages are safe to
/// show (no content, no paths of user files beyond the bundle's own names).
final class OfficialMigrationBundleException implements Exception {
  const OfficialMigrationBundleException(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => 'OfficialMigrationBundleException($code): $message';
}

/// Bounds for decode/encode. Defaults are generous for real device data but
/// still bound unpack work.
final class OfficialMigrationBundleLimits {
  const OfficialMigrationBundleLimits({
    this.maxBundleBytes = 512 * 1024 * 1024,
    this.maxFileBytes = 256 * 1024 * 1024,
    this.maxFiles = 4096,
    this.maxManifestBytes = 1024 * 1024,
    this.maxSumsBytes = 2 * 1024 * 1024,
    this.maxArchives = 2048,
    this.maxAiProfiles = 1000,
    this.maxEntriesPerDomain = 200000,
  });

  static const defaults = OfficialMigrationBundleLimits();

  final int maxBundleBytes;
  final int maxFileBytes;
  final int maxFiles;
  final int maxManifestBytes;
  final int maxSumsBytes;
  final int maxArchives;
  final int maxAiProfiles;
  final int maxEntriesPerDomain;
}

/// Source AI profile reference carried by the bundle (matches the E1 import
/// source profile shape: `sourceAiProfileId`, `sourceAiAccountId`,
/// `displayName`).
final class OfficialMigrationAiProfileRef {
  const OfficialMigrationAiProfileRef({
    required this.sourceAiProfileId,
    required this.sourceAiAccountId,
    this.displayName,
  });

  final String sourceAiProfileId;
  final String sourceAiAccountId;
  final String? displayName;

  Map<String, Object?> toJson() => <String, Object?>{
    'sourceAiProfileId': sourceAiProfileId,
    'sourceAiAccountId': sourceAiAccountId,
    if (displayName != null) 'displayName': displayName,
  };

  factory OfficialMigrationAiProfileRef.fromJson(Object? raw) {
    final json = _bundleMap(raw, 'aiProfile');
    final id = _bundleText(json['sourceAiProfileId'], 'aiProfile.sourceAiProfileId');
    final account = _bundleText(
      json['sourceAiAccountId'],
      'aiProfile.sourceAiAccountId',
    );
    final name = json['displayName'];
    if (name != null && (name is! String || name.length > 100)) {
      throw const FormatException('invalid_field: aiProfile.displayName');
    }
    return OfficialMigrationAiProfileRef(
      sourceAiProfileId: id,
      sourceAiAccountId: account,
      displayName: name as String?,
    );
  }
}

/// Verification states an unresolved operation may carry into a migration.
/// Both are read-only; a resolved/unknown-outcome entry is never treated as
/// permission to re-execute.
abstract final class OfficialUnresolvedOperationStates {
  static const unknown = 'unknown';
  static const pendingVerification = 'pending_verification';
  static const all = <String>{unknown, pendingVerification};
}

/// One unresolved external operation carried across a migration. It keeps the
/// stable business [operationKey] and its verification state, and is always
/// read-only: the new side must check the original operation first and must
/// never re-execute a side-effecting action automatically.
final class OfficialUnresolvedOperation {
  const OfficialUnresolvedOperation({
    required this.operationKey,
    this.kind = 'external_action',
    this.verificationState = OfficialUnresolvedOperationStates.pendingVerification,
    this.sideEffect = true,
    this.source,
    this.sourceGeneration,
    this.updatedAtMs = 0,
  });

  final String operationKey;
  final String kind;
  final String verificationState;
  final bool sideEffect;
  final String? source;
  final int? sourceGeneration;
  final int updatedAtMs;

  /// Always true: an unresolved operation is never executable on the new
  /// side. Only an explicit independent local task (local-only, zero
  /// writeback) or evidence-backed reconciliation may move it forward.
  bool get readOnly => true;

  Map<String, Object?> toJson() => <String, Object?>{
    'operationKey': operationKey,
    'kind': kind,
    'verificationState': verificationState,
    'sideEffect': sideEffect,
    if (source != null) 'source': source,
    if (sourceGeneration != null) 'sourceGeneration': sourceGeneration,
    'updatedAtMs': updatedAtMs,
  };

  factory OfficialUnresolvedOperation.fromJson(Object? raw) {
    final json = _bundleMap(raw, 'unresolvedOperation');
    final key = _bundleText(
      json['operationKey'],
      'unresolvedOperation.operationKey',
      max: 512,
    );
    final kind = _bundleText(json['kind'], 'unresolvedOperation.kind');
    final state = json['verificationState'];
    if (state is! String || !OfficialUnresolvedOperationStates.all.contains(state)) {
      throw const FormatException(
        'invalid_field: unresolvedOperation.verificationState',
      );
    }
    final sideEffect = json['sideEffect'];
    if (sideEffect is! bool) {
      throw const FormatException('invalid_field: unresolvedOperation.sideEffect');
    }
    final source = json['source'];
    if (source != null && (source is! String || source.length > 64)) {
      throw const FormatException('invalid_field: unresolvedOperation.source');
    }
    final sourceGeneration = json['sourceGeneration'];
    if (sourceGeneration != null &&
        (sourceGeneration is! int || sourceGeneration < 0)) {
      throw const FormatException(
        'invalid_field: unresolvedOperation.sourceGeneration',
      );
    }
    final updatedAt = json['updatedAtMs'];
    if (updatedAt is! int || updatedAt < 0) {
      throw const FormatException('invalid_field: unresolvedOperation.updatedAtMs');
    }
    return OfficialUnresolvedOperation(
      operationKey: key,
      kind: kind,
      verificationState: state,
      sideEffect: sideEffect,
      source: source as String?,
      sourceGeneration: sourceGeneration as int?,
      updatedAtMs: updatedAt,
    );
  }
}

/// Approved-memory reference carried by the bundle (ids/scope only; memory
/// content is imported by the E1 package, never copied here).
final class OfficialMigrationApprovedMemory {
  const OfficialMigrationApprovedMemory({
    required this.memoryId,
    required this.aiProfileId,
    this.scopeKey,
    this.digest,
  });

  final String memoryId;
  final String aiProfileId;
  final String? scopeKey;
  final String? digest;

  Map<String, Object?> toJson() => <String, Object?>{
    'memoryId': memoryId,
    'aiProfileId': aiProfileId,
    if (scopeKey != null) 'scopeKey': scopeKey,
    if (digest != null) 'digest': digest,
  };

  factory OfficialMigrationApprovedMemory.fromJson(Object? raw) {
    final json = _bundleMap(raw, 'approvedMemory');
    final memory = _bundleText(json['memoryId'], 'approvedMemory.memoryId');
    final profile = _bundleText(json['aiProfileId'], 'approvedMemory.aiProfileId');
    final scope = json['scopeKey'];
    final digest = json['digest'];
    if (scope != null && (scope is! String || scope.length > 256)) {
      throw const FormatException('invalid_field: approvedMemory.scopeKey');
    }
    if (digest != null && (digest is! String || digest.length > 256)) {
      throw const FormatException('invalid_field: approvedMemory.digest');
    }
    return OfficialMigrationApprovedMemory(
      memoryId: memory,
      aiProfileId: profile,
      scopeKey: scope as String?,
      digest: digest as String?,
    );
  }
}

/// File index entry (metadata only; bytes are handled by E1's attachment
/// import). `missing` is surfaced to the user with a clear prompt.
final class OfficialMigrationFileIndexEntry {
  const OfficialMigrationFileIndexEntry({
    required this.id,
    required this.size,
    this.sha256,
    this.missing = false,
  });

  final String id;
  final int size;
  final String? sha256;
  final bool missing;

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'size': size,
    if (sha256 != null) 'sha256': sha256,
    'missing': missing,
  };

  factory OfficialMigrationFileIndexEntry.fromJson(Object? raw) {
    final json = _bundleMap(raw, 'fileIndex');
    final id = _bundleText(json['id'], 'fileIndex.id');
    final size = json['size'];
    if (size is! int || size < 0) {
      throw const FormatException('invalid_field: fileIndex.size');
    }
    final sha = json['sha256'];
    if (sha != null && (sha is! String || sha.length > 128)) {
      throw const FormatException('invalid_field: fileIndex.sha256');
    }
    final missing = json['missing'];
    if (missing is! bool) {
      throw const FormatException('invalid_field: fileIndex.missing');
    }
    return OfficialMigrationFileIndexEntry(
      id: id,
      size: size,
      sha256: sha as String?,
      missing: missing,
    );
  }
}

/// Model index entry (metadata only; bytes are handled by E1's model/VRM
/// import). `missing` means the new device must show a clear config prompt
/// and fall back to the default persona.
final class OfficialMigrationModelIndexEntry {
  const OfficialMigrationModelIndexEntry({
    required this.assetId,
    required this.size,
    this.sha256,
    this.missing = false,
  });

  final String assetId;
  final int size;
  final String? sha256;
  final bool missing;

  Map<String, Object?> toJson() => <String, Object?>{
    'assetId': assetId,
    'size': size,
    if (sha256 != null) 'sha256': sha256,
    'missing': missing,
  };

  factory OfficialMigrationModelIndexEntry.fromJson(Object? raw) {
    final json = _bundleMap(raw, 'modelIndex');
    final id = _bundleText(json['assetId'], 'modelIndex.assetId');
    final size = json['size'];
    if (size is! int || size < 0) {
      throw const FormatException('invalid_field: modelIndex.size');
    }
    final sha = json['sha256'];
    if (sha != null && (sha is! String || sha.length > 128)) {
      throw const FormatException('invalid_field: modelIndex.sha256');
    }
    final missing = json['missing'];
    if (missing is! bool) {
      throw const FormatException('invalid_field: modelIndex.missing');
    }
    return OfficialMigrationModelIndexEntry(
      assetId: id,
      size: size,
      sha256: sha as String?,
      missing: missing,
    );
  }
}

/// One migratable session archive (`archives/<archiveId>.jsonl`). The bytes
/// are opaque DSH session archive content produced by the private runtime; the
/// bundle only carries and validates them.
final class OfficialMigrationArchiveEntry {
  OfficialMigrationArchiveEntry({
    required this.archiveId,
    required this.sessionId,
    required Uint8List bytes,
    this.aiProfileId,
    this.ownerAccountId,
  }) : bytes = Uint8List.fromList(bytes),
       path = '$officialMigrationArchiveDir$archiveId.jsonl',
       size = bytes.length,
       sha256 = sha256Hex(bytes);

  final String archiveId;
  final String sessionId;
  final String? aiProfileId;
  final String? ownerAccountId;
  final Uint8List bytes;
  final String path;
  final int size;
  final String sha256;
}

/// Validated migration bundle. Built by [OfficialMigrationBundleCodec.decode]
/// or directly for [OfficialMigrationBundleCodec.encode].
final class OfficialMigrationBundle {
  OfficialMigrationBundle({
    required this.createdAtMs,
    required this.mode,
    required this.sourceOwnerAccountId,
    required List<OfficialMigrationAiProfileRef> aiProfiles,
    this.mappingExport,
    List<OfficialTaskCheckpoint> taskCheckpoints = const <OfficialTaskCheckpoint>[],
    List<OfficialUnresolvedOperation> unresolvedOperations =
        const <OfficialUnresolvedOperation>[],
    List<OfficialMigrationApprovedMemory> approvedMemories =
        const <OfficialMigrationApprovedMemory>[],
    List<OfficialMigrationFileIndexEntry> fileIndex =
        const <OfficialMigrationFileIndexEntry>[],
    List<OfficialMigrationModelIndexEntry> modelIndex =
        const <OfficialMigrationModelIndexEntry>[],
    List<OfficialMigrationArchiveEntry> sessionArchives =
        const <OfficialMigrationArchiveEntry>[],
    List<String> excluded = officialMigrationRequiredExcludedDomains,
    this.bundleVersion = officialMigrationBundleVersion,
    this.bundleDigestValue,
  }) : aiProfiles = List<OfficialMigrationAiProfileRef>.unmodifiable(aiProfiles),
       taskCheckpoints = List<OfficialTaskCheckpoint>.unmodifiable(taskCheckpoints),
       unresolvedOperations =
           List<OfficialUnresolvedOperation>.unmodifiable(unresolvedOperations),
       approvedMemories =
           List<OfficialMigrationApprovedMemory>.unmodifiable(approvedMemories),
       fileIndex = List<OfficialMigrationFileIndexEntry>.unmodifiable(fileIndex),
       modelIndex =
           List<OfficialMigrationModelIndexEntry>.unmodifiable(modelIndex),
       sessionArchives =
           List<OfficialMigrationArchiveEntry>.unmodifiable(sessionArchives),
       excluded = List<String>.unmodifiable(excluded);

  final int createdAtMs;
  final String mode;
  final String sourceOwnerAccountId;
  final List<OfficialMigrationAiProfileRef> aiProfiles;
  final OfficialMappingMigrationExport? mappingExport;
  final List<OfficialTaskCheckpoint> taskCheckpoints;
  final List<OfficialUnresolvedOperation> unresolvedOperations;
  final List<OfficialMigrationApprovedMemory> approvedMemories;
  final List<OfficialMigrationFileIndexEntry> fileIndex;
  final List<OfficialMigrationModelIndexEntry> modelIndex;
  final List<OfficialMigrationArchiveEntry> sessionArchives;
  final List<String> excluded;
  final int bundleVersion;

  /// Digest captured at decode time (null for a bundle assembled in memory;
  /// [bundleDigest] then computes it from the payload).
  final String? bundleDigestValue;

  /// SHA-256 of the canonical `SHA256SUMS` text (stable across a round trip).
  String get bundleDigest =>
      bundleDigestValue ?? OfficialMigrationBundleCodec.digestOf(this);

  /// The domains this bundle actually carries (in canonical order).
  List<String> get domains => <String>[
    if (mappingExport != null) 'mappings',
    if (taskCheckpoints.isNotEmpty) 'taskCheckpoints',
    if (unresolvedOperations.isNotEmpty) 'unresolvedOperations',
    if (approvedMemories.isNotEmpty) 'approvedMemories',
    if (fileIndex.isNotEmpty) 'fileIndex',
    if (modelIndex.isNotEmpty) 'modelIndex',
    if (sessionArchives.isNotEmpty) 'sessionArchives',
  ];
}

/// Bundle encoder/decoder. `encode` returns the full file map including
/// `manifest.json` and `SHA256SUMS`; the caller stores it as an archive/zip.
abstract final class OfficialMigrationBundleCodec {
  static Map<String, List<int>> encode(OfficialMigrationBundle bundle) {
    if (bundle.bundleVersion != officialMigrationBundleVersion) {
      throw const OfficialMigrationBundleException(
        OfficialMigrationBundleCodes.bundleVersionUnsupported,
        '不支持的迁移包版本',
      );
    }
    if (!OfficialMigrationModes.all.contains(bundle.mode)) {
      throw const OfficialMigrationBundleException(
        OfficialMigrationBundleCodes.manifestInvalid,
        '迁移包模式无效',
      );
    }
    _bundleText(bundle.sourceOwnerAccountId, 'sourceOwnerAccountId');
    final payload = _buildPayload(bundle);
    _checkDuplicates(bundle);
    final manifest = _buildManifest(bundle, payload);
    final manifestBytes = utf8.encode(
      const JsonEncoder.withIndent('  ').convert(manifest),
    );
    final files = <String, List<int>>{
      officialMigrationManifestFile: manifestBytes,
      officialMigrationSumsFile: utf8.encode(_sumsText(payload)),
      ...payload,
    };
    return files;
  }

  /// SHA-256 of the canonical `SHA256SUMS` text for [bundle]'s payload.
  static String digestOf(OfficialMigrationBundle bundle) {
    final payload = _buildPayload(bundle);
    return sha256Hex(utf8.encode(_sumsText(payload)));
  }

  static OfficialMigrationBundle decode(
    Map<String, List<int>> archive, {
    OfficialMigrationBundleLimits limits = OfficialMigrationBundleLimits.defaults,
  }) {
    // --- manifest ---------------------------------------------------------
    final manifestBytes = archive[officialMigrationManifestFile];
    if (manifestBytes == null) {
      throw const OfficialMigrationBundleException(
        OfficialMigrationBundleCodes.manifestMissing,
        '迁移包缺少 manifest.json',
      );
    }
    if (manifestBytes.length > limits.maxManifestBytes) {
      throw const OfficialMigrationBundleException(
        OfficialMigrationBundleCodes.manifestTooLarge,
        '迁移包 manifest 过大',
      );
    }
    if (archive.length > limits.maxFiles) {
      throw const OfficialMigrationBundleException(
        OfficialMigrationBundleCodes.limitExceeded,
        '迁移包文件数超过上限',
      );
    }
    var archiveBytes = 0;
    for (final bytes in archive.values) {
      archiveBytes += bytes.length;
    }
    if (archiveBytes > limits.maxBundleBytes) {
      throw const OfficialMigrationBundleException(
        OfficialMigrationBundleCodes.limitExceeded,
        '迁移包总大小超过上限',
      );
    }

    late final Map<String, Object?> manifest;
    try {
      manifest = _bundleMap(
        jsonDecode(utf8.decode(manifestBytes)),
        'manifest',
      );
    } on FormatException {
      throw const OfficialMigrationBundleException(
        OfficialMigrationBundleCodes.manifestInvalid,
        '迁移包 manifest 格式无效',
      );
    }
    const manifestKeys = <String>{
      'format',
      'bundleVersion',
      'createdAtMs',
      'mode',
      'sourceOwnerAccountId',
      'aiProfiles',
      'domains',
      'excluded',
      'totalBytes',
    };
    if (manifest.keys.any((key) => !manifestKeys.contains(key))) {
      throw const OfficialMigrationBundleException(
        OfficialMigrationBundleCodes.manifestInvalid,
        '迁移包 manifest 含未知字段',
      );
    }
    if (manifest['format'] != officialMigrationFormat) {
      throw const OfficialMigrationBundleException(
        OfficialMigrationBundleCodes.manifestInvalid,
        '迁移包格式标记不匹配',
      );
    }
    final version = manifest['bundleVersion'];
    if (version is! int || version != officialMigrationBundleVersion) {
      throw const OfficialMigrationBundleException(
        OfficialMigrationBundleCodes.bundleVersionUnsupported,
        '迁移包版本不受支持（旧版本已停用，请使用当前版本重新导出）',
      );
    }
    final mode = manifest['mode'];
    if (mode is! String || !OfficialMigrationModes.all.contains(mode)) {
      throw const OfficialMigrationBundleException(
        OfficialMigrationBundleCodes.manifestInvalid,
        '迁移包模式无效',
      );
    }
    final owner = _bundleText(manifest['sourceOwnerAccountId'], 'sourceOwnerAccountId');
    final createdAt = manifest['createdAtMs'];
    if (createdAt is! int || createdAt < 0) {
      throw const OfficialMigrationBundleException(
        OfficialMigrationBundleCodes.manifestInvalid,
        '迁移包时间无效',
      );
    }
    final rawProfiles = manifest['aiProfiles'];
    if (rawProfiles is! List || rawProfiles.length > limits.maxAiProfiles) {
      throw const OfficialMigrationBundleException(
        OfficialMigrationBundleCodes.manifestInvalid,
        '迁移包 AI 档案列表无效',
      );
    }
    final profiles = <OfficialMigrationAiProfileRef>[];
    final profileIds = <String>{};
    for (final item in rawProfiles) {
      final OfficialMigrationAiProfileRef profile;
      try {
        profile = OfficialMigrationAiProfileRef.fromJson(item);
      } on FormatException {
        throw const OfficialMigrationBundleException(
          OfficialMigrationBundleCodes.manifestInvalid,
          '迁移包 AI 档案条目无效',
        );
      }
      if (!profileIds.add(profile.sourceAiProfileId)) {
        throw const OfficialMigrationBundleException(
          OfficialMigrationBundleCodes.manifestInvalid,
          '迁移包 AI 档案重复',
        );
      }
      profiles.add(profile);
    }
    final excluded = manifest['excluded'];
    if (excluded is! List || excluded.length > 64) {
      throw const OfficialMigrationBundleException(
        OfficialMigrationBundleCodes.manifestInvalid,
        '迁移包排除声明无效',
      );
    }
    final excludedSet = <String>{
      for (final item in excluded)
        if (item is String) item else '',
    };
    for (final required in officialMigrationRequiredExcludedDomains) {
      if (!excludedSet.contains(required)) {
        throw OfficialMigrationBundleException(
          OfficialMigrationBundleCodes.manifestInvalid,
          '迁移包必须声明排除 $required',
        );
      }
    }
    final rawDomains = manifest['domains'];
    if (rawDomains is! Map || rawDomains.isEmpty) {
      throw const OfficialMigrationBundleException(
        OfficialMigrationBundleCodes.manifestInvalid,
        '迁移包 domains 无效',
      );
    }
    final totalBytes = manifest['totalBytes'];
    if (totalBytes is! int || totalBytes < 0) {
      throw const OfficialMigrationBundleException(
        OfficialMigrationBundleCodes.manifestInvalid,
        '迁移包 totalBytes 无效',
      );
    }

    // --- SHA256SUMS -------------------------------------------------------
    final sumsBytes = archive[officialMigrationSumsFile];
    if (sumsBytes == null) {
      throw const OfficialMigrationBundleException(
        OfficialMigrationBundleCodes.sumsMissing,
        '迁移包缺少 SHA256SUMS',
      );
    }
    if (sumsBytes.length > limits.maxSumsBytes) {
      throw const OfficialMigrationBundleException(
        OfficialMigrationBundleCodes.limitExceeded,
        'SHA256SUMS 过大',
      );
    }
    final sums = <String, String>{};
    final sumsText = utf8.decode(sumsBytes, allowMalformed: false);
    for (final line in const LineSplitter().convert(sumsText)) {
      if (line.isEmpty) continue;
      final match = RegExp(r'^([0-9a-f]{64})  (.+)$').firstMatch(line);
      if (match == null) {
        throw const OfficialMigrationBundleException(
          OfficialMigrationBundleCodes.sumsInvalid,
          'SHA256SUMS 行格式无效',
        );
      }
      final path = match.group(2)!;
      if (sums.containsKey(path)) {
        throw const OfficialMigrationBundleException(
          OfficialMigrationBundleCodes.duplicateFile,
          'SHA256SUMS 路径重复',
        );
      }
      sums[path] = match.group(1)!;
    }

    // --- domain summaries + per-file checks --------------------------------
    final manifestFiles = <String, ({int size, String sha256})>{};
    final domains = <String, Map<String, Object?>>{};
    for (final entry in rawDomains.entries) {
      final name = entry.key;
      if (name is! String) {
        throw const OfficialMigrationBundleException(
          OfficialMigrationBundleCodes.manifestInvalid,
          '迁移包 domain 名称无效',
        );
      }
      if (officialMigrationForbiddenDomains.contains(name)) {
        throw OfficialMigrationBundleException(
          OfficialMigrationBundleCodes.forbiddenDomain,
          '迁移包包含被禁止的域：$name',
        );
      }
      if (!officialMigrationAllowedDomains.contains(name)) {
        throw OfficialMigrationBundleException(
          OfficialMigrationBundleCodes.unknownDomain,
          '迁移包含未知域：$name',
        );
      }
      final summary = _bundleMap(entry.value, 'domain.$name');
      final count = summary['count'];
      final bytes = summary['bytes'];
      final rawFiles = summary['files'];
      if (count is! int ||
          count < 0 ||
          count > limits.maxEntriesPerDomain ||
          bytes is! int ||
          bytes < 0 ||
          rawFiles is! List ||
          rawFiles.isEmpty) {
        throw OfficialMigrationBundleException(
          OfficialMigrationBundleCodes.domainInvalid,
          '迁移包域 $name 摘要无效',
        );
      }
      var domainBytes = 0;
      final files = <({String path, int size, String sha256})>[];
      final seenPaths = <String>{};
      for (final rawFile in rawFiles) {
        final file = _bundleMap(rawFile, 'domain.$name.file');
        final path = file['path'];
        final size = file['size'];
        final sha = file['sha256'];
        if (path is! String ||
            size is! int ||
            size < 0 ||
            sha is! String ||
            !RegExp(r'^[0-9a-f]{64}$').hasMatch(sha)) {
          throw OfficialMigrationBundleException(
            OfficialMigrationBundleCodes.manifestInvalid,
            '迁移包域 $name 文件条目不合法',
          );
        }
        _validatePayloadPath(path, name);
        if (!seenPaths.add(path)) {
          throw const OfficialMigrationBundleException(
            OfficialMigrationBundleCodes.duplicateFile,
            '迁移包文件重复',
          );
        }
        if (manifestFiles.containsKey(path)) {
          throw const OfficialMigrationBundleException(
            OfficialMigrationBundleCodes.duplicateFile,
            '迁移包文件跨域重复',
          );
        }
        if (size > limits.maxFileBytes) {
          throw const OfficialMigrationBundleException(
            OfficialMigrationBundleCodes.limitExceeded,
            '迁移包单文件超过上限',
          );
        }
        final actual = archive[path];
        if (actual == null) {
          throw const OfficialMigrationBundleException(
            OfficialMigrationBundleCodes.missingFile,
            '迁移包缺少声明文件',
          );
        }
        if (actual.length != size) {
          throw const OfficialMigrationBundleException(
            OfficialMigrationBundleCodes.sizeMismatch,
            '迁移包文件大小不符',
          );
        }
        if (sha256Hex(actual) != sha) {
          throw const OfficialMigrationBundleException(
            OfficialMigrationBundleCodes.digestMismatch,
            '迁移包文件摘要不符',
          );
        }
        final expected = sums[path];
        if (expected == null) {
          throw const OfficialMigrationBundleException(
            OfficialMigrationBundleCodes.sumsMissing,
            'SHA256SUMS 缺少文件条目',
          );
        }
        if (expected != sha) {
          throw const OfficialMigrationBundleException(
            OfficialMigrationBundleCodes.digestMismatch,
            'SHA256SUMS 与 manifest 摘要不一致',
          );
        }
        manifestFiles[path] = (size: size, sha256: sha);
        files.add((path: path, size: size, sha256: sha));
        domainBytes += size;
      }
      if (domainBytes != bytes) {
        throw OfficialMigrationBundleException(
          OfficialMigrationBundleCodes.sizeMismatch,
          '迁移包域 $name 字节总数不符',
        );
      }
      domains[name] = <String, Object?>{
        'count': count,
        'bytes': bytes,
        'files': files,
      };
    }

    // Every payload file must be declared, and SHA256SUMS must cover exactly
    // the payload set (never manifest.json / SHA256SUMS itself).
    final payloadPaths = <String>{};
    for (final path in archive.keys) {
      if (path == officialMigrationManifestFile || path == officialMigrationSumsFile) {
        continue;
      }
      if (!manifestFiles.containsKey(path)) {
        throw const OfficialMigrationBundleException(
          OfficialMigrationBundleCodes.unlistedFile,
          '迁移包含未声明的文件',
        );
      }
      payloadPaths.add(path);
    }
    if (payloadPaths.length != manifestFiles.length) {
      throw const OfficialMigrationBundleException(
        OfficialMigrationBundleCodes.missingFile,
        '迁移包缺少声明文件',
      );
    }
    if (sums.length != payloadPaths.length || !sums.keys.every(payloadPaths.contains)) {
      throw const OfficialMigrationBundleException(
        OfficialMigrationBundleCodes.unlistedFile,
        'SHA256SUMS 与载荷文件集不一致',
      );
    }
    var payloadBytes = 0;
    for (final file in manifestFiles.values) {
      payloadBytes += file.size;
    }
    if (payloadBytes != totalBytes) {
      throw const OfficialMigrationBundleException(
        OfficialMigrationBundleCodes.sizeMismatch,
        '迁移包 totalBytes 不符',
      );
    }

    // --- payload decoding --------------------------------------------------
    OfficialMappingMigrationExport? mappingExport;
    if (domains.containsKey('mappings')) {
      final domain = domains['mappings']!;
      final files = domain['files']! as List<({String path, int size, String sha256})>;
      if (files.length != 1 ||
          files.single.path != officialMigrationDomainPaths['mappings']) {
        throw const OfficialMigrationBundleException(
          OfficialMigrationBundleCodes.domainInvalid,
          'mappings 域文件路径无效',
        );
      }
      try {
        mappingExport = OfficialMappingMigrationExport.fromJson(
          jsonDecode(utf8.decode(archive[files.single.path]!)),
        );
      } on FormatException {
        throw const OfficialMigrationBundleException(
          OfficialMigrationBundleCodes.domainInvalid,
          'mappings 域内容无效',
        );
      }
      if (mappingExport.ownerAccountId != owner) {
        throw const OfficialMigrationBundleException(
          OfficialMigrationBundleCodes.domainInvalid,
          'mappings 域归属与迁移包不一致',
        );
      }
      if (mappingExport.mappings.length != domain['count']) {
        throw const OfficialMigrationBundleException(
          OfficialMigrationBundleCodes.domainCountMismatch,
          'mappings 域数量不符',
        );
      }
    }

    List<Object?> domainItems(String name, String expectedPath) {
      final domain = domains[name]!;
      final files = domain['files']! as List<({String path, int size, String sha256})>;
      if (files.length != 1 || files.single.path != expectedPath) {
        throw OfficialMigrationBundleException(
          OfficialMigrationBundleCodes.domainInvalid,
          '$name 域文件路径无效',
        );
      }
      final Object? decoded;
      try {
        decoded = jsonDecode(utf8.decode(archive[expectedPath]!));
      } on FormatException {
        throw OfficialMigrationBundleException(
          OfficialMigrationBundleCodes.domainInvalid,
          '$name 域内容无效',
        );
      }
      final Map<String, Object?> envelope;
      try {
        envelope = _bundleMap(decoded, name);
      } on FormatException {
        throw OfficialMigrationBundleException(
          OfficialMigrationBundleCodes.domainInvalid,
          '$name 域内容无效',
        );
      }
      if (envelope['domain'] != name || envelope['items'] is! List) {
        throw OfficialMigrationBundleException(
          OfficialMigrationBundleCodes.domainInvalid,
          '$name 域内容无效',
        );
      }
      final items = envelope['items']! as List;
      if (envelope['count'] != items.length || items.length != domain['count']) {
        throw OfficialMigrationBundleException(
          OfficialMigrationBundleCodes.domainCountMismatch,
          '$name 域数量不符',
        );
      }
      return items;
    }

    List<T> decodeItems<T>(
      String name,
      String expectedPath,
      T Function(Object? raw) parse,
      String Function(T item) keyOf,
    ) {
      if (!domains.containsKey(name)) return <T>[];
      final items = domainItems(name, expectedPath);
      final out = <T>[];
      final keys = <String>{};
      for (final item in items) {
        final T parsed;
        try {
          parsed = parse(item);
        } on FormatException {
          throw OfficialMigrationBundleException(
            OfficialMigrationBundleCodes.domainInvalid,
            '$name 域条目无效',
          );
        }
        if (!keys.add(keyOf(parsed))) {
          throw OfficialMigrationBundleException(
            OfficialMigrationBundleCodes.domainInvalid,
            '$name 域条目重复',
          );
        }
        out.add(parsed);
      }
      return out;
    }

    final taskCheckpoints = decodeItems<OfficialTaskCheckpoint>(
      'taskCheckpoints',
      officialMigrationDomainPaths['taskCheckpoints']!,
      OfficialTaskCheckpoint.fromJson,
      (item) => item.slotId,
    );
    final unresolvedOperations = decodeItems<OfficialUnresolvedOperation>(
      'unresolvedOperations',
      officialMigrationDomainPaths['unresolvedOperations']!,
      OfficialUnresolvedOperation.fromJson,
      (item) => item.operationKey,
    );
    final approvedMemories = decodeItems<OfficialMigrationApprovedMemory>(
      'approvedMemories',
      officialMigrationDomainPaths['approvedMemories']!,
      OfficialMigrationApprovedMemory.fromJson,
      (item) => item.memoryId,
    );
    final fileIndex = decodeItems<OfficialMigrationFileIndexEntry>(
      'fileIndex',
      officialMigrationDomainPaths['fileIndex']!,
      OfficialMigrationFileIndexEntry.fromJson,
      (item) => item.id,
    );
    final modelIndex = decodeItems<OfficialMigrationModelIndexEntry>(
      'modelIndex',
      officialMigrationDomainPaths['modelIndex']!,
      OfficialMigrationModelIndexEntry.fromJson,
      (item) => item.assetId,
    );

    // --- session archives --------------------------------------------------
    final sessionArchives = <OfficialMigrationArchiveEntry>[];
    if (domains.containsKey('sessionArchives')) {
      final domain = domains['sessionArchives']!;
      final files = domain['files']! as List<({String path, int size, String sha256})>;
      if (!files.any((file) => file.path == officialMigrationArchiveIndexPath)) {
        throw const OfficialMigrationBundleException(
          OfficialMigrationBundleCodes.archiveInvalid,
          'sessionArchives 域缺少索引',
        );
      }
      final indexBytes = archive[officialMigrationArchiveIndexPath]!;
      final Map<String, Object?> index;
      final List<Object?> rawItems;
      try {
        index = _bundleMap(jsonDecode(utf8.decode(indexBytes)), 'sessionArchives');
        final raw = index['items'];
        if (index['domain'] != 'sessionArchives' || raw is! List) {
          throw const FormatException('bad index');
        }
        rawItems = raw;
      } on FormatException {
        throw const OfficialMigrationBundleException(
          OfficialMigrationBundleCodes.archiveInvalid,
          'sessionArchives 索引无效',
        );
      }
      if (index['count'] != rawItems.length ||
          rawItems.length != domain['count'] ||
          rawItems.length > limits.maxArchives) {
        throw const OfficialMigrationBundleException(
          OfficialMigrationBundleCodes.archiveInvalid,
          'sessionArchives 数量不符',
        );
      }
      if (files.length != rawItems.length + 1) {
        throw const OfficialMigrationBundleException(
          OfficialMigrationBundleCodes.archiveInvalid,
          'sessionArchives 文件数不符',
        );
      }
      final archiveFiles = <String, ({int size, String sha256})>{
        for (final file in files)
          if (file.path != officialMigrationArchiveIndexPath)
            file.path: (size: file.size, sha256: file.sha256),
      };
      final archiveIds = <String>{};
      final sessions = <String>{};
      for (final raw in rawItems) {
        final Map<String, Object?> item;
        try {
          item = _bundleMap(raw, 'archiveItem');
        } on FormatException {
          throw const OfficialMigrationBundleException(
            OfficialMigrationBundleCodes.archiveInvalid,
            'sessionArchives 索引条目无效',
          );
        }
        final Object? archiveId = item['archiveId'];
        final Object? sessionId = item['sessionId'];
        final Object? path = item['path'];
        final Object? size = item['size'];
        final Object? sha = item['sha256'];
        if (archiveId is! String ||
            !_isSafeArchiveId(archiveId) ||
            sessionId is! String ||
            sessionId.trim().isEmpty ||
            sessionId.length > 256 ||
            path is! String ||
            path != '$officialMigrationArchiveDir$archiveId.jsonl' ||
            size is! int ||
            sha is! String) {
          throw const OfficialMigrationBundleException(
            OfficialMigrationBundleCodes.archiveInvalid,
            'sessionArchives 索引条目无效',
          );
        }
        if (!archiveIds.add(archiveId) || !sessions.add(sessionId)) {
          throw const OfficialMigrationBundleException(
            OfficialMigrationBundleCodes.archiveInvalid,
            'sessionArchives 条目重复',
          );
        }
        final listed = archiveFiles.remove(path);
        if (listed == null || listed.size != size || listed.sha256 != sha) {
          throw const OfficialMigrationBundleException(
            OfficialMigrationBundleCodes.archiveInvalid,
            'sessionArchives 条目与文件不符',
          );
        }
        final bytes = Uint8List.fromList(archive[path]!);
        if (bytes.length != size || sha256Hex(bytes) != sha) {
          throw const OfficialMigrationBundleException(
            OfficialMigrationBundleCodes.archiveInvalid,
            'sessionArchives 摘要不符',
          );
        }
        final aiProfileId = item['aiProfileId'];
        final ownerAccountId = item['ownerAccountId'];
        if (aiProfileId != null &&
            (aiProfileId is! String || aiProfileId.trim().isEmpty)) {
          throw const OfficialMigrationBundleException(
            OfficialMigrationBundleCodes.archiveInvalid,
            'sessionArchives 条目 AI 档案无效',
          );
        }
        if (ownerAccountId != null &&
            (ownerAccountId is! String || ownerAccountId.trim().isEmpty)) {
          throw const OfficialMigrationBundleException(
            OfficialMigrationBundleCodes.archiveInvalid,
            'sessionArchives 条目归属无效',
          );
        }
        sessionArchives.add(
          OfficialMigrationArchiveEntry(
            archiveId: archiveId,
            sessionId: sessionId,
            bytes: bytes,
            aiProfileId: aiProfileId as String?,
            ownerAccountId: ownerAccountId as String?,
          ),
        );
      }
      if (archiveFiles.isNotEmpty) {
        throw const OfficialMigrationBundleException(
          OfficialMigrationBundleCodes.archiveInvalid,
          'sessionArchives 索引与文件不一致',
        );
      }
    }

    return OfficialMigrationBundle(
      createdAtMs: createdAt,
      mode: mode,
      sourceOwnerAccountId: owner,
      aiProfiles: profiles,
      mappingExport: mappingExport,
      taskCheckpoints: taskCheckpoints,
      unresolvedOperations: unresolvedOperations,
      approvedMemories: approvedMemories,
      fileIndex: fileIndex,
      modelIndex: modelIndex,
      sessionArchives: sessionArchives,
      excluded: excludedSet.where((item) => item.isNotEmpty).toList(),
      bundleVersion: version,
      bundleDigestValue: sha256Hex(sumsBytes),
    );
  }
}

// ---------------------------------------------------------------------------
// Internals
// ---------------------------------------------------------------------------

/// SHA-256 hex digest of [bytes].
String sha256Hex(List<int> bytes) => sha256.convert(bytes).toString();

Map<String, List<int>> _buildPayload(OfficialMigrationBundle bundle) {
  final payload = <String, List<int>>{};
  void addText(String path, Object? json) {
    payload[path] = utf8.encode(const JsonEncoder.withIndent('  ').convert(json));
  }

  final mappingExport = bundle.mappingExport;
  if (mappingExport != null) {
    addText(officialMigrationDomainPaths['mappings']!, mappingExport.toJson());
  }
  if (bundle.taskCheckpoints.isNotEmpty) {
    addText(officialMigrationDomainPaths['taskCheckpoints']!, <String, Object?>{
      'domain': 'taskCheckpoints',
      'count': bundle.taskCheckpoints.length,
      'items': <Object?>[
        for (final item in bundle.taskCheckpoints) item.toJson(),
      ],
    });
  }
  if (bundle.unresolvedOperations.isNotEmpty) {
    addText(
      officialMigrationDomainPaths['unresolvedOperations']!,
      <String, Object?>{
        'domain': 'unresolvedOperations',
        'count': bundle.unresolvedOperations.length,
        'items': <Object?>[
          for (final item in bundle.unresolvedOperations) item.toJson(),
        ],
      },
    );
  }
  if (bundle.approvedMemories.isNotEmpty) {
    addText(officialMigrationDomainPaths['approvedMemories']!, <String, Object?>{
      'domain': 'approvedMemories',
      'count': bundle.approvedMemories.length,
      'items': <Object?>[
        for (final item in bundle.approvedMemories) item.toJson(),
      ],
    });
  }
  if (bundle.fileIndex.isNotEmpty) {
    addText(officialMigrationDomainPaths['fileIndex']!, <String, Object?>{
      'domain': 'fileIndex',
      'count': bundle.fileIndex.length,
      'items': <Object?>[for (final item in bundle.fileIndex) item.toJson()],
    });
  }
  if (bundle.modelIndex.isNotEmpty) {
    addText(officialMigrationDomainPaths['modelIndex']!, <String, Object?>{
      'domain': 'modelIndex',
      'count': bundle.modelIndex.length,
      'items': <Object?>[for (final item in bundle.modelIndex) item.toJson()],
    });
  }
  if (bundle.sessionArchives.isNotEmpty) {
    addText(officialMigrationArchiveIndexPath, <String, Object?>{
      'domain': 'sessionArchives',
      'count': bundle.sessionArchives.length,
      'items': <Object?>[
        for (final archive in bundle.sessionArchives)
          <String, Object?>{
            'archiveId': archive.archiveId,
            'sessionId': archive.sessionId,
            if (archive.aiProfileId != null) 'aiProfileId': archive.aiProfileId,
            if (archive.ownerAccountId != null)
              'ownerAccountId': archive.ownerAccountId,
            'path': archive.path,
            'size': archive.size,
            'sha256': archive.sha256,
          },
      ],
    });
    for (final archive in bundle.sessionArchives) {
      payload[archive.path] = archive.bytes;
    }
  }
  return payload;
}

Map<String, Object?> _buildManifest(
  OfficialMigrationBundle bundle,
  Map<String, List<int>> payload,
) {
  final fileMeta = <String, ({int size, String sha256})>{
    for (final entry in payload.entries)
      entry.key: (size: entry.value.length, sha256: sha256Hex(entry.value)),
  };
  Map<String, Object?> domainSummary(String name, List<String> paths, int count) {
    var bytes = 0;
    final files = <Map<String, Object?>>[];
    for (final path in paths) {
      final meta = fileMeta[path]!;
      bytes += meta.size;
      files.add(<String, Object?>{
        'path': path,
        'size': meta.size,
        'sha256': meta.sha256,
      });
    }
    return <String, Object?>{'count': count, 'bytes': bytes, 'files': files};
  }

  final domains = <String, Object?>{};
  final mappingExport = bundle.mappingExport;
  if (mappingExport != null) {
    domains['mappings'] = domainSummary('mappings', <String>[
      officialMigrationDomainPaths['mappings']!,
    ], mappingExport.mappings.length);
  }
  void textDomain(String name, String path, int count) {
    if (count > 0) domains[name] = domainSummary(name, <String>[path], count);
  }

  textDomain(
    'taskCheckpoints',
    officialMigrationDomainPaths['taskCheckpoints']!,
    bundle.taskCheckpoints.length,
  );
  textDomain(
    'unresolvedOperations',
    officialMigrationDomainPaths['unresolvedOperations']!,
    bundle.unresolvedOperations.length,
  );
  textDomain(
    'approvedMemories',
    officialMigrationDomainPaths['approvedMemories']!,
    bundle.approvedMemories.length,
  );
  textDomain(
    'fileIndex',
    officialMigrationDomainPaths['fileIndex']!,
    bundle.fileIndex.length,
  );
  textDomain(
    'modelIndex',
    officialMigrationDomainPaths['modelIndex']!,
    bundle.modelIndex.length,
  );
  if (bundle.sessionArchives.isNotEmpty) {
    domains['sessionArchives'] = domainSummary(
      'sessionArchives',
      <String>[
        officialMigrationArchiveIndexPath,
        for (final archive in bundle.sessionArchives) archive.path,
      ],
      bundle.sessionArchives.length,
    );
  }
  var totalBytes = 0;
  for (final bytes in payload.values) {
    totalBytes += bytes.length;
  }
  return <String, Object?>{
    'format': officialMigrationFormat,
    'bundleVersion': bundle.bundleVersion,
    'createdAtMs': bundle.createdAtMs,
    'mode': bundle.mode,
    'sourceOwnerAccountId': bundle.sourceOwnerAccountId,
    'aiProfiles': <Object?>[for (final profile in bundle.aiProfiles) profile.toJson()],
    'domains': domains,
    'excluded': <Object?>[...bundle.excluded],
    'totalBytes': totalBytes,
  };
}

String _sumsText(Map<String, List<int>> payload) {
  final paths = payload.keys.toList()..sort();
  final buffer = StringBuffer();
  for (final path in paths) {
    buffer
      ..write(sha256Hex(payload[path]!))
      ..write('  ')
      ..write(path)
      ..write('\n');
  }
  return buffer.toString();
}

void _checkDuplicates(OfficialMigrationBundle bundle) {
  void check(String name, Iterable<String> keys) {
    final seen = <String>{};
    for (final key in keys) {
      if (!seen.add(key)) {
        throw OfficialMigrationBundleException(
          OfficialMigrationBundleCodes.domainInvalid,
          '$name 域存在重复条目',
        );
      }
    }
  }

  check('taskCheckpoints', bundle.taskCheckpoints.map((item) => item.slotId));
  check(
    'unresolvedOperations',
    bundle.unresolvedOperations.map((item) => item.operationKey),
  );
  check('approvedMemories', bundle.approvedMemories.map((item) => item.memoryId));
  check('fileIndex', bundle.fileIndex.map((item) => item.id));
  check('modelIndex', bundle.modelIndex.map((item) => item.assetId));
  final archiveIds = <String>{};
  final archiveSessions = <String>{};
  for (final archive in bundle.sessionArchives) {
    if (!_isSafeArchiveId(archive.archiveId)) {
      throw const OfficialMigrationBundleException(
        OfficialMigrationBundleCodes.pathInvalid,
        '会话归档标识无效',
      );
    }
    if (!archiveIds.add(archive.archiveId) ||
        !archiveSessions.add(archive.sessionId)) {
      throw const OfficialMigrationBundleException(
        OfficialMigrationBundleCodes.archiveInvalid,
        '会话归档重复',
      );
    }
  }
  if (bundle.mappingExport != null) {
    final export = bundle.mappingExport!;
    if (export.ownerAccountId != bundle.sourceOwnerAccountId) {
      throw const OfficialMigrationBundleException(
        OfficialMigrationBundleCodes.domainInvalid,
        'mappings 域归属与迁移包不一致',
      );
    }
  }
}

bool _isSafeArchiveId(String value) =>
    value.isNotEmpty &&
    value.length <= 64 &&
    RegExp(r'^[A-Za-z0-9._-]+$').hasMatch(value) &&
    value != '.' &&
    value != '..';

void _validatePayloadPath(String path, String domain) {
  if (path.isEmpty ||
      path.length > 256 ||
      path.startsWith('/') ||
      path.contains('\\') ||
      path.contains('..') ||
      path.contains('//')) {
    throw const OfficialMigrationBundleException(
      OfficialMigrationBundleCodes.pathInvalid,
      '迁移包文件路径无效',
    );
  }
  final fixed = officialMigrationDomainPaths[domain];
  if (fixed != null) {
    if (path != fixed) {
      throw const OfficialMigrationBundleException(
        OfficialMigrationBundleCodes.pathInvalid,
        '迁移包域文件路径不匹配',
      );
    }
    return;
  }
  if (domain == 'sessionArchives') {
    if (path == officialMigrationArchiveIndexPath) return;
    final match = RegExp(r'^archives/([A-Za-z0-9._-]{1,64})\.jsonl$').firstMatch(path);
    if (match == null || !_isSafeArchiveId(match.group(1)!)) {
      throw const OfficialMigrationBundleException(
        OfficialMigrationBundleCodes.pathInvalid,
        '迁移包归档路径无效',
      );
    }
    return;
  }
  throw const OfficialMigrationBundleException(
    OfficialMigrationBundleCodes.pathInvalid,
    '迁移包文件路径无效',
  );
}

Map<String, Object?> _bundleMap(Object? raw, String what) {
  if (raw is! Map) throw FormatException('invalid_field: $what');
  final out = <String, Object?>{};
  for (final entry in raw.entries) {
    if (entry.key is! String) throw FormatException('invalid_field: $what');
    out[entry.key as String] = entry.value;
  }
  return out;
}

String _bundleText(Object? value, String what, {int max = 256}) {
  if (value is! String || value.trim().isEmpty || value.length > max) {
    throw FormatException('invalid_field: $what');
  }
  return value;
}
