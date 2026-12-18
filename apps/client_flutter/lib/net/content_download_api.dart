/// R3/A2 client transport for source-bound, versioned file downloads.
///
/// Metadata and every bounded chunk are authorized by the host against the
/// caller's current source reference. This layer validates response headers,
/// exact byte counts and per-chunk SHA-256; the downloader owns persistence.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'host_connection.dart';

/// Stable ordinary-file limits shared by metadata validation and staging.
abstract final class ContentDownloadLimits {
  static const int maxBytes = 128 * 1024 * 1024;
  static const int maxChunkBytes = 1024 * 1024;
  static final RegExp sha256Pattern = RegExp(r'^[0-9a-f]{64}$');
}

/// Machine-readable failure classes for callers of [ContentDownloader].
enum ContentDownloadFailure {
  cancelled,
  revoked,
  versionChanged,
  digestMismatch,
  invalid,
  tooLarge,
  network,
}

/// Download failure with a safe message that never includes file bytes.
class ContentDownloadException implements Exception {
  const ContentDownloadException(this.failure, this.message);
  final ContentDownloadFailure failure;
  final String message;

  @override
  String toString() => 'ContentDownloadException(${failure.name}): $message';
}

/// Validated metadata for one visible reference.
final class ContentDownloadMetadata {
  const ContentDownloadMetadata({
    required this.refId,
    required this.version,
    required this.mime,
    required this.size,
    required this.sha256,
    required this.chunkBytes,
    required this.downloadOnly,
  });

  final String refId;
  final int version;
  final String mime;
  final int size;
  final String sha256;
  final int chunkBytes;
  final bool downloadOnly;

  factory ContentDownloadMetadata.fromJson(
    Map<String, Object?> json, {
    required String expectedRefId,
  }) {
    final refId = json['refId'];
    final version = json['version'];
    final mime = json['mime'];
    final size = json['size'];
    final digest = json['sha256'];
    final chunkBytes = json['chunkBytes'];
    final downloadOnly = json['downloadOnly'];
    if (refId != expectedRefId ||
        version is! int ||
        version < 1 ||
        mime is! String ||
        mime.isEmpty ||
        mime.length > 255 ||
        size is! int ||
        size < 0 ||
        digest is! String ||
        !ContentDownloadLimits.sha256Pattern.hasMatch(digest) ||
        chunkBytes is! int ||
        chunkBytes < 1 ||
        chunkBytes > ContentDownloadLimits.maxChunkBytes ||
        downloadOnly is! bool) {
      throw const FormatException('invalid content metadata');
    }
    return ContentDownloadMetadata(
      refId: refId as String,
      version: version,
      mime: mime,
      size: size,
      sha256: digest,
      chunkBytes: chunkBytes,
      downloadOnly: downloadOnly,
    );
  }
}

/// One validated range returned by a [ContentDownloadSource].
final class ContentDownloadChunk {
  const ContentDownloadChunk({
    required this.version,
    required this.sha256,
    required this.offset,
    required this.length,
    required this.bytes,
    required this.chunkSha256,
  });

  final int version;
  final String sha256;
  final int offset;
  final int length;
  final Uint8List bytes;
  final String chunkSha256;
}

/// Transport boundary used by [ContentDownloader]; tests can substitute a fake.
abstract interface class ContentDownloadSource {
  Future<ContentDownloadMetadata> readMetadata(
    String refId, {
    HostReadCancellation? cancellation,
  });

  Future<ContentDownloadChunk> readChunk({
    required String refId,
    required ContentDownloadMetadata metadata,
    required int offset,
    required int length,
    HostReadCancellation? cancellation,
  });
}

/// Authenticated HTTP implementation of [ContentDownloadSource].
class ContentDownloadApi implements ContentDownloadSource {
  ContentDownloadApi(this.connection);

  final HostConnection connection;

  static String _refPath(String refId, String template) {
    final valid = validateId(refId, kind: 'content-ref');
    return template.replaceFirst('{refId}', Uri.encodeComponent(valid));
  }

  static const int _maxMetadataBytes = 8 * 1024;

  static bool _hasDirective(String? raw, String directive) =>
      raw?.split(',').any((part) => part.trim().toLowerCase() == directive) ??
      false;

  static bool _isAttachmentDisposition(String? raw) =>
      (raw?.split(';').first.trim().toLowerCase() ?? '') == 'attachment';

  static String _mimeType(String? raw) =>
      (raw?.split(';').first.trim().toLowerCase() ?? '');

  static ContentDownloadException _fromHostFailure(Failure failure) {
    final mapped = switch (failure.code) {
      FailureCode.notFound ||
      FailureCode.forbidden ||
      FailureCode.unauthenticated => ContentDownloadFailure.revoked,
      FailureCode.conflict => ContentDownloadFailure.versionChanged,
      FailureCode.invalidArgument => ContentDownloadFailure.invalid,
      FailureCode.unavailable => ContentDownloadFailure.network,
      _ => ContentDownloadFailure.network,
    };
    return ContentDownloadException(mapped, 'content download failed');
  }

