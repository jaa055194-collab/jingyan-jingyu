/// R3/A1 content reference index and unified visibility decision.
///
/// Every readable content object (`attachments` row) is reached through one or
/// more *references*: a message attachment slot, a group file, a group album
/// item, a moment image, a generated image, or an agent artifact. The index
/// records where a content object is referenced from and the source's own
/// lifecycle state; it deliberately does **not** cache who may read it.
///
/// Every decision re-reads live evidence inside one transaction: current
/// membership and history floor for conversations, current group membership and
/// joined-at floor for group media, current friendship/block visibility for
/// moments, owner/AI ownership for generated images, owner binding for agent
/// artifacts, source-row validity (not recalled, deleted, pending or flash),
/// and the attachment row itself. Missing evidence is a uniform not-found.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../storage/cipher.dart';
import '../storage/database.dart';
import 'content_download.dart';
import 'group_media_access.dart';

/// Reference source kinds. Values are part of the persisted schema CHECK.
abstract final class ContentRefKind {
  static const String message = 'message';
  static const String groupFile = 'group_file';
  static const String groupAlbum = 'group_album';
  static const String moment = 'moment';
  static const String generatedImage = 'generated_image';
  static const String agentArtifact = 'agent_artifact';

  static const List<String> all = [
    message,
    groupFile,
    groupAlbum,
    moment,
    generatedImage,
    agentArtifact,
  ];
}

/// Source lifecycle states. Audience is never stored here.
abstract final class ContentRefState {
  static const String active = 'active';
  static const String pending = 'pending';
  static const String revoked = 'revoked';
  static const String deleted = 'deleted';
  static const String superseded = 'superseded';

  static const List<String> all = [
    active,
    pending,
    revoked,
    deleted,
    superseded,
  ];
}

/// Upgrade-name prefix registered with B1's [StorageUpgrader]. While any
/// registered `content_refs.*` upgrade is not cut over (pre-cutover or rolled
/// back), read surfaces fall back to the legacy per-source authorization path
/// while explicit revocations/deletions recorded in the index still win.
const String contentRefUpgradePrefix = 'content_refs.';

/// One reference row.
final class ContentRef {
  const ContentRef({
    required this.refId,
    required this.sourceKind,
    required this.sourceId,
    required this.slot,
    required this.attachmentId,
    required this.scopeId,
    required this.sourceSeq,
    required this.revision,
    required this.state,
    required this.createdAt,
    required this.updatedAt,
  });

  final String refId;
  final String sourceKind;
  final String sourceId;
  final String slot;
  final String attachmentId;

  /// Sharing container: conversation id for message/group sources, author or
  /// owner account id for moments, generated images and agent artifacts.
  final String scopeId;
  final int? sourceSeq;

  /// Reference revision. Starts at 1 and increases whenever the slot's content
  /// or lifecycle state changes; backfill never lowers it.
  final int revision;
  final String state;
  final String createdAt;
  final String updatedAt;

  factory ContentRef.fromRow(Map<String, Object?> row) => ContentRef(
    refId: row['ref_id']! as String,
    sourceKind: row['source_kind']! as String,
    sourceId: row['source_id']! as String,
    slot: row['slot']! as String,
    attachmentId: row['attachment_id']! as String,
    scopeId: row['scope_id']! as String,
    sourceSeq: row['source_seq'] as int?,
    revision: row['revision']! as int,
    state: row['state']! as String,
    createdAt: row['created_at']! as String,
    updatedAt: row['updated_at']! as String,
  );

  ContentRef copyWith({String? state, int? revision, String? updatedAt}) =>
      ContentRef(
        refId: refId,
        sourceKind: sourceKind,
        sourceId: sourceId,
        slot: slot,
        attachmentId: attachmentId,
        scopeId: scopeId,
        sourceSeq: sourceSeq,
        revision: revision ?? this.revision,
        state: state ?? this.state,
        createdAt: createdAt,
        updatedAt: updatedAt ?? this.updatedAt,
      );

  Map<String, Object?> toJson() => {
    'refId': refId,
    'sourceKind': sourceKind,
    'sourceId': sourceId,
    'slot': slot,
    'attachmentId': attachmentId,
    'scopeId': scopeId,
    'sourceSeq': sourceSeq,
    'revision': revision,
    'state': state,
    'createdAt': createdAt,
  };
}

/// A visible reference plus the content metadata needed by read surfaces.
///
/// Never contains a storage path; byte readers resolve `attachmentId` inside
/// the storage layer with their existing bounded, SHA-verified reads.
final class ResolvedContentRef {
  const ResolvedContentRef({
    required this.ref,
    required this.attachment,
    this.senderId,
    this.messageKind,
    this.legacy = false,
  });

  final ContentRef? ref;
  final Map<String, Object?> attachment;

  /// Sender of a message-scoped reference, used by the message byte readers.
  final String? senderId;

  /// Wire kind of the source message (`image`, `audio`, ...), so message-scoped
  /// byte routes can keep enforcing their per-kind contract (an image route
  /// never serves an audio message's attachment and vice versa).
  final String? messageKind;

  /// True when decided through the legacy per-source path (pre-cutover or
  /// after read-switch rollback) rather than an indexed reference.
  final bool legacy;

  /// Immutable content version of the underlying attachment object. Attachments
  /// are never rewritten: replacement creates a new attachment id.
  static const int attachmentContentVersion = 1;

  /// Version a downloader must present for this visible content. It is the
  /// reference revision, so editing a slot to another attachment invalidates
  /// in-flight reads and prevents resuming one object's bytes into another's.
  int get contentVersion => ref?.revision ?? attachmentContentVersion;

  String get attachmentId => attachment['id']! as String;
  String get ownerAccountId => attachment['owner_account_id']! as String;
  String? get conversationId => attachment['conversation_id'] as String?;
  String get kind => attachment['kind']! as String;
  String get mime => attachment['mime']! as String;
  int get size => attachment['size']! as int;
  String get sha256 => attachment['sha256']! as String;
}

/// Outcome of one visibility decision, including a machine-readable reason for
/// backfill reconciliation and shadow comparison. Reasons never include
/// private content.
final class RefDecision {
  const RefDecision.visible(
    ResolvedContentRef resolved, {
    this.reason = 'visible',
  }) : resolved = resolved;

