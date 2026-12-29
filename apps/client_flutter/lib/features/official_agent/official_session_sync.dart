/// R3/G3b PR2 session coordinator: mapping, generations, incremental append /
/// rebuild and the old-generation fence.
///
/// Owns the client-side history lifecycle for one selected own AI:
///
/// 1. gate on the G3a local ledger (`authGeneration`, persona, evidence
///    digest, selected AI, account) — a revoked/changed binding fences the old
///    mapping immediately and never resolves a target;
/// 2. load the authorized history selection (PR1 [OfficialHistorySource]);
/// 3. plan `reuse / append / rebuild` with the pure core rules;
/// 4. reuse: verify the DSH session via `inspectSession` and resume/repair the
///    same `(sessionId, sessionGeneration)` through PR1 `prepare` when it
///    exists but is not fully usable; a missing session rebuilds;
/// 5. append: `appendSeededEvents` on the same session/generation only; an
///    unsupported/rejected append rebuilds a new session + generation;
/// 6. rebuild: fence + retire the old generation first, publish the
///    provisional G3a binding `{new sessionId, generation N+1, boundary 0}`,
///    run PR1 `prepare` (which persists the unique mapping through
///    [onPublished] before marking the journal published), then expose the
///    verified final target `{sessionId, generation, expectedBoundary}`.
///
/// Append keeps the same `sessionId` + `sessionGeneration` and advances only
/// `expectedBoundary`/source watermarks: the trusted page extension reports
/// the DSH session's generation, and PR1's journal/preparer/retire is keyed by
/// it, so bumping the generation for an in-place append would break readiness
/// and retirement. Rebuild allocates a new session ID and `generation + 1`.
///
/// The coordinator is a [ChangeNotifier]; the entry listens so a fenced
/// mapping (revoke / AI switch / account switch / source rebuild) masks and
/// clears the old page before a new target can be resolved.
library;

import 'dart:async';

import 'package:flutter/foundation.dart' show ChangeNotifier, Listenable;
import 'package:jingyu_core/agent_preset.dart';
import 'package:jingyu_core/jingyu_core.dart' show SessionReceipt;
import 'package:jingyu_core/official_session.dart';

import 'official_history_source.dart';
import 'official_local_material.dart';
import 'official_local_provider.dart';
import 'official_session_driver.dart';
import 'official_session_mapping.dart';
import 'official_session_preparer.dart';
import 'official_web_entry.dart';
import 'official_web_models.dart';

/// One serialized resolution context (immutable snapshot of the gates).
final class _Ctx {
  const _Ctx({
    required this.account,
    required this.runtimeGeneration,
    required this.history,
    required this.selection,
    required this.local,
    required this.stamp,
    required this.key,
    required this.aiDisplayName,
    required this.localProfile,
  });

  final String account;
  final int? runtimeGeneration;
  final OfficialHistorySourceSnapshot history;
  final OfficialHistorySelection selection;
  final LocalAgentBinding local;
  final LocalAgentProfile? localProfile;
  final OfficialSessionBindingStamp stamp;
  final String key;
  final String aiDisplayName;
}

/// Data captured before PR1 `prepare` so [onPublished] can commit the unique
/// mapping in the same checkpoint as the published journal.
final class _PendingPublish {
  const _PendingPublish({
    required this.key,
    required this.stamp,
    required this.selection,
    required this.aiDisplayName,
    required this.workspaceId,
    required this.expectedCurrentGeneration,
    required this.createdAtMs,
    required this.plannedSessionId,
    required this.plannedGeneration,
  });

  final String key;
  final OfficialSessionBindingStamp stamp;
  final OfficialHistorySelection selection;
  final String aiDisplayName;
  final String? workspaceId;
  final int? expectedCurrentGeneration;
  final int createdAtMs;
  final String plannedSessionId;
  final int plannedGeneration;
}

/// Client-side coordinator for G3b mappings, generations and incremental sync.
final class OfficialSessionCoordinator extends ChangeNotifier {
  OfficialSessionCoordinator({
    required this.localAgent,
    required this.historySource,
    required this.preparer,
    required this.driver,
    OfficialSessionMappingStore? store,
    Future<OfficialSessionMappingStore> Function()? storeLoader,
    required this.publishBinding,
    this.modelListenable,
    String Function()? newSessionId,
    int Function()? nowMs,
  }) : _newSessionId = newSessionId ?? _defaultSessionId,
       _nowMs = nowMs ?? _systemNowMs {
    if (store != null) {
      this.store = store;
      _storeLoaded = true;
      _storeReady = Future<OfficialSessionMappingStore>.value(store);
    } else if (storeLoader != null) {
      _storeReady = storeLoader().then((OfficialSessionMappingStore value) {
        this.store = value;
        _storeLoaded = true;
        return value;
      });
    } else {
      throw ArgumentError('store or storeLoader is required');
    }
    localAgent.addListener(_onLocalChanged);
    modelListenable?.addListener(_onLocalChanged);
  }

  static const String _presetId = OfficialUiExpectation.defaultPresetId;
  static int _sessionCounter = 0;

  /// The G3a local material service (ledger + selected own AI).
  final OfficialLocalAgentService localAgent;

  /// PR1 authorized history source (owner-AI direct history selection).
  final OfficialHistorySource historySource;

