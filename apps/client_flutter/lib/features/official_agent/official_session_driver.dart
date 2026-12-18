/// R3/G3b phone-local session driver boundary.
///
/// The private DSH Host implements these operations over the real session
/// store: inspect one session, create/persist it from a validated seed, attach
/// it to the workspace and retire it. The public repository ships:
///
///  * [OfficialSessionDriver] + strict receipt models (this file);
///  * [UnavailableOfficialSessionDriver] (honest failure, never fake success);
///  * the MethodChannel adapter `official_session_channel.dart` and the
///    Kotlin `OfficialRuntimeDriver` methods, where the private integration
///    injects the real implementation.
///
/// Every call carries `authGeneration` and `sessionGeneration`. A driver (or
/// the native coordinator in front of it) must reject a revoked/stale
/// generation with `stale_generation` or `revoked`, and must never execute a
/// tool or deliver current input while importing history.
library;

import 'package:jingyu_core/official_session.dart';

/// Stable driver error codes (unknown codes fall back to `runtime_unavailable`
/// at the caller). No message text, history content or persona text travels
/// through receipts or exceptions.
abstract final class OfficialSessionDriverReason {
  static const String engineNotRunning = 'engine_not_running';
  static const String accountMismatch = 'account_mismatch';
  static const String invalidSeed = 'invalid_seed';
  static const String staleGeneration = 'stale_generation';
  static const String revoked = 'revoked';
  static const String sessionConflict = 'session_conflict';
  static const String notFound = 'session_not_found';
  static const String runtimeUnavailable = 'runtime_unavailable';
  static const String attachFailed = 'attach_failed';

  static const Set<String> all = <String>{
    engineNotRunning,
    accountMismatch,
    invalidSeed,
    staleGeneration,
    revoked,
    sessionConflict,
    notFound,
    runtimeUnavailable,
    attachFailed,
  };
}

/// What the real store currently holds for one preallocated session ID.
final class OfficialSessionInspection {
  const OfficialSessionInspection({
    required this.exists,
    required this.persistedComplete,
    this.attached = false,
    this.workspaceReady = false,
    this.listed = false,
    this.followReady = false,
    this.firstScreenReady = false,
    this.eventCount,
    this.boundary,
    this.seedDigest,
    this.errorCode,
  });

  /// Session record exists in the DSH store (possibly only partially flushed).
  final bool exists;

  /// Every seed event is durably present and complete.
  final bool persistedComplete;

  /// Workspace membership has been persisted for this session.
  final bool attached;
  final bool workspaceReady;
  final bool listed;
  final bool followReady;
  final bool firstScreenReady;

  /// Durable event count / exclusive boundary when reported by the store.
  final int? eventCount;
  final int? boundary;
  final String? seedDigest;
  final String? errorCode;

  bool get fullyUsable =>
      exists &&
      persistedComplete &&
      attached &&
      workspaceReady &&
      listed &&
      followReady &&
      firstScreenReady;
}

final class OfficialSessionCreateReceipt {
  const OfficialSessionCreateReceipt({
    required this.accepted,
    required this.persisted,
    this.eventCount,
    this.boundary,
    this.seedDigest,
    this.errorCode,
  });

  final bool accepted;

  /// True only when the driver observed the durable flush. The preparer never
  /// trusts this alone: it re-inspects the session before attaching.
  final bool persisted;
  final int? eventCount;
  final int? boundary;
  final String? seedDigest;
  final String? errorCode;
}

final class OfficialSessionAttachReceipt {
  const OfficialSessionAttachReceipt({
    required this.accepted,
    this.workspaceReady = false,
    this.listed = false,
    this.followReady = false,
    this.firstScreenReady = false,
    this.errorCode,
  });

  final bool accepted;
  final bool workspaceReady;
  final bool listed;
  final bool followReady;
  final bool firstScreenReady;
  final String? errorCode;

  bool get fullyReady =>
      accepted && workspaceReady && listed && followReady && firstScreenReady;
}

