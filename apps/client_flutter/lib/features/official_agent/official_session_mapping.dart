/// R3/G3b PR2 durable session mapping + source map (client-local).
///
/// The mapping/generation authority lives in the phone's account-scoped
/// encrypted [ClientPersistence] (new section `officialAgentSessionMapping`),
/// never in the Jingyu server or the remote host:
///
/// * [OfficialSessionMapping] — logical mapping key → current DSH session,
///   history generation, auth/persona binding stamp, expected boundary,
///   source watermarks, seed digest, import batch and state;
/// * [OfficialSessionSourceMap] — the imported source messages with their
///   SHA-256 digests, revisions and DSH event offsets (identity is the stable
///   source ID only; no message text is stored);
/// * retired tombstones — every retired session ID and generation is kept so
///   an old generation can never be resurrected by a late or restarted writer.
///
/// Writes are single-checkpoint: mapping + source map go into one section
/// write (failure leaves memory and storage unchanged). The store fails closed
/// on an unknown schema version, a malformed section or a malformed record;
/// callers must then treat the old session as unusable and rebuild.
library;

import 'dart:convert';

import 'package:jingyu_client_kit/jingyu_client_kit.dart'
    show ClientPersistence, writeClientSection;
import 'package:jingyu_core/official_session.dart';

/// Section name used inside the account-scoped encrypted persistence.
const String officialSessionMappingSection = 'officialAgentSessionMapping';

/// Current schema version of the mapping section.
const int officialSessionMappingSchemaVersion = 1;

/// Stable logical mapping key (`owner`, `aiProfile`, `conversation`), using
/// the same separator as the PR1 import journal so both layers index alike.
String officialSessionLogicalKey(
  String ownerAccountId,
  String aiProfileId,
  String conversationId,
) => '$ownerAccountId\u0000$aiProfileId\u0000$conversationId';

/// Lifecycle of one mapping row.
enum OfficialSessionMappingState {
  active('active'),
  needsRebuild('needs_rebuild'),
  retired('retired'),
  revoked('revoked');

  const OfficialSessionMappingState(this.wire);
  final String wire;

  static OfficialSessionMappingState parse(Object? raw) {
    for (final state in values) {
      if (state.wire == raw) return state;
    }
    throw const FormatException('invalid_field: mapping.state');
  }
}

/// One durable logical mapping. The stored JSON never contains message or
/// persona text.
final class OfficialSessionMapping {
  const OfficialSessionMapping({
    required this.ownerAccountId,
    required this.aiProfileId,
    required this.aiAccountId,
    required this.aiDisplayName,
    required this.conversationId,
    this.workspaceId,
    required this.sessionId,
    required this.sessionGeneration,
    required this.authGeneration,
    required this.personaVersion,
    required this.bindingDigest,
    required this.expectedBoundary,
    required this.sourceCutoffSeq,
    required this.sourceRevision,
    this.firstVisibleSeq,
    required this.seedDigest,
    required this.importBatchId,
    required this.state,
    this.retiredReason,
    required this.createdAtMs,
    required this.updatedAtMs,
  });

  final String ownerAccountId;
  final String aiProfileId;
  final String aiAccountId;
  final String aiDisplayName;
  final String conversationId;
  final String? workspaceId;

  /// Current DSH session of this mapping (stays the same across an append).
  final String sessionId;

  /// Monotonic mapping/history generation (bumped by every new DSH session).
  final int sessionGeneration;

  final int authGeneration;
  final int personaVersion;

  /// Local G3a evidence digest (stable across DSH runtime restarts).
  final String bindingDigest;

  /// Exclusive end offset of the verified imported DSH log.
  final int expectedBoundary;

  final int sourceCutoffSeq;
  final int sourceRevision;
  final int? firstVisibleSeq;

  /// Digest of the validated seed that produced this generation.
  final String seedDigest;
  final String importBatchId;
  final OfficialSessionMappingState state;
  final String? retiredReason;
  final int createdAtMs;
  final int updatedAtMs;

  String get logicalKey =>
      officialSessionLogicalKey(ownerAccountId, aiProfileId, conversationId);

  bool get isActive => state == OfficialSessionMappingState.active;

  /// Binding/authorization stamp used by the generation rules.
  OfficialSessionBindingStamp get bindingStamp => OfficialSessionBindingStamp(
    ownerAccountId: ownerAccountId,
    aiProfileId: aiProfileId,
    aiAccountId: aiAccountId,
    conversationId: conversationId,
    personaVersion: personaVersion,
    authGeneration: authGeneration,
    bindingDigest: bindingDigest,
  );

  /// History state compared against a fresh selection.
  OfficialSessionHistoryState historyState(OfficialSessionSourceMap sourceMap) {
    if (sourceMap.logicalKey != logicalKey) {
      throw const FormatException('mapping/source map key mismatch');
    }
    return OfficialSessionHistoryState(
      sessionId: sessionId,
      sessionGeneration: sessionGeneration,
      expectedBoundary: expectedBoundary,
      sourceCutoffSeq: sourceCutoffSeq,
      sourceRevision: sourceRevision,
      firstVisibleSeq: firstVisibleSeq,
      seedDigest: seedDigest,
      sources: sourceMap.sources,
    );
  }

  OfficialSessionMapping copyWith({
    String? workspaceId,
    int? expectedBoundary,
    int? sourceCutoffSeq,
    int? sourceRevision,
    Object? firstVisibleSeq = _unset,
    String? seedDigest,
    OfficialSessionMappingState? state,
    Object? retiredReason = _unset,
    int? updatedAtMs,
  }) => OfficialSessionMapping(
    ownerAccountId: ownerAccountId,
    aiProfileId: aiProfileId,
    aiAccountId: aiAccountId,
    aiDisplayName: aiDisplayName,
    conversationId: conversationId,
    workspaceId: workspaceId ?? this.workspaceId,
    sessionId: sessionId,
    sessionGeneration: sessionGeneration,
    authGeneration: authGeneration,
    personaVersion: personaVersion,
    bindingDigest: bindingDigest,
    expectedBoundary: expectedBoundary ?? this.expectedBoundary,
    sourceCutoffSeq: sourceCutoffSeq ?? this.sourceCutoffSeq,
    sourceRevision: sourceRevision ?? this.sourceRevision,
    firstVisibleSeq: identical(firstVisibleSeq, _unset)
        ? this.firstVisibleSeq
        : firstVisibleSeq as int?,
    seedDigest: seedDigest ?? this.seedDigest,
    importBatchId: importBatchId,
    state: state ?? this.state,
    retiredReason: identical(retiredReason, _unset)
        ? this.retiredReason
        : retiredReason as String?,
    createdAtMs: createdAtMs,
    updatedAtMs: updatedAtMs ?? this.updatedAtMs,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'ownerAccountId': ownerAccountId,
    'aiProfileId': aiProfileId,
    'aiAccountId': aiAccountId,
    'aiDisplayName': aiDisplayName,
    'conversationId': conversationId,
    if (workspaceId != null) 'workspaceId': workspaceId,
    'sessionId': sessionId,
    'sessionGeneration': sessionGeneration,
    'authGeneration': authGeneration,
    'personaVersion': personaVersion,
    'bindingDigest': bindingDigest,
    'expectedBoundary': expectedBoundary,
    'sourceCutoffSeq': sourceCutoffSeq,
    'sourceRevision': sourceRevision,
    if (firstVisibleSeq != null) 'firstVisibleSeq': firstVisibleSeq,
    'seedDigest': seedDigest,
    'importBatchId': importBatchId,
    'state': state.wire,
    if (retiredReason != null) 'retiredReason': retiredReason,
    'createdAtMs': createdAtMs,
    'updatedAtMs': updatedAtMs,
  };