  const RefDecision.denied(this.reason) : resolved = null;

  final ResolvedContentRef? resolved;
  final String reason;

  bool get visible => resolved != null;
}

/// Callback evaluating a message conversation history floor inside [tx].
/// Returns null when the account may not read the conversation.
typedef RefHistoryFloorInTx =
    Future<int?> Function(Tx tx, String accountId, String conversationId);

/// Callback evaluating moment visibility inside [tx]. Returns the visible
/// moment row or null.
typedef RefMomentVisibleInTx =
    Future<Map<String, Object?>?> Function(
      Tx tx,
      String viewerAccountId,
      String momentId,
    );

/// R3/A4 object lifecycle gate port (implemented by the lifecycle reclaim
/// service). Reads deny expired / deleting / deleted objects; binding a new
/// active reference to such an object is refused so a reclaim claim and a new
/// reference can never both win.
abstract interface class AttachmentLifecycleGate {
  /// Private-content-free denial reason (`expired`, `deleting`,
  /// `content_missing`), or null when the read may proceed.
  Future<String?> denyReasonInTransaction(
    Tx tx, {
    required String attachmentId,
    required String purpose,
    DateTime? at,
  });

  /// Throws [AttachmentNotBindable] when no new reference may bind the object.
  Future<void> assertBindableInTransaction(
    Tx tx, {
    required String attachmentId,
    DateTime? at,
  });
}

/// Raised when a write tries to bind a new active reference to an object that
/// is expired, being deleted or already deleted.
class AttachmentNotBindable implements Exception {
  const AttachmentNotBindable(this.reason);

  final String reason;

  @override
  String toString() => 'AttachmentNotBindable($reason)';
}

/// Reference index writer and unified visibility resolver.
class ContentReferenceService {
  ContentReferenceService({
    required Database database,
    required ColumnCipher cipher,
    Clock clock = const SystemClock(),
    RefHistoryFloorInTx? firstVisibleSeqInTransaction,
    Future<bool> Function(String accountId, String conversationId)? canRead,
    RefMomentVisibleInTx? momentVisibleInTransaction,
  }) : _database = database,
       _cipher = cipher,
       _clock = clock,
       _historyFloor = firstVisibleSeqInTransaction,
       _canRead = canRead,
       _momentVisible = momentVisibleInTransaction;

  final Database _database;
  final ColumnCipher _cipher;
  final Clock _clock;
  RefHistoryFloorInTx? _historyFloor;
  Future<bool> Function(String accountId, String conversationId)? _canRead;
  RefMomentVisibleInTx? _momentVisible;

  /// R3/A4 lifecycle gate. The composition root wires the reclaim service
  /// after the lifecycle module is composed; null keeps pre-A4 behavior.
  AttachmentLifecycleGate? lifecycleGate;

  /// Late composition hook: membership and moment services are built after the
  /// attachment service, so the composition root wires these callbacks once.
  void configure({
    RefHistoryFloorInTx? firstVisibleSeqInTransaction,
    Future<bool> Function(String accountId, String conversationId)? canRead,
    RefMomentVisibleInTx? momentVisibleInTransaction,
  }) {
    if (firstVisibleSeqInTransaction != null) {
      _historyFloor = firstVisibleSeqInTransaction;
    }
    if (canRead != null) _canRead = canRead;
    if (momentVisibleInTransaction != null) {
      _momentVisible = momentVisibleInTransaction;
    }
  }

  static const String _messageSlot = messageAttachmentSlot;
  static const String _contentSlot = 'content';

  /// Slot of the single attachment referenced by a chat message body.
  ///
  /// Public so read models that never index content can still name the slot
  /// when asking this service for a unified decision (`message` source).
  static const String messageAttachmentSlot = 'attachment';

  // ---------------------------------------------------------------------------
  // Stable identifiers
  // ---------------------------------------------------------------------------

  /// Deterministic, URL-safe reference id for one source slot. Re-running a
  /// write or backfill produces the same id, so idempotent replay and cursor
  /// restarts never duplicate references. 24 bytes of SHA-256 (192 bits) keep
  /// collisions infeasible while staying inside `validateId` (<= 64 chars).
  static String refIdFor(String sourceKind, String sourceId, String slot) {
    final digest = sha256.convert(
      utf8.encode('content-ref\u0000$sourceKind\u0000$sourceId\u0000$slot'),
    );
    final encoded = base64Url
        .encode(digest.bytes.sublist(0, 24))
        .replaceAll('=', '');
    return 'ref_$encoded';
  }

  String _now() => _clock.now().toUtc().toIso8601String();

  // ---------------------------------------------------------------------------
  // Write API (callers own the transaction and call inside it)
  // ---------------------------------------------------------------------------

  Future<ContentRef?> refForInTransaction(
    Tx tx,
    String sourceKind,
    String sourceId, {
    String slot = _contentSlot,
  }) async {
    final rows = await tx.query(
      'SELECT * FROM content_refs WHERE source_kind = ? AND source_id = ? AND slot = ?',
      [sourceKind, sourceId, slot],
    );
    return rows.isEmpty ? null : ContentRef.fromRow(rows.single);
  }

  Future<ContentRef?> refByIdInTransaction(Tx tx, String refId) async {
    final rows = await tx.query('SELECT * FROM content_refs WHERE ref_id = ?', [
      refId,
    ]);
    return rows.isEmpty ? null : ContentRef.fromRow(rows.single);
  }

  /// R3/A3: integer microsecond ordering key derived from the reference's
  /// creation time. Text ISO timestamps (`...123Z` vs `...123001Z`) do not sort
  /// correctly, so listing orders by this value.
  static int createdAtUsOf(String createdAt) {
    final parsed = DateTime.tryParse(createdAt);
    if (parsed == null) return 0;
    return parsed.toUtc().microsecondsSinceEpoch;
  }

  /// R3/A3: evaluate one already-loaded reference with the same live per-source
  /// evidence as [decide], inside the caller's transaction. Used by the
  /// reference-paginated "my attachments" query so it can scan candidates in
  /// batches and skip denied rows without opening nested transactions.
  Future<RefDecision> evaluateRefInTransaction(
    Tx tx,
    String principal,
    ContentRef ref, {
    String purpose = 'list',
  }) => _evaluateRef(tx, principal, ref, purpose);

