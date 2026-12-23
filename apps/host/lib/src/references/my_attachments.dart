/// R3/A3 "我的附件" service: reference-paginated visible list, per-account hide
/// preference, and single-reference revoke dispatch.
///
/// The list covers every source reference the caller may currently read
/// (messages, group files, group albums, moments, generated images, owner
/// agent artifacts), including content uploaded by others. Visibility is
/// evaluated through the same A1 evidence as every other read surface; the
/// legacy `visibleAttachmentIds()` set is deliberately not used because it
/// collapses references to one attachment id and has a 100k scan ceiling.
///
/// Pagination uses an HMAC-signed opaque cursor bound to the account and the
/// normalized filter, with `(created_at_us, source_kind, ref_id)` descending
/// keyset order so same-microsecond rows neither repeat nor vanish. Hide is a
/// personal list preference only. Revoke dispatches to the original source's
/// authority through injected callbacks; it never deletes attachment rows or
/// bytes (A4 owns physical reclamation).
library;

import 'package:jingyu_core/jingyu_core.dart';

import '../audit/audit_log.dart';
import '../security/search_cursor.dart';
import '../storage/cipher.dart';
import '../storage/database.dart';
import 'content_references.dart';

/// Revoke one scoped source reference (message / group file / group album).
/// [conversationId] is the reference scope for conversation sources and
/// [sourceId] is the message or item id.
typedef RevokeScopedReference =
    Future<Result<void>> Function({
      required String accountId,
      required String conversationId,
      required String sourceId,
      required int expectedRevision,
    });

/// Revoke one moment reference (author-only delete).
typedef RevokeMomentReference =
    Future<Result<void>> Function({
      required String accountId,
      required String momentId,
      required int expectedRevision,
    });

/// Reference-paginated owner attachment list and lifecycle actions.
class MyAttachmentsService {
  MyAttachmentsService({
    required ContentReferenceService references,
    required Database database,
    required ColumnCipher cipher,
    required Clock clock,
    AuditLog? audit,
    RevokeScopedReference? revokeMessage,
    RevokeScopedReference? revokeGroupFile,
    RevokeScopedReference? revokeGroupAlbum,
    RevokeMomentReference? revokeMoment,
  }) : _references = references,
       _database = database,
       _clock = clock,
       _audit = audit,
       _revokeMessage = revokeMessage,
       _revokeGroupFile = revokeGroupFile,
       _revokeGroupAlbum = revokeGroupAlbum,
       _revokeMoment = revokeMoment,
       _cursor = SearchCursorCodec(database: database, cipher: cipher);

  final ContentReferenceService _references;
  final Database _database;
  final Clock _clock;
  final AuditLog? _audit;
  final RevokeScopedReference? _revokeMessage;
  final RevokeScopedReference? _revokeGroupFile;
  final RevokeScopedReference? _revokeGroupAlbum;
  final RevokeMomentReference? _revokeMoment;
  final SearchCursorCodec _cursor;

  static const int defaultLimit = 50;
  static const int maxLimit = 100;

  /// Candidate rows fetched per batch while skipping hidden / denied refs.
  static const int _scanBatch = 200;

  /// Cursor `type` namespace; binds the signed cursor to this route family.
  static const String _cursorType = 'my-attachments';

  String _now() => _clock.now().toUtc().toIso8601String();

  // ---------------------------------------------------------------------------
  // List
  // ---------------------------------------------------------------------------

  /// Page through references visible to [principal], keyed by
  /// `(created_at_us DESC, source_kind DESC, ref_id DESC)`.
  ///
  /// The cursor is opaque and bound to [principal] and the normalized
  /// [sourceKind] / [conversationId] filter. A tampered, stale-account or
  /// stale-filter cursor returns `invalidArgument`.
  Future<Result<Map<String, Object?>>> list({
    required String principal,
    int limit = defaultLimit,
    String? cursor,
    String? sourceKind,
    String? conversationId,
  }) async {
    try {
      validateId(principal, kind: 'account');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'invalid account');
    }
    if (limit < 1 || limit > maxLimit) {
      return err(FailureCode.invalidArgument, 'invalid limit');
    }
    if (sourceKind != null && !ContentRefKind.all.contains(sourceKind)) {
      return err(FailureCode.invalidArgument, 'invalid sourceKind');
    }
    if (conversationId != null) {
      try {
        validateId(conversationId, kind: 'conversation');
      } on FormatException {
        return err(FailureCode.invalidArgument, 'invalid conversationId');
      }
    }
    final filters = <String, Object?>{
      'sourceKind': sourceKind,
      'conversationId': conversationId,
    };

