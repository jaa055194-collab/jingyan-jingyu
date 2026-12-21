/// 群文件（FR-24）：登记本人已上传的文件附件、列出、读取有界内容、删除。
///
/// 授权只来自已认证 principal（路由层从 bearer 复核后传入），本服务不读取任何
/// 请求体里的 actor/owner。成员判定与历史边界（`history_visibility='joined'` 时
/// 只可见 `created_at >= member.joined_at` 的条目）在同一个 `Tx` 中完成，不做
/// 跨事务缓存。显示名用 AES-GCM 列加密落库（AAD `groupFile:name:<fileId>`）；
/// 审计只由路由层记录 id。内容下发有 8 MiB 上界，更大的文件只列表可见。
library;

import 'dart:convert';
import 'dart:math';

import 'package:jingyu_core/jingyu_core.dart';

import '../../references/content_references.dart';
import '../../references/group_media_access.dart';
import '../../storage/cipher.dart';
import '../../storage/database.dart';
import 'group_media_storage.dart';

/// 一条群文件。`name` 是解密后的显示名；`mime/size` 来自附件索引。
class GroupFileItem {
  const GroupFileItem({
    required this.id,
    required this.conversationId,
    required this.uploaderId,
    required this.attachmentId,
    required this.name,
    required this.createdAt,
    required this.mime,
    required this.size,
  });

  final String id;
  final String conversationId;
  final String uploaderId;
  final String attachmentId;
  final String name;
  final DateTime createdAt;
  final String mime;
  final int size;

  Map<String, Object?> toJson() => {
    'id': id,
    'conversationId': conversationId,
    'uploaderId': uploaderId,
    'attachmentId': attachmentId,
    'name': name,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'mime': mime,
    'size': size,
  };
}

/// 群文件内容读取结果：要么是有界字节，要么是“过大、不返回字节”的诚实失败。
sealed class GroupFileContent {
  const GroupFileContent();
}

/// 有界内容字节（≤ [GroupMediaStorage.maxFileContentBytes]）。
final class GroupFileBytes extends GroupFileContent {
  const GroupFileBytes(this.blob);

  final GroupMediaBlob blob;
}

/// 文件超过单次下发上限：服务端不返回字节，只报告声明大小。
final class GroupFileTooLarge extends GroupFileContent {
  const GroupFileTooLarge(this.size);

  final int size;
}

/// 删除结果：路由据此删除附件并写审计（只含 id，不含显示名）。
typedef GroupFileDeleted = ({
  String id,
  String uploaderId,
  String attachmentId,
});

/// 群文件服务。测试可注入 `newId` 以获得稳定标识。
class GroupFilesService {
  GroupFilesService({
    required Database database,
    required ColumnCipher cipher,
    required Clock clock,
    required GroupMediaStorage storage,
    String Function()? newId,
    ContentReferenceService? references,
  }) : _database = database,
       _cipher = cipher,
       _clock = clock,
       _storage = storage,
       _newId = newId ?? _randomId,
       _references = references;

  /// 显示名的最大字符数（trim 后 1–200）。
  static const int maxNameLength = 200;

  final Database _database;
  final ColumnCipher _cipher;
  final Clock _clock;
  final GroupMediaStorage _storage;
  final String Function() _newId;

  /// R3/A1 reference index. When wired, registration/deletion maintain the
  /// source's reference in the same transaction and reads apply the unified
  /// visibility decision first.
  final ContentReferenceService? _references;

  static String _randomId() {
    final random = Random.secure();
    return base64UrlEncode(List<int>.generate(24, (_) => random.nextInt(256)));
  }

  static bool _validIds(List<String> ids) {
    try {
      for (final id in ids) {
        validateId(id);
      }
      return true;
    } on FormatException {
      return false;
    }
  }

  static Result<T> _invalid<T>() =>
      err(FailureCode.invalidArgument, 'Invalid group file input');
  static Result<T> _missing<T>() => err(FailureCode.notFound, 'Not found');
  static Result<T> _conflict<T>() =>
      err(FailureCode.conflict, 'Attachment already registered');
  static Result<T> _forbidden<T>() =>
      err(FailureCode.forbidden, 'Not allowed for this member');
  static Result<T> _internal<T>() =>
      err(FailureCode.internal, 'Stored group file is unreadable');

