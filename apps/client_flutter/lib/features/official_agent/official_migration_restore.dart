/// R3/G7 PR1: device-migration restore (validate → stage → rebuild bindings →
/// import archives → rewrite mappings → import task checkpoints → keep
/// unresolved operations read-only → publish).
///
/// Pure Dart with injectable ports (no Flutter/platform imports):
/// * [OfficialSessionMappingStore] — logical mapping rewrite (new session id,
///   generation+1, fresh stamps; retired/revoked stay tombstoned);
/// * [OfficialMigrationRestoreJournal] — batch states `staged → published |
///   failed`; a repeated published batch returns the ORIGINAL receipt without
///   mutating anything, and a crash mid-publish resumes idempotently;
/// * [OfficialMigrationBindingRebuilder] — rebuilds target AI bindings from E1
///   mappings (injected; local mode uses the local profile identity);
/// * [OfficialMigrationArchiveImporter] — imports one session archive to a
///   NEW DSH session id (private runtime driver; absent → mappings stay
///   `needs_rebuild`, never active with an old session id);
/// * [OfficialTaskCheckpointPort] — imports checkpoints as PENDING with
///   `execution_unknown`, no auto-resume (G5 rules);
/// * [OfficialUnresolvedOperationStore] — unresolved external operations keep
///   their stable `operationKey` + verification state and stay read-only.
///
/// Never restores: device credentials/bindings, execution leases, pending
/// approvals, outbound queues. No live mutation happens before publish except
/// the idempotent archive import needed to obtain new session ids.
library;

import 'dart:convert';

import 'package:jingyu_client_kit/jingyu_client_kit.dart'
    show ClientPersistence, writeClientSection;

import 'official_migration_bundle.dart';
import 'official_session_mapping.dart';
import 'official_task_recovery.dart';

/// Deterministic restore batch id for a bundle digest and target owner.
String officialMigrationRestoreBatchId(
  String bundleDigest,
  String targetOwnerAccountId,
) =>
    'g7mig-${sha256Hex(utf8.encode('g7mig-v1|$bundleDigest|$targetOwnerAccountId'))}';

/// One E1 `import_object_map` row, passed to the binding rebuilder so target
/// AI bindings can be rebuilt from the E1 mappings.
final class OfficialE1ObjectMapEntry {
  const OfficialE1ObjectMapEntry({
    required this.kind,
    required this.sourceId,
    required this.targetId,
    this.sourceSeq,
    this.disposition = 'mapped',
  });

  final String kind;
  final String sourceId;
  final String targetId;
  final int? sourceSeq;
  final String disposition;

  Map<String, Object?> toJson() => <String, Object?>{
    'kind': kind,
    'sourceId': sourceId,
    'targetId': targetId,
    if (sourceSeq != null) 'sourceSeq': sourceSeq,
    'disposition': disposition,
  };
}

/// Request to rebuild target AI bindings from E1 mappings / local identity.
final class OfficialMigrationBindingRequest {
  const OfficialMigrationBindingRequest({
    required this.bundleDigest,
    required this.mode,
    required this.sourceOwnerAccountId,
    required this.targetOwnerAccountId,
    required this.sourceAiProfiles,
    required this.e1ObjectMap,
  });

  final String bundleDigest;
  final String mode;
  final String sourceOwnerAccountId;
  final String targetOwnerAccountId;
  final List<OfficialMigrationAiProfileRef> sourceAiProfiles;
  final List<OfficialE1ObjectMapEntry> e1ObjectMap;
}

/// One resolved target AI binding. `bindingDigest`/`personaVersion`/
/// `authGeneration` come from the real target material; restore never invents
/// them.
final class OfficialMigrationAiBinding {
  const OfficialMigrationAiBinding({
    required this.sourceAiProfileId,
    required this.targetOwnerAccountId,
    required this.targetAiProfileId,
    required this.targetAiAccountId,
    required this.targetAiDisplayName,
    required this.personaVersion,
    required this.authGeneration,
    required this.bindingDigest,
    this.workspaceId,
  });

  final String sourceAiProfileId;
  final String targetOwnerAccountId;
  final String targetAiProfileId;
  final String targetAiAccountId;
  final String targetAiDisplayName;
  final int personaVersion;
  final int authGeneration;
  final String bindingDigest;
  final String? workspaceId;
}

/// Injected binding rebuilder (Lead wiring: E1 mappings → target profiles).
typedef OfficialMigrationBindingRebuilder =
    Future<List<OfficialMigrationAiBinding>> Function(
      OfficialMigrationBindingRequest request,
    );

/// Request to import one session archive into a new DSH session.
final class OfficialMigrationArchiveRequest {
  const OfficialMigrationArchiveRequest({
    required this.batchId,
    required this.entry,
    required this.targetOwnerAccountId,
    required this.targetAiProfileId,
  });

  final String batchId;
  final OfficialMigrationArchiveEntry entry;
  final String targetOwnerAccountId;
  final String targetAiProfileId;
}

/// Injected archive importer (private runtime driver). Returning null means
/// the archive cannot be imported now (mapping stays `needs_rebuild`).
typedef OfficialMigrationArchiveImporter =
    Future<OfficialMigrationArchiveBinding?> Function(
      OfficialMigrationArchiveRequest request,
    );

/// Restore target: the local synthetic owner id (`local_<device-local-id>`) in
/// local mode, or the connected account id when host-bound.
final class OfficialMigrationRestoreTarget {
  const OfficialMigrationRestoreTarget({
    required this.ownerAccountId,
    required this.mode,
  });

  final String ownerAccountId;
  final String mode;
}

final class OfficialMigrationRestoreOptions {
  const OfficialMigrationRestoreOptions({
    this.allowModeChange = false,
    this.strictBindings = false,
  });

  /// Cross-mode restore (e.g. local-only bundle into a host account) is
  /// refused unless explicitly allowed.
  final bool allowModeChange;

  /// Fail the whole restore when an active mapping has no target AI binding.
  final bool strictBindings;
}

