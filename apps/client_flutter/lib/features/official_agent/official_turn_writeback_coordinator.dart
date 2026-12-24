// ignore_for_file: prefer_initializing_formals

/// R3/G4b bound-private-chat write-back and delivery idempotency coordinator.
///
/// Responsibilities (see `G4B-SPEC.md` §4.1):
///
///  * turn the B1 `commitTurn(source, result)` callback of a real committed
///    DSH turn into durable host write-back operations using the pure core
///    contract (`official_writeback.dart`);
///  * gate every bound write-back on the G3a ledger binding, the G3b mapping
///    and the exact `(sessionId, sessionGeneration)` — a `conversationId`
///    alone never authorizes a write; standalone sessions default to zero
///    write-back;
///  * persist the outbox BEFORE any network call, submit through an injected
///    [OfficialTurnTransport], adopt receipts/versions/ack, and reconcile
///    (ACK lost / timeout / reconnect) by reading receipts back before retrying
///    the SAME stable operation keys with the core retry rule;
///  * after a bound turn committed, update the G3b mapping/source-map in ONE
///    checkpoint so the next `prepareSession`/`resolveTarget` reuses the same
///    session instead of re-importing the just-written-back turn;
///  * require an explicit, owner-decided, single-use preview approval for
///    `privateShare`/`group`/`external` deliveries; without a real share
///    executor group/external fail with `unsupported_capability`.
///
/// The coordinator never calls a model or a tool and never logs turn content.
/// The public repository has no private DSH runtime: the default
/// [UnavailableOfficialTurnDriver] / [UnavailableOfficialTurnTransport] fail
/// honestly. [OfficialTurnWritebackCoordinator.prepareSession] is not its job:
/// the G3b `OfficialSessionPreparer` owns preparation and only delegates
/// `commitTurn` here (the interface method stays explicitly unsupported).
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:jingyu_core/jingyu_core.dart'
    show
        FailureCode,
        R3Error,
        R3Json,
        SessionReceipt,
        TurnExchange,
        TurnReceipt,
        TurnSource;
import 'package:jingyu_core/official_session.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart' show Routes;

import '../../net/host_connection.dart';
import 'official_local_provider.dart';
import 'official_runtime_mode.dart';
import 'official_session_mapping.dart';
import 'official_turn_driver.dart';
import 'official_turn_writeback_store.dart';

/// Stable machine codes thrown as [R3Error.code] by the coordinator. Remote
/// codes from the injected transport are preserved where they are meaningful.
abstract final class OfficialTurnWritebackReason {
  static const String conflict = 'conflict';
  static const String artifactVersionConflict = 'artifact_version_conflict';
  static const String staleGeneration = 'stale_generation';
  static const String revoked = 'revoked';
  static const String notBound = 'not_bound';
  static const String invalidResult = 'invalid_result';
  static const String invalidTarget = 'invalid_target';
  static const String approvalInvalid = 'approval_invalid';
  static const String approvalDenied = 'approval_denied';
  static const String approvalForbidden = 'approval_forbidden';
  static const String unsupportedCapability = 'unsupported_capability';
  static const String runtimeUnavailable = 'runtime_unavailable';
  static const String retryBackoff = 'retry_backoff';
  static const String retryExhausted = 'retry_exhausted';
  static const String reconcileRequired = 'reconcile_required';
  static const String incompleteReceipt = 'incomplete_receipt';

  /// R3/G7: a host write-back/share operation was requested in local-only
  /// mode. Nothing is sent and nothing is written; the local turn itself stays
  /// local (bound `commitTurn` returns an empty receipt, shares are refused).
  static const String localOnly = 'local_only';

  /// Never committed: the caller may retry the same operation keys later.
  static const String transient = 'transient';

  /// The request may have been applied; read the receipts back first.
  static const String unknown = 'unknown';
}

/// Routes of the G4b host write-back contract (`G4B-SPEC.md` §3.1), taken from
/// the shared protocol so host and client cannot drift.
abstract final class OfficialTurnWritebackRoutes {
  static const String ownerDirectTurns = Routes.ownerDirectTurns;
  static const String ownerDirectTurnReceipt = Routes.ownerDirectTurnReceipt;
}

/// A transport failure with an explicit delivery classification.
///
/// `transient`: provably not committed; retry the same keys after backoff.
/// `unknown`: ambiguous/timeout/ACK lost; read receipts back before retrying.
/// `permanent`/`stale`/`revoked`: stop automatic retries.
final class OfficialTurnTransportException implements Exception {
  const OfficialTurnTransportException(this.code, this.kind);

  final String code;
  final OfficialWritebackFailureKind kind;

  @override
  String toString() => 'OfficialTurnTransportException($code, ${kind.wire})';
}

/// Host transport boundary for the G4b write-back routes.
abstract interface class OfficialTurnTransport {
  /// Submits one whole turn. The host deduplicates by the stable operation
  /// keys; retries MUST reuse the same [OfficialWritebackRequest] keys.
  Future<OfficialWritebackTurnReceipt> submitTurn(
    OfficialWritebackRequest request,
  );

  /// Reads all already-committed receipts of one stable turn key. Unknown
  /// turn -> an empty receipt list (never a fabricated receipt).
  Future<OfficialWritebackTurnReceipt> readTurnReceipts(
    String aiProfileId,
    String turnKey,
  );

  /// Reads one receipt by stable operation key; unknown key -> null.
  Future<OfficialWritebackReceipt?> readOperationReceipt(
    String aiProfileId,
    String operationKey,
  );
}

/// Default transport with no host connection: honest `runtime_unavailable`.
final class UnavailableOfficialTurnTransport implements OfficialTurnTransport {
  const UnavailableOfficialTurnTransport();

  static const OfficialTurnTransportException _failure =
      OfficialTurnTransportException(
        OfficialTurnWritebackReason.runtimeUnavailable,
        OfficialWritebackFailureKind.transient,
      );

  @override
  Future<OfficialWritebackTurnReceipt> submitTurn(
    OfficialWritebackRequest request,
  ) async => throw _failure;

  @override
  Future<OfficialWritebackTurnReceipt> readTurnReceipts(
    String aiProfileId,
    String turnKey,
  ) async => throw _failure;

  @override
  Future<OfficialWritebackReceipt?> readOperationReceipt(
    String aiProfileId,
    String operationKey,
  ) async => throw _failure;
}

/// Host HTTP transport over the authenticated [HostConnection].
///
/// Request body = `OfficialWritebackRequest.toWireJson()`; response body =
/// `OfficialWritebackTurnReceipt.toJson()`; the single-receipt route returns
/// `OfficialWritebackReceipt.toJson()`. It never logs bodies or text.
final class HostOfficialTurnTransport implements OfficialTurnTransport {
  /// [connectionProvider] is resolved per request so a reconnect uses the new
  /// authenticated connection; a null connection fails with an honest
  /// `runtime_unavailable` (transient) instead of throwing a null error.
  HostOfficialTurnTransport({
    HostConnection? connection,
    HostConnection? Function()? connectionProvider,
  }) : _connection = connectionProvider ?? (() => connection);

  final HostConnection? Function() _connection;

  HostConnection _requireConnection() {
    final connection = _connection();
    if (connection == null) {
      throw const OfficialTurnTransportException(
        OfficialTurnWritebackReason.runtimeUnavailable,
        OfficialWritebackFailureKind.transient,
      );
    }
    return connection;
  }

  String _turnsRoute(String aiProfileId) =>
      OfficialTurnWritebackRoutes.ownerDirectTurns.replaceAll(
        '{aiId}',
        Uri.encodeComponent(aiProfileId),
      );

  String _receiptRoute(String aiProfileId, String operationKey) =>
      OfficialTurnWritebackRoutes.ownerDirectTurnReceipt
          .replaceAll('{aiId}', Uri.encodeComponent(aiProfileId))
          .replaceAll('{operationKey}', Uri.encodeComponent(operationKey));

  static OfficialTurnTransportException _classify(FailureCode code) {
    switch (code) {
      case FailureCode.invalidArgument:
        return const OfficialTurnTransportException(
          'invalid_request',
          OfficialWritebackFailureKind.permanent,
        );
      case FailureCode.unauthenticated:
      case FailureCode.forbidden:
      case FailureCode.notFound:
        return const OfficialTurnTransportException(
          OfficialTurnWritebackReason.revoked,
          OfficialWritebackFailureKind.revoked,
        );
      case FailureCode.conflict:
        return const OfficialTurnTransportException(
          OfficialTurnWritebackReason.conflict,
          OfficialWritebackFailureKind.permanent,
        );
      case FailureCode.rateLimited:
      case FailureCode.unavailable:
      case FailureCode.internal:
      case FailureCode.budgetExhausted:
      case FailureCode.modelUnavailable:
        return const OfficialTurnTransportException(
          'unavailable',
          OfficialWritebackFailureKind.transient,
        );
    }
  }

  @override
  Future<OfficialWritebackTurnReceipt> submitTurn(
    OfficialWritebackRequest request,
  ) async {
    try {
      final body = await _requireConnection().request(
        'POST',
        _turnsRoute(request.aiProfileId),
        body: request.toWireJson(),
      );
      return OfficialWritebackTurnReceipt.fromJson(body);
    } on OfficialTurnTransportException {
      rethrow;
    } on HostRequestException catch (error) {
      throw _classify(error.failure.code);
    } on TimeoutException {
      throw const OfficialTurnTransportException(
        'timeout',
        OfficialWritebackFailureKind.unknown,
      );
    } on FormatException {
      // The host answered something we cannot validate after the write may
      // have been applied: reconcile before retrying.
      throw const OfficialTurnTransportException(
        'invalid_response',
        OfficialWritebackFailureKind.unknown,
      );
    } catch (_) {
      // Socket/connection failure after the request was handed to the client:
      // the outcome is ambiguous, so reconcile first.
      throw const OfficialTurnTransportException(
        'network_unavailable',
        OfficialWritebackFailureKind.unknown,
      );
    }
  }

  @override
  Future<OfficialWritebackTurnReceipt> readTurnReceipts(
    String aiProfileId,
    String turnKey,
  ) async {
    final OfficialWritebackTurnReceipt receipt;
    try {
      final body = await _requireConnection().request(
        'GET',
        _turnsRoute(aiProfileId),
        query: <String, String>{'turnKey': turnKey},
      );
      receipt = OfficialWritebackTurnReceipt.fromJson(body);
    } on OfficialTurnTransportException {
      rethrow;
    } on HostRequestException catch (error) {
      if (error.failure.code == FailureCode.notFound) {
        return OfficialWritebackTurnReceipt(
          turnKey: turnKey,
          conversationId: '',
          receipts: const <OfficialWritebackReceipt>[],
        );
      }
      throw _classify(error.failure.code);
    } on TimeoutException {
      throw const OfficialTurnTransportException(
        'timeout',
        OfficialWritebackFailureKind.unknown,
      );
    } on FormatException {
      throw const OfficialTurnTransportException(
        'invalid_response',
        OfficialWritebackFailureKind.unknown,
      );
    } catch (_) {
      throw const OfficialTurnTransportException(
        'network_unavailable',
        OfficialWritebackFailureKind.unknown,
      );
    }
    if (receipt.receipts.isEmpty) {
      return OfficialWritebackTurnReceipt(
        turnKey: turnKey,
        conversationId: receipt.conversationId,
        receipts: const <OfficialWritebackReceipt>[],
      );
    }
    if (receipt.turnKey != turnKey) {
      throw const OfficialTurnTransportException(
        'invalid_response',
        OfficialWritebackFailureKind.unknown,
      );
    }
    return receipt;
  }