  factory OfficialSessionMapping.fromJson(Object? raw) {
    final json = _map(raw, 'mapping');
    final generation = _int(
      json['sessionGeneration'],
      'mapping.sessionGeneration',
      min: 1,
    );
    final authGeneration = _int(
      json['authGeneration'],
      'mapping.authGeneration',
    );
    final personaVersion = _int(
      json['personaVersion'],
      'mapping.personaVersion',
      min: 1,
    );
    final state = OfficialSessionMappingState.parse(json['state']);
    final retiredReason = json['retiredReason'] == null
        ? null
        : _text(json['retiredReason'], 'mapping.retiredReason');
    return OfficialSessionMapping(
      ownerAccountId: _text(json['ownerAccountId'], 'mapping.ownerAccountId'),
      aiProfileId: _text(json['aiProfileId'], 'mapping.aiProfileId'),
      aiAccountId: _text(json['aiAccountId'], 'mapping.aiAccountId'),
      aiDisplayName: _text(json['aiDisplayName'], 'mapping.aiDisplayName'),
      conversationId: _text(json['conversationId'], 'mapping.conversationId'),
      workspaceId: json['workspaceId'] == null
          ? null
          : _text(json['workspaceId'], 'mapping.workspaceId'),
      sessionId: _text(json['sessionId'], 'mapping.sessionId'),
      sessionGeneration: generation,
      authGeneration: authGeneration,
      personaVersion: personaVersion,
      bindingDigest: _text(json['bindingDigest'], 'mapping.bindingDigest'),
      expectedBoundary: _int(
        json['expectedBoundary'],
        'mapping.expectedBoundary',
      ),
      sourceCutoffSeq: _int(
        json['sourceCutoffSeq'],
        'mapping.sourceCutoffSeq',
      ),
      sourceRevision: _int(json['sourceRevision'], 'mapping.sourceRevision'),
      firstVisibleSeq: _optInt(
        json['firstVisibleSeq'],
        'mapping.firstVisibleSeq',
      ),
      seedDigest: _text(json['seedDigest'], 'mapping.seedDigest'),
      importBatchId: _text(json['importBatchId'], 'mapping.importBatchId'),
      state: state,
      retiredReason: retiredReason,
      createdAtMs: _int(json['createdAtMs'], 'mapping.createdAtMs'),
      updatedAtMs: _int(json['updatedAtMs'], 'mapping.updatedAtMs'),
    );
  }
}

/// The imported source snapshot of one mapping.
final class OfficialSessionSourceMap {
  const OfficialSessionSourceMap({
    required this.ownerAccountId,
    required this.aiProfileId,
    required this.conversationId,
    required this.sources,
    required this.updatedAtMs,
  });

  final String ownerAccountId;
  final String aiProfileId;
  final String conversationId;
  final List<OfficialSessionSourceRecord> sources;
  final int updatedAtMs;

  String get logicalKey =>
      officialSessionLogicalKey(ownerAccountId, aiProfileId, conversationId);

  Map<String, Object?> toJson() => <String, Object?>{
    'ownerAccountId': ownerAccountId,
    'aiProfileId': aiProfileId,
    'conversationId': conversationId,
    'sources': <Object?>[for (final source in sources) source.toJson()],
    'updatedAtMs': updatedAtMs,
  };

  factory OfficialSessionSourceMap.fromJson(Object? raw) {
    final json = _map(raw, 'sourceMap');
    final rawSources = json['sources'];
    if (rawSources is! List) {
      throw const FormatException('invalid_field: sourceMap.sources');
    }
    return OfficialSessionSourceMap(
      ownerAccountId: _text(
        json['ownerAccountId'],
        'sourceMap.ownerAccountId',
      ),
      aiProfileId: _text(json['aiProfileId'], 'sourceMap.aiProfileId'),
      conversationId: _text(
        json['conversationId'],
        'sourceMap.conversationId',
      ),
      sources: List<OfficialSessionSourceRecord>.unmodifiable(
        <OfficialSessionSourceRecord>[
          for (final item in rawSources)
            OfficialSessionSourceRecord.fromJson(item),
        ],
      ),
      updatedAtMs: _int(json['updatedAtMs'], 'sourceMap.updatedAtMs'),
    );
  }
}

/// One retired tombstone: a session ID/generation that can never come back.
final class OfficialSessionRetiredRecord {
  const OfficialSessionRetiredRecord({
    required this.sessionId,
    required this.sessionGeneration,
    required this.authGeneration,
    required this.reason,
    required this.retiredAtMs,
  });

  final String sessionId;
  final int sessionGeneration;
  final int authGeneration;
  final String reason;
  final int retiredAtMs;

  Map<String, Object?> toJson() => <String, Object?>{
    'sessionId': sessionId,
    'sessionGeneration': sessionGeneration,
    'authGeneration': authGeneration,
    'reason': reason,
    'retiredAtMs': retiredAtMs,
  };

  factory OfficialSessionRetiredRecord.fromJson(Object? raw) {
    final json = _map(raw, 'retired');
    return OfficialSessionRetiredRecord(
      sessionId: _text(json['sessionId'], 'retired.sessionId'),
      sessionGeneration: _int(
        json['sessionGeneration'],
        'retired.sessionGeneration',
        min: 1,
      ),
      authGeneration: _int(
        json['authGeneration'],
        'retired.authGeneration',
      ),
      reason: _text(json['reason'], 'retired.reason'),
      retiredAtMs: _int(json['retiredAtMs'], 'retired.retiredAtMs'),
    );
  }
}

/// Persistence seam for the mapping section.
abstract interface class OfficialSessionMappingPersistence {
  Future<Map<String, Object?>?> read();
  Future<void> write(Map<String, Object?> data);
}

/// Durable test/offline double.
final class InMemoryOfficialSessionMappingPersistence
    implements OfficialSessionMappingPersistence {
  InMemoryOfficialSessionMappingPersistence([Map<String, Object?>? initial])
    : _data = initial == null ? null : _clone(initial);

  Map<String, Object?>? _data;
  int writeAttempts = 0;

  @override
  Future<Map<String, Object?>?> read() async =>
      _data == null ? null : _clone(_data!);

  @override
  Future<void> write(Map<String, Object?> data) async {
    writeAttempts++;
    _data = _clone(data);
  }
}

/// Stores the mapping section in the existing account-scoped encrypted
/// [ClientPersistence] (Android: Keystore vault).
final class ClientPersistenceOfficialSessionMappingPersistence
    implements OfficialSessionMappingPersistence {
  ClientPersistenceOfficialSessionMappingPersistence(
    this._persistence, {
    this.section = officialSessionMappingSection,
  });

  static const String defaultSection = officialSessionMappingSection;

  final ClientPersistence _persistence;
  final String section;

  @override
  Future<Map<String, Object?>?> read() async {
    final snapshot = await _persistence.read();
    final raw = snapshot?[section];
    if (raw == null) return null;
    if (raw is! Map) {
      throw const FormatException('invalid_field: sessionMappingSection');
    }
    final out = <String, Object?>{};
    for (final entry in raw.entries) {
      final key = entry.key;
      if (key is! String) {
        throw const FormatException('invalid_field: sessionMappingSection');
      }
      out[key] = entry.value;
    }
    return out;
  }

  @override
  Future<void> write(Map<String, Object?> data) =>
      writeClientSection(_persistence, section, data);
}

/// A CAS / tombstone / state conflict. Never carries history text.
final class OfficialSessionMappingConflict implements Exception {
  const OfficialSessionMappingConflict(this.code);
  final String code;

  @override
  String toString() => 'OfficialSessionMappingConflict($code)';
}

/// Account-scoped durable store of mappings, source maps and tombstones.
final class OfficialSessionMappingStore {
  OfficialSessionMappingStore._(
    this._persistence,
    this._mappings,
    this._sourceMaps,
    this._retired,
  );

  static const int schemaVersion = officialSessionMappingSchemaVersion;

