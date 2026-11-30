import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'host_connection.dart';

final RegExp _sha256 = RegExp(r'^[0-9a-f]{64}$');

/// 宿主返回的一张群相册条目（投影，不含图片字节）。
///
/// 只解析宿主明确返回的字段；未知字段直接拒绝，避免把别的会话或他人的附件
/// 混进当前群相册。
class GroupAlbumItem {
  const GroupAlbumItem({
    required this.id,
    required this.conversationId,
    required this.uploaderId,
    required this.attachmentId,
    required this.createdAt,
    required this.mime,
    required this.size,
    this.caption,
    this.width,
    this.height,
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

  /// 宿主声明的上限（CONTRACT §3.7）。
  static const int maxImageBytes = 8 * 1024 * 1024;
  static const int maxCaptionLength = 500;
  static const Set<String> allowedMimes = {
    'image/png',
    'image/jpeg',
    'image/gif',
    'image/webp',
    'image/bmp',
  };

  static const Set<String> _keys = {
    'id',
    'conversationId',
    'uploaderId',
    'attachmentId',
    'caption',
    'createdAt',
    'mime',
    'size',
    'width',
    'height',
  };

  factory GroupAlbumItem.fromJson(Map<String, Object?> json) {
    if (json.keys.any((key) => !_keys.contains(key))) {
      throw const FormatException('群相册条目响应无效');
    }
    final id = json['id'];
    final conversationId = json['conversationId'];
    final uploaderId = json['uploaderId'];
    final attachmentId = json['attachmentId'];
    final createdAt = json['createdAt'];
    final mime = json['mime'];
    final size = json['size'];
    final caption = json['caption'];
    if (id is! String ||
        conversationId is! String ||
        uploaderId is! String ||
        attachmentId is! String ||
        createdAt is! String ||
        mime is! String ||
        !allowedMimes.contains(mime) ||
        size is! int ||
        size < 1 ||
        size > maxImageBytes) {
      throw const FormatException('群相册条目响应无效');
    }
    if (caption != null) {
      if (caption is! String ||
          caption.trim().isEmpty ||
          caption.trim() != caption ||
          caption.length > maxCaptionLength) {
        throw const FormatException('群相册条目响应无效');
      }
    }
    final width = json['width'];
    final height = json['height'];
    if ((width != null && (width is! int || width < 0)) ||
        (height != null && (height is! int || height < 0))) {
      throw const FormatException('群相册条目响应无效');
    }
    final parsedAt = DateTime.tryParse(createdAt);
    if (parsedAt == null || !parsedAt.isUtc) {
      throw const FormatException('群相册条目响应无效');
    }
    try {
      return GroupAlbumItem(
        id: validateId(id, kind: 'album'),
        conversationId: validateId(conversationId, kind: 'conversation'),
        uploaderId: validateId(uploaderId, kind: 'account'),
        attachmentId: validateId(attachmentId, kind: 'attachment'),
        caption: caption as String?,
        createdAt: parsedAt,
        mime: mime,
        size: size,
        width: width as int?,
        height: height as int?,
      );
    } on FormatException {
      throw const FormatException('群相册条目响应无效');
    }
  }
}

/// 宿主返回的一条群文件条目（投影，不含文件字节）。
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

  /// 本阶段客户端下载/预览的硬上限（CONTRACT §3.7、§8 限制 3）。
  static const int maxContentBytes = 8 * 1024 * 1024;
  static const int maxNameLength = 200;

  static const Set<String> _keys = {
    'id',
    'conversationId',
    'uploaderId',
    'attachmentId',
    'name',
    'createdAt',
    'mime',
    'size',
  };

  factory GroupFileItem.fromJson(Map<String, Object?> json) {
    if (json.keys.any((key) => !_keys.contains(key))) {
      throw const FormatException('群文件条目响应无效');
    }
    final id = json['id'];
    final conversationId = json['conversationId'];
    final uploaderId = json['uploaderId'];
    final attachmentId = json['attachmentId'];
    final name = json['name'];
    final createdAt = json['createdAt'];
    final mime = json['mime'];
    final size = json['size'];
    if (id is! String ||
        conversationId is! String ||
        uploaderId is! String ||
        attachmentId is! String ||
        name is! String ||
        createdAt is! String ||
        mime is! String ||
        mime.trim().isEmpty ||
        size is! int ||
        size < 1) {
      throw const FormatException('群文件条目响应无效');
    }
    final trimmed = name.trim();
    if (trimmed.isEmpty ||
        trimmed != name ||
        trimmed.length > maxNameLength ||
        trimmed.contains('/') ||
        trimmed.contains(r'\') ||
        name.codeUnits.any((unit) => unit < 0x20 || unit == 0x7f)) {
      throw const FormatException('群文件条目响应无效');
    }
    final parsedAt = DateTime.tryParse(createdAt);
    if (parsedAt == null || !parsedAt.isUtc) {
      throw const FormatException('群文件条目响应无效');
    }
    try {
      return GroupFileItem(
        id: validateId(id, kind: 'file'),
        conversationId: validateId(conversationId, kind: 'conversation'),
        uploaderId: validateId(uploaderId, kind: 'account'),
        attachmentId: validateId(attachmentId, kind: 'attachment'),
        name: name,
        createdAt: parsedAt,
        mime: mime,
        size: size,
      );
    } on FormatException {
      throw const FormatException('群文件条目响应无效');
    }
  }
}

/// 一张有界的群相册图片字节：校验声明大小、MIME 与 SHA-256 后才交给界面。
class GroupAlbumImage {
  const GroupAlbumImage({
    required this.mime,
    required this.bytes,
    required this.sha256,
  });

  final String mime;
  final Uint8List bytes;
  final String sha256;

  factory GroupAlbumImage.fromJson(Map<String, Object?> json) {
    const keys = {'mime', 'size', 'sha256', 'dataBase64'};
    if (json.length != keys.length ||
        json.keys.any((key) => !keys.contains(key))) {
      throw const FormatException('群相册图片响应无效');
    }
    final mime = json['mime'];
    final size = json['size'];
    final digest = json['sha256'];
    final encoded = json['dataBase64'];
    if (mime is! String ||
        !GroupAlbumItem.allowedMimes.contains(mime) ||
        size is! int ||
        size < 1 ||
        size > GroupAlbumItem.maxImageBytes ||
        digest is! String ||
        !_sha256.hasMatch(digest) ||
        encoded is! String) {
      throw const FormatException('群相册图片响应无效');
    }
    final Uint8List bytes;
    try {
      bytes = base64Decode(encoded);
    } on FormatException {
      throw const FormatException('群相册图片响应无效');
    }
    if (bytes.length != size || crypto.sha256.convert(bytes).toString() != digest) {
      throw const FormatException('群相册图片响应无效');
    }
    return GroupAlbumImage(mime: mime, bytes: bytes, sha256: digest);
  }
}

/// 一份有界的群文件内容：校验声明大小、SHA-256 后才交给界面。
class GroupFileContent {
  const GroupFileContent({
    required this.mime,
    required this.bytes,
    required this.sha256,
  });

  final String mime;
  final Uint8List bytes;
  final String sha256;

  factory GroupFileContent.fromJson(Map<String, Object?> json) {
    const keys = {'mime', 'size', 'sha256', 'dataBase64'};
    if (json.length != keys.length ||
        json.keys.any((key) => !keys.contains(key))) {
      throw const FormatException('群文件内容响应无效');
    }
    final mime = json['mime'];
    final size = json['size'];
    final digest = json['sha256'];
    final encoded = json['dataBase64'];
    if (mime is! String ||
        mime.trim().isEmpty ||
        size is! int ||
        size < 1 ||
        size > GroupFileItem.maxContentBytes ||
        digest is! String ||
        !_sha256.hasMatch(digest) ||
        encoded is! String) {
      throw const FormatException('群文件内容响应无效');
    }
    final Uint8List bytes;
    try {
      bytes = base64Decode(encoded);
    } on FormatException {
      throw const FormatException('群文件内容响应无效');
    }
    if (bytes.length != size || crypto.sha256.convert(bytes).toString() != digest) {
      throw const FormatException('群文件内容响应无效');
    }
    return GroupFileContent(mime: mime, bytes: bytes, sha256: digest);
  }
}

/// 文件超过本阶段 8 MiB 下载上限。宿主只返回大小、不返回字节。
class GroupFileTooLarge implements Exception {
  const GroupFileTooLarge(this.size);

  final int size;

  @override
  String toString() => '文件过大（$size 字节），本阶段不支持下载';
}

String _conversationPath(String route, String conversationId) {
  final id = validateId(conversationId, kind: 'conversation');
  return route.replaceFirst('{conversationId}', Uri.encodeComponent(id));
}

String _itemPath(
  String route,
  String conversationId,
  String itemId, {
  String placeholder = 'itemId',
}) {
  return _conversationPath(route, conversationId).replaceFirst(
    '{$placeholder}',
    Uri.encodeComponent(validateId(itemId, kind: 'item')),
  );
}

/// 把宿主侧的连接/超时错误收敛成可展示的 [HostRequestException]，并把
/// 响应解析失败的 [FormatException] 换成页面文案。绝不自动重试写操作。
Future<T> _guard<T>(String message, Future<T> Function() action) async {
  try {
    return await action();
  } on HostRequestException {
    rethrow;
  } on FormatException {
    throw FormatException(message);
  } on IOException {
    throw const HostRequestException(
      Failure(FailureCode.unavailable, '宿主暂不可用'),
    );
  } on TimeoutException {
    throw const HostRequestException(
      Failure(FailureCode.unavailable, '宿主暂不可用'),
    );
  }
}

List<T> _parseItems<T>(
  Map<String, Object?> json,
  T Function(Map<String, Object?> item) parse,
  String message,
) {
  final items = json['items'];
  if (items is! List || json.length != 1) throw FormatException(message);
  try {
    return List<T>.unmodifiable(
      items.map((item) {
        if (item is! Map) throw FormatException(message);
        return parse(item.cast<String, Object?>());
      }),
    );
  } on FormatException {
    throw FormatException(message);
  }
}

/// 群相册的宿主投影读写（CONTRACT §3.7）。
///
/// 只做在线显式操作：列表/图片读取、登记一张本人已上传的图片、删除本人或
/// 群主可删的条目。字节永远来自宿主的显式读取，不在本地推断。
class GroupAlbumApi {
  GroupAlbumApi(this._connection);

  final HostConnection _connection;

  /// 单页上限（CONTRACT §3.2：1–50，默认 20）。
  static const int maxLimit = 50;
  static const int defaultLimit = 20;

  Future<List<GroupAlbumItem>> list(
    String conversationId, {
    int limit = defaultLimit,
    bool retryAuthentication = true,
  }) async {
    if (limit < 1 || limit > maxLimit) {
      throw const FormatException('群相册列表分页参数无效');
    }
    final path = _conversationPath(Routes.groupAlbum, conversationId);
    final items = await _guard('群相册列表响应无效', () async {
      final json = await _connection.request(
        'GET',
        path,
        query: {'limit': '$limit'},
        retryAuthentication: retryAuthentication,
      );
      return _parseItems(json, GroupAlbumItem.fromJson, '群相册列表响应无效');
    });
    final expected = validateId(conversationId, kind: 'conversation');
    if (items.any((item) => item.conversationId != expected)) {
      throw const FormatException('群相册列表响应无效');
    }
    return items;
  }

  /// 登记一张**本人已上传**的图片附件（CONTRACT §3.7）。
  Future<GroupAlbumItem> add({
    required String conversationId,
    required String attachmentId,
    String? caption,
    bool retryAuthentication = true,
  }) async {
    final normalizedCaption = caption?.trim();
    if (normalizedCaption != null &&
        normalizedCaption.length > GroupAlbumItem.maxCaptionLength) {
      throw const FormatException('相册说明不能超过 500 个字符');
    }
    final path = _conversationPath(Routes.groupAlbum, conversationId);
    final item = await _guard('群相册登记响应无效', () async {
      final json = await _connection.request(
        'POST',
        path,
        body: {
          'attachmentId': validateId(attachmentId, kind: 'attachment'),
          if (normalizedCaption != null && normalizedCaption.isNotEmpty)
            'caption': normalizedCaption,
        },
        retryAuthentication: retryAuthentication,
      );
      return GroupAlbumItem.fromJson(json);
    });
    if (item.conversationId != conversationId) {
      throw const FormatException('群相册登记响应无效');
    }
    return item;
  }

  /// 读取一张相册图片的有界字节（成员 + 历史边界由宿主判定）。
  Future<GroupAlbumImage> readImage({
    required String conversationId,
    required String itemId,
  }) async {
    final path = _itemPath(
      Routes.groupAlbumItemImage,
      conversationId,
      itemId,
    );
    return _guard('群相册图片响应无效', () async {
      final json = await _connection.getBoundedJson(
        path,
        maxResponseBytes: 12 * 1024 * 1024,
      );
      return GroupAlbumImage.fromJson(json);
    });
  }

  /// 删除一条相册条目（上传者或群主）；宿主同时删除附件。
  Future<void> delete({
    required String conversationId,
    required String itemId,
    bool retryAuthentication = true,
  }) async {
    final path = _itemPath(Routes.groupAlbumItem, conversationId, itemId);
    await _guard('群相册删除响应无效', () async {
      await _connection.request(
        'DELETE',
        path,
        retryAuthentication: retryAuthentication,
      );
    });
  }
}

/// 群文件的宿主投影读写（CONTRACT §3.7）。
class GroupFilesApi {
  GroupFilesApi(this._connection);

  final HostConnection _connection;

  static const int maxLimit = 50;
  static const int defaultLimit = 20;

  Future<List<GroupFileItem>> list(
    String conversationId, {
    int limit = defaultLimit,
    bool retryAuthentication = true,
  }) async {
    if (limit < 1 || limit > maxLimit) {
      throw const FormatException('群文件列表分页参数无效');
    }
    final path = _conversationPath(Routes.groupFiles, conversationId);
    final items = await _guard('群文件列表响应无效', () async {
      final json = await _connection.request(
        'GET',
        path,
        query: {'limit': '$limit'},
        retryAuthentication: retryAuthentication,
      );
      return _parseItems(json, GroupFileItem.fromJson, '群文件列表响应无效');
    });
    final expected = validateId(conversationId, kind: 'conversation');
    if (items.any((item) => item.conversationId != expected)) {
      throw const FormatException('群文件列表响应无效');
    }
    return items;
  }

  /// 登记一个**本人已上传**的文件附件（CONTRACT §3.7）。
  Future<GroupFileItem> add({
    required String conversationId,
    required String attachmentId,
    required String name,
    bool retryAuthentication = true,
  }) async {
    final normalized = name.trim();
    if (normalized.isEmpty ||
        normalized.length > GroupFileItem.maxNameLength ||
        normalized.contains('/') ||
        normalized.contains(r'\') ||
        normalized.codeUnits.any((unit) => unit < 0x20 || unit == 0x7f)) {
      throw const FormatException('群文件名称无效');
    }
    final path = _conversationPath(Routes.groupFiles, conversationId);
    final item = await _guard('群文件登记响应无效', () async {
      final json = await _connection.request(
        'POST',
        path,
        body: {
          'attachmentId': validateId(attachmentId, kind: 'attachment'),
          'name': normalized,
        },
        retryAuthentication: retryAuthentication,
      );
      return GroupFileItem.fromJson(json);
    });
    if (item.conversationId != conversationId) {
      throw const FormatException('群文件登记响应无效');
    }
    return item;
  }

  /// 读取一份群文件的有界内容。超过 8 MiB 时宿主不返回字节，客户端在发出
  /// 请求前就用列表里的大小给出诚实结果。
  Future<GroupFileContent> readContent({
    required String conversationId,
    required String fileId,
    int? declaredSize,
  }) async {
    if (declaredSize != null && declaredSize > GroupFileItem.maxContentBytes) {
      throw GroupFileTooLarge(declaredSize);
    }
    final path = _itemPath(
      Routes.groupFileContent,
      conversationId,
      fileId,
      placeholder: 'fileId',
    );
    return _guard('群文件内容响应无效', () async {
      final json = await _connection.getBoundedJson(
        path,
        maxResponseBytes: 12 * 1024 * 1024,
      );
      return GroupFileContent.fromJson(json);
    });
  }

  /// 删除一条群文件（上传者或群主）；宿主同时删除附件。
  Future<void> delete({
    required String conversationId,
    required String fileId,
    bool retryAuthentication = true,
  }) async {
    final path = _itemPath(
      Routes.groupFile,
      conversationId,
      fileId,
      placeholder: 'fileId',
    );
    await _guard('群文件删除响应无效', () async {
      await _connection.request(
        'DELETE',
        path,
        retryAuthentication: retryAuthentication,
      );
    });
  }
}