    int? afterUs;
    String? afterKind;
    String? afterRef;
    if (cursor != null) {
      final decoded = await _cursor.decode(
        raw: cursor,
        accountId: principal,
        type: _cursorType,
        query: '',
        filters: filters,
      );
      if (decoded.isErr) return Err(decoded.failureOrNull!);
      final position = decoded.value;
      final t = position['t'];
      final k = position['k'];
      final r = position['r'];
      if (t is! int || k is! String || r is! String) {
        return err(FailureCode.invalidArgument, 'bad cursor');
      }
      afterUs = t;
      afterKind = k;
      afterRef = r;
    }

    final scans = await _database.transaction<_ScanResult>((tx) async {
      final collected = <Map<String, Object?>>[];
      final positions = <({int us, String kind, String refId})>[];
      int? lastUs = afterUs;
      String? lastKind = afterKind;
      String? lastRef = afterRef;

      while (collected.length <= limit) {
        final rows = await tx.query(
          '''
SELECT r.* FROM content_refs r
LEFT JOIN content_ref_hidden h
  ON h.account_id = ? AND h.ref_id = r.ref_id
 AND h.hidden_revision = r.revision
WHERE r.state = 'active'
  AND h.ref_id IS NULL
  AND (? IS NULL OR r.source_kind = ?)
  AND (? IS NULL OR r.scope_id = ?)
  AND (? IS NULL OR (r.created_at_us, r.source_kind, r.ref_id) < (?, ?, ?))
ORDER BY r.created_at_us DESC, r.source_kind DESC, r.ref_id DESC
LIMIT ?
''',
          [
            principal,
            sourceKind,
            sourceKind,
            conversationId,
            conversationId,
            lastUs,
            lastUs,
            lastKind,
            lastRef,
            _scanBatch,
          ],
        );
        if (rows.isEmpty) break;
        for (final row in rows) {
          final us = row['created_at_us'] as int;
          final kind = row['source_kind'] as String;
          final refId = row['ref_id'] as String;
          lastUs = us;
          lastKind = kind;
          lastRef = refId;
          final ref = ContentRef.fromRow(row);
          final decision = await _references.evaluateRefInTransaction(
            tx,
            principal,
            ref,
            purpose: 'list',
          );
          if (!decision.visible) continue;
          final resolved = decision.resolved!;
          final item = <String, Object?>{
            'refId': ref.refId,
            'sourceKind': ref.sourceKind,
            'sourceId': ref.sourceId,
            'slot': ref.slot,
            'scopeId': ref.scopeId,
            'attachmentId': resolved.attachmentId,
            'kind': resolved.kind,
            'mime': resolved.mime,
            'size': resolved.size,
            'revision': ref.revision,
            'contentVersion': resolved.contentVersion,
            'createdAt': ref.createdAt,
          };
          if (ref.sourceKind == ContentRefKind.generatedImage) {
            // Existing generated-image read routes are addressed by aiId; the
            // owner already knows their own AI profile and nothing private is
            // exposed here beyond the reference they can read.
            final rows = await tx.query(
              'SELECT ai_profile_id FROM image_generations WHERE id = ?',
              [ref.sourceId],
            );
            final aiId = rows.isEmpty ? null : rows.single['ai_profile_id'];
            if (aiId is String && aiId.isNotEmpty) {
              item['sourceAiId'] = aiId;
            }
          }
          collected.add(item);
          positions.add((us: us, kind: kind, refId: refId));
          if (collected.length > limit) break;
        }
        if (rows.length < _scanBatch) break;
        if (collected.length > limit) break;
      }
      return (items: collected, positions: positions);
    });

