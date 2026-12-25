// ignore_for_file: prefer_initializing_formals

/// R3/G3b History preparation coordinator ("Host 桥历史准备").
///
/// Public responsibilities:
///  * select authorized history from [OfficialHistorySource];
///  * build and validate a seed through `OfficialHistorySeed` (core);
///  * persist a preallocated `sessionId` and the import journal BEFORE creating;
///  * drive the injected [OfficialSessionDriver] in the locked order
///    inspect -> createSeededSession -> verify persistence -> attachSession ->
///    verify workspace/list/follow/first-screen -> publish the unique mapping;
///  * resume after interruption without duplicate creation: a session that was
///    written but not attached is re-associated by the same session ID; an
///    unknown create result is read back first; a session conflict is never
///    overwritten.
///
/// B1 compatibility: [OfficialSessionPreparer] implements `TurnExchange`.
/// `prepareSession(binding, cutoff, revision)` returns the verified
/// `SessionReceipt(sessionId, generation, expectedBoundary)` where
/// `expectedBoundary` is the exclusive DSH log end offset. G4b write-back is
/// delegated to the optional injected [turnWriteback] (the
/// `OfficialTurnWritebackCoordinator`); without it `commitTurn` stays
/// explicitly unavailable (`unsupported_capability`) and never fabricates a
/// success receipt.
///
/// Revocation fence: `authGeneration` comes from the G3a local ledger binding.
/// A retired/revoked binding, or a journal published under an older binding
/// digest/auth generation, is refused before any driver call. The driver also
/// receives both generations on every operation so the native layer can fence
/// stale callbacks/revoked generations.
library;

import 'dart:async';

import 'package:jingyu_client_kit/jingyu_client_kit.dart'
    show ClientPersistence, writeClientSection;
import 'package:jingyu_core/agent_preset.dart';
import 'package:jingyu_core/jingyu_core.dart'
    show R3Error, R3Json, SessionReceipt, TurnExchange, TurnReceipt, TurnSource;
import 'package:jingyu_core/official_session.dart';

import 'official_history_source.dart';
import 'official_runtime_mode.dart';
import 'official_session_driver.dart';

/// Import stages persisted in the journal. Only [published] is terminal for a
/// live mapping; [retired] is terminal for an old generation.
enum OfficialSessionImportStage {
  preparing('preparing'),
  persisted('persisted'),
  attached('attached'),
  published('published'),
  retired('retired');

  const OfficialSessionImportStage(this.wire);
  final String wire;

  static OfficialSessionImportStage parse(Object? value) {
    for (final stage in values) {
      if (stage.wire == value) return stage;
    }
    throw const FormatException('invalid_field: stage');
  }
}

/// Stable failure codes thrown as [OfficialSessionPrepareException.code].
/// B1-compatible codes (`stale_generation`, `revoked`, `conflict`,
/// `unsupported_capability`) are reused where they apply.
abstract final class OfficialSessionPrepareReason {
  static const String invalidBinding = 'invalid_binding';
  static const String invalidSeed = 'invalid_seed';
  static const String staleGeneration = 'stale_generation';
  static const String revoked = 'revoked';
  static const String conflict = 'conflict';
  static const String sessionConflict = 'session_conflict';
  static const String persistFailed = 'persist_failed';
  static const String attachFailed = 'attach_failed';
  static const String publishFailed = 'publish_failed';
  static const String cancelled = 'cancelled';
  static const String runtimeUnavailable = 'runtime_unavailable';
  static const String unsupportedCapability = 'unsupported_capability';
}

final class OfficialSessionPrepareException implements Exception {
  const OfficialSessionPrepareException(this.code, {this.detail});
  final String code;
  final String? detail;

  @override
  String toString() =>
      'OfficialSessionPrepareException($code${detail == null ? '' : '; $detail'})';
}

String _journalKey(String owner, String aiProfile, String conversation) =>
    '$owner\u0000$aiProfile\u0000$conversation';

/// One retired-or-pending session target kept in the journal so a failed
/// retire can still be retried after a rebuild overwrites the current journal.
final class OfficialSessionRetireTarget {
  const OfficialSessionRetireTarget({
    required this.sessionId,
    required this.authGeneration,
    required this.sessionGeneration,
    required this.reason,
  });

  final String sessionId;
  final int authGeneration;
  final int sessionGeneration;
  final String reason;

  Map<String, Object?> toJson() => <String, Object?>{
    'sessionId': sessionId,
    'authGeneration': authGeneration,
    'sessionGeneration': sessionGeneration,
    'reason': reason,
  };

