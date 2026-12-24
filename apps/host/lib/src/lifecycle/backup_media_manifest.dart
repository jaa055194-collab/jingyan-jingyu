/// R3/E2 同一时点媒体清单与归档自检（FR-64）。
///
/// 清单从**快照库**（VACUUM INTO 出来的同一时点副本）枚举附件与已上传 VRM
/// 索引，再从媒体目录读取字节并重算大小/SHA-256：
/// * A4 持有在读取字节**之前**登记（`reclaim_holds` 的 `export` 类别——A4 表
///   的 CHECK 只允许 upload/download/export/generation，且 A4 的回收领取对
///   任何未过期持有都拒绝回收）；持有失败 → 整个清单失败，绝不产出部分清单。
/// * 缺失字节记入 `missing[]`（不进 tar）；字节与索引不一致记入 `mismatch[]`，
///   快照服务据此 fail-closed（不发布）。
/// * 设备本地模型从不上传宿主，天然不在清单内；`vrm_assets.backup_excluded`
///   行默认仍纳入 FR-64 备份（该标志只用于导出/导入索引排除），可用
///   `excludeVrmFlagged` 显式排除。
///
/// 同时提供 `checkArchiveAgainstManifest`：对归档成员与清单逐项核对（大小/
/// 摘要/必需成员/无多余媒体成员），支撑“损坏/掉成员/篡改 → fail closed”。
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../references/content_download.dart' show AttachmentHoldRegistry;
import 'backup_models.dart';
import 'backup_tar.dart';

/// 清单构建/自检失败（安全类别码）。
class BackupManifestException implements Exception {
  const BackupManifestException(this.reason);

  final String reason;

  @override
  String toString() => 'BackupManifestException($reason)';
}

/// 把 A4 [AttachmentHoldRegistry] 适配为备份持有端口。
///
/// 使用 `export` 持有类别（A4 `reclaim_holds.holder_kind` 允许的读冻结类别）；
/// 持有者是 `backup:<snapshotId>`，结束时整批释放。
class AttachmentHoldRegistryBackupHold implements BackupHoldPort {
  AttachmentHoldRegistryBackupHold(this.registry);

  final AttachmentHoldRegistry registry;

  static const String holderKind = 'export';

  @override
  Future<void> acquire({
    required String attachmentId,
    required String holderId,
    required Duration ttl,
  }) => registry.acquireHold(
    attachmentId: attachmentId,
    holderKind: holderKind,
    holderId: holderId,
    ttl: ttl,
  );

  @override
  Future<void> releaseAll(String holderId) =>
      registry.releaseHoldsForHolder(holderId);
}

final RegExp _safeId = RegExp(r'^[A-Za-z0-9_-][A-Za-z0-9_.-]{0,95}$');

bool _safeToken(String value) =>
    _safeId.hasMatch(value) && !value.contains('..');

/// 相对路径是否安全（无绝对路径、无 `..`、无反斜杠、段均安全）。
bool _safeRelativePath(String path) {
  if (path.isEmpty || path.startsWith('/') || path.contains('\\')) return false;
  final parts = path.split('/');
  if (parts.length < 2) return false;
  for (final part in parts) {
    if (!_safeToken(part)) return false;
  }
  return true;
}

/// 读取并清点同一时点媒体清单。
class BackupMediaManifestBuilder {
  BackupMediaManifestBuilder({
    required this.reader,
    required this.mediaDir,
    required this.vrmDir,
    this.holds,
    this.holdTtl = const Duration(hours: 1),
    this.includeVrm = true,
    this.excludeVrmFlagged = false,
    this.stagingDir,
  });

  final BackupSnapshotReader reader;
  final String mediaDir;
  final String vrmDir;
  final BackupHoldPort? holds;
  final Duration holdTtl;
  final bool includeVrm;
  final bool excludeVrmFlagged;

  /// 提供时把已验证字节复制到暂存目录（`<staging>/media/...`、`<staging>/vrm/...`），
  /// 随后 tar 直接从暂存副本打包：持有只需覆盖复制阶段，归档字节即清单摘要字节。
  final String? stagingDir;

