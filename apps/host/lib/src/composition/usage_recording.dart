/// Composition root for the R3/T4 usage-recording port.
///
/// Callers (model gateway, image generation, agent proxy, media adapters) only
/// depend on `storage/usage_recorder.dart`; this factory decides whether the
/// owner/AI has a complete budget configuration. Unconfigured installations
/// keep their previous behaviour through [NoopUsageRecorder] (the caller then
/// keeps its legacy metering path). Once a complete budget exists, the real
/// accounting service owns admission, holds, receipts and the legacy
/// `usage_ledger` projection for every new attempt.
library;

import 'package:jingyu_core/jingyu_core.dart';

import '../models/budget_configuration.dart';
import '../models/usage_accounting.dart';
import '../storage/database.dart';
import '../storage/usage_recorder.dart';

/// Build the recorder for one owner/AI pair. Synchronous and safe to call per
/// attempt: the complete-budget probe is performed lazily on first use.
UsageRecorder usageRecorderFor({
  required Database db,
  required Clock clock,
  required String ownerId,
  required AiId ai,
}) => _LazyUsageRecorder(db: db, clock: clock, ownerId: ownerId, ai: ai);

/// Async variant for composition wiring that must choose between the metered
/// path and the legacy path *before* calling a gateway. Returns `null` when
/// the owner/AI has no complete budget configuration (caller keeps the legacy
/// UsageMeter/direct-SQL path); returns a real recorder when metering applies
/// (and for ownership failures, so the metered path fails closed with
/// `notFound` instead of recording unmetered usage).
Future<UsageRecorder?> usageRecorderOrNullFor({
  required Database db,
  required Clock clock,
  required String ownerId,
  required AiId ai,
}) async {
  final config = await BudgetConfiguration.forOwner(
    ownerId: ownerId,
    db: db,
    clock: clock,
  ).get(ai);
  if (config.isOk) {
    return _PortRecorder(
      UsageAccounting.forOwner(
        ownerId: ownerId,
        ai: ai,
        db: db,
        clock: clock,
      ),
    );
  }
  if (config.failureOrNull?.details['configurationRequired'] == true) {
    return null;
  }
  return _PortRecorder(
    UsageAccounting.forOwner(
      ownerId: ownerId,
      ai: ai,
      db: db,
      clock: clock,
    ),
  );
}

final class _LazyUsageRecorder implements UsageRecorder {
  _LazyUsageRecorder({
    required Database db,
    required Clock clock,
    required String ownerId,
    required AiId ai,
  }) : _db = db,
       _clock = clock,
       _ownerId = ownerId,
       _ai = ai;

  final Database _db;
  final Clock _clock;
  final String _ownerId;
  final AiId _ai;
  Future<UsageRecorder>? _delegate;

  Future<UsageRecorder> _resolve() => _delegate ??= _resolveNow();

  Future<UsageRecorder> _resolveNow() async {
    final resolved = await usageRecorderOrNullFor(
      db: _db,
      clock: _clock,
      ownerId: _ownerId,
      ai: _ai,
    );
    // No complete budget configuration: keep the legacy path unmetered by
    // this service. Callers that must choose before dispatch use
    // `usageRecorderOrNullFor` directly.
    return resolved ?? const NoopUsageRecorder();
  }

  @override
  Future<Result<UsageReservation>> reserve(
    UsageAttemptContext context,
    List<UsageBound> bounds,
  ) async => (await _resolve()).reserve(context, bounds);

  @override
  Future<Result<UsageReservation>> claimDispatch(
    String requestId, {
    required int expectedRevision,
  }) async => (await _resolve()).claimDispatch(
    requestId,
    expectedRevision: expectedRevision,
  );

  @override
  Future<Result<void>> applyReceipt(
    String requestId,
    UsageEvidence evidence,
  ) async => (await _resolve()).applyReceipt(requestId, evidence);

  @override
  Future<Result<void>> markUncertain(
    String requestId, {
    required String reason,
  }) async => (await _resolve()).markUncertain(requestId, reason: reason);

  @override
  Future<Result<void>> confirmNoCharge(
    String requestId, {
    required String reason,
    String? proofRef,
  }) async => (await _resolve()).confirmNoCharge(
    requestId,
    reason: reason,
    proofRef: proofRef,
  );
}

final class _PortRecorder implements UsageRecorder {
  const _PortRecorder(this._accounting);

  final UsageAccounting _accounting;

  @override
  Future<Result<UsageReservation>> reserve(
    UsageAttemptContext context,
    List<UsageBound> bounds,
  ) => _accounting.reserve(context, bounds);

  @override
  Future<Result<UsageReservation>> claimDispatch(
    String requestId, {
    required int expectedRevision,
  }) => _accounting.claimDispatch(requestId, expectedRevision: expectedRevision);

  @override
  Future<Result<void>> applyReceipt(
    String requestId,
    UsageEvidence evidence,
  ) => _accounting.applyReceipt(requestId, evidence);

  @override
  Future<Result<void>> markUncertain(
    String requestId, {
    required String reason,
  }) => _accounting.markUncertain(requestId, reason: reason);

  @override
  Future<Result<void>> confirmNoCharge(
    String requestId, {
    required String reason,
    String? proofRef,
  }) => _accounting.confirmNoCharge(
    requestId,
    reason: reason,
    proofRef: proofRef,
  );
}