  /// Loads and validates the section. A missing section is an empty store; a
  /// malformed section, a wrong/missing/higher schema version or an invalid
  /// record throws [FormatException] so the caller fails closed (never reuses
  /// an old session on an unreadable mapping archive).
  static Future<OfficialSessionMappingStore> load(
    OfficialSessionMappingPersistence persistence,
  ) async {
    final raw = await persistence.read();
    if (raw == null) {
      return OfficialSessionMappingStore._(
        persistence,
        <String, OfficialSessionMapping>{},
        <String, OfficialSessionSourceMap>{},
        <String, List<OfficialSessionRetiredRecord>>{},
      );
    }
    final json = _map(raw, 'sessionMapping');
    final version = json['schemaVersion'];
    if (version is! int || version != schemaVersion) {
      throw const FormatException('unsupported_session_mapping_schema');
    }
    final mappings = <String, OfficialSessionMapping>{};
    final rawMappings = _map(json['mappings'], 'mappings');
    for (final entry in rawMappings.entries) {
      final mapping = OfficialSessionMapping.fromJson(entry.value);
      if (mapping.logicalKey != entry.key) {
        throw const FormatException('invalid_field: mappingKey');
      }
      mappings[entry.key] = mapping;
    }
    final sourceMaps = <String, OfficialSessionSourceMap>{};
    final rawSourceMaps = _map(json['sourceMaps'], 'sourceMaps');
    for (final entry in rawSourceMaps.entries) {
      final sourceMap = OfficialSessionSourceMap.fromJson(entry.value);
      if (sourceMap.logicalKey != entry.key) {
        throw const FormatException('invalid_field: sourceMapKey');
      }
      if (!mappings.containsKey(entry.key)) {
        throw const FormatException('invalid_field: orphanSourceMap');
      }
      sourceMaps[entry.key] = sourceMap;
    }
    final retired = <String, List<OfficialSessionRetiredRecord>>{};
    final rawRetired = _map(json['retired'], 'retired');
    for (final entry in rawRetired.entries) {
      final list = entry.value;
      if (list is! List) {
        throw const FormatException('invalid_field: retired');
      }
      retired[entry.key] = List<OfficialSessionRetiredRecord>.unmodifiable(
        <OfficialSessionRetiredRecord>[
          for (final item in list)
            OfficialSessionRetiredRecord.fromJson(item),
        ],
      );
    }
    for (final mapping in mappings.values) {
      if (mapping.isActive && !sourceMaps.containsKey(mapping.logicalKey)) {
        throw const FormatException('invalid_field: activeMappingWithoutSources');
      }
    }
    return OfficialSessionMappingStore._(
      persistence,
      mappings,
      sourceMaps,
      retired,
    );
  }

  final OfficialSessionMappingPersistence _persistence;
  final Map<String, OfficialSessionMapping> _mappings;
  final Map<String, OfficialSessionSourceMap> _sourceMaps;
  final Map<String, List<OfficialSessionRetiredRecord>> _retired;

  /// True when an invalidation fenced in memory could not be persisted yet; the
  /// next invalidation call retries the durable write.
  bool _pendingInvalidationPersist = false;

  /// Whether any state is held (false for a fresh/empty archive).
  bool get isEmpty => _mappings.isEmpty && _retired.isEmpty;

  /// Every mapping row, including retired/needs-rebuild rows.
  List<OfficialSessionMapping> get mappings =>
      List<OfficialSessionMapping>.unmodifiable(_mappings.values);

  OfficialSessionMapping? mappingFor(String logicalKey) => _mappings[logicalKey];

  OfficialSessionSourceMap? sourceMapFor(String logicalKey) =>
      _sourceMaps[logicalKey];

  List<OfficialSessionRetiredRecord> retiredFor(String logicalKey) =>
      _retired[logicalKey] ?? const <OfficialSessionRetiredRecord>[];

  /// Highest generation ever allocated for [logicalKey] (mapping or tombstone).
  int latestGenerationFor(String logicalKey) {
    var max = 0;
    final mapping = _mappings[logicalKey];
    if (mapping != null && mapping.sessionGeneration > max) {
      max = mapping.sessionGeneration;
    }
    for (final record in retiredFor(logicalKey)) {
      if (record.sessionGeneration > max) max = record.sessionGeneration;
    }
    return max;
  }

  /// The logical key that owns a live mapping or a retired tombstone for
  /// [sessionId], or null when this store has never seen that session (which a
  /// G4b write-back treats as an unbound/standalone session). Old generations
  /// are only reachable through their tombstone once a rebuild replaced the
  /// mapping row, so both are searched.
  String? ownerKeyForSession(String sessionId) {
    if (sessionId.trim().isEmpty) return null;
    for (final mapping in _mappings.values) {
      if (mapping.sessionId == sessionId) return mapping.logicalKey;
    }
    for (final entry in _retired.entries) {
      for (final record in entry.value) {
        if (record.sessionId == sessionId) return entry.key;
      }
    }
    return null;
  }

  /// True when [sessionId] or [sessionGeneration] is tombstoned for the key.
  bool isFenced(
    String logicalKey, {
    String? sessionId,
    int? sessionGeneration,
  }) {
    for (final record in retiredFor(logicalKey)) {
      if (sessionId != null && record.sessionId == sessionId) return true;
      if (sessionGeneration != null &&
          sessionGeneration <= record.sessionGeneration) {
        return true;
      }
    }
    return false;
  }

  /// Fences the current mapping (revoke/changed binding/source rebuild) before
  /// any new generation is created. In-memory state is updated first so a
  /// concurrent resolve/publish cannot use the old generation while the write
  /// is in flight; the write is one section checkpoint.
  ///
  /// Returns the mapping before fencing, or null when there is none.
  Future<OfficialSessionMapping?> fence({
    required String logicalKey,
    required OfficialSessionMappingState state,
    required String reason,
    int? nowMs,
    int? expectedSessionGeneration,
  }) async {
    if (state == OfficialSessionMappingState.active) {
      throw const FormatException('invalid_field: fenceState');
    }
    final existing = _mappings[logicalKey];
    if (existing == null) return null;
    if (expectedSessionGeneration != null &&
        existing.sessionGeneration != expectedSessionGeneration) {
      throw const OfficialSessionMappingConflict('expected_generation');
    }
    if (existing.state == OfficialSessionMappingState.retired ||
        existing.state == OfficialSessionMappingState.revoked) {
      return existing;
    }
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final previous = existing;
    final nextMapping = existing.copyWith(
      state: state,
      retiredReason: reason,
      updatedAtMs: now,
    );
    final retired = <OfficialSessionRetiredRecord>[
      ...retiredFor(logicalKey),
    ];
    final already = retired.any(
      (record) =>
          record.sessionId == previous.sessionId &&
          record.sessionGeneration == previous.sessionGeneration,
    );
    if (!already) {
      retired.add(
        OfficialSessionRetiredRecord(
          sessionId: previous.sessionId,
          sessionGeneration: previous.sessionGeneration,
          authGeneration: previous.authGeneration,
          reason: reason,
          retiredAtMs: now,
        ),
      );
    }
    final nextMappings = <String, OfficialSessionMapping>{
      ..._mappings,
      logicalKey: nextMapping,
    };
    final nextRetired = <String, List<OfficialSessionRetiredRecord>>{
      ..._retired,
      logicalKey: List<OfficialSessionRetiredRecord>.unmodifiable(retired),
    };
    // In-memory fence first: no late resolve/publish may use the old session.
    _mappings[logicalKey] = nextMapping;
    _retired[logicalKey] = nextRetired[logicalKey]!;
    try {
      await _persist(nextMappings, _sourceMaps, nextRetired);
    } catch (_) {
      // The in-memory fence stays (the local ledger is authoritative); the
      // durable copy still holds the old active row, which the next startup
      // re-checks against the ledger/source snapshot and fences again.
      rethrow;
    }
    return previous;
  }

