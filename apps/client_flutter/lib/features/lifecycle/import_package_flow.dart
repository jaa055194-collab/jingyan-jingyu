import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';

import '../../net/host_connection.dart';
import '../../net/lifecycle_api.dart';

/// One locally verified v2 account package, ready to register with the host.
/// The manifest object is forwarded exactly as it was hashed; this client
/// never recomputes or rewrites manifest content.
class LoadedAccountPackage {
  LoadedAccountPackage._({
    required this.manifest,
    required this.manifestText,
    required this.sha256sums,
    required this.files,
    required this.totalBytes,
    required this.chunkSizeBytes,
    required this.packageId,
  });

  final Map<String, Object?> manifest;

  /// The raw `manifest.json` text, forwarded byte-exact on register so the
  /// host's packageDigest is computed over exactly these bytes.
  final String manifestText;
  final String sha256sums;
  final Map<String, Uint8List> files;
  final int totalBytes;
  final int chunkSizeBytes;
  final String packageId;

  /// Declared-missing entries from the manifest (manifest-declared absent
  /// model bytes). These are NOT blockers — see [ImportPreflightResponse].
  List<Object?> get declaredMissing {
    final value = manifest['missing'];
    return value is List ? value : const <Object?>[];
  }
}

/// One explicit per-source-AI mapping choice: an existing own profile or
/// `create:true`. Exactly one of the two; no default, no guess.
class ImportMappingChoice {
  const ImportMappingChoice.existing(this.targetAiProfileId) : create = false;
  const ImportMappingChoice.create() : targetAiProfileId = null, create = true;

  final String? targetAiProfileId;
  final bool create;

  Map<String, Object?> toWire() =>
      create ? {'create': true} : {'targetAiProfileId': targetAiProfileId!};
}

/// One progress step of the recovery flow. [fileIndex]/[chunkIndex] are
/// 1-based; [path] is package metadata, never content.
class ImportPackageProgress {
  const ImportPackageProgress({
    required this.phase,
    this.fileIndex = 0,
    this.fileCount = 0,
    this.chunkIndex = 0,
    this.chunkCount = 0,
    this.path,
    this.uploadedBytes = 0,
    this.totalBytes = 0,
  });

  final ImportPhase phase;
  final int fileIndex;
  final int fileCount;
  final int chunkIndex;
  final int chunkCount;
  final String? path;
  final int uploadedBytes;
  final int totalBytes;
}

enum ImportPhase { load, register, upload, preflight, mapping, commit }

/// A target AI profile the current account could receive an imported source.
/// Built from the existing own-AI read route; disabled profiles are excluded.
class ImportTargetProfile {
  const ImportTargetProfile({required this.id, required this.displayName});
  final String id;
  final String displayName;
}

/// v2 account package recovery flow:
/// local zip → parse manifest/SHA256SUMS → register batch → upload v2 file
/// chunks (base64 JSON) → preflight → explicit per-AI mapping (fail-closed) →
/// freeze → commit. Failures keep the batchId and retry the same step; an
/// already published batch returns its original receipt.
///
/// Nothing is sent unless the local package verified against its own
/// manifest and SHA256SUMS first. Safe messages only: never file content,
/// native paths, secrets or upstream error text.
class ImportPackageFlow {
  ImportPackageFlow({
    required this.transport,
    this.maxPackageBytes = defaultMaxPackageBytes,
    this.chunkBytes = importChunkBytes,
  }) : assert(maxPackageBytes > 0),
       assert(chunkBytes > 0);

  static const int defaultMaxPackageBytes = 768 * 1024 * 1024;

  final ImportPackageTransport transport;
  final int maxPackageBytes;
  final int chunkBytes;

  // --- local package load ---------------------------------------------------

