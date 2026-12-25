/// R3/G7 PR2 — client-side view of the host execution-right lease.
///
/// Pure Dart (no Flutter/platform imports) so every rule is unit-testable.
/// The client never grants execution rights: it reads the lease snapshot from
/// the host (`/api/v1/agent-execution/lease`), keeps the generation it claimed
/// under and fails closed whenever the snapshot shows the right moved away —
/// a handover, a revoke or a restore barrier. Unknown/unprovisioned leases
/// keep the pre-PR2 behaviour (the host only enforces provisioned leases).
library;

/// Who currently holds the execution right for one logical (owner, ai) pair.
enum OfficialExecutionHolderKind {
  device('device'),
  remoteHost('remote_host'),
  none('none');

  const OfficialExecutionHolderKind(this.wire);

  final String wire;

  static OfficialExecutionHolderKind? tryParse(Object? value) {
    for (final kind in values) {
      if (kind.wire == value) return kind;
    }
    return null;
  }
}

/// Lease state names, mirroring the host `agent_execution_leases.state` CHECK.
abstract final class OfficialExecutionLeaseStates {
  static const String active = 'active';
  static const String frozen = 'frozen';
  static const String handoverPending = 'handover_pending';
  static const String readOnly = 'read_only';

  static const Set<String> all = {
    active,
    frozen,
    handoverPending,
    readOnly,
  };
}

/// One lease snapshot as returned by the host route.
final class OfficialExecutionLeaseSnapshot {
  const OfficialExecutionLeaseSnapshot({
    required this.ownerId,
    required this.aiId,
    required this.holderKind,
    required this.holderId,
    required this.generation,
    required this.state,
    required this.updatedAtMs,
  });

  final String ownerId;
  final String aiId;
  final OfficialExecutionHolderKind holderKind;
  final String? holderId;
  final int generation;
  final String state;
  final int updatedAtMs;

  /// True when the given holder still owns the right at this generation.
  bool heldBy(String holderId) =>
      state == OfficialExecutionLeaseStates.active &&
      holderKind != OfficialExecutionHolderKind.none &&
      this.holderId == holderId;

  Map<String, Object?> toJson() => <String, Object?>{
    'ownerId': ownerId,
    'aiId': aiId,
    'holderKind': holderKind.wire,
    'holderId': holderId,
    'generation': generation,
    'state': state,
    'updatedAtMs': updatedAtMs,
  };

  factory OfficialExecutionLeaseSnapshot.fromJson(Object? raw) {
    if (raw is! Map) {
      throw const FormatException('lease_not_object');
    }
    final json = raw.cast<String, Object?>();
    final ownerId = json['ownerId'];
    final aiId = json['aiId'];
    final holderKind = OfficialExecutionHolderKind.tryParse(json['holderKind']);
    final generation = json['generation'];
    final state = json['state'];
    final updatedAtMs = json['updatedAtMs'];
    if (ownerId is! String ||
        ownerId.isEmpty ||
        aiId is! String ||
        aiId.isEmpty ||
        holderKind == null ||
        generation is! int ||
        generation < 1 ||
        state is! String ||
        !OfficialExecutionLeaseStates.all.contains(state) ||
        updatedAtMs is! int ||
        updatedAtMs < 0) {
      throw const FormatException('lease_fields');
    }
    final holderId = json['holderId'];
    if (holderId != null && holderId is! String) {
      throw const FormatException('lease_fields');
    }
    return OfficialExecutionLeaseSnapshot(
      ownerId: ownerId,
      aiId: aiId,
      holderKind: holderKind,
      holderId: holderId as String?,
      generation: generation,
      state: state,
      updatedAtMs: updatedAtMs,
    );
  }
}

/// Transport port for reading the lease. The real implementation wraps the
/// host HTTP route; tests inject fakes. Returns null when the host has no
/// lease for this (owner, ai) (unprovisioned).
typedef OfficialExecutionLeaseReader =
    Future<OfficialExecutionLeaseSnapshot?> Function({
      required String ownerId,
      required String aiId,
    });

/// Why the client refuses to hand work to a runtime under this lease.
enum OfficialExecutionLeaseRejection {
  /// The lease is frozen / read-only / handover_pending: no new claims.
  notActive,

  /// The right is held by another side at this generation.
  holderMismatch,

  /// The caller's recorded generation is stale (handover happened).
  generationStale,
}

/// Decision of the client-side execution-lease gate.
final class OfficialExecutionLeaseDecision {
  const OfficialExecutionLeaseDecision.allowed(this.snapshot)
    : rejection = null;

  const OfficialExecutionLeaseDecision.rejected(this.rejection, this.snapshot);

  final OfficialExecutionLeaseSnapshot? snapshot;
  final OfficialExecutionLeaseRejection? rejection;

  bool get allowed => rejection == null;
}

/// Client-side fence over [OfficialExecutionLeaseSnapshot]s.
///
/// Rules (fail closed):
/// * unprovisioned (null snapshot) → allowed, pre-PR2 behaviour;
/// * state != active → refused;
/// * a holder id is present and differs from the caller → refused;
/// * the caller's recorded generation differs from the snapshot's → refused
///   (lower = restore from an older snapshot, higher = handed away; both mean
///   the recorded claim must never resume).
abstract final class OfficialExecutionLeaseGate {
  static OfficialExecutionLeaseDecision evaluate({
    required OfficialExecutionLeaseSnapshot? snapshot,
    required String holderId,
    required int recordedGeneration,
  }) {
    if (snapshot == null) {
      return const OfficialExecutionLeaseDecision.allowed(null);
    }
    if (snapshot.state != OfficialExecutionLeaseStates.active) {
      return OfficialExecutionLeaseDecision.rejected(
        OfficialExecutionLeaseRejection.notActive,
        snapshot,
      );
    }
    final holder = snapshot.holderId;
    if (holder != null &&
        holder.isNotEmpty &&
        snapshot.holderKind != OfficialExecutionHolderKind.none &&
        holder != holderId) {
      return OfficialExecutionLeaseDecision.rejected(
        OfficialExecutionLeaseRejection.holderMismatch,
        snapshot,
      );
    }
    if (snapshot.generation != recordedGeneration) {
      return OfficialExecutionLeaseDecision.rejected(
        OfficialExecutionLeaseRejection.generationStale,
        snapshot,
      );
    }
    return OfficialExecutionLeaseDecision.allowed(snapshot);
  }
}