  /// Atomically publishes one verified mapping checkpoint (mapping + source
  /// map). CAS rules: a different live generation is refused, a tombstoned
  /// session ID/generation is refused, and an update of the same live
  /// generation/session ID is allowed (append / idempotent republish).
  ///
  /// The section is written once; a write failure leaves memory unchanged.
  Future<void> commitCheckpoint({
    required OfficialSessionMapping mapping,
    required OfficialSessionSourceMap sourceMap,
    int? expectedCurrentGeneration,
  }) async {
    if (!mapping.isActive) {
      throw const OfficialSessionMappingConflict('state_conflict');
    }
    final key = mapping.logicalKey;
    if (sourceMap.logicalKey != key) {
      throw const OfficialSessionMappingConflict('key_mismatch');
    }
    final existing = _mappings[key];
    if (expectedCurrentGeneration != null) {
      if ((existing?.sessionGeneration ?? 0) != expectedCurrentGeneration) {
        throw const OfficialSessionMappingConflict('expected_generation');
      }
    }
    if (mapping.sessionId.isEmpty || mapping.sessionId.trim().isEmpty) {
      throw const FormatException('invalid_field: mapping.sessionId');
    }
    // Tombstones are checked before the live-row conflict so reusing a retired
    // session ID or an older generation always reports the fence reason.
    for (final record in retiredFor(key)) {
      if (record.sessionId == mapping.sessionId) {
        throw const OfficialSessionMappingConflict('retired_session');
      }
      if (mapping.sessionGeneration <= record.sessionGeneration) {
        throw const OfficialSessionMappingConflict('retired_generation');
      }
    }
    if (existing != null) {
      final samePoint =
          existing.sessionId == mapping.sessionId &&
          existing.sessionGeneration == mapping.sessionGeneration;
      if (existing.isActive) {
        if (!samePoint) {
          throw const OfficialSessionMappingConflict('generation_conflict');
        }
      } else if (!samePoint) {
        if (mapping.sessionGeneration <= existing.sessionGeneration) {
          throw const OfficialSessionMappingConflict('stale_generation');
        }
      } else {
        // A retired/revoked mapping can never become active again.
        throw const OfficialSessionMappingConflict('retired_generation');
      }
    }
    final nextMappings = <String, OfficialSessionMapping>{
      ..._mappings,
      key: mapping,
    };
    final nextSourceMaps = <String, OfficialSessionSourceMap>{
      ..._sourceMaps,
      key: sourceMap,
    };
    await _persist(nextMappings, nextSourceMaps, _retired);
    _mappings[key] = mapping;
    _sourceMaps[key] = sourceMap;
  }

  /// Fences every live mapping of [ownerAccountId] (account switch/logout or
  /// an account-wide revoke). The local ledger is authoritative; this keeps
  /// the mapping store from offering any old target.
  Future<int> invalidateOwner(
    String ownerAccountId, {
    String reason = 'revoked',
    required OfficialSessionMappingState state,
    int? nowMs,
  }) async {
    var count = 0;
    for (final mapping in _mappings.values.toList()) {
      if (mapping.ownerAccountId != ownerAccountId) continue;
      if (mapping.state == OfficialSessionMappingState.retired ||
          mapping.state == OfficialSessionMappingState.revoked) {
        continue;
      }
      await fence(
        logicalKey: mapping.logicalKey,
        state: state,
        reason: reason,
        nowMs: nowMs,
      );
      count++;
    }
    return count;
  }

  // -------------------------------------------------------------------------
  // R3/G7 PR1: lifecycle invalidation (logout / revoke / delete).
  // -------------------------------------------------------------------------

  /// Logout / account switch on a shared device: fence every live mapping of
  /// [ownerAccountId] as `revoked` with tombstones kept. A late writer can
  /// never reactivate an old generation. Progress itself is not deleted here
  /// (a normal close never calls this) — the caller clears the caches listed
  /// in [OfficialMappingInvalidation.cacheKeys].
  Future<OfficialMappingInvalidation> invalidateForLogout(
    String ownerAccountId, {
    int? nowMs,
  }) => _invalidateIdentity(
    ownerAccountId: ownerAccountId,
    state: OfficialSessionMappingState.revoked,
    reason: 'logout',
    dropSourceMaps: false,
    cacheKeys: OfficialMappingCacheKeys.logoutCaches,
    nowMs: nowMs,
  );

  /// Revoke one AI (grant/permission revocation): fence only that AI's live
  /// mappings; other AIs of the same owner are untouched.
  Future<OfficialMappingInvalidation> invalidateForRevoke({
    required String ownerAccountId,
    required String aiProfileId,
    String reason = 'revoked',
    int? nowMs,
  }) => _invalidateIdentity(
    ownerAccountId: ownerAccountId,
    aiProfileId: aiProfileId,
    state: OfficialSessionMappingState.revoked,
    reason: reason,
    dropSourceMaps: false,
    cacheKeys: OfficialMappingCacheKeys.revokeCaches,
    nowMs: nowMs,
  );

  /// Account / local-profile deletion: fence every live mapping as `revoked`,
  /// keep all tombstones (the only durable evidence that a session is dead) and
  /// drop this owner's source maps from the archive. Cache keys include
  /// `sourceMaps`.
  Future<OfficialMappingInvalidation> invalidateForDelete(
    String ownerAccountId, {
    int? nowMs,
  }) => _invalidateIdentity(
    ownerAccountId: ownerAccountId,
    state: OfficialSessionMappingState.revoked,
    reason: 'account_deleted',
    dropSourceMaps: true,
    cacheKeys: OfficialMappingCacheKeys.deleteCaches,
    nowMs: nowMs,
  );

  Future<OfficialMappingInvalidation> _invalidateIdentity({
    required String ownerAccountId,
    required OfficialSessionMappingState state,
    required String reason,
    required bool dropSourceMaps,
    required List<String> cacheKeys,
    String? aiProfileId,
    int? nowMs,
  }) async {
    if (ownerAccountId.trim().isEmpty) {
      throw const FormatException('invalid_field: ownerAccountId');
    }
    if (state == OfficialSessionMappingState.active) {
      throw const FormatException('invalid_field: fenceState');
    }
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    var invalidated = 0;
    final nextMappings = <String, OfficialSessionMapping>{..._mappings};
    final nextSourceMaps = <String, OfficialSessionSourceMap>{..._sourceMaps};
    final nextRetired = <String, List<OfficialSessionRetiredRecord>>{
      ..._retired,
    };
    for (final mapping in _mappings.values.toList()) {
      if (mapping.ownerAccountId != ownerAccountId) continue;
      if (aiProfileId != null && mapping.aiProfileId != aiProfileId) continue;
      if (mapping.state == OfficialSessionMappingState.retired ||
          mapping.state == OfficialSessionMappingState.revoked) {
        if (dropSourceMaps) nextSourceMaps.remove(mapping.logicalKey);
        continue;
      }
      final key = mapping.logicalKey;
      final records = List<OfficialSessionRetiredRecord>.of(
        nextRetired[key] ?? const <OfficialSessionRetiredRecord>[],
      );
      final already = records.any(
        (record) =>
            record.sessionId == mapping.sessionId &&
            record.sessionGeneration == mapping.sessionGeneration,
      );
      if (!already) {
        records.add(
          OfficialSessionRetiredRecord(
            sessionId: mapping.sessionId,
            sessionGeneration: mapping.sessionGeneration,
            authGeneration: mapping.authGeneration,
            reason: reason,
            retiredAtMs: now,
          ),
        );
      }
      nextRetired[key] = List<OfficialSessionRetiredRecord>.unmodifiable(
        records,
      );
      nextMappings[key] = mapping.copyWith(
        state: state,
        retiredReason: reason,
        updatedAtMs: now,
      );
      invalidated++;
      if (dropSourceMaps) nextSourceMaps.remove(key);
    }
    if (invalidated > 0 || dropSourceMaps) {
      // Fence in memory first: a late writer is refused immediately even if
      // the durable write fails. A failed write leaves the invalidation
      // pending so the next invalidation call retries persisting it.
      _mappings
        ..clear()
        ..addAll(nextMappings);
      _sourceMaps
        ..clear()
        ..addAll(nextSourceMaps);
      _retired
        ..clear()
        ..addAll(nextRetired);
      try {
        await _persist(nextMappings, nextSourceMaps, nextRetired);
        _pendingInvalidationPersist = false;
      } catch (_) {
        _pendingInvalidationPersist = true;
        rethrow;
      }
    } else if (_pendingInvalidationPersist) {
      // Retry a previously failed durable fence (in-memory state is already
      // fenced; persist it so a restart cannot resurrect the old mapping).
      await _persist(_mappings, _sourceMaps, _retired);
      _pendingInvalidationPersist = false;
    }
    var tombstones = 0;
    for (final list in _retired.values) {
      tombstones += list.length;
    }
    return OfficialMappingInvalidation(
      invalidatedMappings: invalidated,
      tombstonesKept: tombstones,
      cacheKeys: List<String>.unmodifiable(cacheKeys),
    );
  }