  /// Parses and fully verifies a local zip against its manifest and
  /// SHA256SUMS. Declared-missing model bytes are reported, not rejected;
  /// a manifest-listed file that is absent or mismatched IS rejected.
  LoadedAccountPackage loadPackage(Uint8List zipBytes) {
    if (zipBytes.isEmpty || zipBytes.length > maxPackageBytes) {
      throw const ImportPackageException(
        ImportPackageFailure.budgetReached,
        '所选文件为空或超过本机导入上限；已拒绝，不会截断。',
      );
    }
    final Archive archive;
    try {
      archive = ZipDecoder().decodeBytes(zipBytes);
    } on Object {
      throw const ImportPackageException(
        ImportPackageFailure.format,
        '所选文件不是有效的 v2 账号包（ZIP 无法解析）；未开始导入。',
      );
    }
    final entries = <String, List<int>>{};
    for (final file in archive.files) {
      if (!file.isFile) continue;
      final name = file.name;
      if (!_isSafePackagePath(name) || entries.containsKey(name)) {
        throw const ImportPackageException(
          ImportPackageFailure.format,
          '账号包内部路径无效或重复；未开始导入。',
        );
      }
      final content = file.content;
      if (content is! List<int>) {
        throw const ImportPackageException(
          ImportPackageFailure.format,
          '账号包内部文件不可读；未开始导入。',
        );
      }
      entries[name] = content;
    }
    final manifestBytes = entries['manifest.json'];
    final sumsText = entries['SHA256SUMS'];
    if (manifestBytes == null ||
        sumsText == null ||
        manifestBytes.isEmpty ||
        sumsText.isEmpty ||
        manifestBytes.length > 64 * 1024 * 1024) {
      throw const ImportPackageException(
        ImportPackageFailure.format,
        '账号包缺少 manifest.json 或 SHA256SUMS；未开始导入。',
      );
    }
    final Map<String, Object?> manifest;
    try {
      final decoded = jsonDecode(utf8.decode(manifestBytes));
      if (decoded is! Map) {
        throw const FormatException('manifest');
      }
      manifest = decoded.cast<String, Object?>();
    } on FormatException {
      throw const ImportPackageException(
        ImportPackageFailure.format,
        '账号包 manifest.json 无法解析；未开始导入。',
      );
    }
    if (manifest['formatVersion'] != 2) {
      throw const ImportPackageException(
        ImportPackageFailure.format,
        '账号包不是 v2 格式（formatVersion != 2）；请升级后使用对应入口。',
      );
    }
    final chunkSizeBytes = manifest['chunkSizeBytes'];
    final totalBytes = manifest['totalBytes'];
    final packageId = manifest['packageId'];
    final rawFiles = manifest['files'];
    if (chunkSizeBytes is! int ||
        chunkSizeBytes < 1 ||
        chunkSizeBytes > 1024 * 1024 ||
        totalBytes is! int ||
        totalBytes < 0 ||
        totalBytes > maxPackageBytes ||
        packageId is! String ||
        packageId.isEmpty ||
        packageId.length > 256 ||
        rawFiles is! List ||
        rawFiles.isEmpty ||
        rawFiles.length > 100000) {
      throw const ImportPackageException(
        ImportPackageFailure.format,
        '账号包 manifest 无效或超过本机导入上限；未开始导入。',
      );
    }
    final files = <String, Uint8List>{};
    final manifestFiles = <_ManifestFile>[];
    var sum = 0;
    for (final raw in rawFiles) {
      final file = _parseManifestFile(raw, chunkSizeBytes);
      final bytes = entries[file.path];
      if (bytes == null) {
        throw const ImportPackageException(
          ImportPackageFailure.integrity,
          'manifest 声明的文件在包内缺失；已停止导入（声明缺件是阻断项，与清单声明的缺失模型不同）。',
        );
      }
      if (bytes.length != file.size ||
          sha256.convert(bytes).toString() != file.sha256) {
        throw const ImportPackageException(
          ImportPackageFailure.integrity,
          '账号包文件校验失败（长度或 SHA-256 不符）；已停止导入，不会上传不完整的账号包。',
        );
      }
      sum += bytes.length;
      files[file.path] = Uint8List.fromList(bytes);
      manifestFiles.add(file);
    }
    if (sum != totalBytes || files.length != rawFiles.length) {
      throw const ImportPackageException(
        ImportPackageFailure.integrity,
        '账号包文件总数或总大小与 manifest 不一致；已停止导入。',
      );
    }
    if (entries.length != files.length + 2) {
      throw const ImportPackageException(
        ImportPackageFailure.format,
        '账号包包含未在 manifest 中声明的文件；已停止导入。',
      );
    }
    final sums = _parseSums(utf8.decode(sumsText));
    if (sums['manifest.json'] != sha256.convert(manifestBytes).toString()) {
      throw const ImportPackageException(
        ImportPackageFailure.integrity,
        'manifest.json 与 SHA256SUMS 不一致；已停止导入。',
      );
    }
    for (final file in manifestFiles) {
      if (sums[file.path] != file.sha256) {
        throw const ImportPackageException(
          ImportPackageFailure.integrity,
          '文件清单与 SHA256SUMS 不一致；已停止导入。',
        );
      }
    }
    if (sums.length != files.length + 1) {
      throw const ImportPackageException(
        ImportPackageFailure.integrity,
        'SHA256SUMS 条目与文件数量不一致；已停止导入。',
      );
    }
    final missing = manifest['missing'];
    if (missing != null && (missing is! List || missing.length > 1000)) {
      throw const ImportPackageException(
        ImportPackageFailure.format,
        '账号包 manifest 的缺失声明无效；未开始导入。',
      );
    }
    return LoadedAccountPackage._(
      manifest: manifest,
      manifestText: utf8.decode(manifestBytes),
      sha256sums: utf8.decode(sumsText),
      files: Map.unmodifiable(files),
      totalBytes: totalBytes,
      chunkSizeBytes: chunkSizeBytes,
      packageId: packageId,
    );
  }