  @override
  Future<OfficialWritebackReceipt?> readOperationReceipt(
    String aiProfileId,
    String operationKey,
  ) async {
    try {
      final body = await _requireConnection().request(
        'GET',
        _receiptRoute(aiProfileId, operationKey),
      );
      // The host wraps the single receipt: `{"receipt": {...}}`.
      final raw = body['receipt'];
      if (raw is! Map) {
        throw const OfficialTurnTransportException(
          'invalid_response',
          OfficialWritebackFailureKind.unknown,
        );
      }
      return OfficialWritebackReceipt.fromJson(raw);
    } on OfficialTurnTransportException {
      rethrow;
    } on HostRequestException catch (error) {
      if (error.failure.code == FailureCode.notFound) return null;
      throw _classify(error.failure.code);
    } on TimeoutException {
      throw const OfficialTurnTransportException(
        'timeout',
        OfficialWritebackFailureKind.unknown,
      );
    } on FormatException {
      throw const OfficialTurnTransportException(
        'invalid_response',
        OfficialWritebackFailureKind.unknown,
      );
    } catch (_) {
      throw const OfficialTurnTransportException(
        'network_unavailable',
        OfficialWritebackFailureKind.unknown,
      );
    }
  }
}

/// Optional executor for a share that cannot use the owner's bound private
/// chat host route (groups / external destinations). The default is absent:
/// those shares then fail honestly with `unsupported_capability`. An injected
/// executor must be idempotent by the business keys of [request] (the same
/// stable operation keys are replayed on retry) and its receipts must echo the
/// request's `conversationId`, operation keys, parts, stable source ids and
/// digests (the ledger adopts them by exactly those fields).
abstract interface class OfficialSharedTurnExecutor {
  Future<OfficialWritebackTurnReceipt> deliver({
    required OfficialWritebackRequest request,
    required OfficialPreviewApproval approval,
  });
}

final class _ShareIdentity {
  const _ShareIdentity({
    required this.ownerAccountId,
    required this.aiProfileId,
    required this.aiAccountId,
    required this.conversationId,
    required this.authGeneration,
    required this.bound,
  });

  final String ownerAccountId;
  final String aiProfileId;
  final String aiAccountId;
  final String conversationId;
  final int authGeneration;
  final bool bound;
}

final class _ResolvedTurn {
  const _ResolvedTurn(this.turn, this.driven);
  final OfficialWritebackTurn turn;
  final OfficialCommittedTurn? driven;
}

final class _ApplyOutcome {
  const _ApplyOutcome({
    required this.ledger,
    required this.complete,
    this.conflict = false,
  });

  final OfficialTurnWritebackLedger ledger;
  final bool complete;
  final bool conflict;
}

final class _ReadbackOutcome {
  const _ReadbackOutcome({
    required this.ledger,
    required this.allCommitted,
    this.conflict = false,
  });

  final OfficialTurnWritebackLedger ledger;
  final bool allCommitted;
  final bool conflict;
}

/// Client-side coordinator for bound-session write-back, idempotent delivery,
/// preview-approved shares and G3b mapping catch-up.
final class OfficialTurnWritebackCoordinator implements TurnExchange {
  OfficialTurnWritebackCoordinator({
    required this.localAgent,
    required this.turnDriver,
    required this.transport,
    OfficialTurnWritebackStore? store,
    Future<OfficialTurnWritebackStore> Function()? storeLoader,
    required this.mappingStoreLoader,
    int Function()? nowMs,
    this.shareExecutor,
    this.sharePreviewTtlMs = officialWritebackPreviewTtlMs,
    bool Function()? isLocalOnly,
  }) : _nowMs = nowMs ?? _systemNowMs,
       _isLocalOnly = isLocalOnly {
    if (sharePreviewTtlMs < 1 || sharePreviewTtlMs > officialWritebackPreviewTtlMs) {
      throw ArgumentError.value(
        sharePreviewTtlMs,
        'sharePreviewTtlMs',
        'must be within 1..$officialWritebackPreviewTtlMs',
      );
    }
    if (store != null) {
      _store = store;
      _storeReady = Future<OfficialTurnWritebackStore>.value(store);
    } else if (storeLoader != null) {
      _storeReady = storeLoader().then((OfficialTurnWritebackStore value) {
        _store = value;
        return value;
      });
    } else {
      throw ArgumentError('store or storeLoader is required');
    }
  }

  /// G3a local material service: the binding/auth-generation gate.
  final OfficialLocalAgentService localAgent;

  /// Private committed-turn driver (default honest unavailable).
  final OfficialTurnDriver turnDriver;

  /// Host write-back transport (default honest unavailable).
  final OfficialTurnTransport transport;

  /// Optional executor for group/external shares; absent -> unsupported.
  final OfficialSharedTurnExecutor? shareExecutor;

  /// Preview TTL used by [previewSharedTurn] / the owner-decision helper.
  final int sharePreviewTtlMs;

  /// Shared G3b mapping-store loader (same store instance as the session
  /// coordinator, so a write-back checkpoint is visible to the next prepare).
  final Future<OfficialSessionMappingStore> Function() mappingStoreLoader;

  final int Function() _nowMs;

  /// R3/G7 local-only guard. Null/false keeps the host-bound behaviour. In
  /// local-only mode `commitTurn` returns an empty receipt without touching the
  /// mapping store, ledger, turn driver or transport; `retryPending` does not
  /// submit anything; explicit shares are refused with `local_only`.
  final bool Function()? _isLocalOnly;

  late final Future<OfficialTurnWritebackStore> _storeReady;
  OfficialTurnWritebackStore? _store;
  bool _disposed = false;
  Future<void> _serialTail = Future<void>.value();

  static int _systemNowMs() => DateTime.now().toUtc().millisecondsSinceEpoch;

  /// Loaded ledger store, or null while the lazy load is still in flight.
  OfficialTurnWritebackStore? get store => _store;

  void dispose() {
    _disposed = true;
  }

  // ------------------------------------------------------------------- B1 API

  /// Preparation is owned by the G3b `OfficialSessionPreparer`; this coordinator
  /// only owns `commitTurn`. Never fake a session receipt here.
  @override
  Future<SessionReceipt> prepareSession(
    String binding,
    int cutoff,
    int revision,
  ) async => throw const R3Error(OfficialTurnWritebackReason.unsupportedCapability);

  /// B1 `TurnExchange.commitTurn`: writes back one real committed DSH turn into
  /// the bound private chat. Returns the B1 receipt (`messages` keyed by stable
  /// source id, `artifacts` keyed by artifact id), or an empty receipt for a
  /// standalone/unknown session (default zero write-back). Failures are stable
  /// [R3Error] codes; no fake success.
  @override
  Future<TurnReceipt> commitTurn(TurnSource source, R3Json result) =>
      _enqueue(() async {
        if (_disposed) {
          throw const R3Error(OfficialTurnWritebackReason.runtimeUnavailable);
        }
        if (officialIsLocalOnly(_isLocalOnly)) {
          // Zero write-back: no mapping-store read, no driver/transport call,
          // no ledger write, no host message/artifact/task/receipt. The local
          // turn's stable operation keys are untouched (nothing is planned or
          // persisted here); a later host-bound turn computes the same keys.
          return const TurnReceipt(
            messages: <String, String>{},
            artifacts: <String, String>{},
          );
        }
        return _commitBoundInternal(source, result);
      });

  /// Retries every due pending/unknown outbox entry after the core backoff rule
  /// and reconciles ACK-lost turns by reading their receipts back first. Old
  /// generation/revoked pending entries are dropped without being submitted.
  /// Returns the number of turns completed or dropped as stale/revoked.
  Future<int> retryPending() => _enqueue(() async {
    if (_disposed) {
      throw const R3Error(OfficialTurnWritebackReason.runtimeUnavailable);
    }
    if (officialIsLocalOnly(_isLocalOnly)) {
      // Local-only never uploads/replays a host outbox: no submission, no
      // ledger mutation. Existing pending entries stay exactly as they are.
      return 0;
    }
    final mapStore = await mappingStoreLoader();
    final ledgerStore = await _storeReady;
    var resolved = 0;
    for (final seed in List<OfficialTurnWritebackLedger>.of(
      ledgerStore.ledgers,
    )) {
      var current = seed;
      // Crash recovery: finish mapping checkpoints whose receipts are durable.
      current = await _applyMappingUpdates(
        mapStore: mapStore,
        ledgerStore: ledgerStore,
        ledger: current,
        now: _nowMs(),
      );
      current = await _attemptPendingAcks(
        ledgerStore: ledgerStore,
        ledger: current,
        now: _nowMs(),
      );
      final groups = <String, List<String>>{};
      for (final entry in current.outbox.values) {
        groups.putIfAbsent(entry.turnKey, () => <String>[]).add(entry.operationKey);
      }
      for (final groupKeys in groups.values) {
        final now = _nowMs();
        final first = current.outbox[groupKeys.first];
        if (first == null) continue;
        final request = first.request;
        final operations = _operationsFor(request);
        final boundary = first.boundary;
        final isHostTarget =
            request.target == OfficialWritebackTarget.boundPrivateChat ||
            request.target == OfficialWritebackTarget.privateShare;
        if (isHostTarget) {
          final readback = await _reconcileTurn(
            ledgerStore: ledgerStore,
            ledger: current,
            request: request,
            operations: operations,
            boundary: boundary,
            now: now,
          );
          current = readback.ledger;
          if (readback.conflict) {
            current = await _dropOutbox(ledgerStore, current, operations, now);
            resolved++;
            continue;
          }
          if (readback.allCommitted) {
            current = await _finalizeCommitted(
              mapStore: mapStore,
              ledgerStore: ledgerStore,
              ledger: current,
              request: request,
              operations: operations,
              boundary: boundary,
              now: now,
            );
            resolved++;
            continue;
          }
        }
        final remaining = operations
            .where((op) => current.outbox.containsKey(op.operationKey))
            .toList();
        if (remaining.isEmpty) continue;
        if (!_retryGateOk(current, request, mapStore)) {
          current = await _dropOutbox(ledgerStore, current, remaining, _nowMs());
          resolved++;
          continue;
        }
        final review = _checkAttempts(
          current,
          remaining.map((op) => op.operationKey).toList(),
          _nowMs(),
        );
        if (review != null) continue;
        OfficialPreviewApproval? approvalFor;
        if (request.target == OfficialWritebackTarget.group ||
            request.target == OfficialWritebackTarget.external) {
          final approvalId = current.outbox[remaining.first.operationKey]?.approvalId;
          approvalFor = approvalId == null
              ? null
              : current.consumedApprovals[approvalId];
          if (approvalFor == null) {
            current = await _dropOutbox(ledgerStore, current, remaining, _nowMs());
            resolved++;
            continue;
          }
        }
        final OfficialWritebackTurnReceipt response;
        try {
          response = await _deliverTurn(request: request, approval: approvalFor);
        } catch (error) {
          final kind = _failureKindOf(error);
          final code = _failureCodeOf(error, kind);
          final failed = await _recordSubmissionFailure(
            ledgerStore: ledgerStore,
            ledger: current,
            operationKeys: remaining.map((op) => op.operationKey).toList(),
            kind: kind,
            code: code,
            now: _nowMs(),
          );
          current = failed.ledger;
          continue;
        }
        final outcome = await _recordCommittedReceipts(
          ledgerStore: ledgerStore,
          ledger: current,
          request: request,
          operations: operations,
          response: response,
          boundary: boundary,
          now: _nowMs(),
        );
        current = outcome.ledger;
        if (outcome.complete) {
          current = await _finalizeCommitted(
            mapStore: mapStore,
            ledgerStore: ledgerStore,
            ledger: current,
            request: request,
            operations: operations,
            boundary: boundary,
            now: _nowMs(),
          );
          resolved++;
        }
      }
    }
    return resolved;
  });