  // -------------------------------------------------------------------------
  // R3/G7 PR1: device-migration export / plan / apply.
  //
  // Only logical mappings, source maps (message ids/digests, never text) and
  // tombstones are exported. Device credentials, execution leases, pending
  // approvals and outbound queues live in other stores and never appear here.
  // -------------------------------------------------------------------------

  /// Exports the logical mappings of [ownerAccountId] for a migration bundle.
  /// Retired/revoked rows and their tombstones are carried as evidence; no
  /// active row is ever exported as reusable without a new archive binding.
  Future<OfficialMappingMigrationExport> exportMigration({
    required String ownerAccountId,
    int? nowMs,
  }) async {
    if (ownerAccountId.trim().isEmpty) {
      throw const FormatException('invalid_field: ownerAccountId');
    }
    final mappings = <OfficialSessionMapping>[];
    final keys = <String>{};
    for (final mapping in _mappings.values) {
      if (mapping.ownerAccountId != ownerAccountId) continue;
      mappings.add(mapping);
      keys.add(mapping.logicalKey);
    }
    final sourceMaps = <OfficialSessionSourceMap>[
      for (final key in keys)
        if (_sourceMaps[key] != null) _sourceMaps[key]!,
    ];
    final retired = <String, List<OfficialSessionRetiredRecord>>{
      for (final key in keys)
        if ((_retired[key] ?? const []).isNotEmpty)
          key: List<OfficialSessionRetiredRecord>.unmodifiable(_retired[key]!),
    };
    return OfficialMappingMigrationExport(
      ownerAccountId: ownerAccountId,
      exportedAtMs: nowMs ?? DateTime.now().millisecondsSinceEpoch,
      mappings: List<OfficialSessionMapping>.unmodifiable(mappings),
      sourceMaps: List<OfficialSessionSourceMap>.unmodifiable(sourceMaps),
      retired: Map<String, List<OfficialSessionRetiredRecord>>.unmodifiable(
        retired,
      ),
    );
  }

  /// Pure planning step (no persistence, no I/O). Every row is classified:
  ///  * [OfficialMappingMigrationDisposition.activeReady] — active source row
  ///    with a target AI binding; needs an archive binding at apply time;
  ///  * [OfficialMappingMigrationDisposition.needsRebuildImported] — already
  ///    imported by this batch as `needs_rebuild` (idempotent re-run);
  ///  * [OfficialMappingMigrationDisposition.unbindable] — no target binding
  ///    for the source AI (reported, never written);
  ///  * retired/revoked rows become [OfficialMappingMigrationDisposition.retired]
  ///    / `revoked` tombstones (never reactivated);
  ///  * already imported / already tombstoned rows are skipped idempotently.
  OfficialMappingMigrationPlan planMigrationImport({
    required OfficialMappingMigrationExport export,
    required String batchId,
    required String targetOwnerAccountId,
    required Map<String, OfficialMappingTargetBinding> targetBindings,
    int? nowMs,
  }) {
    if (batchId.trim().isEmpty) {
      throw const FormatException('invalid_field: batchId');
    }
    if (targetOwnerAccountId.trim().isEmpty) {
      throw const FormatException('invalid_field: targetOwnerAccountId');
    }
    final rows = <OfficialMappingMigrationPlanRow>[];
    for (final source in export.mappings) {
      final binding = targetBindings[source.aiProfileId];
      if (binding == null ||
          binding.sourceAiProfileId != source.aiProfileId ||
          binding.targetOwnerAccountId != targetOwnerAccountId) {
        rows.add(
          OfficialMappingMigrationPlanRow(
            source: source,
            targetKey: null,
            disposition: OfficialMappingMigrationDisposition.unbindable,
            targetGeneration: source.sessionGeneration + 1,
          ),
        );
        continue;
      }
      final targetKey = officialSessionLogicalKey(
        targetOwnerAccountId,
        binding.targetAiProfileId,
        source.conversationId,
      );
      final existing = _mappings[targetKey];
      final targetGeneration = _migrationGeneration(
        sourceGeneration: source.sessionGeneration,
        targetKey: targetKey,
      );
      if (source.isActive) {
        if (existing != null && existing.importBatchId == batchId) {
          final importedActive = existing.isActive;
          final importedNeedsRebuild =
              existing.state == OfficialSessionMappingState.needsRebuild;
          rows.add(
            OfficialMappingMigrationPlanRow(
              source: source,
              targetKey: targetKey,
              disposition: importedActive
                  ? OfficialMappingMigrationDisposition.activeImported
                  : importedNeedsRebuild
                  ? OfficialMappingMigrationDisposition.needsRebuildImported
                  : OfficialMappingMigrationDisposition.alreadyTombstoned,
              targetGeneration: existing.sessionGeneration,
              targetBinding: binding,
            ),
          );
          continue;
        }
        rows.add(
          OfficialMappingMigrationPlanRow(
            source: source,
            targetKey: targetKey,
            disposition: OfficialMappingMigrationDisposition.activeReady,
            targetGeneration: targetGeneration,
            targetBinding: binding,
          ),
        );
      } else {
        final alreadyTombstoned =
            (existing != null &&
                existing.importBatchId == batchId &&
                existing.sessionId == source.sessionId &&
                existing.state == source.state) ||
            _hasTombstone(
              targetKey,
              sessionId: source.sessionId,
              sessionGeneration: source.sessionGeneration,
            );
        rows.add(
          OfficialMappingMigrationPlanRow(
            source: source,
            targetKey: targetKey,
            disposition: alreadyTombstoned
                ? OfficialMappingMigrationDisposition.alreadyTombstoned
                : source.state == OfficialSessionMappingState.revoked
                ? OfficialMappingMigrationDisposition.revoked
                : OfficialMappingMigrationDisposition.retired,
            targetGeneration: targetGeneration,
            targetBinding: binding,
          ),
        );
      }
    }
    return OfficialMappingMigrationPlan(
      export: export,
      batchId: batchId,
      targetOwnerAccountId: targetOwnerAccountId,
      nowMs: nowMs ?? DateTime.now().millisecondsSinceEpoch,
      rows: List<OfficialMappingMigrationPlanRow>.unmodifiable(rows),
    );
  }

  int _migrationGeneration({
    required int sourceGeneration,
    required String targetKey,
  }) {
    final latestTarget = latestGenerationFor(targetKey);
    final candidate = sourceGeneration + 1;
    return candidate > latestTarget + 1 ? candidate : latestTarget + 1;
  }