// ---------------------------------------------------------------------------
// Restore journal
// ---------------------------------------------------------------------------

abstract final class OfficialMigrationRestorePhases {
  static const staged = 'staged';
  static const published = 'published';
  static const failed = 'failed';
}

final class OfficialMigrationRestoreState {
  const OfficialMigrationRestoreState({
    required this.batchId,
    required this.bundleDigest,
    required this.targetOwnerAccountId,
    required this.mode,
    required this.phase,
    required this.createdAtMs,
    required this.updatedAtMs,
    this.receiptJson,
    this.indexesJson,
    this.failureCode,
    this.failureMessage,
  });

  final String batchId;
  final String bundleDigest;
  final String targetOwnerAccountId;
  final String mode;
  final String phase;
  final int createdAtMs;
  final int updatedAtMs;
  final Map<String, Object?>? receiptJson;
  final Map<String, Object?>? indexesJson;
  final String? failureCode;
  final String? failureMessage;

  Map<String, Object?> toJson() => <String, Object?>{
    'batchId': batchId,
    'bundleDigest': bundleDigest,
    'targetOwnerAccountId': targetOwnerAccountId,
    'mode': mode,
    'phase': phase,
    'createdAtMs': createdAtMs,
    'updatedAtMs': updatedAtMs,
    if (receiptJson != null) 'receipt': receiptJson,
    if (indexesJson != null) 'indexes': indexesJson,
    if (failureCode != null) 'failureCode': failureCode,
    if (failureMessage != null) 'failureMessage': failureMessage,
  };

  factory OfficialMigrationRestoreState.fromJson(Object? raw) {
    final json = _restoreMap(raw, 'restoreState');
    String text(Object? value, String key) {
      if (value is! String || value.isEmpty) {
        throw FormatException('invalid_field: $key');
      }
      return value;
    }

    int integer(Object? value, String key) {
      if (value is! int || value < 0) throw FormatException('invalid_field: $key');
      return value;
    }

    final phase = text(json['phase'], 'restoreState.phase');
    if (!const <String>{
      OfficialMigrationRestorePhases.staged,
      OfficialMigrationRestorePhases.published,
      OfficialMigrationRestorePhases.failed,
    }.contains(phase)) {
      throw const FormatException('invalid_field: restoreState.phase');
    }
    return OfficialMigrationRestoreState(
      batchId: text(json['batchId'], 'restoreState.batchId'),
      bundleDigest: text(json['bundleDigest'], 'restoreState.bundleDigest'),
      targetOwnerAccountId: text(
        json['targetOwnerAccountId'],
        'restoreState.targetOwnerAccountId',
      ),
      mode: text(json['mode'], 'restoreState.mode'),
      phase: phase,
      createdAtMs: integer(json['createdAtMs'], 'restoreState.createdAtMs'),
      updatedAtMs: integer(json['updatedAtMs'], 'restoreState.updatedAtMs'),
      receiptJson: json['receipt'] == null
          ? null
          : _restoreMap(json['receipt'], 'restoreState.receipt'),
      indexesJson: json['indexes'] == null
          ? null
          : _restoreMap(json['indexes'], 'restoreState.indexes'),
      failureCode: json['failureCode'] as String?,
      failureMessage: json['failureMessage'] as String?,
    );
  }
}

/// Batch/receipt persistence. `read` returns null for an unknown batch.
abstract interface class OfficialMigrationRestoreJournal {
  Future<OfficialMigrationRestoreState?> read(String batchId);
  Future<void> write(OfficialMigrationRestoreState state);
}

final class InMemoryOfficialMigrationRestoreJournal
    implements OfficialMigrationRestoreJournal {
  final Map<String, OfficialMigrationRestoreState> _states = {};
  int writes = 0;

  @override
  Future<OfficialMigrationRestoreState?> read(String batchId) async =>
      _states[batchId];

  @override
  Future<void> write(OfficialMigrationRestoreState state) async {
    writes++;
    _states[state.batchId] = state;
  }
}

/// Journal stored in the account/device-scoped encrypted [ClientPersistence]
/// (section `officialAgentMigrationRestore`).
final class ClientPersistenceOfficialMigrationRestoreJournal
    implements OfficialMigrationRestoreJournal {
  ClientPersistenceOfficialMigrationRestoreJournal(
    this._persistence, {
    this.section = defaultSection,
  });

  static const String defaultSection = 'officialAgentMigrationRestore';

  final ClientPersistence _persistence;
  final String section;

  Future<Map<String, Object?>> _readSection() async {
    final snapshot = await _persistence.read();
    final raw = snapshot?[section];
    if (raw == null) return <String, Object?>{};
    if (raw is! Map) {
      throw const FormatException('invalid_field: restoreJournalSection');
    }
    return raw.cast<String, Object?>();
  }

  @override
  Future<OfficialMigrationRestoreState?> read(String batchId) async {
    final sectionData = await _readSection();
    final raw = sectionData[batchId];
    if (raw == null) return null;
    return OfficialMigrationRestoreState.fromJson(raw);
  }

  @override
  Future<void> write(OfficialMigrationRestoreState state) async {
    final merged = <String, Object?>{
      ...await _readSection(),
      state.batchId: state.toJson(),
    };
    await writeClientSection(_persistence, section, merged);
  }
}

// ---------------------------------------------------------------------------
// Unresolved external operations (read-only until reconciled)
// ---------------------------------------------------------------------------

abstract final class OfficialUnresolvedOperationResolution {
  static const none = 'none';
  static const independentLocalTask = 'independent_local_task';
}

/// Durable record of one unresolved operation after migration. The original
/// operation stays blocked/read-only; an explicit independent local task is
/// local-only with zero host writeback and never proves the original did not
/// run.
final class OfficialUnresolvedOperationRecord {
  const OfficialUnresolvedOperationRecord({
    required this.operationKey,
    required this.kind,
    required this.verificationState,
    required this.sideEffect,
    required this.source,
    required this.batchId,
    required this.updatedAtMs,
    this.sourceGeneration,
    this.resolution = OfficialUnresolvedOperationResolution.none,
  });