    final hasMore = scans.items.length > limit;
    final items = hasMore
        ? scans.items.sublist(0, limit)
        : scans.items;
    String? nextCursor;
    if (hasMore) {
      final last = scans.positions[limit - 1];
      final encoded = await _cursor.encode(
        accountId: principal,
        type: _cursorType,
        query: '',
        filters: filters,
        position: {'t': last.us, 'k': last.kind, 'r': last.refId},
      );
      if (encoded.isErr) return Err(encoded.failureOrNull!);
      nextCursor = encoded.value;
    }
    return Ok(<String, Object?>{'items': items, 'nextCursor': nextCursor});
  }

  // ---------------------------------------------------------------------------
  // Hide / restore (personal list preference)
  // ---------------------------------------------------------------------------

  /// Hide one currently visible reference at its current revision, or restore
  /// it. Hide never changes source authority, other members' lists, bytes or
  /// quota. A newer source revision is visible again (hidden_revision differs).
  Future<Result<Map<String, Object?>>> setHidden({
    required String principal,
    required String refId,
    required bool hidden,
  }) async {
    try {
      validateId(principal, kind: 'account');
      validateId(refId, kind: 'content-ref');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'invalid id');
    }
    if (!hidden) {
      await _database.execute(
        'DELETE FROM content_ref_hidden WHERE account_id = ? AND ref_id = ?',
        [principal, refId],
      );
      return Ok(<String, Object?>{'refId': refId, 'hidden': false});
    }
    final result = await _database.transaction<Result<void>>((tx) async {
      final ref = await _references.refByIdInTransaction(tx, refId);
      if (ref == null) return err(FailureCode.notFound, 'not visible');
      final decision = await _references.evaluateRefInTransaction(
        tx,
        principal,
        ref,
        purpose: 'hide',
      );
      if (!decision.visible) return err(FailureCode.notFound, 'not visible');
      await tx.execute(
        'INSERT INTO content_ref_hidden'
        '(account_id, ref_id, hidden_revision, hidden_at) '
        'VALUES (?, ?, ?, ?) '
        'ON CONFLICT(account_id, ref_id) DO UPDATE SET '
        'hidden_revision = excluded.hidden_revision, '
        'hidden_at = excluded.hidden_at',
        [principal, refId, ref.revision, _now()],
      );
      return const Ok<void>(null);
    });
    if (result.isErr) return Err(result.failureOrNull!);
    return Ok(<String, Object?>{'refId': refId, 'hidden': true});
  }

  // ---------------------------------------------------------------------------
  // Single-reference revoke
  // ---------------------------------------------------------------------------

  /// Revoke exactly one reference through its source authority.
  ///
  /// [expectedRevision] must match the current reference revision; a moved
  /// source returns `conflict` so the caller re-reads. The source operation,
  /// reference state and revision change commit in the source transaction; the
  /// attachment row and bytes are never deleted here (A4 reclaims them once no
  /// active reference and no hold remain).
  Future<Result<Map<String, Object?>>> revoke({
    required String principal,
    required String refId,
    required int expectedRevision,
  }) async {
    try {
      validateId(principal, kind: 'account');
      validateId(refId, kind: 'content-ref');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'invalid id');
    }
    if (expectedRevision < 1) {
      return err(FailureCode.invalidArgument, 'invalid expectedRevision');
    }
    final decision = await _references.decide(
      principal: principal,
      refId: refId,
      purpose: 'revoke',
    );
    if (!decision.visible) {
      return err(FailureCode.notFound, 'not visible');
    }
    final ref = decision.resolved!.ref;
    if (ref == null || ref.state != ContentRefState.active) {
      return err(FailureCode.notFound, 'not visible');
    }
    if (ref.revision != expectedRevision) {
      return err(FailureCode.conflict, 'reference revision mismatch');
    }

    Result<void> outcome;
    switch (ref.sourceKind) {
      case ContentRefKind.message:
        final revoke = _revokeMessage;
        if (revoke == null) {
          return err(FailureCode.unavailable, 'revoke unavailable');
        }
        outcome = await revoke(
          accountId: principal,
          conversationId: ref.scopeId,
          sourceId: ref.sourceId,
          expectedRevision: expectedRevision,
        );
      case ContentRefKind.groupFile:
        final revoke = _revokeGroupFile;
        if (revoke == null) {
          return err(FailureCode.unavailable, 'revoke unavailable');
        }
        outcome = await revoke(
          accountId: principal,
          conversationId: ref.scopeId,
          sourceId: ref.sourceId,
          expectedRevision: expectedRevision,
        );
      case ContentRefKind.groupAlbum:
        final revoke = _revokeGroupAlbum;
        if (revoke == null) {
          return err(FailureCode.unavailable, 'revoke unavailable');
        }
        outcome = await revoke(
          accountId: principal,
          conversationId: ref.scopeId,
          sourceId: ref.sourceId,
          expectedRevision: expectedRevision,
        );
      case ContentRefKind.moment:
        final revoke = _revokeMoment;
        if (revoke == null) {
          return err(FailureCode.unavailable, 'revoke unavailable');
        }
        outcome = await revoke(
          accountId: principal,
          momentId: ref.sourceId,
          expectedRevision: expectedRevision,
        );
      case ContentRefKind.generatedImage:
        outcome = await _revokeGeneratedImage(
          principal,
          ref,
          expectedRevision,
        );
      case ContentRefKind.agentArtifact:
        outcome = await _revokeAgentArtifact(principal, ref, expectedRevision);
      default:
        return err(FailureCode.notFound, 'not visible');
    }
    if (outcome.isErr) return Err(outcome.failureOrNull!);

    final rows = await _database.query(
      'SELECT state, revision FROM content_refs WHERE ref_id = ?',
      [refId],
    );
    if (rows.isEmpty) {
      return err(FailureCode.notFound, 'not visible');
    }
    final state = rows.single['state'] as String;
    final revision = rows.single['revision'] as int;
    await _recordRevokeAudit(principal, ref, state, revision);
    return Ok(<String, Object?>{
      'refId': ref.refId,
      'sourceKind': ref.sourceKind,
      'sourceId': ref.sourceId,
      'state': state,
      'revision': revision,
    });
  }

  /// Owner-only generated-image reference: no source delete API exists and a
  /// completed generation is never re-indexed (`status='generating'` guard), so
  /// marking this reference revoked with a revision bump is durable.
  Future<Result<void>> _revokeGeneratedImage(
    String principal,
    ContentRef ref,
    int expectedRevision,
  ) => _database.transaction((tx) async {
    final current = await _references.refByIdInTransaction(tx, ref.refId);
    if (current == null || current.state != ContentRefState.active) {
      return err(FailureCode.notFound, 'not visible');
    }
    if (current.revision != expectedRevision) {
      return err(FailureCode.conflict, 'reference revision mismatch');
    }
    final rows = await tx.query(
      'SELECT owner_id, status, attachment_id FROM image_generations WHERE id = ?',
      [current.sourceId],
    );
    if (rows.isEmpty) return err(FailureCode.notFound, 'not visible');
    final row = rows.single;
    if (row['owner_id'] != principal ||
        row['status'] != 'completed' ||
        row['attachment_id'] != current.attachmentId) {
      return err(FailureCode.notFound, 'not visible');
    }
    await tx.execute(
      "UPDATE content_refs SET state = 'revoked', revision = revision + 1, "
      'updated_at = ? WHERE ref_id = ? AND revision = ?',
      [_now(), current.refId, expectedRevision],
    );
    return const Ok<void>(null);
  });

  /// Owner-only agent artifact: remove the owner's library row and retire this
  /// reference, but keep the immutable attachment row/blob so other legitimate
  /// references (for example a delivered message) stay usable.
  Future<Result<void>> _revokeAgentArtifact(
    String principal,
    ContentRef ref,
    int expectedRevision,
  ) => _database.transaction((tx) async {
    final current = await _references.refByIdInTransaction(tx, ref.refId);
    if (current == null || current.state != ContentRefState.active) {
      return err(FailureCode.notFound, 'not visible');
    }
    if (current.revision != expectedRevision) {
      return err(FailureCode.conflict, 'reference revision mismatch');
    }
    if (current.scopeId != principal) {
      return err(FailureCode.notFound, 'not visible');
    }
    final files = await tx.query(
      'SELECT 1 FROM owner_files WHERE owner_id = ? AND attachment_id = ?',
      [principal, current.attachmentId],
    );
    if (files.isEmpty) return err(FailureCode.notFound, 'not visible');
    final attachment = await tx.query(
      'SELECT owner_account_id FROM attachments WHERE id = ?',
      [current.attachmentId],
    );
    if (attachment.isEmpty ||
        attachment.single['owner_account_id'] != principal) {
      return err(FailureCode.notFound, 'not visible');
    }
    await tx.execute(
      'DELETE FROM owner_files WHERE owner_id = ? AND attachment_id = ?',
      [principal, current.attachmentId],
    );
    await tx.execute(
      "UPDATE content_refs SET state = 'deleted', revision = revision + 1, "
      'updated_at = ? WHERE ref_id = ? AND revision = ?',
      [_now(), current.refId, expectedRevision],
    );
    return const Ok<void>(null);
  });

  Future<void> _recordRevokeAudit(
    String principal,
    ContentRef ref,
    String state,
    int revision,
  ) async {
    final audit = _audit;
    if (audit == null) return;
    try {
      await audit.record(
        AuditEntry(
          at: _clock.now(),
          actorId: principal,
          action: 'content_ref.revoke',
          targetKind: 'content_ref',
          targetId: ref.refId,
          meta: {
            'sourceKind': ref.sourceKind,
            'sourceId': ref.sourceId,
            'scopeId': ref.scopeId,
            'state': state,
            'revision': revision,
          },
        ),
      );
    } catch (_) {
      // The source mutation already committed; audit failure is non-fatal and
      // never changes the revoke result.
    }
  }
}

typedef _ScanResult = ({
  List<Map<String, Object?>> items,
  List<({int us, String kind, String refId})> positions,
});