  String holderIdFor(String snapshotId) => 'backup:$snapshotId';

  Future<BackupManifest> build({
    required String snapshotId,
    required DateTime at,
    bool keyMemberIncluded = false,
  }) async {
    final attachments = await _querySafe(
      'SELECT id, owner_account_id, kind, size, sha256, rel_path '
      'FROM attachments ORDER BY id',
    );
    final refs = await _querySafe(
      'SELECT state, COUNT(*) AS c FROM content_refs GROUP BY state',
    );
    final vrmRows = includeVrm
        ? await _querySafe(
            'SELECT asset_id, owner_id, sha256, size_bytes, backup_excluded '
            'FROM vrm_assets ORDER BY owner_id, asset_id',
          )
        : const <Map<String, Object?>>[];

    // 1) 读取字节之前先登记全部 A4 持有；任何失败都让清单整体失败。
    final holderId = holderIdFor(snapshotId);
    if (holds != null) {
      try {
        for (final row in attachments) {
          final id = row['id']! as String;
          await holds!.acquire(
            attachmentId: id,
            holderId: holderId,
            ttl: holdTtl,
          );
        }
      } catch (_) {
        try {
          await holds!.releaseAll(holderId);
        } catch (_) {
          // 释放失败不覆盖真实失败类别。
        }
        throw const BackupManifestException('hold_failed');
      }
    }

    final entries = <BackupMediaEntry>[];
    final missing = <BackupMediaGap>[];
    final mismatch = <BackupMediaGap>[];
    final counts = <String, int>{};
    final refCounts = <String, int>{};
    final staging = stagingDir;

    try {
      // 2) 附件：附件索引 + 字节。
      counts['attachments'] = attachments.length;
      final kindCounts = <String, int>{};
      for (final row in attachments) {
        final id = row['id']! as String;
        final owner = row['owner_account_id']! as String;
        final kind = row['kind']! as String;
        kindCounts[kind] = (kindCounts[kind] ?? 0) + 1;
        if (!_safeToken(id) || !_safeToken(owner)) {
          throw const BackupManifestException('unsafe_media_id');
        }
        final relPath = row['rel_path']! as String;
        if (!_safeRelativePath(relPath) ||
            relPath != '$owner/$id') {
          throw const BackupManifestException('unsafe_media_path');
        }
        final expectedSize = (row['size']! as num).toInt();
        final expectedSha = (row['sha256']! as String).toLowerCase();
        final staged = staging == null
            ? null
            : File('$staging/media/$id');
        final captured = await _capture(
          File('$mediaDir/$relPath'),
          staged,
        );
        if (captured == null) {
          missing.add(
            BackupMediaGap(kind: 'attachment', id: id, reason: 'blob_missing'),
          );
          continue;
        }
        if (captured.size != expectedSize ||
            captured.sha256 != expectedSha) {
          mismatch.add(
            BackupMediaGap(
              kind: 'attachment',
              id: id,
              reason: captured.size != expectedSize
                  ? 'size_mismatch'
                  : 'sha256_mismatch',
            ),
          );
          await _deleteQuietly(staged);
          continue;
        }
        entries.add(
          BackupMediaEntry(
            kind: 'attachment',
            id: id,
            member: backupMediaMember(id),
            storagePath: relPath,
            ownerId: owner,
            size: captured.size,
            sha256: captured.sha256,
          ),
        );
      }
      final kindKeys = kindCounts.keys.toList()..sort();
      for (final kind in kindKeys) {
        counts['attachment.$kind'] = kindCounts[kind]!;
      }
      counts['attachmentsCaptured'] = entries
          .where((e) => e.kind == 'attachment')
          .length;

      // 3) 已上传 VRM：字节 + 索引摘要（草稿/缺字节单独计数）。
      var vrmDrafts = 0;
      var vrmExcluded = 0;
      var vrmTotal = 0;
      for (final row in vrmRows) {
        final assetId = row['asset_id']! as String;
        final owner = row['owner_id']! as String;
        final sha = (row['sha256'] as String?) ?? '';
        final size = (row['size_bytes'] as num?)?.toInt() ?? 0;
        final flagged = ((row['backup_excluded'] as num?) ?? 0) != 0;
        if (sha.isEmpty || size <= 0) {
          vrmDrafts += 1;
          continue;
        }
        vrmTotal += 1;
        if (excludeVrmFlagged && flagged) {
          vrmExcluded += 1;
          continue;
        }
        if (!_safeToken(assetId) || !_safeToken(owner)) {
          throw const BackupManifestException('unsafe_media_id');
        }
        final relPath = '$owner/$assetId.glb';
        final staged = staging == null
            ? null
            : File('$staging/vrm/$relPath');
        final captured = await _capture(File('$vrmDir/$relPath'), staged);
        if (captured == null) {
          missing.add(
            BackupMediaGap(
              kind: 'vrm',
              id: '$owner/$assetId',
              reason: 'blob_missing',
            ),
          );
          continue;
        }
        if (captured.size != size ||
            captured.sha256 != sha.toLowerCase()) {
          mismatch.add(
            BackupMediaGap(
              kind: 'vrm',
              id: '$owner/$assetId',
              reason: captured.size != size
                  ? 'size_mismatch'
                  : 'sha256_mismatch',
            ),
          );
          await _deleteQuietly(staged);
          continue;
        }
        entries.add(
          BackupMediaEntry(
            kind: 'vrm',
            id: '$owner/$assetId',
            member: backupVrmMember(owner, assetId),
            storagePath: relPath,
            ownerId: owner,
            size: captured.size,
            sha256: captured.sha256,
            backupExcluded: flagged,
          ),
        );
      }
      if (includeVrm) {
        counts['vrmAssets'] = vrmTotal;
        counts['vrmCaptured'] = entries.where((e) => e.kind == 'vrm').length;
        counts['vrmDrafts'] = vrmDrafts;
        counts['vrmExcluded'] = vrmExcluded;
      }

      // 4) content_refs 状态计数（同一点）。
      for (final row in refs) {
        refCounts[row['state']! as String] = (row['c']! as num).toInt();
      }
      refCounts['total'] = refCounts.values.fold<int>(
        0,
        (sum, value) => sum + value,
      );
    } finally {
      if (holds != null) {
        try {
          await holds!.releaseAll(holderId);
        } catch (_) {
          // 持有按 TTL 自然过期；释放失败不改变清单结果。
        }
      }
    }

    entries.sort((a, b) {
      final byKind = a.kind.compareTo(b.kind);
      return byKind != 0 ? byKind : a.id.compareTo(b.id);
    });
    missing.sort((a, b) {
      final byKind = a.kind.compareTo(b.kind);
      return byKind != 0 ? byKind : a.id.compareTo(b.id);
    });
    mismatch.sort((a, b) {
      final byKind = a.kind.compareTo(b.kind);
      return byKind != 0 ? byKind : a.id.compareTo(b.id);
    });
    final digest = BackupManifest.computeDigest(
      snapshotId: snapshotId,
      createdAt: at,
      entries: entries,
      missing: missing,
      mismatch: mismatch,
      counts: counts,
      contentRefCounts: refCounts,
      keyMemberIncluded: keyMemberIncluded,
    );
    return BackupManifest(
      schemaVersion: BackupManifest.currentSchemaVersion,
      snapshotId: snapshotId,
      createdAt: at,
      entries: List.unmodifiable(entries),
      missing: List.unmodifiable(missing),
      mismatch: List.unmodifiable(mismatch),
      counts: Map.unmodifiable(counts),
      contentRefCounts: Map.unmodifiable(refCounts),
      manifestSha256: digest,
      keyMemberIncluded: keyMemberIncluded,
    );
  }

