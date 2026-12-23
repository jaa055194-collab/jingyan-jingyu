/// 群相册（FR-24）：登记本人已上传的图片附件、列出、读取有界图片字节、删除。
///
/// 授权只来自已认证 principal（路由层从 bearer 复核后传入），本服务不读取任何
/// 请求体里的 actor/owner。成员判定与历史边界（`history_visibility='joined'` 时
/// 只可见 `created_at >= member.joined_at` 的条目）在同一个 `Tx` 中完成，不做
/// 跨事务缓存。说明（caption）用 AES-GCM 列加密落库（AAD
/// `groupAlbum:caption:<itemId>`）；审计只由路由层记录 id。
library;

import 'dart:convert';
import 'dart:math';

import 'package:jingyu_core/jingyu_core.dart';

import '../../references/content_references.dart';
import '../../references/group_media_access.dart';
import '../../storage/cipher.dart';
import '../../storage/database.dart';
import 'group_media_storage.dart';

/// 一条群相册条目。`caption` 是解密后的说明；`mime/size/width/height` 全部来自
/// 附件索引（`attachments` 表），不是客户端上传的元数据。
class GroupAlbumItem {
  const GroupAlbumItem({
    required this.id,
    required this.conversationId,
    required this.uploaderId,
    required this.attachmentId,
    required this.caption,
    required this.createdAt,
    required this.mime,
    required this.size,
    required this.width,
    required this.height,
  });

  final String id;
  final String conversationId;
  final String uploaderId;
  final String attachmentId;
  final String? caption;
  final DateTime createdAt;
  final String mime;
  final int size;
  final int? width;
  final int? height;

  Map<String, Object?> toJson() => {
    'id': id,
    'conversationId': conversationId,
    'uploaderId': uploaderId,
    'attachmentId': attachmentId,
    'caption': caption,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'mime': mime,
    'size': size,
    'width': width,
    'height': height,
  };
}

/// 删除结果：路由据此删除附件并写审计（只含 id，不含说明）。
typedef GroupAlbumDeleted = ({
  String id,
  String uploaderId,
  String attachmentId,
});