  @override
  Future<ContentDownloadMetadata> readMetadata(
    String refId, {
    HostReadCancellation? cancellation,
  }) async {
    String path;
    try {
      path = _refPath(refId, Routes.contentReference);
    } on FormatException {
      throw const ContentDownloadException(
        ContentDownloadFailure.invalid,
        'invalid content reference',
      );
    }
    final body = BytesBuilder(copy: false);
    try {
      await connection.streamBoundedBinary(
        path,
        maxResponseBytes: _maxMetadataBytes,
        cancellation: cancellation,
        onHeaders: (headers) {
          if (_mimeType(headers['content-type']) != 'application/json' ||
              !_hasDirective(headers['cache-control'], 'no-store') ||
              (headers['x-content-type-options'] ?? '').toLowerCase() !=
                  'nosniff') {
            throw const ContentDownloadException(
              ContentDownloadFailure.invalid,
              'unsafe content metadata headers',
            );
          }
        },
        onData: (chunk) async {
          if (chunk.length > _maxMetadataBytes - body.length) {
            throw const ContentDownloadException(
              ContentDownloadFailure.invalid,
              'content metadata too large',
            );
          }
          body.add(chunk);
        },
      );
      final decoded = jsonDecode(utf8.decode(body.takeBytes()));
      if (decoded is! Map) {
        throw const FormatException('metadata must be an object');
      }
      return ContentDownloadMetadata.fromJson(
        decoded.cast<String, Object?>(),
        expectedRefId: refId,
      );
    } on ContentDownloadException {
      rethrow;
    } on HostRequestException catch (error) {
      throw _fromHostFailure(error.failure);
    } on FormatException {
      throw const ContentDownloadException(
        ContentDownloadFailure.invalid,
        'invalid content metadata response',
      );
    } on SocketException {
      throw const ContentDownloadException(
        ContentDownloadFailure.network,
        'host unavailable',
      );
    } on HttpException {
      throw const ContentDownloadException(
        ContentDownloadFailure.network,
        'host unavailable',
      );
    } on TimeoutException {
      throw const ContentDownloadException(
        ContentDownloadFailure.network,
        'host unavailable',
      );
    }
  }

  @override
  Future<ContentDownloadChunk> readChunk({
    required String refId,
    required ContentDownloadMetadata metadata,
    required int offset,
    required int length,
    HostReadCancellation? cancellation,
  }) async {
    if (offset < 0 ||
        length < 1 ||
        length > ContentDownloadLimits.maxChunkBytes ||
        offset > metadata.size ||
        length > metadata.size - offset) {
      throw const ContentDownloadException(
        ContentDownloadFailure.invalid,
        'invalid content range',
      );
    }
    String path;
    try {
      path = _refPath(refId, Routes.contentReferenceContent);
    } on FormatException {
      throw const ContentDownloadException(
        ContentDownloadFailure.invalid,
        'invalid content reference',
      );
    }
    final body = BytesBuilder(copy: false);
    String? chunkDigest;
    try {
      await connection.streamBoundedBinary(
        path,
        query: {
          'version': '${metadata.version}',
          'offset': '$offset',
          'length': '$length',
        },
        maxResponseBytes: length,
        cancellation: cancellation,
        onHeaders: (headers) {
          if (_mimeType(headers['content-type']) !=
                  'application/octet-stream' ||
              !_isAttachmentDisposition(headers['content-disposition']) ||
              !_hasDirective(headers['cache-control'], 'no-store') ||
              (headers['x-content-type-options'] ?? '').toLowerCase() !=
                  'nosniff') {
            throw const ContentDownloadException(
              ContentDownloadFailure.invalid,
              'unsafe content response headers',
            );
          }
          final version = headers['x-content-version'];
          if (version != '${metadata.version}') {
            throw const ContentDownloadException(
              ContentDownloadFailure.versionChanged,
              'content version changed',
            );
          }
          if (headers['x-content-sha256'] != metadata.sha256 ||
              headers['x-content-size'] != '${metadata.size}') {
            throw const ContentDownloadException(
              ContentDownloadFailure.versionChanged,
              'content identity changed',
            );
          }
          if (headers['x-content-offset'] != '$offset' ||
              headers['x-content-length'] != '$length') {
            throw const ContentDownloadException(
              ContentDownloadFailure.invalid,
              'content range headers mismatch',
            );
          }
          final digest = headers['x-content-chunk-sha256'] ?? '';
          if (!ContentDownloadLimits.sha256Pattern.hasMatch(digest)) {
            throw const ContentDownloadException(
              ContentDownloadFailure.invalid,
              'missing chunk digest',
            );
          }
          chunkDigest = digest;
        },
        onData: (chunk) async {
          body.add(chunk);
        },
      );
    } on ContentDownloadException {
      rethrow;
    } on HostRequestException catch (error) {
      throw _fromHostFailure(error.failure);
    } on FormatException {
      throw const ContentDownloadException(
        ContentDownloadFailure.invalid,
        'invalid content chunk response',
      );
    } on SocketException {
      throw const ContentDownloadException(
        ContentDownloadFailure.network,
        'host unavailable',
      );
    } on HttpException {
      throw const ContentDownloadException(
        ContentDownloadFailure.network,
        'host unavailable',
      );
    } on TimeoutException {
      throw const ContentDownloadException(
        ContentDownloadFailure.network,
        'host unavailable',
      );
    }
    final bytes = body.takeBytes();
    if (bytes.length != length || chunkDigest == null) {
      throw const ContentDownloadException(
        ContentDownloadFailure.invalid,
        'content chunk length mismatch',
      );
    }
    final actual = sha256.convert(bytes).toString();
    if (actual != chunkDigest) {
      throw const ContentDownloadException(
        ContentDownloadFailure.digestMismatch,
        'content chunk digest mismatch',
      );
    }
    return ContentDownloadChunk(
      version: metadata.version,
      sha256: metadata.sha256,
      offset: offset,
      length: length,
      bytes: bytes,
      chunkSha256: chunkDigest!,
    );
  }
}