  /// 当前成员可见的群文件，按创建时间倒序（同一时刻按 id 倒序稳定）。
  Future<Result<List<GroupFileItem>>> list({
    required String actorAccountId,
    required String conversationId,
    required int limit,
  }) async {
    if (!_validIds([actorAccountId, conversationId]) ||
        limit < 1 ||
        limit > GroupMediaStorage.maxListLimit) {
      return _invalid();
    }
    // R3/A1 unified mode: resolve visible references before the transaction so
    // the list only contains items proof of whose visibility succeeds (first
    // filter, then paginate). Legacy mode keeps the per-source query.
    final visible = await _references?.visibleAttachmentIds(
      actorAccountId,
      purpose: 'list',
    );
    return _database.transaction((tx) async {
      final access = await _access(tx, actorAccountId, conversationId);
      if (access == null) return _missing();
      final where = <String>['i.conversation_id = ?'];
      final args = <Object?>[conversationId];
      final floor = access.historyFloorIso();
      if (floor != null) {
        where.add('i.created_at >= ?');
        args.add(floor);
      }
      args.add(limit);
      final rows = await tx.query(
        '''SELECT i.id, i.conversation_id, i.uploader_id, i.attachment_id,
          i.name, i.created_at, a.mime AS attachment_mime,
          a.size AS attachment_size
        FROM group_files i
        JOIN attachments a ON a.id = i.attachment_id
        WHERE ${where.join(' AND ')}
        ORDER BY i.created_at DESC, i.id DESC LIMIT ?''',
        args,
      );
      final items = <GroupFileItem>[];
      for (final row in rows) {
        if (visible != null && !visible.contains(row['attachment_id'])) {
          continue;
        }
        final mime = row['attachment_mime'];
        final size = row['attachment_size'];
        if (mime is! String || size is! int) return _internal();
        final decoded = _decode(row, mime: mime, size: size);
        if (decoded.isErr) return Err(decoded.failureOrNull!);
        items.add(decoded.value);
      }
      return Ok(List<GroupFileItem>.unmodifiable(items));
    });
  }

  /// 把本人已上传的文件附件登记进群文件。
  ///
  /// 附件必须属于 actor、绑定到同一会话、`kind ∈ {file,text,video,live2d}` 且
  /// `size<=128MiB`；显示名 trim 后 1–200 字、不含路径分隔符与控制字符。
  /// 任何不满足都按非法参数拒绝（400），不泄露附件是否存在；重复登记返回 409。
  Future<Result<GroupFileItem>> register({
    required String actorAccountId,
    required String conversationId,
    required String attachmentId,
    required String name,
  }) async {
    if (!_validIds([actorAccountId, conversationId, attachmentId])) {
      return _invalid();
    }
    final cleanName = _cleanName(name);
    if (cleanName == null) return _invalid();
    return _database.transaction((tx) async {
      final access = await _access(tx, actorAccountId, conversationId);
      if (access == null) return _missing();
      final now = _iso(_clock.now());
      if (access.hidesIso(now)) return _missing();
      final attachment = await GroupMediaStorage.attachmentRow(
        tx,
        attachmentId,
      );
      if (attachment == null ||
          attachment['owner_account_id'] != actorAccountId ||
          attachment['conversation_id'] != conversationId) {
        return _invalid();
      }
      final kind = attachment['kind'];
      final mime = attachment['mime'];
      final size = attachment['size'];
      if (kind is! String ||
          !GroupMediaStorage.fileKinds.contains(kind) ||
          mime is! String ||
          size is! int ||
          size < 0 ||
          size > GroupMediaStorage.maxFileRegistrationBytes) {
        return _invalid();
      }
      final duplicate = await tx.query(
        'SELECT 1 FROM group_files '
        'WHERE conversation_id = ? AND attachment_id = ?',
        [conversationId, attachmentId],
      );
      if (duplicate.isNotEmpty) return _conflict();
      final id = validateId(_newId(), kind: 'groupFile');
      final sealed = _cipher.encrypt(cleanName, aad: 'groupFile:name:$id');
      await tx.execute(
        'INSERT INTO group_files '
        '(id, conversation_id, uploader_id, attachment_id, name, created_at) '
        'VALUES (?, ?, ?, ?, ?, ?)',
        [id, conversationId, actorAccountId, attachmentId, sealed, now],
      );
      await _references?.putRefInTransaction(
        tx,
        sourceKind: ContentRefKind.groupFile,
        sourceId: id,
        slot: 'content',
        attachmentId: attachmentId,
        scopeId: conversationId,
        createdAt: DateTime.parse(now),
      );
      return Ok(
        GroupFileItem(
          id: id,
          conversationId: conversationId,
          uploaderId: actorAccountId,
          attachmentId: attachmentId,
          name: cleanName,
          createdAt: DateTime.parse(now),
          mime: mime,
          size: size,
        ),
      );
    });
  }

