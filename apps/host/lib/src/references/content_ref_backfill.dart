/// R3/A1 legacy backfill, reconciliation, shadow comparison and read switch.
///
/// Six append-only [UpgradeDefinition]s (one per source kind, all named with
/// the `content_refs.` prefix) use B1's [StorageUpgrader] so cursors, bounded
/// batches, verification evidence, cutover and rollback follow the same
/// lifecycle as every other R3 data upgrade.
///
/// Backfill rules:
/// * Only provable rows are indexed: the source row still exists, its
///   attachment row still exists, the original grant still holds, and the
///   content kind matches the source (messages recalled/flash, pending or
///   dangling rows are excluded).
/// * Inserts are idempotent and never overwrite an existing reference row:
///   newer revisions, explicit revocations and deletions always win.
/// * Verification compares per-source eligible rows with effective active
///   rows, counts missing/dangling references, explains the read index plan
///   and digests the effective rows.
/// * Shadow comparison evaluates every sampled active reference for both
///   authorized and unauthorized accounts through the legacy per-source path
///   and the unified resolver before cutover.
/// * Rollback restores the previous read version; reference rows, revocations
///   and cursors stay intact, and the resolver switches source-scoped reads,
///   lists, search and export back to the legacy per-source authorization while
///   the retired raw-detail route keeps requiring a visible reference.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../storage/cipher.dart';
import '../storage/database.dart';
import '../storage/storage_upgrader.dart';
import 'content_references.dart';

/// Per-source reconciliation counters. `excluded = scanned - eligible -
/// unverified`; `missing` are eligible rows without a matching active
/// reference; `danglingRefs` are active references without valid live evidence.
final class SourceInventory {
  const SourceInventory({
    required this.sourceKind,
    required this.upgradeName,
    required this.scanned,
    required this.eligible,
    required this.excluded,
    required this.unverified,
    required this.activeRefs,
    required this.missing,
    required this.danglingRefs,
  });

  final String sourceKind;
  final String upgradeName;
  final int scanned;
  final int eligible;
  final int excluded;
  final int unverified;
  final int activeRefs;
  final int missing;
  final int danglingRefs;

  bool get reconciled =>
      missing == 0 && danglingRefs == 0 && activeRefs == eligible;

  Map<String, Object?> toJson() => {
    'sourceKind': sourceKind,
    'upgrade': upgradeName,
    'scanned': scanned,
    'eligible': eligible,
    'excluded': excluded,
    'unverified': unverified,
    'activeRefs': activeRefs,
    'missing': missing,
    'danglingRefs': danglingRefs,
    'reconciled': reconciled,
  };
}

/// One unified-vs-legacy comparison row.
final class ShadowMismatch {
  const ShadowMismatch({
    required this.principal,
    required this.refId,
    required this.sourceKind,
    required this.sourceId,
    required this.unifiedReason,
    required this.legacyReason,
  });

  final String principal;
  final String refId;
  final String sourceKind;
  final String sourceId;
  final String unifiedReason;
  final String legacyReason;

  Map<String, Object?> toJson() => {
    'principal': principal,
    'refId': refId,
    'sourceKind': sourceKind,
    'sourceId': sourceId,
    'unified': unifiedReason,
    'legacy': legacyReason,
  };
}

/// Result of comparing unified and legacy decisions over a sampled matrix.
final class ShadowCompareReport {
  const ShadowCompareReport({
    required this.principals,
    required this.refsCompared,
    required this.comparisons,
    required this.mismatches,
    required this.narrowedByRevocation,
  });

  final List<String> principals;
  final int refsCompared;
  final int comparisons;
  final List<ShadowMismatch> mismatches;

  /// Cases where the unified decision denies a non-active reference that the
  /// legacy per-source path would still allow (revocations/deletions winning).
  final int narrowedByRevocation;

  bool get passed => mismatches.isEmpty;

  Map<String, Object?> toJson() => {
    'principals': principals,
    'refsCompared': refsCompared,
    'comparisons': comparisons,
    'mismatchCount': mismatches.length,
    'narrowedByRevocation': narrowedByRevocation,
    'passed': passed,
    'mismatches': [for (final m in mismatches) m.toJson()],
  };
}