  // ----------------------------------------------------------- preview shares

  /// Builds the bounded, owner-previewable payload for an explicit share
  /// (`privateShare` / `group` / `external`). No network, no ledger write.
  Future<OfficialWritebackPreview> previewSharedTurn({
    required TurnSource source,
    required R3Json result,
    required OfficialWritebackTarget target,
    String? targetId,
    int? ttlMs,
    int? nowMs,
  }) => _enqueue(() async {
    if (officialIsLocalOnly(_isLocalOnly)) {
      throw const R3Error(OfficialTurnWritebackReason.localOnly);
    }
    if (target != OfficialWritebackTarget.privateShare &&
        target != OfficialWritebackTarget.group &&
        target != OfficialWritebackTarget.external) {
      throw const R3Error(OfficialTurnWritebackReason.invalidTarget);
    }
    final now = nowMs ?? _nowMs();
    final mapStore = await mappingStoreLoader();
    final identity = await _resolveShareIdentity(source, mapStore);
    final resolved = await _resolveTurn(
      source: source,
      result: result,
      account: identity.ownerAccountId,
      authGeneration: identity.authGeneration,
    );
    final request = _shareRequest(
      source: source,
      identity: identity,
      turn: resolved.turn,
      target: target,
      targetId: targetId,
    );
    return _buildPreview(
      request,
      now: now,
      ttlMs: ttlMs ?? sharePreviewTtlMs,
    );
  });

  /// Creates the pending owner approval for a preview. Only the signed-in owner
  /// may request (same rule as `decideOfficialPreviewApproval`).
  Future<OfficialPreviewApproval> requestSharedApproval({
    required OfficialWritebackPreview preview,
    required String approvalId,
    required String ownerAccountId,
    int? nowMs,
  }) => _enqueue(() async {
    if (officialIsLocalOnly(_isLocalOnly)) {
      throw const R3Error(OfficialTurnWritebackReason.localOnly);
    }
    final owner = localAgent.connectedOwnerAccountId;
    if (owner == null || owner != ownerAccountId) {
      throw const R3Error(OfficialTurnWritebackReason.approvalForbidden);
    }
    try {
      return requestOfficialPreviewApproval(
        preview: preview,
        approvalId: approvalId,
        ownerAccountId: ownerAccountId,
        nowMs: nowMs ?? _nowMs(),
      );
    } on FormatException {
      throw const R3Error(OfficialTurnWritebackReason.approvalInvalid);
    }
  });

  /// Delivers one explicitly shared turn. The [approval] must be an owner
  /// `once` decision for exactly [preview] and the current request content;
  /// it is validated (unused, unexpired, target/content unchanged, not already
  /// consumed in the ledger), consumed once and persisted before any delivery.
  /// Without a valid approval nothing is written and no network call is made.
  Future<TurnReceipt> commitSharedTurn({
    required TurnSource source,
    required R3Json result,
    required OfficialWritebackTarget target,
    String? targetId,
    required OfficialWritebackPreview preview,
    required OfficialPreviewApproval approval,
    int? nowMs,
  }) => _enqueue(() async {
    if (_disposed) {
      throw const R3Error(OfficialTurnWritebackReason.runtimeUnavailable);
    }
    if (officialIsLocalOnly(_isLocalOnly)) {
      throw const R3Error(OfficialTurnWritebackReason.localOnly);
    }
    return _commitShareInternal(
      source: source,
      result: result,
      target: target,
      targetId: targetId,
      preview: preview,
      approval: approval,
      now: nowMs ?? _nowMs(),
    );
  });

  /// Convenience owner flow: build preview -> request approval -> apply the
  /// owner's decision (`once` / `deny`) -> deliver. A `deny` writes nothing.
  Future<TurnReceipt> commitSharedTurnWithOwnerDecision({
    required TurnSource source,
    required R3Json result,
    required OfficialWritebackTarget target,
    String? targetId,
    required String approvalId,
    required String ownerAccountId,
    required String decision,
    int? ttlMs,
    int? nowMs,
  }) => _enqueue(() async {
    if (_disposed) {
      throw const R3Error(OfficialTurnWritebackReason.runtimeUnavailable);
    }
    if (officialIsLocalOnly(_isLocalOnly)) {
      throw const R3Error(OfficialTurnWritebackReason.localOnly);
    }
    if (target != OfficialWritebackTarget.privateShare &&
        target != OfficialWritebackTarget.group &&
        target != OfficialWritebackTarget.external) {
      throw const R3Error(OfficialTurnWritebackReason.invalidTarget);
    }
    final now = nowMs ?? _nowMs();
    final mapStore = await mappingStoreLoader();
    final identity = await _resolveShareIdentity(source, mapStore);
    if (identity.ownerAccountId != ownerAccountId) {
      throw const R3Error(OfficialTurnWritebackReason.approvalForbidden);
    }
    final resolved = await _resolveTurn(
      source: source,
      result: result,
      account: identity.ownerAccountId,
      authGeneration: identity.authGeneration,
    );
    final request = _shareRequest(
      source: source,
      identity: identity,
      turn: resolved.turn,
      target: target,
      targetId: targetId,
    );
    final OfficialWritebackPreview preview;
    try {
      preview = _buildPreview(
        request,
        now: now,
        ttlMs: ttlMs ?? sharePreviewTtlMs,
      );
    } on R3Error {
      rethrow;
    }
    final OfficialPreviewApproval pending;
    try {
      pending = requestOfficialPreviewApproval(
        preview: preview,
        approvalId: approvalId,
        ownerAccountId: ownerAccountId,
        nowMs: now,
      );
    } on FormatException {
      throw const R3Error(OfficialTurnWritebackReason.approvalInvalid);
    }
    final OfficialPreviewApproval decided;
    try {
      decided = decideOfficialPreviewApproval(
        pending,
        actorId: ownerAccountId,
        decision: decision,
        nowMs: now,
      );
    } on FormatException {
      throw const R3Error(OfficialTurnWritebackReason.approvalInvalid);
    }
    if (decision == 'deny') {
      throw const R3Error(OfficialTurnWritebackReason.approvalDenied);
    }
    return _commitShareInternal(
      source: source,
      result: result,
      target: target,
      targetId: targetId,
      preview: preview,
      approval: decided,
      now: now,
    );
  });

  // --------------------------------------------------------------- commit path

  Future<TurnReceipt> _commitBoundInternal(
    TurnSource source,
    R3Json result,
  ) async {
    final mapStore = await mappingStoreLoader();
    final ledgerStore = await _storeReady;
    final now = _nowMs();
    final key = mapStore.ownerKeyForSession(source.sessionId);
    if (key == null) {
      // Unknown session: no active/retired mapping => standalone, default zero
      // write-back. The caller's result is not inspected: no transport, no
      // driver read, no ledger write — always an empty receipt.
      return const TurnReceipt(
        messages: <String, String>{},
        artifacts: <String, String>{},
      );
    }
    final mapping = mapStore.mappingFor(key);
    final existingLedger = ledgerStore.ledgerFor(key);
    final parts = key.split('\u0000');
    if (parts.length != 3) {
      throw const R3Error(OfficialTurnWritebackReason.staleGeneration);
    }
    final ownerAccountId =
        mapping?.ownerAccountId ?? existingLedger?.ownerAccountId ?? parts[0];
    final aiProfileId =
        mapping?.aiProfileId ?? existingLedger?.aiProfileId ?? parts[1];
    final aiAccountId =
        mapping?.aiAccountId ?? existingLedger?.aiAccountId ?? '';
    final conversationId =
        mapping?.conversationId ?? existingLedger?.conversationId ?? parts[2];
    var ledger =
        existingLedger ??
        OfficialTurnWritebackLedger.empty(
          ownerAccountId: ownerAccountId,
          aiProfileId: aiProfileId,
          aiAccountId: aiAccountId,
          conversationId: conversationId,
        );
    final authHint =
        mapping?.authGeneration ?? _outboxAuthGeneration(ledger) ?? 0;

    final resolved = await _resolveTurn(
      source: source,
      result: result,
      account: ownerAccountId,
      authGeneration: authHint,
    );
    final turn = resolved.turn;
    final operations = officialWritebackOperationsForTurn(
      ownerAccountId: ownerAccountId,
      aiProfileId: aiProfileId,
      conversationId: conversationId,
      target: OfficialWritebackTarget.boundPrivateChat.wire,
      turn: turn,
    );

    // Cross-generation replay: receipts are keyed by the stable business key,
    // so an already committed turn is returned even when its DSH generation was
    // retired or the binding was revoked. Same key + different digest conflicts.
    for (final op in operations) {
      final existing = ledger.receipts[op.operationKey];
      if (existing != null && existing.digest != op.digest) {
        throw const R3Error(OfficialTurnWritebackReason.conflict);
      }
    }
    if (operations.isNotEmpty &&
        operations.every((op) => ledger.receipts.containsKey(op.operationKey))) {
      final request = OfficialWritebackRequest(
        ownerAccountId: ownerAccountId,
        aiProfileId: aiProfileId,
        aiAccountId: aiAccountId,
        conversationId: conversationId,
        sessionId: source.sessionId,
        sessionGeneration: source.generation,
        authGeneration: authHint,
        turn: turn,
      );
      ledger = await _finalizeCommitted(
        mapStore: mapStore,
        ledgerStore: ledgerStore,
        ledger: ledger,
        request: request,
        operations: operations,
        boundary: source.expectedBoundary,
        now: now,
        addMetadata: false,
      );
      return _turnReceipt(operations, ledger);
    }

    // Binding gate: active mapping, exact session/generation, active G3a
    // binding with the same auth generation/persona/digest and conversation.
    if (mapping == null) {
      throw const R3Error(OfficialTurnWritebackReason.staleGeneration);
    }
    if (!mapping.isActive) {
      throw R3Error(
        mapping.state == OfficialSessionMappingState.revoked
            ? OfficialTurnWritebackReason.revoked
            : OfficialTurnWritebackReason.staleGeneration,
      );
    }
    if (mapping.sessionId != source.sessionId ||
        mapping.sessionGeneration != source.generation) {
      throw const R3Error(OfficialTurnWritebackReason.staleGeneration);
    }
    if (mapping.ownerAccountId != ownerAccountId ||
        mapping.aiProfileId != aiProfileId ||
        mapping.conversationId != conversationId) {
      throw const R3Error(OfficialTurnWritebackReason.staleGeneration);
    }
    if (!_localBindingValid(mapping)) {
      throw const R3Error(OfficialTurnWritebackReason.revoked);
    }

    // Resolved boundary after the turn: the B1 source boundary and any driver
    // committed-turn boundary are both evidence; the mapping must never move
    // backwards.
    var boundary = source.expectedBoundary;
    final driven = resolved.driven;
    if (driven != null && driven.boundary > boundary) {
      boundary = driven.boundary;
    }
    if (boundary < mapping.expectedBoundary) {
      final pendingKeys = operations
          .map((op) => op.operationKey)
          .where((k) => ledger.outbox.containsKey(k))
          .toList();
      if (pendingKeys.isNotEmpty) {
        ledger = await ledgerStore.recordFailure(
          ledger,
          pendingKeys,
          state: OfficialTurnOutboxState.pending,
          attempts: 0,
          remove: true,
          nowMs: now,
        );
      }
      throw const R3Error(OfficialTurnWritebackReason.staleGeneration);
    }

    final request = OfficialWritebackRequest(
      ownerAccountId: mapping.ownerAccountId,
      aiProfileId: mapping.aiProfileId,
      aiAccountId: mapping.aiAccountId,
      conversationId: mapping.conversationId,
      sessionId: source.sessionId,
      sessionGeneration: source.generation,
      authGeneration: mapping.authGeneration,
      target: OfficialWritebackTarget.boundPrivateChat,
      turn: turn,
    );
    return _deliverWithOutbox(
      mapStore: mapStore,
      ledgerStore: ledgerStore,
      ledger: ledger,
      request: request,
      boundary: boundary,
      approval: null,
      retiredGeneration: _retiredGenerationFor(mapStore, key),
      now: now,
    );
  }

