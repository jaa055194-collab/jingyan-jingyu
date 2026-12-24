/// `drill`: unpack into an explicit work directory and run the restored-data
/// probe. Never touches a production data directory.
library;

import 'dart:io';

import 'migration_errors.dart';
import 'package_crypto.dart';
import 'package_extract.dart';
import 'package_format.dart';
import 'package_header.dart';
import 'posix_permissions.dart';
import 'probe.dart';

final class DrillRequest {
  const DrillRequest({
    required this.packagePath,
    required this.workDir,
    required this.passphrase,
    this.packageKdf = const Pbkdf2PackageKdf(),
  });

  final String packagePath;
  final String workDir;
  final List<int> passphrase;
  final PackageKdf packageKdf;
}

final class DrillResult {
  const DrillResult({
    required this.workDir,
    required this.packageSha256,
    required this.memberCount,
    required this.payloadBytes,
    required this.header,
    required this.probe,
    required this.memberPaths,
  });

  final String workDir;
  final String packageSha256;
  final int memberCount;
  final int payloadBytes;
  final PackageHeader header;
  final ProbeResult probe;
  final List<String> memberPaths;
}

/// 隔离工作目录守卫（R3/E2 复用）：必须不存在或为空目录、不是符号链接/文件；
/// 创建后尽量设 0700。返回绝对路径。`drillHostPackage` 与恢复演练 CLI 共用。
Future<String> prepareIsolatedWorkDir(String workDirPath) async {
  final workDir = Directory(workDirPath).absolute;
  final type = await FileSystemEntity.type(workDir.path, followLinks: false);
  if (type == FileSystemEntityType.link) {
    throw const MigrationException.usage(
      'work_dir_is_symlink',
      '演练目录是符号链接，拒绝使用',
    );
  }
  if (type == FileSystemEntityType.file) {
    throw const MigrationException.usage('work_dir_is_file', '演练路径已存在且不是目录');
  }
  if (type == FileSystemEntityType.directory) {
    if (!await workDir.list(followLinks: false).isEmpty) {
      throw const MigrationException.usage(
        'work_dir_not_empty',
        '演练目录必须不存在或为空目录',
      );
    }
  } else {
    await workDir.create(recursive: true);
  }
  applyPosixMode(workDir.path, posixMode0700);
  return workDir.path;
}

/// Unpacks the package into [DrillRequest.workDir] and probes the restored DB.
///
/// The work directory is intentionally preserved for human inspection. The raw
/// `kek.bin` member is kept in memory only and is never written there.
Future<DrillResult> drillHostPackage(DrillRequest request) async {
  final workDir = Directory(await prepareIsolatedWorkDir(request.workDir));

  final packageSha256 = await sha256FileHex(request.packagePath);
  final reader = await PackageReader.open(
    request.packagePath,
    passphrase: request.passphrase,
    packageKdf: request.packageKdf,
  );
  ExtractedPackage? extracted;
  try {
    extracted = await extractPackageToDirectory(
      reader: reader,
      target: workDir,
    );
    final probe = await probeHostDatabase(
      databasePath: '${workDir.path}${Platform.pathSeparator}host.sqlite',
      kek: extracted.kek,
    );
    return DrillResult(
      workDir: workDir.path,
      packageSha256: packageSha256,
      memberCount: extracted.memberCount,
      payloadBytes: extracted.payloadBytes,
      header: reader.header,
      probe: probe,
      memberPaths: extracted.memberPaths,
    );
  } finally {
    extracted?.destroy();
    await reader.close();
  }
}
