/// R3/A3 「我的附件」客户端协议：可见来源引用分页、个人隐藏/恢复与单引用撤销。
///
/// 模型严格校验字段集合（未知字段一律视为响应无效），不携带路径、正文、
/// 摘要或加密列。错误映射沿用既有 API：宿主 `400/403/404/409` 保持为
/// [HostRequestException] 的 [FailureCode]，本地网络/超时/格式错误映射为
/// `unavailable` 与 [FormatException]。
library;

import 'dart:async';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'host_connection.dart';
import 'strict_json.dart';

/// 引用来源类型；wire 值与宿主 `content_refs.source_kind` 一致。
enum ContentRefSourceKind {
  message('message'),
  groupFile('group_file'),
  groupAlbum('group_album'),
  moment('moment'),
  generatedImage('generated_image'),
  agentArtifact('agent_artifact');

  const ContentRefSourceKind(this.wire);

  final String wire;

  static ContentRefSourceKind? tryParse(Object? raw) {
    if (raw is! String) return null;
    for (final value in values) {
      if (value.wire == raw) return value;
    }
    return null;
  }
}

/// 一条当前账号当前有权读取的来源引用（安全元数据，不含名称/路径/正文）。
final class MyAttachmentItem {
  const MyAttachmentItem({
    required this.refId,
    required this.sourceKind,
    required this.sourceId,
    required this.slot,
    required this.scopeId,
    required this.attachmentId,
    required this.kind,
    required this.mime,
    required this.size,
    required this.revision,
    required this.contentVersion,
    required this.createdAt,
    this.sourceAiId,
  });

  final String refId;
  final ContentRefSourceKind sourceKind;
  final String sourceId;
  final String slot;

  /// 会话来源为会话 ID；动态/生成图/Agent 产物为作者或本人账号。
  final String scopeId;
  final String attachmentId;

  /// `image` / `audio` / `file` 等来源内容类别。
  final String kind;
  final String mime;
  final int size;

  /// 引用修订；隐藏与撤销的乐观并发依据。
  final int revision;

  /// 当前附件内容版本（A1 解析结果）。
  final int contentVersion;
  final DateTime createdAt;

  /// 仅生成图引用在宿主可定位 AI 时出现，用于现有受权图片路由。
  final String? sourceAiId;

  static const Set<String> _requiredFields = {
    'refId',
    'sourceKind',
    'sourceId',
    'slot',
    'scopeId',
    'attachmentId',
    'kind',
    'mime',
    'size',
    'revision',
    'contentVersion',
    'createdAt',
  };
  static const Map<String, Object?> _optionalFields = {'sourceAiId': null};

  static final RegExp _kindPattern = RegExp(r'^[a-z][a-z0-9_]{0,31}$');
  static final RegExp _utcPattern = RegExp(
    r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,6})?Z$',
  );

  factory MyAttachmentItem.fromJson(Object? value) {
    final json = StrictJsonObject(
      value,
      requiredFields: _requiredFields,
      optionalFields: _optionalFields,
      message: '我的附件条目无效',
    );
    final refId = _safeId(json.requiredString('refId'), 'content-ref');
    final sourceKindRaw = json.requiredString('sourceKind');
    final sourceKind = ContentRefSourceKind.tryParse(sourceKindRaw);
    if (sourceKind == null) json.invalid();
    final sourceId = _safeId(json.requiredString('sourceId'), 'source');
    final slot = _safeId(json.requiredString('slot'), 'slot');
    final scopeId = _safeId(json.requiredString('scopeId'), 'scope');
    final attachmentId = _safeId(json.requiredString('attachmentId'), 'attachment');
    final kind = json.requiredString('kind');
    if (!_kindPattern.hasMatch(kind)) json.invalid();
    final mime = json.requiredString('mime');
    if (mime.isEmpty ||
        mime.length > 255 ||
        mime.codeUnits.any((unit) => unit < 0x20 || unit == 0x7f)) {
      json.invalid();
    }
    final size = json.requiredInt('size', min: 0);
    final revision = json.requiredInt('revision', min: 1);
    final contentVersion = json.requiredInt('contentVersion', min: 1);
    final createdAtRaw = json.requiredString('createdAt');
    final createdAt = _utcPattern.hasMatch(createdAtRaw)
        ? DateTime.tryParse(createdAtRaw)
        : null;
    if (createdAt == null || !createdAt.isUtc) json.invalid();
    final sourceAiIdRaw = json.optionalString('sourceAiId');
    String? sourceAiId;
    if (sourceAiIdRaw != null) {
      // 仅生成图携带；其他来源出现该字段视为契约漂移。
      if (sourceKind != ContentRefSourceKind.generatedImage) json.invalid();
      sourceAiId = _safeId(sourceAiIdRaw, 'ai');
    }
    return MyAttachmentItem(
      refId: refId,
      sourceKind: sourceKind,
      sourceId: sourceId,
      slot: slot,
      scopeId: scopeId,
      attachmentId: attachmentId,
      kind: kind,
      mime: mime,
      size: size,
      revision: revision,
      contentVersion: contentVersion,
      createdAt: createdAt,
      sourceAiId: sourceAiId,
    );
  }

  static String _safeId(String raw, String kind) {
    try {
      return validateId(raw, kind: kind);
    } on FormatException {
      throw const FormatException('我的附件条目无效');
    }
  }
}