/// Backfill + reconcile + shadow compare + read switch for `content_refs`.
class ContentRefBackfillService {
  ContentRefBackfillService({
    required Database database,
    required ColumnCipher cipher,
    required ContentReferenceService references,
    StorageUpgrader? upgrader,
    Clock clock = const SystemClock(),
  }) : _database = database,
       _cipher = cipher,
       _references = references,
       _upgrader =
           upgrader ?? StorageUpgrader(database, clock: clock);

  final Database _database;
  final ColumnCipher _cipher;
  final ContentReferenceService _references;
  final StorageUpgrader _upgrader;

  static const String _message = ContentRefKind.message;
  static const String _groupFile = ContentRefKind.groupFile;
  static const String _groupAlbum = ContentRefKind.groupAlbum;
  static const String _moment = ContentRefKind.moment;
  static const String _generatedImage = ContentRefKind.generatedImage;
  static const String _agentArtifact = ContentRefKind.agentArtifact;

  static const int _batchSize = 100;

  /// Maximum accounts / references evaluated by the built-in startup shadow
  /// comparison. Explicit [shadowCompare] calls can raise the reference bound.
  static const int autoShadowAccountLimit = 12;
  static const int autoShadowRefLimit = 300;

  static String upgradeNameFor(String sourceKind) =>
      '$contentRefUpgradePrefix$sourceKind';

  static String? _timeIsoFromMs(Object? ms) {
    if (ms is! int) return null;
    return DateTime.fromMillisecondsSinceEpoch(
      ms,
      isUtc: true,
    ).toIso8601String();
  }

  // ---------------------------------------------------------------------------
  // Candidate derivation (shared by apply, inventory and verify)
  // ---------------------------------------------------------------------------

  Future<Map<String, Object?>?> _attachment(
    Tx tx,
    String attachmentId,
  ) async {
    final rows = await tx.query(
      'SELECT * FROM attachments WHERE id = ?',
      [attachmentId],
    );
    return rows.isEmpty ? null : rows.single;
  }

  static const Set<String> _rasterImageMimes = {
    'image/png',
    'image/jpeg',
    'image/gif',
    'image/webp',
    'image/bmp',
  };

  static bool _isGroupFileKind(String? kind) =>
      kind == 'file' || kind == 'text' || kind == 'video' || kind == 'live2d';

  static bool _isMomentImage(Map<String, Object?> attachment) =>
      attachment['kind'] == 'image' &&
      attachment['mime'] is String &&
      _rasterImageMimes.contains(attachment['mime']) &&
      attachment['size'] is int &&
      (attachment['size']! as int) <= 8 * 1024 * 1024;