  // --- host steps -----------------------------------------------------------

  /// Registers the parsed package. A host without the v2 capability (404/405)
  /// surfaces the exact legacy-host notice.
  ///
  /// Host Q5: [mappingVersion] + [confirmCreateCopy] are optional and only
  /// used for an explicitly confirmed new copy; the default call is unchanged.
  Future<ImportBatch> register(
    LoadedAccountPackage package, {
    int? mappingVersion,
    bool confirmCreateCopy = false,
  }) => _guarded(
    () => transport.registerPackage(
      manifest: package.manifest,
      manifestText: package.manifestText,
      sha256sums: package.sha256sums,
      mappingVersion: mappingVersion,
      confirmCreateCopy: confirmCreateCopy,
    ),
  );

  /// Uploads every missing chunk of [batch]. Already verified chunks are
  /// skipped (same batch resume); a 409 content/position conflict stops the
  /// upload without changing the batchId.
  Future<void> uploadAll(
    LoadedAccountPackage package,
    ImportBatch batch, {
    void Function(ImportPackageProgress progress)? onProgress,
  }) async {
    final fileCount = batch.files.length;
    var uploadedTotal = batch.files.fold<int>(
      0,
      (sum, file) => sum + math.min(file.uploadedBytes, file.size),
    );
    // Chunk boundaries must follow the package's own chunkSizeBytes: the
    // host's manifest (and therefore its offsets/digests) were computed with
    // it, never with this client's default chunk size.
    final chunkSize = package.chunkSizeBytes;
    if (chunkSize > chunkBytes) {
      throw const ImportPackageException(
        ImportPackageFailure.format,
        '账号包分块大小超过本客户端上传上限；已停止上传，未发送任何分块。',
      );
    }
    for (var i = 0; i < fileCount; i++) {
      final file = batch.files[i];
      final bytes = package.files[file.path];
      if (bytes == null || bytes.length != file.size) {
        throw const ImportPackageException(
          ImportPackageFailure.format,
          '宿主批次文件与本地账号包不一致；已停止上传，请重新选择本地账号包。',
        );
      }
      final expectedChunks = file.size == 0
          ? 0
          : (file.size + chunkSize - 1) ~/ chunkSize;
      if (file.chunkCount != expectedChunks) {
        throw const ImportPackageException(
          ImportPackageFailure.format,
          '宿主批次分块数与账号包清单不一致；已停止上传，请重试同一批次。',
        );
      }
      for (var index = 0; index < file.chunkCount; index++) {
        final offset = index * chunkSize;
        final end = math.min(offset + chunkSize, file.size);
        if (file.verified && file.uploadedBytes >= end) {
          continue;
        }
        _emit(
          onProgress,
          ImportPackageProgress(
            phase: ImportPhase.upload,
            fileIndex: i + 1,
            fileCount: fileCount,
            chunkIndex: index + 1,
            chunkCount: file.chunkCount,
            path: file.path,
            uploadedBytes: uploadedTotal,
            totalBytes: batch.totalBytes,
          ),
        );
        final slice = Uint8List.sublistView(bytes, offset, end);
        final receipt = await _guarded(
          () => transport.uploadChunk(
            batchId: batch.batchId,
            path: file.path,
            offset: offset,
            dataBase64: base64Encode(slice),
            sha256: sha256.convert(slice).toString(),
          ),
        );
        if (receipt.batchId != batch.batchId ||
            receipt.path != file.path ||
            receipt.size != file.size) {
          throw const ImportPackageException(
            ImportPackageFailure.format,
            '宿主分块回执与请求不一致；已停止上传，请重试同一批次。',
          );
        }
        uploadedTotal = math.max(uploadedTotal, receipt.uploadedBytes);
        _emit(
          onProgress,
          ImportPackageProgress(
            phase: ImportPhase.upload,
            fileIndex: i + 1,
            fileCount: fileCount,
            chunkIndex: index + 1,
            chunkCount: file.chunkCount,
            path: file.path,
            uploadedBytes: uploadedTotal,
            totalBytes: batch.totalBytes,
          ),
        );
      }
    }
    _emit(
      onProgress,
      ImportPackageProgress(
        phase: ImportPhase.preflight,
        uploadedBytes: uploadedTotal,
        totalBytes: batch.totalBytes,
      ),
    );
  }