/// 一页「我的附件」。
final class MyAttachmentsPage {
  MyAttachmentsPage({
    required Iterable<MyAttachmentItem> items,
    required this.nextCursor,
  }) : items = List<MyAttachmentItem>.unmodifiable(items);

  final List<MyAttachmentItem> items;

  /// 不透明游标；没有更多时为 null。原样传回 [MyAttachmentsApi.list]。
  final String? nextCursor;

  bool get hasMore => nextCursor != null;

  factory MyAttachmentsPage.fromJson(Object? value, {required int limit}) {
    final json = StrictJsonObject(
      value,
      requiredFields: const {'items', 'nextCursor'},
      message: '我的附件列表响应无效',
    );
    final rawItems = json.requiredValue('items');
    if (rawItems is! List || rawItems.length > limit) {
      throw const FormatException('我的附件列表响应无效');
    }
    final items = <MyAttachmentItem>[];
    for (final raw in rawItems) {
      items.add(MyAttachmentItem.fromJson(raw));
    }
    final cursor = json.requiredNullableString('nextCursor');
    if (cursor != null &&
        (cursor.isEmpty ||
            cursor.length > 4096 ||
            cursor.codeUnits.any((unit) => unit < 0x20 || unit == 0x7f))) {
      throw const FormatException('我的附件列表响应无效');
    }
    return MyAttachmentsPage(items: items, nextCursor: cursor);
  }
}

/// 隐藏/恢复响应：仅回显本人偏好，不改来源。
final class MyAttachmentHiddenResult {
  const MyAttachmentHiddenResult({required this.refId, required this.hidden});

  final String refId;
  final bool hidden;

  factory MyAttachmentHiddenResult.fromJson(Object? value) {
    final json = StrictJsonObject(
      value,
      requiredFields: const {'refId', 'hidden'},
      message: '隐藏响应无效',
    );
    final refId = MyAttachmentItem._safeId(
      json.requiredString('refId'),
      'content-ref',
    );
    return MyAttachmentHiddenResult(
      refId: refId,
      hidden: json.requiredBool('hidden'),
    );
  }
}

/// 单引用撤销响应。`state` 只会是 `revoked` 或 `deleted`（具体由来源业务决定）。
final class MyAttachmentRevokeResult {
  const MyAttachmentRevokeResult({
    required this.refId,
    required this.sourceKind,
    required this.sourceId,
    required this.state,
    required this.revision,
  });

  final String refId;
  final ContentRefSourceKind sourceKind;
  final String sourceId;
  final String state;
  final int revision;

  factory MyAttachmentRevokeResult.fromJson(
    Object? value, {
    required String expectedRefId,
  }) {
    final json = StrictJsonObject(
      value,
      requiredFields: const {
        'refId',
        'sourceKind',
        'sourceId',
        'state',
        'revision',
      },
      message: '撤销响应无效',
    );
    final refId = MyAttachmentItem._safeId(
      json.requiredString('refId'),
      'content-ref',
    );
    if (refId != expectedRefId) throw const FormatException('撤销响应无效');
    final sourceKind = ContentRefSourceKind.tryParse(
      json.requiredString('sourceKind'),
    );
    if (sourceKind == null) throw const FormatException('撤销响应无效');
    final sourceId = MyAttachmentItem._safeId(
      json.requiredString('sourceId'),
      'source',
    );
    final state = json.requiredString('state');
    if (state != 'revoked' && state != 'deleted') {
      throw const FormatException('撤销响应无效');
    }
    final revision = json.requiredInt('revision', min: 1);
    return MyAttachmentRevokeResult(
      refId: refId,
      sourceKind: sourceKind,
      sourceId: sourceId,
      state: state,
      revision: revision,
    );
  }
}