  /// Returns the backfill candidate for one source row, or null when the row
  /// has no provable reference. `unverified` is set when the row exists but its
  /// evidence cannot be read (for example an undecryptable message body).
  Future<({_Candidate? candidate, bool unverified})> _candidate(
    Tx tx,
    String sourceKind,
    Map<String, Object?> row,
  ) async {
    switch (sourceKind) {
      case _message:
        final messageId = row['message_id'] as String;
        final kindWire = row['kind'] as String?;
        if (row['recalled_at'] != null || kindWire == MessageKind.flash.wire) {
          return (candidate: null, unverified: false);
        }
        final sealed = row['body'];
        if (sealed is! String) {
          return (candidate: null, unverified: true);
        }
        final decoded = _cipher.decrypt(sealed, aad: 'messages:body:$messageId');
        if (decoded.isErr) {
          return (candidate: null, unverified: true);
        }
        final Map<String, Object?> body;
        try {
          final raw = jsonDecode(decoded.value);
          if (raw is! Map) return (candidate: null, unverified: true);
          body = raw.cast<String, Object?>();
        } on FormatException {
          return (candidate: null, unverified: true);
        }
        if (body['recalled'] == true) {
          return (candidate: null, unverified: false);
        }
        final attachmentId = body['attachmentId'];
        if (attachmentId is! String || attachmentId.isEmpty) {
          return (candidate: null, unverified: false);
        }
        final attachment = await _attachment(tx, attachmentId);
        if (attachment == null ||
            attachment['owner_account_id'] != row['sender_id'] ||
            attachment['conversation_id'] != row['conversation_id']) {
          return (candidate: null, unverified: false);
        }
        return (
          candidate: _Candidate(
            sourceKind: sourceKind,
            sourceId: messageId,
            slot: 'attachment',
            attachmentId: attachmentId,
            scopeId: row['conversation_id'] as String,
            sourceSeq: row['seq'] as int?,
            createdAt: row['sent_at'] as String,
          ),
          unverified: false,
        );
      case _groupFile:
        final conversationId = row['conversation_id'] as String;
        final attachmentId = row['attachment_id'] as String;
        final attachment = await _attachment(tx, attachmentId);
        if (attachment == null ||
            attachment['owner_account_id'] != row['uploader_id'] ||
            attachment['conversation_id'] != conversationId ||
            !_isGroupFileKind(attachment['kind'] as String?)) {
          return (candidate: null, unverified: false);
        }
        return (
          candidate: _Candidate(
            sourceKind: sourceKind,
            sourceId: row['id'] as String,
            slot: 'content',
            attachmentId: attachmentId,
            scopeId: conversationId,
            createdAt: row['created_at'] as String,
          ),
          unverified: false,
        );
      case _groupAlbum:
        final conversationId = row['conversation_id'] as String;
        final attachmentId = row['attachment_id'] as String;
        final attachment = await _attachment(tx, attachmentId);
        if (attachment == null ||
            attachment['owner_account_id'] != row['uploader_id'] ||
            attachment['conversation_id'] != conversationId ||
            !_isMomentImage(attachment)) {
          return (candidate: null, unverified: false);
        }
        return (
          candidate: _Candidate(
            sourceKind: sourceKind,
            sourceId: row['id'] as String,
            slot: 'content',
            attachmentId: attachmentId,
            scopeId: conversationId,
            createdAt: row['created_at'] as String,
          ),
          unverified: false,
        );
      case _moment:
        final attachmentId = row['attachment_id'];
        if (attachmentId is! String || attachmentId.isEmpty) {
          return (candidate: null, unverified: false);
        }
        final attachment = await _attachment(tx, attachmentId);
        final createdAt = _timeIsoFromMs(row['created_at']);
        if (attachment == null ||
            createdAt == null ||
            attachment['owner_account_id'] != row['author_account_id'] ||
            !_isMomentImage(attachment)) {
          return (candidate: null, unverified: false);
        }
        return (
          candidate: _Candidate(
            sourceKind: sourceKind,
            sourceId: row['id'] as String,
            slot: 'content',
            attachmentId: attachmentId,
            scopeId: row['author_account_id'] as String,
            sourceSeq: row['seq'] as int?,
            createdAt: createdAt,
          ),
          unverified: false,
        );
      case _generatedImage:
        if (row['status'] != 'completed') {
          return (candidate: null, unverified: false);
        }
        final attachmentId = row['attachment_id'];
        final createdAt = row['created_at'];
        if (attachmentId is! String || attachmentId.isEmpty) {
          return (candidate: null, unverified: false);
        }
        final attachment = await _attachment(tx, attachmentId);
        if (attachment == null ||
            createdAt is! String ||
            attachment['owner_account_id'] != row['owner_id'] ||
            !_isMomentImage(attachment)) {
          return (candidate: null, unverified: false);
        }
        return (
          candidate: _Candidate(
            sourceKind: sourceKind,
            sourceId: row['id'] as String,
            slot: 'content',
            attachmentId: attachmentId,
            scopeId: row['owner_id'] as String,
            createdAt: createdAt,
          ),
          unverified: false,
        );
      default:
        return (candidate: null, unverified: false);
    }
  }

  // ---------------------------------------------------------------------------
  // Upgrade definitions
  // ---------------------------------------------------------------------------

  List<UpgradeDefinition> get definitions => [
    _definition(
      sourceKind: _message,
      sourceTable: 'messages',
      keyColumn: 'message_id',
    ),
    _definition(
      sourceKind: _groupFile,
      sourceTable: 'group_files',
      keyColumn: 'id',
    ),
    _definition(
      sourceKind: _groupAlbum,
      sourceTable: 'group_album_items',
      keyColumn: 'id',
    ),
    _definition(
      sourceKind: _moment,
      sourceTable: 'moments',
      keyColumn: 'id',
    ),
    _definition(
      sourceKind: _generatedImage,
      sourceTable: 'image_generations',
      keyColumn: 'id',
    ),
    // owner_files has a composite primary key, so the agent-artifact backfill
    // walks attachments (single-column key) and indexes every owner_files row
    // bound to each attachment.
    _definition(
      sourceKind: _agentArtifact,
      sourceTable: 'attachments',
      keyColumn: 'id',
    ),
  ];

