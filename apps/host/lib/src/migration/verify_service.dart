/// `verify`: validate package framing, manifest, member hashes and database
/// integrity without touching a data directory.
library;

import 'dart:io';

import 'database_summary.dart';
import 'migration_errors.dart';
import 'package_crypto.dart';
import 'package_extract.dart';
import 'package_format.dart';
import 'package_header.dart';
import 'posix_permissions.dart';

final class VerifyRequest {
  const VerifyRequest({
    required this.packagePath,
    required this.passphrase,
    this.packageKdf = const Pbkdf2PackageKdf(),
  });

  final String packagePath;
  final List<int> passphrase;
  final PackageKdf packageKdf;
}

final class VerifyResult {
  const VerifyResult({
    required this.packageSha256,
    required this.sidecarMatched,
    required this.memberCount,
    required this.payloadBytes,
    required this.header,
    required this.database,
  });

  final String packageSha256;

  /// null when no `<pkg>.sha256` sidecar exists.
  final bool? sidecarMatched;
  final int memberCount;
  final int payloadBytes;
  final PackageHeader header;
  final DatabaseSummary database;
}

/// Verifies [VerifyRequest.packagePath]; never writes outside a temp directory.
Future<VerifyResult> verifyHostPackage(VerifyRequest request) async {
  final packageFile = File(request.packagePath);
  if (!await packageFile.exists()) {
    throw const MigrationException.usage('package_missing', '迁移包文件不存在');
  }
  final packageSha256 = await sha256FileHex(packageFile.path);
  bool? sidecarMatched;
  final sidecar = File('${request.packagePath}.sha256');
  if (await sidecar.exists()) {
    final expected = _parseSidecar(await sidecar.readAsString());
    sidecarMatched = expected != null && expected == packageSha256;
    if (!sidecarMatched) {
      throw const MigrationException.corrupted(
        'sidecar_mismatch',
        '迁移包 SHA-256 与 .sha256 旁文件不一致',
      );
    }
  }

  final reader = await PackageReader.open(
    request.packagePath,
    passphrase: request.passphrase,
    packageKdf: request.packageKdf,
  );
  final tempDir = await Directory.systemTemp.createTemp('jingyu-verify-');
  ExtractedPackage? extracted;
  try {
    extracted = await extractPackageToDirectory(
      reader: reader,
      target: tempDir,
    );
    applyPosixMode(tempDir.path, posixMode0700);
    final summary = HostDatabaseReader.open(
      '${tempDir.path}${Platform.pathSeparator}host.sqlite',
      failureKind: MigrationFailureKind.corrupted,
    ).summarise();
    return VerifyResult(
      packageSha256: packageSha256,
      sidecarMatched: sidecarMatched,
      memberCount: extracted.memberCount,
      payloadBytes: extracted.payloadBytes,
      header: reader.header,
      database: summary,
    );
  } finally {
    extracted?.destroy();
    await reader.close();
    try {
      await tempDir.delete(recursive: true);
    } catch (_) {
      // Best effort: verification results are not stored on disk.
    }
  }
}

String? _parseSidecar(String content) {
  final parts = content.trim().split(RegExp(r'\s+'));
  if (parts.isEmpty) return null;
  final token = parts.first;
  if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(token)) return null;
  return token;
}