  /// Highest retired (tombstoned) session generation for one mapping key; a
  /// request at or below it is fenced even if a mapping row is still active.
  int? _retiredGenerationFor(
    OfficialSessionMappingStore store,
    String logicalKey,
  ) {
    var max = 0;
    for (final record in store.retiredFor(logicalKey)) {
      if (record.sessionGeneration > max) max = record.sessionGeneration;
    }
    return max == 0 ? null : max;
  }

  /// Durable-first delivery: reconcile outstanding entries, plan, persist the
  /// outbox, submit once, then record receipts. Shared by bound turns and
  /// approved shares (the caller already performed the target-specific gate).
  Future<TurnReceipt> _deliverWithOutbox({
    required OfficialSessionMappingStore mapStore,
    required OfficialTurnWritebackStore ledgerStore,
    required OfficialTurnWritebackLedger ledger,
    required OfficialWritebackRequest request,
    required int boundary,
    required OfficialPreviewApproval? approval,
    int? retiredGeneration,
    required int now,
  }) async {
    final operations = _operationsFor(request);
    var current = ledger;
    final outstanding = operations
        .where((op) => current.outbox.containsKey(op.operationKey))
        .toList();
    if (outstanding.isNotEmpty) {
      final readback = await _reconcileTurn(
        ledgerStore: ledgerStore,
        ledger: current,
        request: request,
        operations: operations,
        boundary: boundary,
        now: now,
      );
      current = readback.ledger;
      if (readback.conflict) {
        current = await _dropOutbox(ledgerStore, current, operations, now);
        throw const R3Error(OfficialTurnWritebackReason.conflict);
      }
      if (readback.allCommitted) {
        current = await _finalizeCommitted(
          mapStore: mapStore,
          ledgerStore: ledgerStore,
          ledger: current,
          request: request,
          operations: operations,
          boundary: boundary,
          now: now,
        );
        return _turnReceipt(operations, current);
      }
    }
    final plan = planOfficialWriteback(
      request: request,
      state: OfficialWritebackState(
        receipts: current.receipts,
        artifactVersions: current.artifactVersions,
        retiredGeneration: retiredGeneration,
        revoked: false,
      ),
      bound: true,
      authorized: true,
      approval: approval,
      nowMs: now,
    );
    switch (plan.action) {
      case OfficialWritebackPlanAction.rejected:
        current = await _dropOutbox(ledgerStore, current, operations, now);
        throw R3Error(plan.code ?? OfficialTurnWritebackReason.revoked);
      case OfficialWritebackPlanAction.noWriteback:
        return const TurnReceipt(
          messages: <String, String>{},
          artifacts: <String, String>{},
        );
      case OfficialWritebackPlanAction.needsPreview:
        throw const R3Error(OfficialTurnWritebackReason.approvalInvalid);
      case OfficialWritebackPlanAction.duplicate:
        current = await _finalizeCommitted(
          mapStore: mapStore,
          ledgerStore: ledgerStore,
          ledger: current,
          request: request,
          operations: operations,
          boundary: boundary,
          now: now,
          addMetadata: false,
        );
        return _turnReceipt(operations, current);
      case OfficialWritebackPlanAction.write:
        break;
    }
    final pending = plan.operations;
    final pendingKeys = pending.map((op) => op.operationKey).toList();
    final newEntries = <OfficialTurnOutboxEntry>[];
    for (final op in pending) {
      if (current.outbox.containsKey(op.operationKey)) continue;
      newEntries.add(
        OfficialTurnOutboxEntry(
          operationKey: op.operationKey,
          turnKey: request.turn.turnKey,
          part: op.part,
          digest: op.digest,
          request: request,
          boundary: boundary,
          state: OfficialTurnOutboxState.pending,
          attempts: 0,
          approvalId: approval?.approvalId,
          createdAtMs: now,
        ),
      );
    }
    // Durable-first: the pending queue is on disk before the network call.
    if (newEntries.isNotEmpty) {
      current = await ledgerStore.addPending(current, newEntries, nowMs: now);
    }
    final review = _checkAttempts(current, pendingKeys, now);
    if (review != null) throw review;

    final OfficialWritebackTurnReceipt response;
    try {
      response = await _deliverTurn(request: request, approval: approval);
    } catch (error) {
      final kind = _failureKindOf(error);
      final code = _failureCodeOf(error, kind);
      final failed = await _recordSubmissionFailure(
        ledgerStore: ledgerStore,
        ledger: current,
        operationKeys: pendingKeys,
        kind: kind,
        code: code,
        now: now,
      );
      throw failed.error;
    }
    final outcome = await _recordCommittedReceipts(
      ledgerStore: ledgerStore,
      ledger: current,
      request: request,
      operations: operations,
      response: response,
      boundary: boundary,
      now: now,
    );
    current = outcome.ledger;
    if (!outcome.complete) {
      throw const R3Error(OfficialTurnWritebackReason.incompleteReceipt);
    }
    current = await _finalizeCommitted(
      mapStore: mapStore,
      ledgerStore: ledgerStore,
      ledger: current,
      request: request,
      operations: operations,
      boundary: boundary,
      now: now,
    );
    return _turnReceipt(operations, current);
  }

  Future<TurnReceipt> _commitShareInternal({
    required TurnSource source,
    required R3Json result,
    required OfficialWritebackTarget target,
    String? targetId,
    required OfficialWritebackPreview preview,
    required OfficialPreviewApproval approval,
    required int now,
  }) async {
    if (target != OfficialWritebackTarget.privateShare &&
        target != OfficialWritebackTarget.group &&
        target != OfficialWritebackTarget.external) {
      throw const R3Error(OfficialTurnWritebackReason.invalidTarget);
    }
    final mapStore = await mappingStoreLoader();
    final ledgerStore = await _storeReady;
    final normalizedTargetId =
        (targetId == null || targetId.trim().isEmpty) ? null : targetId;
    final identity = await _resolveShareIdentity(source, mapStore);
    final resolved = await _resolveTurn(
      source: source,
      result: result,
      account: identity.ownerAccountId,
      authGeneration: identity.authGeneration,
    );
    final request = _shareRequest(
      source: source,
      identity: identity,
      turn: resolved.turn,
      target: target,
      targetId: normalizedTargetId,
    );

    // Target/content/preview binding: rebuild the preview for the current
    // request at the original preview's creation time and require an exact
    // match; any target or content change invalidates the old approval.
    final recomputed = _recomputePreview(request, preview);
    if (!_samePreview(recomputed, preview)) {
      throw const R3Error(OfficialTurnWritebackReason.approvalInvalid);
    }
    if (!officialPreviewApprovalValid(
      approval,
      preview: preview,
      nowMs: now,
    )) {
      throw const R3Error(OfficialTurnWritebackReason.approvalInvalid);
    }
    if (approval.requestedBy != request.ownerAccountId ||
        approval.decidedBy != request.ownerAccountId) {
      throw const R3Error(OfficialTurnWritebackReason.approvalInvalid);
    }
    var ledger =
        ledgerStore.ledgerFor(
          officialSessionLogicalKey(
            request.ownerAccountId,
            request.aiProfileId,
            request.conversationId,
          ),
        ) ??
        ledgerStore.ledgerOrEmpty(
          ownerAccountId: request.ownerAccountId,
          aiProfileId: request.aiProfileId,
          aiAccountId: request.aiAccountId,
          conversationId: request.conversationId,
        );
    if (ledger.consumedApprovals.containsKey(approval.approvalId)) {
      throw const R3Error(OfficialTurnWritebackReason.approvalInvalid);
    }

    // Delivery capability gate BEFORE consuming the approval or writing.
    if (target == OfficialWritebackTarget.group ||
        target == OfficialWritebackTarget.external) {
      if (normalizedTargetId == null) {
        throw const R3Error(OfficialTurnWritebackReason.invalidTarget);
      }
      if (shareExecutor == null) {
        throw const R3Error(
          OfficialTurnWritebackReason.unsupportedCapability,
        );
      }
    }
    if (target == OfficialWritebackTarget.privateShare) {
      // The host route only delivers to the owner's own bound AI chat.
      if (normalizedTargetId != null &&
          normalizedTargetId != request.conversationId) {
        throw const R3Error(
          OfficialTurnWritebackReason.unsupportedCapability,
        );
      }
    }

    final operations = _operationsFor(request);
    for (final op in operations) {
      final existing = ledger.receipts[op.operationKey];
      if (existing != null && existing.digest != op.digest) {
        throw const R3Error(OfficialTurnWritebackReason.conflict);
      }
    }
    if (operations.every((op) => ledger.receipts.containsKey(op.operationKey))) {
      ledger = await _finalizeCommitted(
        mapStore: mapStore,
        ledgerStore: ledgerStore,
        ledger: ledger,
        request: request,
        operations: operations,
        boundary: source.expectedBoundary,
        now: now,
        addMetadata: false,
      );
      return _turnReceipt(operations, ledger);
    }

    // Single-use: consume and persist the owner approval BEFORE any network.
    final consumed = consumeOfficialPreviewApproval(
      approval,
      preview: preview,
      nowMs: now,
    );
    ledger = await ledgerStore.save(
      ledger.copyWith(
        consumedApprovals: <String, OfficialPreviewApproval>{
          ...ledger.consumedApprovals,
          approval.approvalId: consumed,
        },
        updatedAtMs: now,
      ),
    );
    return _deliverWithOutbox(
      mapStore: mapStore,
      ledgerStore: ledgerStore,
      ledger: ledger,
      request: request,
      boundary: source.expectedBoundary,
      approval: approval,
      now: now,
    );
  }

  // -------------------------------------------------------------- resolution