  bool _hasTombstone(
    String targetKey, {
    required String sessionId,
    required int sessionGeneration,
  }) {
    for (final record in retiredFor(targetKey)) {
      if (record.sessionId == sessionId &&
          record.sessionGeneration == sessionGeneration) {
        return true;
      }
    }
    return false;
  }

  /// Applies a migration plan in ONE section write (no live data is touched
  /// before the single publish). [bindArchive] is called only for active rows
  /// that still need a new DSH session (archive import); returning null (or an
  /// archive importer that is unavailable) keeps the mapping in
  /// `needs_rebuild` with the old session/generation tombstoned — it is never
  /// activated with an old session id. Retired/revoked rows are carried as
  /// tombstones and never reactivated. Re-running the same plan/batch is
  /// idempotent: nothing is written twice and `bindArchive` is not called for
  /// already imported rows.
  Future<OfficialMappingMigrationResult> applyMigrationImport(
    OfficialMappingMigrationPlan plan, {
    required Future<OfficialMigrationArchiveBinding?> Function(
      OfficialSessionMapping source,
      String batchId,
    )
    bindArchive,
    int? nowMs,
  }) async {
    final now = nowMs ?? plan.nowMs;
    var activeImported = 0;
    var needsRebuild = 0;
    var tombstoned = 0;
    var skippedExisting = 0;
    final pendingRebuild = <OfficialMappingMigrationPending>[];
    var changed = false;
    final nextMappings = <String, OfficialSessionMapping>{..._mappings};
    final nextSourceMaps = <String, OfficialSessionSourceMap>{..._sourceMaps};
    final nextRetired = <String, List<OfficialSessionRetiredRecord>>{
      ..._retired,
    };

    void addTombstone(
      String key,
      String sessionId,
      int sessionGeneration,
      int authGeneration,
      String reason,
    ) {
      final records = List<OfficialSessionRetiredRecord>.of(
        nextRetired[key] ?? const <OfficialSessionRetiredRecord>[],
      );
      final already = records.any(
        (record) =>
            record.sessionId == sessionId &&
            record.sessionGeneration == sessionGeneration,
      );
      if (already) return;
      records.add(
        OfficialSessionRetiredRecord(
          sessionId: sessionId,
          sessionGeneration: sessionGeneration,
          authGeneration: authGeneration,
          reason: reason,
          retiredAtMs: now,
        ),
      );
      nextRetired[key] = List<OfficialSessionRetiredRecord>.unmodifiable(
        records,
      );
    }

    OfficialSessionSourceMap rewriteSourceMap(
      OfficialSessionSourceMap sourceMap,
      String targetKey,
      OfficialMappingTargetBinding binding,
      OfficialSessionMapping source,
    ) => OfficialSessionSourceMap(
      ownerAccountId: plan.targetOwnerAccountId,
      aiProfileId: binding.targetAiProfileId,
      conversationId: source.conversationId,
      sources: sourceMap.sources,
      updatedAtMs: now,
    );

    OfficialSessionSourceMap? exportedSourceMapFor(
      OfficialSessionMapping source,
    ) {
      for (final sourceMap in plan.export.sourceMaps) {
        if (sourceMap.ownerAccountId == source.ownerAccountId &&
            sourceMap.aiProfileId == source.aiProfileId &&
            sourceMap.conversationId == source.conversationId) {
          return sourceMap;
        }
      }
      return null;
    }

    for (final row in plan.rows) {
      final source = row.source;
      final binding = row.targetBinding;
      switch (row.disposition) {
        case OfficialMappingMigrationDisposition.unbindable:
          pendingRebuild.add(
            OfficialMappingMigrationPending(
              logicalKey: source.logicalKey,
              sourceAiProfileId: source.aiProfileId,
              reason: 'missing_ai_binding',
            ),
          );
          continue;
        case OfficialMappingMigrationDisposition.activeImported:
          activeImported++;
          skippedExisting++;
          continue;
        case OfficialMappingMigrationDisposition.needsRebuildImported:
          needsRebuild++;
          skippedExisting++;
          pendingRebuild.add(
            OfficialMappingMigrationPending(
              logicalKey: row.targetKey!,
              sourceAiProfileId: source.aiProfileId,
              reason: 'archive_unavailable',
            ),
          );
          continue;
        case OfficialMappingMigrationDisposition.alreadyTombstoned:
          skippedExisting++;
          continue;
        case OfficialMappingMigrationDisposition.retired:
        case OfficialMappingMigrationDisposition.revoked:
          final targetKey = row.targetKey!;
          final existing = nextMappings[targetKey];
          final mergedSource = _mergeMigrationTombstones(
            nextRetired,
            targetKey,
            <OfficialSessionRetiredRecord>[
              OfficialSessionRetiredRecord(
                sessionId: source.sessionId,
                sessionGeneration: source.sessionGeneration,
                authGeneration: source.authGeneration,
                reason: source.retiredReason ?? source.state.wire,
                retiredAtMs: now,
              ),
            ],
          );
          if (mergedSource) changed = true;
          if (existing == null) {
            nextMappings[targetKey] = OfficialSessionMapping(
              ownerAccountId: plan.targetOwnerAccountId,
              aiProfileId: binding!.targetAiProfileId,
              aiAccountId: binding.targetAiAccountId,
              aiDisplayName: binding.targetAiDisplayName,
              conversationId: source.conversationId,
              workspaceId: source.workspaceId ?? binding.workspaceId,
              sessionId: source.sessionId,
              sessionGeneration: row.targetGeneration,
              authGeneration: source.authGeneration,
              personaVersion: source.personaVersion,
              bindingDigest: source.bindingDigest,
              expectedBoundary: source.expectedBoundary,
              sourceCutoffSeq: source.sourceCutoffSeq,
              sourceRevision: source.sourceRevision,
              firstVisibleSeq: source.firstVisibleSeq,
              seedDigest: source.seedDigest,
              importBatchId: plan.batchId,
              state: source.state,
              retiredReason: source.retiredReason ?? source.state.wire,
              createdAtMs: now,
              updatedAtMs: now,
            );
            changed = true;
          }
          tombstoned++;
          continue;
        case OfficialMappingMigrationDisposition.activeReady:
          final targetKey = row.targetKey!;
          final existing = nextMappings[targetKey];
          final sourceMap =
              exportedSourceMapFor(source) ?? _sourceMaps[source.logicalKey];
          addTombstone(
            targetKey,
            source.sessionId,
            source.sessionGeneration,
            source.authGeneration,
            'migration_import',
          );
          if (existing != null) {
            addTombstone(
              targetKey,
              existing.sessionId,
              existing.sessionGeneration,
              existing.authGeneration,
              'migration_replaced',
            );
          }
          changed = true;
          OfficialMigrationArchiveBinding? archive;
          try {
            archive = await bindArchive(source, plan.batchId);
          } catch (_) {
            archive = null;
          }
          if (archive != null) {
            // Fail closed: an archive import may never hand back a session id
            // that is tombstoned for this key or already owned by another
            // mapping. Such a result is treated as "not importable" so the row
            // stays needs_rebuild instead of reviving a fenced session.
            final archiveSessionId = archive.sessionId;
            final fenced = (nextRetired[targetKey] ?? const [])
                .any((record) => record.sessionId == archiveSessionId);
            final collision = nextMappings.values.any(
              (mapping) =>
                  mapping.logicalKey != targetKey &&
                  mapping.sessionId == archiveSessionId,
            );
            if (fenced || collision) archive = null;
          }
          if (archive == null || archive.sessionId.trim().isEmpty) {
            nextMappings[targetKey] = OfficialSessionMapping(
              ownerAccountId: plan.targetOwnerAccountId,
              aiProfileId: binding!.targetAiProfileId,
              aiAccountId: binding.targetAiAccountId,
              aiDisplayName: binding.targetAiDisplayName,
              conversationId: source.conversationId,
              workspaceId: source.workspaceId ?? binding.workspaceId,
              sessionId: source.sessionId,
              sessionGeneration: row.targetGeneration,
              authGeneration: binding.authGeneration,
              personaVersion: binding.personaVersion,
              bindingDigest: binding.bindingDigest,
              expectedBoundary: source.expectedBoundary,
              sourceCutoffSeq: source.sourceCutoffSeq,
              sourceRevision: source.sourceRevision,
              firstVisibleSeq: source.firstVisibleSeq,
              seedDigest: source.seedDigest,
              importBatchId: plan.batchId,
              state: OfficialSessionMappingState.needsRebuild,
              retiredReason: 'archive_unavailable',
              createdAtMs: now,
              updatedAtMs: now,
            );
            if (sourceMap != null) {
              nextSourceMaps[targetKey] = rewriteSourceMap(
                sourceMap,
                targetKey,
                binding,
                source,
              );
            }
            needsRebuild++;
            pendingRebuild.add(
              OfficialMappingMigrationPending(
                logicalKey: targetKey,
                sourceAiProfileId: source.aiProfileId,
                reason: 'archive_unavailable',
              ),
            );
            continue;
          }
          final sourceMapForRow =
              sourceMap ??
              OfficialSessionSourceMap(
                ownerAccountId: source.ownerAccountId,
                aiProfileId: source.aiProfileId,
                conversationId: source.conversationId,
                sources: const <OfficialSessionSourceRecord>[],
                updatedAtMs: now,
              );
          nextMappings[targetKey] = OfficialSessionMapping(
            ownerAccountId: plan.targetOwnerAccountId,
            aiProfileId: binding!.targetAiProfileId,
            aiAccountId: binding.targetAiAccountId,
            aiDisplayName: binding.targetAiDisplayName,
            conversationId: source.conversationId,
            workspaceId:
                archive.workspaceId ?? binding.workspaceId ?? source.workspaceId,
            sessionId: archive.sessionId,
            sessionGeneration: row.targetGeneration,
            authGeneration: binding.authGeneration,
            personaVersion: binding.personaVersion,
            bindingDigest: binding.bindingDigest,
            expectedBoundary:
                archive.expectedBoundary ?? source.expectedBoundary,
            sourceCutoffSeq: source.sourceCutoffSeq,
            sourceRevision: source.sourceRevision,
            firstVisibleSeq: source.firstVisibleSeq,
            seedDigest: archive.seedDigest ?? source.seedDigest,
            importBatchId: plan.batchId,
            state: OfficialSessionMappingState.active,
            createdAtMs: now,
            updatedAtMs: now,
          );
          nextSourceMaps[targetKey] = OfficialSessionSourceMap(
            ownerAccountId: plan.targetOwnerAccountId,
            aiProfileId: binding.targetAiProfileId,
            conversationId: source.conversationId,
            sources: archive.sources ?? sourceMapForRow.sources,
            updatedAtMs: now,
          );
          activeImported++;
          continue;
      }
    }

    var writes = 0;
    if (changed) {
      await _persist(nextMappings, nextSourceMaps, nextRetired);
      writes = 1;
      _mappings
        ..clear()
        ..addAll(nextMappings);
      _sourceMaps
        ..clear()
        ..addAll(nextSourceMaps);
      _retired
        ..clear()
        ..addAll(nextRetired);
    }
    var tombstones = 0;
    for (final list in _retired.values) {
      tombstones += list.length;
    }
    return OfficialMappingMigrationResult(
      activeImported: activeImported,
      needsRebuild: needsRebuild,
      tombstoned: tombstoned,
      skippedExisting: skippedExisting,
      pendingRebuild: List<OfficialMappingMigrationPending>.unmodifiable(
        pendingRebuild,
      ),
      tombstonesKept: tombstones,
      writes: writes,
    );
  }