final class OfficialSessionRetireReceipt {
  const OfficialSessionRetireReceipt({required this.accepted, this.errorCode});
  final bool accepted;
  final String? errorCode;
}

/// One prepared append: extra events added to an existing session. Returned by
/// drivers that support in-place append; when the driver does not support it,
/// [OfficialSessionAppendReceipt.supported] is false and PR2 must build a new
/// generation instead of pretending the old session was updated.
final class OfficialSessionAppendReceipt {
  const OfficialSessionAppendReceipt({
    required this.accepted,
    this.supported = true,
    this.boundary,
    this.seedDigest,
    this.errorCode,
  });

  final bool accepted;
  final bool supported;
  final int? boundary;
  final String? seedDigest;
  final String? errorCode;
}

/// Driver boundary implemented by the private DSH Host integration.
abstract interface class OfficialSessionDriver {
  Future<OfficialSessionInspection> inspectSession({
    required String account,
    required String sessionId,
    required int authGeneration,
    required int sessionGeneration,
  });

  Future<OfficialSessionCreateReceipt> createSeededSession({
    required String account,
    required String sessionId,
    required int authGeneration,
    required int sessionGeneration,
    required OfficialHistorySeed seed,
  });

  Future<OfficialSessionAttachReceipt> attachSession({
    required String account,
    required String sessionId,
    required int authGeneration,
    required int sessionGeneration,
    String? workspaceId,
  });

  Future<OfficialSessionRetireReceipt> retireSession({
    required String account,
    required String sessionId,
    required int authGeneration,
    required int sessionGeneration,
    required String reason,
  });

  /// Optional in-place append. Drivers without durable append support return
  /// `supported: false`; the caller must then create a new generation.
  Future<OfficialSessionAppendReceipt> appendSeededEvents({
    required String account,
    required String sessionId,
    required int authGeneration,
    required int sessionGeneration,
    required int expectedBoundary,
    required List<OfficialSeedEvent> events,
  });
}

/// Default driver: no private runtime is injected, so every operation fails
/// honestly with `runtime_unavailable`; nothing pretends to be persisted.
final class UnavailableOfficialSessionDriver implements OfficialSessionDriver {
  const UnavailableOfficialSessionDriver();

  @override
  Future<OfficialSessionInspection> inspectSession({
    required String account,
    required String sessionId,
    required int authGeneration,
    required int sessionGeneration,
  }) async => const OfficialSessionInspection(
    exists: false,
    persistedComplete: false,
    errorCode: OfficialSessionDriverReason.runtimeUnavailable,
  );

  @override
  Future<OfficialSessionCreateReceipt> createSeededSession({
    required String account,
    required String sessionId,
    required int authGeneration,
    required int sessionGeneration,
    required OfficialHistorySeed seed,
  }) async => const OfficialSessionCreateReceipt(
    accepted: false,
    persisted: false,
    errorCode: OfficialSessionDriverReason.runtimeUnavailable,
  );

  @override
  Future<OfficialSessionAttachReceipt> attachSession({
    required String account,
    required String sessionId,
    required int authGeneration,
    required int sessionGeneration,
    String? workspaceId,
  }) async => const OfficialSessionAttachReceipt(
    accepted: false,
    errorCode: OfficialSessionDriverReason.runtimeUnavailable,
  );

  @override
  Future<OfficialSessionRetireReceipt> retireSession({
    required String account,
    required String sessionId,
    required int authGeneration,
    required int sessionGeneration,
    required String reason,
  }) async => const OfficialSessionRetireReceipt(
    accepted: false,
    errorCode: OfficialSessionDriverReason.runtimeUnavailable,
  );

  @override
  Future<OfficialSessionAppendReceipt> appendSeededEvents({
    required String account,
    required String sessionId,
    required int authGeneration,
    required int sessionGeneration,
    required int expectedBoundary,
    required List<OfficialSeedEvent> events,
  }) async => const OfficialSessionAppendReceipt(
    accepted: false,
    supported: false,
    errorCode: OfficialSessionDriverReason.runtimeUnavailable,
  );
}