  UpgradeDefinition _definition({
    required String sourceKind,
    required String sourceTable,
    required String keyColumn,
  }) {
    final name = upgradeNameFor(sourceKind);
    return UpgradeDefinition(
      name: name,
      sourceTable: sourceTable,
      keyColumn: keyColumn,
      fromVersion: 1,
      toVersion: 2,
      batchSize: _batchSize,
      apply: (tx, rows) => _applyBatch(tx, sourceKind, rows),
      verify: (tx, state) => _verifySource(tx, sourceKind),
    );
  }

  Future<void> _applyBatch(
    Tx tx,
    String sourceKind,
    List<Map<String, Object?>> rows,
  ) async {
    if (sourceKind == _agentArtifact) {
      for (final attachment in rows) {
        final attachmentId = attachment['id'] as String;
        final files = await tx.query(
          'SELECT owner_id, created_at FROM owner_files '
          'WHERE attachment_id = ? ORDER BY owner_id',
          [attachmentId],
        );
        for (final file in files) {
          final ownerId = file['owner_id'] as String;
          if (attachment['owner_account_id'] != ownerId) continue;
          await _references.insertBackfillRefInTransaction(
            tx,
            sourceKind: _agentArtifact,
            sourceId: attachmentId,
            slot: 'content',
            attachmentId: attachmentId,
            scopeId: ownerId,
            createdAt: file['created_at'] as String,
          );
        }
      }
      return;
    }
    for (final row in rows) {
      final result = await _candidate(tx, sourceKind, row);
      final candidate = result.candidate;
      if (candidate == null) continue;
      await _references.insertBackfillRefInTransaction(
        tx,
        sourceKind: candidate.sourceKind,
        sourceId: candidate.sourceId,
        slot: candidate.slot,
        attachmentId: candidate.attachmentId,
        scopeId: candidate.scopeId,
        sourceSeq: candidate.sourceSeq,
        createdAt: candidate.createdAt,
      );
    }
  }

  // ---------------------------------------------------------------------------
  // Inventory and verification
  // ---------------------------------------------------------------------------

