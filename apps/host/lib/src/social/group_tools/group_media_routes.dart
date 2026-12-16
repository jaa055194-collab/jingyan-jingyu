/// 群相册与群文件路由（FR-24）。
///
/// 挂载点：`GroupToolsModule.mount`（Lead 接线）调用
/// [mountGroupMediaRoutes]。actor 只来自已认证 principal，并用 live bearer 复核
/// （scope + account/device 一致），绝不接受请求体里的 actor/owner。响应时间一律
/// UTC ISO-8601；审计只记录 id/枚举，不含说明、文件名或字节。
library;

import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../../accounts/db_authenticator.dart';
import '../../audit/audit_log.dart';
import '../../messages/attachments.dart';
import '../../references/content_references.dart';
import '../../storage/cipher.dart';
import '../../storage/database.dart';
import 'group_album_service.dart';
import 'group_files_service.dart';
import 'group_media_storage.dart';

/// 挂载群相册（GET/POST `/album`、GET `/album/{itemId}/image`、
/// DELETE `/album/{itemId}`）与群文件（GET/POST `/files`、
/// GET `/files/{fileId}/content`、DELETE `/files/{fileId}`）。
void mountGroupMediaRoutes(
  Router router, {
  required Database database,
  required ColumnCipher cipher,
  required Clock clock,
  required AccountsDomain accounts,
  required AuditLog audit,
  required AttachmentService attachments,
  required String mediaDir,
  ContentReferenceService? references,
}) {
  final storage = GroupMediaStorage(mediaDir: mediaDir);
  final album = GroupAlbumService(
    database: database,
    cipher: cipher,
    clock: clock,
    storage: storage,
    references: references,
  );
  final files = GroupFilesService(
    database: database,
    cipher: cipher,
    clock: clock,
    storage: storage,
    references: references,
  );

  HostResponse invalid() => HostResponse.failure(
    const Failure(FailureCode.invalidArgument, 'Invalid group media input'),
  );
  HostResponse unauthenticated() => HostResponse.failure(
    const Failure(FailureCode.unauthenticated, 'Invalid credentials'),
  );

  /// live bearer 复核：principal 必须仍然对应一个有效会话（scope 未撤销，且
  /// account/device 与 principal 一致），否则按未认证处理。
  Future<String?> actorId(HostRequest request) async {
    final principal = request.principal;
    if (principal == null) return null;
    final header = request.headers['authorization'] ?? '';
    final bearer = header.startsWith('Bearer ')
        ? header.substring(7).trim()
        : '';
    if ((await accounts.scope(bearer)).isErr) return null;
    final current = await accounts.authenticate(bearer);
    if (current == null ||
        current.accountId != principal.accountId ||
        current.deviceId != principal.deviceId) {
      return null;
    }
    try {
      return AccountId.parse(principal.accountId).value;
    } on FormatException {
      return null;
    }
  }

  String? conversationId(HostRequest request) {
    try {
      return ConversationId.parse(
        request.pathParams['conversationId'] ?? '',
      ).value;
    } on FormatException {
      return null;
    }
  }

  String? pathId(HostRequest request, String name) {
    try {
      return validateId(request.pathParams[name] ?? '');
    } on FormatException {
      return null;
    }
  }

  /// 列表查询参数白名单：只允许 `limit`（1–50，缺省 20）。
  Result<int> listLimit(HostRequest request) {
    if (request.query.keys.any((key) => key != 'limit')) {
      return err(FailureCode.invalidArgument, 'Invalid group media query');
    }
    final raw = request.query['limit'];
    if (raw == null) return const Ok(GroupMediaStorage.defaultListLimit);
    final parsed = int.tryParse(raw);
    if (parsed == null ||
        parsed < 1 ||
        parsed > GroupMediaStorage.maxListLimit) {
      return err(FailureCode.invalidArgument, 'Invalid limit');
    }
    return Ok(parsed);
  }

  HostResponse created<T>(Result<T> result, Object? Function(T value) encode) =>
      switch (result) {
        Ok<T>(:final value) => HostResponse(201, json: encode(value)),
        Err<T>(:final failure) => HostResponse.failure(failure),
      };

  /// 有界媒体信封：四字段 + 禁止缓存；不含磁盘路径。
  HostResponse mediaEnvelope(GroupMediaBlob blob) => HostResponse(
    200,
    json: {
      'mime': blob.mime,
      'size': blob.size,
      'sha256': blob.sha256,
      'dataBase64': base64Encode(blob.bytes),
    },
    headers: const {
      'Cache-Control': 'no-store',
      'X-Content-Type-Options': 'nosniff',
    },
  );

  Future<void> record(
    String actor,
    String conversation,
    String action,
    Map<String, Object?> meta,
  ) => audit.record(
    AuditEntry(
      at: clock.now(),
      actorId: actor,
      action: action,
      targetKind: 'conversation',
      targetId: conversation,
      meta: meta,
    ),
  );

  /// 删除附件索引与文件（尽力而为）：条目行已删除，失败不影响成功响应。
  Future<void> deleteAttachment(String uploaderId, String attachmentId) async {
    try {
      await attachments.deleteAttachment(
        ownerAccountId: uploaderId,
        attachmentId: attachmentId,
      );
    } catch (_) {
      // 条目已删除；孤立的附件由后续清理负责，接口保持成功。
    }
  }

  // ---------------------------------------------------------------------------
  // 群相册
  // ---------------------------------------------------------------------------

  router.get(Routes.groupAlbum, (request) async {
    final actor = await actorId(request);
    if (actor == null) return unauthenticated();
    final conversation = conversationId(request);
    final limit = listLimit(request);
    if (conversation == null || limit.isErr) return invalid();
    final result = await album.list(
      actorAccountId: actor,
      conversationId: conversation,
      limit: limit.value,
    );
    return HostResponse.fromResult(
      result,
      (items) => {
        'items': [for (final item in items) item.toJson()],
      },
    );
  });

  router.post(Routes.groupAlbum, (request) async {
    final actor = await actorId(request);
    if (actor == null) return unauthenticated();
    final conversation = conversationId(request);
    final body = request.jsonObject().valueOrNull;
    if (conversation == null ||
        request.query.isNotEmpty ||
        body == null ||
        body.keys.any((key) => key != 'attachmentId' && key != 'caption')) {
      return invalid();
    }
    final attachmentId = body['attachmentId'];
    final caption = body['caption'];
    if (attachmentId is! String || (caption != null && caption is! String)) {
      return invalid();
    }
    final result = await album.register(
      actorAccountId: actor,
      conversationId: conversation,
      attachmentId: attachmentId,
      caption: caption as String?,
    );
    if (result.isOk) {
      final item = result.value;
      await record(actor, conversation, 'group.album.add', {
        'itemId': item.id,
        'attachmentId': item.attachmentId,
      });
    }
    return created(result, (item) => item.toJson());
  });

  router.get(Routes.groupAlbumItemImage, (request) async {
    final actor = await actorId(request);
    if (actor == null) return unauthenticated();
    final conversation = conversationId(request);
    final itemId = pathId(request, 'itemId');
    if (conversation == null ||
        itemId == null ||
        request.query.isNotEmpty ||
        request.body != null) {
      return invalid();
    }
    final result = await album.readImage(
      actorAccountId: actor,
      conversationId: conversation,
      itemId: itemId,
    );
    if (result.isErr) return HostResponse.failure(result.failureOrNull!);
    return mediaEnvelope(result.value);
  });

  router.delete(Routes.groupAlbumItem, (request) async {
    final actor = await actorId(request);
    if (actor == null) return unauthenticated();
    final conversation = conversationId(request);
    final itemId = pathId(request, 'itemId');
    if (conversation == null ||
        itemId == null ||
        request.query.isNotEmpty ||
        request.body != null) {
      return invalid();
    }
    final result = await album.delete(
      actorAccountId: actor,
      conversationId: conversation,
      itemId: itemId,
    );
    if (result.isErr) return HostResponse.failure(result.failureOrNull!);
    final deleted = result.value;
    await deleteAttachment(deleted.uploaderId, deleted.attachmentId);
    await record(actor, conversation, 'group.album.delete', {
      'itemId': deleted.id,
      'attachmentId': deleted.attachmentId,
    });
    return HostResponse.ok(const {'removed': true});
  });

  // ---------------------------------------------------------------------------
  // 群文件
  // ---------------------------------------------------------------------------

  router.get(Routes.groupFiles, (request) async {
    final actor = await actorId(request);
    if (actor == null) return unauthenticated();
    final conversation = conversationId(request);
    final limit = listLimit(request);
    if (conversation == null || limit.isErr) return invalid();
    final result = await files.list(
      actorAccountId: actor,
      conversationId: conversation,
      limit: limit.value,
    );
    return HostResponse.fromResult(
      result,
      (items) => {
        'items': [for (final item in items) item.toJson()],
      },
    );
  });

  router.post(Routes.groupFiles, (request) async {
    final actor = await actorId(request);
    if (actor == null) return unauthenticated();
    final conversation = conversationId(request);
    final body = request.jsonObject().valueOrNull;
    if (conversation == null ||
        request.query.isNotEmpty ||
        body == null ||
        body.keys.any((key) => key != 'attachmentId' && key != 'name')) {
      return invalid();
    }
    final attachmentId = body['attachmentId'];
    final name = body['name'];
    if (attachmentId is! String || name is! String) return invalid();
    final result = await files.register(
      actorAccountId: actor,
      conversationId: conversation,
      attachmentId: attachmentId,
      name: name,
    );
    if (result.isOk) {
      final item = result.value;
      await record(actor, conversation, 'group.file.add', {
        'fileId': item.id,
        'attachmentId': item.attachmentId,
      });
    }
    return created(result, (item) => item.toJson());
  });

  router.get(Routes.groupFileContent, (request) async {
    final actor = await actorId(request);
    if (actor == null) return unauthenticated();
    final conversation = conversationId(request);
    final fileId = pathId(request, 'fileId');
    if (conversation == null ||
        fileId == null ||
        request.query.isNotEmpty ||
        request.body != null) {
      return invalid();
    }
    final result = await files.readContent(
      actorAccountId: actor,
      conversationId: conversation,
      fileId: fileId,
    );
    if (result.isErr) return HostResponse.failure(result.failureOrNull!);
    return switch (result.value) {
      GroupFileTooLarge(:final size) => HostResponse(
        413,
        json: {'error': 'invalid_argument', 'tooLarge': true, 'size': size},
        headers: const {
          'Cache-Control': 'no-store',
          'X-Content-Type-Options': 'nosniff',
        },
      ),
      GroupFileBytes(:final blob) => mediaEnvelope(blob),
    };
  });

  router.delete(Routes.groupFile, (request) async {
    final actor = await actorId(request);
    if (actor == null) return unauthenticated();
    final conversation = conversationId(request);
    final fileId = pathId(request, 'fileId');
    if (conversation == null ||
        fileId == null ||
        request.query.isNotEmpty ||
        request.body != null) {
      return invalid();
    }
    final result = await files.delete(
      actorAccountId: actor,
      conversationId: conversation,
      fileId: fileId,
    );
    if (result.isErr) return HostResponse.failure(result.failureOrNull!);
    final deleted = result.value;
    await deleteAttachment(deleted.uploaderId, deleted.attachmentId);
    await record(actor, conversation, 'group.file.delete', {
      'fileId': deleted.id,
      'attachmentId': deleted.attachmentId,
    });
    return HostResponse.ok(const {'removed': true});
  });
}