  Future<List<Map<String, Object?>>> _querySafe(String sql) async {
    try {
      return await reader.query(sql);
    } catch (_) {
      throw const BackupManifestException('schema_missing');
    }
  }

  /// 读取字节并（可选）复制到暂存；文件不存在返回 null。
  Future<({int size, String sha256})?> _capture(File source, File? staged) async {
    if (!await source.exists()) return null;
    RandomAccessFile? input;
    IOSink? output;
    try {
      input = await source.open(mode: FileMode.read);
      if (staged != null) {
        await staged.parent.create(recursive: true);
        output = staged.openWrite();
      }
      final capture = _DigestCapture();
      final digestSink = sha256.startChunkedConversion(capture);
      var size = 0;
      while (true) {
        final chunk = await input.read(1 << 20);
        if (chunk.isEmpty) break;
        digestSink.add(chunk);
        size += chunk.length;
        output?.add(chunk);
      }
      digestSink.close();
      if (output != null) {
        await output.flush();
        await output.close();
        output = null;
      }
      return (size: size, sha256: capture.digest.toString());
    } on FileSystemException {
      await _deleteQuietly(staged);
      return null;
    } finally {
      try {
        await input?.close();
      } catch (_) {}
      try {
        await output?.close();
      } catch (_) {}
    }
  }
}