  /// 读取一条群文件的有界内容（成员 + 历史边界，经 sha256 复校）。
  ///
  /// 超过 [GroupMediaStorage.maxFileContentBytes] 时返回
  /// [GroupFileTooLarge]，**不读取也不下发任何字节**。
  Future<Result<GroupFileContent>> readContent({
    required String actorAccountId,
    required String conversationId,
    required String fileId,
  }) async {
    if (!_validIds([actorAccountId, conversationId, fileId])) {
      return _invalid();
    }
    final refs = _references;
    if (refs != null) {
      // R3/A1: unified evidence first (current member + joined-at floor +
      // surviving source row + active reference). Missing/revoked => 404; an
      // authorized oversize file still reaches the honest 413 path below.
      final decision = await refs.resolveSource(
        principal: actorAccountId,
        sourceKind: ContentRefKind.groupFile,
        sourceId: fileId,
        slot: 'content',
        purpose: 'preview',
      );
      if (decision.isErr) return _missing();
    }
    final plan = await _database.transaction<Result<_ContentPlan>>((tx) async {
      final access = await _access(tx, actorAccountId, conversationId);
      if (access == null) return _missing();
      final rows = await tx.query(
        '''SELECT i.created_at, a.kind AS attachment_kind,
          a.mime AS attachment_mime, a.size AS attachment_size,
          a.sha256 AS attachment_sha256, a.rel_path AS attachment_rel_path
        FROM group_files i
        JOIN attachments a ON a.id = i.attachment_id
        WHERE i.id = ? AND i.conversation_id = ?''',
        [fileId, conversationId],
      );
      if (rows.isEmpty) return _missing();
      final row = rows.single;
      final createdAt = row['created_at'];
      if (createdAt is! String || access.hidesIso(createdAt)) return _missing();
      final kind = row['attachment_kind'];
      final mime = row['attachment_mime'];
      final size = row['attachment_size'];
      if (kind is! String ||
          !GroupMediaStorage.fileKinds.contains(kind) ||
          mime is! String ||
          size is! int ||
          size < 0) {
        return _missing();
      }
      if (size > GroupMediaStorage.maxFileContentBytes) {
        return Ok(_TooLargePlan(size));
      }
      final digest = row['attachment_sha256'];
      final relPath = row['attachment_rel_path'];
      if (digest is! String || relPath is! String) return _missing();
      return Ok(
        _BytesPlan((relPath: relPath, mime: mime, size: size, sha256: digest)),
      );
    });
    if (plan.isErr) return Err(plan.failureOrNull!);
    return switch (plan.value) {
      _TooLargePlan(:final size) => Ok(GroupFileTooLarge(size)),
      _BytesPlan(:final blob) => await _readBytes(blob),
    };
  }

  Future<Result<GroupFileContent>> _readBytes(GroupStoredBlob blob) async {
    final media = await _storage.readBlob(
      blob,
      maxBytes: GroupMediaStorage.maxFileContentBytes,
    );
    return media == null ? _missing() : Ok(GroupFileBytes(media));
  }