  Future<void> _persist(
    Map<String, OfficialSessionMapping> mappings,
    Map<String, OfficialSessionSourceMap> sourceMaps,
    Map<String, List<OfficialSessionRetiredRecord>> retired,
  ) async {
    final doc = <String, Object?>{
      'schemaVersion': schemaVersion,
      'mappings': <String, Object?>{
        for (final entry in mappings.entries) entry.key: entry.value.toJson(),
      },
      'sourceMaps': <String, Object?>{
        for (final entry in sourceMaps.entries)
          entry.key: entry.value.toJson(),
      },
      'retired': <String, Object?>{
        for (final entry in retired.entries)
          entry.key: <Object?>[
            for (final record in entry.value) record.toJson(),
          ],
      },
    };
    await _persistence.write(doc);
  }
}

// ---------------------------------------------------------------------------
// R3/G7 PR1: cache keys, invalidation result and migration models.
// ---------------------------------------------------------------------------

/// Controlled caches the caller must clear on logout / revoke / delete.
/// Stable identifiers (never paths or content).
abstract final class OfficialMappingCacheKeys {
  static const recentViews = 'official.recentViews';
  static const searchIndex = 'official.searchIndex';
  static const materialSync = 'official.materialSync';
  static const webCache = 'official.webCache';
  static const sessionHandles = 'official.sessionHandles';
  static const sourceMaps = 'official.sourceMaps';

  static const logoutCaches = <String>[
    recentViews,
    searchIndex,
    materialSync,
    webCache,
    sessionHandles,
  ];
  static const revokeCaches = <String>[
    recentViews,
    searchIndex,
    materialSync,
    webCache,
    sessionHandles,
  ];
  static const deleteCaches = <String>[
    recentViews,
    searchIndex,
    materialSync,
    webCache,
    sessionHandles,
    sourceMaps,
  ];
  static const all = <String>[
    recentViews,
    searchIndex,
    materialSync,
    webCache,
    sessionHandles,
    sourceMaps,
  ];
}

/// Result of one identity invalidation. Counts only; no content.
final class OfficialMappingInvalidation {
  const OfficialMappingInvalidation({
    required this.invalidatedMappings,
    required this.tombstonesKept,
    required this.cacheKeys,
  });

  final int invalidatedMappings;

  /// Total retired tombstones kept in the store after the invalidation.
  final int tombstonesKept;

  /// Controlled caches the caller must clear now.
  final List<String> cacheKeys;

  Map<String, Object?> toJson() => <String, Object?>{
    'invalidatedMappings': invalidatedMappings,
    'tombstonesKept': tombstonesKept,
    'cacheKeys': <Object?>[...cacheKeys],
  };
}

/// Current migration export schema version (mappings domain only).
const int officialMappingMigrationExportVersion = 1;

/// Logical mappings + source maps + tombstones of one owner, ready to be
/// carried in a G7 migration bundle (`mappings/mappings.json`). Contains no
/// message text, no DSH session archive bytes and no credentials/leases.
final class OfficialMappingMigrationExport {
  const OfficialMappingMigrationExport({
    required this.ownerAccountId,
    required this.exportedAtMs,
    required this.mappings,
    required this.sourceMaps,
    required this.retired,
  });

  final String ownerAccountId;
  final int exportedAtMs;
  final List<OfficialSessionMapping> mappings;
  final List<OfficialSessionSourceMap> sourceMaps;
  final Map<String, List<OfficialSessionRetiredRecord>> retired;

  int get activeCount => mappings.where((mapping) => mapping.isActive).length;
  int get tombstoneCount {
    var count = 0;
    for (final list in retired.values) {
      count += list.length;
    }
    return count;
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'exportVersion': officialMappingMigrationExportVersion,
    'ownerAccountId': ownerAccountId,
    'exportedAtMs': exportedAtMs,
    'mappings': <Object?>[for (final mapping in mappings) mapping.toJson()],
    'sourceMaps': <Object?>[
      for (final sourceMap in sourceMaps) sourceMap.toJson(),
    ],
    'retired': <String, Object?>{
      for (final entry in retired.entries)
        entry.key: <Object?>[
          for (final record in entry.value) record.toJson(),
        ],
    },
  };