  /// Resolves the identity of an explicit share: an active bound mapping for
  /// the source session, otherwise the currently selected active G3a binding
  /// (standalone session share to the owner's own AI chat).
  Future<_ShareIdentity> _resolveShareIdentity(
    TurnSource source,
    OfficialSessionMappingStore mapStore,
  ) async {
    final key = mapStore.ownerKeyForSession(source.sessionId);
    if (key != null) {
      final mapping = mapStore.mappingFor(key);
      if (mapping == null) {
        throw const R3Error(OfficialTurnWritebackReason.staleGeneration);
      }
      if (!mapping.isActive) {
        throw R3Error(
          mapping.state == OfficialSessionMappingState.revoked
              ? OfficialTurnWritebackReason.revoked
              : OfficialTurnWritebackReason.staleGeneration,
        );
      }
      if (mapping.sessionId != source.sessionId ||
          mapping.sessionGeneration != source.generation) {
        throw const R3Error(OfficialTurnWritebackReason.staleGeneration);
      }
      if (!_localBindingValid(mapping)) {
        throw const R3Error(OfficialTurnWritebackReason.revoked);
      }
      return _ShareIdentity(
        ownerAccountId: mapping.ownerAccountId,
        aiProfileId: mapping.aiProfileId,
        aiAccountId: mapping.aiAccountId,
        conversationId: mapping.conversationId,
        authGeneration: mapping.authGeneration,
        bound: true,
      );
    }
    // Standalone source: the selected active local binding (the owner's own AI
    // chat) supplies the account/AI/conversation identity.
    final snapshot = localAgent.captureRequest(
      requestId:
          'g4b-share:${source.sessionId}:${source.generation}',
    );
    final local = snapshot?.binding;
    final profile = snapshot?.profile;
    if (snapshot == null ||
        local == null ||
        profile == null ||
        !local.isActive) {
      throw const R3Error(OfficialTurnWritebackReason.notBound);
    }
    if (local.ownerAccountId != localAgent.connectedOwnerAccountId) {
      throw const R3Error(OfficialTurnWritebackReason.revoked);
    }
    final conversationId = local.evidence.conversationId;
    if (conversationId == null || conversationId.isEmpty) {
      throw const R3Error(OfficialTurnWritebackReason.notBound);
    }
    final current = localAgent.activeBindingFor(
      local.ownerAccountId,
      local.aiAccountId,
    );
    final byGeneration = localAgent.bindingForGeneration(local.authGeneration);
    if (current == null ||
        !current.isActive ||
        byGeneration == null ||
        !byGeneration.isActive ||
        current.authGeneration != local.authGeneration ||
        current.aiProfileId != local.aiProfileId ||
        current.personaVersion != local.personaVersion ||
        current.bindingDigest != local.bindingDigest) {
      throw const R3Error(OfficialTurnWritebackReason.revoked);
    }
    return _ShareIdentity(
      ownerAccountId: local.ownerAccountId,
      aiProfileId: local.aiProfileId,
      aiAccountId: local.aiAccountId,
      conversationId: conversationId,
      authGeneration: local.authGeneration,
      bound: false,
    );
  }

  OfficialWritebackRequest _shareRequest({
    required TurnSource source,
    required _ShareIdentity identity,
    required OfficialWritebackTurn turn,
    required OfficialWritebackTarget target,
    String? targetId,
  }) => OfficialWritebackRequest(
    ownerAccountId: identity.ownerAccountId,
    aiProfileId: identity.aiProfileId,
    aiAccountId: identity.aiAccountId,
    conversationId: identity.conversationId,
    sessionId: source.sessionId,
    sessionGeneration: source.generation,
    authGeneration: identity.authGeneration,
    target: target,
    targetId: targetId,
    turn: turn,
  );

  /// Parses the B1 result, merges the driver's authoritative committed turn
  /// (artifact bytes and omissions) and resolves the DSH boundary evidence.
  Future<_ResolvedTurn> _resolveTurn({
    required TurnSource source,
    required R3Json result,
    required String account,
    required int authGeneration,
  }) async {
    OfficialWritebackTurn? parsed;
    FormatException? parseError;
    try {
      parsed = OfficialWritebackTurn.fromResult(source.source, result);
    } on FormatException catch (error) {
      parseError = error;
    }
    if (parseError != null || parsed == null) {
      final driven = await _lookupCommittedTurn(
        account: account,
        turnKey: source.source,
        source: source,
        authGeneration: authGeneration,
      );
      if (driven == null) {
        throw const R3Error(OfficialTurnWritebackReason.invalidResult);
      }
      return _ResolvedTurn(driven.toWritebackTurn(), driven);
    }
    final driven = await _lookupCommittedTurn(
      account: account,
      turnKey: parsed.turnKey,
      source: source,
      authGeneration: authGeneration,
    );
    if (driven != null && driven.turnKey == parsed.turnKey) {
      return _ResolvedTurn(_mergeCommittedTurn(parsed, driven), driven);
    }
    return _ResolvedTurn(parsed, null);
  }

  /// Best-effort driver read of one committed turn. A missing/unavailable
  /// driver is not an error here: the B1 result and source boundary still
  /// describe the turn, and the host receipt remains the authority.
  Future<OfficialCommittedTurn?> _lookupCommittedTurn({
    required String account,
    required String turnKey,
    required TurnSource source,
    required int authGeneration,
  }) async {
    OfficialTurnReadback readback;
    try {
      readback = await turnDriver.lookupTurn(
        account: account,
        turnKey: turnKey,
        sessionId: source.sessionId,
        authGeneration: authGeneration,
        sessionGeneration: source.generation,
      );
    } catch (_) {
      return null;
    }
    if (readback.errorCode != null) return null;
    final direct = readback.turnFor(turnKey);
    if (direct != null) return direct;
    try {
      final all = await turnDriver.readCommittedTurns(
        account: account,
        sessionId: source.sessionId,
        authGeneration: authGeneration,
        sessionGeneration: source.generation,
      );
      if (all.errorCode != null) return null;
      return all.turnFor(turnKey);
    } catch (_) {
      return null;
    }
  }

  /// Merges the driver's committed turn into the B1 turn: the driver is
  /// authoritative for artifact bytes the result omitted and for missing
  /// question/answer parts; the result keeps its explicit identity fields.
  OfficialWritebackTurn _mergeCommittedTurn(
    OfficialWritebackTurn turn,
    OfficialCommittedTurn driven,
  ) {
    if (driven.turnKey != turn.turnKey) return turn;
    var artifacts = turn.artifacts;
    if (artifacts.isEmpty) {
      artifacts = driven.artifacts;
    } else if (driven.artifacts.isNotEmpty) {
      final merged = <OfficialWritebackArtifact>[];
      for (final artifact in artifacts) {
        var next = artifact;
        for (final candidate in driven.artifacts) {
          if (candidate.artifactId != artifact.artifactId ||
              candidate.version != artifact.version) {
            continue;
          }
          if (artifact.contentBase64 == null &&
              candidate.contentBase64 != null) {
            next = OfficialWritebackArtifact(
              artifactId: artifact.artifactId,
              version: artifact.version,
              baseVersion: artifact.baseVersion,
              name: artifact.name,
              mime: artifact.mime,
              attachmentId: artifact.attachmentId ?? candidate.attachmentId,
              contentBase64: candidate.contentBase64,
              sha256: artifact.sha256 ?? candidate.sha256,
              size: artifact.size ?? candidate.size,
              sourceId: artifact.sourceId ?? candidate.sourceId,
            );
          }
          break;
        }
        merged.add(next);
      }
      artifacts = merged;
    }
    return OfficialWritebackTurn(
      turnKey: turn.turnKey,
      question: turn.question ?? driven.question,
      questionSourceId: turn.questionSourceId ?? driven.questionSourceId,
      answer: turn.answer ?? driven.answer,
      answerSourceId: turn.answerSourceId ?? driven.answerSourceId,
      artifacts: List<OfficialWritebackArtifact>.unmodifiable(artifacts),
      occurredAtMs: turn.occurredAtMs ?? driven.occurredAtMs,
    );
  }

  // ------------------------------------------------------------- reconciliation

  /// Reads receipts back for a turn with outstanding outbox entries (turn-key
  /// read first, then per-operation reads) and adopts matching receipts.
  Future<_ReadbackOutcome> _reconcileTurn({
    required OfficialTurnWritebackStore ledgerStore,
    required OfficialTurnWritebackLedger ledger,
    required OfficialWritebackRequest request,
    required List<OfficialWritebackOperation> operations,
    required int boundary,
    required int now,
  }) async {
    var current = ledger;
    if (request.target == OfficialWritebackTarget.group ||
        request.target == OfficialWritebackTarget.external) {
      return _ReadbackOutcome(
        ledger: current,
        allCommitted:
            operations.isNotEmpty &&
            operations.every(
              (op) => current.receipts.containsKey(op.operationKey),
            ),
      );
    }
    final adopted = <String, OfficialWritebackReceipt>{};
    var conflict = false;
    void consider(OfficialWritebackReceipt receipt) {
      for (final op in operations) {
        if (op.operationKey != receipt.operationKey) continue;
        if (receipt.digest != op.digest) {
          // Same stable key, different content digest: never auto-retry.
          conflict = true;
          return;
        }
        if (!_receiptMatchesOperation(receipt, op, request)) return;
        if (!current.receipts.containsKey(op.operationKey)) {
          adopted[op.operationKey] = receipt;
        }
        return;
      }
      // The private-chat host route carries no target, so a private-share
      // delivery may come back keyed by the bound-chat business key. Match it
      // to the client's share operation by immutable content instead.
      if (request.target != OfficialWritebackTarget.privateShare) return;
      for (final op in operations) {
        if (op.part != receipt.part ||
            op.stableSourceId != receipt.stableSourceId ||
            op.digest != receipt.digest ||
            op.turnKey != receipt.turnKey) {
          continue;
        }
        final rekeyed = _rekeyReceipt(receipt, op.operationKey);
        if (!_receiptMatchesOperation(rekeyed, op, request)) return;
        if (!current.receipts.containsKey(op.operationKey)) {
          adopted[op.operationKey] = rekeyed;
        }
        return;
      }
    }

    try {
      final response = await transport.readTurnReceipts(
        request.aiProfileId,
        request.turn.turnKey,
      );
      if (response.turnKey == request.turn.turnKey) {
        for (final receipt in response.receipts) {
          consider(receipt);
        }
      }
    } catch (_) {
      // Read-back is best effort; the per-key reads below still try.
    }
    if (conflict) {
      return _ReadbackOutcome(ledger: current, allCommitted: false, conflict: true);
    }
    for (final op in operations) {
      if (current.receipts.containsKey(op.operationKey) ||
          adopted.containsKey(op.operationKey)) {
        continue;
      }
      try {
        final receipt = await transport.readOperationReceipt(
          request.aiProfileId,
          op.operationKey,
        );
        if (receipt != null) consider(receipt);
      } catch (_) {
        // Best effort.
      }
      if (conflict) {
        return _ReadbackOutcome(
          ledger: current,
          allCommitted: false,
          conflict: true,
        );
      }
    }
    if (adopted.isEmpty) {
      return _ReadbackOutcome(
        ledger: current,
        allCommitted:
            operations.isNotEmpty &&
            operations.every(
              (op) => current.receipts.containsKey(op.operationKey),
            ),
      );
    }
    final receipts = <String, OfficialWritebackReceipt>{
      ...current.receipts,
      ...adopted,
    };
    final outbox = <String, OfficialTurnOutboxEntry>{...current.outbox}
      ..removeWhere((key, _) => adopted.containsKey(key));
    final versions = <String, int>{...current.artifactVersions};
    for (final op in operations) {
      final receipt = adopted[op.operationKey];
      if (receipt == null || op.part != OfficialWritebackPart.artifact) {
        continue;
      }
      final artifactId = receipt.artifactId;
      final version = receipt.artifactVersion;
      if (artifactId != null &&
          version != null &&
          (versions[artifactId] ?? 0) < version) {
        versions[artifactId] = version;
      }
    }
    current = current.copyWith(
      receipts: receipts,
      outbox: outbox,
      artifactVersions: versions,
      updatedAtMs: now,
    );
    final allCommitted =
        operations.isNotEmpty &&
        operations.every((op) => current.receipts.containsKey(op.operationKey));
    if (allCommitted) {
      final meta = _withCompletionMetadata(
        current,
        request,
        operations,
        boundary,
        now,
      );
      current = meta.ledger;
    }
    current = await ledgerStore.save(current);
    return _ReadbackOutcome(ledger: current, allCommitted: allCommitted);
  }