  /// R3/A3: optimistic-concurrency guard used by each source's revoke operation
  /// inside its own write transaction. A missing reference or a different
  /// revision returns conflict so the caller re-reads instead of mutating a
  /// stale target.
  Future<Result<ContentRef>> assertRefRevisionInTransaction(
    Tx tx, {
    required String sourceKind,
    required String sourceId,
    String slot = _contentSlot,
    required int expectedRevision,
  }) async {
    final ref = await refForInTransaction(
      tx,
      sourceKind,
      sourceId,
      slot: slot,
    );
    if (ref == null) {
      return err(FailureCode.conflict, 'reference revision mismatch');
    }
    if (ref.revision != expectedRevision) {
      return err(FailureCode.conflict, 'reference revision mismatch');
    }
    return Ok(ref);
  }

  /// Transactional write-path maintenance for one source slot.
  ///
  /// - Same content, scope, sequence and active state: no-op (keeps revision).
  /// - Content or lifecycle change: bumps revision and updates in place, so the
  ///   stable `ref_id` is preserved.
  /// - A slot that drops its attachment becomes `superseded`; a recalled
  ///   message or flash message becomes `revoked` and is never indexed.
  Future<ContentRef> putRefInTransaction(
    Tx tx, {
    required String sourceKind,
    required String sourceId,
    String slot = _contentSlot,
    required String attachmentId,
    required String scopeId,
    int? sourceSeq,
    String state = ContentRefState.active,
    DateTime? createdAt,
  }) async {
    final now = _now();
    final existing = await refForInTransaction(
      tx,
      sourceKind,
      sourceId,
      slot: slot,
    );
    // R3/A4: a write that newly binds or replaces an active reference must not
    // attach to an expired / deleting / deleted object. Lifecycle-only changes
    // (revoke, supersede, idempotent reindex of the same active object) stay
    // allowed so recalls and edits never break.
    if (state == ContentRefState.active &&
        (existing == null ||
            existing.attachmentId != attachmentId ||
            existing.state != ContentRefState.active)) {
      await lifecycleGate?.assertBindableInTransaction(
        tx,
        attachmentId: attachmentId,
      );
    }
    if (existing != null &&
        existing.attachmentId == attachmentId &&
        existing.scopeId == scopeId &&
        existing.sourceSeq == sourceSeq &&
        existing.state == state) {
      return existing;
    }
    final revision = existing == null ? 1 : existing.revision + 1;
    final created =
        existing?.createdAt ??
        (createdAt ?? _clock.now()).toUtc().toIso8601String();
    final ref = ContentRef(
      refId: existing?.refId ?? refIdFor(sourceKind, sourceId, slot),
      sourceKind: sourceKind,
      sourceId: sourceId,
      slot: slot,
      attachmentId: attachmentId,
      scopeId: scopeId,
      sourceSeq: sourceSeq,
      revision: revision,
      state: state,
      createdAt: created,
      updatedAt: now,
    );
    await _writeRef(tx, ref, replace: existing != null);
    return ref;
  }

  Future<void> _writeRef(Tx tx, ContentRef ref, {required bool replace}) async {
    if (!replace) {
      await tx.execute(
        'INSERT INTO content_refs(ref_id, source_kind, source_id, slot, '
        'attachment_id, scope_id, source_seq, revision, state, created_at, '
        'updated_at, created_at_us) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?) '
        'ON CONFLICT(source_kind, source_id, slot) DO NOTHING',
        [
          ref.refId,
          ref.sourceKind,
          ref.sourceId,
          ref.slot,
          ref.attachmentId,
          ref.scopeId,
          ref.sourceSeq,
          ref.revision,
          ref.state,
          ref.createdAt,
          ref.updatedAt,
          createdAtUsOf(ref.createdAt),
        ],
      );
      return;
    }
    await tx.execute(
      'UPDATE content_refs SET attachment_id = ?, scope_id = ?, source_seq = ?, '
      'revision = ?, state = ?, updated_at = ? '
      'WHERE source_kind = ? AND source_id = ? AND slot = ?',
      [
        ref.attachmentId,
        ref.scopeId,
        ref.sourceSeq,
        ref.revision,
        ref.state,
        ref.updatedAt,
        ref.sourceKind,
        ref.sourceId,
        ref.slot,
      ],
    );
  }

  /// Idempotent backfill insert: inserts only when no row exists for the source
  /// slot. It never overwrites a newer revision, never revives a revoked,
  /// deleted or superseded reference, and never changes an existing active row.
  /// Returns true when a new row was inserted.
  Future<bool> insertBackfillRefInTransaction(
    Tx tx, {
    required String sourceKind,
    required String sourceId,
    String slot = _contentSlot,
    required String attachmentId,
    required String scopeId,
    int? sourceSeq,
    required String createdAt,
    String state = ContentRefState.active,
  }) async {
    final existing = await refForInTransaction(
      tx,
      sourceKind,
      sourceId,
      slot: slot,
    );
    if (existing != null) return false;
    final ref = ContentRef(
      refId: refIdFor(sourceKind, sourceId, slot),
      sourceKind: sourceKind,
      sourceId: sourceId,
      slot: slot,
      attachmentId: attachmentId,
      scopeId: scopeId,
      sourceSeq: sourceSeq,
      revision: 1,
      state: state,
      createdAt: createdAt,
      updatedAt: _now(),
    );
    await tx.execute(
      'INSERT INTO content_refs(ref_id, source_kind, source_id, slot, '
      'attachment_id, scope_id, source_seq, revision, state, created_at, '
      'updated_at, created_at_us) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(source_kind, source_id, slot) DO NOTHING',
      [
        ref.refId,
        ref.sourceKind,
        ref.sourceId,
        ref.slot,
        ref.attachmentId,
        ref.scopeId,
        ref.sourceSeq,
        ref.revision,
        ref.state,
        ref.createdAt,
        ref.updatedAt,
        createdAtUsOf(ref.createdAt),
      ],
    );
    return true;
  }