  /// PR1 prepare/journal orchestrator; constructed with `onPublished` bound to
  /// [onPublished] so the mapping commits before the journal is published.
  final OfficialSessionPreparer preparer;

  /// PR1 session driver (`inspectSession` / `appendSeededEvents`, ...).
  final OfficialSessionDriver driver;

  /// Durable mapping/source-map store; available after [_storeReady] resolves.
  late final OfficialSessionMappingStore store;

  /// Publishes the G3a runtime binding material for a provisional/final
  /// expectation; true only when the runtime accepted it.
  final Future<bool> Function(OfficialUiExpectation expectation) publishBinding;

  /// Optional model/selection change signal (the G3a service does not notify
  /// on every model change): used to fence mappings immediately on revoke,
  /// account switch or AI selection change.
  final Listenable? modelListenable;

  final String Function() _newSessionId;
  final int Function() _nowMs;

  bool _disposed = false;
  bool _storeLoaded = false;
  late final Future<OfficialSessionMappingStore> _storeReady;
  int _requestSeq = 0;
  Future<void> _serialTail = Future<void>.value();
  _PendingPublish? _pendingPublish;

  static String _defaultSessionId() {
    _sessionCounter++;
    final now = DateTime.now().toUtc().microsecondsSinceEpoch;
    return 'dsh-${now.toRadixString(36)}-${_sessionCounter.toRadixString(36)}';
  }

  static int _systemNowMs() => DateTime.now().toUtc().millisecondsSinceEpoch;

  // ------------------------------------------------------------------ public
  /// The committed target for the current selection, synchronously. Returns
  /// null when there is no active mapping or its binding/auth stamp no longer
  /// matches the local ledger (revoked/changed) — the entry then treats the
  /// old page as stale.
  OfficialUiSessionTarget? currentTarget(OfficialAgentBindingInput input) {
    if (_disposed || !_storeLoaded) return null;
    try {
      final account = input.accountId;
      // R3/G7: the target is fenced by the effective owner (signed-in account
      // in host-bound mode, synthetic local owner in local-only mode).
      if (account.isEmpty || input.model.officialOwnerAccountId != account) {
        return null;
      }
      final snapshot = localAgent.captureRequest(
        requestId: 'g3b-current:$account',
      );
      if (snapshot == null) return null;
      final local = snapshot.binding;
      final profile = snapshot.profile;
      if (!local.isActive ||
          local.ownerAccountId != account ||
          local.authGeneration < 1) {
        return null;
      }
      final conversationId = local.evidence.conversationId ??
          (input.model.officialLocalOnly
              ? officialLocalConversationId(profile.aiProfileId)
              : null);
      if (conversationId == null || conversationId.isEmpty) return null;
      final key = officialSessionLogicalKey(
        account,
        profile.aiProfileId,
        conversationId,
      );
      final mapping = store.mappingFor(key);
      if (mapping == null || !mapping.isActive) return null;
      if (mapping.ownerAccountId != account ||
          mapping.aiProfileId != profile.aiProfileId ||
          mapping.aiAccountId != profile.aiAccountId ||
          mapping.authGeneration != local.authGeneration ||
          mapping.personaVersion != local.evidence.personaVersion ||
          mapping.bindingDigest != local.bindingDigest) {
        return null;
      }
      return OfficialUiSessionTarget(
        sessionId: mapping.sessionId,
        sessionGeneration: mapping.sessionGeneration,
        expectedBoundary: mapping.expectedBoundary,
      );
    } catch (_) {
      return null;
    }
  }

  /// Prepares (or reuses) the verified session target for [input]. Never
  /// throws; returns null when no honest target can be produced (no binding,
  /// history unavailable, publish rejected, prepare failed, revoked...).
  Future<OfficialUiSessionTarget?> resolveTarget(
    OfficialAgentBindingInput input,
  ) => _enqueue(() async {
    try {
      await _storeReady;
      if (_disposed) return null;
      return await _resolveTarget(input);
    } catch (_) {
      // Fail closed: an unreadable mapping archive or an unexpected local
      // failure never resolves an old session target.
      return null;
    }
  });

  /// PR1 publish hook: persists the unique effective mapping before the
  /// journal is marked published. Throwing would fail the publish step; this
  /// method only throws on a mapping-store conflict so PR1 can keep the
  /// journal at `attached` and retry.
  Future<void> onPublished(
    SessionReceipt receipt,
    OfficialHistorySeed seed,
    OfficialSessionImportJournal journal,
  ) async {
    final pending = _pendingPublish;
    if (pending == null) return;
    if (receipt.sessionId != pending.plannedSessionId ||
        receipt.generation != pending.plannedGeneration) {
      // A different/B1 prepareSession call published while we had a pending
      // context: never bind the wrong session to our pending selection.
      return;
    }
    await _commitPublished(
      pending,
      receipt,
      seedDigest: seed.digest,
      journal: journal,
      seedEvents: seed.events,
    );
  }

