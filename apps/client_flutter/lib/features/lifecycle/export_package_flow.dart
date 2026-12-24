import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';

import '../../net/host_connection.dart';
import '../../net/lifecycle_api.dart';
import '../../platform/native_platform.dart';

/// 409: authorization or data changed after the package was created.
const String exportPackageStaleMessage = '授权或数据已变化，旧导出任务已失效，请重新导出';

/// 404: the package is unknown, expired or belongs to another account.
const String exportPackageNotFoundMessage = '导出任务不存在或已过期，请重新创建';

final RegExp _sha256Pattern = RegExp(r'^[0-9a-f]{64}$');

enum ExportPackageFailure {
  stale,
  notFound,
  integrity,
  budget,
  format,
  unavailable,
  save,
}

/// A failure that is safe to show: the message never contains file content,
/// a native path or any secret. [ExportPackageFailure.stale] and
/// [ExportPackageFailure.notFound] carry the two exact contract notices.
class ExportPackageException implements Exception {
  const ExportPackageException(this.kind, this.message);

  final ExportPackageFailure kind;
  final String message;

  @override
  String toString() => message;
}

enum ExportPackagePhase { preflight, create, download, archive, save }

/// One progress step. [fileIndex] is 1-based, [chunkIndex] is 1-based while
/// downloading; a zero-length file reports `chunkCount == 0` and is still
/// counted in [fileCount]. [path] is package metadata, not file content.
class ExportPackageProgress {
  const ExportPackageProgress({
    required this.phase,
    this.fileIndex = 0,
    this.fileCount = 0,
    this.chunkIndex = 0,
    this.chunkCount = 0,
    this.path,
  });

  final ExportPackagePhase phase;
  final int fileIndex;
  final int fileCount;
  final int chunkIndex;
  final int chunkCount;
  final String? path;
}

/// Display metadata returned by the platform save dialog. Never a path.
class SavedBackupPackage {
  const SavedBackupPackage({required this.name, required this.bytes});
  final String name;
  final int bytes;
}

/// Explicit local-save boundary for a completed, verified account-package zip.
///
/// Implementations return null when the user cancels and must never expose an
/// absolute path or the written content to the caller.
abstract interface class BackupPackageStore {
  Future<SavedBackupPackage?> savePackage(String suggestedName, Uint8List bytes);
}

/// Platform bridge implementation. The system document picker is the only
/// writer; the flow calls this only after every chunk and the final zip are
/// verified.
class NativeBackupPackageStore implements BackupPackageStore {
  NativeBackupPackageStore(this.platform);
  final NativePlatform platform;

  @override
  Future<SavedBackupPackage?> savePackage(
    String suggestedName,
    Uint8List bytes,
  ) async {
    final saved = await platform.saveBackupFile(
      suggestedName: suggestedName,
      bytes: bytes,
      mime: 'application/zip',
    );
    return saved == null
        ? null
        : SavedBackupPackage(name: saved.name, bytes: saved.bytes);
  }
}

/// The completed flow. [saved] is null when the user cancelled the save
/// dialog; [zipBytes] and [entryCount] still describe the zip that was built.
class ExportPackageResult {
  const ExportPackageResult._({
    required this.preflight,
    required this.package,
    required this.suggestedName,
    required this.saved,
    required this.zipBytes,
    required this.entryCount,
  });

  final LifecycleExportPreflightV2 preflight;
  final LifecycleExportPackage package;
  final String suggestedName;
  final SavedBackupPackage? saved;
  final int zipBytes;
  final int entryCount;

  bool get canceled => saved == null;
}

/// One zip entry. Built in memory only after its bytes were verified.
class _PackageEntry {
  const _PackageEntry(this.path, this.bytes);
  final String path;
  final Uint8List bytes;
}