  /// Marks one source (all slots, or one slot) with a terminal/transitional
  /// state. No-op when the source was never indexed. Revision is bumped so a
  /// later backfill can tell the row changed.
  Future<int> markSourceStateInTransaction(
    Tx tx,
    String sourceKind,
    String sourceId,
    String state, {
    String? slot,
  }) async {
    final now = _now();
    if (slot == null) {
      return tx.execute(
        'UPDATE content_refs SET state = ?, revision = revision + 1, '
        'updated_at = ? WHERE source_kind = ? AND source_id = ? '
        'AND state != ?',
        [state, now, sourceKind, sourceId, state],
      );
    }
    return tx.execute(
      'UPDATE content_refs SET state = ?, revision = revision + 1, '
      'updated_at = ? WHERE source_kind = ? AND source_id = ? AND slot = ? '
      'AND state != ?',
      [state, now, sourceKind, sourceId, slot, state],
    );
  }

  /// Marks every still-live reference to a deleted content object as deleted.
  /// Called from the single attachment deletion path so revocations survive
  /// rollback and can never be resurrected by backfill.
  Future<int> markAttachmentDeletedInTransaction(
    Tx tx,
    String attachmentId,
  ) async {
    final now = _now();
    return tx.execute(
      "UPDATE content_refs SET state = 'deleted', revision = revision + 1, "
      "updated_at = ? WHERE attachment_id = ? AND state IN ('active','pending')",
      [now, attachmentId],
    );
  }

  /// Transactional reference maintenance for one message row. Called by the
  /// message store inside the same transaction as append, edit and recall.
  Future<void> reindexMessageInTransaction(
    Tx tx, {
    required String messageId,
    required String conversationId,
    required int seq,
    required String senderId,
    required String kindWire,
    required Map<String, Object?> body,
    required int revision,
    required DateTime sentAt,
    bool recalled = false,
  }) async {
    final existing = await refForInTransaction(
      tx,
      ContentRefKind.message,
      messageId,
      slot: _messageSlot,
    );
    if (recalled || body['recalled'] == true) {
      if (existing != null && existing.state != ContentRefState.revoked) {
        await markSourceStateInTransaction(
          tx,
          ContentRefKind.message,
          messageId,
          ContentRefState.revoked,
          slot: _messageSlot,
        );
      }
      return;
    }
    // Flash photos are single-view, self-destructing content: they never enter
    // the persistent reference index.
    if (kindWire == MessageKind.flash.wire) {
      if (existing != null && existing.state != ContentRefState.revoked) {
        await markSourceStateInTransaction(
          tx,
          ContentRefKind.message,
          messageId,
          ContentRefState.revoked,
          slot: _messageSlot,
        );
      }
      return;
    }
    final attachmentId = body['attachmentId'];
    if (attachmentId is! String || attachmentId.isEmpty) {
      if (existing != null && existing.state == ContentRefState.active) {
        await markSourceStateInTransaction(
          tx,
          ContentRefKind.message,
          messageId,
          ContentRefState.superseded,
          slot: _messageSlot,
        );
      }
      return;
    }
    await putRefInTransaction(
      tx,
      sourceKind: ContentRefKind.message,
      sourceId: messageId,
      slot: _messageSlot,
      attachmentId: attachmentId,
      scopeId: conversationId,
      sourceSeq: seq,
      createdAt: sentAt,
    );
  }

  // ---------------------------------------------------------------------------
  // Read API
  // ---------------------------------------------------------------------------

  /// Whether readers use the indexed unified decision for this transaction.
  ///
  /// - No `content_refs.*` upgrade registered (fresh database, or A1 before
  ///   backfill registration): unified. Only indexed references are provable.
  /// - Any registered upgrade that has not been rolled back (pending, running,
  ///   backfilled, verified or rolled-back only partially): unified. Rows not
  ///   yet proven by the index stay hidden instead of falling back to the
  ///   weaker legacy checks.
  /// - Every registered upgrade explicitly rolled back (`rollbackAll`): legacy
  ///   per-source fallback for source-scoped reads, lists, search and export.
  ///   Recorded revocations/deletions still deny, and the retired raw-detail
  ///   route never falls back.
  Future<bool> unifiedReadsEnabledInTransaction(Tx tx) async {
    final tables = await tx.query(
      "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'storage_upgrades'",
    );
    if (tables.isEmpty) return true;
    final rows = await tx.query(
      'SELECT status FROM storage_upgrades WHERE name LIKE ?',
      ['$contentRefUpgradePrefix%'],
    );
    if (rows.isEmpty) return true;
    return !rows.every((row) => row['status'] == 'rolled_back');
  }

  Future<bool> unifiedReadsEnabled() =>
      _database.transaction(unifiedReadsEnabledInTransaction);

  /// Resolve one reference id for [principal].
  Future<Result<ResolvedContentRef>> resolve({
    required String principal,
    required String refId,
    String purpose = 'preview',
  }) async {
    final decision = await decide(
      principal: principal,
      refId: refId,
      purpose: purpose,
    );
    return decision.visible
        ? Ok(decision.resolved!)
        : err(FailureCode.notFound, 'not visible');
  }

  /// Resolve one source slot for [principal]. Source-scoped read routes use
  /// this so pre-cutover/rolled-back reads can still evaluate the legacy
  /// per-source authority without an index row.
  Future<Result<ResolvedContentRef>> resolveSource({
    required String principal,
    required String sourceKind,
    required String sourceId,
    String slot = _contentSlot,
    String purpose = 'preview',
  }) async {
    final decision = await decideSource(
      principal: principal,
      sourceKind: sourceKind,
      sourceId: sourceId,
      slot: slot,
      purpose: purpose,
    );
    return decision.visible
        ? Ok(decision.resolved!)
        : err(FailureCode.notFound, 'not visible');
  }

  Future<Result<ResolvedContentRef>> resolveSourceInTransaction(
    Tx tx, {
    required String principal,
    required String sourceKind,
    required String sourceId,
    String slot = _contentSlot,
    String purpose = 'preview',
  }) async {
    final decision = await decideSourceInTransaction(
      tx,
      principal: principal,
      sourceKind: sourceKind,
      sourceId: sourceId,
      slot: slot,
      purpose: purpose,
    );
    return decision.visible
        ? Ok(decision.resolved!)
        : err(FailureCode.notFound, 'not visible');
  }