  Future<SourceInventory> _inventoryInTransaction(
    Tx tx,
    String sourceKind,
  ) async {
    final name = upgradeNameFor(sourceKind);
    int scanned = 0, eligible = 0, unverified = 0;
    final expected = <String, _Candidate>{};
    if (sourceKind == _agentArtifact) {
      final rows = await tx.query(
        'SELECT f.owner_id, f.attachment_id, f.created_at, '
        'a.owner_account_id AS attachment_owner, a.kind AS attachment_kind, '
        'a.mime AS attachment_mime, a.size AS attachment_size '
        'FROM owner_files f LEFT JOIN attachments a ON a.id = f.attachment_id '
        'ORDER BY f.attachment_id, f.owner_id',
      );
      scanned = rows.length;
      for (final row in rows) {
        final attachmentId = row['attachment_id'] as String;
        final ownerId = row['owner_id'] as String;
        if (row['attachment_owner'] != ownerId) continue;
        eligible++;
        expected[ContentReferenceService.refIdFor(
          _agentArtifact,
          attachmentId,
          'content',
        )] = _Candidate(
          sourceKind: _agentArtifact,
          sourceId: attachmentId,
          slot: 'content',
          attachmentId: attachmentId,
          scopeId: ownerId,
          createdAt: row['created_at'] as String,
        );
      }
    } else {
      final table = switch (sourceKind) {
        _message => 'messages',
        _groupFile => 'group_files',
        _groupAlbum => 'group_album_items',
        _moment => 'moments',
        _generatedImage => 'image_generations',
        _ => throw StateError('unknown source kind $sourceKind'),
      };
      final rows = await tx.query('SELECT * FROM $table ORDER BY rowid');
      if (sourceKind == _moment) {
        // Moments without an image are not content-reference sources.
        final withImage = [
          for (final row in rows)
            if (row['attachment_id'] != null) row,
        ];
        scanned = withImage.length;
        for (final row in withImage) {
          final result = await _candidate(tx, sourceKind, row);
          final candidate = result.candidate;
          if (result.unverified) unverified++;
          if (candidate != null) {
            eligible++;
            expected[ContentReferenceService.refIdFor(
              candidate.sourceKind,
              candidate.sourceId,
              candidate.slot,
            )] = candidate;
          }
        }
      } else {
        scanned = rows.length;
        for (final row in rows) {
          final result = await _candidate(tx, sourceKind, row);
          final candidate = result.candidate;
          if (result.unverified) unverified++;
          if (candidate != null) {
            eligible++;
            expected[ContentReferenceService.refIdFor(
              candidate.sourceKind,
              candidate.sourceId,
              candidate.slot,
            )] = candidate;
          }
        }
      }
    }

    final refRows = await tx.query(
      'SELECT * FROM content_refs WHERE source_kind = ? ORDER BY ref_id',
      [sourceKind],
    );
    var activeRefs = 0, missing = 0, dangling = 0;
    final seen = <String>{};
    for (final row in refRows) {
      final ref = ContentRef.fromRow(row);
      if (ref.state != ContentRefState.active) continue;
      activeRefs++;
      final candidate = expected[ref.refId];
      if (candidate == null ||
          candidate.attachmentId != ref.attachmentId ||
          candidate.scopeId != ref.scopeId ||
          candidate.sourceSeq != ref.sourceSeq) {
        dangling++;
        continue;
      }
      seen.add(ref.refId);
    }
    missing = expected.length - seen.length;
    if (missing < 0) missing = 0;
    return SourceInventory(
      sourceKind: sourceKind,
      upgradeName: name,
      scanned: scanned,
      eligible: eligible,
      excluded: scanned - eligible - unverified,
      unverified: unverified,
      activeRefs: activeRefs,
      missing: missing,
      danglingRefs: dangling,
    );
  }

  /// Inventory counters for every source kind, computed in one transaction.
  Future<Map<String, SourceInventory>> inventory() =>
      _database.transaction((tx) async {
        final result = <String, SourceInventory>{};
        for (final definition in definitions) {
          final kind = definition.name.substring(
            contentRefUpgradePrefix.length,
          );
          result[kind] = await _inventoryInTransaction(tx, kind);
        }
        return result;
      });

  Future<BackfillEvidence> _verifySource(
    Tx tx,
    String sourceKind,
  ) async {
    final inv = await _inventoryInTransaction(tx, sourceKind);
    final plan = await tx.query(
      'EXPLAIN QUERY PLAN SELECT * FROM content_refs '
      'WHERE attachment_id = ? AND state = ?',
      ['probe', ContentRefState.active],
    );
    final refRows = await tx.query(
      'SELECT ref_id, source_id, attachment_id, state, revision '
      'FROM content_refs WHERE source_kind = ? ORDER BY ref_id',
      [sourceKind],
    );
    final digest = sha256.convert(
      utf8.encode(
        refRows
            .map(
              (r) =>
                  '${r['ref_id']}|${r['source_id']}|${r['attachment_id']}|'
                  '${r['state']}|${r['revision']}',
            )
            .join('\n'),
      ),
    ).toString();
    final effective = inv.activeRefs - inv.danglingRefs;
    return BackfillEvidence(
      effectiveRows: effective < 0 ? 0 : effective,
      observedRows: inv.eligible,
      orphanCount: inv.missing + inv.danglingRefs,
      referencesOk: inv.missing == 0 && inv.danglingRefs == 0,
      queryPlan: [for (final row in plan) '${row['detail']}'],
      sampleDigest: digest,
    );
  }

  // ---------------------------------------------------------------------------
  // Lifecycle operations
  // ---------------------------------------------------------------------------

  Future<List<UpgradeState>> registerAll() async {
    final states = <UpgradeState>[];
    for (final definition in definitions) {
      states.add(await _upgrader.register(definition));
    }
    return states;
  }