  Future<ImportPreflightResponse> preflight(String batchId) =>
      _guarded(() => transport.preflightPackage(batchId));

  /// Client-side fail-closed validation before freezing: every source AI must
  /// be mapped exactly once, `create` targets must not collide with existing
  /// targets, and no target may be used twice. Returns the violation or null.
  String? mappingProblem(
    ImportPreflightResponse preflight,
    Map<String, ImportMappingChoice> choices,
  ) {
    final targets = <String>{};
    for (final profile in preflight.sourceAiProfiles) {
      final choice = choices[profile.sourceAiProfileId];
      if (choice == null) {
        return '尚有源 AI 未选择映射目标：${profile.label}';
      }
      if (choice.create) continue;
      final target = choice.targetAiProfileId;
      if (target == null || target.isEmpty) {
        return '尚有源 AI 未选择映射目标：${profile.label}';
      }
      if (!targets.add(target)) {
        return '同一个目标 AI 被多个来源占用，请修正映射。';
      }
    }
    return null;
  }

  Future<ImportMappingResponse> freezeMapping(
    String batchId,
    Map<String, ImportMappingChoice> choices,
  ) => _guarded(
    () => transport.freezeMapping(
      batchId,
      aiMapping: choices.map(
        (source, choice) => MapEntry(source, choice.toWire()),
      ),
    ),
  );

  /// Publishes the batch. Repeating after success returns the original
  /// receipt (host-side idempotency).
  Future<ImportCommitResponse> commit(String batchId) =>
      _guarded(() => transport.commitPackage(batchId));

  /// Reads the persisted batch state for resume decisions.
  Future<ImportBatchStatus> status(String batchId) =>
      _guarded(() => transport.getImportBatch(batchId));

  // --- error mapping --------------------------------------------------------

  Future<T> _guarded<T>(
    Future<T> Function() action, {
    String legacyNote = importLegacyHostNotice,
  }) async {
    try {
      return await action();
    } on ImportPackageException {
      rethrow;
    } on HostRequestException catch (error) {
      if (isLegacyImportHostError(error)) {
        throw ImportPackageException(
          ImportPackageFailure.legacyHost,
          legacyNote,
        );
      }
      if (isCopyConfirmationRequired(error)) {
        // Host Q5: no batch was created. The caller must ask the user for an
        // explicit "create a new copy" confirmation before retrying.
        throw ImportPackageException(
          ImportPackageFailure.copyRequired,
          '该映射版本已在宿主上冻结/发布过；使用新的映射需要显式确认创建新副本'
          '（会再导入一份数据），未确认前宿主不会创建批次。',
          suggestedMappingVersion: suggestedCopyMappingVersion(error),
        );
      }
      switch (error.failure.code) {
        case FailureCode.conflict:
          throw const ImportPackageException(
            ImportPackageFailure.conflict,
            '映射或批次冲突（目标已占用或批次已被替换）；请刷新状态后重试同一批次。',
          );
        case FailureCode.invalidArgument:
          throw const ImportPackageException(
            ImportPackageFailure.rejected,
            '导入请求被宿主拒绝；不会自动重试，也不会改变本地账号包。',
          );
        case FailureCode.notFound:
          throw const ImportPackageException(
            ImportPackageFailure.state,
            '导入批次不存在或已过期，请重新选择本地账号包。',
          );
        default:
          throw const ImportPackageException(
            ImportPackageFailure.unavailable,
            '宿主暂不可用或结果未确认；可稍后重试同一批次。',
          );
      }
    } on FormatException {
      throw const ImportPackageException(
        ImportPackageFailure.format,
        '宿主导入响应无效；请重试或重新开始，不推测结果。',
      );
    } on ArgumentError {
      throw const ImportPackageException(
        ImportPackageFailure.format,
        '导入请求参数无效；未发送或已被拒绝。',
      );
    } on Object {
      throw const ImportPackageException(
        ImportPackageFailure.unavailable,
        '导入失败或结果未确认；可稍后重试同一批次。',
      );
    }
  }

