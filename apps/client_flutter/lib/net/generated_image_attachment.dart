import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

/// 一条宿主返回的有界光栅图片：严格校验四字段信封、声明大小与 SHA-256。
/// 路由只负责取回字节，客户端不把本地路径或错误详情交给界面。
final class GeneratedImageAttachment {
  const GeneratedImageAttachment({
    required this.mime,
    required this.size,
    required this.bytes,
    required this.sha256,
  });

  final String mime;
  final int size;
  final Uint8List bytes;
  final String sha256;

  static const int maxBytes = 8 * 1024 * 1024;

  /// Base64 约占原字节的 4/3，额外空间容纳 JSON 字段。
  static const int maxResponseBytes = 12 * 1024 * 1024;

  static const Set<String> allowedMimes = {
    'image/png',
    'image/jpeg',
    'image/gif',
    'image/webp',
    'image/bmp',
  };

  factory GeneratedImageAttachment.fromJson(Object? value) {
    if (value is! Map) throw const FormatException();
    final json = value.cast<String, Object?>();
    const keys = {'mime', 'size', 'sha256', 'dataBase64'};
    if (json.length != keys.length ||
        json.keys.any((key) => !keys.contains(key))) {
      throw const FormatException();
    }
    final mime = json['mime'];
    final size = json['size'];
    final digest = json['sha256'];
    final encoded = json['dataBase64'];
    if (mime is! String ||
        !allowedMimes.contains(mime) ||
        size is! int ||
        size < 1 ||
        size > maxBytes ||
        digest is! String ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(digest) ||
        encoded is! String) {
      throw const FormatException();
    }
    final Uint8List bytes;
    try {
      bytes = base64Decode(encoded);
    } on FormatException {
      throw const FormatException();
    }
    if (bytes.length != size ||
        crypto.sha256.convert(bytes).toString() != digest) {
      throw const FormatException();
    }
    return GeneratedImageAttachment(
      mime: mime,
      size: size,
      bytes: bytes,
      sha256: digest,
    );
  }
}
