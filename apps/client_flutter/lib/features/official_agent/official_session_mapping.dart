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