  static void _emit(
    void Function(ImportPackageProgress progress)? onProgress,
    ImportPackageProgress progress,
  ) {
    onProgress?.call(progress);
  }

  _ManifestFile _parseManifestFile(Object? raw, int chunkSizeBytes) {
    const invalid = ImportPackageException(
      ImportPackageFailure.format,
      '账号包 manifest 的文件列表无效；未开始导入。',
    );
    if (raw is! Map) throw invalid;
    final path = raw['path'];
    final size = raw['size'];
    final fileSha = raw['sha256'];
    final kind = raw['kind'];
    final domain = raw['domain'];
    final chunkCount = raw['chunkCount'];
    if (path is! String ||
        !_isSafePackagePath(path) ||
        path == 'manifest.json' ||
        path == 'SHA256SUMS' ||
        size is! int ||
        size < 0 ||
        fileSha is! String ||
        !_sha256Pattern.hasMatch(fileSha) ||
        (kind != 'text' && kind != 'binary') ||
        domain is! String ||
        domain.isEmpty ||
        domain.length > 128 ||
        chunkCount is! int ||
        chunkCount < 0 ||
        (size == 0 && chunkCount != 0) ||
        (size > 0 &&
            chunkCount != (size + chunkSizeBytes - 1) ~/ chunkSizeBytes)) {
      throw invalid;
    }
    return _ManifestFile(
      path: path,
      size: size,
      sha256: fileSha,
      kind: kind,
      domain: domain,
      chunkCount: chunkCount,
    );
  }

  Map<String, String> _parseSums(String text) {
    const invalid = ImportPackageException(
      ImportPackageFailure.integrity,
      'SHA256SUMS 格式无效；已停止导入。',
    );
    final lines = text.split('\n');
    if (lines.isNotEmpty && lines.last.isEmpty) lines.removeLast();
    if (lines.isEmpty || lines.length > 100001) throw invalid;
    final sums = <String, String>{};
    for (final line in lines) {
      if (line.isEmpty ||
          line.length < 67 ||
          line[64] != ' ' ||
          line[65] != ' ') {
        throw invalid;
      }
      final digest = line.substring(0, 64);
      final path = line.substring(66);
      if (!_sha256Pattern.hasMatch(digest) ||
          !_isSafePackagePath(path) ||
          sums.containsKey(path)) {
        throw invalid;
      }
      sums[path] = digest;
    }
    return sums;
  }
}

class _ManifestFile {
  const _ManifestFile({
    required this.path,
    required this.size,
    required this.sha256,
    required this.kind,
    required this.domain,
    required this.chunkCount,
  });
  final String path;
  final int size;
  final String sha256;
  final String kind;
  final String domain;
  final int chunkCount;
}

final RegExp _sha256Pattern = RegExp(r'^[0-9a-f]{64}$');

bool _isSafePackagePath(String path) {
  if (path.isEmpty ||
      path.length > 1024 ||
      path.startsWith('/') ||
      path.contains('\\')) {
    return false;
  }
  if (path.codeUnits.any((unit) => unit < 0x20 || unit == 0x7f)) return false;
  final parts = path.split('/');
  return parts.every((part) => part.isNotEmpty && part != '.' && part != '..');
}

/// Human label for an import failure kind, for tests and honest banners.
String importFailureKindLabel(ImportPackageFailure kind) => switch (kind) {
  ImportPackageFailure.legacyHost => 'legacyHost',
  ImportPackageFailure.conflict => 'conflict',
  ImportPackageFailure.state => 'state',
  ImportPackageFailure.format => 'format',
  ImportPackageFailure.rejected => 'rejected',
  ImportPackageFailure.unavailable => 'unavailable',
  ImportPackageFailure.integrity => 'integrity',
  ImportPackageFailure.budgetReached => 'budget',
  ImportPackageFailure.copyRequired => 'copyRequired',
};

/// Host Q5: the mapping version an explicitly confirmed copy should use.
/// Prefers the version the host suggested on the 409, otherwise one above the
/// highest version this client knows.
int nextCopyMappingVersion({int? hostSuggested, required int knownMax}) {
  if (hostSuggested != null && hostSuggested >= 1) return hostSuggested;
  return (knownMax < 0 ? 0 : knownMax) + 1;
}
