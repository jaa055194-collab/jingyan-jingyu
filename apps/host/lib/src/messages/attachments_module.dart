/// 附件 HTTP 模块：装配 [AttachmentService] 并暴露分片上传与读取路由。
library;

import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../references/content_download.dart';
import '../references/content_references.dart';
import '../references/my_attachments.dart';
import 'attachments.dart';
import 'messages_module.dart' show MembershipCheck;

/// 附件模块。R3/A1：装配 [ContentReferenceService] 后，旧详情与列表统一走引用
/// 可见性裁决（无证据一律 404）；未装配时保持升级前行为，供独立夹具使用。
/// R3/A2：装配 [ContentDownloadService] 后暴露按引用元数据与有界分块读取。
/// R3/A3：装配 [MyAttachmentsService] 后暴露我的附件分页、隐藏与单引用撤销。
class AttachmentsModule extends HostModule {
  AttachmentsModule({
    required AttachmentService attachments,
    ContentReferenceService? references,
    ContentDownloadService? downloads,
    MyAttachmentsService? myAttachments,
  }) : _attachments = attachments,
       _references = references,
       _downloads = downloads,
       _myAttachments = myAttachments;

  final AttachmentService _attachments;
  final ContentReferenceService? _references;
  final ContentDownloadService? _downloads;
  final MyAttachmentsService? _myAttachments;
  late HostServices _services;

  @override
  String get name => 'attachments';

  @override
  Future<void> configure(HostServices services) async {
    _services = services;
  }

  @override
  void mount(Router router) {
    router.post(Routes.attachmentUploads, _initiate);
    router.put(Routes.attachmentUploadChunk, _chunk);
    router.post(Routes.attachmentUploadComplete, _complete);
    router.delete(Routes.attachmentUpload, _abort);
    router.get(Routes.attachments, _list);
    router.get(Routes.attachment, _get);
    router.delete(Routes.attachment, _delete);
    router.get(Routes.contentReference, _contentMetadata);
    router.get(Routes.contentReferenceContent, _contentChunk);
    router.get(Routes.myAttachments, _listMyAttachments);
    router.put(Routes.contentReferenceHidden, _setRefHidden);
    router.post(Routes.contentReferenceRevoke, _revokeRef);
  }

