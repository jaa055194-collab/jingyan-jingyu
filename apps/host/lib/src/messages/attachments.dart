/// 附件服务（M03 attachments）：分片上传、正文抽取与加密落库、可见性读取。
///
/// 媒体本体存宿主硬盘（`{mediaDir}/{owner}/{id}`），库里只存索引与加密正文。
/// 上传中写 `.part`，完成后校验声明大小与 sha256 再改名落库。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_core/official_session.dart'
    show officialWritebackMaxArtifactBytes;
import 'package:jingyu_protocol/jingyu_protocol.dart' show MessageKind;

import '../lifecycle/quota.dart';
import '../references/content_references.dart';
import '../storage/cipher.dart';
import '../storage/database.dart';
import 'attachment_extraction.dart';

/// 磁盘剩余/总容量探测。注入假实现即可在测试里控制配额分支。
typedef DiskSpaceProbe = Future<({int freeBytes, int totalBytes})> Function();

/// Bounded message attachment bytes, without paths or extracted text.
class AttachmentContent {
  const AttachmentContent({
    required this.mime,
    required this.size,
    required this.sha256,
    required this.bytes,
  });

  final String mime;
  final int size;
  final String sha256;
  final List<int> bytes;
}

/// Image bytes with the existing image preview API.
class AttachmentImageContent extends AttachmentContent {
  const AttachmentImageContent({
    required super.mime,
    required super.size,
    required super.sha256,
    required super.bytes,
  });
}

/// One delivered attachment whose bytes are staged on disk, not yet a row.
///
/// R3/G4b authorized delivery: an official-session artifact must be usable by
/// the AI sender's message under the R3/A1 source-grant rule (attachment owner
/// == message sender and attachment conversation == message conversation). The
/// caller stages the bytes and then inserts the row and the message in the same
/// transaction. [discard] removes the staged blob after any failure/rollback;
/// it is idempotent and never throws.
final class DeliveredAttachment {
  DeliveredAttachment({
    required this.attachmentId,
    required this.ownerAccountId,
    required this.conversationId,
    required this.mime,
    required this.size,
    required this.sha256,
    required this.relPath,
    required this.extractionStatus,
    required String? sealedText,
    required this.createdAt,
    required String absolutePath,
  }) : _sealedText = sealedText,
       _absolutePath = absolutePath;

  final String attachmentId;
  final String ownerAccountId;
  final String conversationId;

  /// Delivered artifacts are always canonical `file` attachments.
  String get kind => 'file';
  final String mime;
  final int size;
  final String sha256;
  final String relPath;
  final String extractionStatus;
  final String createdAt;

  /// Encrypted extracted text, created from the final staged bytes.
  final String? _sealedText;
  final String _absolutePath;
  bool _inserted = false;

  /// Inserts the metadata row inside the caller's transaction. The message
  /// append in that same transaction registers the A1 reference; a rollback
  /// leaves no row, so the caller must [discard] the staged blob.
  Future<void> insertInTransaction(Tx tx) async {
    if (_inserted) {
      throw StateError('Delivered attachment row already inserted');
    }
    await tx.execute(
      'INSERT INTO attachments('
      'id, owner_account_id, conversation_id, kind, mime, size, sha256, '
      'rel_path, width, height, duration_ms, extracted_text, extraction_status, '
      'created_at'
      ') VALUES (?, ?, ?, ?, ?, ?, ?, ?, NULL, NULL, NULL, ?, ?, ?)',
      [
        attachmentId,
        ownerAccountId,
        conversationId,
        kind,
        mime,
        size,
        sha256,
        relPath,
        _sealedText,
        extractionStatus,
        createdAt,
      ],
    );
    _inserted = true;
  }

  /// Removes the staged blob without touching any committed metadata.
  Future<void> discard() async {
    try {
      final file = File(_absolutePath);
      if (await file.exists()) await file.delete();
    } catch (_) {
      // Best effort: an orphaned blob has no metadata and no reader path.
    }
  }
}

/// Internal sentinel: the upload reservation expired or was released while a
/// completion was in flight; the transaction rolls back and the blob is removed.
class _UploadReservationInactive implements Exception {
  const _UploadReservationInactive();
}

/// Collects the single digest emitted by `Hash.startChunkedConversion`.
final class _DigestCollector implements Sink<Digest> {
  Digest? _value;

  Digest get value => _value!;

  @override
  void add(Digest data) {
    _value = data;
  }

  @override
  void close() {}
}

/// 附件服务。调用方负责 database/cipher 生命周期与 mediaDir 可写性。
class AttachmentService {
  AttachmentService({
    required Database database,
    required ColumnCipher cipher,
    required String mediaDir,
    this.clock = const SystemClock(),
    DiskSpaceProbe? diskSpace,
    int quotaBytes = QuotaPolicy.defaultQuotaBytes,
    String Function()? newId,
  }) : _database = database,
       _cipher = cipher,
       _mediaDir = mediaDir,
       _quotaBytes = quotaBytes,
       _newId = newId ?? _randomId,
       _diskSpace = diskSpace;

  final Database _database;
  final ColumnCipher _cipher;
  final String _mediaDir;
  final Clock clock;
  final int _quotaBytes;
  final String Function() _newId;

  /// 可注入的磁盘探针；缺省时使用尽力而为的默认实现。
  final DiskSpaceProbe? _diskSpace;

  /// R3/A1 unified reference resolver. The composition root assigns it right
  /// after construction (membership is composed after the attachment service).
  /// Legacy/isolated fixtures that never assign it keep the pre-A1 per-source
  /// owner/conversation rules; the default host always wires it.
  ContentReferenceService? references;

  /// R3/A4 quota ledger port. The default host wires the same SQLite ledger
  /// used by `LifecycleModule`/`QuotaService` so upload initiation reserves
  /// bytes in the same transaction as the upload row, completion settles them,
  /// and abort/timeout releases them. Isolated fixtures that never assign it
  /// keep the legacy aggregate `SUM(attachments.size)` evaluation.
  UploadQuotaLedger? quota;

  /// 单次上传声明的绝对上限。作为内存/磁盘 DoS 的第一道上界；真实配额由
  /// [QuotaPolicy] / [QuotaLedger]（默认每账号 1 GiB）判定。
  static const int _maxDeclaredBytes = 128 * 1024 * 1024;

  /// 超过此大小的附件不做正文抽取（避免把整份大文件读进内存）。
  static const int _maxExtractInputBytes = 4 * 1024 * 1024;

  /// 参考 HTTP 适配层 JSON 体上限 1 MiB（http_server.dart），分片以 base64 传输，
  /// 因此对外公布的分片大小必须小于 1MiB 的 base64 膨胀后上限。
  static const int _transportChunkBytes = 512 * 1024;

  /// 每账号最多同时存在的 pending 上传会话数（并发上传闸门，DB 计数，不会泄漏）。
  static const int _maxPendingUploadsPerAccount = 3;

  /// 预览路由的绝对字节上限：base64 JSON 单次传输，不做通用下载通道。
  static const int _maxPreviewBytes = 8 * 1024 * 1024;

  /// 图片预览不再单独设比上传更紧的上限：只要附件符合上传契约
  /// （≤[_maxDeclaredBytes]）就允许预览，避免手机大图（例如 11MiB）能发送却
  /// 永远无法显示。语音预览仍沿用 [_maxPreviewBytes] 的独立上限。
  static const int _maxImagePreviewBytes = _maxDeclaredBytes;

  /// 只允许光栅图片；SVG 等可执行/可外链格式不在预览范围。
  static const Set<String> _imageMimeTypes = {
    'image/png',
    'image/jpeg',
    'image/gif',
    'image/webp',
    'image/bmp',
  };

  /// 语音消息容器白名单：既有 M4A/AAC 与阶段六的 16kHz 单声道 16-bit WAV
  /// （客户端录制 WAV 以复用既有 ASR 契约）。容器嗅探由 [_isVoiceContainer]
  /// 按 MIME 选择；大小、owner、会话与 sha256 校验保持不变。
  static const Set<String> _voiceMimeTypes = {'audio/mp4', 'audio/wav'};

  static const Set<String> _kinds = {
    'file',
    'image',
    'video',
    'voice',
    'text',
    'live2d',
  };

  static String _randomId() {
    final random = Random.secure();
    return base64UrlEncode(List.generate(24, (_) => random.nextInt(256)));
  }

  static UploadKind? _uploadKind(String kind) => switch (kind) {
    'file' => UploadKind.file,
    'image' => UploadKind.image,
    'video' => UploadKind.video,
    'voice' => UploadKind.voice,
    'text' => UploadKind.text,
    'live2d' => UploadKind.live2d,
    _ => null,
  };

  Future<({int freeBytes, int totalBytes})> _probeDisk() async {
    final probe = _diskSpace;
    if (probe != null) return probe();
    return _defaultDiskSpace();
  }

  Future<({int freeBytes, int totalBytes})> _defaultDiskSpace() async {
    // dart:io 没有可移植的空闲空间查询接口，尽力保证目录存在；无法探测时按
    // “充足”处理，绝不用不可用的探针拦住合法上传。
    try {
      final directory = Directory(_mediaDir);
      if (!await directory.exists()) await directory.create(recursive: true);
    } catch (_) {
      // 目录不可用时与探针失败同义：按充足处理，后续写盘会真实报错。
    }
    const ample = QuotaPolicy.defaultQuotaBytes;
    return (freeBytes: ample, totalBytes: ample);
  }

  String _ownerDir(String ownerAccountId) => '$_mediaDir/$ownerAccountId';

  // The default host shares this service across HTTP handlers. SQLite serializes
  // its own calls, not the part-file I/O between a ledger read and commit.
  final _uploadTails = <(String, String), Future<void>>{};

  Future<T> _serializeUpload<T>(
    String ownerAccountId,
    String uploadId,
    Future<T> Function() action,
  ) async {
    final key = (ownerAccountId, uploadId);
    final previous = _uploadTails[key];
    final done = Completer<void>();
    _uploadTails[key] = done.future;
    try {
      if (previous != null) await previous;
      return await action();
    } finally {
      done.complete();
      if (_uploadTails[key] == done.future) _uploadTails.remove(key);
    }
  }