  final String operationKey;
  final String kind;
  final String verificationState;
  final bool sideEffect;
  final String source;
  final int? sourceGeneration;
  final String batchId;
  final int updatedAtMs;
  final String resolution;

  /// Always read-only: no automatic re-execution, ever.
  bool get readOnly => true;

  bool get hasIndependentLocalTask =>
      resolution == OfficialUnresolvedOperationResolution.independentLocalTask;

  Map<String, Object?> toJson() => <String, Object?>{
    'operationKey': operationKey,
    'kind': kind,
    'verificationState': verificationState,
    'sideEffect': sideEffect,
    'source': source,
    if (sourceGeneration != null) 'sourceGeneration': sourceGeneration,
    'batchId': batchId,
    'updatedAtMs': updatedAtMs,
    'resolution': resolution,
  };

  factory OfficialUnresolvedOperationRecord.fromJson(Object? raw) {
    final json = _restoreMap(raw, 'unresolvedOperation');
    String text(Object? value, String key) {
      if (value is! String || value.isEmpty) {
        throw FormatException('invalid_field: $key');
      }
      return value;
    }

    final state = text(json['verificationState'], 'unresolved.verificationState');
    if (!OfficialUnresolvedOperationStates.all.contains(state)) {
      throw const FormatException('invalid_field: unresolved.verificationState');
    }
    final resolution = text(json['resolution'], 'unresolved.resolution');
    if (resolution != OfficialUnresolvedOperationResolution.none &&
        resolution !=
            OfficialUnresolvedOperationResolution.independentLocalTask) {
      throw const FormatException('invalid_field: unresolved.resolution');
    }
    final sideEffect = json['sideEffect'];
    final updatedAt = json['updatedAtMs'];
    final sourceGeneration = json['sourceGeneration'];
    if (sideEffect is! bool ||
        updatedAt is! int ||
        updatedAt < 0 ||
        (sourceGeneration != null &&
            (sourceGeneration is! int || sourceGeneration < 0))) {
      throw const FormatException('invalid_field: unresolved');
    }
    return OfficialUnresolvedOperationRecord(
      operationKey: text(json['operationKey'], 'unresolved.operationKey'),
      kind: text(json['kind'], 'unresolved.kind'),
      verificationState: state,
      sideEffect: sideEffect,
      source: text(json['source'], 'unresolved.source'),
      sourceGeneration: sourceGeneration as int?,
      batchId: text(json['batchId'], 'unresolved.batchId'),
      updatedAtMs: updatedAt,
      resolution: resolution,
    );
  }
}

abstract interface class OfficialUnresolvedOperationPersistence {
  Future<Map<String, Object?>?> read();
  Future<void> write(Map<String, Object?> data);
}

final class InMemoryOfficialUnresolvedOperationPersistence
    implements OfficialUnresolvedOperationPersistence {
  Map<String, Object?>? _data;
  int writes = 0;

  @override
  Future<Map<String, Object?>?> read() async => _data == null
      ? null
      : (jsonDecode(jsonEncode(_data)) as Map).cast<String, Object?>();

  @override
  Future<void> write(Map<String, Object?> data) async {
    writes++;
    _data = (jsonDecode(jsonEncode(data)) as Map).cast<String, Object?>();
  }
}

/// Persists the unresolved-operation registry in `ClientPersistence`
/// (section `officialUnresolvedOperations`).
final class ClientPersistenceOfficialUnresolvedOperationPersistence
    implements OfficialUnresolvedOperationPersistence {
  ClientPersistenceOfficialUnresolvedOperationPersistence(
    this._persistence, {
    this.section = defaultSection,
  });

  static const String defaultSection = 'officialUnresolvedOperations';

  final ClientPersistence _persistence;
  final String section;

  @override
  Future<Map<String, Object?>?> read() async {
    final snapshot = await _persistence.read();
    final raw = snapshot?[section];
    if (raw == null) return null;
    if (raw is! Map) {
      throw const FormatException('invalid_field: unresolvedOperationsSection');
    }
    return raw.cast<String, Object?>();
  }

  @override
  Future<void> write(Map<String, Object?> data) =>
      writeClientSection(_persistence, section, data);
}

/// Read-only registry of unresolved operations after migration. The runtime
/// must consult [isBlocked] before any external side-effecting action or
/// writeback: a blocked operation is never re-executed; the user may only
/// reconcile it or start an explicit independent local task.
final class OfficialUnresolvedOperationStore {
  OfficialUnresolvedOperationStore._(this._persistence, this._records);

  static const int schemaVersion = 1;

  static Future<OfficialUnresolvedOperationStore> load(
    OfficialUnresolvedOperationPersistence persistence,
  ) async {
    final raw = await persistence.read();
    if (raw == null) {
      return OfficialUnresolvedOperationStore._(
        persistence,
        <String, OfficialUnresolvedOperationRecord>{},
      );
    }
    final json = _restoreMap(raw, 'unresolvedOperations');
    final version = json['schemaVersion'];
    if (version is! int || version != schemaVersion) {
      throw const FormatException('unsupported_unresolved_operations_schema');
    }
    final rawRecords = json['records'];
    if (rawRecords is! Map) {
      throw const FormatException('invalid_field: unresolvedOperations.records');
    }
    final records = <String, OfficialUnresolvedOperationRecord>{};
    for (final entry in rawRecords.entries) {
      final key = entry.key;
      if (key is! String) {
        throw const FormatException('invalid_field: unresolvedOperations.key');
      }
      final record = OfficialUnresolvedOperationRecord.fromJson(entry.value);
      if (record.operationKey != key) {
        throw const FormatException('invalid_field: unresolvedOperations.key');
      }
      records[key] = record;
    }
    return OfficialUnresolvedOperationStore._(persistence, records);
  }

  final OfficialUnresolvedOperationPersistence _persistence;
  final Map<String, OfficialUnresolvedOperationRecord> _records;