  /// Runs all backfill batches for every source (bounded per call if
  /// [maxBatchesPerSource] is given).
  Future<List<UpgradeState>> backfill({int? maxBatchesPerSource}) async {
    final states = <UpgradeState>[];
    for (final definition in definitions) {
      states.add(
        await _upgrader.run(definition, maxBatches: maxBatchesPerSource),
      );
    }
    return states;
  }

  /// Verifies every source. A source must be backfilled (or retried after a
  /// failed verification) first.
  Future<List<UpgradeState>> verifyAll() async {
    final states = <UpgradeState>[];
    for (final definition in definitions) {
      states.add(await _upgrader.verify(definition));
    }
    return states;
  }

  /// Full reconciliation snapshot: inventory counters + upgrade states.
  Future<Map<String, Object?>> reconcile() async {
    final inv = await inventory();
    final states = <String, Object?>{};
    for (final definition in definitions) {
      final current = await _upgrader.state(definition.name);
      states[definition.name] = {
        'status': current.status.name,
        'readVersion': current.readVersion,
        'writeVersion': current.writeVersion,
        'writerEnabled': current.writerEnabled,
        'processed': current.processed,
        'batchCount': current.batchCount,
        'errorCount': current.errorCount,
        'verificationDigest': current.verificationDigest,
        'evidence': current.evidence?.toJson(),
      };
    }
    final sources = <String, Object?>{
      for (final entry in inv.entries) entry.key: entry.value.toJson(),
    };
    final reconciled = inv.values.every((s) => s.reconciled);
    return {
      'reconciled': reconciled,
      'sources': sources,
      'upgrades': states,
    };
  }

  /// Compares unified and legacy per-source decisions for a principal matrix.
  ///
  /// Defaults to a bounded sample of active accounts plus one synthetic
  /// outsider (unauthorized probe). Authorized and unauthorized accounts are
  /// both exercised. Only active references are required to agree; a non-active
  /// reference that the legacy path would still allow is counted as narrowed by
  /// revocation (the intended tightening), while any other disagreement is a
  /// mismatch that blocks cutover.
  Future<ShadowCompareReport> shadowCompare({
    List<String>? principals,
    int maxRefs = 500,
    bool includeOutsider = true,
  }) async {
    List<String> accounts = principals ?? const [];
    if (accounts.isEmpty) {
      final rows = await _database.query(
        'SELECT id FROM account WHERE disabled = 0 ORDER BY id LIMIT ?',
        [autoShadowAccountLimit],
      );
      accounts = [for (final row in rows) row['id'] as String];
    }
    if (includeOutsider) {
      const outsider = 'shadow-outsider-probe';
      if (!accounts.contains(outsider)) accounts = [...accounts, outsider];
    }
    final refs = await _database.query(
      'SELECT * FROM content_refs ORDER BY ref_id LIMIT ?',
      [maxRefs],
    );
    var comparisons = 0, narrowed = 0;
    final mismatches = <ShadowMismatch>[];
    for (final row in refs) {
      final ref = ContentRef.fromRow(row);
      for (final principal in accounts) {
        comparisons++;
        final unified = await _references.decide(
          principal: principal,
          refId: ref.refId,
          purpose: 'shadow',
        );
        final legacy = await _references.legacyDecideSource(
          principal: principal,
          sourceKind: ref.sourceKind,
          sourceId: ref.sourceId,
          slot: ref.slot,
        );
        if (ref.state == ContentRefState.active) {
          final sameAttachment =
              !unified.visible ||
              !legacy.visible ||
              unified.resolved!.attachmentId == legacy.resolved!.attachmentId;
          if (unified.visible != legacy.visible || !sameAttachment) {
            mismatches.add(
              ShadowMismatch(
                principal: principal,
                refId: ref.refId,
                sourceKind: ref.sourceKind,
                sourceId: ref.sourceId,
                unifiedReason: unified.reason,
                legacyReason: legacy.reason,
              ),
            );
          }
        } else if (unified.visible) {
          // Non-active rows must never resolve through the unified path.
          mismatches.add(
            ShadowMismatch(
              principal: principal,
              refId: ref.refId,
              sourceKind: ref.sourceKind,
              sourceId: ref.sourceId,
              unifiedReason: unified.reason,
              legacyReason: legacy.reason,
            ),
          );
        } else if (legacy.visible) {
          narrowed++;
        }
      }
    }
    return ShadowCompareReport(
      principals: accounts,
      refsCompared: refs.length,
      comparisons: comparisons,
      mismatches: mismatches,
      narrowedByRevocation: narrowed,
    );
  }