  // The committed ledger is authoritative. Never recreate or pad a missing
  // committed prefix; only a suffix beyond that boundary can be discarded.
  // A duplicate only checks the prefix; a write or completion can trim it.
  Future<Failure?> _preparePart(
    File part,
    int received, {
    List<int>? bytes,
    bool verifyOnly = false,
  }) async {
    final exists = await part.exists();
    if (!exists && received != 0) {
      return const Failure(FailureCode.internal, 'upload part missing');
    }
    final length = exists ? await part.length() : 0;
    if (length < received) {
      return const Failure(FailureCode.invalidArgument, 'stored size mismatch');
    }
    if (verifyOnly || (bytes == null && exists && length == received)) {
      return null;
    }
    if (!exists) await part.parent.create(recursive: true);
    final handle = await part.open(mode: FileMode.append);
    try {
      if (length > received) await handle.truncate(received);
      if (bytes != null) {
        await handle.setPosition(received);
        await handle.writeFrom(bytes);
      }
      // Persist the new file state before the caller can commit the ledger.
      await handle.flush();
    } finally {
      await handle.close();
    }
    return null;
  }

  /// 初始化一次上传会话。返回 uploadId 与建议分片大小。
  Future<Result<Map<String, Object?>>> initiateUpload({
    required String ownerAccountId,
    required String mime,
    required int size,
    required String kind,
    String? conversationId,
  }) async {
    try {
      validateId(ownerAccountId, kind: 'account');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'invalid owner id');
    }
    final uploadKind = _uploadKind(kind);
    final trimmedMime = mime.trim();
    if (uploadKind == null ||
        !_kinds.contains(kind) ||
        trimmedMime.isEmpty ||
        trimmedMime.length > 255 ||
        size < 0 ||
        size > _maxDeclaredBytes) {
      return err(FailureCode.invalidArgument, 'invalid upload request');
    }
    if (conversationId != null) {
      try {
        validateId(conversationId, kind: 'conversation');
      } on FormatException {
        return err(FailureCode.invalidArgument, 'invalid conversation id');
      }
    }

    final ledger = quota;
    if (ledger != null) {
      // R3/A4: reserve inside the same SQLite write transaction as the upload
      // row so concurrent initiations serialize on effectiveUsed and cannot
      // oversell the quota. Keep the disk probe outside the DB lock.
      final disk = await ledger.diskSpace();
      return _database.transaction((tx) async {
        final pending = await tx.query(
          "SELECT COUNT(*) AS c FROM attachment_uploads "
          "WHERE owner_account_id = ? AND status = 'pending'",
          [ownerAccountId],
        );
        if ((pending.single['c'] as int) >= _maxPendingUploadsPerAccount) {
          return err(FailureCode.rateLimited, 'too many pending uploads');
        }
        final id = validateId(_newId(), kind: 'upload');
        final decision = await ledger.reserveInTransaction(
          tx,
          ownerAccountId: ownerAccountId,
          uploadId: id,
          kind: uploadKind,
          declaredBytes: size,
          disk: disk,
          at: clock.now(),
        );
        if (decision.isErr) return Err(decision.failureOrNull!);
        await tx.execute(
          'INSERT INTO attachment_uploads('
          'id, owner_account_id, conversation_id, kind, mime, declared_size, '
          'received_bytes, next_chunk, status, created_at'
          ') VALUES (?, ?, ?, ?, ?, ?, 0, 0, ?, ?)',
          [
            id,
            ownerAccountId,
            conversationId,
            kind,
            trimmedMime,
            size,
            'pending',
            clock.now().toUtc().toIso8601String(),
          ],
        );
        final advertised = decision.value.chunkSizeBytes < _transportChunkBytes
            ? decision.value.chunkSizeBytes
            : _transportChunkBytes;
        return Ok(<String, Object?>{
          'uploadId': id,
          'chunkSize': advertised,
          'countedBytes': decision.value.countedBytes,
          'quotaWarning': decision.value.quotaWarning,
          'diskWarning': decision.value.diskWarning,
        });
      });
    }

    // Legacy/isolated path (no ledger wired): aggregate evaluation only.
    final usedRows = await _database.query(
      "SELECT COALESCE(SUM(size), 0) AS total FROM attachments "
      "WHERE owner_account_id = ? AND kind IN ('video','voice','file')",
      [ownerAccountId],
    );
    final usedBytes = (usedRows.single['total'] as int?) ?? 0;
    final disk = await _probeDisk();
    final decision = QuotaPolicy.evaluate(
      usedBytes: usedBytes,
      quotaBytes: _quotaBytes,
      kind: uploadKind,
      uploadBytes: size,
      diskFreeBytes: disk.freeBytes,
      diskTotalBytes: disk.totalBytes,
    );
    if (decision.isErr) return Err(decision.failureOrNull!);