  /// Resolve a raw attachment id (old detail route). Requires at least one
  /// currently visible reference in every read mode: the retired raw-detail
  /// route never falls back to owner-or-conversation-reader checks, so an
  /// unindexed/pending/recalled/flash object is a uniform 404.
  Future<Result<ResolvedContentRef>> resolveAttachment({
    required String principal,
    required String attachmentId,
    String purpose = 'detail',
  }) async {
    final decision = await decideAttachment(
      principal: principal,
      attachmentId: attachmentId,
      purpose: purpose,
    );
    return decision.visible
        ? Ok(decision.resolved!)
        : err(FailureCode.notFound, 'not visible');
  }

  /// Visible attachment ids for [principal], used by lists, search, export and
  /// AI reference consumers. Returns null when reads are in legacy mode so the
  /// caller keeps its previous per-source filtering; unified mode returns the
  /// exact set (possibly empty).
  Future<Set<String>?> visibleAttachmentIds(
    String principal, {
    String? ownerAccountId,
    String purpose = 'list',
  }) => _database.transaction((tx) async {
    if (!await unifiedReadsEnabledInTransaction(tx)) return null;
    final rows = ownerAccountId == null
        ? await tx.query(
            'SELECT r.* FROM content_refs r '
            'JOIN attachments a ON a.id = r.attachment_id '
            'ORDER BY r.ref_id',
          )
        : await tx.query(
            'SELECT r.* FROM content_refs r '
            'JOIN attachments a ON a.id = r.attachment_id '
            'WHERE a.owner_account_id = ? ORDER BY r.ref_id',
            [ownerAccountId],
          );
    if (rows.length > _maxScanRefs) {
      throw StateError('content reference scan limit exceeded');
    }
    final visible = <String>{};
    for (final row in rows) {
      final ref = ContentRef.fromRow(row);
      if (ref.state != ContentRefState.active) continue;
      final decision = await _evaluateRef(tx, principal, ref, purpose);
      if (decision.visible) visible.add(ref.attachmentId);
    }
    return visible;
  });

  static const int _maxScanRefs = 100000;

  /// Full decision with a private-content-free reason code, for reconciliation
  /// and shadow comparison.
  Future<RefDecision> decide({
    required String principal,
    required String refId,
    String purpose = 'preview',
  }) => _database.transaction((tx) async {
    final ref = await refByIdInTransaction(tx, refId);
    if (ref == null) {
      return const RefDecision.denied('no_ref');
    }
    return _evaluateRef(tx, principal, ref, purpose);
  });

  Future<RefDecision> decideSource({
    required String principal,
    required String sourceKind,
    required String sourceId,
    String slot = _contentSlot,
    String purpose = 'preview',
  }) => _database.transaction(
    (tx) => decideSourceInTransaction(
      tx,
      principal: principal,
      sourceKind: sourceKind,
      sourceId: sourceId,
      slot: slot,
      purpose: purpose,
    ),
  );

  /// Evaluates the pre-A1 per-source authorization path directly, ignoring the
  /// reference index. Used only by backfill shadow comparison and tests; read
  /// paths never call this except through the explicit rollback fallback.
  Future<RefDecision> legacyDecideSource({
    required String principal,
    required String sourceKind,
    required String sourceId,
    String slot = _contentSlot,
    String purpose = 'shadow',
  }) => _database.transaction(
    (tx) => _legacySourceDecision(
      tx,
      principal: principal,
      sourceKind: sourceKind,
      sourceId: sourceId,
      slot: slot,
      purpose: purpose,
    ),
  );

  Future<RefDecision> decideSourceInTransaction(
    Tx tx, {
    required String principal,
    required String sourceKind,
    required String sourceId,
    String slot = _contentSlot,
    String purpose = 'preview',
  }) async {
    final ref = await refForInTransaction(tx, sourceKind, sourceId, slot: slot);
    if (ref != null) {
      return _evaluateRef(tx, principal, ref, purpose);
    }
    if (await unifiedReadsEnabledInTransaction(tx)) {
      return const RefDecision.denied('no_ref');
    }
    return _legacySourceDecision(
      tx,
      principal: principal,
      sourceKind: sourceKind,
      sourceId: sourceId,
      slot: slot,
      purpose: purpose,
    );
  }

  Future<RefDecision> decideAttachment({
    required String principal,
    required String attachmentId,
    String purpose = 'detail',
  }) => _database.transaction((tx) async {
    final refs = await tx.query(
      'SELECT * FROM content_refs WHERE attachment_id = ? ORDER BY ref_id',
      [attachmentId],
    );
    for (final row in refs) {
      final ref = ContentRef.fromRow(row);
      if (ref.state != ContentRefState.active) continue;
      final decision = await _evaluateRef(tx, principal, ref, purpose);
      if (decision.visible) return decision;
    }
    // Revocations/deletions always win, and the retired raw-detail route never
    // falls back to the previous owner-or-conversation-reader rule: at least
    // one currently active, visible reference is required in every read mode.
    return RefDecision.denied(refs.isEmpty ? 'no_ref' : 'no_visible_ref');
  });

  // ---------------------------------------------------------------------------
  // Evidence evaluation
  // ---------------------------------------------------------------------------

  Future<RefDecision> _evaluateRef(
    Tx tx,
    String principal,
    ContentRef ref,
    String purpose,
  ) async {
    if (ref.state != ContentRefState.active) {
      return RefDecision.denied('state:${ref.state}');
    }
    final attachment = await _attachmentRow(tx, ref.attachmentId);
    if (attachment == null) {
      return const RefDecision.denied('content_missing');
    }
    final gate = lifecycleGate;
    if (gate != null) {
      final reason = await gate.denyReasonInTransaction(
        tx,
        attachmentId: ref.attachmentId,
        purpose: purpose,
      );
      if (reason != null) return RefDecision.denied(reason);
    }
    switch (ref.sourceKind) {
      case ContentRefKind.message:
        return _messageEvidence(tx, principal, ref, attachment);
      case ContentRefKind.groupFile:
        return _groupFileEvidence(tx, principal, ref, attachment);
      case ContentRefKind.groupAlbum:
        return _groupAlbumEvidence(tx, principal, ref, attachment);
      case ContentRefKind.moment:
        return _momentEvidence(tx, principal, ref, attachment);
      case ContentRefKind.generatedImage:
        return _generatedImageEvidence(tx, principal, ref, attachment);
      case ContentRefKind.agentArtifact:
        return _agentArtifactEvidence(tx, principal, ref, attachment);
      default:
        return const RefDecision.denied('unknown_source_kind');
    }
  }

