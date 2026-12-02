/// Shared package extraction used by `import` and `drill`.
library;

import 'dart:io';
import 'dart:typed_data';

import 'member_paths.dart';
import 'migration_errors.dart';
import 'package_format.dart';
import 'package_header.dart';
import 'posix_permissions.dart';

/// Result of extracting one package into a fresh staging directory.
final class ExtractedPackage {
  const ExtractedPackage({
    required this.manifest,
    required this.memberCount,
    required this.payloadBytes,
    required this.kek,
    required this.memberPaths,
  });

  final PackageManifest manifest;
  final int memberCount;
  final int payloadBytes;

  /// Raw 32-byte KEK from `kek.bin`; never written to disk by extraction.
  final Uint8List kek;
  final List<String> memberPaths;

  bool get hasDatabase => memberPaths.contains('host.sqlite');

  void destroy() => kek.fillRange(0, kek.length, 0);
}

/// Extracts and hash-verifies every payload member into [target].
///
/// Only members inside the documented host layout are materialised; `kek.bin`
/// stays in memory so the raw key never lands on disk.
Future<ExtractedPackage> extractPackageToDirectory({
  required PackageReader reader,
  required Directory target,
}) async {
  final manifest = await reader.readManifest();
  Uint8List? kek;
  var payloadBytes = 0;
  final memberPaths = <String>[];
  try {
    await reader.forEachPayloadMember((member) async {
      final path = validateImportMemberPath(member.path);
      if (path == 'kek.bin') {
        if (member.size != 32) {
          throw const MigrationException.corrupted(
            'kek_invalid',
            '迁移包内 KEK 长度不是 32 字节',
          );
        }
        kek = await member.readAll();
        payloadBytes += member.size;
        return;
      }
      final file = File(localPathForMember(target.path, path));
      await member.writeTo(file);
      if (member.mode == '0600') {
        applyPosixMode(file.path, posixMode0600);
      } else {
        applyPosixMode(file.path, posixMode0644);
      }
      memberPaths.add(path);
      payloadBytes += member.size;
    });
    final extractedKek = kek;
    if (extractedKek == null || !memberPaths.contains('host.sqlite')) {
      throw const MigrationException.corrupted(
        'required_member_missing',
        '迁移包缺少 host.sqlite 或 kek.bin',
      );
    }
    return ExtractedPackage(
      manifest: manifest,
      memberCount: memberPaths.length + 1,
      payloadBytes: payloadBytes,
      kek: extractedKek,
      memberPaths: List.unmodifiable(memberPaths),
    );
  } catch (_) {
    final extractedKek = kek;
    if (extractedKek != null) {
      extractedKek.fillRange(0, extractedKek.length, 0);
    }
    rethrow;
  }
}
