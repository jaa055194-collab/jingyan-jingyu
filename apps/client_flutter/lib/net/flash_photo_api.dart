import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'host_connection.dart';

/// One explicit, bounded flash-photo open. The bytes exist only for this view:
/// the caller must never write them to disk, a cache or a durable store.
class FlashPhotoOpen {
  const FlashPhotoOpen({
    required this.mime,
    required this.bytes,
    required this.sha256,
    required this.expiresInMs,
  });

  static const int maxBytes = 8 * 1024 * 1024;

  /// The host owns the burn window; values outside this bound are rejected
  /// rather than clamped so a malformed response is never treated as content.
  static const int maxExpiresInMs = 60 * 1000;
  static const Set<String> allowedMimes = {
    'image/png',
    'image/jpeg',
    'image/gif',
    'image/webp',
    'image/bmp',
  };

  // The host's JSON envelope is small and base64 needs no escaping.
  static const int maxResponseBytes = ((maxBytes + 2) ~/ 3) * 4 + 1024;

  final String mime;
  final Uint8List bytes;
  final String sha256;
  final int expiresInMs;

  factory FlashPhotoOpen.fromJson(Map<String, Object?> json) {
    const invalid = FormatException('闪照响应无效');
    const keys = {'mime', 'size', 'sha256', 'dataBase64', 'expiresInMs'};
    if (json.length != keys.length || !json.keys.every(keys.contains)) {
      throw invalid;
    }
    final mime = json['mime'];
    final size = json['size'];
    final digest = json['sha256'];
    final encoded = json['dataBase64'];
    final expiresInMs = json['expiresInMs'];
    if (mime is! String ||
        !allowedMimes.contains(mime) ||
        size is! int ||
        size < 1 ||
        size > maxBytes ||
        digest is! String ||
        digest.length != 64 ||
        encoded is! String ||
        encoded.length != ((size + 2) ~/ 3) * 4 ||
        expiresInMs is! int ||
        expiresInMs < 1 ||
        expiresInMs > maxExpiresInMs) {
      throw invalid;
    }
    final Uint8List bytes;
    try {
      bytes = base64Decode(encoded);
    } on FormatException {
      throw invalid;
    }
    if (bytes.length != size ||
        base64Encode(bytes) != encoded ||
        crypto.sha256.convert(bytes).toString() != digest) {
      throw invalid;
    }
    return FlashPhotoOpen(
      mime: mime,
      bytes: bytes.asUnmodifiableView(),
      sha256: digest,
      expiresInMs: expiresInMs,
    );
  }
}

/// Explicit view-once photo route. Opening and consuming are separate writes:
/// the caller must open only after a user tap, show the countdown returned by
/// the host, then call [consume] when the view ends (or is dismissed).
class FlashPhotoApi {
  const FlashPhotoApi(this.connection);

  final HostConnection connection;

  Future<FlashPhotoOpen> open({
    required String conversationId,
    required String messageId,
    HostReadCancellation? cancellation,
  }) async {
    final path = Routes.messageFlashPhoto
        .replaceFirst(
          '{conversationId}',
          ConversationId.parse(conversationId).value,
        )
        .replaceFirst('{messageId}', MessageId.parse(messageId).value);
    return FlashPhotoOpen.fromJson(
      await connection.requestBoundedObject(
        'POST',
        path,
        maxResponseBytes: FlashPhotoOpen.maxResponseBytes,
        expectedStatus: 200,
        cancellation: cancellation,
      ),
    );
  }

  /// Burns this viewer's copy. The host marks the view consumed; a repeated call
  /// is idempotent on the host, but this adapter never retries on its own.
  Future<void> consume({
    required String conversationId,
    required String messageId,
  }) async {
    final path = Routes.messageFlashPhotoConsume
        .replaceFirst(
          '{conversationId}',
          ConversationId.parse(conversationId).value,
        )
        .replaceFirst('{messageId}', MessageId.parse(messageId).value);
    final body = await connection.request('POST', path);
    if (body.length != 1 || body['consumed'] != true) {
      throw const FormatException('闪照销毁响应无效');
    }
  }
}