  /// 删除条目（上传者或群主）；条目行在事务内删除，附件由路由层尽力删除。
  Future<Result<GroupFileDeleted>> delete({
    required String actorAccountId,
    required String conversationId,
    required String fileId,
    int? expectedRefRevision,
  }) async {
    if (!_validIds([actorAccountId, conversationId, fileId])) {
      return _invalid();
    }
    return _database.transaction((tx) async {
      final access = await _access(tx, actorAccountId, conversationId);
      if (access == null) return _missing();
      final rows = await tx.query(
        'SELECT id, uploader_id, attachment_id, created_at '
        'FROM group_files WHERE id = ? AND conversation_id = ?',
        [fileId, conversationId],
      );
      if (rows.isEmpty) return _missing();
      final row = rows.single;
      final createdAt = row['created_at'];
      if (createdAt is! String || access.hidesIso(createdAt)) return _missing();
      final uploaderId = row['uploader_id'] as String;
      if (actorAccountId != uploaderId && actorAccountId != access.ownerId) {
        return _forbidden();
      }
      if (expectedRefRevision != null) {
        final guard = await _references?.assertRefRevisionInTransaction(
          tx,
          sourceKind: ContentRefKind.groupFile,
          sourceId: fileId,
          expectedRevision: expectedRefRevision,
        );
        if (guard != null && guard.isErr) {
          return err<GroupFileDeleted>(
            FailureCode.conflict,
            'reference revision mismatch',
          );
        }
      }
      final attachmentId = row['attachment_id'] as String;
      await tx.execute(
        'DELETE FROM group_files WHERE id = ? AND conversation_id = ?',
        [fileId, conversationId],
      );
      await _references?.markSourceStateInTransaction(
        tx,
        ContentRefKind.groupFile,
        fileId,
        ContentRefState.deleted,
      );
      return Ok((
        id: fileId,
        uploaderId: uploaderId,
        attachmentId: attachmentId,
      ));
    });
  }

  Result<GroupFileItem> _decode(
    Map<String, Object?> row, {
    required String mime,
    required int size,
  }) {
    final id = row['id'] as String;
    final createdAt = DateTime.tryParse(row['created_at'] as String? ?? '');
    if (createdAt == null) return _internal();
    final sealedName = row['name'];
    if (sealedName is! String) return _internal();
    final opened = _cipher.decrypt(sealedName, aad: 'groupFile:name:$id');
    if (opened.isErr) return _internal();
    return Ok(
      GroupFileItem(
        id: id,
        conversationId: row['conversation_id'] as String,
        uploaderId: row['uploader_id'] as String,
        attachmentId: row['attachment_id'] as String,
        name: opened.value,
        createdAt: DateTime.fromMillisecondsSinceEpoch(
          createdAt.toUtc().millisecondsSinceEpoch,
          isUtc: true,
        ),
        mime: mime,
        size: size,
      ),
    );
  }

  /// 显示名：trim 后 1–200 字，拒绝路径分隔符与控制字符。
  static String? _cleanName(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty || trimmed.length > maxNameLength) return null;
    for (final unit in trimmed.codeUnits) {
      if (unit < 0x20 || unit == 0x7f) return null;
    }
    if (trimmed.contains('/') || trimmed.contains('\\')) return null;
    return trimmed;
  }

  Future<GroupMediaAccess?> _access(
    Tx tx,
    String actorId,
    String conversationId,
  ) => groupMediaAccess(tx, actorId, conversationId);

  static String _iso(DateTime instant) => DateTime.fromMillisecondsSinceEpoch(
    instant.toUtc().millisecondsSinceEpoch,
    isUtc: true,
  ).toIso8601String();
}

/// 事务内解析出的读取计划：要么过大（带声明大小），要么可以读字节。
sealed class _ContentPlan {
  const _ContentPlan();
}

final class _TooLargePlan extends _ContentPlan {
  const _TooLargePlan(this.size);

  final int size;
}

final class _BytesPlan extends _ContentPlan {
  const _BytesPlan(this.blob);

  final GroupStoredBlob blob;
}
