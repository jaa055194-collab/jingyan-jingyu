/// Host data export: consistent SQLite snapshot, media/env/KEK collection and
/// atomic encrypted-package publication.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sqlite3/sqlite3.dart' as sqlite;

import '../config.dart';
import 'database_summary.dart';
import 'kek_codec.dart';
import 'member_paths.dart';
import 'migration_errors.dart';
import 'package_crypto.dart';
import 'package_format.dart';
import 'package_header.dart';

/// Inputs for [exportHostData].
final class ExportRequest {
  const ExportRequest({
    required this.dataDir,
    required this.outputPath,
    required this.passphrase,
    required this.kekCodec,
    this.online = false,
    this.includeLogs = false,
    this.kdfIterations = packageKdfIterations,
    this.packageKdf = const Pbkdf2PackageKdf(),
    this.clock,
  });

  final String dataDir;
  final String outputPath;
  final List<int> passphrase;
  final HostKekCodec kekCodec;

  /// Permit exporting while the host is running (SQLite online backup API).
  final bool online;

  /// Include `<dataDir>/logs/**` and top-level `*.log` files.
  final bool includeLogs;

  final int kdfIterations;
  final PackageKdf packageKdf;
  final DateTime Function()? clock;
}

final class ExportResult {
  const ExportResult({
    required this.package,
    required this.header,
    required this.database,
    required this.mediaFileCount,
    required this.logFileCount,
  });

  final PackageWriteResult package;
  final PackageHeader header;
  final DatabaseSummary database;
  final int mediaFileCount;
  final int logFileCount;
}

/// Exports [ExportRequest.dataDir] to an encrypted migration package.
///
/// Member layout: `host.sqlite` (consistent snapshot), `media/**`, optional
/// `host.env`, optional `voice-vendor.json`, optional `logs/**`, and `kek.bin`
/// (raw 32-byte KEK, only ever inside the encrypted payload). WAL/SHM files and
/// the platform-protected `<db>.kek` file are never copied as-is.
Future<ExportResult> exportHostData(ExportRequest request) async {
  if (request.passphrase.isEmpty) {
    throw const MigrationException.usage('passphrase_empty', '迁移口令不能为空');
  }
  final dataDir = Directory(request.dataDir).absolute;
  if (!await _isDirectory(dataDir)) {
    throw const MigrationException.usage('data_dir_missing', '数据目录不存在');
  }
  final databaseFile = File(_join(dataDir.path, 'host.sqlite'));
  if (!await _isRegularFile(databaseFile)) {
    throw const MigrationException.usage(
      'host_database_missing',
      '数据目录中没有 host.sqlite',
    );
  }
  final outputPath = File(request.outputPath).absolute.path;
  if (await File(outputPath).exists()) {
    throw const MigrationException.usage('output_exists', '输出文件已存在，拒绝覆盖');
  }
  final outputParent = Directory(File(outputPath).parent.path);
  if (!await outputParent.exists()) {
    await outputParent.create(recursive: true);
  }

  final tempDir = await Directory.systemTemp.createTemp('jingyu-export-');
  Uint8List? kek;
  try {
    final snapshotPath = _join(tempDir.path, 'host.sqlite');
    if (request.online) {
      await _onlineSnapshot(databaseFile.path, snapshotPath);
    } else {
      await _stoppedSnapshot(databaseFile, snapshotPath);
    }
    final summary = HostDatabaseReader.open(
      snapshotPath,
      failureKind: MigrationFailureKind.usage,
    ).summarise();

    final members = <PackageMemberSource>[
      FilePackageMember(
        path: 'host.sqlite',
        file: File(snapshotPath),
        size: await File(snapshotPath).length(),
        mode: '0600',
      ),
    ];
    final mediaCount = await _collectTree(
      members,
      Directory(_join(dataDir.path, 'media')),
      'media/',
      mode: '0644',
    );
    await _addOptionalFile(
      members,
      File(_join(dataDir.path, 'host.env')),
      'host.env',
      mode: '0600',
    );
    await _addOptionalFile(
      members,
      File(_join(dataDir.path, 'voice-vendor.json')),
      'voice-vendor.json',
      mode: '0600',
    );
    var logCount = 0;
    if (request.includeLogs) {
      logCount += await _collectTree(
        members,
        Directory(_join(dataDir.path, 'logs')),
        'logs/',
        mode: '0644',
      );
      logCount += await _collectTopLevelLogs(members, dataDir);
    }

    final kekPath = _join(dataDir.path, 'host.sqlite.kek');
    kek = await request.kekCodec.read(kekPath);
    if (kek.length != 32) {
      throw const MigrationException.usage(
        'kek_invalid',
        'KEK 长度不是 32 字节，拒绝导出',
      );
    }
    final kekMember = BytesPackageMember(
      path: 'kek.bin',
      bytes: kek,
      mode: '0600',
    );
    members.add(kekMember);

    final material = preparePackageKey(
      request.passphrase,
      iterations: request.kdfIterations,
      kdf: request.packageKdf,
    );
    try {
      final createdAt = (request.clock?.call() ?? DateTime.now())
          .toUtc()
          .toIso8601String();
      final header = PackageHeader(
        version: packageFormatVersion,
        createdAt: createdAt,
        packageId: base64Encode(packageRandomBytes(packageIdLength)),
        source: PackageSourceInfo(
          platform: Platform.operatingSystem,
          hostVersion: const HostConfig().hostVersion,
          dataDirName: _directoryName(dataDir),
        ),
        database: PackageDatabaseInfo(
          userVersion: summary.userVersion,
          integrityCheck: summary.integrityCheck,
          schemaVersion: summary.schemaVersion,
          migrationCount: summary.migrationCount,
          tableCounts: summary.tableCounts,
        ),
        kdf: PackageKdfInfo(
          name: packageKdfName,
          iterations: material.iterations,
          salt: material.salt,
          verifier: material.verifier,
        ),
        cipher: const PackageCipherInfo(
          name: packageCipherName,
          chunkSize: packageChunkSize,
        ),
      );
      final written = await writeMigrationPackage(
        outputPath: outputPath,
        header: header,
        keyMaterial: material,
        members: members,
      );
      return ExportResult(
        package: written,
        header: header,
        database: summary,
        mediaFileCount: mediaCount,
        logFileCount: logCount,
      );
    } finally {
      material.destroy();
      kekMember.destroy();
    }
  } finally {
    if (kek != null) kek.fillRange(0, kek.length, 0);
    try {
      await tempDir.delete(recursive: true);
    } catch (_) {
      // Best effort: never mask the primary result/error.
    }
  }
}