  /// Fences the mapping for [logicalKey] if it is still live (used by tests
  /// and by the binding reconciliation path).
  Future<void> fenceForTest(
    String logicalKey, {
    String reason = 'revoked',
    OfficialSessionMappingState state = OfficialSessionMappingState.revoked,
  }) => _enqueue(() async {
    if (!_storeLoaded) return;
    final mapping = store.mappingFor(logicalKey);
    if (mapping == null || !mapping.isActive) return;
    await _fenceAndRetire(mapping, state: state, reason: reason);
  });

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    localAgent.removeListener(_onLocalChanged);
    modelListenable?.removeListener(_onLocalChanged);
    super.dispose();
  }

  // ---------------------------------------------------------------- internals

  Future<T> _enqueue<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _serialTail = _serialTail.then((_) async {
      try {
        completer.complete(await action());
      } catch (error, stack) {
        completer.completeError(error, stack);
      }
    });
    return completer.future;
  }

  void _onLocalChanged() {
    if (_disposed) return;
    if (!localAgent.ready) return;
    unawaited(
      _enqueue(_reconcileBindings).then<void>(
        (_) {},
        onError: (Object _, StackTrace _) {},
      ),
    );
  }

  /// Fences every active mapping whose binding/auth stamp no longer matches
  /// the G3a ledger, or whose owner is no longer the signed-in account.
  /// Dual AI A/B are independent: revoking A never touches B's row.
  Future<void> _reconcileBindings() async {
    if (_disposed || !_storeLoaded) return;
    final owner = localAgent.connectedOwnerAccountId;
    final toFence = <(OfficialSessionMapping, OfficialSessionMappingState, String)>[];
    for (final mapping in store.mappings) {
      if (!mapping.isActive) continue;
      if (owner == null || mapping.ownerAccountId != owner) {
        toFence.add((
          mapping,
          OfficialSessionMappingState.retired,
          'account_switched',
        ));
        continue;
      }
      final byGeneration = localAgent.bindingForGeneration(
        mapping.authGeneration,
      );
      final current = localAgent.activeBindingFor(
        mapping.ownerAccountId,
        mapping.aiAccountId,
      );
      final valid =
          byGeneration != null &&
          byGeneration.isActive &&
          current != null &&
          current.isActive &&
          current.authGeneration == mapping.authGeneration &&
          current.aiProfileId == mapping.aiProfileId &&
          current.personaVersion == mapping.personaVersion &&
          current.bindingDigest == mapping.bindingDigest;
      if (!valid) {
        toFence.add((
          mapping,
          OfficialSessionMappingState.revoked,
          'revoked',
        ));
      }
    }
    for (final (mapping, state, reason) in toFence) {
      await _fenceAndRetire(mapping, state: state, reason: reason);
    }
  }

  bool _localMatches(LocalAgentBinding local) {
    if (_disposed || !localAgent.ready) return false;
    final current = localAgent.activeBindingFor(
      local.ownerAccountId,
      local.aiAccountId,
    );
    final byGeneration = localAgent.bindingForGeneration(
      local.authGeneration,
    );
    return current != null &&
        current.isActive &&
        byGeneration != null &&
        byGeneration.isActive &&
        current.authGeneration == local.authGeneration &&
        current.aiProfileId == local.aiProfileId &&
        current.personaVersion == local.personaVersion &&
        current.bindingDigest == local.bindingDigest;
  }

  bool _localStillActive(_Ctx ctx) => _localMatches(ctx.local);

  Future<OfficialUiSessionTarget?> _resolveTarget(
    OfficialAgentBindingInput input,
  ) async {
    if (_disposed) return null;
    final account = input.accountId;
    // R3/G7: same effective-owner fence as the synchronous target lookup.
    if (account.isEmpty || input.model.officialOwnerAccountId != account) {
      return null;
    }
    final status = input.runtimeStatus;
    final runtimeGeneration = status != null && status.account == account
        ? status.activeGeneration
        : null;
    final snapshot = localAgent.captureRequest(
      requestId: 'g3b-session:${++_requestSeq}',
    );
    if (snapshot == null) return null;
    final local = snapshot.binding;
    final profile = snapshot.profile;
    if (!local.isActive ||
        local.ownerAccountId != account ||
        local.aiAccountId != profile.aiAccountId ||
        local.aiProfileId != profile.aiProfileId ||
        local.authGeneration < 1) {
      return null;
    }
    final conversationHint = local.evidence.conversationId;
    final localOnly = input.model.officialLocalOnly;
    OfficialHistorySourceSnapshot? history;
    try {
      history = localOnly
          ? officialEmptyLocalHistorySnapshot(
              ownerAccountId: account,
              aiProfileId: profile.aiProfileId,
              aiAccountId: profile.aiAccountId,
              conversationId: conversationHint,
            )
          : await historySource.loadOfficialHistory(
              ownerAccountId: account,
              aiProfileId: profile.aiProfileId,
              aiAccountId: profile.aiAccountId,
              knownConversationId: conversationHint,
            );
    } catch (_) {
      history = null;
    }
    if (history == null || _disposed) return null;
    final selection = history.selection;
    if (selection.ownerAccountId != account ||
        selection.aiProfileId != profile.aiProfileId ||
        selection.aiAccountId != profile.aiAccountId) {
      return null;
    }
    if (conversationHint != null &&
        conversationHint.isNotEmpty &&
        conversationHint != selection.conversationId) {
      return null;
    }
    // The ledger may have moved while the history request was in flight.
    if (!_localMatches(local)) return null;
    final displayName = history.aiDisplayName.trim().isEmpty
        ? (profile.aiDisplayName.trim().isEmpty
              ? 'AI'
              : profile.aiDisplayName.trim())
        : history.aiDisplayName.trim();
    final stamp = OfficialSessionBindingStamp(
      ownerAccountId: account,
      aiProfileId: profile.aiProfileId,
      aiAccountId: profile.aiAccountId,
      conversationId: selection.conversationId,
      personaVersion: local.evidence.personaVersion,
      authGeneration: local.authGeneration,
      bindingDigest: local.bindingDigest,
    );
    final key = officialSessionLogicalKey(
      account,
      profile.aiProfileId,
      selection.conversationId,
    );
    final ctx = _Ctx(
      account: account,
      runtimeGeneration: runtimeGeneration,
      history: history,
      selection: selection,
      local: local,
      localProfile: localOnly ? profile : null,
      stamp: stamp,
      key: key,
      aiDisplayName: displayName,
    );
    // Reconcile: retry any old-generation retire that failed earlier. PR1 keeps
    // the old target in the journal's pendingRetires across rebuilds, and its
    // retire() resolves either the current journal or a pending target.
    await _drainPendingRetires(
      ownerAccountId: account,
      aiProfileId: profile.aiProfileId,
      conversationId: selection.conversationId,
      key: key,
    );
    if (_disposed) return null;
    final existing = store.mappingFor(key);
    final sourceMap = store.sourceMapFor(key);
    final boundSame = existing != null && existing.bindingStamp == stamp;

    // A live row under a different binding/auth stamp is fenced before any
    // plan so its session can never be reused under the new authorization.
    if (existing != null &&
        (existing.state == OfficialSessionMappingState.active ||
            existing.state == OfficialSessionMappingState.needsRebuild) &&
        !boundSame) {
      await _fenceAndRetire(
        existing,
        state: OfficialSessionMappingState.retired,
        reason: 'binding_changed',
      );
    }

    final OfficialSessionChangePlan plan;
    if (existing != null && existing.isActive && boundSame) {
      plan = planOfficialSessionChange(
        mappedBinding: stamp,
        mappedHistory: sourceMap == null
            ? null
            : existing.historyState(sourceMap),
        current: selection,
        currentBinding: stamp,
        appendSupported: true,
      );
    } else {
      plan = planOfficialSessionChange(
        mappedBinding: null,
        mappedHistory: null,
        current: selection,
        currentBinding: stamp,
        appendSupported: true,
      );
    }

    Future<OfficialUiSessionTarget?> drainThenReturn(
      OfficialUiSessionTarget? target,
    ) async {
      if (target != null && !_disposed) {
        // After a successful rebuild, retry any earlier target whose retire
        // failed; the fresh generation's journal now carries it as pending.
        await _drainPendingRetires(
          ownerAccountId: account,
          aiProfileId: profile.aiProfileId,
          conversationId: selection.conversationId,
          key: key,
        );
      }
      return _disposed ? null : target;
    }

    switch (plan.action) {
      case OfficialSessionChangeAction.reuse:
        if (existing == null || sourceMap == null) {
          return drainThenReturn(
            await _rebuild(ctx: ctx, existing: existing, reason: 'mapping_missing'),
          );
        }
        return drainThenReturn(await _reuse(ctx: ctx, existing: existing));
      case OfficialSessionChangeAction.append:
        if (existing == null || sourceMap == null) {
          return drainThenReturn(
            await _rebuild(ctx: ctx, existing: existing, reason: 'mapping_missing'),
          );
        }
        return drainThenReturn(
          await _append(ctx: ctx, existing: existing, sourceMap: sourceMap),
        );
      case OfficialSessionChangeAction.rebuild:
        return drainThenReturn(
          await _rebuild(
            ctx: ctx,
            existing: existing,
            reason: plan.reason.name,
          ),
        );
      case OfficialSessionChangeAction.blocked:
        if (existing != null && existing.isActive) {
          await _fenceAndRetire(
            existing,
            state: OfficialSessionMappingState.revoked,
            reason: plan.reason.name,
          );
        }
        return null;
    }
  }

  // ------------------------------------------------------------------ reuse

  Future<OfficialUiSessionTarget?> _reuse({
    required _Ctx ctx,
    required OfficialSessionMapping existing,
  }) async {
    if (ctx.localProfile != null) {
      // A restart loses the in-memory persona. Republish the verified mapping
      // before inspection so a missing binding never retires a valid session.
      final target = OfficialUiSessionTarget(
        sessionId: existing.sessionId,
        sessionGeneration: existing.sessionGeneration,
        expectedBoundary: existing.expectedBoundary,
      );
      if (!_localStillActive(ctx) ||
          !await publishBinding(_expectation(ctx, target)) ||
          !_localStillActive(ctx)) {
        return null;
      }
    }
    OfficialSessionInspection inspection;
    try {
      inspection = await driver.inspectSession(
        account: ctx.account,
        sessionId: existing.sessionId,
        authGeneration: ctx.stamp.authGeneration,
        sessionGeneration: existing.sessionGeneration,
      );
    } catch (_) {
      inspection = const OfficialSessionInspection(
        exists: false,
        persistedComplete: false,
        errorCode: OfficialSessionDriverReason.runtimeUnavailable,
      );
    }
    if (!_localStillActive(ctx)) {
      await _fenceIfActive(existing.logicalKey, reason: 'revoked');
      return null;
    }
    // A transient local read failure is not proof of a lost session.
    if (ctx.localProfile != null &&
        inspection.errorCode != null &&
        inspection.errorCode != OfficialSessionDriverReason.notFound) {
      return null;
    }
    // Fail closed on readback proof (consistent with PR1's strict inspection
    // match): missing fields are never treated as a match. A complete session
    // whose seed digest differs or whose durable boundary is shorter than the
    // mapping's proven boundary must be rebuilt, never re-attached/reused.
    final seedMatches =
        inspection.seedDigest != null &&
        inspection.seedDigest == existing.seedDigest;
    final boundaryCovers =
        inspection.boundary != null &&
        inspection.boundary! >= existing.expectedBoundary;
    if (inspection.fullyUsable && seedMatches && boundaryCovers) {
      return OfficialUiSessionTarget(
        sessionId: existing.sessionId,
        sessionGeneration: existing.sessionGeneration,
        expectedBoundary: existing.expectedBoundary,
      );
    }
    if (!inspection.exists || !inspection.persistedComplete) {
      // DSH lost the session (restart/cleanup) or its log is incomplete:
      // re-import as a new generation rather than silently recreating/trusting
      // the same ID.
      return _rebuild(ctx: ctx, existing: existing, reason: 'session_missing');
    }
    if (!seedMatches || !boundaryCovers) {
      return _rebuild(ctx: ctx, existing: existing, reason: 'session_mismatch');
    }
    // The session log is complete and matches the mapping (same seed digest,
    // boundary covers the proven boundary) but is not fully usable (e.g.
    // workspace attach lost across a DSH restart, or list/follow/first-screen
    // not ready): re-attach the SAME session ID/generation. No create and no
    // re-import.
    OfficialSessionAttachReceipt attach;
    try {
      attach = await driver.attachSession(
        account: ctx.account,
        sessionId: existing.sessionId,
        authGeneration: ctx.stamp.authGeneration,
        sessionGeneration: existing.sessionGeneration,
        workspaceId: existing.workspaceId,
      );
    } catch (_) {
      attach = const OfficialSessionAttachReceipt(
        accepted: false,
        errorCode: OfficialSessionDriverReason.runtimeUnavailable,
      );
    }
    if (!_localStillActive(ctx)) {
      await _fenceIfActive(existing.logicalKey, reason: 'revoked');
      return null;
    }
    if (!attach.fullyReady) {
      // Transient attach failure: keep the mapping, report no target; a retry
      // re-attaches the same session ID/gen. Never create a duplicate here.
      return null;
    }
    return OfficialUiSessionTarget(
      sessionId: existing.sessionId,
      sessionGeneration: existing.sessionGeneration,
      expectedBoundary: existing.expectedBoundary,
    );
  }

  // ----------------------------------------------------------------- append

  Future<OfficialUiSessionTarget?> _append({
    required _Ctx ctx,
    required OfficialSessionMapping existing,
    required OfficialSessionSourceMap sourceMap,
  }) async {
    final prevTurns = sourceMap.sources.length ~/ 2;
    if (prevTurns >= ctx.selection.turnCount) {
      // Defensive: the plan only appends when new complete turns exist.
      return _rebuild(ctx: ctx, existing: existing, reason: 'append_invalid');
    }
    final addedTurns = ctx.selection.turns.sublist(prevTurns);
    final core = _coreBinding(ctx, existing.sessionId);
    final OfficialHistorySeed appendSeed;
    try {
      appendSeed = buildOfficialHistorySeed(
        metadata: OfficialHistorySeedMetadata(
          ownerAccountId: ctx.stamp.ownerAccountId,
          aiProfileId: ctx.stamp.aiProfileId,
          aiAccountId: ctx.stamp.aiAccountId,
          aiDisplayName: ctx.aiDisplayName,
          conversationId: ctx.stamp.conversationId,
          workspaceId: existing.workspaceId,
          personaVersion: ctx.stamp.personaVersion,
          authGeneration: ctx.stamp.authGeneration,
          sessionGeneration: existing.sessionGeneration,
          importBatchId: existing.importBatchId,
          sourceCutoffSeq: ctx.selection.sourceCutoffSeq,
          sourceRevision: ctx.selection.sourceRevision,
          bindingDigest: core.bindingDigest,
        ),
        turns: addedTurns,
      );
    } on FormatException {
      return _rebuild(ctx: ctx, existing: existing, reason: 'append_invalid');
    }
    final int offset = existing.expectedBoundary;
    final appendedEvents = <OfficialSeedEvent>[
      for (final event in appendSeed.events)
        _shiftEvent(event, seqOffset: offset, turnOffset: prevTurns),
    ];
    OfficialSessionAppendReceipt receipt;
    try {
      receipt = await driver.appendSeededEvents(
        account: ctx.stamp.ownerAccountId,
        sessionId: existing.sessionId,
        authGeneration: ctx.stamp.authGeneration,
        sessionGeneration: existing.sessionGeneration,
        expectedBoundary: offset,
        events: appendedEvents,
      );
    } catch (_) {
      receipt = const OfficialSessionAppendReceipt(
        accepted: false,
        supported: false,
        errorCode: OfficialSessionDriverReason.runtimeUnavailable,
      );
    }
    if (!receipt.accepted || !receipt.supported) {
      final code = receipt.errorCode;
      if (code == OfficialSessionDriverReason.revoked ||
          code == OfficialSessionDriverReason.staleGeneration) {
        await _fenceIfActive(ctx.key, reason: 'revoked');
        return null;
      }
      if (code == OfficialSessionDriverReason.engineNotRunning ||
          code == OfficialSessionDriverReason.accountMismatch) {
        return null;
      }
      // Unsupported or rejected for any other reason: never pretend the old
      // session was appended — rebuild a new generation instead.
      return _rebuild(ctx: ctx, existing: existing, reason: 'append_rejected');
    }
    final expectedBoundary = offset + appendedEvents.length;
    final reported = receipt.boundary;
    if (reported != null && reported != expectedBoundary) {
      return _rebuild(ctx: ctx, existing: existing, reason: 'append_boundary_mismatch');
    }
    final fullRecords = officialSessionSourceRecords(ctx.selection);
    final addedRecords = _withEventOffsets(
      fullRecords.sublist(sourceMap.sources.length),
      appendedEvents,
    );
    final now = _nowMs();
    final nextMapping = existing.copyWith(
      expectedBoundary: expectedBoundary,
      sourceCutoffSeq: ctx.selection.sourceCutoffSeq,
      sourceRevision: ctx.selection.sourceRevision,
      firstVisibleSeq: ctx.selection.firstVisibleSeq,
      seedDigest: receipt.seedDigest ?? existing.seedDigest,
      updatedAtMs: now,
    );
    final nextSourceMap = OfficialSessionSourceMap(
      ownerAccountId: existing.ownerAccountId,
      aiProfileId: existing.aiProfileId,
      conversationId: existing.conversationId,
      sources: List<OfficialSessionSourceRecord>.unmodifiable(
        <OfficialSessionSourceRecord>[...sourceMap.sources, ...addedRecords],
      ),
      updatedAtMs: now,
    );
    try {
      await store.commitCheckpoint(
        mapping: nextMapping,
        sourceMap: nextSourceMap,
        expectedCurrentGeneration: existing.sessionGeneration,
      );
    } catch (_) {
      // The DSH log was appended but the mapping checkpoint failed: fence the
      // mapping so the next attempt rebuilds instead of appending twice.
      await _fenceAndRetire(
        existing,
        state: OfficialSessionMappingState.needsRebuild,
        reason: 'append_commit_failed',
      );
      return null;
    }
    if (!_localStillActive(ctx)) {
      await _fenceIfActive(ctx.key, reason: 'revoked');
      return null;
    }
    notifyListeners();
    return OfficialUiSessionTarget(
      sessionId: existing.sessionId,
      sessionGeneration: existing.sessionGeneration,
      expectedBoundary: expectedBoundary,
    );
  }

  // ---------------------------------------------------------------- rebuild

  Future<OfficialUiSessionTarget?> _rebuild({
    required _Ctx ctx,
    OfficialSessionMapping? existing,
    required String reason,
  }) async {
    final key = ctx.key;
    final prior = store.mappingFor(key) ?? existing;
    if (prior != null &&
        (prior.state == OfficialSessionMappingState.active ||
            prior.state == OfficialSessionMappingState.needsRebuild)) {
      await _fenceAndRetire(
        prior,
        state: OfficialSessionMappingState.needsRebuild,
        reason: reason,
      );
    }
    var generation = store.latestGenerationFor(key) + 1;
    if (generation < 1) generation = 1;
    // Recover an interrupted prepare for the same mapping instead of creating
    // a second session: adopt a journal that belongs to the candidate
    // generation and is still resumable (preparing/persisted/attached).
    String? adoptedSessionId;
    OfficialSessionImportJournal? journal;
    try {
      journal = await preparer.journalStore.read(key);
    } catch (_) {
      journal = null;
    }
    if (journal != null) {
      if (journal.sessionGeneration >= generation) {
        final sameBinding =
            journal.authGeneration == ctx.stamp.authGeneration;
        final resumable =
            journal.stage == OfficialSessionImportStage.preparing ||
            journal.stage == OfficialSessionImportStage.persisted ||
            journal.stage == OfficialSessionImportStage.attached;
        if (sameBinding && resumable && journal.sessionGeneration == generation) {
          adoptedSessionId = journal.sessionId;
        } else {
          generation = journal.sessionGeneration + 1;
        }
      }
    }

    for (var attempt = 0; attempt < 2; attempt++) {
      final sessionId = adoptedSessionId ?? _newSessionId();
      final core = _coreBinding(ctx, sessionId);
      // Provisional binding (boundary 0) is published BEFORE PR1 creates the
      // session; the final boundary is republished by the entry once the
      // verified receipt is known.
      final provisional = _expectation(
        ctx,
        OfficialUiSessionTarget(
          sessionId: sessionId,
          sessionGeneration: generation,
          expectedBoundary: 0,
        ),
      );
      bool published;
      try {
        published = await publishBinding(provisional);
      } catch (_) {
        published = false;
      }
      if (!published) return null;
      final pending = _PendingPublish(
        key: key,
        stamp: ctx.stamp,
        selection: ctx.selection,
        aiDisplayName: ctx.aiDisplayName,
        workspaceId: prior?.workspaceId,
        expectedCurrentGeneration: prior?.sessionGeneration,
        createdAtMs: prior?.createdAtMs ?? _nowMs(),
        plannedSessionId: sessionId,
        plannedGeneration: generation,
      );
      _pendingPublish = pending;
      try {
        final receipt = await preparer.prepare(
          binding: core,
          sessionId: sessionId,
          sessionGeneration: generation,
          snapshot: ctx.history,
          importBatchId: adoptedSessionId == null ? null : journal?.importBatchId,
          workspaceId: prior?.workspaceId,
        );
        _pendingPublish = null;
        await _ensureCommitted(ctx, pending, receipt);
        if (!_localStillActive(ctx)) {
          await _fenceIfActive(key, reason: 'revoked');
          return null;
        }
        return OfficialUiSessionTarget(
          sessionId: receipt.sessionId,
          sessionGeneration: receipt.generation,
          expectedBoundary: receipt.expectedBoundary,
        );
      } on OfficialSessionPrepareException catch (error) {
        _pendingPublish = null;
        if (attempt == 0 &&
            (error.code == OfficialSessionPrepareReason.conflict ||
                error.code == OfficialSessionPrepareReason.staleGeneration ||
                error.code == OfficialSessionPrepareReason.sessionConflict)) {
          generation += 1;
          adoptedSessionId = null;
          continue;
        }
        return null;
      } catch (_) {
        _pendingPublish = null;
        return null;
      }
    }
    return null;
  }

  /// Commits the mapping from a pending context when the PR1 `onPublished`
  /// hook was not invoked (e.g. a caller built the preparer without it).
  Future<void> _ensureCommitted(
    _Ctx ctx,
    _PendingPublish pending,
    SessionReceipt receipt,
  ) async {
    final current = store.mappingFor(pending.key);
    if (current != null &&
        current.isActive &&
        current.sessionId == receipt.sessionId &&
        current.sessionGeneration == receipt.generation) {
      return;
    }
    OfficialSessionImportJournal? journal;
    try {
      journal = await preparer.journalStore.read(pending.key);
    } catch (_) {
      journal = null;
    }
    if (journal == null || journal.seedDigest.isEmpty) return;
    await _commitPublished(
      pending,
      receipt,
      seedDigest: journal.seedDigest,
      journal: journal,
      seedEvents: null,
    );
  }

  Future<void> _commitPublished(
    _PendingPublish pending,
    SessionReceipt receipt, {
    required String seedDigest,
    required OfficialSessionImportJournal journal,
    required List<OfficialSeedEvent>? seedEvents,
  }) async {
    final now = _nowMs();
    final base = officialSessionSourceRecords(pending.selection);
    final records = seedEvents == null
        ? base
        : _withEventOffsets(base, seedEvents);
    final sourceMap = OfficialSessionSourceMap(
      ownerAccountId: pending.stamp.ownerAccountId,
      aiProfileId: pending.stamp.aiProfileId,
      conversationId: pending.stamp.conversationId,
      sources: records,
      updatedAtMs: now,
    );
    final mapping = OfficialSessionMapping(
      ownerAccountId: pending.stamp.ownerAccountId,
      aiProfileId: pending.stamp.aiProfileId,
      aiAccountId: pending.stamp.aiAccountId,
      aiDisplayName: pending.aiDisplayName,
      conversationId: pending.stamp.conversationId,
      workspaceId: journal.workspaceId ?? pending.workspaceId,
      sessionId: receipt.sessionId,
      sessionGeneration: receipt.generation,
      authGeneration: pending.stamp.authGeneration,
      personaVersion: pending.stamp.personaVersion,
      bindingDigest: pending.stamp.bindingDigest,
      expectedBoundary: receipt.expectedBoundary,
      sourceCutoffSeq: pending.selection.sourceCutoffSeq,
      sourceRevision: pending.selection.sourceRevision,
      firstVisibleSeq: pending.selection.firstVisibleSeq,
      seedDigest: seedDigest,
      importBatchId: journal.importBatchId,
      state: OfficialSessionMappingState.active,
      createdAtMs: pending.createdAtMs,
      updatedAtMs: now,
    );
    await store.commitCheckpoint(
      mapping: mapping,
      sourceMap: sourceMap,
      expectedCurrentGeneration: pending.expectedCurrentGeneration,
    );
    notifyListeners();
  }

  // ---------------------------------------------------------------- fences

  /// Retries retirement of every fenced generation of one mapping key. The
  /// mapping store keeps retired tombstones; PR1's journal keeps the driver
  /// targets in pendingRetires, so asking `retire` with the old auth/session
  /// generation drains the old session even after a newer generation's journal
  /// replaced the current one. Failures stay pending for the next reconcile;
  /// already-drained tombstones are a no-op (`staleGeneration` caught).
  Future<void> _drainPendingRetires({
    required String ownerAccountId,
    required String aiProfileId,
    required String conversationId,
    required String key,
  }) async {
    if (_disposed) return;
    final List<OfficialSessionRetiredRecord> tombstones;
    try {
      tombstones = List<OfficialSessionRetiredRecord>.of(store.retiredFor(key));
    } catch (_) {
      return;
    }
    for (final record in tombstones) {
      if (_disposed) return;
      try {
        await preparer.retire(
          ownerAccountId: ownerAccountId,
          aiProfileId: aiProfileId,
          conversationId: conversationId,
          authGeneration: record.authGeneration,
          sessionGeneration: record.sessionGeneration,
          reason: 'retired_drain',
        );
      } catch (_) {
        // No matching journal/pending target or a transient driver failure:
        // the local fence stands and a later reconcile retries.
      }
    }
  }

  Future<void> _fenceAndRetire(
    OfficialSessionMapping prior, {
    required OfficialSessionMappingState state,
    required String reason,
  }) async {
    final bool wasLive =
        prior.state == OfficialSessionMappingState.active ||
        prior.state == OfficialSessionMappingState.needsRebuild;
    try {
      await store.fence(
        logicalKey: prior.logicalKey,
        state: state,
        reason: reason,
        nowMs: _nowMs(),
      );
    } catch (_) {
      // The in-memory fence is already applied by the store; a persistence
      // failure is re-checked on the next startup against the ledger/source.
    }
    if (_disposed) return;
    notifyListeners();
    if (!wasLive) return;
    // Best effort: PR1 retires the journal/driver session for the old
    // generation. Failures keep the local fence; reauthorization never
    // resurrects the old generation.
    try {
      await preparer.retire(
        ownerAccountId: prior.ownerAccountId,
        aiProfileId: prior.aiProfileId,
        conversationId: prior.conversationId,
        authGeneration: prior.authGeneration,
        sessionGeneration: prior.sessionGeneration,
        reason: reason,
      );
    } catch (_) {
      // Retry happens on the next binding change; the local fence stands.
    }
  }

  Future<void> _fenceIfActive(String key, {required String reason}) async {
    final mapping = store.mappingFor(key);
    if (mapping == null || !mapping.isActive) return;
    await _fenceAndRetire(
      mapping,
      state: OfficialSessionMappingState.revoked,
      reason: reason,
    );
  }

  // ----------------------------------------------------------------- helpers

  /// Canonical core binding for the PR1 seed/prepare (includes sessionId and
  /// runtimeGeneration; state/timestamps are outside its digest).
  AgentPresetBinding _coreBinding(_Ctx ctx, String sessionId) {
    final local = ctx.local;
    return AgentPresetBinding.create(
      presetId: _presetId,
      sessionId: sessionId,
      runtimeGeneration: ctx.runtimeGeneration ?? 0,
      ownerAccountId: ctx.stamp.ownerAccountId,
      aiProfileId: ctx.stamp.aiProfileId,
      aiAccountId: ctx.stamp.aiAccountId,
      aiDisplayName: ctx.aiDisplayName,
      conversationId: ctx.stamp.conversationId,
      personaVersion: local.evidence.personaVersion,
      personaDigest: local.evidence.personaDigest,
      modelScope: agentModelScopeForLocal(ctx.localProfile?.modelScope),
      authGeneration: local.authGeneration,
      state: AgentPresetState.active,
      createdAtMs: local.createdAtMs ?? _nowMs(),
      updatedAtMs: _nowMs(),
    );
  }

  OfficialUiExpectation _expectation(
    _Ctx ctx,
    OfficialUiSessionTarget target,
  ) => OfficialUiExpectation(
    accountId: ctx.stamp.ownerAccountId,
    aiId: ctx.stamp.aiProfileId,
    aiName: ctx.aiDisplayName,
    authGeneration: ctx.stamp.authGeneration,
    personaVersion: ctx.stamp.personaVersion,
    bindingDigest: ctx.stamp.bindingDigest,
    runtimeGeneration: ctx.runtimeGeneration,
    sessionId: target.sessionId,
    sessionGeneration: target.sessionGeneration,
    expectedBoundary: target.expectedBoundary,
    expectedPresetId: _presetId,
  );

  /// Attaches DSH event offsets (first/last event seq per source ID) to
  /// [records], using [events] whose `seq` values are already absolute.
  List<OfficialSessionSourceRecord> _withEventOffsets(
    List<OfficialSessionSourceRecord> records,
    List<OfficialSeedEvent> events,
  ) {
    final spans = <String, (int, int)>{};
    for (final event in events) {
      final sourceId = event.sourceId;
      if (sourceId == null || sourceId.isEmpty) continue;
      final existing = spans[sourceId];
      if (existing == null) {
        spans[sourceId] = (event.seq, event.seq);
      } else if (event.seq < existing.$1) {
        spans[sourceId] = (event.seq, existing.$2);
      } else if (event.seq > existing.$2) {
        spans[sourceId] = (existing.$1, event.seq);
      }
    }
    return <OfficialSessionSourceRecord>[
      for (final record in records)
        if (spans[record.messageId] == null)
          record
        else
          OfficialSessionSourceRecord(
            messageId: record.messageId,
            seq: record.seq,
            revision: record.revision,
            role: record.role,
            digest: record.digest,
            eventStart: spans[record.messageId]!.$1,
            eventEnd: spans[record.messageId]!.$2,
          ),
    ];
  }

  OfficialSeedEvent _shiftEvent(
    OfficialSeedEvent event, {
    required int seqOffset,
    required int turnOffset,
  }) => OfficialSeedEvent(
    seq: event.seq + seqOffset,
    type: event.type,
    turn: event.turn == null ? null : event.turn! + turnOffset,
    step: event.step,
    role: event.role,
    content: event.content,
    sourceId: event.sourceId,
    atUtcMs: event.atUtcMs,
    senderId: event.senderId,
    senderName: event.senderName,
    artifacts: event.artifacts,
    op: event.op,
    artifact: event.artifact,
    toolCallId: event.toolCallId,
    toolName: event.toolName,
    toolArguments: event.toolArguments,
  );
}