  /// Backfill → verify → shadow compare → cutover. Stops before cutover when
  /// any verification or shadow comparison fails, leaving readers on the
  /// indexed decision (unproven rows stay hidden) with no partial exposure.
  Future<Map<String, Object?>> runAndCutover({
    int? maxBatchesPerSource,
    List<String>? shadowPrincipals,
    int shadowMaxRefs = autoShadowRefLimit,
    bool disableAutoShadow = false,
  }) async {
    await registerAll();
    await backfill(maxBatchesPerSource: maxBatchesPerSource);
    final states = <String, Object?>{};
    var verified = true;
    for (final definition in definitions) {
      final state = await _upgrader.verify(definition);
      final ok =
          state.status == UpgradeStatus.verified &&
          (state.evidence?.passed ?? false);
      states[definition.name] = {
        'status': state.status.name,
        'evidence': state.evidence?.toJson(),
      };
      if (!ok) verified = false;
    }
    final reconciliation = await reconcile();
    ShadowCompareReport? shadow;
    if (verified && !disableAutoShadow) {
      shadow = await shadowCompare(
        principals: shadowPrincipals,
        maxRefs: shadowMaxRefs,
      );
    }
    if (!verified || (shadow != null && !shadow.passed)) {
      return {
        'cutover': false,
        'verified': verified,
        'shadow': shadow?.toJson(),
        'upgrades': states,
        'reconciliation': reconciliation,
      };
    }
    for (final definition in definitions) {
      final state = await _upgrader.cutover(definition);
      states[definition.name] = {
        'status': state.status.name,
        'readVersion': state.readVersion,
        'writeVersion': state.writeVersion,
        'writerEnabled': state.writerEnabled,
        'verificationDigest': state.verificationDigest,
      };
    }
    return {
      'cutover': true,
      'verified': true,
      'shadow': shadow?.toJson(),
      'upgrades': states,
      'reconciliation': await reconcile(),
    };
  }

  /// Restores the previous read version for every active upgrade. Reference
  /// rows, revocations, deletions and cursors are kept. Upgrades that never
  /// reached cutover are left untouched; if any remains un-rolled-back the
  /// resolver keeps the indexed decision.
  Future<List<UpgradeState>> rollback() async {
    final result = <UpgradeState>[];
    for (final definition in definitions) {
      final current = await _upgrader.state(definition.name);
      if (current.status == UpgradeStatus.verified &&
          current.readVersion == current.writeVersion &&
          current.writerEnabled) {
        result.add(await _upgrader.rollback(definition.name));
      } else {
        result.add(current);
      }
    }
    return result;
  }
}

/// Default-host startup module: registers, backfills, verifies, shadow-compares
/// and cuts over the reference index once migrations and services are ready.
/// Failures never block host startup; readers stay on the indexed decision and
/// the host records no cutover until reconciliation succeeds.
final class ReferenceUpgradeModule extends HostModule {
  ReferenceUpgradeModule({required this.backfill, this.autoRun = true});

  final ContentRefBackfillService backfill;
  final bool autoRun;

  @override
  String get name => 'reference_upgrade';

  @override
  List<String> get dependsOn => const ['storage', 'messages', 'social'];

  @override
  Future<void> start() async {
    if (!autoRun) return;
    try {
      await backfill.runAndCutover();
    } catch (_) {
      // Fail closed without blocking the host: existing references remain
      // readable, unproven legacy rows stay hidden, and an operator can rerun
      // reconciliation or roll back the read switch explicitly.
    }
  }
}

final class _Candidate {
  const _Candidate({
    required this.sourceKind,
    required this.sourceId,
    required this.slot,
    required this.attachmentId,
    required this.scopeId,
    required this.createdAt,
    this.sourceSeq,
  });

  final String sourceKind;
  final String sourceId;
  final String slot;
  final String attachmentId;
  final String scopeId;
  final int? sourceSeq;
  final String createdAt;
}