  factory OfficialSessionRetireTarget.fromJson(Object? raw) {
    if (raw is! Map) {
      throw const FormatException('invalid_field: pendingRetire');
    }
    final json = raw.cast<String, Object?>();
    final sessionId = json['sessionId'];
    final auth = json['authGeneration'];
    final session = json['sessionGeneration'];
    final reason = json['reason'];
    if (sessionId is! String ||
        sessionId.trim().isEmpty ||
        auth is! int ||
        auth < 0 ||
        session is! int ||
        session < 1 ||
        reason is! String ||
        reason.trim().isEmpty) {
      throw const FormatException('invalid_field: pendingRetire');
    }
    return OfficialSessionRetireTarget(
      sessionId: sessionId,
      authGeneration: auth,
      sessionGeneration: session,
      reason: reason,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is OfficialSessionRetireTarget &&
      other.sessionId == sessionId &&
      other.authGeneration == authGeneration &&
      other.sessionGeneration == sessionGeneration &&
      other.reason == reason;

  @override
  int get hashCode =>
      Object.hash(sessionId, authGeneration, sessionGeneration, reason);
}

/// Durable import journal for one logical mapping key
/// (`ownerAccountId`, `aiProfileId`, `conversationId`). It never stores message
/// text, persona text or event bodies: only IDs, digests, watermarks, stage and
/// a stable error code.
final class OfficialSessionImportJournal {
  const OfficialSessionImportJournal({
    required this.ownerAccountId,
    required this.aiProfileId,
    required this.aiAccountId,
    required this.conversationId,
    required this.sessionId,
    required this.sessionGeneration,
    required this.authGeneration,
    required this.personaVersion,
    required this.bindingDigest,
    required this.importBatchId,
    required this.sourceCutoffSeq,
    required this.sourceRevision,
    required this.seedDigest,
    required this.boundary,
    required this.stage,
    required this.attempts,
    required this.updatedAtMs,
    this.firstVisibleSeq,
    this.workspaceId,
    this.lastErrorCode,
    this.pendingRetires = const <OfficialSessionRetireTarget>[],
  });

  final String ownerAccountId;
  final String aiProfileId;
  final String aiAccountId;
  final String conversationId;
  final String sessionId;
  final int sessionGeneration;
  final int authGeneration;
  final int personaVersion;
  final String bindingDigest;
  final String importBatchId;
  final int sourceCutoffSeq;
  final int sourceRevision;
  final String seedDigest;
  final int boundary;
  final OfficialSessionImportStage stage;
  final int attempts;
  final int updatedAtMs;
  final int? firstVisibleSeq;
  final String? workspaceId;
  final String? lastErrorCode;

  /// Older session targets that still need retirement (e.g. a failed retire
  /// followed by a rebuild that replaced the current session). Durable so a
  /// later retry can retire the old session even after restart.
  final List<OfficialSessionRetireTarget> pendingRetires;

  String get logicalKey =>
      _journalKey(ownerAccountId, aiProfileId, conversationId);

  OfficialSessionImportJournal copyWith({
    int? boundary,
    OfficialSessionImportStage? stage,
    int? attempts,
    int? updatedAtMs,
    String? workspaceId,
    String? lastErrorCode,
    bool clearError = false,
    List<OfficialSessionRetireTarget>? pendingRetires,
  }) => OfficialSessionImportJournal(
    ownerAccountId: ownerAccountId,
    aiProfileId: aiProfileId,
    aiAccountId: aiAccountId,
    conversationId: conversationId,
    sessionId: sessionId,
    sessionGeneration: sessionGeneration,
    authGeneration: authGeneration,
    personaVersion: personaVersion,
    bindingDigest: bindingDigest,
    importBatchId: importBatchId,
    sourceCutoffSeq: sourceCutoffSeq,
    sourceRevision: sourceRevision,
    seedDigest: seedDigest,
    boundary: boundary ?? this.boundary,
    stage: stage ?? this.stage,
    attempts: attempts ?? this.attempts,
    updatedAtMs: updatedAtMs ?? this.updatedAtMs,
    firstVisibleSeq: firstVisibleSeq,
    workspaceId: workspaceId ?? this.workspaceId,
    lastErrorCode: clearError
        ? null
        : (lastErrorCode ?? this.lastErrorCode),
    pendingRetires: pendingRetires ?? this.pendingRetires,
  );

  /// Drops only `lastErrorCode` without touching the durable stage.
  OfficialSessionImportJournal clearLastError() => OfficialSessionImportJournal(
    ownerAccountId: ownerAccountId,
    aiProfileId: aiProfileId,
    aiAccountId: aiAccountId,
    conversationId: conversationId,
    sessionId: sessionId,
    sessionGeneration: sessionGeneration,
    authGeneration: authGeneration,
    personaVersion: personaVersion,
    bindingDigest: bindingDigest,
    importBatchId: importBatchId,
    sourceCutoffSeq: sourceCutoffSeq,
    sourceRevision: sourceRevision,
    firstVisibleSeq: firstVisibleSeq,
    workspaceId: workspaceId,
    seedDigest: seedDigest,
    boundary: boundary,
    stage: stage,
    attempts: attempts,
    updatedAtMs: updatedAtMs,
    pendingRetires: pendingRetires,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'ownerAccountId': ownerAccountId,
    'aiProfileId': aiProfileId,
    'aiAccountId': aiAccountId,
    'conversationId': conversationId,
    'sessionId': sessionId,
    'sessionGeneration': sessionGeneration,
    'authGeneration': authGeneration,
    'personaVersion': personaVersion,
    'bindingDigest': bindingDigest,
    'importBatchId': importBatchId,
    'sourceCutoffSeq': sourceCutoffSeq,
    'sourceRevision': sourceRevision,
    'firstVisibleSeq': ?firstVisibleSeq,
    'workspaceId': ?workspaceId,
    'seedDigest': seedDigest,
    'boundary': boundary,
    'stage': stage.wire,
    'attempts': attempts,
    'updatedAtMs': updatedAtMs,
    'lastErrorCode': ?lastErrorCode,
    if (pendingRetires.isNotEmpty)
      'pendingRetires': [
        for (final target in pendingRetires) target.toJson(),
      ],
  };

  factory OfficialSessionImportJournal.fromJson(Object? raw) {
    if (raw is! Map) throw const FormatException('invalid_field: journal');
    final json = raw.cast<String, Object?>();
    Never bad(String key) => throw FormatException('invalid_field: $key');
    String text(String key) {
      final value = json[key];
      if (value is! String || value.trim().isEmpty) bad(key);
      return value;
    }

    int integer(String key, {int min = 0}) {
      final value = json[key];
      if (value is! int || value < min) bad(key);
      return value;
    }

    int? optInteger(String key) {
      final value = json[key];
      if (value == null) return null;
      if (value is! int || value < 0) bad(key);
      return value;
    }

    final seedDigest = json['seedDigest'];
    if (seedDigest is! String) bad('seedDigest');
    final rawPending = json['pendingRetires'];
    if (rawPending != null && rawPending is! List) bad('pendingRetires');
    final pendingRetires = rawPending == null
        ? const <OfficialSessionRetireTarget>[]
        : <OfficialSessionRetireTarget>[
            for (final item in rawPending as List)
              OfficialSessionRetireTarget.fromJson(item),
          ];
    return OfficialSessionImportJournal(
      ownerAccountId: text('ownerAccountId'),
      aiProfileId: text('aiProfileId'),
      aiAccountId: text('aiAccountId'),
      conversationId: text('conversationId'),
      sessionId: text('sessionId'),
      sessionGeneration: integer('sessionGeneration', min: 1),
      authGeneration: integer('authGeneration'),
      personaVersion: integer('personaVersion', min: 1),
      bindingDigest: text('bindingDigest'),
      importBatchId: text('importBatchId'),
      sourceCutoffSeq: integer('sourceCutoffSeq'),
      sourceRevision: integer('sourceRevision'),
      firstVisibleSeq: optInteger('firstVisibleSeq'),
      workspaceId: json['workspaceId'] == null
          ? null
          : text('workspaceId'),
      seedDigest: seedDigest,
      boundary: integer('boundary'),
      stage: OfficialSessionImportStage.parse(json['stage']),
      attempts: integer('attempts'),
      updatedAtMs: integer('updatedAtMs'),
      lastErrorCode: json['lastErrorCode'] == null
          ? null
          : text('lastErrorCode'),
      pendingRetires: List<OfficialSessionRetireTarget>.unmodifiable(
        pendingRetires,
      ),
    );
  }
}

/// Persistence boundary for import journals. Production uses the account-scoped
/// encrypted [ClientPersistence] (Android Keystore vault); tests may use the
/// same adapter with a persisted map or the in-memory implementation.
abstract interface class OfficialSessionJournalStore {
  Future<OfficialSessionImportJournal?> read(String key);
  Future<void> write(OfficialSessionImportJournal journal);
}

final class InMemoryOfficialSessionJournalStore
    implements OfficialSessionJournalStore {
  final Map<String, OfficialSessionImportJournal> _items =
      <String, OfficialSessionImportJournal>{};

  @override
  Future<OfficialSessionImportJournal?> read(String key) async => _items[key];

  @override
  Future<void> write(OfficialSessionImportJournal journal) async {
    _items[journal.logicalKey] = journal;
  }
}

/// Journal section inside the existing account-scoped encrypted persistence.
final class ClientPersistenceOfficialSessionJournalStore
    implements OfficialSessionJournalStore {
  ClientPersistenceOfficialSessionJournalStore(
    this._persistence, {
    this.section = defaultSection,
  });

  static const String defaultSection = 'officialAgentSessionJournal';

  final ClientPersistence _persistence;
  final String section;

  Future<Map<String, Object?>> _sectionMap() async {
    final snapshot = await _persistence.read();
    final raw = snapshot?[section];
    if (raw == null) return <String, Object?>{};
    if (raw is! Map) {
      throw const FormatException('session journal section is invalid');
    }
    final out = <String, Object?>{};
    for (final entry in raw.entries) {
      if (entry.key is! String) {
        throw const FormatException('session journal section is invalid');
      }
      out[entry.key as String] = entry.value;
    }
    return out;
  }

  /// Serializes read-modify-write on the journal section for one persistence
  /// adapter, so concurrent writes to different logical keys cannot lose each
  /// other's updates.
  static final Expando<Future<void>> _sectionLocks = Expando<Future<void>>();

  Future<T> _locked<T>(Future<T> Function() action) {
    final previous = _sectionLocks[_persistence] ?? Future<void>.value();
    final done = Completer<void>();
    _sectionLocks[_persistence] = done.future;
    return previous.then((_) => action()).whenComplete(done.complete);
  }

  @override
  Future<OfficialSessionImportJournal?> read(String key) =>
      _locked(() async {
        final map = await _sectionMap();
        final raw = map[key];
        if (raw == null) return null;
        final journal = OfficialSessionImportJournal.fromJson(raw);
        if (journal.logicalKey != key) {
          throw const FormatException('session journal key mismatch');
        }
        return journal;
      });

  @override
  Future<void> write(OfficialSessionImportJournal journal) => _locked(() async {
    final map = await _sectionMap();
    map[journal.logicalKey] = journal.toJson();
    await writeClientSection(_persistence, section, map);
  });
}

/// Resolves the current G3a active binding for the B1 `prepareSession` entry.
typedef OfficialSessionBindingResolver = AgentPresetBinding? Function();

/// Called after the session is verified and before the journal is marked
/// `published`; PR2 persists the unique effective mapping here. Throwing keeps
/// the journal at `attached` so a retry republishes without re-creating.
typedef OfficialSessionPublishCallback =
    Future<void> Function(
      SessionReceipt receipt,
      OfficialHistorySeed seed,
      OfficialSessionImportJournal journal,
    );

/// Coordinates history selection, seed validation, journaled session creation
/// and same-ID recovery. See the library docs for the exact order and fences.
final class OfficialSessionPreparer implements TurnExchange {
  OfficialSessionPreparer({
    required this.historySource,
    required this.driver,
    required this.journalStore,
    this.bindingResolver,
    this.onPublished,
    this.turnWriteback,
    String Function()? newSessionId,
    String Function()? newImportBatchId,
    int Function()? nowMs,
    this.isCancelled,
    bool Function()? isLocalOnly,
  }) : _newSessionId = newSessionId ?? _defaultSessionId,
       _newImportBatchId = newImportBatchId ?? _defaultImportBatchId,
       _nowMs = nowMs ?? _systemNowMs,
       _isLocalOnly = isLocalOnly;

  final OfficialHistorySource historySource;
  final OfficialSessionDriver driver;
  final OfficialSessionJournalStore journalStore;
  final OfficialSessionBindingResolver? bindingResolver;
  final OfficialSessionPublishCallback? onPublished;

  /// G4b write-back delegate (`OfficialTurnWritebackCoordinator`). Null keeps
  /// `commitTurn` explicitly unsupported; it is never replaced by a fake.
  final TurnExchange? turnWriteback;
  final String Function() _newSessionId;
  final String Function() _newImportBatchId;
  final int Function() _nowMs;
  final bool Function()? isCancelled;

  /// R3/G7 local-only guard: null/false keeps the host-bound behaviour. In
  /// local-only mode the preparer ignores any host history snapshot, builds an
  /// empty seed (empty protected system header, zero turns, boundary 0) and
  /// never delegates write-back.
  final bool Function()? _isLocalOnly;

  static int _counter = 0;

  static String _defaultSessionId() {
    _counter++;
    final now = DateTime.now().toUtc().microsecondsSinceEpoch;
    return 'dsh-${now.toRadixString(36)}-${_counter.toRadixString(36)}';
  }

  static String _defaultImportBatchId() {
    _counter++;
    final now = DateTime.now().toUtc().microsecondsSinceEpoch;
    return 'batch-${now.toRadixString(36)}-${_counter.toRadixString(36)}';
  }

  static int _systemNowMs() => DateTime.now().toUtc().millisecondsSinceEpoch;

  // ------------------------------------------------------------------ B1 API

  /// B1 [TurnExchange.prepareSession]: resolves the current G3a binding,
  /// verifies the caller's source snapshot (`cutoff`, `revision`), and prepares
  /// (or resumes) the session. A source/binding change mints a new generation
  /// and preallocates a new session ID; an unchanged snapshot resumes the same
  /// session. The actual incremental/generation policy (append vs rebuild) is
  /// PR2's mapping layer; this entry never silently reuses a stale seed.
  @override
  Future<SessionReceipt> prepareSession(
    String binding,
    int cutoff,
    int revision,
  ) async {
    final current = bindingResolver?.call();
    if (current == null ||
        current.state == AgentPresetState.retired ||
        current.state == AgentPresetState.revoked) {
      throw const OfficialSessionPrepareException(
        OfficialSessionPrepareReason.revoked,
      );
    }
    if (cutoff < 0 || revision < 0) {
      throw const OfficialSessionPrepareException(
        OfficialSessionPrepareReason.conflict,
      );
    }
    if (current.bindingDigest != binding) {
      throw const OfficialSessionPrepareException(
        OfficialSessionPrepareReason.staleGeneration,
      );
    }
    final OfficialHistorySourceSnapshot snapshot;
    if (officialIsLocalOnly(_isLocalOnly)) {
      // R3/G7: local-only has no host history. Never read the history source
      // and never seed host turns; the caller must present the empty local
      // watermark (cutoff 0 / revision 0) — a host-derived watermark is stale.
      if (cutoff != 0 || revision != 0) {
        throw const OfficialSessionPrepareException(
          OfficialSessionPrepareReason.staleGeneration,
          detail: 'local-only history is empty',
        );
      }
      snapshot = _localSnapshotFor(current);
    } else {
      final loaded = await historySource.loadOfficialHistory(
        ownerAccountId: current.ownerAccountId,
        aiProfileId: current.aiProfileId,
        aiAccountId: current.aiAccountId,
        knownConversationId: current.conversationId,
      );
      if (loaded == null) {
        throw const OfficialSessionPrepareException(
          OfficialSessionPrepareReason.revoked,
          detail: 'history source unavailable',
        );
      }
      snapshot = loaded;
    }
    final selection = snapshot.selection;
    if (selection.sourceCutoffSeq != cutoff ||
        selection.sourceRevision != revision) {
      throw const OfficialSessionPrepareException(
        OfficialSessionPrepareReason.staleGeneration,
        detail: 'history snapshot moved',
      );
    }
    final conversationId =
        current.conversationId ?? selection.conversationId;
    final existing = await journalStore.read(
      _journalKey(
        current.ownerAccountId,
        current.aiProfileId,
        conversationId,
      ),
    );
    // The current selection must produce the exact same seed as the existing
    // generation. Checking cutoff/revision alone would let a changed selection
    // (e.g. recall-before-original or an edit) reuse a stale published journal.
    String? existingSeedDigest;
    if (existing != null && existing.stage != OfficialSessionImportStage.retired) {
      try {
        final metadata = OfficialHistorySeedMetadata(
          ownerAccountId: current.ownerAccountId,
          aiProfileId: current.aiProfileId,
          aiAccountId: current.aiAccountId,
          aiDisplayName: snapshot.aiDisplayName.trim().isEmpty
              ? current.aiDisplayName
              : snapshot.aiDisplayName,
          conversationId: conversationId,
          workspaceId: existing.workspaceId,
          personaVersion: current.personaVersion,
          authGeneration: current.authGeneration,
          sessionGeneration: existing.sessionGeneration,
          importBatchId: existing.importBatchId,
          sourceCutoffSeq: selection.sourceCutoffSeq,
          sourceRevision: selection.sourceRevision,
          bindingDigest: current.bindingDigest,
        );
        existingSeedDigest = buildOfficialHistorySeed(
          metadata: metadata,
          turns: selection.turns,
        ).digest;
      } on FormatException {
        existingSeedDigest = null;
      }
    }
    final sameSource =
        existing != null &&
        existing.stage != OfficialSessionImportStage.retired &&
        existing.sourceCutoffSeq == cutoff &&
        existing.sourceRevision == revision &&
        existing.bindingDigest == current.bindingDigest &&
        existing.authGeneration == current.authGeneration &&
        existing.personaVersion == current.personaVersion &&
        existing.aiAccountId == current.aiAccountId &&
        existing.seedDigest.isNotEmpty &&
        existing.seedDigest == existingSeedDigest;
    final String sessionId;
    final int sessionGeneration;
    final String importBatchId;
    if (existing != null && sameSource) {
      // A retired journal is terminal: it is never reused or resurrected, even
      // for the same session ID/generation/seed. A fresh generation gets a new
      // session ID and a strictly newer generation.
      sessionId = existing.sessionId;
      sessionGeneration = existing.sessionGeneration;
      importBatchId = existing.importBatchId;
    } else {
      sessionId = _newSessionId();
      sessionGeneration = (existing?.sessionGeneration ?? 0) + 1;
      importBatchId = _newImportBatchId();
    }
    // An unchanged, fully published snapshot with the same binding generation
    // is idempotent inside prepare(); it compares the actual seed digest and
    // returns the verified receipt without touching the driver.
    return prepare(
      binding: current,
      sessionId: sessionId,
      sessionGeneration: sessionGeneration,
      snapshot: snapshot,
      importBatchId: importBatchId,
      // Keep the workspace the journal was created with: the seed digest
      // includes workspaceId, so dropping it here would make a same-source
      // B1 resume look like a different seed (conflict).
      workspaceId: existing?.workspaceId,
      isCancelled: isCancelled,
    );
  }

  /// G4b owns write-back. When a delegate is injected (`turnWriteback`) the
  /// B1 `commitTurn` is forwarded to it unchanged; without one this stays an
  /// explicit unavailable result and never fakes a successful `TurnReceipt`.
  ///
  /// R3/G7: in local-only mode there is no host write-back. The call returns an
  /// empty receipt (no messages/artifacts, no delegate call) so an independent
  /// local turn never creates a host message, attachment, task or receipt.
  @override
  Future<TurnReceipt> commitTurn(TurnSource source, R3Json result) async {
    if (officialIsLocalOnly(_isLocalOnly)) {
      return const TurnReceipt(
        messages: <String, String>{},
        artifacts: <String, String>{},
      );
    }
    final delegate = turnWriteback;
    if (delegate == null) {
      throw const R3Error('unsupported_capability');
    }
    return delegate.commitTurn(source, result);
  }

  // ------------------------------------------------------------- explicit API

  /// Prepares one session generation from an already-selected history snapshot.
  ///
  /// `sessionId` and `sessionGeneration` are preallocated by the caller (PR2
  /// mapping layer or [prepareSession]). The journal is persisted before any
  /// driver call. On interruption the same `(sessionId, sessionGeneration,
  /// importBatchId)` resumes with the same seed digest; a published journal is
  /// returned idempotently; a conflicting seed for a live generation is refused.
  Future<SessionReceipt> prepare({
    required AgentPresetBinding binding,
    required String sessionId,
    required int sessionGeneration,
    required OfficialHistorySourceSnapshot snapshot,
    String? importBatchId,
    String? workspaceId,
    bool Function()? isCancelled,
  }) async {
    final cancelCheck = isCancelled ?? this.isCancelled;
    void checkCancelled() {
      if (cancelCheck?.call() == true) {
        throw const OfficialSessionPrepareException(
          OfficialSessionPrepareReason.cancelled,
        );
      }
    }

    _validateBinding(binding);
    // R3/G7: in local-only mode the caller's snapshot is never injected — even
    // if a host history source somehow returned turns. Only the empty local
    // snapshot (empty protected header, zero turns) is seeded.
    final effectiveSnapshot = officialIsLocalOnly(_isLocalOnly)
        ? _localSnapshotFor(binding)
        : snapshot;
    final selection = effectiveSnapshot.selection;
    _validateSelectionMatchesBinding(binding, selection);
    if (sessionId.trim().isEmpty) {
      throw const OfficialSessionPrepareException(
        OfficialSessionPrepareReason.invalidBinding,
        detail: 'sessionId',
      );
    }
    if (sessionGeneration < 1) {
      throw const OfficialSessionPrepareException(
        OfficialSessionPrepareReason.invalidBinding,
        detail: 'sessionGeneration',
      );
    }
    final conversationId = selection.conversationId;
    if (binding.conversationId != null &&
        binding.conversationId != conversationId) {
      throw const OfficialSessionPrepareException(
        OfficialSessionPrepareReason.invalidBinding,
        detail: 'conversationId',
      );
    }
    final batchId = (importBatchId == null || importBatchId.trim().isEmpty)
        ? _newImportBatchId()
        : importBatchId;
    final displayName = effectiveSnapshot.aiDisplayName.trim().isEmpty
        ? binding.aiDisplayName
        : effectiveSnapshot.aiDisplayName;
    final OfficialHistorySeed seed;
    try {
      final metadata = OfficialHistorySeedMetadata(
        ownerAccountId: binding.ownerAccountId,
        aiProfileId: binding.aiProfileId,
        aiAccountId: binding.aiAccountId,
        aiDisplayName: displayName,
        conversationId: conversationId,
        workspaceId: workspaceId,
        personaVersion: binding.personaVersion,
        authGeneration: binding.authGeneration,
        sessionGeneration: sessionGeneration,
        importBatchId: batchId,
        sourceCutoffSeq: selection.sourceCutoffSeq,
        sourceRevision: selection.sourceRevision,
        bindingDigest: binding.bindingDigest,
      );
      seed = buildOfficialHistorySeed(metadata: metadata, turns: selection.turns);
    } on FormatException catch (error) {
      throw OfficialSessionPrepareException(
        OfficialSessionPrepareReason.invalidSeed,
        detail: error.message,
      );
    }
    final key = _journalKey(
      binding.ownerAccountId,
      binding.aiProfileId,
      conversationId,
    );
    final existing = await journalStore.read(key);
    final now = _nowMs();
    var attempts = 1;
    var pendingRetires = <OfficialSessionRetireTarget>[
      ...?existing?.pendingRetires,
    ];
    void addPendingRetire(OfficialSessionImportJournal old) {
      if (old.stage != OfficialSessionImportStage.persisted &&
          old.stage != OfficialSessionImportStage.attached &&
          old.stage != OfficialSessionImportStage.published) {
        return;
      }
      final target = OfficialSessionRetireTarget(
        sessionId: old.sessionId,
        authGeneration: old.authGeneration,
        sessionGeneration: old.sessionGeneration,
        reason: 'replaced',
      );
      final already = pendingRetires.any(
        (t) =>
            t.sessionId == target.sessionId &&
            t.authGeneration == target.authGeneration &&
            t.sessionGeneration == target.sessionGeneration,
      );
      if (!already) pendingRetires.add(target);
    }

    if (existing != null) {
      final sameSession = existing.sessionId == sessionId;
      final sameDigest = existing.seedDigest == seed.digest;
      final sameGeneration = existing.sessionGeneration == sessionGeneration;
      if (existing.stage == OfficialSessionImportStage.retired) {
        // A retired journal is terminal: the same session ID/generation can
        // never be prepared again (not even with the same seed), so a restart
        // or a driver that lost its in-memory fence cannot resurrect it.
        if (sameSession || sessionGeneration <= existing.sessionGeneration) {
          throw const OfficialSessionPrepareException(
            OfficialSessionPrepareReason.staleGeneration,
          );
        }
        // New generation with a new session ID: allowed; only older pending
        // retires are carried forward.
      } else if (!sameSession || !sameGeneration) {
        // A newer generation may replace an old one; an older or unrelated
        // generation must never overwrite a newer live mapping, and a new
        // generation never reuses the old session ID.
        if (sessionGeneration <= existing.sessionGeneration || sameSession) {
          throw const OfficialSessionPrepareException(
            OfficialSessionPrepareReason.staleGeneration,
          );
        }
        addPendingRetire(existing);
      } else if (!sameDigest) {
        throw const OfficialSessionPrepareException(
          OfficialSessionPrepareReason.conflict,
          detail: 'seed changed for the same session generation',
        );
      } else {
        attempts = existing.attempts + 1;
        // A published generation can only be reused by the same binding
        // generation; a revoked/rebound auth generation must not resurrect it.
        if (existing.stage == OfficialSessionImportStage.published ||
            existing.stage == OfficialSessionImportStage.attached) {
          if (existing.authGeneration != binding.authGeneration ||
              existing.bindingDigest != binding.bindingDigest) {
            throw const OfficialSessionPrepareException(
              OfficialSessionPrepareReason.staleGeneration,
            );
          }
        }
        if (existing.stage == OfficialSessionImportStage.published &&
            existing.boundary == seed.boundary) {
          // Fully published and unchanged: verify the binding generation is
          // still the same, return the receipt without driver calls.
          return SessionReceipt(
            sessionId: existing.sessionId,
            generation: existing.sessionGeneration,
            expectedBoundary: existing.boundary,
          );
        }
      }
    }
    OfficialSessionImportJournal journal = OfficialSessionImportJournal(
      ownerAccountId: binding.ownerAccountId,
      aiProfileId: binding.aiProfileId,
      aiAccountId: binding.aiAccountId,
      conversationId: conversationId,
      sessionId: sessionId,
      sessionGeneration: sessionGeneration,
      authGeneration: binding.authGeneration,
      personaVersion: binding.personaVersion,
      bindingDigest: binding.bindingDigest,
      importBatchId: batchId,
      sourceCutoffSeq: selection.sourceCutoffSeq,
      sourceRevision: selection.sourceRevision,
      firstVisibleSeq: selection.firstVisibleSeq,
      workspaceId: workspaceId,
      seedDigest: seed.digest,
      boundary: 0,
      stage: OfficialSessionImportStage.preparing,
      attempts: attempts,
      updatedAtMs: now,
      pendingRetires: List<OfficialSessionRetireTarget>.unmodifiable(
        pendingRetires,
      ),
    );
    if (existing != null &&
        existing.stage != OfficialSessionImportStage.retired &&
        existing.sessionId == sessionId &&
        existing.sessionGeneration == sessionGeneration) {
      // Resume from the durable stage; never regress a persisted/attached
      // journal back to preparing on a retry.
      journal = journal.copyWith(
        boundary: existing.boundary,
        stage: existing.stage,
        clearError: true,
      );
    }
    // Always persist the preallocated session ID and stage BEFORE create.
    // A resumed journal keeps its durable persisted/attached stage: preparation
    // never regresses the import journal on retry.
    await _writeJournal(
      journal.clearLastError(),
      failureCode: OfficialSessionPrepareReason.persistFailed,
    );
    journal = journal.clearLastError();

    Future<void> fail(String code, {OfficialSessionImportStage? stage}) async {
      journal = journal.copyWith(
        stage: stage ?? journal.stage,
        lastErrorCode: code,
        updatedAtMs: _nowMs(),
      );
      try {
        await journalStore.write(journal);
      } catch (_) {
        // The original failure code is the more useful signal; the journal
        // may still hold the previous durable stage and resume will re-inspect.
      }
    }

    checkCancelled();

    // 1) Inspect first: an unknown previous create result is resolved by
    //    reading back, never by blindly creating a duplicate session.
    OfficialSessionInspection inspection;
    try {
      inspection = await driver.inspectSession(
        sessionId: sessionId,
        account: binding.ownerAccountId,
        authGeneration: binding.authGeneration,
        sessionGeneration: sessionGeneration,
      );
    } catch (_) {
      await fail(OfficialSessionPrepareReason.runtimeUnavailable);
      throw const OfficialSessionPrepareException(
        OfficialSessionPrepareReason.runtimeUnavailable,
        detail: 'inspect failed',
      );
    }
    _throwIfStaleInspection(inspection, binding.authGeneration);
    final inspectionMatches = _inspectionMatches(inspection, seed);
    if (inspection.exists && inspection.persistedComplete && !inspectionMatches) {
      await fail(OfficialSessionPrepareReason.sessionConflict);
      throw const OfficialSessionPrepareException(
        OfficialSessionPrepareReason.sessionConflict,
        detail: 'existing session is a different session log',
      );
    }
    var persistedReady = inspection.exists && inspection.persistedComplete;
    // A read-back-verified usable session (even after a crash between attach
    // success and the 'attached' checkpoint) must not repeat create or attach;
    // it resumes directly at the publish step. Attach is only retried when the
    // inspection cannot prove workspace/list/follow/first-screen readiness.
    final alreadyAttached = inspection.fullyUsable && inspectionMatches;

    // 2) Create only when the durable session log is absent/incomplete.
    if (!persistedReady) {
      checkCancelled();
      OfficialSessionCreateReceipt? create;
      var createThrew = false;
      try {
        create = await driver.createSeededSession(
          sessionId: sessionId,
          account: binding.ownerAccountId,
          authGeneration: binding.authGeneration,
          sessionGeneration: sessionGeneration,
          seed: seed,
        );
      } catch (_) {
        createThrew = true;
      }
      if (create == null || !create.accepted || !create.persisted || createThrew) {
        // Read back before deciding: sessionData.create() may have persisted
        // the seed even when the receipt was rejected/unknown.
        OfficialSessionInspection after;
        try {
          after = await driver.inspectSession(
            sessionId: sessionId,
            account: binding.ownerAccountId,
            authGeneration: binding.authGeneration,
            sessionGeneration: sessionGeneration,
          );
        } catch (_) {
          final code = create?.errorCode ?? OfficialSessionPrepareReason.runtimeUnavailable;
          await fail(code);
          throw OfficialSessionPrepareException(
            code,
            detail: 'create result unknown and inspect failed',
          );
        }
        _throwIfStaleInspection(after, binding.authGeneration);
        if (after.exists && after.persistedComplete) {
          if (!_inspectionMatches(after, seed)) {
            await fail(OfficialSessionPrepareReason.sessionConflict);
            throw const OfficialSessionPrepareException(
              OfficialSessionPrepareReason.sessionConflict,
            );
          }
          persistedReady = true;
        } else {
          final rawCode = create?.errorCode;
          final code = rawCode != null &&
                  rawCode.isNotEmpty &&
                  (rawCode == OfficialSessionDriverReason.staleGeneration ||
                      rawCode == OfficialSessionDriverReason.revoked ||
                      rawCode == OfficialSessionDriverReason.engineNotRunning ||
                      rawCode == OfficialSessionDriverReason.accountMismatch ||
                      rawCode == OfficialSessionDriverReason.runtimeUnavailable ||
                      rawCode == OfficialSessionDriverReason.invalidSeed ||
                      rawCode == OfficialSessionDriverReason.sessionConflict)
              ? rawCode
              : OfficialSessionPrepareReason.persistFailed;
          await fail(code);
          throw OfficialSessionPrepareException(code, detail: 'create failed');
        }
      } else {
        // Even an accepted+persisted receipt is verified by reading back.
        OfficialSessionInspection after;
        try {
          after = await driver.inspectSession(
            sessionId: sessionId,
            account: binding.ownerAccountId,
            authGeneration: binding.authGeneration,
            sessionGeneration: sessionGeneration,
          );
        } catch (_) {
          await fail(OfficialSessionPrepareReason.runtimeUnavailable);
          throw const OfficialSessionPrepareException(
            OfficialSessionPrepareReason.runtimeUnavailable,
            detail: 'post-create inspect failed',
          );
        }
        _throwIfStaleInspection(after, binding.authGeneration);
        if (!after.exists ||
            !after.persistedComplete ||
            !_inspectionMatches(after, seed)) {
          final conflict = after.exists &&
              after.persistedComplete &&
              !_inspectionMatches(after, seed);
          final code = conflict
              ? OfficialSessionPrepareReason.sessionConflict
              : OfficialSessionPrepareReason.persistFailed;
          await fail(code);
          throw OfficialSessionPrepareException(
            code,
            detail: conflict ? 'session log conflict' : 'seed not durably flushed',
          );
        }
        persistedReady = true;
      }
    }
    if (!persistedReady) {
      await fail(OfficialSessionPrepareReason.persistFailed);
      throw const OfficialSessionPrepareException(
        OfficialSessionPrepareReason.persistFailed,
      );
    }

    // 3) Persist the 'persisted' checkpoint before attaching, so a crash or
    //    attach failure is distinguishable from "not written yet".
    journal = journal.copyWith(
      stage: alreadyAttached
          ? OfficialSessionImportStage.attached
          : OfficialSessionImportStage.persisted,
      boundary: seed.boundary,
      clearError: true,
      updatedAtMs: _nowMs(),
    );
    await _writeJournal(
      journal,
      failureCode: OfficialSessionPrepareReason.persistFailed,
    );

    // 4) Attach to the workspace. A failure keeps the journal at 'persisted';
    //    retry re-inspects the complete log and re-attaches the SAME session ID.
    checkCancelled();
    if (!alreadyAttached) {
      OfficialSessionAttachReceipt? attach;
      try {
        attach = await driver.attachSession(
          sessionId: sessionId,
          account: binding.ownerAccountId,
          authGeneration: binding.authGeneration,
          sessionGeneration: sessionGeneration,
          workspaceId: workspaceId,
        );
      } catch (_) {
        attach = null;
      }
      if (attach == null || !attach.fullyReady) {
        if (attach == null) {
          // Unknown attach outcome: read back whether the workspace association
          // actually landed before reporting failure.
          try {
            final after = await driver.inspectSession(
              sessionId: sessionId,
              account: binding.ownerAccountId,
              authGeneration: binding.authGeneration,
              sessionGeneration: sessionGeneration,
            );
            _throwIfStaleInspection(after, binding.authGeneration);
            if (after.fullyUsable && _inspectionMatches(after, seed)) {
              attach = const OfficialSessionAttachReceipt(
                accepted: true,
                workspaceReady: true,
                listed: true,
                followReady: true,
                firstScreenReady: true,
              );
            }
          } catch (error) {
            if (error is OfficialSessionPrepareException) rethrow;
          }
        }
        if (attach == null || !attach.fullyReady) {
          final rawCode = attach?.errorCode;
          final code = rawCode != null &&
                  rawCode.isNotEmpty &&
                  (rawCode == OfficialSessionDriverReason.staleGeneration ||
                      rawCode == OfficialSessionDriverReason.revoked ||
                      rawCode == OfficialSessionDriverReason.engineNotRunning ||
                      rawCode == OfficialSessionDriverReason.accountMismatch ||
                      rawCode == OfficialSessionDriverReason.runtimeUnavailable)
              ? rawCode
              : OfficialSessionPrepareReason.attachFailed;
          await fail(code, stage: OfficialSessionImportStage.persisted);
          throw OfficialSessionPrepareException(code, detail: 'attach');
        }
      }

      journal = journal.copyWith(
        stage: OfficialSessionImportStage.attached,
        boundary: seed.boundary,
        clearError: true,
        updatedAtMs: _nowMs(),
      );
      await _writeJournal(
        journal,
        failureCode: OfficialSessionPrepareReason.persistFailed,
      );
    }

    // 5) Verify workspace/list/follow/first-screen through the driver's attach
    //    receipt, then publish the unique effective mapping before marking the
    //    journal published. A publish failure stays at 'attached' and resumes
    //    without re-creating or re-importing.
    final receipt = SessionReceipt(
      sessionId: sessionId,
      generation: sessionGeneration,
      expectedBoundary: seed.boundary,
    );
    checkCancelled();
    if (onPublished != null) {
      try {
        await onPublished!(receipt, seed, journal);
      } catch (_) {
        await fail(
          OfficialSessionPrepareReason.publishFailed,
          stage: OfficialSessionImportStage.attached,
        );
        throw const OfficialSessionPrepareException(
          OfficialSessionPrepareReason.publishFailed,
        );
      }
    }
    journal = journal.copyWith(
      stage: OfficialSessionImportStage.published,
      boundary: seed.boundary,
      clearError: true,
      updatedAtMs: _nowMs(),
    );
    await _writeJournal(
      journal,
      failureCode: OfficialSessionPrepareReason.persistFailed,
    );
    return receipt;
  }

  // --------------------------------------------------------------- retirement

  /// Retires the mapped session for a revoked/changed binding generation and
  /// marks the journal retired. Safe to call repeatedly; a missing journal is a
  /// no-op. The driver is called with both generations so the native layer can
  /// reject stale callbacks; failures are reported as a typed exception and
  /// leave the journal stage unchanged for retry.
  Future<OfficialSessionRetireReceipt> retire({
    required String ownerAccountId,
    required String aiProfileId,
    required String conversationId,
    required int authGeneration,
    required int sessionGeneration,
    String reason = 'revoked',
  }) async {
    final key = _journalKey(ownerAccountId, aiProfileId, conversationId);
    final journal = await journalStore.read(key);
    if (journal == null) {
      return const OfficialSessionRetireReceipt(accepted: true);
    }
    final matchesCurrent = journal.authGeneration == authGeneration &&
        journal.sessionGeneration == sessionGeneration;
    if (matchesCurrent && journal.stage == OfficialSessionImportStage.retired) {
      return const OfficialSessionRetireReceipt(accepted: true);
    }
    final pendingMatchIndex = matchesCurrent
        ? -1
        : journal.pendingRetires.indexWhere(
            (t) =>
                t.authGeneration == authGeneration &&
                t.sessionGeneration == sessionGeneration,
          );
    final String targetSessionId;
    if (matchesCurrent) {
      targetSessionId = journal.sessionId;
    } else if (pendingMatchIndex >= 0) {
      targetSessionId = journal.pendingRetires[pendingMatchIndex].sessionId;
    } else {
      throw const OfficialSessionPrepareException(
        OfficialSessionPrepareReason.staleGeneration,
      );
    }
    OfficialSessionRetireReceipt receipt;
    try {
      receipt = await driver.retireSession(
        sessionId: targetSessionId,
        account: ownerAccountId,
        authGeneration: authGeneration,
        sessionGeneration: sessionGeneration,
        reason: reason,
      );
    } catch (_) {
      receipt = const OfficialSessionRetireReceipt(
        accepted: false,
        errorCode: OfficialSessionDriverReason.runtimeUnavailable,
      );
    }
    if (receipt.accepted) {
      final next = matchesCurrent
          ? journal.copyWith(
              stage: OfficialSessionImportStage.retired,
              updatedAtMs: _nowMs(),
              clearError: true,
            )
          : journal.copyWith(
              pendingRetires: List<OfficialSessionRetireTarget>.unmodifiable(
                <OfficialSessionRetireTarget>[
                  for (var i = 0; i < journal.pendingRetires.length; i++)
                    if (i != pendingMatchIndex) journal.pendingRetires[i],
                ],
              ),
              updatedAtMs: _nowMs(),
              clearError: true,
            );
      await _writeJournal(
        next,
        failureCode: OfficialSessionPrepareReason.persistFailed,
      );
    } else {
      final failed = journal.copyWith(
        lastErrorCode:
            receipt.errorCode ?? OfficialSessionPrepareReason.runtimeUnavailable,
        updatedAtMs: _nowMs(),
      );
      try {
        await journalStore.write(failed);
      } catch (_) {}
    }
    return receipt;
  }

  // ------------------------------------------------------------------ helpers

  Future<void> _writeJournal(
    OfficialSessionImportJournal journal, {
    required String failureCode,
  }) async {
    try {
      await journalStore.write(journal);
    } catch (_) {
      throw OfficialSessionPrepareException(
        failureCode,
        detail: 'journal write failed',
      );
    }
  }

  /// Empty local-only snapshot derived only from the active binding identity.
  /// Conversation id = the binding's local conversation or the stable
  /// `local-conversation-<aiProfile>` id; no host history is read.
  OfficialHistorySourceSnapshot _localSnapshotFor(AgentPresetBinding binding) =>
      officialEmptyLocalHistorySnapshot(
        ownerAccountId: binding.ownerAccountId,
        aiProfileId: binding.aiProfileId,
        aiAccountId: binding.aiAccountId,
        conversationId: binding.conversationId,
      );

  void _validateBinding(AgentPresetBinding binding) {
    if (binding.presetId != 'jingyu-persona' ||
        (binding.state != AgentPresetState.active &&
            binding.state != AgentPresetState.locked) ||
        binding.ownerAccountId.trim().isEmpty ||
        binding.aiProfileId.trim().isEmpty ||
        binding.aiAccountId.trim().isEmpty ||
        binding.aiDisplayName.trim().isEmpty ||
        binding.bindingDigest.trim().isEmpty ||
        binding.personaVersion < 1 ||
        binding.authGeneration < 0) {
      if (binding.state == AgentPresetState.retired ||
          binding.state == AgentPresetState.revoked) {
        throw const OfficialSessionPrepareException(
          OfficialSessionPrepareReason.revoked,
        );
      }
      throw const OfficialSessionPrepareException(
        OfficialSessionPrepareReason.invalidBinding,
      );
    }
  }

  void _validateSelectionMatchesBinding(
    AgentPresetBinding binding,
    OfficialHistorySelection selection,
  ) {
    if (selection.ownerAccountId != binding.ownerAccountId ||
        selection.aiProfileId != binding.aiProfileId ||
        selection.aiAccountId != binding.aiAccountId) {
      throw const OfficialSessionPrepareException(
        OfficialSessionPrepareReason.invalidBinding,
        detail: 'history identity does not match binding',
      );
    }
  }

  void _throwIfStaleInspection(
    OfficialSessionInspection inspection,
    int authGeneration,
  ) {
    final code = inspection.errorCode;
    if (code == OfficialSessionDriverReason.staleGeneration ||
        code == OfficialSessionDriverReason.revoked) {
      final resolved = code == OfficialSessionDriverReason.revoked
          ? OfficialSessionPrepareReason.revoked
          : OfficialSessionPrepareReason.staleGeneration;
      throw OfficialSessionPrepareException(resolved);
    }
    if (code == OfficialSessionDriverReason.engineNotRunning ||
        code == OfficialSessionDriverReason.accountMismatch ||
        code == OfficialSessionDriverReason.runtimeUnavailable) {
      throw OfficialSessionPrepareException(code!);
    }
    // `authGeneration` is carried for the native fence; any non-empty
    // inspection error other than the known stale codes is an honest failure.
    final errorCode = inspection.errorCode;
    if (inspection.exists && errorCode != null) {
      throw OfficialSessionPrepareException(errorCode);
    }
  }

  bool _inspectionMatches(
    OfficialSessionInspection inspection,
    OfficialHistorySeed seed,
  ) {
    // Fail closed: an existing/complete session is only adopted when the
    // driver proves the exact seed digest, durable boundary and event count.
    // Missing verification fields are never treated as a match.
    if (inspection.seedDigest == null ||
        inspection.seedDigest != seed.digest) {
      return false;
    }
    if (inspection.boundary == null || inspection.boundary != seed.boundary) {
      return false;
    }
    if (inspection.eventCount == null ||
        inspection.eventCount != seed.events.length) {
      return false;
    }
    return true;
  }
}
