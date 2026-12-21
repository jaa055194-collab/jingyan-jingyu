/// R3/A2 source-bound ordinary file download.
///
/// Every metadata and byte request resolves the live source reference again, so
/// a recall, delete, membership change or replacement takes effect between two
/// chunks. Attachment rows are immutable; the reference revision is the content
/// version a caller must present. Storage paths never cross this boundary.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';

import 'content_references.dart';

/// One authorized bounded byte range with the digests needed for atomic writes.
final class ContentChunk {
  const ContentChunk({
    required this.version,
    required this.mime,
    required this.size,
    required this.sha256,
    required this.offset,
    required this.length,
    required this.bytes,
    required this.chunkSha256,
    required this.downloadOnly,
    required this.contentType,
  });

  final int version;
  final String mime;
  final int size;
  final String sha256;
  final int offset;
  final int length;
  final Uint8List bytes;
  final String chunkSha256;
  final bool downloadOnly;
  final String contentType;
}

/// R3/A4 hold registry port (implemented by the lifecycle reclaim service).
/// A download in flight registers a short-lived hold so the reclaim worker
/// does not delete the object between two authorized chunk reads.
abstract interface class AttachmentHoldRegistry {
  Future<void> acquireHold({
    required String attachmentId,
    required String holderKind,
    required String holderId,
    required Duration ttl,
  });

  Future<void> releaseHold({
    required String attachmentId,
    required String holderKind,
    required String holderId,
  });

  /// Releases every hold registered by one holder instance (end of a stream).
  Future<void> releaseHoldsForHolder(String holderId);
}

/// Reference-authorized metadata and bounded range reader.
final class ContentDownloadService {
  ContentDownloadService({
    required ContentReferenceService references,
    required String mediaDir,
    AttachmentHoldRegistry? holds,
  }) : _references = references,
       _mediaDir = mediaDir,
       holds = holds;

  final ContentReferenceService _references;
  final String _mediaDir;

  /// R3/A4 hold registry. The composition root assigns the reclaim service
  /// after the lifecycle module is composed; null keeps pre-A4 behavior.
  AttachmentHoldRegistry? holds;

  /// A download hold lives slightly longer than the gap between two chunk
  /// requests; a finished stream releases it explicitly.
  static const Duration downloadHoldTtl = Duration(minutes: 2);

  String _downloadHolderId(String principal, String refId, int version) =>
      'download:$principal:$refId:$version';

  /// Absolute ordinary-file limit. The upload path enforces the same ceiling.
  static const int maxBytes = 128 * 1024 * 1024;

  /// Largest single response body. Clients persist and verify each chunk before
  /// asking for the next one.
  static const int chunkBytes = 512 * 1024;

  /// Group files deliberately keep their existing smaller transfer ceiling;
  /// this route must not widen `GroupMediaStorage.maxFileContentBytes`.
  static const int groupFileMaxBytes = 8 * 1024 * 1024;

  static final RegExp _sha256Pattern = RegExp(r'^[0-9a-f]{64}$');
  static final RegExp _mimePattern = RegExp(
    r'^[a-z0-9!#$&^_.+-]+/[a-z0-9!#$&^_.+-]+$',
  );

  static const String _octetStream = 'application/octet-stream';
  static const Set<String> _downloadOnlyMimes = {
    'text/html',
    'application/xhtml+xml',
    'image/svg+xml',
  };

  static bool _isDownloadOnly(String mime) => _downloadOnlyMimes.contains(mime);

  static bool _validDigest(Object? value) =>
      value is String && _sha256Pattern.hasMatch(value);

  Future<Result<ResolvedContentRef>> _resolve(
    String principal,
    String refId,
  ) async {
    try {
      validateId(principal, kind: 'account');
      validateId(refId, kind: 'content-ref');
    } on FormatException {
      return err(FailureCode.notFound, 'content not found');
    }
    final result = await _references.resolve(
      principal: principal,
      refId: refId,
      purpose: 'download',
    );
    if (result.isErr) return err(FailureCode.notFound, 'content not found');
    return Ok(result.value);
  }

  static String _baseMime(String raw) {
    final base = raw.split(';').first.trim().toLowerCase();
    return _mimePattern.hasMatch(base) ? base : _octetStream;
  }

  static int _maxBytesFor(ResolvedContentRef resolved) =>
      resolved.ref?.sourceKind == ContentRefKind.groupFile
      ? groupFileMaxBytes
      : maxBytes;

  Future<({String relPath, String mime, int size, String sha256})?> _blob(
    ResolvedContentRef resolved,
  ) async {
    final row = resolved.attachment;
    final mime = row['mime'];
    final declared = row['size'];
    final digest = row['sha256'];
    final relPath = row['rel_path'];
    if (resolved.kind != 'file' ||
        mime is! String ||
        declared is! int ||
        declared < 0 ||
        declared > _maxBytesFor(resolved) ||
        !_validDigest(digest) ||
        relPath is! String ||
        relPath != '${resolved.ownerAccountId}/${resolved.attachmentId}') {
      return null;
    }
    final file = File('$_mediaDir/$relPath');
    try {
      if (!await file.exists() || await file.length() != declared) return null;
    } on FileSystemException {
      return null;
    }
    return (
      relPath: relPath,
      mime: _baseMime(mime),
      size: declared,
      sha256: digest as String,
    );
  }