/// 群相册服务。测试可注入 `newId` 以获得稳定标识。
class GroupAlbumService {
  GroupAlbumService({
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

  /// 说明（caption）的最大字符数。
  static const int maxCaptionLength = 500;

  final Database _database;
  final ColumnCipher _cipher;
  final Clock _clock;
  final GroupMediaStorage _storage;
  final String Function() _newId;

  /// R3/A1 reference index; see [GroupFilesService].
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
      err(FailureCode.invalidArgument, 'Invalid group album input');
  static Result<T> _missing<T>() => err(FailureCode.notFound, 'Not found');
  static Result<T> _conflict<T>() =>
      err(FailureCode.conflict, 'Attachment already in album');
  static Result<T> _forbidden<T>() =>
      err(FailureCode.forbidden, 'Not allowed for this member');
  static Result<T> _internal<T>() =>
      err(FailureCode.internal, 'Stored group album item is unreadable');

  /// 当前成员可见的相册条目，按创建时间倒序（同一时刻按 id 倒序稳定）。
  Future<Result<List<GroupAlbumItem>>> list({
    required String actorAccountId,
    required String conversationId,
    required int limit,
  }) async {
    if (!_validIds([actorAccountId, conversationId]) ||
        limit < 1 ||
        limit > GroupMediaStorage.maxListLimit) {
      return _invalid();
    }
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
          i.caption, i.created_at, a.mime AS attachment_mime,
          a.size AS attachment_size, a.width AS attachment_width,
          a.height AS attachment_height
        FROM group_album_items i
        JOIN attachments a ON a.id = i.attachment_id
        WHERE ${where.join(' AND ')}
        ORDER BY i.created_at DESC, i.id DESC LIMIT ?''',
        args,
      );
      final items = <GroupAlbumItem>[];
      for (final row in rows) {
        if (visible != null && !visible.contains(row['attachment_id'])) {
          continue;
        }
        final mime = row['attachment_mime'];
        final size = row['attachment_size'];
        if (mime is! String || size is! int) return _internal();
        final decoded = _decode(
          row,
          mime: mime,
          size: size,
          width: row['attachment_width'] as int?,
          height: row['attachment_height'] as int?,
        );
        if (decoded.isErr) return Err(decoded.failureOrNull!);
        items.add(decoded.value);
      }
      return Ok(List<GroupAlbumItem>.unmodifiable(items));
    });
  }

  /// 把本人已上传的图片附件登记进群相册。
  ///
  /// 附件必须属于 actor、绑定到同一会话、`kind='image'`、MIME 在光栅白名单内且
  /// `size<=8MiB`；任何不满足都按非法参数拒绝（400），不泄露附件是否存在。
  /// 同一附件重复登记返回冲突（409）。
  Future<Result<GroupAlbumItem>> register({
    required String actorAccountId,
    required String conversationId,
    required String attachmentId,
    String? caption,
  }) async {
    if (!_validIds([actorAccountId, conversationId, attachmentId])) {
      return _invalid();
    }
    final trimmed = caption?.trim();
    if (trimmed != null && trimmed.length > maxCaptionLength) return _invalid();
    final cleanCaption = (trimmed == null || trimmed.isEmpty) ? null : trimmed;
    return _database.transaction((tx) async {
      final access = await _access(tx, actorAccountId, conversationId);
      if (access == null) return _missing();
      final now = _iso(_clock.now());
      // 新建条目必须落在本人可见的历史边界内；成员加入前的时刻不可能写入。
      if (access.hidesIso(now)) return _missing();
      final attachment = await GroupMediaStorage.attachmentRow(
        tx,
        attachmentId,
      );
      if (attachment == null ||
          attachment['owner_account_id'] != actorAccountId ||
          attachment['conversation_id'] != conversationId ||
          attachment['kind'] != 'image') {
        return _invalid();
      }
      final mime = attachment['mime'];
      final size = attachment['size'];
      if (mime is! String ||
          !GroupMediaStorage.imageMimeTypes.contains(mime) ||
          size is! int ||
          size > GroupMediaStorage.maxImageBytes) {
        return _invalid();
      }
      final duplicate = await tx.query(
        'SELECT 1 FROM group_album_items '
        'WHERE conversation_id = ? AND attachment_id = ?',
        [conversationId, attachmentId],
      );
      if (duplicate.isNotEmpty) return _conflict();
      final id = validateId(_newId(), kind: 'albumItem');
      final sealed = cleanCaption == null
          ? null
          : _cipher.encrypt(cleanCaption, aad: 'groupAlbum:caption:$id');
      await tx.execute(
        'INSERT INTO group_album_items '
        '(id, conversation_id, uploader_id, attachment_id, caption, created_at) '
        'VALUES (?, ?, ?, ?, ?, ?)',
        [id, conversationId, actorAccountId, attachmentId, sealed, now],
      );
      await _references?.putRefInTransaction(
        tx,
        sourceKind: ContentRefKind.groupAlbum,
        sourceId: id,
        slot: 'content',
        attachmentId: attachmentId,
        scopeId: conversationId,
        createdAt: DateTime.parse(now),
      );
      return Ok(
        GroupAlbumItem(
          id: id,
          conversationId: conversationId,
          uploaderId: actorAccountId,
          attachmentId: attachmentId,
          caption: cleanCaption,
          createdAt: DateTime.parse(now),
          mime: mime,
          size: size,
          width: attachment['width'] as int?,
          height: attachment['height'] as int?,
        ),
      );
    });
  }

  /// 读取一条相册条目的有界图片字节（成员 + 历史边界，经 sha256 复校）。
  Future<Result<GroupMediaBlob>> readImage({
    required String actorAccountId,
    required String conversationId,
    required String itemId,
  }) async {
    if (!_validIds([actorAccountId, conversationId, itemId])) {
      return _invalid();
    }
    final refs = _references;
    if (refs != null) {
      final decision = await refs.resolveSource(
        principal: actorAccountId,
        sourceKind: ContentRefKind.groupAlbum,
        sourceId: itemId,
        slot: 'content',
        purpose: 'preview',
      );
      if (decision.isErr) return _missing();
    }
    final located = await _database.transaction<Result<GroupStoredBlob>>((
      tx,
    ) async {
      final access = await _access(tx, actorAccountId, conversationId);
      if (access == null) return _missing();
      final rows = await tx.query(
        '''SELECT i.created_at, a.kind AS attachment_kind,
          a.mime AS attachment_mime, a.size AS attachment_size,
          a.sha256 AS attachment_sha256, a.rel_path AS attachment_rel_path
        FROM group_album_items i
        JOIN attachments a ON a.id = i.attachment_id
        WHERE i.id = ? AND i.conversation_id = ?''',
        [itemId, conversationId],
      );
      if (rows.isEmpty) return _missing();
      final row = rows.single;
      final createdAt = row['created_at'];
      if (createdAt is! String || access.hidesIso(createdAt)) return _missing();
      final mime = row['attachment_mime'];
      final size = row['attachment_size'];
      final digest = row['attachment_sha256'];
      final relPath = row['attachment_rel_path'];
      if (row['attachment_kind'] != 'image' ||
          mime is! String ||
          !GroupMediaStorage.imageMimeTypes.contains(mime) ||
          size is! int ||
          size > GroupMediaStorage.maxImageBytes ||
          digest is! String ||
          relPath is! String) {
        return _missing();
      }
      return Ok((relPath: relPath, mime: mime, size: size, sha256: digest));
    });
    if (located.isErr) return Err(located.failureOrNull!);
    final blob = await _storage.readBlob(
      located.value,
      maxBytes: GroupMediaStorage.maxImageBytes,
    );
    return blob == null ? _missing() : Ok(blob);
  }

  /// 删除条目（上传者或群主）；条目行在事务内删除，附件由路由层尽力删除。
  Future<Result<GroupAlbumDeleted>> delete({
    required String actorAccountId,
    required String conversationId,
    required String itemId,
    int? expectedRefRevision,
  }) async {
    if (!_validIds([actorAccountId, conversationId, itemId])) {
      return _invalid();
    }
    return _database.transaction((tx) async {
      final access = await _access(tx, actorAccountId, conversationId);
      if (access == null) return _missing();
      final rows = await tx.query(
        'SELECT id, uploader_id, attachment_id, created_at '
        'FROM group_album_items WHERE id = ? AND conversation_id = ?',
        [itemId, conversationId],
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
          sourceKind: ContentRefKind.groupAlbum,
          sourceId: itemId,
          expectedRevision: expectedRefRevision,
        );
        if (guard != null && guard.isErr) {
          return err<GroupAlbumDeleted>(
            FailureCode.conflict,
            'reference revision mismatch',
          );
        }
      }
      final attachmentId = row['attachment_id'] as String;
      await tx.execute(
        'DELETE FROM group_album_items WHERE id = ? AND conversation_id = ?',
        [itemId, conversationId],
      );
      await _references?.markSourceStateInTransaction(
        tx,
        ContentRefKind.groupAlbum,
        itemId,
        ContentRefState.deleted,
      );
      return Ok((
        id: itemId,
        uploaderId: uploaderId,
        attachmentId: attachmentId,
      ));
    });
  }

  Result<GroupAlbumItem> _decode(
    Map<String, Object?> row, {
    required String mime,
    required int size,
    required int? width,
    required int? height,
  }) {
    final id = row['id'] as String;
    final createdAt = DateTime.tryParse(row['created_at'] as String? ?? '');
    if (createdAt == null) return _internal();
    String? caption;
    final sealed = row['caption'];
    if (sealed != null) {
      if (sealed is! String) return _internal();
      final opened = _cipher.decrypt(sealed, aad: 'groupAlbum:caption:$id');
      if (opened.isErr) return _internal();
      caption = opened.value;
    }
    return Ok(
      GroupAlbumItem(
        id: id,
        conversationId: row['conversation_id'] as String,
        uploaderId: row['uploader_id'] as String,
        attachmentId: row['attachment_id'] as String,
        caption: caption,
        createdAt: DateTime.fromMillisecondsSinceEpoch(
          createdAt.toUtc().millisecondsSinceEpoch,
          isUtc: true,
        ),
        mime: mime,
        size: size,
        width: width,
        height: height,
      ),
    );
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