  /// Merges one host/executor response into the ledger (receipts, artifact
  /// versions, outbox removal). Missing/invalid receipts stay pending as
  /// `unknown` so the next attempt reconciles before retrying.
  Future<_ApplyOutcome> _recordCommittedReceipts({
    required OfficialTurnWritebackStore ledgerStore,
    required OfficialTurnWritebackLedger ledger,
    required OfficialWritebackRequest request,
    required List<OfficialWritebackOperation> operations,
    required OfficialWritebackTurnReceipt response,
    required int boundary,
    required int now,
  }) async {
    final byKey = <String, OfficialWritebackReceipt>{};
    if (response.turnKey == request.turn.turnKey) {
      for (final receipt in response.receipts) {
        byKey[receipt.operationKey] = receipt;
      }
    }
    // A private-share delivery through the host route may be answered with
    // receipts keyed by the bound-chat business key (the wire carries no
    // target). Resolve those by content so the ledger still keys them by the
    // client's share operation.
    OfficialWritebackReceipt? incomingFor(OfficialWritebackOperation op) {
      final direct = byKey[op.operationKey];
      if (direct != null) return direct;
      if (request.target != OfficialWritebackTarget.privateShare ||
          response.turnKey != request.turn.turnKey) {
        return null;
      }
      for (final receipt in response.receipts) {
        if (receipt.part != op.part ||
            receipt.stableSourceId != op.stableSourceId ||
            receipt.digest != op.digest ||
            receipt.turnKey != op.turnKey) {
          continue;
        }
        final rekeyed = _rekeyReceipt(receipt, op.operationKey);
        if (_receiptMatchesOperation(rekeyed, op, request)) return rekeyed;
      }
      return null;
    }

    final receipts = <String, OfficialWritebackReceipt>{...ledger.receipts};
    final outbox = <String, OfficialTurnOutboxEntry>{...ledger.outbox};
    final versions = <String, int>{...ledger.artifactVersions};
    final missing = <String>[];
    var conflict = false;
    for (final op in operations) {
      final existing = receipts[op.operationKey];
      final incoming = incomingFor(op);
      if (existing != null) {
        if (existing.digest != op.digest ||
            (incoming != null && incoming.digest != op.digest)) {
          conflict = true;
        }
        outbox.remove(op.operationKey);
        continue;
      }
      if (incoming == null ||
          !_receiptMatchesOperation(incoming, op, request)) {
        missing.add(op.operationKey);
        continue;
      }
      receipts[op.operationKey] = incoming;
      outbox.remove(op.operationKey);
      if (op.part == OfficialWritebackPart.artifact &&
          incoming.artifactId != null &&
          incoming.artifactVersion != null) {
        final id = incoming.artifactId!;
        final version = incoming.artifactVersion!;
        if ((versions[id] ?? 0) < version) versions[id] = version;
      }
    }
    if (conflict) {
      return _ApplyOutcome(ledger: ledger, complete: false, conflict: true);
    }
    var next = ledger.copyWith(
      receipts: receipts,
      outbox: outbox,
      artifactVersions: versions,
      updatedAtMs: now,
    );
    if (missing.isEmpty) {
      final meta = _withCompletionMetadata(
        next,
        request,
        operations,
        boundary,
        now,
      );
      next = await ledgerStore.save(meta.ledger);
      return _ApplyOutcome(ledger: next, complete: true);
    }
    // A response that missed operations may still have committed them: hold
    // the missing ones as unknown and reconcile before retrying.
    final entries = missing
        .map((key) => next.outbox[key])
        .whereType<OfficialTurnOutboxEntry>()
        .toList();
    final attempts =
        (entries.isEmpty
            ? 0
            : entries.map((e) => e.attempts).reduce(math.max)) +
        1;
    final decision = planOfficialWritebackRetry(
      attempts: attempts,
      kind: OfficialWritebackFailureKind.unknown,
    );
    final int? nextAt = decision.retry
        ? now + (decision.delaySeconds ?? 0) * 1000
        : null;
    final updatedOutbox = <String, OfficialTurnOutboxEntry>{...next.outbox};
    for (final key in missing) {
      final existing = updatedOutbox[key];
      if (existing == null) continue;
      updatedOutbox[key] = existing.copyWith(
        state: OfficialTurnOutboxState.unknown,
        attempts: attempts,
        nextAttemptAtMs: nextAt,
        clearNextAttempt: nextAt == null,
        lastErrorCode: OfficialTurnWritebackReason.incompleteReceipt,
      );
    }
    next = next.copyWith(outbox: updatedOutbox, updatedAtMs: now);
    next = await ledgerStore.save(next);
    return _ApplyOutcome(ledger: next, complete: false);
  }

  /// Adds the bound-turn completion metadata (mapping update + driver ack
  /// ticket) when all operations have receipts. Pure: returns the same ledger
  /// with `changed == false` when nothing is added.
  ({OfficialTurnWritebackLedger ledger, bool changed}) _withCompletionMetadata(
    OfficialTurnWritebackLedger ledger,
    OfficialWritebackRequest request,
    List<OfficialWritebackOperation> operations,
    int boundary,
    int now,
  ) {
    if (request.target != OfficialWritebackTarget.boundPrivateChat) {
      return (ledger: ledger, changed: false);
    }
    final allCommitted =
        operations.isNotEmpty &&
        operations.every((op) => ledger.receipts.containsKey(op.operationKey));
    if (!allCommitted) return (ledger: ledger, changed: false);
    final turnKey = request.turn.turnKey;
    var changed = false;
    var mappingUpdates = ledger.mappingUpdates;
    if (request.turn.question != null &&
        request.turn.answer != null &&
        !ledger.mappingUpdates.containsKey(turnKey)) {
      mappingUpdates = <String, OfficialTurnMappingUpdate>{
        ...ledger.mappingUpdates,
        turnKey: OfficialTurnMappingUpdate(
          turnKey: turnKey,
          request: request,
          boundary: boundary,
          operationKeys: List<String>.unmodifiable(
            operations.map((op) => op.operationKey),
          ),
          createdAtMs: now,
        ),
      };
      changed = true;
    }
    var pendingAcks = ledger.pendingAcks;
    if (!ledger.ackedTurnKeys.contains(turnKey) &&
        !ledger.pendingAcks.containsKey(turnKey)) {
      pendingAcks = <String, OfficialTurnAckTicket>{
        ...ledger.pendingAcks,
        turnKey: OfficialTurnAckTicket(
          turnKey: turnKey,
          ownerAccountId: request.ownerAccountId,
          sessionId: request.sessionId,
          authGeneration: request.authGeneration,
          sessionGeneration: request.sessionGeneration,
        ),
      };
      changed = true;
    }
    if (!changed) return (ledger: ledger, changed: false);
    return (
      ledger: ledger.copyWith(
        mappingUpdates: mappingUpdates,
        pendingAcks: pendingAcks,
        updatedAtMs: now,
      ),
      changed: true,
    );
  }