  List<OfficialUnresolvedOperationRecord> get all =>
      List<OfficialUnresolvedOperationRecord>.unmodifiable(_records.values);

  OfficialUnresolvedOperationRecord? recordFor(String operationKey) =>
      _records[operationKey];

  /// True while the original operation stays unresolved: no automatic
  /// re-execution, no writeback. Always true for imported operations.
  bool isBlocked(String operationKey) => _records.containsKey(operationKey);

  bool hasIndependentLocalTask(String operationKey) =>
      _records[operationKey]?.hasIndependentLocalTask ?? false;

  /// Imports unresolved operations read-only. Idempotent: an existing record
  /// (including one that already has an independent local task marker) is kept
  /// unchanged, so a repeated restore cannot reset verification state.
  Future<int> importOperations(
    Iterable<OfficialUnresolvedOperation> operations, {
    required String batchId,
    int? nowMs,
  }) async {
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    var added = 0;
    var changed = false;
    final next = <String, OfficialUnresolvedOperationRecord>{..._records};
    for (final operation in operations) {
      if (next.containsKey(operation.operationKey)) continue;
      next[operation.operationKey] = OfficialUnresolvedOperationRecord(
        operationKey: operation.operationKey,
        kind: operation.kind,
        verificationState: operation.verificationState,
        sideEffect: operation.sideEffect,
        source: operation.source ?? 'migration',
        sourceGeneration: operation.sourceGeneration,
        batchId: batchId,
        updatedAtMs: now,
        resolution: OfficialUnresolvedOperationResolution.none,
      );
      added++;
      changed = true;
    }
    if (changed) {
      await _persist(next);
      _records
        ..clear()
        ..addAll(next);
    }
    return added;
  }

  /// Records the user's explicit choice to start an independent local task
  /// for a blocked operation: local-only, zero host writeback, and the
  /// original operation remains unresolved/read-only (this is not proof that
  /// the original did not run).
  Future<bool> markIndependentLocalTask(String operationKey, {int? nowMs}) async {
    final existing = _records[operationKey];
    if (existing == null) return false;
    if (existing.hasIndependentLocalTask) return true;
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final next = <String, OfficialUnresolvedOperationRecord>{
      ..._records,
      operationKey: OfficialUnresolvedOperationRecord(
        operationKey: existing.operationKey,
        kind: existing.kind,
        verificationState: existing.verificationState,
        sideEffect: existing.sideEffect,
        source: existing.source,
        sourceGeneration: existing.sourceGeneration,
        batchId: existing.batchId,
        updatedAtMs: now,
        resolution: OfficialUnresolvedOperationResolution.independentLocalTask,
      ),
    };
    await _persist(next);
    _records
      ..clear()
      ..addAll(next);
    return true;
  }

  /// Drops records matching [predicate] (identity invalidation). Returns the
  /// number of removed records. The caller decides scope: for a single-AI
  /// revoke pass a predicate keyed on the AI profile id; for logout/delete
  /// pass `(_) => true`.
  Future<int> removeWhere(
    bool Function(OfficialUnresolvedOperationRecord record) predicate,
  ) async {
    final next = <String, OfficialUnresolvedOperationRecord>{
      for (final entry in _records.entries)
        if (!predicate(entry.value)) entry.key: entry.value,
    };
    final removed = _records.length - next.length;
    if (removed == 0) return 0;
    await _persist(next);
    _records
      ..clear()
      ..addAll(next);
    return removed;
  }

  Future<void> _persist(Map<String, OfficialUnresolvedOperationRecord> records) =>
      _persistence.write(<String, Object?>{
        'schemaVersion': schemaVersion,
        'records': <String, Object?>{
          for (final entry in records.entries) entry.key: entry.value.toJson(),
        },
      });
}

// ---------------------------------------------------------------------------
// Receipt / result
// ---------------------------------------------------------------------------

final class OfficialMigrationRestoreReceipt {
  const OfficialMigrationRestoreReceipt({
    required this.batchId,
    required this.bundleDigest,
    required this.targetOwnerAccountId,
    required this.mode,
    required this.publishedAtMs,
    required this.mappingsActive,
    required this.mappingsNeedsRebuild,
    required this.mappingsTombstoned,
    required this.mappingsSkipped,
    required this.sessionArchivesImported,
    required this.sessionArchivesPending,
    required this.taskCheckpointsPending,
    required this.taskCheckpointsExpired,
    required this.taskCheckpointsCancelled,
    required this.taskCheckpointsDropped,
    required this.unresolvedOperations,
    required this.operationsPersisted,
    required this.pendingRebuild,
    required this.skippedDomains,
    required this.excluded,
    required this.approvedMemories,
    required this.fileIndex,
    required this.modelIndex,
    required this.missingModels,
  });

  final String batchId;
  final String bundleDigest;
  final String targetOwnerAccountId;
  final String mode;
  final int publishedAtMs;

  final int mappingsActive;
  final int mappingsNeedsRebuild;
  final int mappingsTombstoned;
  final int mappingsSkipped;

  final int sessionArchivesImported;
  final int sessionArchivesPending;

  final int taskCheckpointsPending;
  final int taskCheckpointsExpired;
  final int taskCheckpointsCancelled;
  final int taskCheckpointsDropped;

  /// `{operationKey, verificationState}` of every unresolved operation carried
  /// into the read-only registry.
  final List<Map<String, Object?>> unresolvedOperations;
  final bool operationsPersisted;

  /// `{logicalKey, sourceAiProfileId?, reason}` rows that could not become
  /// active and need a future rebuild.
  final List<Map<String, Object?>> pendingRebuild;
  final List<Map<String, Object?>> skippedDomains;
  final List<String> excluded;

  final int approvedMemories;
  final int fileIndex;
  final int modelIndex;

  /// Model asset ids flagged `missing` in the index — the UI must show a clear
  /// configuration prompt and fall back to the default persona.
  final List<String> missingModels;

