/// Host data import: staged, fully verified, then atomically published.
library;

import 'dart:io';

import 'delete_watermark_replay.dart';
import 'kek_codec.dart';
import 'member_paths.dart';
import 'migration_errors.dart';
import 'package_crypto.dart';
import 'package_extract.dart';
import 'package_format.dart';
import 'probe.dart';
import 'posix_permissions.dart';

final class ImportRequest {
  const ImportRequest({
    required this.packagePath,
    required this.dataDir,
    required this.passphrase,
    required this.kekCodec,
    this.force = false,
    this.packageKdf = const Pbkdf2PackageKdf(),
    this.clock,
  });

  final String packagePath;
  final String dataDir;
  final List<int> passphrase;
  final HostKekCodec kekCodec;

  /// Rename a non-empty target to `<dir>.pre-import-<UTC>` before publishing.
  final bool force;

  final PackageKdf packageKdf;
  final DateTime Function()? clock;
}

final class ImportResult {
  const ImportResult({
    required this.targetDir,
    required this.preImportDir,
    required this.memberCount,
    required this.payloadBytes,
    required this.probe,
    required this.packageSha256,
  });

  final String targetDir;

  /// Previous target directory preserved by `--force`, if any.
  final String? preImportDir;
  final int memberCount;
  final int payloadBytes;
  final ProbeResult probe;
  final String packageSha256;
}

/// Restores an encrypted migration package into [ImportRequest.dataDir].
///
/// The package is decrypted into a sibling staging directory, every member hash
/// is verified, the database is probed (integrity + KEK + one message body), and
/// the platform-protected KEK is written inside the stage. Only then is the
/// stage renamed to the target. A failure leaves the target untouched.
Future<ImportResult> importHostPackage(ImportRequest request) async {
  if (request.passphrase.isEmpty) {
    throw const MigrationException.usage('passphrase_empty', '迁移口令不能为空');
  }
  final target = Directory(request.dataDir).absolute;
  final targetType = await FileSystemEntity.type(
    target.path,
    followLinks: false,
  );
  if (targetType == FileSystemEntityType.link) {
    throw const MigrationException.usage(
      'target_is_symlink',
      '目标数据目录是符号链接，拒绝导入',
    );
  }
  if (targetType == FileSystemEntityType.file) {
    throw const MigrationException.usage('target_is_file', '目标路径已存在且不是目录');
  }
  final targetExists = targetType == FileSystemEntityType.directory;
  var targetIsEmpty = true;
  if (targetExists) {
    targetIsEmpty = await target.list(followLinks: false).isEmpty;
    if (!targetIsEmpty && !request.force) {
      throw const MigrationException.usage(
        'target_not_empty',
        '目标数据目录非空。确认要覆盖请加 --force（旧目录会改名为 <dir>.pre-import-<时间戳>）',
      );
    }
  }
  final parent = Directory(target.parent.path);
  if (!await parent.exists()) await parent.create(recursive: true);

  final packageSha256 = await sha256FileHex(request.packagePath);
  final reader = await PackageReader.open(
    request.packagePath,
    passphrase: request.passphrase,
    packageKdf: request.packageKdf,
  );
  final stage = await parent.createTemp('.jingyu-import-');
  applyPosixMode(stage.path, posixMode0700);
  ExtractedPackage? extracted;
  String? preImportDir;
  var published = false;
  try {
    extracted = await extractPackageToDirectory(reader: reader, target: stage);
    final restoredDatabasePath = localPathForMember(stage.path, 'host.sqlite');
    final probe = await probeHostDatabase(
      databasePath: restoredDatabasePath,
      kek: extracted.kek,
    );
    // 636: replay the live deletion watermarks **before** the stage can become
    // the target, so a backup never resurrects rows deleted after it was taken.
    await replayLiveDeleteWatermarks(
      liveDatabasePath: localPathForMember(target.path, 'host.sqlite'),
      restoredDatabasePath: restoredDatabasePath,
    );
    // The raw KEK is converted into the target platform protection inside the
    // stage, so a KEK write failure cannot leave a "complete looking" target.
    await request.kekCodec.write(
      localPathForMember(stage.path, 'host.sqlite.kek'),
      extracted.kek,
    );

    if (targetExists) {
      if (targetIsEmpty) {
        await target.delete();
      } else {
        preImportDir = await _uniquePreImportPath(
          target.path,
          request.clock?.call() ?? DateTime.now(),
        );
        await target.rename(preImportDir);
      }
    }
    try {
      await stage.rename(target.path);
      published = true;
    } catch (_) {
      if (preImportDir != null) {
        // Attempt to put the original directory back; report the original
        // failure even if rollback fails.
        try {
          await Directory(preImportDir).rename(target.path);
          preImportDir = null;
        } catch (_) {}
      }
      rethrow;
    }
    applyPosixMode(target.path, posixMode0700);
    return ImportResult(
      targetDir: target.path,
      preImportDir: preImportDir,
      memberCount: extracted.memberCount,
      payloadBytes: extracted.payloadBytes,
      probe: probe,
      packageSha256: packageSha256,
    );
  } finally {
    extracted?.destroy();
    await reader.close();
    if (!published) {
      try {
        if (await stage.exists()) await stage.delete(recursive: true);
      } catch (_) {
        // Best effort cleanup of our own staging directory.
      }
    }
  }
}

Future<String> _uniquePreImportPath(String targetPath, DateTime now) async {
  final stamp = _utcStamp(now);
  var candidate = '$targetPath.pre-import-$stamp';
  var counter = 2;
  while (await Directory(candidate).exists() ||
      await File(candidate).exists()) {
    candidate = '$targetPath.pre-import-$stamp-$counter';
    counter++;
    if (counter > 1000) {
      throw const MigrationException.io(
        'pre_import_path_conflict',
        '无法生成不冲突的 --force 备份目录名',
      );
    }
  }
  return candidate;
}

String _utcStamp(DateTime time) {
  final utc = time.toUtc();
  String two(int value) => value.toString().padLeft(2, '0');
  return '${utc.year}${two(utc.month)}${two(utc.day)}'
      'T${two(utc.hour)}${two(utc.minute)}${two(utc.second)}Z';
}