  /// Applies pending G3b mapping/source-map updates in ONE checkpoint each.
  ///
  /// The appended source records are computed with the real
  /// `officialSessionSourceRecords` over an `OfficialHistoryTurn` built from
  /// the receipts, so their digests equal what the host history returns for
  /// the written-back turn. Updates for a fenced/rebuilt generation are
  /// dropped: the new generation re-imports the host history itself. A mapping
  /// checkpoint conflict is retried on the next reconciliation unless the
  /// mapping changed session/generation.
  Future<OfficialTurnWritebackLedger> _applyMappingUpdates({
    required OfficialSessionMappingStore mapStore,
    required OfficialTurnWritebackStore ledgerStore,
    required OfficialTurnWritebackLedger ledger,
    required int now,
  }) async {
    if (ledger.mappingUpdates.isEmpty) return ledger;
    final applied = <String>[];
    for (final entry in List<MapEntry<String, OfficialTurnMappingUpdate>>.of(
      ledger.mappingUpdates.entries,
    )) {
      final update = entry.value;
      final mapping = mapStore.mappingFor(ledger.logicalKey);
      if (mapping == null ||
          !mapping.isActive ||
          mapping.sessionId != update.request.sessionId ||
          mapping.sessionGeneration != update.request.sessionGeneration ||
          mapping.ownerAccountId != ledger.ownerAccountId ||
          mapping.aiProfileId != ledger.aiProfileId ||
          mapping.conversationId != ledger.conversationId) {
        applied.add(entry.key);
        continue;
      }
      final sourceMap = mapStore.sourceMapFor(ledger.logicalKey);
      if (sourceMap == null) {
        applied.add(entry.key);
        continue;
      }
      final operations = _operationsFor(update.request);
      OfficialWritebackOperation? questionOp;
      OfficialWritebackOperation? answerOp;
      for (final op in operations) {
        if (op.part == OfficialWritebackPart.question) questionOp = op;
        if (op.part == OfficialWritebackPart.answer) answerOp = op;
      }
      if (questionOp == null || answerOp == null) {
        applied.add(entry.key);
        continue;
      }
      final question = ledger.receipts[questionOp.operationKey];
      final answer = ledger.receipts[answerOp.operationKey];
      if (question == null || answer == null) {
        applied.add(entry.key);
        continue;
      }
      final questionMs = _parseSentAtMs(question.sentAt);
      final answerMs = _parseSentAtMs(answer.sentAt);
      if (questionMs == null || answerMs == null) {
        applied.add(entry.key);
        continue;
      }
      final artifacts = <OfficialHistoryArtifact>[];
      var artifactsComplete = true;
      for (final op in operations) {
        if (op.part != OfficialWritebackPart.artifact) continue;
        final receipt = ledger.receipts[op.operationKey];
        final artifact = op.artifact;
        if (receipt == null ||
            artifact == null ||
            receipt.attachmentId == null ||
            receipt.artifactId == null ||
            receipt.artifactVersion == null) {
          artifactsComplete = false;
          break;
        }
        artifacts.add(
          OfficialHistoryArtifact(
            attachmentId: receipt.attachmentId!,
            artifactId: receipt.artifactId,
            version: receipt.artifactVersion,
            name: receipt.name ?? artifact.name,
            mime: receipt.mime ?? artifact.mime,
            accessible: receipt.artifactState == 'available',
          ),
        );
      }
      if (!artifactsComplete) {
        applied.add(entry.key);
        continue;
      }
      final existingIds = <String>{
        for (final record in sourceMap.sources) record.messageId,
      };
      final hasQuestion = existingIds.contains(question.messageId);
      final hasAnswer = existingIds.contains(answer.messageId);
      if (hasQuestion || hasAnswer) {
        // Both present: the source map already carries this turn (idempotent
        // replay after the mapping checkpoint). One side only: inconsistent,
        // never append a half turn.
        applied.add(entry.key);
        continue;
      }
      final sourceTurn = OfficialHistoryTurn(
        userMessageId: question.messageId,
        assistantMessageId: answer.messageId,
        userSeq: question.seq,
        assistantSeq: answer.seq,
        userRevision: 0,
        assistantRevision: 0,
        userText: update.request.turn.question!,
        assistantText: update.request.turn.answer!,
        userAtUtcMs: questionMs,
        assistantAtUtcMs: answerMs,
        userSenderId: update.request.ownerAccountId,
        assistantSenderId: update.request.aiAccountId,
        artifacts: List<OfficialHistoryArtifact>.unmodifiable(artifacts),
        userArtifacts: const <OfficialHistoryArtifact>[],
        assistantArtifacts: List<OfficialHistoryArtifact>.unmodifiable(
          artifacts,
        ),
      );
      final selection = OfficialHistorySelection(
        ownerAccountId: update.request.ownerAccountId,
        aiProfileId: update.request.aiProfileId,
        aiAccountId: update.request.aiAccountId,
        conversationId: update.request.conversationId,
        sourceCutoffSeq: mapping.sourceCutoffSeq,
        sourceRevision: mapping.sourceRevision,
        firstVisibleSeq: mapping.firstVisibleSeq,
        turns: <OfficialHistoryTurn>[sourceTurn],
        skippedIncomplete: 0,
        skippedUnpaired: 0,
        skippedInvisible: 0,
        skippedForeignSpeaker: 0,
        skippedEmpty: 0,
        skippedDuplicates: 0,
      );
      final records = officialSessionSourceRecords(selection);
      final merged = _insertSourcePair(
        sourceMap.sources,
        records[0],
        records[1],
      );
      if (merged == null) {
        applied.add(entry.key);
        continue;
      }
      var maxSeq = 0;
      for (final op in operations) {
        final receipt = ledger.receipts[op.operationKey];
        if (receipt != null && receipt.seq > maxSeq) maxSeq = receipt.seq;
      }
      final nextBoundary = update.boundary > mapping.expectedBoundary
          ? update.boundary
          : mapping.expectedBoundary;
      final nextCutoff = maxSeq + 1 > mapping.sourceCutoffSeq
          ? maxSeq + 1
          : mapping.sourceCutoffSeq;
      final nextMapping = mapping.copyWith(
        expectedBoundary: nextBoundary,
        sourceCutoffSeq: nextCutoff,
        updatedAtMs: now,
      );
      final nextSourceMap = OfficialSessionSourceMap(
        ownerAccountId: mapping.ownerAccountId,
        aiProfileId: mapping.aiProfileId,
        conversationId: mapping.conversationId,
        sources: List<OfficialSessionSourceRecord>.unmodifiable(merged),
        updatedAtMs: now,
      );
      try {
        await mapStore.commitCheckpoint(
          mapping: nextMapping,
          sourceMap: nextSourceMap,
          expectedCurrentGeneration: mapping.sessionGeneration,
        );
      } on OfficialSessionMappingConflict {
        final latest = mapStore.mappingFor(ledger.logicalKey);
        if (latest == null ||
            !latest.isActive ||
            latest.sessionId != update.request.sessionId ||
            latest.sessionGeneration != update.request.sessionGeneration) {
          applied.add(entry.key);
        }
        continue;
      } catch (_) {
        // Transient persistence failure: keep the update for the next
        // reconciliation (the receipts are already durable).
        continue;
      }
      applied.add(entry.key);
    }
    if (applied.isEmpty) return ledger;
    final nextUpdates = <String, OfficialTurnMappingUpdate>{
      ...ledger.mappingUpdates,
    }..removeWhere((key, _) => applied.contains(key));
    return ledgerStore.save(
      ledger.copyWith(mappingUpdates: nextUpdates, updatedAtMs: now),
    );
  }

  /// Attempts every owed driver acknowledgement (best effort, durable ticket).
  Future<OfficialTurnWritebackLedger> _attemptPendingAcks({
    required OfficialTurnWritebackStore ledgerStore,
    required OfficialTurnWritebackLedger ledger,
    required int now,
  }) async {
    if (ledger.pendingAcks.isEmpty) return ledger;
    final acks = <String>{...ledger.ackedTurnKeys};
    final pending = <String, OfficialTurnAckTicket>{...ledger.pendingAcks};
    var changed = false;
    for (final entry in List<MapEntry<String, OfficialTurnAckTicket>>.of(
      pending.entries,
    )) {
      OfficialTurnAckReceipt receipt;
      try {
        receipt = await turnDriver.acknowledgeTurn(
          account: entry.value.ownerAccountId,
          turnKey: entry.value.turnKey,
          sessionId: entry.value.sessionId,
          authGeneration: entry.value.authGeneration,
          sessionGeneration: entry.value.sessionGeneration,
        );
      } catch (_) {
        receipt = const OfficialTurnAckReceipt(
          accepted: false,
          errorCode: OfficialTurnDriverReason.runtimeUnavailable,
        );
      }
      if (receipt.accepted) {
        pending.remove(entry.key);
        acks.add(entry.key);
        changed = true;
      }
    }
    if (!changed) return ledger;
    return ledgerStore.save(
      ledger.copyWith(
        ackedTurnKeys: acks,
        pendingAcks: pending,
        updatedAtMs: now,
      ),
    );
  }

  // ------------------------------------------------------------------ helpers