    // Reserve the slot atomically across requests and service instances. Keep
    // the disk probe outside this transaction so it does not hold the DB lock.
    return _database.transaction((tx) async {
      final pending = await tx.query(
        "SELECT COUNT(*) AS c FROM attachment_uploads "
        "WHERE owner_account_id = ? AND status = 'pending'",
        [ownerAccountId],
      );
      if ((pending.single['c'] as int) >= _maxPendingUploadsPerAccount) {
        return err(FailureCode.rateLimited, 'too many pending uploads');
      }

      final id = validateId(_newId(), kind: 'upload');
      await tx.execute(
        'INSERT INTO attachment_uploads('
        'id, owner_account_id, conversation_id, kind, mime, declared_size, '
        'received_bytes, next_chunk, status, created_at'
        ') VALUES (?, ?, ?, ?, ?, ?, 0, 0, ?, ?)',
        [
          id,
          ownerAccountId,
          conversationId,
          kind,
          trimmedMime,
          size,
          'pending',
          clock.now().toUtc().toIso8601String(),
        ],
      );
      final advertised = decision.value.chunkSizeBytes < _transportChunkBytes
          ? decision.value.chunkSizeBytes
          : _transportChunkBytes;
      return Ok(<String, Object?>{
        'uploadId': id,
        'chunkSize': advertised,
        'countedBytes': decision.value.countedBytes,
        'quotaWarning': decision.value.quotaWarning,
        'diskWarning': decision.value.diskWarning,
      });
    });
  }

  /// 上传一个分片。index 必须等于 next_chunk；重发 next_chunk-1 且大小一致为
  /// 幂等 no-op。
  Future<Result<Map<String, Object?>>> uploadChunk({
    required String ownerAccountId,
    required String uploadId,
    required int index,
    required List<int> bytes,
  }) async {
    try {
      validateId(ownerAccountId, kind: 'account');
      validateId(uploadId, kind: 'upload');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'invalid id');
    }
    if (index < 0) {
      return err(FailureCode.invalidArgument, 'invalid chunk index');
    }
    return _serializeUpload(
      ownerAccountId,
      uploadId,
      () => _uploadChunk(ownerAccountId, uploadId, index, bytes),
    );
  }

  Future<Result<Map<String, Object?>>> _uploadChunk(
    String ownerAccountId,
    String uploadId,
    int index,
    List<int> bytes,
  ) async {
    final rows = await _database.query(
      'SELECT * FROM attachment_uploads WHERE id = ? AND owner_account_id = ?',
      [uploadId, ownerAccountId],
    );
    if (rows.isEmpty) return err(FailureCode.notFound, 'upload not found');
    final row = rows.single;
    if (row['status'] != 'pending') {
      return err(FailureCode.conflict, 'upload is not pending');
    }
    final declared = row['declared_size'] as int;
    final received = row['received_bytes'] as int;
    final nextChunk = row['next_chunk'] as int;
    final part = File('${_ownerDir(ownerAccountId)}/$uploadId.part');

    // 幂等重发：允许重发上一条已接收的分片（大小一致时）。
    if (index == nextChunk - 1 && nextChunk > 0) {
      final existing = await _database.query(
        'SELECT size FROM attachment_upload_chunks '
        'WHERE upload_id = ? AND chunk_index = ?',
        [uploadId, index],
      );
      if (existing.isNotEmpty &&
          (existing.single['size'] as int) == bytes.length) {
        final failure = await _preparePart(part, received, verifyOnly: true);
        if (failure != null) return Err(failure);
        return Ok(<String, Object?>{
          'received': received,
          'nextChunk': nextChunk,
        });
      }
      return err(FailureCode.invalidArgument, 'duplicate chunk size mismatch');
    }
    if (index != nextChunk) {
      return err(FailureCode.invalidArgument, 'unexpected chunk index');
    }
    if (received + bytes.length > declared) {
      return err(FailureCode.invalidArgument, 'chunk exceeds declared size');
    }

    final failure = await _preparePart(part, received, bytes: bytes);
    if (failure != null) return Err(failure);

    final newReceived = received + bytes.length;
    final newNext = index + 1;
    await _database.transaction((tx) async {
      await tx.execute(
        'INSERT OR REPLACE INTO attachment_upload_chunks('
        'upload_id, chunk_index, size) VALUES (?, ?, ?)',
        [uploadId, index, bytes.length],
      );
      await tx.execute(
        'UPDATE attachment_uploads SET received_bytes = ?, next_chunk = ? '
        'WHERE id = ?',
        [newReceived, newNext, uploadId],
      );
    });
    return Ok(<String, Object?>{'received': newReceived, 'nextChunk': newNext});
  }

  /// 完成上传：校验声明大小与（可选）期望 sha256，抽取正文并加密落库。
  Future<Result<Map<String, Object?>>> completeUpload({
    required String ownerAccountId,
    required String uploadId,
    String? expectedSha256,
  }) async {
    try {
      validateId(ownerAccountId, kind: 'account');
      validateId(uploadId, kind: 'upload');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'invalid id');
    }
    return _serializeUpload(
      ownerAccountId,
      uploadId,
      () => _completeUpload(ownerAccountId, uploadId, expectedSha256),
    );
  }

  Future<Result<Map<String, Object?>>> _completeUpload(
    String ownerAccountId,
    String uploadId,
    String? expectedSha256,
  ) async {
    final rows = await _database.query(
      'SELECT * FROM attachment_uploads WHERE id = ? AND owner_account_id = ?',
      [uploadId, ownerAccountId],
    );
    if (rows.isEmpty) return err(FailureCode.notFound, 'upload not found');
    final row = rows.single;
    final status = row['status'] as String;
    if (status == 'completed') {
      // R3/A4: completion is idempotent — replay returns the same receipt
      // without re-inserting the attachment or double-settling quota.
      final completedId = row['completed_attachment_id'] as String?;
      final completedSha = row['completed_sha256'] as String?;
      final completedExtraction =
          row['completed_extraction_status'] as String?;
      if (completedId == null || completedSha == null) {
        return err(FailureCode.conflict, 'upload is not pending');
      }
      if (expectedSha256 != null && expectedSha256 != completedSha) {
        return err(FailureCode.invalidArgument, 'sha256 mismatch');
      }
      return Ok(<String, Object?>{
        'id': completedId,
        'size': row['declared_size'] as int,
        'sha256': completedSha,
        'extractionStatus': completedExtraction ?? 'unsupported',
      });
    }
    if (status != 'pending') {
      return err(FailureCode.conflict, 'upload is not pending');
    }
    final declared = row['declared_size'] as int;
    final received = row['received_bytes'] as int;
    if (received != declared) {
      return err(FailureCode.invalidArgument, 'declared size mismatch');
    }

    final part = File('${_ownerDir(ownerAccountId)}/$uploadId.part');
    final failure = await _preparePart(part, received);
    if (failure != null) return Err(failure);
    // Stream-hash the blob instead of loading it fully into memory.
    final digest = (await sha256.bind(part.openRead()).single).toString();
    if (expectedSha256 != null && expectedSha256 != digest) {
      return err(FailureCode.invalidArgument, 'sha256 mismatch');
    }

    final attachmentId = validateId(_newId(), kind: 'attachment');
    final finalFile = File('${_ownerDir(ownerAccountId)}/$attachmentId');
    await part.rename(finalFile.path);

    // From here on the bytes are the final blob, not a re-appendable part. Any
    // failure (extraction, sealing, or the metadata transaction) must remove it:
    // a blob with no attachments row would be an unreachable orphan that only a
    // departure purge could reclaim.
    try {
      // Only small blobs are read back for text extraction; large binaries are
      // not parsed (marked unsupported) to bound memory use.
      final ExtractResult extracted;
      if (declared <= _maxExtractInputBytes) {
        extracted = AttachmentTextExtractor.extract(
          mime: row['mime'] as String,
          bytes: await finalFile.readAsBytes(),
        );
      } else {
        extracted = const ExtractResult(ExtractStatus.unsupported);
      }
      String? sealedText;
      if (extracted.status == ExtractStatus.extracted &&
          extracted.text != null) {
        sealedText = _cipher.encrypt(
          extracted.text!,
          aad: 'attachments:text:$attachmentId',
        );
      }
      final extractionStatus = extracted.status.name;

      await _database.transaction((tx) async {
        final ledger = quota;
        if (ledger != null) {
          final reservation = await ledger.reservationStatus(
            tx,
            ownerAccountId: ownerAccountId,
            uploadId: uploadId,
          );
          if (reservation != 'reserved') {
            throw const _UploadReservationInactive();
          }
        }
        await tx.execute(
          'INSERT INTO attachments('
          'id, owner_account_id, conversation_id, kind, mime, size, sha256, '
          'rel_path, width, height, duration_ms, extracted_text, '
          'extraction_status, created_at'
          ') VALUES (?, ?, ?, ?, ?, ?, ?, ?, NULL, NULL, NULL, ?, ?, ?)',
          [
            attachmentId,
            ownerAccountId,
            row['conversation_id'],
            row['kind'],
            row['mime'],
            declared,
            digest,
            '$ownerAccountId/$attachmentId',
            sealedText,
            extractionStatus,
            clock.now().toUtc().toIso8601String(),
          ],
        );
        await tx.execute(
          "UPDATE attachment_uploads SET status = 'completed', "
          'completed_attachment_id = ?, completed_sha256 = ?, '
          'completed_extraction_status = ?, completed_at = ? WHERE id = ?',
          [
            attachmentId,
            digest,
            extractionStatus,
            clock.now().toUtc().toIso8601String(),
            uploadId,
          ],
        );
        if (ledger != null) {
          final settled = await ledger.settleInTransaction(
            tx,
            ownerAccountId: ownerAccountId,
            uploadId: uploadId,
            attachmentId: attachmentId,
            at: clock.now(),
          );
          if (settled.isErr) throw const _UploadReservationInactive();
        }
      });
      return Ok(<String, Object?>{
        'id': attachmentId,
        'size': declared,
        'sha256': digest,
        'extractionStatus': extractionStatus,
      });
    } on _UploadReservationInactive {
      // Reservation expired/aborted while the part was being hashed: the tx
      // rolled back, so remove the unpublished blob and fail closed.
      try {
        if (await finalFile.exists()) await finalFile.delete();
      } catch (_) {}
      return err(FailureCode.conflict, 'upload reservation expired');
    } catch (_) {
      try {
        if (await finalFile.exists()) await finalFile.delete();
      } catch (_) {
        // The original failure remains authoritative; the caller still fails
        // closed and a departure purge bounds any surviving orphan.
      }
      rethrow;
    }
  }

  /// Stages an independently owned `file` attachment for an authorized
  /// delivery (R3/G4b official write-back artifacts).
  ///
  /// Bytes are bounded to [officialWritebackMaxArtifactBytes], written to the
  /// target account's media directory and text-extracted before any metadata
  /// exists. The caller inserts the row with [DeliveredAttachment.insertInTransaction]
  /// inside its transaction; nothing here creates a content reference or
  /// message. A failed stage deletes its own partial blob.
  Future<Result<DeliveredAttachment>> stageDeliveredBytes({
    required String ownerAccountId,
    required String conversationId,
    required String mime,
    required List<int> bytes,
  }) async {
    final trimmedMime = mime.trim();
    try {
      validateId(ownerAccountId, kind: 'account');
      validateId(conversationId, kind: 'conversation');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'invalid delivery identity');
    }
    if (trimmedMime.isEmpty || trimmedMime.length > 255) {
      return err(FailureCode.invalidArgument, 'invalid delivery mime');
    }
    if (bytes.isEmpty || bytes.length > officialWritebackMaxArtifactBytes) {
      return err(FailureCode.invalidArgument, 'invalid delivery size');
    }
    final String attachmentId;
    try {
      attachmentId = validateId(_newId(), kind: 'attachment');
    } on FormatException {
      return err(FailureCode.internal, 'invalid delivery attachment id');
    }
    final digest = sha256.convert(bytes).toString();
    final relPath = '$ownerAccountId/$attachmentId';
    final file = File('$_mediaDir/$relPath');
    try {
      await file.parent.create(recursive: true);
      await file.writeAsBytes(bytes, flush: true);
      if (await file.length() != bytes.length) {
        throw StateError('delivery size mismatch');
      }
      final extracted = AttachmentTextExtractor.extract(
        mime: trimmedMime,
        bytes: bytes,
      );
      String? sealedText;
      if (extracted.status == ExtractStatus.extracted &&
          extracted.text != null) {
        sealedText = _cipher.encrypt(
          extracted.text!,
          aad: 'attachments:text:$attachmentId',
        );
      }
      return Ok(
        DeliveredAttachment(
          attachmentId: attachmentId,
          ownerAccountId: ownerAccountId,
          conversationId: conversationId,
          mime: trimmedMime,
          size: bytes.length,
          sha256: digest,
          relPath: relPath,
          extractionStatus: extracted.status.name,
          sealedText: sealedText,
          createdAt: clock.now().toUtc().toIso8601String(),
          absolutePath: file.path,
        ),
      );
    } catch (_) {
      try {
        if (await file.exists()) await file.delete();
      } catch (_) {
        // The original failure remains authoritative; no metadata row exists.
      }
      return err(FailureCode.internal, 'delivery staging failed');
    }
  }

  /// Copies one owner/source attachment into an independently owned delivery
  /// copy for [targetOwnerAccountId] (normally the AI sender) in
  /// [conversationId].
  ///
  /// The source must be a completed attachment belonging to
  /// [sourceOwnerAccountId] and bound to [conversationId]; a missing or foreign
  /// source is a uniform notFound, never a cross-account/cross-conversation
  /// copy. The copy is re-verified against the source row's size and SHA-256
  /// before it is staged. The returned copy always has kind `file`.
  Future<Result<DeliveredAttachment>> stageDeliveredCopy({
    required String sourceOwnerAccountId,
    required String sourceAttachmentId,
    required String targetOwnerAccountId,
    required String conversationId,
  }) async {
    try {
      validateId(sourceOwnerAccountId, kind: 'account');
      validateId(sourceAttachmentId, kind: 'attachment');
      validateId(targetOwnerAccountId, kind: 'account');
      validateId(conversationId, kind: 'conversation');
    } on FormatException {
      return err(FailureCode.notFound, 'attachment not found');
    }
    final rows = await _database.query(
      'SELECT owner_account_id, conversation_id, mime, size, sha256, rel_path '
      'FROM attachments WHERE id = ?',
      [sourceAttachmentId],
    );
    if (rows.isEmpty) return err(FailureCode.notFound, 'attachment not found');
    final row = rows.single;
    final mime = row['mime'];
    final declared = row['size'];
    final digest = row['sha256'];
    final relPath = row['rel_path'];
    if (row['owner_account_id'] != sourceOwnerAccountId ||
        row['conversation_id'] != conversationId ||
        mime is! String ||
        mime.trim().isEmpty ||
        mime.length > 255 ||
        digest is! String ||
        relPath is! String ||
        declared is! int) {
      return err(FailureCode.notFound, 'attachment not found');
    }
    if (declared < 1 || declared > officialWritebackMaxArtifactBytes) {
      return err(FailureCode.invalidArgument, 'invalid delivery size');
    }
    final bytes = await _readBoundedBlob(
      File('$_mediaDir/$relPath'),
      declared,
    );
    if (bytes == null || sha256.convert(bytes).toString() != digest) {
      return err(FailureCode.notFound, 'attachment not found');
    }
    return stageDeliveredBytes(
      ownerAccountId: targetOwnerAccountId,
      conversationId: conversationId,
      mime: mime,
      bytes: bytes,
    );
  }

  /// Absolute ceiling for [stageDeliveredLibraryCopy] (D1 document output).
  /// G4b's inline/copy artifact methods keep their separate 512 KiB ceiling.
  static const int maxLibraryDeliveryBytes = 16 * 1024 * 1024;

  /// Streams one owner-library `file` attachment into an independently owned
  /// delivery copy for [targetOwnerAccountId] bound to [conversationId].
  ///
  /// R3/D2 authorized document delivery: unlike [stageDeliveredCopy] (G4b's
  /// 512 KiB in-memory artifact copy) this copies chunk-wise up to [maxBytes]
  /// (D1 documents are bounded at 16 MiB), re-verifying the declared size and
  /// SHA-256 against the source row and the copied length. The source must be
  /// an owner-library attachment: owned by [sourceOwnerAccountId], kind
  /// `file` and NOT bound to any conversation. Nothing here creates a
  /// reference or a message; the caller inserts the row with
  /// [DeliveredAttachment.insertInTransaction] inside its transaction and
  /// [DeliveredAttachment.discard]s it on failure.
  Future<Result<DeliveredAttachment>> stageDeliveredLibraryCopy({
    required String sourceOwnerAccountId,
    required String sourceAttachmentId,
    required String targetOwnerAccountId,
    required String conversationId,
    int maxBytes = maxLibraryDeliveryBytes,
  }) async {
    try {
      validateId(sourceOwnerAccountId, kind: 'account');
      validateId(sourceAttachmentId, kind: 'attachment');
      validateId(targetOwnerAccountId, kind: 'account');
      validateId(conversationId, kind: 'conversation');
    } on FormatException {
      return err(FailureCode.notFound, 'attachment not found');
    }
    if (maxBytes < 1 || maxBytes > _maxDeclaredBytes) {
      return err(FailureCode.invalidArgument, 'invalid delivery size');
    }
    final rows = await _database.query(
      'SELECT owner_account_id, conversation_id, kind, mime, size, sha256, '
      'rel_path FROM attachments WHERE id = ?',
      [sourceAttachmentId],
    );
    if (rows.isEmpty) return err(FailureCode.notFound, 'attachment not found');
    final row = rows.single;
    final mime = row['mime'];
    final declared = row['size'];
    final digest = row['sha256'];
    final relPath = row['rel_path'];
    if (row['owner_account_id'] != sourceOwnerAccountId ||
        row['conversation_id'] != null ||
        row['kind'] != 'file' ||
        mime is! String ||
        mime.trim().isEmpty ||
        mime.length > 255 ||
        digest is! String ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(digest) ||
        relPath is! String ||
        relPath != '$sourceOwnerAccountId/$sourceAttachmentId' ||
        declared is! int ||
        declared < 1 ||
        declared > maxBytes) {
      return err(FailureCode.notFound, 'attachment not found');
    }
    final source = File('$_mediaDir/$relPath');
    try {
      if (!await source.exists() || await source.length() != declared) {
        return err(FailureCode.notFound, 'attachment not found');
      }
    } on FileSystemException {
      return err(FailureCode.notFound, 'attachment not found');
    }
    final String attachmentId;
    try {
      attachmentId = validateId(_newId(), kind: 'attachment');
    } on FormatException {
      return err(FailureCode.internal, 'invalid delivery attachment id');
    }
    final relPathOut = '$targetOwnerAccountId/$attachmentId';
    final target = File('$_mediaDir/$relPathOut');
    RandomAccessFile? input;
    RandomAccessFile? output;
    try {
      await target.parent.create(recursive: true);
      input = await source.open();
      output = await target.open(mode: FileMode.write);
      final collector = _DigestCollector();
      final hasher = sha256.startChunkedConversion(collector);
      var total = 0;
      while (true) {
        final chunk = await input.read(512 * 1024);
        if (chunk.isEmpty) break;
        total += chunk.length;
        if (total > declared || total > maxBytes) {
          throw StateError('delivery size mismatch');
        }
        hasher.add(chunk);
        await output.writeFrom(chunk);
      }
      await output.flush();
      hasher.close();
      if (total != declared || await target.length() != declared) {
        throw StateError('delivery size mismatch');
      }
      if (collector.value.toString() != digest) {
        throw StateError('delivery digest mismatch');
      }
      final ExtractResult extracted;
      if (declared <= _maxExtractInputBytes) {
        extracted = AttachmentTextExtractor.extract(
          mime: mime.trim(),
          bytes: await target.readAsBytes(),
        );
      } else {
        extracted = const ExtractResult(ExtractStatus.unsupported);
      }
      String? sealedText;
      if (extracted.status == ExtractStatus.extracted &&
          extracted.text != null) {
        sealedText = _cipher.encrypt(
          extracted.text!,
          aad: 'attachments:text:$attachmentId',
        );
      }
      return Ok(
        DeliveredAttachment(
          attachmentId: attachmentId,
          ownerAccountId: targetOwnerAccountId,
          conversationId: conversationId,
          mime: mime.trim(),
          size: declared,
          sha256: digest,
          relPath: relPathOut,
          extractionStatus: extracted.status.name,
          sealedText: sealedText,
          createdAt: clock.now().toUtc().toIso8601String(),
          absolutePath: target.path,
        ),
      );
    } catch (_) {
      try {
        if (await target.exists()) await target.delete();
      } catch (_) {
        // The original failure remains authoritative; no metadata row exists.
      }
      return err(FailureCode.internal, 'delivery staging failed');
    } finally {
      try {
        await input?.close();
      } catch (_) {}
      try {
        await output?.close();
      } catch (_) {}
    }
  }

  /// 中止一次尚未完成的 pending 上传（仅 owner）。
  ///
  /// 标记为 aborted、删除分片账本与 `.part`。不存在或非本人一律 notFound；
  /// 已 aborted 幂等成功；completed 等其它状态返回 conflict。与分片/完成共用
  /// 每上传串行队列，避免中止与并发分片/完成交错。
  Future<Result<void>> abortUpload({
    required String ownerAccountId,
    required String uploadId,
  }) async {
    try {
      validateId(ownerAccountId, kind: 'account');
      validateId(uploadId, kind: 'upload');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'invalid id');
    }
    return _serializeUpload(
      ownerAccountId,
      uploadId,
      () => _abortUpload(ownerAccountId, uploadId),
    );
  }

  Future<Result<void>> _abortUpload(
    String ownerAccountId,
    String uploadId,
  ) async {
    final rows = await _database.query(
      'SELECT status FROM attachment_uploads '
      'WHERE id = ? AND owner_account_id = ?',
      [uploadId, ownerAccountId],
    );
    if (rows.isEmpty) return err(FailureCode.notFound, 'upload not found');
    final status = rows.single['status'] as String;
    if (status == 'aborted') {
      await _database.transaction((tx) async {
        await quota?.releaseInTransaction(
          tx,
          ownerAccountId: ownerAccountId,
          uploadId: uploadId,
          at: clock.now(),
        );
      });
      await _deletePartFile(ownerAccountId, uploadId);
      return const Ok<void>(null);
    }
    if (status != 'pending') {
      return err(FailureCode.conflict, 'upload is not pending');
    }
    await _database.transaction((tx) async {
      await tx.execute(
        'DELETE FROM attachment_upload_chunks WHERE upload_id = ?',
        [uploadId],
      );
      await tx.execute(
        "UPDATE attachment_uploads SET status = 'aborted' WHERE id = ?",
        [uploadId],
      );
      await quota?.releaseInTransaction(
        tx,
        ownerAccountId: ownerAccountId,
        uploadId: uploadId,
        at: clock.now(),
      );
    });
    await _deletePartFile(ownerAccountId, uploadId);
    return const Ok<void>(null);
  }

  Future<void> _deletePartFile(String ownerAccountId, String uploadId) async {
    try {
      final part = File('${_ownerDir(ownerAccountId)}/$uploadId.part');
      if (await part.exists()) await part.delete();
    } catch (_) {
      // 状态已持久化；孤立 .part 由后续清理负责，中止接口保持成功。
    }
  }

  /// 读取附件元数据；owner 或可读该会话的成员可见。
  ///
  /// 解密正文只对 owner 且 [includeExtractedText] 为真时返回；其他可见成员
  /// 只拿到元数据。其余字段与 notFound 语义保持不变。
  Future<Result<Map<String, Object?>>> getAttachment({
    required String accountId,
    required String attachmentId,
    Future<bool> Function(String, String)? canReadConversation,
    bool includeExtractedText = false,
    ResolvedContentRef? resolved,
  }) async {
    try {
      validateId(accountId, kind: 'account');
      validateId(attachmentId, kind: 'attachment');
    } on FormatException {
      return err(FailureCode.notFound, 'attachment not found');
    }
    final Map<String, Object?> row;
    if (resolved != null) {
      // R3/A1: the caller already proved visibility through the unified
      // reference decision; read the same live row the decision resolved.
      final rows = await _database.query(
        'SELECT * FROM attachments WHERE id = ?',
        [attachmentId],
      );
      if (rows.isEmpty) return err(FailureCode.notFound, 'attachment not found');
      row = rows.single;
    } else {
      final rows = await _database.query(
        'SELECT * FROM attachments WHERE id = ?',
        [attachmentId],
      );
      if (rows.isEmpty) return err(FailureCode.notFound, 'attachment not found');
      row = rows.single;
      final isOwner = row['owner_account_id'] == accountId;
      var allowed = isOwner;
      if (!allowed) {
        final conversationId = row['conversation_id'] as String?;
        if (conversationId != null && canReadConversation != null) {
          allowed = await canReadConversation(accountId, conversationId);
        }
      }
      if (!allowed) return err(FailureCode.notFound, 'attachment not found');
    }
    final isOwner = row['owner_account_id'] == accountId;

    final metadata = <String, Object?>{
      'id': row['id'],
      'ownerAccountId': row['owner_account_id'],
      'conversationId': row['conversation_id'],
      'kind': row['kind'],
      'mime': row['mime'],
      'size': row['size'],
      'sha256': row['sha256'],
      'width': row['width'],
      'height': row['height'],
      'durationMs': row['duration_ms'],
      'extractionStatus': row['extraction_status'],
      'createdAt': row['created_at'],
    };
    if (includeExtractedText &&
        isOwner &&
        row['extraction_status'] == 'extracted' &&
        row['extracted_text'] != null) {
      final decoded = _cipher.decrypt(
        row['extracted_text'] as String,
        aad: 'attachments:text:$attachmentId',
      );
      if (decoded.isErr) {
        return err(
          FailureCode.internal,
          'stored attachment text cannot be decoded',
        );
      }
      metadata['extractedText'] = decoded.value;
    }
    return Ok(metadata);
  }

  /// Copies one owner image into the AI sender's conversation library.
  ///
  /// AC-12 keeps the original generated asset in the owner attachment library;
  /// the canonical message references an independent, AI-owned copy so existing
  /// message-byte authorization and attachment deletion semantics stay intact.
  /// The source must be a completed raster image owned by [ownerAccountId], be
  /// at most 8 MiB, and still match its recorded SHA-256. Any failure cleans up
  /// the pending upload; a completed copy is returned as the normal upload
  /// metadata, or deleted with [deleteAttachment] by the caller if the message
  /// append loses its final authorization race.
  Future<Result<Map<String, Object?>>> copyImageToConversation({
    required String ownerAccountId,
    required String sourceAttachmentId,
    required String recipientAccountId,
    required String conversationId,
  }) => _copyImageTo(
    ownerAccountId: ownerAccountId,
    sourceAttachmentId: sourceAttachmentId,
    recipientAccountId: recipientAccountId,
    conversationId: conversationId,
  );

  /// Copies one owner image into [recipientAccountId]'s library without a
  /// conversation. Approved generated moments use this so the AI author owns a
  /// readable copy while the original remains in the owner library.
  Future<Result<Map<String, Object?>>> copyImageToAccount({
    required String ownerAccountId,
    required String sourceAttachmentId,
    required String recipientAccountId,
  }) => _copyImageTo(
    ownerAccountId: ownerAccountId,
    sourceAttachmentId: sourceAttachmentId,
    recipientAccountId: recipientAccountId,
  );

  Future<Result<Map<String, Object?>>> _copyImageTo({
    required String ownerAccountId,
    required String sourceAttachmentId,
    required String recipientAccountId,
    String? conversationId,
  }) async {
    try {
      validateId(ownerAccountId, kind: 'account');
      validateId(sourceAttachmentId, kind: 'attachment');
      validateId(recipientAccountId, kind: 'account');
      if (conversationId != null) {
        validateId(conversationId, kind: 'conversation');
      }
    } on FormatException {
      return err(FailureCode.notFound, 'attachment not found');
    }
    final rows = await _database.query(
      'SELECT owner_account_id,kind,mime,size,sha256,rel_path '
      'FROM attachments WHERE id=? AND owner_account_id=?',
      [sourceAttachmentId, ownerAccountId],
    );
    if (rows.isEmpty) return err(FailureCode.notFound, 'attachment not found');
    final row = rows.single;
    final mime = row['mime'];
    final declared = row['size'];
    final digest = row['sha256'];
    final relPath = row['rel_path'];
    if (row['kind'] != 'image' ||
        mime is! String ||
        !_imageMimeTypes.contains(mime) ||
        declared is! int ||
        declared < 1 ||
        declared > _maxPreviewBytes ||
        digest is! String ||
        relPath is! String) {
      return err(FailureCode.notFound, 'attachment not found');
    }
    final bytes = await _readBoundedBlob(File('$_mediaDir/$relPath'), declared);
    if (bytes == null || sha256.convert(bytes).toString() != digest) {
      return err(FailureCode.notFound, 'attachment not found');
    }

    String? uploadId;
    var completed = false;
    try {
      final initiated = await initiateUpload(
        ownerAccountId: recipientAccountId,
        mime: mime,
        size: declared,
        kind: 'image',
        conversationId: conversationId,
      );
      if (initiated.isErr) return Err(initiated.failureOrNull!);
      uploadId = initiated.value['uploadId']! as String;
      final chunk = await uploadChunk(
        ownerAccountId: recipientAccountId,
        uploadId: uploadId,
        index: 0,
        bytes: bytes,
      );
      if (chunk.isErr) {
        await abortUpload(
          ownerAccountId: recipientAccountId,
          uploadId: uploadId,
        );
        return Err(chunk.failureOrNull!);
      }
      final result = await completeUpload(
        ownerAccountId: recipientAccountId,
        uploadId: uploadId,
        expectedSha256: digest,
      );
      if (result.isErr) {
        await abortUpload(
          ownerAccountId: recipientAccountId,
          uploadId: uploadId,
        );
        return Err(result.failureOrNull!);
      }
      completed = true;
      return result;
    } catch (_) {
      if (!completed && uploadId != null) {
        try {
          await abortUpload(
            ownerAccountId: recipientAccountId,
            uploadId: uploadId,
          );
        } catch (_) {}
      }
      return err(FailureCode.internal, 'Generated image copy failed');
    }
  }

  /// 读取一条消息所引用的图片字节（消息作用域、有界）。
  ///
  /// 只接受光栅图片 MIME、声明大小不超过 [maxBytes] 且与 blob 实际长度一致，
  /// 且附件的会话与 owner 必须与消息一致。任何不满足一律 notFound，绝不返回
  /// 路径或抽取正文。
  Future<Result<AttachmentImageContent>> readImageContent({
    required String attachmentId,
    required String conversationId,
    required String senderId,
    int maxBytes = _maxImagePreviewBytes,
  }) async {
    final result = await _readMessageContent(
      attachmentId: attachmentId,
      conversationId: conversationId,
      senderId: senderId,
      maxBytes: maxBytes,
      voice: false,
    );
    return result.map(
      (content) => AttachmentImageContent(
        mime: content.mime,
        size: content.size,
        sha256: content.sha256,
        bytes: content.bytes,
      ),
    );
  }

  /// R3/A1 visible image consumer (AI image vision and similar): requires a
  /// visible reference for [viewerAccountId], then performs the same bounded,
  /// SHA-verified raster read as the message image route. `conversationId`,
  /// when supplied, must match the resolved attachment's conversation.
  Future<Result<AttachmentImageContent>> readVisibleImageContent({
    required String viewerAccountId,
    required String attachmentId,
    String? conversationId,
    int maxBytes = _maxImagePreviewBytes,
  }) async {
    final refs = references;
    if (refs == null) {
      return err(FailureCode.notFound, 'attachment not found');
    }
    if (maxBytes < 1 || maxBytes > _maxImagePreviewBytes) {
      return err(FailureCode.invalidArgument, 'invalid image byte limit');
    }
    final visible = await refs.resolveAttachment(
      principal: viewerAccountId,
      attachmentId: attachmentId,
      purpose: 'ai',
    );
    if (visible.isErr) return err(FailureCode.notFound, 'attachment not found');
    final attachment = visible.value.attachment;
    if (conversationId != null && attachment['conversation_id'] != conversationId) {
      return err(FailureCode.notFound, 'attachment not found');
    }
    final mime = attachment['mime'];
    final declared = attachment['size'];
    final digest = attachment['sha256'];
    final relPath = attachment['rel_path'];
    if (attachment['kind'] != 'image' ||
        mime is! String ||
        !_imageMimeTypes.contains(mime) ||
        declared is! int ||
        declared < 1 ||
        declared > maxBytes ||
        digest is! String ||
        relPath is! String) {
      return err(FailureCode.notFound, 'attachment not found');
    }
    final bytes = await _readBoundedBlob(File('$_mediaDir/$relPath'), declared);
    if (bytes == null || sha256.convert(bytes).toString() != digest) {
      return err(FailureCode.notFound, 'attachment not found');
    }
    return Ok(
      AttachmentImageContent(
        mime: mime,
        size: declared,
        sha256: digest,
        bytes: bytes,
      ),
    );
  }

  /// 读取一个账号自己名下的一张光栅图片字节（AC-12 生图原图/朋友圈配图）。
  ///
  /// 只按 owner 授权：附件必须属于 [ownerAccountId]、kind=image、MIME 在允许
  /// 集合内、声明大小有界、SHA-256 与 blob 一致。任何不满足一律 notFound，
  /// 不返回路径、抽取正文或会话归属。When the unified reference service is
  /// wired, the attachment must additionally be visible to the owner through at
  /// least one active reference (unsent/pending uploads are not readable).
  Future<Result<AttachmentImageContent>> readOwnImageContent({
    required String ownerAccountId,
    required String attachmentId,
    int maxBytes = _maxImagePreviewBytes,
  }) async {
    final refs = references;
    if (refs != null) {
      final visible = await refs.resolveAttachment(
        principal: ownerAccountId,
        attachmentId: attachmentId,
        purpose: 'owner',
      );
      if (visible.isErr) {
        return err(FailureCode.notFound, 'attachment not found');
      }
    }
    try {
      validateId(ownerAccountId, kind: 'account');
      validateId(attachmentId, kind: 'attachment');
    } on FormatException {
      return err(FailureCode.notFound, 'attachment not found');
    }
    if (maxBytes < 1 || maxBytes > _maxImagePreviewBytes) {
      return err(FailureCode.invalidArgument, 'invalid image byte limit');
    }
    final rows = await _database.query(
      'SELECT owner_account_id, kind, mime, size, sha256, rel_path '
      'FROM attachments WHERE id=?',
      [attachmentId],
    );
    if (rows.isEmpty) return err(FailureCode.notFound, 'attachment not found');
    final row = rows.single;
    final mime = row['mime'];
    final declared = row['size'];
    final digest = row['sha256'];
    final relPath = row['rel_path'];
    if (row['owner_account_id'] != ownerAccountId ||
        row['kind'] != 'image' ||
        mime is! String ||
        !_imageMimeTypes.contains(mime) ||
        declared is! int ||
        declared < 1 ||
        declared > maxBytes ||
        digest is! String ||
        relPath is! String) {
      return err(FailureCode.notFound, 'attachment not found');
    }
    final bytes = await _readBoundedBlob(File('$_mediaDir/$relPath'), declared);
    if (bytes == null || sha256.convert(bytes).toString() != digest) {
      return err(FailureCode.notFound, 'attachment not found');
    }
    return Ok(
      AttachmentImageContent(
        mime: mime,
        size: declared,
        sha256: digest,
        bytes: bytes,
      ),
    );
  }

  /// A completed audio/mp4 voice attachment belonging to the message sender.
  /// Accepts bounded, non-fragmented containers with one sound track. Does not
  /// certify the codec, sample rate, channels, or that the media can play.
  Future<Result<AttachmentContent>> readVoiceContent({
    required String attachmentId,
    required String conversationId,
    required String senderId,
  }) => _readMessageContent(
    attachmentId: attachmentId,
    conversationId: conversationId,
    senderId: senderId,
    maxBytes: _maxPreviewBytes,
    voice: true,
  );

  Future<Result<AttachmentContent>> _readMessageContent({
    required String attachmentId,
    required String conversationId,
    required String senderId,
    required int maxBytes,
    required bool voice,
  }) async {
    try {
      validateId(attachmentId, kind: 'attachment');
      validateId(conversationId, kind: 'conversation');
      validateId(senderId, kind: 'account');
    } on FormatException {
      return err(FailureCode.notFound, 'attachment not found');
    }
    if (maxBytes < 1 || maxBytes > _maxDeclaredBytes) {
      return err(FailureCode.invalidArgument, 'invalid image byte limit');
    }
    final rows = await _database.query(
      'SELECT conversation_id, owner_account_id, kind, mime, size, sha256, rel_path '
      'FROM attachments WHERE id = ?',
      [attachmentId],
    );
    if (rows.isEmpty) return err(FailureCode.notFound, 'attachment not found');
    final row = rows.single;
    final mime = row['mime'];
    final declared = row['size'];
    final digest = row['sha256'];
    final path = row['rel_path'];
    if (row['conversation_id'] != conversationId ||
        row['owner_account_id'] != senderId ||
        mime is! String ||
        digest is! String ||
        path is! String ||
        declared is! int ||
        declared < 0 ||
        declared > maxBytes) {
      return err(FailureCode.notFound, 'attachment not found');
    }
    if (voice) {
      if (row['kind'] != 'voice' ||
          !_voiceMimeTypes.contains(mime) ||
          path != '$senderId/$attachmentId') {
        return err(FailureCode.notFound, 'attachment not found');
      }
    } else if (!_imageMimeTypes.contains(mime)) {
      return err(FailureCode.notFound, 'attachment not found');
    }
    final bytes = await _readBoundedBlob(File('$_mediaDir/$path'), declared);
    if (bytes == null ||
        (voice &&
            (!_isVoiceContainer(bytes, mime) ||
                sha256.convert(bytes).toString() != digest))) {
      return err(FailureCode.notFound, 'attachment not found');
    }
    return Ok(
      AttachmentContent(
        mime: mime,
        size: declared,
        sha256: digest,
        bytes: bytes,
      ),
    );
  }

  static Future<Uint8List?> _readBoundedBlob(File file, int size) async {
    try {
      if (!await file.exists()) return null;
      final handle = await file.open();
      try {
        if (await handle.length() != size) return null;
        // Read at most one extra byte to detect growth without an unbounded read.
        final bytes = await handle.read(size + 1);
        return bytes.length == size ? bytes : null;
      } finally {
        await handle.close();
      }
    } catch (_) {
      return null;
    }
  }

  /// 语音容器嗅探：MIME 决定容器，避免把任意字节声明成 WAV 后放行。
  static bool _isVoiceContainer(Uint8List bytes, String mime) =>
      mime == 'audio/wav'
      ? _isWavContainer(bytes)
      : _isVoiceMp4Container(bytes);

  /// RIFF/WAVE 头（16kHz 单声道 16-bit PCM 由客户端录制，服务端只做粗略
  /// 容器识别，不解码、不校验采样参数）。
  static bool _isWavContainer(Uint8List bytes) =>
      bytes.length >= 12 &&
      bytes[0] == 0x52 && // R
      bytes[1] == 0x49 && // I
      bytes[2] == 0x46 && // F
      bytes[3] == 0x46 && // F
      bytes[8] == 0x57 && // W
      bytes[9] == 0x41 && // A
      bytes[10] == 0x56 && // V
      bytes[11] == 0x45; // E

  static bool _isVoiceMp4Container(Uint8List bytes) {
    final view = ByteData.sublistView(bytes);
    const ftyp = 0x66747970, moov = 0x6d6f6f76, mdat = 0x6d646174;
    const trak = 0x7472616b, mdia = 0x6d646961, hdlr = 0x68646c72;
    const soun = 0x736f756e, moof = 0x6d6f6f66, mvex = 0x6d766578;

    // Walk only bounded box headers at known levels, not sample tables or
    // nested structures of arbitrary depth. Reject sizes that run to EOF.
    var boxesLeft = 1024;
    bool walk(
      int offset,
      int end,
      bool Function(int type, int payload, int boxEnd) visit,
    ) {
      while (offset < end) {
        if (--boxesLeft < 0 || end - offset < 8) return false;
        var size = view.getUint32(offset);
        var header = 8;
        if (size == 1) {
          if (end - offset < 16 || view.getUint32(offset + 8) != 0) {
            return false;
          }
          size = view.getUint32(offset + 12);
          header = 16;
        }
        if (size < header || size > end - offset) return false;
        final boxEnd = offset + size;
        if (!visit(view.getUint32(offset + 4), offset + header, boxEnd)) {
          return false;
        }
        offset = boxEnd;
      }
      return true;
    }

    bool soundTrack(int start, int end) {
      var sawMedia = false;
      return walk(start, end, (type, payload, boxEnd) {
            if (type != mdia) return true;
            if (sawMedia) return false;
            sawMedia = true;
            var sawHandler = false;
            return walk(payload, boxEnd, (type, payload, boxEnd) {
                  if (type != hdlr) return true;
                  if (sawHandler || boxEnd - payload < 24) return false;
                  sawHandler = true;
                  return view.getUint32(payload + 8) == soun;
                }) &&
                sawHandler;
          }) &&
          sawMedia;
    }

    var sawFileType = false, sawMovie = false, sawData = false;
    return walk(0, bytes.length, (type, payload, boxEnd) {
          if (!sawFileType) {
            if (type != ftyp ||
                boxEnd - payload < 8 ||
                (boxEnd - payload) % 4 != 0) {
              return false;
            }
            sawFileType = true;
          } else if (type == moov) {
            if (sawMovie) return false;
            sawMovie = true;
            var sawTrack = false;
            return walk(payload, boxEnd, (type, payload, boxEnd) {
                  if (type == mvex) return false;
                  if (type != trak) return true;
                  if (sawTrack) return false;
                  sawTrack = true;
                  return soundTrack(payload, boxEnd);
                }) &&
                sawTrack;
          } else if (type == mdat && boxEnd > payload) {
            sawData = true;
          } else if (type == ftyp || type == moof) {
            return false;
          }
          return true;
        }) &&
        sawFileType &&
        sawMovie &&
        sawData;
  }

  /// Reads a bounded owner text attachment for the in-process owner-file port.
  /// This is intentionally not a generic binary download surface. When the
  /// unified reference service is wired, an active reference visible to the
  /// owner (for example an agent artifact) is required first.
  Future<Result<AttachmentContent>> readOwnTextContent({
    required String ownerAccountId,
    required String attachmentId,
    int maxBytes = 256 * 1024,
  }) async {
    final refs = references;
    if (refs != null) {
      final visible = await refs.resolveAttachment(
        principal: ownerAccountId,
        attachmentId: attachmentId,
        purpose: 'owner',
      );
      if (visible.isErr) {
        return err(FailureCode.notFound, 'attachment not found');
      }
    }
    const allowedMimes = {
      'text/plain',
      'text/markdown',
      'text/csv',
      'text/html',
      'application/json',
      'application/xml',
      'application/rtf',
    };
    try {
      validateId(ownerAccountId, kind: 'account');
      validateId(attachmentId, kind: 'attachment');
    } on FormatException {
      return err(FailureCode.notFound, 'attachment not found');
    }
    if (maxBytes < 0 || maxBytes > 1024 * 1024) {
      return err(FailureCode.invalidArgument, 'invalid text byte limit');
    }
    final rows = await _database.query(
      'SELECT owner_account_id,kind,mime,size,sha256,rel_path '
      'FROM attachments WHERE id=?',
      [attachmentId],
    );
    if (rows.isEmpty) return err(FailureCode.notFound, 'attachment not found');
    final row = rows.single;
    final mime = row['mime'];
    final declared = row['size'];
    final digest = row['sha256'];
    final relPath = row['rel_path'];
    if (row['owner_account_id'] != ownerAccountId ||
        row['kind'] != 'text' ||
        mime is! String ||
        !allowedMimes.contains(mime) ||
        declared is! int ||
        declared < 0 ||
        declared > maxBytes ||
        digest is! String ||
        relPath is! String) {
      return err(FailureCode.notFound, 'attachment not found');
    }
    final bytes = await _readBoundedBlob(File('$_mediaDir/$relPath'), declared);
    if (bytes == null || sha256.convert(bytes).toString() != digest) {
      return err(FailureCode.notFound, 'attachment not found');
    }
    return Ok(
      AttachmentContent(
        mime: mime,
        size: declared,
        sha256: digest,
        bytes: bytes,
      ),
    );
  }

  /// 删除附件（仅 owner）：删行并尽力删除 blob 文件。
  Future<Result<void>> deleteAttachment({
    required String ownerAccountId,
    required String attachmentId,
  }) async {
    try {
      validateId(ownerAccountId, kind: 'account');
      validateId(attachmentId, kind: 'attachment');
    } on FormatException {
      return err(FailureCode.notFound, 'attachment not found');
    }
    final rows = await _database.query(
      'SELECT rel_path FROM attachments '
      'WHERE id = ? AND owner_account_id = ?',
      [attachmentId, ownerAccountId],
    );
    if (rows.isEmpty) return err(FailureCode.notFound, 'attachment not found');
    final relPath = rows.single['rel_path'] as String;
    // R3/A1: deletion is a revocation of every reference bound to this object.
    // The state change commits with the row deletion so backfill can never
    // resurrect a deleted object as active.
    await _database.transaction((tx) async {
      await tx.execute(
        'DELETE FROM attachments WHERE id = ? AND owner_account_id = ?',
        [attachmentId, ownerAccountId],
      );
      await references?.markAttachmentDeletedInTransaction(tx, attachmentId);
      await quota?.onAttachmentDeletedInTransaction(
        tx,
        ownerAccountId: ownerAccountId,
        at: clock.now(),
      );
    });
    try {
      final file = File('$_mediaDir/$relPath');
      if (await file.exists()) await file.delete();
    } catch (_) {
      // 行已删除；孤立的 blob 由后续清理负责，删除接口保持成功。
    }
    return const Ok<void>(null);
  }

  /// 校验一个附件可被某发送者引用于某会话的消息中。
  ///
  /// 要求：附件存在、属于发送者本人、且上传时就绑定到同一会话（会话成员可见性
  /// 与历史边界仍由消息发送处的成员策略判定）。不满足一律按不可见处理。
  Future<Result<void>> assertSendable({
    required String ownerAccountId,
    required String attachmentId,
    required String conversationId,
  }) async {
    try {
      validateId(ownerAccountId, kind: 'account');
      validateId(attachmentId, kind: 'attachment');
      validateId(conversationId, kind: 'conversation');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'invalid id');
    }
    return _assertSendable(
      (sql, args) => _database.query(sql, args),
      ownerAccountId: ownerAccountId,
      attachmentId: attachmentId,
      conversationId: conversationId,
    );
  }

  /// Same sendability rule for an already-owned transaction.
  Future<Result<void>> assertSendableInTransaction(
    Tx tx, {
    required String ownerAccountId,
    required String attachmentId,
    required String conversationId,
  }) => _assertSendable(
    tx.query,
    ownerAccountId: ownerAccountId,
    attachmentId: attachmentId,
    conversationId: conversationId,
  );

  Future<Result<void>> _assertSendable(
    Future<List<Map<String, Object?>>> Function(String, List<Object?>) query, {
    required String ownerAccountId,
    required String attachmentId,
    required String conversationId,
  }) async {
    final rows = await query(
      'SELECT owner_account_id, conversation_id FROM attachments WHERE id = ?',
      [attachmentId],
    );
    if (rows.isEmpty || rows.single['owner_account_id'] != ownerAccountId) {
      return err(FailureCode.notFound, 'attachment not found');
    }
    if (rows.single['conversation_id'] != conversationId) {
      return err(FailureCode.invalidArgument, 'attachment not in conversation');
    }
    return const Ok<void>(null);
  }

  /// 在本人自有附件中，按抽取正文做包含匹配（私密，仅返回本人附件）。
  ///
  /// When [visibleAttachmentIds] is supplied (unified reference mode), only
  /// attachments with at least one currently visible reference are searched,
  /// so pending, revoked and deleted objects never surface as hits.
  Future<Result<List<Map<String, Object?>>>> searchOwn({
    required String ownerAccountId,
    required String query,
    int limit = 50,
    Set<String>? visibleAttachmentIds,
  }) async {
    if (query.trim().isEmpty ||
        query.length > 200 ||
        limit < 1 ||
        limit > 100) {
      return err(FailureCode.invalidArgument, 'invalid query');
    }
    try {
      validateId(ownerAccountId, kind: 'account');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'invalid owner id');
    }
    final needle = query.toLowerCase();
    final rows = await _database.query(
      "SELECT * FROM attachments WHERE owner_account_id = ? "
      "AND extraction_status = 'extracted' ORDER BY rowid",
      [ownerAccountId],
    );
    final items = <Map<String, Object?>>[];
    for (final row in rows) {
      if (items.length >= limit) break;
      final id = row['id'] as String;
      if (visibleAttachmentIds != null &&
          !visibleAttachmentIds.contains(id)) {
        continue;
      }
      final sealed = row['extracted_text'] as String?;
      if (sealed == null) continue;
      final decoded = _cipher.decrypt(sealed, aad: 'attachments:text:$id');
      if (decoded.isErr) {
        return err(
          FailureCode.internal,
          'stored attachment text cannot be decoded',
        );
      }
      final text = decoded.value;
      final at = text.toLowerCase().indexOf(needle);
      if (at < 0) continue;
      items.add(<String, Object?>{
        'id': id,
        'conversationId': row['conversation_id'],
        'kind': row['kind'],
        'mime': row['mime'],
        'size': row['size'],
        'createdAt': row['created_at'],
        'snippet': _snippet(text, at, needle.length),
      });
    }
    return Ok(items);
  }

  /// 可见附件搜索（R3/M4 FR-17 文件域）：按 `created_at DESC, id DESC` 稳定
  /// 键集分页，带 conversationId / senderId（上传者）/ kind / from / to 筛选。
  ///
  /// 授权门：装配 [references] 时先取 `visibleAttachmentIds(purpose: 'search')`
  /// 作为可见集合，再对每条候选按 active 引用逐一复核（`decide`）并只从
  /// **可见引用**的来源派生显示名；未装配引用服务的隔离夹具退回本人附件。
  ///
  /// 匹配范围：文件名 + 可见元数据（kind/mime）对**所有**可见附件生效；提取
  /// 正文（`extracted_text`）只对**本人**附件解密匹配 —— 其他成员可下载的群
  /// 文件不因此获得提取正文检索权限（沿用 A1 更窄正文权限）。
  ///
  /// 命中为 9 键 FileHit：`attachmentId, conversationId, name, kind, mime,
  /// size, createdAt, snippet, mode`；`snippet` 无正文命中时恒为 `''`。
  /// `mode`：`name` 表示命中文件名/元数据，`scan` 表示命中本人附件提取正文。
  Future<Result<Map<String, Object?>>> searchPage({
    required String viewerAccountId,
    required String query,
    int limit = 50,
    String? conversationId,
    String? senderId,
    String? kind,
    DateTime? from,
    DateTime? to,
    Map<String, Object?>? after,
  }) async {
    if (query.trim().isEmpty || query.length > 200 || limit < 1 || limit > 100) {
      return err(FailureCode.invalidArgument, 'invalid query');
    }
    if (kind != null && !_kinds.contains(kind)) {
      return err(FailureCode.invalidArgument, 'invalid kind');
    }
    try {
      validateId(viewerAccountId, kind: 'account');
      if (conversationId != null) {
        validateId(conversationId, kind: 'conversation');
      }
      if (senderId != null) validateId(senderId, kind: 'account');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'invalid filter');
    }
    final fromIso = from?.toUtc().toIso8601String();
    final toIso = to?.toUtc().toIso8601String();
    String? positionCreatedAt;
    String? positionId;
    if (after != null) {
      final c = after['c'];
      final i = after['i'];
      if (c is! String || i is! String || c.isEmpty || i.isEmpty) {
        return err(FailureCode.invalidArgument, 'bad cursor');
      }
      positionCreatedAt = c;
      positionId = i;
    }
    final refs = references;
    Set<String>? visibleIds;
    if (refs != null) {
      visibleIds = await refs.visibleAttachmentIds(
        viewerAccountId,
        purpose: 'search',
      );
      // null：引用读取仍在旧模式（切换前/回滚），退回本人附件、失败关闭。
    }
    final needle = query.toLowerCase();
    final hits = <Map<String, Object?>>[];
    var budget = maxScanBatches;
    var exhausted = false;

    Map<String, Object?>? position() =>
        positionCreatedAt == null || positionId == null
            ? null
            : {'c': positionCreatedAt, 'i': positionId};

    Future<bool> hasRowsAfter() async {
      if (positionCreatedAt == null || positionId == null) return false;
      final clauses = <String>[
        '(created_at < ? OR (created_at = ? AND id < ?))',
      ];
      final args = <Object?>[
        positionCreatedAt,
        positionCreatedAt,
        positionId,
      ];
      if (visibleIds == null) {
        clauses.add('owner_account_id = ?');
        args.add(viewerAccountId);
      }
      if (conversationId != null) {
        clauses.add('conversation_id = ?');
        args.add(conversationId);
      }
      if (senderId != null) {
        clauses.add('owner_account_id = ?');
        args.add(senderId);
      }
      if (kind != null) {
        clauses.add('kind = ?');
        args.add(kind);
      }
      if (fromIso != null) {
        clauses.add('created_at >= ?');
        args.add(fromIso);
      }
      if (toIso != null) {
        clauses.add('created_at <= ?');
        args.add(toIso);
      }
      final rows = await _database.query(
        'SELECT 1 FROM attachments WHERE ${clauses.join(' AND ')} LIMIT 1',
        args,
      );
      return rows.isNotEmpty;
    }

    while (budget > 0) {
      final clauses = <String>[];
      final args = <Object?>[];
      if (visibleIds == null) {
        clauses.add('owner_account_id = ?');
        args.add(viewerAccountId);
      }
      if (conversationId != null) {
        clauses.add('conversation_id = ?');
        args.add(conversationId);
      }
      if (senderId != null) {
        clauses.add('owner_account_id = ?');
        args.add(senderId);
      }
      if (kind != null) {
        clauses.add('kind = ?');
        args.add(kind);
      }
      if (fromIso != null) {
        clauses.add('created_at >= ?');
        args.add(fromIso);
      }
      if (toIso != null) {
        clauses.add('created_at <= ?');
        args.add(toIso);
      }
      if (positionCreatedAt != null && positionId != null) {
        clauses.add('(created_at < ? OR (created_at = ? AND id < ?))');
        args.addAll([positionCreatedAt, positionCreatedAt, positionId]);
      }
      final where = clauses.isEmpty ? '' : 'WHERE ${clauses.join(' AND ')} ';
      args.add(scanBatchSize);
      final rows = await _database.query(
        'SELECT * FROM attachments ${where}ORDER BY created_at DESC, id DESC '
        'LIMIT ?',
        args,
      );
      budget--;
      if (rows.isEmpty) {
        exhausted = true;
        break;
      }
      for (final row in rows) {
        final id = row['id'] as String;
        final createdAt = row['created_at'] as String;
        positionCreatedAt = createdAt;
        positionId = id;
        if (visibleIds != null && !visibleIds.contains(id)) continue;
        final owner = row['owner_account_id'] as String;
        final nameEntry = await _visibleName(viewerAccountId, row);
        if (nameEntry == null) continue;
        final name = nameEntry;
        var matched = false;
        var mode = 'name';
        var snippet = '';
        // 提取正文只对本人附件开放；可见的他人附件仅匹配文件名/元数据。
        if (owner == viewerAccountId &&
            row['extraction_status'] == 'extracted' &&
            row['extracted_text'] != null) {
          final decoded = _cipher.decrypt(
            row['extracted_text'] as String,
            aad: 'attachments:text:$id',
          );
          if (decoded.isErr) {
            return err(
              FailureCode.internal,
              'stored attachment text cannot be decoded',
            );
          }
          final text = decoded.value;
          final at = text.toLowerCase().indexOf(needle);
          if (at >= 0) {
            matched = true;
            mode = 'scan';
            snippet = _snippet(text, at, needle.length);
          }
        }
        if (!matched &&
            '$name ${row['kind']} ${row['mime']}'.toLowerCase().contains(needle)) {
          matched = true;
          mode = 'name';
          snippet = '';
        }
        if (!matched) continue;
        hits.add(<String, Object?>{
          'attachmentId': id,
          'conversationId': row['conversation_id'],
          'name': name,
          'kind': row['kind'],
          'mime': row['mime'],
          'size': row['size'],
          'createdAt': createdAt,
          'snippet': snippet,
          'mode': mode,
        });
        if (hits.length >= limit) {
          final more = await hasRowsAfter();
          return Ok({
            'hits': hits,
            'hasMore': more,
            'position': more ? position() : null,
          });
        }
      }
      if (rows.length < scanBatchSize) {
        exhausted = true;
        break;
      }
    }
    if (hits.length >= limit) {
      final more = await hasRowsAfter();
      return Ok({
        'hits': hits,
        'hasMore': more,
        'position': more ? position() : null,
      });
    }
    if (!exhausted) {
      final more = await hasRowsAfter();
      return Ok({
        'hits': hits,
        'hasMore': more,
        'position': more ? position() : null,
      });
    }
    return Ok({'hits': hits, 'hasMore': false, 'position': null});
  }

  /// 分页文件搜索的单批行数与每请求批数预算。
  static const int scanBatchSize = 200;
  static const int maxScanBatches = 20;

  /// 返回附件当前可见的显示名；返回 null 表示该附件当前没有任何对调用者
  /// 可见的 active 引用（已撤权/删除），调用方必须跳过。未装配引用服务的
  /// 隔离夹具只覆盖本人附件：尽量从引用来源派生名字，取不到时退化为空串。
  Future<String?> _visibleName(
    String viewerAccountId,
    Map<String, Object?> attachmentRow,
  ) async {
    final id = attachmentRow['id'] as String;
    final refs = references;
    List<Map<String, Object?>> refRows;
    try {
      refRows = await _database.query(
        'SELECT ref_id, source_kind, source_id, attachment_id '
        "FROM content_refs WHERE attachment_id = ? AND state = 'active' "
        'ORDER BY ref_id',
        [id],
      );
    } catch (_) {
      refRows = const [];
    }
    var sawVisible = false;
    String? anyName;
    for (final refRow in refRows) {
      if (refs != null) {
        final refId = refRow['ref_id'];
        if (refId is! String) continue;
        final decision = await refs.decide(
          principal: viewerAccountId,
          refId: refId,
          purpose: 'search',
        );
        if (!decision.visible) continue;
      }
      sawVisible = true;
      final sourceName = await _visibleSourceName(refRow);
      if (sourceName != null && sourceName.isNotEmpty) return sourceName;
      anyName ??= sourceName ?? '';
    }
    if (sawVisible) return anyName ?? '';
    if (refs == null) return '';
    return null;
  }

  /// 从可见引用的来源行派生显示名：消息附件取消息 body 的可见 `name`，
  /// 群文件解密 `group_files.name`，群相册解密 `group_album_items.caption`，
  /// agent 产物取 `owner_files.name`；动态/生成图没有显示名。
  Future<String?> _visibleSourceName(Map<String, Object?> refRow) async {
    final sourceKind = refRow['source_kind'];
    final sourceId = refRow['source_id'];
    if (sourceKind is! String || sourceId is! String) return null;
    switch (sourceKind) {
      case 'message':
        final rows = await _database.query(
          'SELECT kind, body FROM messages WHERE message_id = ?',
          [sourceId],
        );
        if (rows.isEmpty) return null;
        final messageKind = rows.single['kind'];
        if (messageKind != MessageKind.image.wire &&
            messageKind != MessageKind.file.wire) {
          return null;
        }
        final decoded = _cipher.decrypt(
          rows.single['body'] as String,
          aad: 'messages:body:$sourceId',
        );
        if (decoded.isErr) return null;
        try {
          final body = jsonDecode(decoded.value);
          if (body is! Map) return null;
          final name = body['name'];
          return name is String ? name : null;
        } on FormatException {
          return null;
        }
      case 'group_file':
        final rows = await _database.query(
          'SELECT name FROM group_files WHERE id = ?',
          [sourceId],
        );
        if (rows.isEmpty) return null;
        final sealed = rows.single['name'];
        if (sealed is! String) return null;
        final decoded = _cipher.decrypt(sealed, aad: 'groupFile:name:$sourceId');
        return decoded.isOk ? decoded.value : null;
      case 'group_album':
        final rows = await _database.query(
          'SELECT caption FROM group_album_items WHERE id = ?',
          [sourceId],
        );
        if (rows.isEmpty) return null;
        final sealed = rows.single['caption'];
        if (sealed is! String) return null;
        final decoded = _cipher.decrypt(
          sealed,
          aad: 'groupAlbum:caption:$sourceId',
        );
        return decoded.isOk ? decoded.value : null;
      case 'agent_artifact':
        final attachmentId = refRow['attachment_id'];
        final rows = await _database.query(
          'SELECT name FROM owner_files WHERE attachment_id = ? LIMIT 1',
          [attachmentId is String ? attachmentId : sourceId],
        );
        if (rows.isEmpty) return null;
        final name = rows.single['name'];
        return name is String ? name : null;
      default:
        return null;
    }
  }

  /// 列出本人附件元数据（只读）。仅返回安全元数据：`id/conversationId/kind/
  /// mime/size/extractionStatus/createdAt`，绝不含抽取正文或 blob 字节。按
  /// `created_at` 倒序、同一时刻按 rowid 倒序稳定排序；[before] 为上一页末项的
  /// `createdAt`，返回严格早于该时间的项。[limit] 为 1..100。
  Future<Result<List<Map<String, Object?>>>> listOwn({
    required String ownerAccountId,
    String? conversationId,
    int limit = 50,
    String? before,
    Set<String>? visibleAttachmentIds,
  }) async {
    try {
      validateId(ownerAccountId, kind: 'account');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'invalid owner id');
    }
    if (limit < 1 || limit > 100) {
      return err(FailureCode.invalidArgument, 'invalid limit');
    }
    String? normalizedBefore;
    if (before != null) {
      final parsed = DateTime.tryParse(before);
      if (parsed == null) {
        return err(FailureCode.invalidArgument, 'invalid before');
      }
      normalizedBefore = parsed.toUtc().toIso8601String();
    }
    if (conversationId != null) {
      try {
        validateId(conversationId, kind: 'conversation');
      } on FormatException {
        return err(FailureCode.invalidArgument, 'invalid conversation id');
      }
    }
    final clauses = <String>['owner_account_id = ?'];
    final args = <Object?>[ownerAccountId];
    if (conversationId != null) {
      clauses.add('conversation_id = ?');
      args.add(conversationId);
    }
    if (visibleAttachmentIds != null) {
      // R3/A1 unified mode: filter before pagination so page sizes and the
      // `before` cursor only count currently visible references.
      final rows = await _database.query(
        'SELECT id, conversation_id, kind, mime, size, extraction_status, created_at '
        'FROM attachments WHERE ${clauses.join(' AND ')} '
        'ORDER BY created_at DESC, rowid DESC',
        args,
      );
      final items = <Map<String, Object?>>[];
      for (final row in rows) {
        if (items.length >= limit) break;
        final id = row['id'] as String;
        if (!visibleAttachmentIds.contains(id)) continue;
        final createdAt = row['created_at'] as String?;
        if (normalizedBefore != null &&
            (createdAt == null || createdAt.compareTo(normalizedBefore) >= 0)) {
          continue;
        }
        items.add(<String, Object?>{
          'id': id,
          'conversationId': row['conversation_id'],
          'kind': row['kind'],
          'mime': row['mime'],
          'size': row['size'],
          'extractionStatus': row['extraction_status'],
          'createdAt': row['created_at'],
        });
      }
      return Ok(items);
    }
    if (normalizedBefore != null) {
      clauses.add('created_at < ?');
      args.add(normalizedBefore);
    }
    args.add(limit);
    final rows = await _database.query(
      'SELECT id, conversation_id, kind, mime, size, extraction_status, created_at '
      'FROM attachments WHERE ${clauses.join(' AND ')} '
      'ORDER BY created_at DESC, rowid DESC LIMIT ?',
      args,
    );
    final items = <Map<String, Object?>>[
      for (final row in rows)
        <String, Object?>{
          'id': row['id'],
          'conversationId': row['conversation_id'],
          'kind': row['kind'],
          'mime': row['mime'],
          'size': row['size'],
          'extractionStatus': row['extraction_status'],
          'createdAt': row['created_at'],
        },
    ];
    return Ok(items);
  }

  static String _snippet(String text, int at, int length) {
    const radius = 30;
    final start = at - radius < 0 ? 0 : at - radius;
    final end = at + length + radius > text.length
        ? text.length
        : at + length + radius;
    final prefix = start > 0 ? '…' : '';
    final suffix = end < text.length ? '…' : '';
    return '$prefix${text.substring(start, end)}$suffix';
  }
}