/// 「我的附件」HTTP 适配：列表/隐藏/撤销。所有方法只做传输与严格解析。
class MyAttachmentsApi {
  const MyAttachmentsApi(this.connection);

  final HostConnection connection;

  static const int defaultLimit = 50;
  static const int maxLimit = 100;

  /// `GET /api/v1/my-attachments`。
  ///
  /// [limit] 1..100；[cursor] 为上一页 `nextCursor` 原样值；[sourceKind] 与
  /// [conversationId] 为可选筛选。参数在本地先校验，越界/非法直接
  /// [ArgumentError]，不产生网络请求。
  Future<MyAttachmentsPage> list({
    int limit = defaultLimit,
    String? cursor,
    ContentRefSourceKind? sourceKind,
    String? conversationId,
  }) async {
    if (limit < 1 || limit > maxLimit) {
      throw ArgumentError.value(limit, 'limit', '必须在 1..$maxLimit 之间');
    }
    if (cursor != null && cursor.isEmpty) {
      throw ArgumentError.value(cursor, 'cursor', '不能为空字符串');
    }
    String? normalizedConversationId;
    if (conversationId != null) {
      try {
        normalizedConversationId = validateId(
          conversationId,
          kind: 'conversation',
        );
      } on FormatException {
        throw ArgumentError.value(conversationId, 'conversationId', '会话标识无效');
      }
    }
    final query = <String, String>{
      'limit': '$limit',
      'cursor': ?cursor,
      'sourceKind': ?sourceKind?.wire,
      'conversationId': ?normalizedConversationId,
    };
    try {
      final body = await connection.request(
        'GET',
        Routes.myAttachments,
        query: query,
      );
      return MyAttachmentsPage.fromJson(body, limit: limit);
    } on HostRequestException {
      rethrow;
    } on FormatException {
      throw const FormatException('我的附件列表响应无效');
    } on SocketException {
      throw _unavailable();
    } on HttpException {
      throw _unavailable();
    } on TimeoutException {
      throw _unavailable();
    }
  }

  /// `PUT /api/v1/content-refs/{refId}/hidden`。隐藏绑定当前引用修订。
  Future<MyAttachmentHiddenResult> setHidden(
    String refId, {
    required bool hidden,
  }) async {
    final path = _refPath(Routes.contentReferenceHidden, refId);
    try {
      final body = await connection.request(
        'PUT',
        path,
        body: <String, Object?>{'hidden': hidden},
      );
      final result = MyAttachmentHiddenResult.fromJson(body);
      if (result.refId != refId || result.hidden != hidden) {
        throw const FormatException('隐藏响应无效');
      }
      return result;
    } on HostRequestException {
      rethrow;
    } on FormatException {
      throw const FormatException('隐藏响应无效');
    } on SocketException {
      throw _unavailable();
    } on HttpException {
      throw _unavailable();
    } on TimeoutException {
      throw _unavailable();
    }
  }

  /// `POST /api/v1/content-refs/{refId}/revoke`，携带 `expectedRevision`。
  ///
  /// 来源版本已变化时宿主返回 409（[FailureCode.conflict]），调用方应重新读取
  /// 列表/引用再决定是否重试。
  Future<MyAttachmentRevokeResult> revoke(
    String refId, {
    required int expectedRevision,
  }) async {
    final path = _refPath(Routes.contentReferenceRevoke, refId);
    if (expectedRevision < 1) {
      throw ArgumentError.value(expectedRevision, 'expectedRevision', '必须 ≥ 1');
    }
    try {
      final body = await connection.request(
        'POST',
        path,
        body: <String, Object?>{'expectedRevision': expectedRevision},
      );
      return MyAttachmentRevokeResult.fromJson(body, expectedRefId: refId);
    } on HostRequestException {
      rethrow;
    } on FormatException {
      throw const FormatException('撤销响应无效');
    } on SocketException {
      throw _unavailable();
    } on HttpException {
      throw _unavailable();
    } on TimeoutException {
      throw _unavailable();
    }
  }

  static String _refPath(String template, String refId) {
    final String valid;
    try {
      valid = validateId(refId, kind: 'content-ref');
    } on FormatException {
      throw ArgumentError.value(refId, 'refId', '引用标识无效');
    }
    return template.replaceFirst('{refId}', Uri.encodeComponent(valid));
  }

  static HostRequestException _unavailable() => const HostRequestException(
    Failure(FailureCode.unavailable, '宿主暂不可用'),
  );
}
