import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';

import '../references/content_references.dart';
import '../storage/cipher.dart';
import '../storage/database.dart';

/// Normal, owner-scoped file business. R3/G8 retired the server-Agent runtime,
/// not this service: durable owner_files metadata and A2 references are still
/// used by document publication and owner file management after migration.
///
/// Composition-owned attachment boundary: no concrete AttachmentService edge is
/// needed here.
typedef AgentOwnerFileAttachmentPort = ({
  Future<Result<Map<String, Object?>>> Function({
    required String ownerAccountId,
    required String mime,
    required int size,
    required String kind,
    String? conversationId,
  })
  initiateUpload,
  Future<Result<void>> Function({
    required String ownerAccountId,
    required String uploadId,
    required int index,
    required List<int> bytes,
  })
  uploadChunk,
  Future<Result<Map<String, Object?>>> Function({
    required String ownerAccountId,
    required String uploadId,
    String? expectedSha256,
  })
  completeUpload,
  Future<Result<void>> Function({
    required String ownerAccountId,
    required String uploadId,
  })
  abortUpload,
  Future<Result<void>> Function({
    required String ownerAccountId,
    required String attachmentId,
  })
  deleteAttachment,
  Future<Result<Map<String, Object?>>> Function({
    required String ownerAccountId,
    required String attachmentId,
    int maxBytes,
  })
  readTextContent,
});

final class AgentOwnerFilePolicy {
  const AgentOwnerFilePolicy({
    this.maxContentBytes = 256 * 1024,
    this.maxReadBytes = 256 * 1024,
    this.maxOwnerBytes = 64 * 1024 * 1024,
    this.maxOwnerFiles = 100,
    this.maxWritesPerRun = 8,
    this.maxListLimit = 50,
  });

  final int maxContentBytes;
  final int maxReadBytes;
  final int maxOwnerBytes;
  final int maxOwnerFiles;
  final int maxWritesPerRun;
  final int maxListLimit;
}

final class OwnerFileItem {
  const OwnerFileItem({
    required this.attachmentId,
    required this.name,
    required this.mime,
    required this.size,
    required this.createdAt,
    required this.duplicate,
  });

  final String attachmentId;
  final String name;
  final String mime;
  final int size;
  final DateTime createdAt;
  final bool duplicate;

  Map<String, Object?> toJson({bool includeDuplicate = false}) => {
    'attachmentId': attachmentId,
    'name': name,
    'mime': mime,
    'size': size,
    'createdAt': createdAt.toUtc().toIso8601String(),
    if (includeDuplicate) 'duplicate': duplicate,
  };
}

final class OwnerFileContent {
  const OwnerFileContent({
    required this.item,
    required this.sha256,
    required this.bytes,
  });

  final OwnerFileItem item;
  final String sha256;
  final List<int> bytes;
}

final class AgentOwnerFileService {
  AgentOwnerFileService({
    required Database database,
    required ColumnCipher cipher,
    required Clock clock,
    required this.attachments,
    this.policy = const AgentOwnerFilePolicy(),
    this.references,
  }) : _database = database,
       _cipher = cipher,
       _clock = clock;

  final Database _database;
  final ColumnCipher _cipher;
  final Clock _clock;
  final AgentOwnerFileAttachmentPort attachments;
  final AgentOwnerFilePolicy policy;

  /// R3/A1 reference index. When wired, saving an owner file indexes an
  /// `agent_artifact` reference in the same transaction as the metadata row,
  /// and listing hides artifacts without a visible reference.
  final ContentReferenceService? references;

  /// Per-run write attempts, including saves that were later deleted within the
  /// same run, so a save/delete loop cannot bypass the per-run budget. The
  /// global agent queue runs one profile run at a time and a run never survives
  /// a host restart, so process-local counting matches a run's real lifetime;
  /// the map is bounded by discarding the oldest tracked run.
  final Map<String, int> _writesByRun = <String, int>{};

  static const int _maxTrackedRuns = 256;

  int _attemptsFor(String ownerId, String runId) =>
      _writesByRun['$ownerId/$runId'] ?? 0;

  void _countWrite(String ownerId, String runId) {
    final key = '$ownerId/$runId';
    _writesByRun[key] = (_writesByRun[key] ?? 0) + 1;
    while (_writesByRun.length > _maxTrackedRuns) {
      _writesByRun.remove(_writesByRun.keys.first);
    }
  }

  static const allowedMimes = <String>{
    'text/plain',
    'text/markdown',
    'text/csv',
    'text/html',
    'application/json',
    'application/xml',
    'application/rtf',
  };