/// 归档成员与清单逐项核对；返回问题列表（空 = 通过）。
///
/// 校验：必需成员（`host.sqlite`、`manifest.json`、按清单的 `host.sqlite.kek`）、
/// 清单内每个媒体成员存在且 size/SHA-256 与清单一致、无清单外媒体/额外成员、
/// `manifest.json` 字节与清单摘要一致。
Future<List<String>> checkArchiveAgainstManifest({
  required File archive,
  required BackupManifest manifest,
}) async {
  final problems = <String>[];
  Map<String, ({int size, String sha256})> members;
  try {
    members = await inspectBackupTar(archive);
  } on BackupTarException catch (error) {
    return ['archive_invalid:${error.reason}'];
  }
  final manifestBytes = utf8.encode(jsonEncode(manifest.toJson()));
  final expectedManifestSha = sha256.convert(manifestBytes).toString();

  if (!members.containsKey(backupDatabaseMember)) {
    problems.add('missing_member:$backupDatabaseMember');
  }
  if (!members.containsKey(backupManifestMember)) {
    problems.add('missing_member:$backupManifestMember');
  } else if (members[backupManifestMember]!.sha256 != expectedManifestSha) {
    problems.add('manifest_digest_mismatch');
  }
  if (manifest.keyMemberIncluded && !members.containsKey(backupKeyMember)) {
    problems.add('missing_member:$backupKeyMember');
  }
  if (!manifest.keyMemberIncluded && members.containsKey(backupKeyMember)) {
    problems.add('unexpected_member:$backupKeyMember');
  }

  final expected = <String, BackupMediaEntry>{
    for (final entry in manifest.entries) entry.member: entry,
  };
  for (final entry in manifest.entries) {
    final actual = members[entry.member];
    if (actual == null) {
      problems.add('missing_member:${entry.member}');
      continue;
    }
    if (actual.size != entry.size) {
      problems.add('size_mismatch:${entry.member}');
    } else if (actual.sha256 != entry.sha256) {
      problems.add('digest_mismatch:${entry.member}');
    }
  }
  for (final name in members.keys) {
    if (name == backupDatabaseMember ||
        name == backupKeyMember ||
        name == backupManifestMember) {
      continue;
    }
    if (!expected.containsKey(name)) {
      problems.add('unexpected_member:$name');
    }
  }
  problems.sort();
  return problems;
}

Future<void> _deleteQuietly(File? file) async {
  if (file == null) return;
  try {
    if (await file.exists()) await file.delete();
  } catch (_) {}
}

class _DigestCapture implements Sink<Digest> {
  Digest? _digest;

  Digest get digest => _digest!;

  @override
  void add(Digest data) {
    _digest = data;
  }

  @override
  void close() {}
}