  factory OfficialMappingMigrationExport.fromJson(Object? raw) {
    final json = _map(raw, 'mappingMigration');
    final version = json['exportVersion'];
    if (version is! int || version != officialMappingMigrationExportVersion) {
      throw const FormatException('unsupported_mapping_migration_version');
    }
    final owner = _text(
      json['ownerAccountId'],
      'mappingMigration.ownerAccountId',
    );
    final exportedAt = _int(json['exportedAtMs'], 'mappingMigration.exportedAtMs');
    final rawMappings = json['mappings'];
    if (rawMappings is! List) {
      throw const FormatException('invalid_field: mappingMigration.mappings');
    }
    final mappings = <OfficialSessionMapping>[];
    final keys = <String>{};
    for (final item in rawMappings) {
      final mapping = OfficialSessionMapping.fromJson(item);
      if (mapping.ownerAccountId != owner) {
        throw const FormatException('invalid_field: mappingMigration.owner');
      }
      if (!keys.add(mapping.logicalKey)) {
        throw const FormatException(
          'invalid_field: mappingMigration.duplicateKey',
        );
      }
      mappings.add(mapping);
    }
    final rawSourceMaps = json['sourceMaps'];
    if (rawSourceMaps is! List) {
      throw const FormatException('invalid_field: mappingMigration.sourceMaps');
    }
    final sourceMaps = <OfficialSessionSourceMap>[];
    final sourceKeys = <String>{};
    for (final item in rawSourceMaps) {
      final sourceMap = OfficialSessionSourceMap.fromJson(item);
      if (sourceMap.ownerAccountId != owner) {
        throw const FormatException('invalid_field: mappingMigration.owner');
      }
      if (!keys.contains(sourceMap.logicalKey) ||
          !sourceKeys.add(sourceMap.logicalKey)) {
        throw const FormatException(
          'invalid_field: mappingMigration.orphanSource',
        );
      }
      sourceMaps.add(sourceMap);
    }
    for (final mapping in mappings) {
      if (mapping.isActive && !sourceKeys.contains(mapping.logicalKey)) {
        throw const FormatException(
          'invalid_field: mappingMigration.activeWithoutSources',
        );
      }
    }
    final rawRetired = json['retired'];
    if (rawRetired is! Map) {
      throw const FormatException('invalid_field: mappingMigration.retired');
    }
    final retired = <String, List<OfficialSessionRetiredRecord>>{};
    for (final entry in rawRetired.entries) {
      final key = entry.key;
      final list = entry.value;
      if (key is! String || !keys.contains(key) || list is! List) {
        throw const FormatException('invalid_field: mappingMigration.retired');
      }
      retired[key] = List<OfficialSessionRetiredRecord>.unmodifiable(
        <OfficialSessionRetiredRecord>[
          for (final item in list) OfficialSessionRetiredRecord.fromJson(item),
        ],
      );
    }
    return OfficialMappingMigrationExport(
      ownerAccountId: owner,
      exportedAtMs: exportedAt,
      mappings: List<OfficialSessionMapping>.unmodifiable(mappings),
      sourceMaps: List<OfficialSessionSourceMap>.unmodifiable(sourceMaps),
      retired: Map<String, List<OfficialSessionRetiredRecord>>.unmodifiable(
        retired,
      ),
    );
  }
}

/// Target identity for one source AI profile on the restoring device.
/// Supplied by the restore's binding rebuilder (E1 mappings / local profile).
final class OfficialMappingTargetBinding {
  const OfficialMappingTargetBinding({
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

/// Result of importing one session archive into a new DSH session on the
/// target device. [sessionId] is always a NEW session id; [sources] may be
/// supplied when the importer re-derived event offsets from the new log.
final class OfficialMigrationArchiveBinding {
  const OfficialMigrationArchiveBinding({
    required this.sessionId,
    this.workspaceId,
    this.expectedBoundary,
    this.seedDigest,
    this.sources,
  });

  final String sessionId;
  final String? workspaceId;
  final int? expectedBoundary;
  final String? seedDigest;
  final List<OfficialSessionSourceRecord>? sources;
}

enum OfficialMappingMigrationDisposition {
  activeReady,
  activeImported,
  needsRebuildImported,
  unbindable,
  retired,
  revoked,
  alreadyTombstoned,
}

final class OfficialMappingMigrationPlanRow {
  const OfficialMappingMigrationPlanRow({
    required this.source,
    required this.targetKey,
    required this.disposition,
    required this.targetGeneration,
    this.targetBinding,
  });

  final OfficialSessionMapping source;
  final String? targetKey;
  final OfficialMappingMigrationDisposition disposition;
  final int targetGeneration;
  final OfficialMappingTargetBinding? targetBinding;
}

final class OfficialMappingMigrationPlan {
  const OfficialMappingMigrationPlan({
    required this.export,
    required this.batchId,
    required this.targetOwnerAccountId,
    required this.nowMs,
    required this.rows,
  });

  final OfficialMappingMigrationExport export;
  final String batchId;
  final String targetOwnerAccountId;
  final int nowMs;
  final List<OfficialMappingMigrationPlanRow> rows;

  int count(OfficialMappingMigrationDisposition disposition) =>
      rows.where((row) => row.disposition == disposition).length;
}

final class OfficialMappingMigrationPending {
  const OfficialMappingMigrationPending({
    required this.logicalKey,
    required this.reason,
    this.sourceAiProfileId,
  });

  final String logicalKey;
  final String reason;
  final String? sourceAiProfileId;

  Map<String, Object?> toJson() => <String, Object?>{
    'logicalKey': logicalKey,
    if (sourceAiProfileId != null) 'sourceAiProfileId': sourceAiProfileId,
    'reason': reason,
  };
}

final class OfficialMappingMigrationResult {
  const OfficialMappingMigrationResult({
    required this.activeImported,
    required this.needsRebuild,
    required this.tombstoned,
    required this.skippedExisting,
    required this.pendingRebuild,
    required this.tombstonesKept,
    required this.writes,
  });

  final int activeImported;
  final int needsRebuild;
  final int tombstoned;
  final int skippedExisting;
  final List<OfficialMappingMigrationPending> pendingRebuild;
  final int tombstonesKept;
  final int writes;
}

bool _mergeMigrationTombstones(
  Map<String, List<OfficialSessionRetiredRecord>> retired,
  String key,
  List<OfficialSessionRetiredRecord> additions,
) {
  final records = List<OfficialSessionRetiredRecord>.of(
    retired[key] ?? const <OfficialSessionRetiredRecord>[],
  );
  var added = false;
  for (final addition in additions) {
    final exists = records.any(
      (record) =>
          record.sessionId == addition.sessionId &&
          record.sessionGeneration == addition.sessionGeneration,
    );
    if (!exists) {
      records.add(addition);
      added = true;
    }
  }
  if (added) {
    retired[key] = List<OfficialSessionRetiredRecord>.unmodifiable(records);
  }
  return added;
}

const Object _unset = Object();

Map<String, Object?> _clone(Map<String, Object?> data) =>
    (jsonDecode(jsonEncode(data)) as Map).cast<String, Object?>();

Map<String, Object?> _map(Object? value, String key) {
  if (value is! Map) throw FormatException('invalid_field: $key');
  final out = <String, Object?>{};
  for (final entry in value.entries) {
    if (entry.key is! String) throw FormatException('invalid_field: $key');
    out[entry.key as String] = entry.value;
  }
  return out;
}

String _text(Object? value, String key) {
  if (value is! String || value.trim().isEmpty) {
    throw FormatException('invalid_field: $key');
  }
  return value;
}

int _int(Object? value, String key, {int min = 0}) {
  if (value is! int || value < min) throw FormatException('invalid_field: $key');
  return value;
}

int? _optInt(Object? value, String key, {int min = 0}) {
  if (value == null) return null;
  return _int(value, key, min: min);
}