  Future<Result<OwnerFileItem>> save({
    required String ownerId,
    required String runId,
    required String idempotencyKey,
    required String name,
    required String mime,
    required List<int> content,
  }) async {
    final invalid = _validateInput(
      ownerId,
      runId,
      idempotencyKey,
      name,
      mime,
      content,
    );
    if (invalid != null) return Err(invalid);
    String? uploadId;
    String? attachmentId;
    try {
      final existing = await _database.query(
        'SELECT * FROM owner_files WHERE owner_id=? AND idempotency_key=?',
        [ownerId, idempotencyKey],
      );
      if (existing.isNotEmpty) {
        return Ok(_item(existing.single, duplicate: true));
      }
      final totals = await _database.query(
        'SELECT COUNT(*) AS files,COALESCE(SUM(size),0) AS bytes '
        'FROM owner_files WHERE owner_id=?',
        [ownerId],
      );
      final runCount = await _database.query(
        'SELECT COUNT(*) AS n FROM owner_files WHERE owner_id=? AND run_id=?',
        [ownerId, runId],
      );
      final writes = _attemptsFor(ownerId, runId);
      if ((totals.single['files']! as int) >= policy.maxOwnerFiles ||
          (totals.single['bytes']! as int) + content.length >
              policy.maxOwnerBytes ||
          (runCount.single['n']! as int) >= policy.maxWritesPerRun ||
          writes >= policy.maxWritesPerRun) {
        return err(FailureCode.rateLimited, 'owner_file_budget_exceeded');
      }

      final initiated = await attachments.initiateUpload(
        ownerAccountId: ownerId,
        mime: mime,
        size: content.length,
        kind: 'text',
      );
      if (initiated.isErr) return Err(initiated.failureOrNull!);
      uploadId = initiated.value['uploadId']! as String;
      final chunk = await attachments.uploadChunk(
        ownerAccountId: ownerId,
        uploadId: uploadId,
        index: 0,
        bytes: content,
      );
      if (chunk.isErr) {
        await _abort(ownerId, uploadId);
        return Err(chunk.failureOrNull!);
      }
      final digest = sha256.convert(content).toString();
      final completed = await attachments.completeUpload(
        ownerAccountId: ownerId,
        uploadId: uploadId,
        expectedSha256: digest,
      );
      if (completed.isErr) {
        await _abort(ownerId, uploadId);
        return Err(completed.failureOrNull!);
      }
      attachmentId = completed.value['id']! as String;
      final createdAt = _clock.now().toUtc().toIso8601String();
      final refs = references;
      final sealedName = _cipher.encrypt(
        name,
        aad: _nameAad(ownerId, attachmentId),
      );
      await _database.transaction((tx) async {
        await tx.execute(
          'INSERT INTO owner_files'
          '(owner_id,attachment_id,run_id,idempotency_key,name,mime,size,created_at) '
          'VALUES(?,?,?,?,?,?,?,?)',
          [
            ownerId,
            attachmentId,
            runId,
            idempotencyKey,
            sealedName,
            mime,
            content.length,
            createdAt,
          ],
        );
        await refs?.putRefInTransaction(
          tx,
          sourceKind: ContentRefKind.agentArtifact,
          sourceId: attachmentId!,
          slot: 'content',
          attachmentId: attachmentId,
          scopeId: ownerId,
          createdAt: DateTime.parse(createdAt),
        );
      });
      _countWrite(ownerId, runId);
      return Ok(
        OwnerFileItem(
          attachmentId: attachmentId,
          name: name,
          mime: mime,
          size: content.length,
          createdAt: DateTime.parse(createdAt),
          duplicate: false,
        ),
      );
    } catch (_) {
      if (uploadId != null) await _abort(ownerId, uploadId);
      if (attachmentId != null) {
        await attachments.deleteAttachment(
          ownerAccountId: ownerId,
          attachmentId: attachmentId,
        );
        await _database.execute(
          'DELETE FROM owner_files WHERE owner_id=? AND attachment_id=?',
          [ownerId, attachmentId],
        );
      }
      return err(FailureCode.internal, 'owner_file_save_failed');
    }
  }

  Future<Result<List<OwnerFileItem>>> list({
    required String ownerId,
    int limit = 20,
  }) async {
    if (limit < 1 || limit > policy.maxListLimit) {
      return err(FailureCode.invalidArgument, 'invalid owner file limit');
    }
    try {
      validateId(ownerId, kind: 'account');
    } on FormatException {
      return err(FailureCode.notFound, 'owner file not found');
    }
    final rows = await _database.query(
      'SELECT * FROM owner_files WHERE owner_id=? '
      'ORDER BY created_at DESC,attachment_id DESC',
      [ownerId],
    );
    final visible = await references?.visibleAttachmentIds(
      ownerId,
      ownerAccountId: ownerId,
      purpose: 'list',
    );
    final items = <OwnerFileItem>[];
    for (final row in rows) {
      if (items.length >= limit) break;
      if (visible != null &&
          !visible.contains(row['attachment_id'] as String)) {
        continue;
      }
      items.add(_item(row));
    }
    return Ok(items);
  }