  Future<RefDecision> _messageEvidence(
    Tx tx,
    String principal,
    ContentRef ref,
    Map<String, Object?> attachment,
  ) async {
    final rows = await tx.query('SELECT * FROM messages WHERE message_id = ?', [
      ref.sourceId,
    ]);
    if (rows.isEmpty) return const RefDecision.denied('source_missing');
    final row = rows.single;
    final conversationId = row['conversation_id'] as String;
    if (conversationId != ref.scopeId) {
      return const RefDecision.denied('scope_mismatch');
    }
    if (row['recalled_at'] != null) {
      return const RefDecision.denied('recalled');
    }
    final kindWire = row['kind'] as String;
    if (kindWire == MessageKind.flash.wire) {
      return const RefDecision.denied('flash');
    }
    final body = _decryptMessageBody(row);
    if (body == null) return const RefDecision.denied('undecodable');
    if (body['recalled'] == true) return const RefDecision.denied('recalled');
    if (body['attachmentId'] != ref.attachmentId) {
      return const RefDecision.denied('slot_changed');
    }
    final senderId = row['sender_id'] as String;
    // Original source grant: the attachment was uploaded by the message sender
    // into exactly this conversation (same rule as send-time assertSendable).
    if (attachment['owner_account_id'] != senderId ||
        attachment['conversation_id'] != conversationId) {
      return const RefDecision.denied('source_grant');
    }
    final floor = await _conversationFloor(tx, principal, conversationId);
    if (floor == null) return const RefDecision.denied('not_member');
    if ((row['seq']! as int) < floor) {
      return const RefDecision.denied('before_history');
    }
    return RefDecision.visible(
      ResolvedContentRef(
        ref: ref,
        attachment: attachment,
        senderId: senderId,
        messageKind: kindWire,
      ),
    );
  }

  Future<RefDecision> _groupFileEvidence(
    Tx tx,
    String principal,
    ContentRef ref,
    Map<String, Object?> attachment,
  ) async {
    final access = await groupMediaAccess(tx, principal, ref.scopeId);
    if (access == null) return const RefDecision.denied('not_member');
    final rows = await tx.query(
      'SELECT * FROM group_files WHERE id = ? AND conversation_id = ?',
      [ref.sourceId, ref.scopeId],
    );
    if (rows.isEmpty) return const RefDecision.denied('source_missing');
    final source = rows.single;
    if (source['attachment_id'] != ref.attachmentId) {
      return const RefDecision.denied('slot_changed');
    }
    final createdAt = source['created_at'];
    if (createdAt is! String || access.hidesIso(createdAt)) {
      return const RefDecision.denied('before_history');
    }
    // Original source grant: the uploader registered their own attachment in
    // this same group conversation (same rule as group-file registration).
    if (attachment['owner_account_id'] != source['uploader_id'] ||
        attachment['conversation_id'] != ref.scopeId) {
      return const RefDecision.denied('source_grant');
    }
    if (attachment['kind'] != 'file' &&
        attachment['kind'] != 'text' &&
        attachment['kind'] != 'video' &&
        attachment['kind'] != 'live2d') {
      return const RefDecision.denied('content_kind');
    }
    return RefDecision.visible(
      ResolvedContentRef(ref: ref, attachment: attachment),
    );
  }

  Future<RefDecision> _groupAlbumEvidence(
    Tx tx,
    String principal,
    ContentRef ref,
    Map<String, Object?> attachment,
  ) async {
    final access = await groupMediaAccess(tx, principal, ref.scopeId);
    if (access == null) return const RefDecision.denied('not_member');
    final rows = await tx.query(
      'SELECT * FROM group_album_items WHERE id = ? AND conversation_id = ?',
      [ref.sourceId, ref.scopeId],
    );
    if (rows.isEmpty) return const RefDecision.denied('source_missing');
    final source = rows.single;
    if (source['attachment_id'] != ref.attachmentId) {
      return const RefDecision.denied('slot_changed');
    }
    final createdAt = source['created_at'];
    if (createdAt is! String || access.hidesIso(createdAt)) {
      return const RefDecision.denied('before_history');
    }
    final mime = attachment['mime'];
    final size = attachment['size'];
    if (attachment['owner_account_id'] != source['uploader_id'] ||
        attachment['conversation_id'] != ref.scopeId) {
      return const RefDecision.denied('source_grant');
    }
    if (attachment['kind'] != 'image' ||
        mime is! String ||
        !_rasterImageMimes.contains(mime) ||
        size is! int ||
        size > _maxMomentImageBytes) {
      return const RefDecision.denied('content_kind');
    }
    return RefDecision.visible(
      ResolvedContentRef(ref: ref, attachment: attachment),
    );
  }

  Future<RefDecision> _momentEvidence(
    Tx tx,
    String principal,
    ContentRef ref,
    Map<String, Object?> attachment,
  ) async {
    final visible = _momentVisible;
    if (visible == null) {
      return const RefDecision.denied('moment_policy_absent');
    }
    final moment = await visible(tx, principal, ref.sourceId);
    if (moment == null) return const RefDecision.denied('not_visible');
    final authorId = moment['author_account_id'] as String;
    if (moment['attachment_id'] != ref.attachmentId) {
      return const RefDecision.denied('slot_changed');
    }
    if (attachment['owner_account_id'] != authorId ||
        attachment['kind'] != 'image' ||
        !_rasterImageMimes.contains(attachment['mime'])) {
      return const RefDecision.denied('source_grant');
    }
    return RefDecision.visible(
      ResolvedContentRef(ref: ref, attachment: attachment),
    );
  }