/// v2 account package flow: preflight → create → download every chunk → verify
/// every chunk and every file → build one zip → explicit platform save.
///
/// Nothing is written to the store unless every byte was verified and the zip
/// fits the configured budget. A stale package (409) is never retried.
class ExportPackageFlow {
  ExportPackageFlow({
    required this.transport,
    required this.store,
    this.maxPackageBytes = defaultMaxPackageBytes,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now,
       assert(maxPackageBytes > 0);

  static const int defaultMaxPackageBytes = 768 * 1024 * 1024;

  final ExportPackageTransport transport;
  final BackupPackageStore store;
  final int maxPackageBytes;
  final DateTime Function() _now;

  /// Read-only preflight used by the screen's explicit "预检导出范围" action.
  Future<LifecycleExportPreflightV2> fetchPreflight() =>
      _guarded(transport.preflightV2);

  Future<ExportPackageResult> run({
    void Function(ExportPackageProgress progress)? onProgress,
  }) async {
    _emit(onProgress, const ExportPackageProgress(phase: ExportPackagePhase.preflight));
    final preflight = await fetchPreflight();

    _emit(onProgress, const ExportPackageProgress(phase: ExportPackagePhase.create));
    final package = await _guarded(transport.createPackage);
    if (package.totalBytes > maxPackageBytes) {
      throw _budgetException(package.totalBytes);
    }

    final entries = await _downloadAll(package, onProgress);

    _emit(onProgress, const ExportPackageProgress(phase: ExportPackagePhase.archive));
    final zip = _encodeZip(entries);
    if (zip.length > maxPackageBytes) {
      throw _budgetException(zip.length);
    }
    final suggestedName = suggestedPackageFileName(package, now: _now);

    _emit(onProgress, const ExportPackageProgress(phase: ExportPackagePhase.save));
    SavedBackupPackage? saved;
    try {
      saved = await store.savePackage(suggestedName, zip);
    } on Object {
      throw const ExportPackageException(
        ExportPackageFailure.save,
        '账号包保存失败或结果未确认；不会自动重试。',
      );
    }
    if (saved != null && saved.bytes != zip.length) {
      throw const ExportPackageException(
        ExportPackageFailure.save,
        '账号包保存结果未确认；不会自动重试。',
      );
    }
    return ExportPackageResult._(
      preflight: preflight,
      package: package,
      suggestedName: suggestedName,
      saved: saved,
      zipBytes: zip.length,
      entryCount: entries.length,
    );
  }

  Future<List<_PackageEntry>> _downloadAll(
    LifecycleExportPackage package,
    void Function(ExportPackageProgress progress)? onProgress,
  ) async {
    final manifestBytes = Uint8List.fromList(utf8.encode(jsonEncode(package.manifest)));
    final sumsBytes = Uint8List.fromList(utf8.encode(package.sha256sums));
    _verifySums(package, manifestBytes);

    final entries = <_PackageEntry>[
      _PackageEntry('manifest.json', manifestBytes),
      _PackageEntry('SHA256SUMS', sumsBytes),
    ];
    final fileCount = package.files.length;
    for (var i = 0; i < fileCount; i++) {
      final file = package.files[i];
      if (file.path == 'manifest.json' || file.path == 'SHA256SUMS') {
        throw _integrity(
          '导出包文件列表与清单元文件重名，已停止导出；不会保存不完整的账号包。',
        );
      }
      final bytes = await _downloadFile(
        package,
        file,
        fileIndex: i + 1,
        fileCount: fileCount,
        onProgress: onProgress,
      );
      entries.add(_PackageEntry(file.path, bytes));
    }
    return entries;
  }

  Future<Uint8List> _downloadFile(
    LifecycleExportPackage package,
    LifecycleExportPackageFile file, {
    required int fileIndex,
    required int fileCount,
    required void Function(ExportPackageProgress progress)? onProgress,
  }) async {
    if (file.size == 0) {
      _emit(
        onProgress,
        ExportPackageProgress(
          phase: ExportPackagePhase.download,
          fileIndex: fileIndex,
          fileCount: fileCount,
          chunkIndex: 0,
          chunkCount: 0,
          path: file.path,
        ),
      );
      // An empty file has a real digest and a real zero-length zip entry. It
      // is never skipped; verify the host's empty digest instead of trusting it.
      if (file.sha256 != sha256.convert(const <int>[]).toString()) {
        throw _integrity(
          '导出包空文件 sha256 校验失败，已停止导出；不会保存不完整的账号包。',
        );
      }
      return Uint8List(0);
    }
    final builder = BytesBuilder(copy: false);
    for (var index = 0; index < file.chunkCount; index++) {
      final offset = index * package.chunkSizeBytes;
      final remaining = file.size - offset;
      final expectedLength = math.min(package.chunkSizeBytes, remaining);
      _emit(
        onProgress,
        ExportPackageProgress(
          phase: ExportPackagePhase.download,
          fileIndex: fileIndex,
          fileCount: fileCount,
          chunkIndex: index + 1,
          chunkCount: file.chunkCount,
          path: file.path,
        ),
      );
      final chunk = await _guarded(
        () => transport.downloadChunk(
          packageId: package.packageId,
          path: file.path,
          chunkIndex: index,
          maxChunkBytes: expectedLength,
        ),
      );
      _verifyChunk(
        package,
        file,
        index: index,
        expectedLength: expectedLength,
        chunk: chunk,
      );
      builder.add(chunk.bytes);
    }
    final bytes = builder.takeBytes();
    if (bytes.length != file.size) {
      throw _integrity(
        '导出包文件长度与宿主清单不一致，已停止导出；不会保存不完整的账号包。',
      );
    }
    if (sha256.convert(bytes).toString() != file.sha256) {
      throw _integrity(
        '导出包文件 sha256 校验失败，已停止导出；不会保存不完整的账号包。',
      );
    }
    return bytes;
  }

  void _verifyChunk(
    LifecycleExportPackage package,
    LifecycleExportPackageFile file, {
    required int index,
    required int expectedLength,
    required LifecycleExportChunk chunk,
  }) {
    final offset = index * package.chunkSizeBytes;
    if (chunk.packageId != package.packageId ||
        chunk.path != file.path ||
        chunk.index != index ||
        chunk.chunkCount != file.chunkCount ||
        chunk.offset != offset ||
        chunk.fileSize != file.size ||
        chunk.fileSha256 != file.sha256 ||
        chunk.bytes.length != expectedLength) {
      throw _integrity(
        '导出包分块元数据与宿主清单不一致，已停止导出；不会保存不完整的账号包。',
      );
    }
    if (sha256.convert(chunk.bytes).toString() != chunk.chunkSha256) {
      throw _integrity(
        '导出包分块 sha256 校验失败，已停止导出；不会保存不完整的账号包。',
      );
    }
  }

  /// Re-encode the host's manifest object in its original key order and check
  /// it against the host's SHA256SUMS. Neither the manifest nor the sums are
  /// recomputed: mismatch aborts before any chunk is downloaded.
  void _verifySums(LifecycleExportPackage package, List<int> manifestBytes) {
    final sums = _parseSums(package.sha256sums);
    final manifestDigest = sha256.convert(manifestBytes).toString();
    if (sums['manifest.json'] != manifestDigest) {
      throw _integrity(
        '导出包 manifest.json 与 SHA256SUMS 不一致，已停止导出；不会保存不完整的账号包。',
      );
    }
    for (final file in package.files) {
      if (sums[file.path] != file.sha256) {
        throw _integrity(
          '导出包文件清单与 SHA256SUMS 不一致，已停止导出；不会保存不完整的账号包。',
        );
      }
    }
    if (sums.length != package.files.length + 1) {
      throw _integrity(
        'SHA256SUMS 条目与导出包文件数量不一致，已停止导出；不会保存不完整的账号包。',
      );
    }
  }

  Map<String, String> _parseSums(String text) {
    final lines = text.split('\n');
    if (lines.isNotEmpty && lines.last.isEmpty) lines.removeLast();
    if (lines.isEmpty || lines.length > 100001) {
      throw _integrity(
        'SHA256SUMS 格式无效，已停止导出；不会保存不完整的账号包。',
      );
    }
    final sums = <String, String>{};
    for (final line in lines) {
      if (line.isEmpty || line.length < 67 || line[64] != ' ' || line[65] != ' ') {
        throw _integrity(
          'SHA256SUMS 格式无效，已停止导出；不会保存不完整的账号包。',
        );
      }
      final digest = line.substring(0, 64);
      final path = line.substring(66);
      if (!_sha256Pattern.hasMatch(digest) ||
          !_isSafePackagePath(path) ||
          sums.containsKey(path)) {
        throw _integrity(
          'SHA256SUMS 格式无效，已停止导出；不会保存不完整的账号包。',
        );
      }
      sums[path] = digest;
    }
    return sums;
  }

  Uint8List _encodeZip(List<_PackageEntry> entries) {
    final archive = Archive();
    for (final entry in entries) {
      archive.addFile(ArchiveFile(entry.path, entry.bytes.length, entry.bytes));
    }
    try {
      final encoded = ZipEncoder().encode(archive);
      if (encoded == null) {
        throw const FormatException('zip encode failed');
      }
      return Uint8List.fromList(encoded);
    } on Object {
      throw const ExportPackageException(
        ExportPackageFailure.integrity,
        '账号包 ZIP 编码失败，无法导出；没有保存任何文件。',
      );
    }
  }

  Future<T> _guarded<T>(Future<T> Function() action) async {
    try {
      return await action();
    } on ExportPackageException {
      rethrow;
    } on HostRequestException catch (error) {
      switch (error.failure.code) {
        case FailureCode.conflict:
          throw const ExportPackageException(
            ExportPackageFailure.stale,
            exportPackageStaleMessage,
          );
        case FailureCode.notFound:
          throw const ExportPackageException(
            ExportPackageFailure.notFound,
            exportPackageNotFoundMessage,
          );
        case FailureCode.invalidArgument:
          throw const ExportPackageException(
            ExportPackageFailure.format,
            '导出请求无效；不会自动重试，也不会保存不完整的账号包。',
          );
        default:
          throw const ExportPackageException(
            ExportPackageFailure.unavailable,
            '导出失败或结果未确认；不会自动重试，也不会保存不完整的账号包。',
          );
      }
    } on FormatException {
      throw const ExportPackageException(
        ExportPackageFailure.format,
        '导出包响应无效或数据不一致，已停止导出；不会保存不完整的账号包。',
      );
    } on Object {
      throw const ExportPackageException(
        ExportPackageFailure.unavailable,
        '导出失败或结果未确认；不会自动重试，也不会保存不完整的账号包。',
      );
    }
  }

  ExportPackageException _budgetException(int actualBytes) =>
      ExportPackageException(
        ExportPackageFailure.budget,
        '账号包大小 ${_formatBytes(actualBytes)} 超过本机导出上限 '
        '${_formatBytes(maxPackageBytes)}；已拒绝导出，不会截断，也不会保存部分文件。',
      );

  static void _emit(
    void Function(ExportPackageProgress progress)? onProgress,
    ExportPackageProgress progress,
  ) {
    onProgress?.call(progress);
  }
}

ExportPackageException _integrity(String message) =>
    ExportPackageException(ExportPackageFailure.integrity, message);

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

String _formatBytes(int value) {
  const kib = 1024, mib = 1024 * 1024, gib = 1024 * 1024 * 1024;
  if (value >= gib) return '${(value / gib).toStringAsFixed(1)} GiB';
  if (value >= mib) return '${(value / mib).toStringAsFixed(1)} MiB';
  if (value >= kib) return '${(value / kib).toStringAsFixed(1)} KiB';
  return '$value B';
}

/// Deterministic, path-free suggestion for the platform save dialog:
/// `jingyu-account-package-<yyyy-MM-dd>.zip`, using the host's generatedAt date.
String suggestedPackageFileName(
  LifecycleExportPackage package, {
  DateTime Function()? now,
}) {
  final match = RegExp(r'^(\d{4}-\d{2}-\d{2})').firstMatch(package.generatedAt);
  String day;
  if (match != null) {
    day = match.group(1)!;
  } else {
    final date = (now ?? DateTime.now)();
    String two(int value) => value.toString().padLeft(2, '0');
    day = '${date.year.toString().padLeft(4, '0')}-${two(date.month)}-${two(date.day)}';
  }
  return 'jingyu-account-package-$day.zip';
}