  Map<String, Object?> toJson() => <String, Object?>{
    'batchId': batchId,
    'bundleDigest': bundleDigest,
    'targetOwnerAccountId': targetOwnerAccountId,
    'mode': mode,
    'publishedAtMs': publishedAtMs,
    'mappings': <String, Object?>{
      'active': mappingsActive,
      'needsRebuild': mappingsNeedsRebuild,
      'tombstoned': mappingsTombstoned,
      'skipped': mappingsSkipped,
    },
    'sessionArchives': <String, Object?>{
      'imported': sessionArchivesImported,
      'pending': sessionArchivesPending,
    },
    'taskCheckpoints': <String, Object?>{
      'pending': taskCheckpointsPending,
      'expired': taskCheckpointsExpired,
      'cancelled': taskCheckpointsCancelled,
      'dropped': taskCheckpointsDropped,
    },
    'unresolvedOperations': <Object?>[
      for (final item in unresolvedOperations) item,
    ],
    'operationsPersisted': operationsPersisted,
    'pendingRebuild': <Object?>[for (final item in pendingRebuild) item],
    'skippedDomains': <Object?>[for (final item in skippedDomains) item],
    'excluded': <Object?>[...excluded],
    'approvedMemories': approvedMemories,
    'fileIndex': fileIndex,
    'modelIndex': modelIndex,
    'missingModels': <Object?>[...missingModels],
  };

  factory OfficialMigrationRestoreReceipt.fromJson(Object? raw) {
    final json = _restoreMap(raw, 'receipt');
    String text(Object? value, String key) {
      if (value is! String || value.isEmpty) {
        throw FormatException('invalid_field: $key');
      }
      return value;
    }

    int integer(Object? value, String key) {
      if (value is! int || value < 0) throw FormatException('invalid_field: $key');
      return value;
    }

    Map<String, Object?> sub(Object? value, String key) =>
        _restoreMap(value, 'receipt.$key');
    final mappings = sub(json['mappings'], 'mappings');
    final archives = sub(json['sessionArchives'], 'sessionArchives');
    final checkpoints = sub(json['taskCheckpoints'], 'taskCheckpoints');
    List<Map<String, Object?>> maps(Object? value, String key) {
      if (value is! List) throw FormatException('invalid_field: receipt.$key');
      return <Map<String, Object?>>[
        for (final item in value) _restoreMap(item, 'receipt.$key'),
      ];
    }

    List<String> strings(Object? value, String key) {
      if (value is! List) throw FormatException('invalid_field: receipt.$key');
      return <String>[
        for (final item in value)
          if (item is String)
            item
          else
            throw FormatException('invalid_field: receipt.$key'),
      ];
    }

    final persisted = json['operationsPersisted'];
    if (persisted is! bool) {
      throw const FormatException('invalid_field: receipt.operationsPersisted');
    }
    return OfficialMigrationRestoreReceipt(
      batchId: text(json['batchId'], 'receipt.batchId'),
      bundleDigest: text(json['bundleDigest'], 'receipt.bundleDigest'),
      targetOwnerAccountId: text(
        json['targetOwnerAccountId'],
        'receipt.targetOwnerAccountId',
      ),
      mode: text(json['mode'], 'receipt.mode'),
      publishedAtMs: integer(json['publishedAtMs'], 'receipt.publishedAtMs'),
      mappingsActive: integer(mappings['active'], 'mappings.active'),
      mappingsNeedsRebuild: integer(
        mappings['needsRebuild'],
        'mappings.needsRebuild',
      ),
      mappingsTombstoned: integer(
        mappings['tombstoned'],
        'mappings.tombstoned',
      ),
      mappingsSkipped: integer(mappings['skipped'], 'mappings.skipped'),
      sessionArchivesImported: integer(archives['imported'], 'archives.imported'),
      sessionArchivesPending: integer(archives['pending'], 'archives.pending'),
      taskCheckpointsPending: integer(
        checkpoints['pending'],
        'taskCheckpoints.pending',
      ),
      taskCheckpointsExpired: integer(
        checkpoints['expired'],
        'taskCheckpoints.expired',
      ),
      taskCheckpointsCancelled: integer(
        checkpoints['cancelled'],
        'taskCheckpoints.cancelled',
      ),
      taskCheckpointsDropped: integer(
        checkpoints['dropped'],
        'taskCheckpoints.dropped',
      ),
      unresolvedOperations: maps(
        json['unresolvedOperations'],
        'unresolvedOperations',
      ),
      operationsPersisted: persisted,
      pendingRebuild: maps(json['pendingRebuild'], 'pendingRebuild'),
      skippedDomains: maps(json['skippedDomains'], 'skippedDomains'),
      excluded: strings(json['excluded'], 'excluded'),
      approvedMemories: integer(json['approvedMemories'], 'receipt.approvedMemories'),
      fileIndex: integer(json['fileIndex'], 'receipt.fileIndex'),
      modelIndex: integer(json['modelIndex'], 'receipt.modelIndex'),
      missingModels: strings(json['missingModels'], 'receipt.missingModels'),
    );
  }
}

enum OfficialMigrationRestoreOutcome { published, alreadyPublished, rejected, failed }

final class OfficialMigrationRestoreResult {
  const OfficialMigrationRestoreResult._({
    required this.batchId,
    required this.bundleDigest,
    required this.outcome,
    this.receipt,
    this.code,
    this.message,
  });

  final String batchId;
  final String bundleDigest;
  final OfficialMigrationRestoreOutcome outcome;
  final OfficialMigrationRestoreReceipt? receipt;
  final String? code;
  final String? message;

  bool get ok =>
      outcome == OfficialMigrationRestoreOutcome.published ||
      outcome == OfficialMigrationRestoreOutcome.alreadyPublished;
}

// ---------------------------------------------------------------------------
// Service
// ---------------------------------------------------------------------------