  /// Safe metadata for one currently visible reference.
  Future<Result<Map<String, Object?>>> metadata({
    required String principal,
    required String refId,
  }) async {
    final resolved = await _resolve(principal, refId);
    if (resolved.isErr) return Err(resolved.failureOrNull!);
    final value = resolved.value;
    final blob = await _blob(value);
    if (blob == null) return err(FailureCode.notFound, 'content not found');
    return Ok(<String, Object?>{
      'refId': value.ref?.refId ?? refId,
      'version': value.contentVersion,
      'mime': blob.mime,
      'size': blob.size,
      'sha256': blob.sha256,
      'chunkBytes': chunkBytes,
      'downloadOnly': _isDownloadOnly(blob.mime),
    });
  }

  /// Read one range after re-resolving live visibility and requiring the exact
  /// immutable content version the caller saw in metadata.
  Future<Result<ContentChunk>> readChunk({
    required String principal,
    required String refId,
    required int version,
    required int offset,
    required int length,
  }) async {
    if (version < 1 ||
        offset < 0 ||
        length < 0 ||
        length > chunkBytes ||
        offset > maxBytes ||
        length > maxBytes - offset) {
      return err(FailureCode.invalidArgument, 'invalid range');
    }
    final resolved = await _resolve(principal, refId);
    if (resolved.isErr) return Err(resolved.failureOrNull!);
    final value = resolved.value;
    if (version != value.contentVersion) {
      return err(FailureCode.conflict, 'content version changed');
    }
    final holds = this.holds;
    if (holds != null) {
      try {
        await holds.acquireHold(
          attachmentId: value.attachmentId,
          holderKind: 'download',
          holderId: _downloadHolderId(principal, refId, version),
          ttl: downloadHoldTtl,
        );
      } catch (_) {
        // A hold is best-effort protection; never block an authorized read.
      }
    }
    final blob = await _blob(value);
    if (blob == null) return err(FailureCode.notFound, 'content not found');
    if (offset > blob.size || length > blob.size - offset) {
      return err(FailureCode.invalidArgument, 'range exceeds content');
    }
    if (length == 0 && (blob.size != 0 || offset != 0)) {
      return err(FailureCode.invalidArgument, 'empty range');
    }
    final bytes = await _readExact(blob.relPath, blob.size, offset, length);
    if (bytes == null) return err(FailureCode.notFound, 'content not found');
    return Ok(
      ContentChunk(
        version: value.contentVersion,
        mime: blob.mime,
        size: blob.size,
        sha256: blob.sha256,
        offset: offset,
        length: length,
        bytes: bytes,
        chunkSha256: sha256.convert(bytes).toString(),
        downloadOnly: _isDownloadOnly(blob.mime),
        // Download bytes are never served as an active web type, including
        // HTML, XHTML, SVG and anything the uploader labelled as such.
        contentType: _octetStream,
      ),
    );
  }

  Future<Uint8List?> _readExact(
    String relPath,
    int declaredSize,
    int offset,
    int length,
  ) async {
    RandomAccessFile? handle;
    try {
      final file = File('$_mediaDir/$relPath');
      handle = await file.open();
      // Re-check the durable length after opening so a replaced or truncated
      // blob never yields a short or over-read chunk.
      if (await handle.length() != declaredSize) return null;
      await handle.setPosition(offset);
      final bytes = await handle.read(length);
      if (bytes.length != length) return null;
      if (await handle.length() != declaredSize) return null;
      return bytes;
    } on FileSystemException {
      return null;
    } finally {
      await handle?.close();
    }
  }

  /// Shared `VisibleContent.openContent` stream. Authentication and version
  /// checks run for every chunk; the whole stream is bounded by `range.length`.
  Stream<List<int>> openStream({
    required String principal,
    required String refId,
    required int version,
    required ByteRange range,
  }) async* {
    if (version < 1 ||
        range.offset < 0 ||
        range.length < 0 ||
        range.length > maxBytes ||
        range.offset > maxBytes - range.length) {
      throw const R3Error('invalid_argument');
    }
    if (range.length == 0) {
      final empty = await readChunk(
        principal: principal,
        refId: refId,
        version: version,
        offset: range.offset,
        length: 0,
      );
      if (empty.isErr) throw _r3ErrorFor(empty.failureOrNull!);
      return;
    }
    var remaining = range.length;
    var offset = range.offset;
    try {
      while (remaining > 0) {
        final length = remaining < chunkBytes ? remaining : chunkBytes;
        final chunk = await readChunk(
          principal: principal,
          refId: refId,
          version: version,
          offset: offset,
          length: length,
        );
        if (chunk.isErr) throw _r3ErrorFor(chunk.failureOrNull!);
        yield chunk.value.bytes;
        offset += length;
        remaining -= length;
      }
    } finally {
      final holds = this.holds;
      if (holds != null) {
        try {
          await holds.releaseHoldsForHolder(
            _downloadHolderId(principal, refId, version),
          );
        } catch (_) {}
      }
    }
  }

  static R3Error _r3ErrorFor(Failure failure) => switch (failure.code) {
    FailureCode.notFound => R3Error.revoked,
    FailureCode.conflict => R3Error.conflict,
    FailureCode.invalidArgument => const R3Error('invalid_argument'),
    _ => const R3Error('unavailable'),
  };
}
