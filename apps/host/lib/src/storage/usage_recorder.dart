/// Neutral usage-recording port for R3/T4 (shared path, no models/DB imports).
///
/// Adapters and gateways depend on this file only; the composition root injects
/// the implementation that owns SQLite, budget buckets and receipts. Keeping
/// the port free of `models/` and storage imports preserves the host module
/// import policy (no new cross-module edges).
///
/// Semantics (see docs/r3/t4/ledger.md):
/// * `reserve` must run in one write transaction that re-checks ownership,
///   replay/conflict by request digest and every applicable budget bucket
///   (`settled + outstanding holds + proven bound <= limit`).
/// * `claimDispatch` is the single conditional hand-off; only the caller whose
///   claim affects one row may start the outbound request.
/// * `applyReceipt` is idempotent per (attempt, evidence source, event id,
///   revision); a different payload for the same event is a conflict.
/// * `markUncertain` freezes the unverified remainder on the original request
///   day; `confirmNoCharge` releases it only with an explicit proof.
library;

import 'package:jingyu_core/jingyu_core.dart';

/// Reason code a recorder returns when it intentionally does not meter this
/// attempt (for example an install without a complete budget configuration).
///
/// Callers must treat it as "not metered": chat / agent / image generation
/// then fall back to their legacy `UsageMeter` path (which still enforces
/// "budget configuration required"), and media paths simply proceed without
/// recording. It must never be treated as an acquired reservation.
const String usageNotMeteredReason = 'notMetered';


/// One metered item's provable upper bound, produced by the adapter that
/// builds the final outbound request. A null [maxQuantity] means the bound is
/// not provable; callers must never substitute a guess.
final class UsageBound {
  const UsageBound({
    required this.itemKey,
    required this.metric,
    required this.unit,
    required this.proofKind,
    required this.proofVersion,
    this.maxQuantity,
  });

  /// Stable key inside one attempt (e.g. `input_tokens`, `tts_characters`).
  final String itemKey;

  /// What is measured (`tokens`, `images`, `audio_ms`, `characters`, ...).
  final String metric;

  /// Native unit of [metric]; never a converted budget unit.
  final String unit;

  /// Proven maximum quantity for this item, or null when unavailable.
  final BigInt? maxQuantity;

  /// How the bound was proven (`request_bytes`, `text_runes`, `pcm_frames`,
  /// `provider_cap`, `unbounded`).
  final String proofKind;

  /// Version of the proof rule, so a later rule change cannot rewrite history.
  final String proofVersion;
}

/// Trusted identity of one real outbound attempt. Every field is derived by
/// the host from authenticated context and the frozen request, never from an
/// HTTP body.
final class UsageAttemptContext {
  const UsageAttemptContext({
    required this.requestId,
    required this.requestDigest,
    required this.digestVersion,
    required this.capability,
    required this.budgetLayer,
    required this.origin,
    required this.executor,
    required this.backend,
    required this.startedAtUtc,
    this.allowDegradedLayer = false,
    this.taskId,
    this.rootTaskId,
    this.stepId,
    this.attemptNo,
    this.providerRef,
    this.modelRef,
    this.policyRev,
  });

  /// Actual attempt identity; unique per (owner, AI).
  final String requestId;

  /// Digest of the frozen request content; same id + different digest is a
  /// conflict, never a replay.
  final String requestDigest;
  final String digestVersion;

  /// `ProviderCapability.name`.
  final String capability;

  /// `BudgetLayer.name` (`b0Life` … `b4Maintenance`); agent runs use
  /// `origin: 'agent'` plus the parent task budget.
  final String budgetLayer;

  /// `owner` / `agent` / `proactive` / `group` / `call` / `room` / `preview`.
  final String origin;

  /// `host` or `android`.
  final String executor;

  /// `cloud`, `hostLocal` or `deviceLocal`.
  final String backend;

  /// First admission instant (UTC ISO 8601); fixes the original budget day.
  final String startedAtUtc;

  /// Trusted gateway policy: a degraded layer may still serve this request
  /// (for example B2 owner private chat). It can never override daily,
  /// capability or unknown-usage hard stops.
  final bool allowDegradedLayer;

  final String? taskId;
  final String? rootTaskId;
  final String? stepId;
  final int? attemptNo;
  final String? providerRef;
  final String? modelRef;
  final String? policyRev;
}

/// One measured item of a receipt. A null [actual] means unknown and must
/// never be written as zero.
final class UsageMeasuredItem {
  const UsageMeasuredItem({
    required this.itemKey,
    required this.metric,
    required this.unit,
    this.actual,
    this.source,
    this.confidence,
    this.currency,
    this.tariffVersion,
    this.conversionVersion,
    this.roundingRule,
    this.status,
  });