  Future<HostResponse> _initiate(HostRequest request) async {
    final principal = request.principal!;
    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>>) {
      return HostResponse.failure(body.failure);
    }
    final json = body.value;
    final mime = json['mime'];
    final size = json['size'];
    final kind = json['kind'];
    final rawConversation = json['conversationId'];
    if (mime is! String ||
        size is! int ||
        kind is! String ||
        (rawConversation != null && rawConversation is! String)) {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad body'),
      );
    }
    final conversationId = rawConversation as String?;
    if (conversationId != null) {
      final members = _services.maybeGet<MembershipCheck>();
      final canPost =
          members != null &&
          await members.canPost(principal.accountId, conversationId);
      if (!canPost) {
        return HostResponse.failure(
          const Failure(FailureCode.notFound, 'not visible'),
        );
      }
    }
    final result = await _attachments.initiateUpload(
      ownerAccountId: principal.accountId,
      mime: mime,
      size: size,
      kind: kind,
      conversationId: conversationId,
    );
    return HostResponse.fromResult(result);
  }

  Future<HostResponse> _chunk(HostRequest request) async {
    final principal = request.principal!;
    final uploadId = request.pathParams['uploadId']!;
    final index = int.tryParse(request.pathParams['index']!);
    if (index == null || index < 0) {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad chunk index'),
      );
    }
    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>>) {
      return HostResponse.failure(body.failure);
    }
    final data = body.value['dataBase64'];
    if (data is! String) {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad chunk body'),
      );
    }
    final List<int> bytes;
    try {
      bytes = base64Decode(data);
    } on FormatException {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad base64'),
      );
    }
    final result = await _attachments.uploadChunk(
      ownerAccountId: principal.accountId,
      uploadId: uploadId,
      index: index,
      bytes: bytes,
    );
    return HostResponse.fromResult(result);
  }

  Future<HostResponse> _complete(HostRequest request) async {
    final principal = request.principal!;
    final uploadId = request.pathParams['uploadId']!;
    String? expectedSha256;
    final body = request.jsonObject();
    if (body is Ok<Map<String, Object?>>) {
      final value = body.value['sha256'];
      if (value is String) expectedSha256 = value;
    }
    final result = await _attachments.completeUpload(
      ownerAccountId: principal.accountId,
      uploadId: uploadId,
      expectedSha256: expectedSha256,
    );
    return HostResponse.fromResult(result);
  }

  Future<HostResponse> _abort(HostRequest request) async {
    final principal = request.principal!;
    final uploadId = request.pathParams['uploadId']!;
    final result = await _attachments.abortUpload(
      ownerAccountId: principal.accountId,
      uploadId: uploadId,
    );
    return HostResponse.fromResult(result, (_) => {'aborted': true});
  }

  Future<HostResponse> _list(HostRequest request) async {
    final principal = request.principal!;
    if (request.body != null) {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad body'),
      );
    }
    const allowed = {'limit', 'before', 'conversationId'};
    if (request.query.keys.any((key) => !allowed.contains(key))) {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad query'),
      );
    }
    var limit = 50;
    final rawLimit = request.query['limit'];
    if (rawLimit != null) {
      final parsed = int.tryParse(rawLimit);
      if (parsed == null) {
        return HostResponse.failure(
          const Failure(FailureCode.invalidArgument, 'bad limit'),
        );
      }
      limit = parsed;
    }
    final refs = _references;
    final Set<String>? visible = refs == null
        ? null
        : await refs.visibleAttachmentIds(
            principal.accountId,
            ownerAccountId: principal.accountId,
            purpose: 'list',
          );
    final result = await _attachments.listOwn(
      ownerAccountId: principal.accountId,
      conversationId: request.query['conversationId'],
      limit: limit,
      before: request.query['before'],
      visibleAttachmentIds: visible,
    );
    return HostResponse.fromResult(result);
  }

  Future<HostResponse> _get(HostRequest request) async {
    final principal = request.principal!;
    final attachmentId = request.pathParams['attachmentId']!;
    final members = _services.maybeGet<MembershipCheck>();
    final rawIncludeText = request.query['includeExtractedText'];
    if (rawIncludeText != null &&
        rawIncludeText != 'true' &&
        rawIncludeText != 'false') {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad includeExtractedText'),
      );
    }
    // R3/A1: legacy detail is retired. With the reference service wired, an
    // attachment is returned only when at least one currently visible reference
    // proves the caller's authority; otherwise (pending upload, revoked, deleted
    // or unproven legacy row) the route is a uniform 404.
    final refs = _references;
    ResolvedContentRef? resolved;
    if (refs != null) {
      final visible = await refs.resolveAttachment(
        principal: principal.accountId,
        attachmentId: attachmentId,
        purpose: 'detail',
      );
      if (visible.isErr) {
        return HostResponse.failure(visible.failureOrNull!);
      }
      resolved = visible.value;
    }
    // Only the owner's read decrypts text: the service itself gates on
    // owner_account_id == caller, so a conversation member always gets
    // metadata only even though this route is shared. Android's metadata-only
    // screen opts out explicitly; the default remains backward compatible.
    final result = await _attachments.getAttachment(
      accountId: principal.accountId,
      attachmentId: attachmentId,
      canReadConversation: members?.canRead,
      includeExtractedText: rawIncludeText != 'false',
      resolved: resolved,
    );
    return HostResponse.fromResult(result);
  }

  Future<HostResponse> _delete(HostRequest request) async {
    final principal = request.principal!;
    final attachmentId = request.pathParams['attachmentId']!;
    final result = await _attachments.deleteAttachment(
      ownerAccountId: principal.accountId,
      attachmentId: attachmentId,
    );
    return HostResponse.fromResult(result, (_) => {'removed': true});
  }

  Future<HostResponse> _contentMetadata(HostRequest request) async {
    final downloads = _downloads;
    if (downloads == null) {
      return HostResponse.failure(
        const Failure(FailureCode.unavailable, 'download unavailable'),
      );
    }
    if (request.body != null || request.query.isNotEmpty) {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad query'),
      );
    }
    final result = await downloads.metadata(
      principal: request.principal!.accountId,
      refId: request.pathParams['refId']!,
    );
    if (result.isErr) return HostResponse.failure(result.failureOrNull!);
    return HostResponse(
      200,
      json: result.value,
      headers: const {
        'cache-control': 'no-store',
        'x-content-type-options': 'nosniff',
      },
    );
  }

  Future<HostResponse> _contentChunk(HostRequest request) async {
    final downloads = _downloads;
    if (downloads == null) {
      return HostResponse.failure(
        const Failure(FailureCode.unavailable, 'download unavailable'),
      );
    }
    if (request.body != null) {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad body'),
      );
    }
    const allowed = {'version', 'offset', 'length'};
    if (request.query.length != allowed.length ||
        request.query.keys.any((key) => !allowed.contains(key))) {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad query'),
      );
    }
    final version = int.tryParse(request.query['version']!);
    final offset = int.tryParse(request.query['offset']!);
    final length = int.tryParse(request.query['length']!);
    if (version == null || offset == null || length == null) {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad range'),
      );
    }
    final result = await downloads.readChunk(
      principal: request.principal!.accountId,
      refId: request.pathParams['refId']!,
      version: version,
      offset: offset,
      length: length,
    );
    if (result.isErr) return HostResponse.failure(result.failureOrNull!);
    final chunk = result.value;
    return HostResponse(
      200,
      bytes: chunk.bytes,
      headers: {
        'content-type': chunk.contentType,
        'content-disposition': 'attachment',
        'cache-control': 'no-store',
        'x-content-type-options': 'nosniff',
        'x-content-version': '${chunk.version}',
        'x-content-sha256': chunk.sha256,
        'x-content-chunk-sha256': chunk.chunkSha256,
        'x-content-offset': '${chunk.offset}',
        'x-content-length': '${chunk.length}',
        'x-content-size': '${chunk.size}',
      },
    );
  }

  // ---------------------------------------------------------------------------
  // R3/A3: my attachments
  // ---------------------------------------------------------------------------

  HostResponse _myAttachmentsUnavailable() => HostResponse.failure(
    const Failure(FailureCode.unavailable, 'my attachments unavailable'),
  );

  static const Map<String, String> _myAttachmentsHeaders = {
    'cache-control': 'no-store',
    'x-content-type-options': 'nosniff',
  };

  Future<HostResponse> _listMyAttachments(HostRequest request) async {
    final service = _myAttachments;
    if (service == null) return _myAttachmentsUnavailable();
    if (request.body != null) {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad body'),
      );
    }
    const allowed = {'limit', 'cursor', 'sourceKind', 'conversationId'};
    if (request.query.keys.any((key) => !allowed.contains(key))) {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad query'),
      );
    }
    var limit = MyAttachmentsService.defaultLimit;
    final rawLimit = request.query['limit'];
    if (rawLimit != null) {
      final parsed = int.tryParse(rawLimit);
      if (parsed == null) {
        return HostResponse.failure(
          const Failure(FailureCode.invalidArgument, 'bad limit'),
        );
      }
      limit = parsed;
    }
    final result = await service.list(
      principal: request.principal!.accountId,
      limit: limit,
      cursor: request.query['cursor'],
      sourceKind: request.query['sourceKind'],
      conversationId: request.query['conversationId'],
    );
    if (result.isErr) return HostResponse.failure(result.failureOrNull!);
    return HostResponse(200, json: result.value, headers: _myAttachmentsHeaders);
  }

  Future<HostResponse> _setRefHidden(HostRequest request) async {
    final service = _myAttachments;
    if (service == null) return _myAttachmentsUnavailable();
    if (request.query.isNotEmpty) {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad query'),
      );
    }
    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>>) {
      return HostResponse.failure(body.failure);
    }
    final json = body.value;
    if (json.length != 1 || json['hidden'] is! bool) {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad body'),
      );
    }
    final result = await service.setHidden(
      principal: request.principal!.accountId,
      refId: request.pathParams['refId']!,
      hidden: json['hidden'] as bool,
    );
    if (result.isErr) return HostResponse.failure(result.failureOrNull!);
    return HostResponse(200, json: result.value, headers: _myAttachmentsHeaders);
  }

  Future<HostResponse> _revokeRef(HostRequest request) async {
    final service = _myAttachments;
    if (service == null) return _myAttachmentsUnavailable();
    if (request.query.isNotEmpty) {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad query'),
      );
    }
    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>>) {
      return HostResponse.failure(body.failure);
    }
    final json = body.value;
    final expected = json['expectedRevision'];
    if (json.length != 1 || expected is! int || expected < 1) {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad body'),
      );
    }
    final result = await service.revoke(
      principal: request.principal!.accountId,
      refId: request.pathParams['refId']!,
      expectedRevision: expected,
    );
    if (result.isErr) return HostResponse.failure(result.failureOrNull!);
    return HostResponse(200, json: result.value, headers: _myAttachmentsHeaders);
  }
}