Future<void> _stoppedSnapshot(File databaseFile, String snapshotPath) async {
  for (final suffix in ['-wal', '-journal']) {
    final sidecar = File('${databaseFile.path}$suffix');
    if (await sidecar.exists() && await sidecar.length() > 0) {
      throw const MigrationException.usage(
        'host_running_requires_online',
        '检测到非空的 SQLite 旁路文件：宿主可能正在运行。请先停止宿主，或使用 --online',
      );
    }
  }
  await databaseFile.copy(snapshotPath);
}

Future<void> _onlineSnapshot(String sourcePath, String snapshotPath) async {
  sqlite.Database? source;
  sqlite.Database? target;
  try {
    source = sqlite.sqlite3.open(sourcePath, mode: sqlite.OpenMode.readOnly);
    target = sqlite.sqlite3.open(snapshotPath);
    await source.backup(target, nPage: -1).drain<void>();
  } on sqlite.SqliteException {
    throw const MigrationException.usage(
      'online_backup_failed',
      'SQLite online backup 失败，无法生成一致性快照',
    );
  } finally {
    target?.dispose();
    source?.dispose();
  }
}

Future<int> _collectTree(
  List<PackageMemberSource> members,
  Directory directory,
  String prefix, {
  required String mode,
}) async {
  if (!await directory.exists()) return 0;
  var count = 0;
  await for (final entity in directory.list(
    recursive: true,
    followLinks: false,
  )) {
    if (entity is Link) {
      throw const MigrationException.usage(
        'symlink_rejected',
        '数据目录包含符号链接，拒绝导出（fail-closed）',
      );
    }
    if (entity is! File) continue;
    final stat = await entity.stat();
    if (stat.type != FileSystemEntityType.file) continue;
    members.add(
      FilePackageMember(
        path: '$prefix${memberPathForFile(directory, entity)}',
        file: entity,
        size: stat.size,
        mode: mode,
      ),
    );
    count++;
  }
  return count;
}

Future<int> _collectTopLevelLogs(
  List<PackageMemberSource> members,
  Directory dataDir,
) async {
  var count = 0;
  await for (final entity in dataDir.list(followLinks: false)) {
    if (entity is! File) continue;
    final name = entity.uri.pathSegments.last;
    if (!name.toLowerCase().endsWith('.log')) continue;
    final stat = await entity.stat();
    if (stat.type != FileSystemEntityType.file) continue;
    members.add(
      FilePackageMember(
        path: 'logs/$name',
        file: entity,
        size: stat.size,
        mode: '0644',
      ),
    );
    count++;
  }
  return count;
}

Future<void> _addOptionalFile(
  List<PackageMemberSource> members,
  File file,
  String memberPath, {
  required String mode,
}) async {
  if (!await file.exists()) return;
  final stat = await file.stat();
  if (stat.type != FileSystemEntityType.file) {
    throw const MigrationException.usage(
      'member_not_regular_file',
      '待导出成员不是普通文件，拒绝导出（fail-closed）',
    );
  }
  members.add(
    FilePackageMember(
      path: memberPath,
      file: file,
      size: stat.size,
      mode: mode,
    ),
  );
}

Future<bool> _isDirectory(Directory directory) async =>
    await FileSystemEntity.type(directory.path, followLinks: false) ==
    FileSystemEntityType.directory;

Future<bool> _isRegularFile(File file) async =>
    await FileSystemEntity.type(file.path, followLinks: false) ==
    FileSystemEntityType.file;

String _join(String root, String relative) =>
    '$root${Platform.pathSeparator}$relative';

String _directoryName(Directory directory) {
  final segments = directory.uri.pathSegments
      .where((segment) => segment.isNotEmpty)
      .toList();
  return segments.isEmpty ? directory.path : segments.last;
}