  Future<T> _enqueue<T>(Future<T> Function() action) {
    if (_disposed) {
      return Future<T>.error(
        const R3Error(OfficialTurnWritebackReason.runtimeUnavailable),
      );
    }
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

  bool _localBindingValid(OfficialSessionMapping mapping) {
    if (localAgent.connectedOwnerAccountId != mapping.ownerAccountId) {
      return false;
    }
    final current = localAgent.activeBindingFor(
      mapping.ownerAccountId,
      mapping.aiAccountId,
    );
    final byGeneration = localAgent.bindingForGeneration(mapping.authGeneration);
    if (current == null ||
        !current.isActive ||
        byGeneration == null ||
        !byGeneration.isActive) {
      return false;
    }
    return current.authGeneration == mapping.authGeneration &&
        current.aiProfileId == mapping.aiProfileId &&
        current.personaVersion == mapping.personaVersion &&
        current.bindingDigest == mapping.bindingDigest &&
        current.evidence.conversationId == mapping.conversationId &&
        byGeneration.ownerAccountId == mapping.ownerAccountId &&
        byGeneration.aiAccountId == mapping.aiAccountId &&
        byGeneration.authGeneration == mapping.authGeneration;
  }

  /// Re-checks the authorization/binding state before a stored outbox request
  /// is retried. Old generation/revoked/shared-without-executor entries are
  /// never submitted again.
  bool _retryGateOk(
    OfficialTurnWritebackLedger ledger,
    OfficialWritebackRequest request,
    OfficialSessionMappingStore mapStore,
  ) {
    final owner = localAgent.connectedOwnerAccountId;
    if (owner == null || owner != request.ownerAccountId) return false;
    final mapping = mapStore.mappingFor(ledger.logicalKey);
    if (request.target == OfficialWritebackTarget.boundPrivateChat) {
      if (mapping == null || !mapping.isActive) return false;
      if (mapping.sessionId != request.sessionId ||
          mapping.sessionGeneration != request.sessionGeneration) {
        return false;
      }
      if (mapping.ownerAccountId != request.ownerAccountId ||
          mapping.aiProfileId != request.aiProfileId ||
          mapping.aiAccountId != request.aiAccountId ||
          mapping.conversationId != request.conversationId) {
        return false;
      }
      return _localBindingValid(mapping);
    }
    if (request.target == OfficialWritebackTarget.group ||
        request.target == OfficialWritebackTarget.external) {
      if (shareExecutor == null) return false;
    }
    if (mapping != null &&
        mapping.isActive &&
        mapping.sessionId == request.sessionId &&
        mapping.sessionGeneration == request.sessionGeneration) {
      if (!_localBindingValid(mapping)) return false;
      return mapping.authGeneration == request.authGeneration;
    }
    // Standalone share: the currently selected binding must still be the one
    // that authorized the share.
    final current = localAgent.activeBindingFor(
      request.ownerAccountId,
      request.aiAccountId,
    );
    final byGeneration = localAgent.bindingForGeneration(
      request.authGeneration,
    );
    if (current == null ||
        !current.isActive ||
        byGeneration == null ||
        !byGeneration.isActive) {
      return false;
    }
    return current.authGeneration == request.authGeneration &&
        current.aiProfileId == request.aiProfileId &&
        current.evidence.conversationId == request.conversationId;
  }

  /// Returns an error when the pending/unknown entries must not be submitted
  /// now (backoff, exhausted attempts, or the unknown reconcile-first stop).
  R3Error? _checkAttempts(
    OfficialTurnWritebackLedger ledger,
    List<String> operationKeys,
    int now,
  ) {
    final entries = operationKeys
        .map((key) => ledger.outbox[key])
        .whereType<OfficialTurnOutboxEntry>()
        .toList();
    if (entries.isEmpty) return null;
    final attempts = entries.map((e) => e.attempts).reduce(math.max);
    if (attempts == 0) return null;
    final kind = entries.any((e) => e.state == OfficialTurnOutboxState.unknown)
        ? OfficialWritebackFailureKind.unknown
        : OfficialWritebackFailureKind.transient;
    final decision = planOfficialWritebackRetry(attempts: attempts, kind: kind);
    if (!decision.retry) {
      return R3Error(
        decision.code ??
            (kind == OfficialWritebackFailureKind.unknown
                ? OfficialTurnWritebackReason.reconcileRequired
                : OfficialTurnWritebackReason.retryExhausted),
      );
    }
    final nextAt = entries
        .map((e) => e.nextAttemptAtMs ?? 0)
        .reduce(math.max);
    if (now < nextAt) {
      return const R3Error(OfficialTurnWritebackReason.retryBackoff);
    }
    return null;
  }

  /// Persists one failed submission attempt and returns the ledger plus the
  /// error to surface. Non-retryable kinds drop the outbox entries.
  Future<({OfficialTurnWritebackLedger ledger, R3Error error})>
  _recordSubmissionFailure({
    required OfficialTurnWritebackStore ledgerStore,
    required OfficialTurnWritebackLedger ledger,
    required List<String> operationKeys,
    required OfficialWritebackFailureKind kind,
    required String code,
    required int now,
  }) async {
    final entries = operationKeys
        .map((key) => ledger.outbox[key])
        .whereType<OfficialTurnOutboxEntry>()
        .toList();
    final attempts =
        (entries.isEmpty
            ? 0
            : entries.map((e) => e.attempts).reduce(math.max)) +
        1;
    switch (kind) {
      case OfficialWritebackFailureKind.permanent:
      case OfficialWritebackFailureKind.stale:
      case OfficialWritebackFailureKind.revoked:
        final updated = await ledgerStore.recordFailure(
          ledger,
          operationKeys,
          state: OfficialTurnOutboxState.pending,
          attempts: attempts,
          remove: true,
          lastErrorCode: code,
          nowMs: now,
        );
        return (ledger: updated, error: R3Error(code));
      case OfficialWritebackFailureKind.transient:
      case OfficialWritebackFailureKind.unknown:
        final decision = planOfficialWritebackRetry(
          attempts: attempts,
          kind: kind,
        );
        final int? nextAt = decision.retry
            ? now + (decision.delaySeconds ?? 0) * 1000
            : null;
        final updated = await ledgerStore.recordFailure(
          ledger,
          operationKeys,
          state: kind == OfficialWritebackFailureKind.unknown
              ? OfficialTurnOutboxState.unknown
              : OfficialTurnOutboxState.pending,
          attempts: attempts,
          nextAttemptAtMs: nextAt,
          lastErrorCode: decision.code ?? code,
          nowMs: now,
        );
        return (
          ledger: updated,
          error: R3Error(!decision.retry ? (decision.code ?? code) : code),
        );
    }
  }

  OfficialWritebackFailureKind _failureKindOf(Object error) {
    if (error is OfficialTurnTransportException) return error.kind;
    if (error is R3Error) {
      switch (error.code) {
        case OfficialTurnWritebackReason.conflict:
        case OfficialTurnWritebackReason.artifactVersionConflict:
        case 'invalid_request':
        case 'permanent_failure':
          return OfficialWritebackFailureKind.permanent;
        case OfficialTurnWritebackReason.staleGeneration:
        case 'stale':
          return OfficialWritebackFailureKind.stale;
        case OfficialTurnWritebackReason.revoked:
          return OfficialWritebackFailureKind.revoked;
        case OfficialTurnWritebackReason.unknown:
        case 'timeout':
          return OfficialWritebackFailureKind.unknown;
        case OfficialTurnWritebackReason.transient:
        case OfficialTurnWritebackReason.runtimeUnavailable:
        case 'unavailable':
          return OfficialWritebackFailureKind.transient;
        default:
          return OfficialWritebackFailureKind.unknown;
      }
    }
    if (error is TimeoutException) {
      return OfficialWritebackFailureKind.unknown;
    }
    return OfficialWritebackFailureKind.unknown;
  }

  String _failureCodeOf(Object error, OfficialWritebackFailureKind kind) {
    if (error is OfficialTurnTransportException) return error.code;
    if (error is R3Error) return error.code;
    if (error is TimeoutException) return 'timeout';
    return kind.wire;
  }

  Future<OfficialWritebackTurnReceipt> _deliverTurn({
    required OfficialWritebackRequest request,
    OfficialPreviewApproval? approval,
  }) {
    switch (request.target) {
      case OfficialWritebackTarget.boundPrivateChat:
      case OfficialWritebackTarget.privateShare:
        return transport.submitTurn(request);
      case OfficialWritebackTarget.group:
      case OfficialWritebackTarget.external:
        final executor = shareExecutor;
        if (executor == null || approval == null) {
          return Future<OfficialWritebackTurnReceipt>.error(
            const OfficialTurnTransportException(
              OfficialTurnWritebackReason.unsupportedCapability,
              OfficialWritebackFailureKind.permanent,
            ),
          );
        }
        return executor.deliver(request: request, approval: approval);
      case OfficialWritebackTarget.standalone:
        return Future<OfficialWritebackTurnReceipt>.error(
          const OfficialTurnTransportException(
            OfficialTurnWritebackReason.notBound,
            OfficialWritebackFailureKind.permanent,
          ),
        );
    }
  }

  /// Re-keys a host receipt to the client's stable operation key while keeping
  /// every host-assigned field (message id, seq, sentAt, AI attachment copy...).
  OfficialWritebackReceipt _rekeyReceipt(
    OfficialWritebackReceipt receipt,
    String operationKey,
  ) {
    if (receipt.operationKey == operationKey) return receipt;
    return OfficialWritebackReceipt(
      operationKey: operationKey,
      part: receipt.part,
      messageId: receipt.messageId,
      conversationId: receipt.conversationId,
      seq: receipt.seq,
      stableSourceId: receipt.stableSourceId,
      turnKey: receipt.turnKey,
      digest: receipt.digest,
      sentAt: receipt.sentAt,
      artifactId: receipt.artifactId,
      artifactVersion: receipt.artifactVersion,
      attachmentId: receipt.attachmentId,
      name: receipt.name,
      mime: receipt.mime,
      size: receipt.size,
      sha256: receipt.sha256,
      artifactState: receipt.artifactState,
      duplicate: receipt.duplicate,
    );
  }

  bool _receiptMatchesOperation(
    OfficialWritebackReceipt receipt,
    OfficialWritebackOperation operation,
    OfficialWritebackRequest request,
  ) {
    if (receipt.digest != operation.digest ||
        receipt.part != operation.part ||
        receipt.stableSourceId != operation.stableSourceId ||
        receipt.turnKey != request.turn.turnKey ||
        receipt.conversationId != request.conversationId) {
      return false;
    }
    if (operation.part == OfficialWritebackPart.artifact) {
      final artifact = operation.artifact;
      if (artifact == null ||
          receipt.artifactId != artifact.artifactId ||
          receipt.artifactVersion != artifact.version ||
          receipt.attachmentId == null) {
        return false;
      }
    }
    return true;
  }

  Future<OfficialTurnWritebackLedger> _dropOutbox(
    OfficialTurnWritebackStore ledgerStore,
    OfficialTurnWritebackLedger ledger,
    Iterable<OfficialWritebackOperation> operations,
    int now,
  ) async {
    final keys = operations
        .map((op) => op.operationKey)
        .where((key) => ledger.outbox.containsKey(key))
        .toList();
    if (keys.isEmpty) return ledger;
    return ledgerStore.recordFailure(
      ledger,
      keys,
      state: OfficialTurnOutboxState.pending,
      attempts: 0,
      remove: true,
      nowMs: now,
    );
  }

  List<OfficialWritebackOperation> _operationsFor(
    OfficialWritebackRequest request,
  ) => officialWritebackOperationsForTurn(
    ownerAccountId: request.ownerAccountId,
    aiProfileId: request.aiProfileId,
    conversationId: request.conversationId,
    target: request.target.wire,
    targetId: request.targetId,
    turn: request.turn,
  );

  TurnReceipt _turnReceipt(
    List<OfficialWritebackOperation> operations,
    OfficialTurnWritebackLedger ledger,
  ) {
    final messages = <String, String>{};
    final artifacts = <String, String>{};
    for (final op in operations) {
      final receipt = ledger.receipts[op.operationKey];
      if (receipt == null) continue;
      if (op.part == OfficialWritebackPart.artifact) {
        final artifactId = receipt.artifactId ?? op.artifact?.artifactId;
        final attachmentId = receipt.attachmentId;
        if (artifactId != null && attachmentId != null) {
          artifacts[artifactId] = attachmentId;
        }
      } else {
        messages[receipt.stableSourceId] = receipt.messageId;
      }
    }
    return TurnReceipt(
      messages: Map<String, String>.unmodifiable(messages),
      artifacts: Map<String, String>.unmodifiable(artifacts),
    );
  }

  Future<OfficialTurnWritebackLedger> _finalizeCommitted({
    required OfficialSessionMappingStore mapStore,
    required OfficialTurnWritebackStore ledgerStore,
    required OfficialTurnWritebackLedger ledger,
    required OfficialWritebackRequest request,
    required List<OfficialWritebackOperation> operations,
    required int boundary,
    required int now,
    bool addMetadata = true,
  }) async {
    var current = ledger;
    if (addMetadata) {
      final meta = _withCompletionMetadata(
        current,
        request,
        operations,
        boundary,
        now,
      );
      if (meta.changed) current = await ledgerStore.save(meta.ledger);
    }
    current = await _applyMappingUpdates(
      mapStore: mapStore,
      ledgerStore: ledgerStore,
      ledger: current,
      now: now,
    );
    current = await _attemptPendingAcks(
      ledgerStore: ledgerStore,
      ledger: current,
      now: now,
    );
    return current;
  }

  int? _outboxAuthGeneration(OfficialTurnWritebackLedger ledger) {
    for (final entry in ledger.outbox.values) {
      return entry.request.authGeneration;
    }
    return null;
  }

  OfficialWritebackPreview _buildPreview(
    OfficialWritebackRequest request, {
    required int now,
    required int ttlMs,
  }) {
    if (ttlMs < 1 || ttlMs > officialWritebackPreviewTtlMs) {
      throw const R3Error(OfficialTurnWritebackReason.invalidTarget);
    }
    try {
      return buildOfficialWritebackPreview(
        request: request,
        nowMs: now,
        ttlMs: ttlMs,
      );
    } on FormatException {
      throw const R3Error(OfficialTurnWritebackReason.invalidTarget);
    }
  }

  OfficialWritebackPreview _recomputePreview(
    OfficialWritebackRequest request,
    OfficialWritebackPreview preview,
  ) {
    final ttl = preview.expiresAtMs - preview.createdAtMs;
    if (ttl < 1 || ttl > officialWritebackPreviewTtlMs) {
      throw const R3Error(OfficialTurnWritebackReason.approvalInvalid);
    }
    try {
      return buildOfficialWritebackPreview(
        request: request,
        nowMs: preview.createdAtMs,
        ttlMs: ttl,
      );
    } on FormatException {
      throw const R3Error(OfficialTurnWritebackReason.approvalInvalid);
    }
  }

  bool _samePreview(
    OfficialWritebackPreview left,
    OfficialWritebackPreview right,
  ) {
    if (left.previewKey != right.previewKey ||
        left.target != right.target ||
        left.targetId != right.targetId ||
        left.contentDigest != right.contentDigest ||
        left.questionPreview != right.questionPreview ||
        left.questionTruncated != right.questionTruncated ||
        left.answerPreview != right.answerPreview ||
        left.answerTruncated != right.answerTruncated ||
        left.createdAtMs != right.createdAtMs ||
        left.expiresAtMs != right.expiresAtMs ||
        left.artifactSummaries.length != right.artifactSummaries.length) {
      return false;
    }
    for (var i = 0; i < left.artifactSummaries.length; i++) {
      if (left.artifactSummaries[i] != right.artifactSummaries[i]) {
        return false;
      }
    }
    return true;
  }

  /// Inserts a user/assistant source-record pair into the existing pair list
  /// ordered by user seq, keeping the previous pairs as an exact prefix of the
  /// new selection order. Returns null when the existing list is not pair-shaped.
  List<OfficialSessionSourceRecord>? _insertSourcePair(
    List<OfficialSessionSourceRecord> existing,
    OfficialSessionSourceRecord user,
    OfficialSessionSourceRecord assistant,
  ) {
    if (existing.length.isOdd) return null;
    final out = <OfficialSessionSourceRecord>[];
    var inserted = false;
    for (var i = 0; i < existing.length; i += 2) {
      if (!inserted && user.seq < existing[i].seq) {
        out
          ..add(user)
          ..add(assistant);
        inserted = true;
      }
      out
        ..add(existing[i])
        ..add(existing[i + 1]);
    }
    if (!inserted) {
      out
        ..add(user)
        ..add(assistant);
    }
    return out;
  }

  int? _parseSentAtMs(String sentAt) {
    final text = sentAt.trim();
    if (!RegExp(r'(Z|[+-]\d{2}:\d{2})$').hasMatch(text)) return null;
    final parsed = DateTime.tryParse(text);
    if (parsed == null) return null;
    return parsed.toUtc().millisecondsSinceEpoch;
  }
}