  Future<Result<OwnerFileContent>> read({
    required String ownerId,
    required String attachmentId,
  }) async {
    try {
      validateId(ownerId, kind: 'account');
      validateId(attachmentId, kind: 'attachment');
    } on FormatException {
      return err(FailureCode.notFound, 'owner file not found');
    }
    final rows = await _database.query(
      'SELECT * FROM owner_files WHERE owner_id=? AND attachment_id=?',
      [ownerId, attachmentId],
    );
    if (rows.isEmpty) return err(FailureCode.notFound, 'owner file not found');
    final item = _item(rows.single);
    final result = await attachments.readTextContent(
      ownerAccountId: ownerId,
      attachmentId: attachmentId,
      maxBytes: policy.maxReadBytes,
    );
    if (result.isErr) return Err(result.failureOrNull!);
    final value = result.value;
    final bytes = value['bytes'];
    final digest = value['sha256'];
    if (bytes is! List<int> ||
        digest is! String ||
        value['size'] != item.size) {
      return err(FailureCode.internal, 'owner file is unreadable');
    }
    return Ok(OwnerFileContent(item: item, sha256: digest, bytes: bytes));
  }

  Future<Result<void>> delete({
    required String ownerId,
    required String attachmentId,
  }) async {
    try {
      validateId(ownerId, kind: 'account');
      validateId(attachmentId, kind: 'attachment');
    } on FormatException {
      return err(FailureCode.notFound, 'owner file not found');
    }
    final rows = await _database.query(
      'SELECT attachment_id FROM owner_files WHERE owner_id=? AND attachment_id=?',
      [ownerId, attachmentId],
    );
    if (rows.isEmpty) return err(FailureCode.notFound, 'owner file not found');
    final deleted = await attachments.deleteAttachment(
      ownerAccountId: ownerId,
      attachmentId: attachmentId,
    );
    if (deleted.isErr) return Err(deleted.failureOrNull!);
    await _database.execute(
      'DELETE FROM owner_files WHERE owner_id=? AND attachment_id=?',
      [ownerId, attachmentId],
    );
    return const Ok(null);
  }

  Future<void> _abort(String ownerId, String uploadId) async {
    try {
      await attachments.abortUpload(
        ownerAccountId: ownerId,
        uploadId: uploadId,
      );
    } catch (_) {
      // The original failure remains authoritative; pending slots are never
      // intentionally left behind on the normal error path.
    }
  }

  Failure? _validateInput(
    String ownerId,
    String runId,
    String key,
    String name,
    String mime,
    List<int> content,
  ) {
    try {
      validateId(ownerId, kind: 'account');
      if (!RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(runId) ||
          key.isEmpty ||
          key.length > 256) {
        return const Failure(FailureCode.invalidArgument, 'invalid owner file');
      }
    } on FormatException {
      return const Failure(FailureCode.invalidArgument, 'invalid owner file');
    }
    if (name.trim() != name ||
        name.isEmpty ||
        name.runes.length > 200 ||
        name.contains('/') ||
        name.contains('\\') ||
        name.runes.any((rune) => rune < 0x20 || rune == 0x7f) ||
        !allowedMimes.contains(mime) ||
        content.length > policy.maxContentBytes) {
      return const Failure(FailureCode.invalidArgument, 'invalid owner file');
    }
    if (mime == 'application/rtf') {
      // RTF is a text envelope, but Word compatibility requires an actual RTF
      // header and ASCII-safe Unicode escapes. Raw non-ASCII UTF-8 inside an
      // RTF body is not portable across Word versions/codepages.
      const header = [0x7b, 0x5c, 0x72, 0x74, 0x66, 0x31];
      final hasHeader = content.length >= header.length &&
          List<int>.generate(header.length, (index) => content[index])
                  .join(',') ==
              header.join(',');
      if (!name.toLowerCase().endsWith('.rtf') ||
          !hasHeader ||
          content.isEmpty ||
          content.last != 0x7d ||
          content.any((byte) => byte > 0x7f)) {
        return const Failure(
          FailureCode.invalidArgument,
          'invalid RTF owner file',
        );
      }
    }
    return null;
  }

  String _nameAad(String ownerId, String attachmentId) =>
      'ownerFile:name:$ownerId:$attachmentId';

  OwnerFileItem _item(Map<String, Object?> row, {bool duplicate = false}) {
    final ownerId = row['owner_id']! as String;
    final attachmentId = row['attachment_id']! as String;
    final name = _cipher.decrypt(
      row['name']! as String,
      aad: _nameAad(ownerId, attachmentId),
    );
    if (name.isErr) throw StateError('Stored owner file name is unreadable');
    return OwnerFileItem(
      attachmentId: attachmentId,
      name: name.value,
      mime: row['mime']! as String,
      size: row['size']! as int,
      createdAt: DateTime.parse(row['created_at']! as String).toUtc(),
      duplicate: duplicate,
    );
  }
}