  Future<RefDecision> _generatedImageEvidence(
    Tx tx,
    String principal,
    ContentRef ref,
    Map<String, Object?> attachment,
  ) async {
    final rows = await tx.query(
      'SELECT * FROM image_generations WHERE id = ?',
      [ref.sourceId],
    );
    if (rows.isEmpty) return const RefDecision.denied('source_missing');
    final generation = rows.single;
    if (generation['status'] != 'completed' ||
        generation['attachment_id'] != ref.attachmentId) {
      return const RefDecision.denied('slot_changed');
    }
    if (generation['owner_id'] != principal) {
      return const RefDecision.denied('not_owner');
    }
    if (attachment['owner_account_id'] != principal ||
        attachment['kind'] != 'image' ||
        !_rasterImageMimes.contains(attachment['mime'])) {
      return const RefDecision.denied('source_grant');
    }
    return RefDecision.visible(
      ResolvedContentRef(ref: ref, attachment: attachment),
    );
  }

  Future<RefDecision> _agentArtifactEvidence(
    Tx tx,
    String principal,
    ContentRef ref,
    Map<String, Object?> attachment,
  ) async {
    final rows = await tx.query(
      'SELECT * FROM owner_files WHERE owner_id = ? AND attachment_id = ?',
      [principal, ref.attachmentId],
    );
    if (rows.isEmpty) return const RefDecision.denied('not_owner');
    if (ref.scopeId != principal ||
        attachment['owner_account_id'] != principal) {
      return const RefDecision.denied('source_grant');
    }
    return RefDecision.visible(
      ResolvedContentRef(ref: ref, attachment: attachment),
    );
  }

  // ---------------------------------------------------------------------------
  // Legacy per-source fallbacks (pre-cutover / after read-switch rollback).
  // Explicit revocations/deletions already recorded in the index still deny.
  // ---------------------------------------------------------------------------

  Future<RefDecision> _legacySourceDecision(
    Tx tx, {
    required String principal,
    required String sourceKind,
    required String sourceId,
    required String slot,
    required String purpose,
  }) async {
    final now = _clock.now().toUtc();
    switch (sourceKind) {
      case ContentRefKind.message:
        if (slot != _messageSlot) return const RefDecision.denied('no_ref');
        final rows = await tx.query(
          'SELECT * FROM messages WHERE message_id = ?',
          [sourceId],
        );
        if (rows.isEmpty) return const RefDecision.denied('source_missing');
        final row = rows.single;
        if (row['recalled_at'] != null) {
          return const RefDecision.denied('recalled');
        }
        if (row['kind'] == MessageKind.flash.wire) {
          return const RefDecision.denied('flash');
        }
        final body = _decryptMessageBody(row);
        if (body == null) return const RefDecision.denied('undecodable');
        if (body['recalled'] == true) {
          return const RefDecision.denied('recalled');
        }
        final attachmentId = body['attachmentId'];
        if (attachmentId is! String || attachmentId.isEmpty) {
          return const RefDecision.denied('no_attachment');
        }
        final attachment = await _attachmentRow(tx, attachmentId);
        if (attachment == null) {
          return const RefDecision.denied('content_missing');
        }
        final conversationId = row['conversation_id'] as String;
        final senderId = row['sender_id'] as String;
        if (attachment['owner_account_id'] != senderId ||
            attachment['conversation_id'] != conversationId) {
          return const RefDecision.denied('source_grant');
        }
        final floor = await _conversationFloor(tx, principal, conversationId);
        if (floor == null) return const RefDecision.denied('not_member');
        if ((row['seq']! as int) < floor) {
          return const RefDecision.denied('before_history');
        }
        return RefDecision.visible(
          ResolvedContentRef(
            ref: _syntheticRef(
              ContentRefKind.message,
              sourceId,
              slot,
              attachmentId,
              conversationId,
              sourceSeq: row['seq'] as int?,
              now: now,
            ),
            attachment: attachment,
            senderId: senderId,
            messageKind: row['kind'] as String,
            legacy: true,
          ),
        );
      case ContentRefKind.groupFile:
        // Source coordinates are (fileId, conversationId); a legacy caller
        // resolves by (sourceId, slot) where sourceId is the file id, so the
        // conversation is looked up from the live row.
        final rows = await tx.query('SELECT * FROM group_files WHERE id = ?', [
          sourceId,
        ]);
        if (rows.isEmpty) return const RefDecision.denied('source_missing');
        final source = rows.single;
        final conversationId = source['conversation_id'] as String;
        final access = await groupMediaAccess(tx, principal, conversationId);
        if (access == null) return const RefDecision.denied('not_member');
        final createdAt = source['created_at'];
        if (createdAt is! String || access.hidesIso(createdAt)) {
          return const RefDecision.denied('before_history');
        }
        final attachmentId = source['attachment_id'] as String;
        final attachment = await _attachmentRow(tx, attachmentId);
        if (attachment == null) {
          return const RefDecision.denied('content_missing');
        }
        return RefDecision.visible(
          ResolvedContentRef(
            ref: _syntheticRef(
              ContentRefKind.groupFile,
              sourceId,
              slot,
              attachmentId,
              conversationId,
              now: now,
            ),
            attachment: attachment,
            legacy: true,
          ),
        );
      case ContentRefKind.groupAlbum:
        final rows = await tx.query(
          'SELECT * FROM group_album_items WHERE id = ?',
          [sourceId],
        );
        if (rows.isEmpty) return const RefDecision.denied('source_missing');
        final source = rows.single;
        final conversationId = source['conversation_id'] as String;
        final access = await groupMediaAccess(tx, principal, conversationId);
        if (access == null) return const RefDecision.denied('not_member');
        final createdAt = source['created_at'];
        if (createdAt is! String || access.hidesIso(createdAt)) {
          return const RefDecision.denied('before_history');
        }
        final attachmentId = source['attachment_id'] as String;
        final attachment = await _attachmentRow(tx, attachmentId);
        if (attachment == null) {
          return const RefDecision.denied('content_missing');
        }
        return RefDecision.visible(
          ResolvedContentRef(
            ref: _syntheticRef(
              ContentRefKind.groupAlbum,
              sourceId,
              slot,
              attachmentId,
              conversationId,
              now: now,
            ),
            attachment: attachment,
            legacy: true,
          ),
        );
      case ContentRefKind.moment:
        final visible = _momentVisible;
        if (visible == null) {
          return const RefDecision.denied('moment_policy_absent');
        }
        final moment = await visible(tx, principal, sourceId);
        if (moment == null) return const RefDecision.denied('not_visible');
        final attachmentId = moment['attachment_id'];
        if (attachmentId is! String || attachmentId.isEmpty) {
          return const RefDecision.denied('no_attachment');
        }
        final attachment = await _attachmentRow(tx, attachmentId);
        if (attachment == null) {
          return const RefDecision.denied('content_missing');
        }
        return RefDecision.visible(
          ResolvedContentRef(
            ref: _syntheticRef(
              ContentRefKind.moment,
              sourceId,
              slot,
              attachmentId,
              moment['author_account_id'] as String,
              sourceSeq: moment['seq'] as int?,
              now: now,
            ),
            attachment: attachment,
            legacy: true,
          ),
        );
      case ContentRefKind.generatedImage:
        final rows = await tx.query(
          'SELECT * FROM image_generations WHERE id = ?',
          [sourceId],
        );
        if (rows.isEmpty) return const RefDecision.denied('source_missing');
        final generation = rows.single;
        if (generation['status'] != 'completed' ||
            generation['owner_id'] != principal) {
          return const RefDecision.denied('not_owner');
        }
        final attachmentId = generation['attachment_id'];
        if (attachmentId is! String || attachmentId.isEmpty) {
          return const RefDecision.denied('no_attachment');
        }
        final attachment = await _attachmentRow(tx, attachmentId);
        if (attachment == null) {
          return const RefDecision.denied('content_missing');
        }
        return RefDecision.visible(
          ResolvedContentRef(
            ref: _syntheticRef(
              ContentRefKind.generatedImage,
              sourceId,
              slot,
              attachmentId,
              principal,
              now: now,
            ),
            attachment: attachment,
            legacy: true,
          ),
        );
      case ContentRefKind.agentArtifact:
        // For agent artifacts sourceId is the attachment id (owner_files has a
        // composite primary key), and the owner scope is the principal.
        final rows = await tx.query(
          'SELECT * FROM owner_files WHERE owner_id = ? AND attachment_id = ?',
          [principal, sourceId],
        );
        if (rows.isEmpty) return const RefDecision.denied('not_owner');
        final attachment = await _attachmentRow(tx, sourceId);
        if (attachment == null) {
          return const RefDecision.denied('content_missing');
        }
        return RefDecision.visible(
          ResolvedContentRef(
            ref: _syntheticRef(
              ContentRefKind.agentArtifact,
              sourceId,
              slot,
              sourceId,
              principal,
              now: now,
            ),
            attachment: attachment,
            legacy: true,
          ),
        );
      default:
        return const RefDecision.denied('unknown_source_kind');
    }
  }