/// Restore orchestrator. Every port is optional; a missing port is reported
/// honestly in `skippedDomains` / `pendingRebuild`, never faked.
final class OfficialMigrationRestoreService {
  OfficialMigrationRestoreService({
    required this.mappingStore,
    this.journal,
    this.bindingRebuilder,
    this.archiveImporter,
    this.taskCheckpointPort,
    this.unresolvedOperationStore,
    int Function()? clock,
  }) : _clock = clock ?? (() => DateTime.now().millisecondsSinceEpoch);

  final OfficialSessionMappingStore mappingStore;
  final OfficialMigrationRestoreJournal? journal;
  final OfficialMigrationBindingRebuilder? bindingRebuilder;
  final OfficialMigrationArchiveImporter? archiveImporter;
  final OfficialTaskCheckpointPort? taskCheckpointPort;
  final OfficialUnresolvedOperationStore? unresolvedOperationStore;
  final int Function() _clock;

  Future<OfficialMigrationRestoreResult> restore(
    OfficialMigrationBundle bundle, {
    required OfficialMigrationRestoreTarget target,
    List<OfficialE1ObjectMapEntry> e1ObjectMap = const <OfficialE1ObjectMapEntry>[],
    OfficialMigrationRestoreOptions options = const OfficialMigrationRestoreOptions(),
  }) async {
    final now = _clock();
    final batchId = officialMigrationRestoreBatchId(
      bundle.bundleDigest,
      target.ownerAccountId,
    );
    final digest = bundle.bundleDigest;
    OfficialMigrationRestoreResult result(
      OfficialMigrationRestoreOutcome outcome, {
      OfficialMigrationRestoreReceipt? receipt,
      String? code,
      String? message,
    }) => OfficialMigrationRestoreResult._(
      batchId: batchId,
      bundleDigest: digest,
      outcome: outcome,
      receipt: receipt,
      code: code,
      message: message,
    );

    if (target.ownerAccountId.trim().isEmpty ||
        target.ownerAccountId.length > 256) {
      return result(
        OfficialMigrationRestoreOutcome.rejected,
        code: 'invalid_target',
        message: '迁移目标无效',
      );
    }
    if (!OfficialMigrationModes.all.contains(target.mode)) {
      return result(
        OfficialMigrationRestoreOutcome.rejected,
        code: 'invalid_mode',
        message: '迁移模式无效',
      );
    }
    if (bundle.mode != target.mode && !options.allowModeChange) {
      return result(
        OfficialMigrationRestoreOutcome.rejected,
        code: 'mode_mismatch',
        message: '迁移包模式与当前模式不一致',
      );
    }

    // Repeated published batch: original receipt, zero mutation.
    OfficialMigrationRestoreState? existing;
    try {
      existing = await journal?.read(batchId);
    } catch (_) {
      return result(
        OfficialMigrationRestoreOutcome.failed,
        code: 'journal_unreadable',
        message: '迁移批次记录无法读取',
      );
    }
    if (existing != null &&
        existing.phase == OfficialMigrationRestorePhases.published) {
      try {
        final receipt = OfficialMigrationRestoreReceipt.fromJson(
          existing.receiptJson,
        );
        return result(
          OfficialMigrationRestoreOutcome.alreadyPublished,
          receipt: receipt,
        );
      } catch (_) {
        return result(
          OfficialMigrationRestoreOutcome.failed,
          code: 'journal_corrupt',
          message: '迁移批次回执损坏',
        );
      }
    }
    if (existing != null &&
        (existing.bundleDigest != digest ||
            existing.targetOwnerAccountId != target.ownerAccountId)) {
      return result(
        OfficialMigrationRestoreOutcome.failed,
        code: 'batch_conflict',
        message: '迁移批次标识冲突',
      );
    }
    final createdAt = existing?.createdAtMs ?? now;

    Future<void> writeState(
      String phase, {
      Map<String, Object?>? receipt,
      Map<String, Object?>? indexes,
      String? code,
      String? message,
    }) async {
      final state = OfficialMigrationRestoreState(
        batchId: batchId,
        bundleDigest: digest,
        targetOwnerAccountId: target.ownerAccountId,
        mode: target.mode,
        phase: phase,
        createdAtMs: createdAt,
        updatedAtMs: _clock(),
        receiptJson: receipt,
        indexesJson: indexes,
        failureCode: code,
        failureMessage: message,
      );
      await journal?.write(state);
    }

    Future<OfficialMigrationRestoreResult> fail(String code, String message) async {
      try {
        await writeState(
          OfficialMigrationRestorePhases.failed,
          code: code,
          message: message,
        );
      } catch (_) {
        // The failure result is returned regardless; journal is best effort.
      }
      return result(
        OfficialMigrationRestoreOutcome.failed,
        code: code,
        message: message,
      );
    }

    try {
      // --- stage: no live mutation yet ------------------------------------
      await writeState(OfficialMigrationRestorePhases.staged);
    } catch (_) {
      return result(
        OfficialMigrationRestoreOutcome.failed,
        code: 'journal_write_failed',
        message: '无法记录迁移批次',
      );
    }

    try {
      final mappingExport = bundle.mappingExport;
      final hasActiveMappings =
          mappingExport != null &&
          mappingExport.mappings.any((mapping) => mapping.isActive);

      // --- rebuild bindings from E1 mappings / local identity -------------
      var targetBindings = <String, OfficialMappingTargetBinding>{};
      if (mappingExport != null && mappingExport.mappings.isNotEmpty) {
        List<OfficialMigrationAiBinding> resolved = const [];
        if (bindingRebuilder != null) {
          try {
            resolved = await bindingRebuilder!(
              OfficialMigrationBindingRequest(
                bundleDigest: digest,
                mode: target.mode,
                sourceOwnerAccountId: bundle.sourceOwnerAccountId,
                targetOwnerAccountId: target.ownerAccountId,
                sourceAiProfiles: bundle.aiProfiles,
                e1ObjectMap: e1ObjectMap,
              ),
            );
          } catch (_) {
            return await fail('binding_rebuilder_failed', '目标 AI 绑定重建失败');
          }
        }
        targetBindings = <String, OfficialMappingTargetBinding>{
          for (final binding in resolved)
            if (binding.sourceAiProfileId.trim().isNotEmpty &&
                binding.targetAiProfileId.trim().isNotEmpty &&
                binding.targetAiAccountId.trim().isNotEmpty &&
                binding.targetAiDisplayName.trim().isNotEmpty &&
                binding.bindingDigest.trim().isNotEmpty &&
                binding.personaVersion >= 1 &&
                binding.authGeneration >= 0 &&
                binding.targetOwnerAccountId == target.ownerAccountId)
              binding.sourceAiProfileId: OfficialMappingTargetBinding(
                sourceAiProfileId: binding.sourceAiProfileId,
                targetOwnerAccountId: target.ownerAccountId,
                targetAiProfileId: binding.targetAiProfileId,
                targetAiAccountId: binding.targetAiAccountId,
                targetAiDisplayName: binding.targetAiDisplayName,
                personaVersion: binding.personaVersion,
                authGeneration: binding.authGeneration,
                bindingDigest: binding.bindingDigest,
                workspaceId: binding.workspaceId,
              ),
        };
      }

      // --- plan mappings (pure) -------------------------------------------
      final mappingPlan = mappingExport == null
          ? null
          : mappingStore.planMigrationImport(
              export: mappingExport,
              batchId: batchId,
              targetOwnerAccountId: target.ownerAccountId,
              targetBindings: targetBindings,
              nowMs: now,
            );
      if (mappingPlan != null &&
          options.strictBindings &&
          mappingPlan.count(OfficialMappingMigrationDisposition.unbindable) > 0) {
        return await fail('missing_ai_binding', '迁移包中的 AI 档案缺少目标映射');
      }

      // --- publish: idempotent archive import + mapping rewrite -----------
      final archiveBySession = <String, OfficialMigrationArchiveEntry>{
        for (final archive in bundle.sessionArchives)
          archive.sessionId: archive,
      };
      final importedArchives = <String, OfficialMigrationArchiveBinding?>{};
      if (mappingPlan != null && hasActiveMappings) {
        // A mapping is active in the plan only when it can be bound to a
        // target AI; active rows needing a new session call the importer.
        Future<OfficialMigrationArchiveBinding?> bindArchive(
          OfficialSessionMapping source,
          String batchId,
        ) async {
          final entry = archiveBySession[source.sessionId];
          if (archiveImporter == null || entry == null) {
            return null;
          }
          if (importedArchives.containsKey(entry.archiveId)) {
            return importedArchives[entry.archiveId];
          }
          final binding = targetBindings[source.aiProfileId];
          OfficialMigrationArchiveBinding? imported;
          try {
            imported = await archiveImporter!(
              OfficialMigrationArchiveRequest(
                batchId: batchId,
                entry: entry,
                targetOwnerAccountId: target.ownerAccountId,
                targetAiProfileId: binding?.targetAiProfileId ?? '',
              ),
            );
          } catch (_) {
            imported = null;
          }
          importedArchives[entry.archiveId] = imported;
          if (imported == null || imported.sessionId.trim().isEmpty) {
            return null;
          }
          return imported;
        }

        await mappingStore.applyMigrationImport(
          mappingPlan,
          bindArchive: bindArchive,
          nowMs: now,
        );
      }
      final planActive =
          mappingPlan?.count(OfficialMappingMigrationDisposition.activeImported) ?? 0;
      final planNeedsRebuild =
          mappingPlan?.count(OfficialMappingMigrationDisposition.needsRebuildImported) ??
          0;
      final planUnbindable =
          mappingPlan?.count(OfficialMappingMigrationDisposition.unbindable) ?? 0;
      final planAlreadyTombstoned =
          mappingPlan?.count(OfficialMappingMigrationDisposition.alreadyTombstoned) ??
          0;
      final planRetiredOrRevoked =
          (mappingPlan?.count(OfficialMappingMigrationDisposition.retired) ?? 0) +
          (mappingPlan?.count(OfficialMappingMigrationDisposition.revoked) ?? 0);

      // --- task checkpoints: PENDING + execution_unknown, no auto-resume ----
      final skippedDomains = <Map<String, Object?>>[];
      var checkpointsPending = 0;
      var checkpointsExpired = 0;
      var checkpointsCancelled = 0;
      var checkpointsDropped = 0;
      if (bundle.taskCheckpoints.isNotEmpty) {
        if (taskCheckpointPort == null) {
          skippedDomains.add(<String, Object?>{
            'domain': 'taskCheckpoints',
            'reason': 'port_unavailable',
          });
        } else {
          // Report counts are deterministic for the batch; the actual import
          // skips slots that already exist (idempotent resume).
          final report = officialPrepareTaskCheckpointsForImport(
            source: bundle.taskCheckpoints,
            sourceAccountId: bundle.sourceOwnerAccountId,
            targetAccountId: target.ownerAccountId,
            nowMs: now,
          );
          checkpointsPending = report.pending;
          checkpointsExpired = report.expired;
          checkpointsCancelled = report.cancelled;
          checkpointsDropped = report.droppedOtherAccount;
          Set<String> existingIds;
          try {
            existingIds = <String>{
              for (final checkpoint in await taskCheckpointPort!
                  .exportTaskCheckpoints(ownerAccountId: target.ownerAccountId))
                checkpoint.slotId,
            };
          } catch (_) {
            existingIds = <String>{};
            skippedDomains.add(<String, Object?>{
              'domain': 'taskCheckpoints',
              'reason': 'port_unavailable',
            });
          }
          if (!skippedDomains.any((entry) => entry['domain'] == 'taskCheckpoints')) {
            final toImport = officialPrepareTaskCheckpointsForImport(
              source: bundle.taskCheckpoints,
              sourceAccountId: bundle.sourceOwnerAccountId,
              targetAccountId: target.ownerAccountId,
              nowMs: now,
              existingSlotIds: existingIds,
            );
            if (toImport.checkpoints.isNotEmpty) {
              try {
                await taskCheckpointPort!.importTaskCheckpoints(
                  ownerAccountId: target.ownerAccountId,
                  batchId: batchId,
                  checkpoints: toImport.checkpoints,
                );
              } catch (_) {
                return await fail(
                  'task_checkpoint_import_failed',
                  '任务检查点导入失败',
                );
              }
            }
          }
        }
      }

      // --- unresolved external operations: keep read-only ------------------
      final unresolved = <Map<String, Object?>>[
        for (final operation in bundle.unresolvedOperations)
          <String, Object?>{
            'operationKey': operation.operationKey,
            'verificationState': operation.verificationState,
          },
      ];
      var operationsPersisted = false;
      if (bundle.unresolvedOperations.isNotEmpty &&
          unresolvedOperationStore != null) {
        try {
          await unresolvedOperationStore!.importOperations(
            bundle.unresolvedOperations,
            batchId: batchId,
            nowMs: now,
          );
          operationsPersisted = true;
        } catch (_) {
          return await fail(
            'unresolved_operation_import_failed',
            '未决操作登记失败',
          );
        }
      }

      // --- receipt + indexes snapshot ---------------------------------------
      final missingModels = <String>[
        for (final model in bundle.modelIndex)
          if (model.missing) model.assetId,
      ];
      // Deterministic pending list: unbindable rows (no target identity), rows
      // imported as needs_rebuild, and active rows whose archive could not be
      // imported.
      final pendingRows = <Map<String, Object?>>[];
      var newActive = 0;
      var newNeedsRebuild = 0;
      if (mappingPlan != null) {
        for (final row in mappingPlan.rows) {
          final source = row.source;
          switch (row.disposition) {
            case OfficialMappingMigrationDisposition.unbindable:
              pendingRows.add(<String, Object?>{
                'logicalKey': source.logicalKey,
                if (source.aiProfileId.isNotEmpty)
                  'sourceAiProfileId': source.aiProfileId,
                'reason': 'missing_ai_binding',
              });
            case OfficialMappingMigrationDisposition.needsRebuildImported:
              pendingRows.add(<String, Object?>{
                'logicalKey': row.targetKey!,
                'sourceAiProfileId': source.aiProfileId,
                'reason': 'archive_unavailable',
              });
            case OfficialMappingMigrationDisposition.activeReady:
              final target = mappingStore.mappingFor(row.targetKey!);
              if (target != null &&
                  target.importBatchId == batchId &&
                  target.isActive) {
                newActive++;
              } else if (target != null &&
                  target.importBatchId == batchId &&
                  target.state == OfficialSessionMappingState.needsRebuild) {
                newNeedsRebuild++;
                pendingRows.add(<String, Object?>{
                  'logicalKey': row.targetKey!,
                  'sourceAiProfileId': source.aiProfileId,
                  'reason': 'archive_unavailable',
                });
              }
            case OfficialMappingMigrationDisposition.activeImported:
            case OfficialMappingMigrationDisposition.retired:
            case OfficialMappingMigrationDisposition.revoked:
            case OfficialMappingMigrationDisposition.alreadyTombstoned:
              break;
          }
        }
      }
      final activeTotal = planActive + newActive;
      final needsRebuildTotal = planNeedsRebuild + newNeedsRebuild;
      final tombstonedTotal = planRetiredOrRevoked + planAlreadyTombstoned;

      if (bundle.sessionArchives.isNotEmpty && archiveImporter == null) {
        skippedDomains.add(<String, Object?>{
          'domain': 'sessionArchives',
          'reason': 'archive_importer_unavailable',
        });
      }

      final receipt = OfficialMigrationRestoreReceipt(
        batchId: batchId,
        bundleDigest: digest,
        targetOwnerAccountId: target.ownerAccountId,
        mode: target.mode,
        publishedAtMs: now,
        mappingsActive: activeTotal,
        mappingsNeedsRebuild: needsRebuildTotal,
        mappingsTombstoned: tombstonedTotal,
        mappingsSkipped: planUnbindable,
        sessionArchivesImported: activeTotal,
        sessionArchivesPending: needsRebuildTotal,
        taskCheckpointsPending: checkpointsPending,
        taskCheckpointsExpired: checkpointsExpired,
        taskCheckpointsCancelled: checkpointsCancelled,
        taskCheckpointsDropped: checkpointsDropped,
        unresolvedOperations: unresolved,
        operationsPersisted: operationsPersisted,
        pendingRebuild: pendingRows,
        skippedDomains: skippedDomains,
        excluded: bundle.excluded,
        approvedMemories: bundle.approvedMemories.length,
        fileIndex: bundle.fileIndex.length,
        modelIndex: bundle.modelIndex.length,
        missingModels: missingModels,
      );
      final indexes = <String, Object?>{
        'approvedMemories': <Object?>[
          for (final memory in bundle.approvedMemories) memory.toJson(),
        ],
        'fileIndex': <Object?>[
          for (final entry in bundle.fileIndex) entry.toJson(),
        ],
        'modelIndex': <Object?>[
          for (final entry in bundle.modelIndex) entry.toJson(),
        ],
        'missingModels': <Object?>[...missingModels],
      };
      try {
        await writeState(
          OfficialMigrationRestorePhases.published,
          receipt: receipt.toJson(),
          indexes: indexes,
        );
      } catch (_) {
        return result(
          OfficialMigrationRestoreOutcome.failed,
          code: 'journal_write_failed',
          message: '迁移批次回执保存失败',
        );
      }
      return result(OfficialMigrationRestoreOutcome.published, receipt: receipt);
    } catch (_) {
      return await fail('restore_failed', '迁移恢复未完成');
    }
  }
}

Map<String, Object?> _restoreMap(Object? raw, String what) {
  if (raw is! Map) throw FormatException('invalid_field: $what');
  final out = <String, Object?>{};
  for (final entry in raw.entries) {
    if (entry.key is! String) throw FormatException('invalid_field: $what');
    out[entry.key as String] = entry.value;
  }
  return out;
}