  final String itemKey;
  final String metric;
  final String unit;

  /// Measured quantity; null = unknown (keep the hold, do not settle zero).
  final BigInt? actual;

  /// `provider_receipt`, `request_fact`, `device`, `estimate`.
  final String? source;

  /// `exact`, `derived`, `estimate`, `unknown`.
  final String? confidence;

  /// ISO currency of a monetary item; amounts are integer micro-units.
  final String? currency;
  final String? tariffVersion;
  final String? conversionVersion;
  final String? roundingRule;

  /// `known`, `unknown`, `notApplicable`.
  final String? status;
}

/// Evidence returned by an adapter or gateway for one attempt.
final class UsageEvidence {
  const UsageEvidence({
    required this.items,
    required this.finality,
    this.evidenceSource = 'adapter',
    this.eventId,
    this.revision = 1,
    this.payloadDigest,
    this.providerRequestRef,
    this.noChargeProof,
  });

  final List<UsageMeasuredItem> items;

  /// `final`, `partial` or `unknown`.
  final String finality;

  /// Where the evidence came from (`adapter`, `provider_bill`, `device`).
  final String evidenceSource;

  /// Provider event / bill line id; required for idempotent replays.
  final String? eventId;
  final int revision;
  final String? payloadDigest;

  /// Provider-side request reference, kept for later reconciliation.
  final String? providerRequestRef;

  /// Non-null only when there is explicit proof that nothing was charged.
  final String? noChargeProof;
}

/// Outcome of `reserve` / `claimDispatch`.
final class UsageReservation {
  const UsageReservation({
    required this.requestId,
    required this.revision,
    required this.acquired,
    required this.state,
    this.reason,
  });

  final String requestId;
  final int revision;

  /// True only for the single caller that may dispatch.
  final bool acquired;

  /// `reserved`, `settled`, `noCharge` or `pendingReview`.
  final String state;

  /// Fixed reason code when the attempt is not dispatchable.
  final String? reason;
}

/// Port implemented in the composition root.
abstract interface class UsageRecorder {
  /// Reserve every applicable bucket for [context] with the proven [bounds].
  /// A budget denial returns `FailureCode.budgetExhausted`; an unprovable
  /// bound that a hard limit depends on returns `FailureCode.unavailable`
  /// with `details['reason'] == 'boundUnavailable'`.
  Future<Result<UsageReservation>> reserve(
    UsageAttemptContext context,
    List<UsageBound> bounds,
  );

  /// Conditional hand-off; only the caller whose claim affects one row gets
  /// `acquired: true`.
  Future<Result<UsageReservation>> claimDispatch(
    String requestId, {
    required int expectedRevision,
  });

  /// Idempotent receipt application on the original request day.
  Future<Result<void>> applyReceipt(String requestId, UsageEvidence evidence);

  /// Freeze the unverified remainder after an uncertain outcome.
  Future<Result<void>> markUncertain(
    String requestId, {
    required String reason,
  });

  /// Release the hold with explicit no-charge proof.
  Future<Result<void>> confirmNoCharge(
    String requestId, {
    required String reason,
    String? proofRef,
  });
}

/// Recorder used when metering is intentionally not applicable (for example
/// an entry point with no AI attribution). It never invents usage.
final class NoopUsageRecorder implements UsageRecorder {
  const NoopUsageRecorder();

  @override
  Future<Result<UsageReservation>> reserve(
    UsageAttemptContext context,
    List<UsageBound> bounds,
  ) async => Ok(
    UsageReservation(
      requestId: context.requestId,
      revision: 0,
      acquired: true,
      state: 'reserved',
      reason: usageNotMeteredReason,
    ),
  );

  @override
  Future<Result<UsageReservation>> claimDispatch(
    String requestId, {
    required int expectedRevision,
  }) async => Ok(
    UsageReservation(
      requestId: requestId,
      revision: 0,
      acquired: true,
      state: 'reserved',
      reason: usageNotMeteredReason,
    ),
  );

  @override
  Future<Result<void>> applyReceipt(
    String requestId,
    UsageEvidence evidence,
  ) async => const Ok(null);

  @override
  Future<Result<void>> markUncertain(
    String requestId, {
    required String reason,
  }) async => const Ok(null);

  @override
  Future<Result<void>> confirmNoCharge(
    String requestId, {
    required String reason,
    String? proofRef,
  }) async => const Ok(null);
}