  ContentRef _syntheticRef(
    String sourceKind,
    String sourceId,
    String slot,
    String attachmentId,
    String scopeId, {
    int? sourceSeq,
    required DateTime now,
    String state = ContentRefState.active,
  }) {
    final iso = now.toUtc().toIso8601String();
    return ContentRef(
      refId: refIdFor(sourceKind, sourceId, slot),
      sourceKind: sourceKind,
      sourceId: sourceId,
      slot: slot,
      attachmentId: attachmentId,
      scopeId: scopeId,
      sourceSeq: sourceSeq,
      revision: 1,
      state: state,
      createdAt: iso,
      updatedAt: iso,
    );
  }

  // ---------------------------------------------------------------------------
  // Helpers
  // ---------------------------------------------------------------------------

  static const Set<String> _rasterImageMimes = {
    'image/png',
    'image/jpeg',
    'image/gif',
    'image/webp',
    'image/bmp',
  };

  /// Group album images are capped at 8 MiB by registration and read paths.
  static const int _maxMomentImageBytes = 8 * 1024 * 1024;

  Future<Map<String, Object?>?> _attachmentRow(Tx tx, String id) async {
    final rows = await tx.query('SELECT * FROM attachments WHERE id = ?', [id]);
    return rows.isEmpty ? null : rows.single;
  }

  Map<String, Object?>? _decryptMessageBody(Map<String, Object?> row) {
    final messageId = row['message_id'] as String;
    final sealed = row['body'];
    if (sealed is! String) return null;
    final decoded = _cipher.decrypt(sealed, aad: 'messages:body:$messageId');
    if (decoded.isErr) return null;
    try {
      final body = jsonDecode(decoded.value);
      return body is Map ? body.cast<String, Object?>() : null;
    } on FormatException {
      return null;
    }
  }

  Future<int?> _conversationFloor(
    Tx tx,
    String principal,
    String conversationId,
  ) async {
    final floor = _historyFloor;
    if (floor != null) {
      return floor(tx, principal, conversationId);
    }
    final canRead = _canRead;
    if (canRead != null) {
      return await canRead(principal, conversationId) ? 1 : null;
    }
    // Fail closed when no membership policy is wired.
    return null;
  }
}

/// R3 shared-contract adapter for `resolveVisibleRef` and `openContent`.
///
/// A principal-bound adapter requires [downloads] and [principal] to open bytes;
/// without them `openContent` still reports `unsupported_capability` rather than
/// guessing a caller. The unbound form remains useful for metadata-only callers.
final class ContentRefVisibleContent implements VisibleContent {
  const ContentRefVisibleContent(
    this._references, {
    ContentDownloadService? downloads,
    String? principal,
  }) : _downloads = downloads,
       _principal = principal;

  final ContentReferenceService _references;
  final ContentDownloadService? _downloads;
  final String? _principal;

  @override
  Future<VisibleRefReceipt> resolveVisibleRef(
    String principal,
    String refId,
    String purpose,
  ) async {
    final result = await _references.resolve(
      principal: principal,
      refId: refId,
      purpose: purpose,
    );
    if (result.isErr) throw R3Error.revoked;
    final resolved = result.value;
    return VisibleRefReceipt(
      version: resolved.contentVersion,
      mime: resolved.mime,
      bytes: resolved.size,
    );
  }

  @override
  Stream<List<int>> openContent(String refId, int version, ByteRange range) {
    final downloads = _downloads;
    final principal = _principal;
    if (downloads == null || principal == null) {
      throw R3Error.unsupported;
    }
    return downloads.openStream(
      principal: principal,
      refId: refId,
      version: version,
      range: range,
    );
  }
}
