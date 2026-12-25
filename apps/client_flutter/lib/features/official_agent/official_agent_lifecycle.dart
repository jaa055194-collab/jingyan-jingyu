/// R3/G7 PR1: identity invalidation orchestration for the official agent.
///
/// On **logout**, **account switch**, **AI revoke** and **account/profile
/// deletion**, [OfficialAgentLifecycle] performs every invalidation step in a
/// deterministic order and reports exactly what happened:
///
/// 1. the local material bindings of the owner retire (existing
///    `LocalAgentMaterialStore.retireOwner` / `retireActive`);
/// 2. the real mapping store is fenced (`invalidateForLogout` / `invalidateForRevoke`
///    / `invalidateForDelete`) — every live mapping becomes `revoked` with
///    tombstones kept, so a late writer can never resurrect an old generation;
/// 3. the returned controlled-cache keys are passed to the caller's cache
///    clear callback (recent views, search index, material sync, official web
///    cache, session handles; + `sourceMaps` on delete);
/// 4. the G5 resume offer/permit is dropped
///    (`OfficialTaskRecoveryCoordinator.invalidateIdentity`) and on-device task
///    checkpoints are purged (`OfficialTaskCheckpointPort.purgeTaskCheckpoints`);
/// 5. unresolved external operations are cleared from the read-only registry;
/// 6. writeback outbox/ledgers are cleared (`OfficialTurnWritebackStore.clear`);
/// 7. the private runtime's owner binding is revoked (injected callback).
///
/// Every step is best-effort and recorded in the structured result; a failing
/// step never silently "succeeds" and never stops the remaining invalidation.
/// No execution right is ever handed over and no new runtime generation is
/// started here. The private DSH runtime's data-root purge is the private
/// driver's responsibility ([OfficialDataIsolationDriver.purgeIdentity]) and is
/// UNVERIFIED until that driver exists.
library;

import 'official_local_material.dart';
import 'official_migration_restore.dart' show OfficialUnresolvedOperationStore;
import 'official_session_mapping.dart';
import 'official_task_recovery.dart';

/// Identity invalidation operation kinds.
enum OfficialAgentIdentityOperation { logout, switchAccount, revoke, delete }

/// Structured result of one invalidation run. Counts/ids only, no content.
final class OfficialAgentInvalidationResult {
  const OfficialAgentInvalidationResult({
    required this.operation,
    required this.ownerAccountId,
    required this.invalidatedMappings,
    required this.tombstonesKept,
    required this.cacheKeys,
    required this.resumeInvalidated,
    required this.unresolvedRemoved,
    required this.materialRetired,
    required this.steps,
    this.aiProfileId,
  });

  final OfficialAgentIdentityOperation operation;
  final String ownerAccountId;
  final String? aiProfileId;
  final int invalidatedMappings;
  final int tombstonesKept;
  final List<String> cacheKeys;
  final bool resumeInvalidated;
  final int unresolvedRemoved;

  /// Number of local material bindings retired/revoked (0 when no material
  /// ledger is provided).
  final int materialRetired;

  /// Per-step outcome: `{step, ok, detail?}`. `detail` is a safe reason when a
  /// step could not be completed (unavailable port, revoked state, failure).
  final List<Map<String, Object?>> steps;

  bool get allSucceeded =>
      steps.every((step) => step['ok'] == true);

  Map<String, Object?> toJson() => <String, Object?>{
    'operation': operation.name,
    'ownerAccountId': ownerAccountId,
    if (aiProfileId != null) 'aiProfileId': aiProfileId,
    'invalidatedMappings': invalidatedMappings,
    'tombstonesKept': tombstonesKept,
    'cacheKeys': cacheKeys,
    'resumeInvalidated': resumeInvalidated,
    'unresolvedRemoved': unresolvedRemoved,
    'materialRetired': materialRetired,
    'steps': steps,
  };
}

/// Lifecycle coordinator. Construct it with the real stores/bridges; every
/// platform/runtime edge is optional and reported in [steps] when unavailable.
final class OfficialAgentLifecycle {
  OfficialAgentLifecycle({
    required this.mappingStore,
    this.taskRecovery,
    this.checkpointPort,
    this.unresolvedOperationStore,
    this.clearCaches,
    this.clearWriteback,
    this.materialStore,
    this.revokeRuntime,
    int Function()? clock,
  }) : _clock = clock ?? (() => DateTime.now().millisecondsSinceEpoch);

  /// Real mapping store (`ClientPersistenceOfficialSessionMappingPersistence`).
  final OfficialSessionMappingStore mappingStore;

  /// G5 coordinator (`invalidateIdentity` drops offer + permit + rows).
  final OfficialTaskRecoveryCoordinator? taskRecovery;

  /// Checkpoint port (`MethodChannelOfficialTaskRecoveryBridge`).
  final OfficialTaskCheckpointPort? checkpointPort;

  /// Read-only unresolved-operation registry (cleared on logout/switch/delete).
  final OfficialUnresolvedOperationStore? unresolvedOperationStore;

  /// Clears controlled caches for the returned cache keys (recent views,
  /// search index, material sync, official web cache, session handles,
  /// sourceMaps on delete).
  final Future<void> Function(List<String> cacheKeys)? clearCaches;

  /// Clears writeback outbox/ledgers (`OfficialTurnWritebackStore.clear`).
  final Future<void> Function()? clearWriteback;

  /// Local material ledger; the owner's active bindings retire on every
  /// operation (revoke retires only the AI's bindings).
  final LocalAgentMaterialStore? materialStore;

  /// Revokes the owner on the private runtime (`revokeAccount`).
  final Future<void> Function(String ownerAccountId)? revokeRuntime;

  final int Function() _clock;

  /// Logout / account switch of [ownerAccountId]. Checkpoints, unresolved
  /// operations and the material ledger are purged for that owner; mappings
  /// are fenced with tombstones kept.
  Future<OfficialAgentInvalidationResult> logout({
    required String ownerAccountId,
    OfficialAgentIdentityOperation operation = OfficialAgentIdentityOperation.logout,
  }) => _run(
    operation: operation,
    ownerAccountId: ownerAccountId,
    aiProfileId: null,
  );

  /// Account switch: same invalidation as logout, reported as `switchAccount`.
  Future<OfficialAgentInvalidationResult> switchAccount({
    required String previousOwnerAccountId,
  }) => logout(
    ownerAccountId: previousOwnerAccountId,
    operation: OfficialAgentIdentityOperation.switchAccount,
  );

  /// Revoke one AI of [ownerAccountId]. Only that AI's mappings/bindings are
  /// invalidated and only that AI's checkpoints (if the native ledger carries
  /// an AI attribution) are purged. Unresolved external operations of other
  /// AIs are untouched.
  Future<OfficialAgentInvalidationResult> revoke({
    required String ownerAccountId,
    required String aiProfileId,
  }) => _run(
    operation: OfficialAgentIdentityOperation.revoke,
    ownerAccountId: ownerAccountId,
    aiProfileId: aiProfileId,
  );

  /// Delete the account/local profile: everything is invalidated, source maps
  /// are dropped and the unresolved registry is cleared. Tombstones remain.
  Future<OfficialAgentInvalidationResult> delete({
    required String ownerAccountId,
  }) => _run(
    operation: OfficialAgentIdentityOperation.delete,
    ownerAccountId: ownerAccountId,
    aiProfileId: null,
  );

  Future<OfficialAgentInvalidationResult> _run({
    required OfficialAgentIdentityOperation operation,
    required String ownerAccountId,
    required String? aiProfileId,
  }) async {
    if (ownerAccountId.trim().isEmpty) {
      throw const FormatException('ownerAccountId must not be empty');
    }
    if (operation == OfficialAgentIdentityOperation.revoke &&
        (aiProfileId == null || aiProfileId.trim().isEmpty)) {
      throw const FormatException('aiProfileId must not be empty');
    }
    final now = _clock();
    final steps = <Map<String, Object?>>[];
    void step(String name, bool ok, [String? detail]) {
      steps.add(<String, Object?>{
        'step': name,
        'ok': ok,
        'detail': ?detail,
      });
    }

    // 1. Local material bindings retire (never another owner's).
    var retired = 0;
    final ledger = materialStore;
    if (ledger != null) {
      try {
        if (aiProfileId != null) {
          for (final binding in ledger.activeBindingsForOwner(ownerAccountId)) {
            if (binding.aiProfileId != aiProfileId) continue;
            if (ledger.retireActive(
              ownerAccountId,
              binding.aiAccountId,
              reason: LocalAgentRetireReason.revoked,
              nowMs: now,
            )) {
              retired++;
            }
          }
        } else {
          retired = ledger.retireOwner(
            ownerAccountId,
            reason: operation == OfficialAgentIdentityOperation.delete
                ? LocalAgentRetireReason.revoked
                : LocalAgentRetireReason.ownerChanged,
            nowMs: now,
          );
        }
        await ledger.flush();
        step('material', true, 'retired=$retired');
      } catch (_) {
        step('material', false, 'retire_failed');
      }
    } else {
      step('material', true, 'no_ledger');
    }

    // 2. Mapping store fence (tombstones kept; late writers fenced).
    var invalidated = 0;
    var tombstones = 0;
    var cacheKeys = const <String>[];
    try {
      final OfficialMappingInvalidation invalidation;
      if (operation == OfficialAgentIdentityOperation.delete) {
        invalidation = await mappingStore.invalidateForDelete(
          ownerAccountId,
          nowMs: now,
        );
      } else if (aiProfileId != null) {
        invalidation = await mappingStore.invalidateForRevoke(
          ownerAccountId: ownerAccountId,
          aiProfileId: aiProfileId,
          nowMs: now,
        );
      } else {
        invalidation = await mappingStore.invalidateForLogout(
          ownerAccountId,
          nowMs: now,
        );
      }
      invalidated = invalidation.invalidatedMappings;
      tombstones = invalidation.tombstonesKept;
      cacheKeys = invalidation.cacheKeys;
      step('mappings', true, 'invalidated=$invalidated');
    } catch (_) {
      step('mappings', false, 'invalidate_failed');
    }

    // 3. Controlled caches (reported keys; the caller clears them).
    if (clearCaches != null) {
      try {
        await clearCaches!(cacheKeys);
        step('caches', true);
      } catch (_) {
        step('caches', false, 'clear_failed');
      }
    } else {
      step('caches', true, 'not_wired');
    }

    // 4. Resume gate + on-device checkpoints.
    var resumeInvalidated = false;
    if (taskRecovery != null) {
      try {
        await taskRecovery!.invalidateIdentity();
        resumeInvalidated = true;
        step('resume', true);
      } catch (_) {
        step('resume', false, 'invalidate_failed');
      }
    } else {
      step('resume', true, 'not_wired');
    }
    if (checkpointPort != null) {
      try {
        await checkpointPort!.purgeTaskCheckpoints(
          ownerAccountId: ownerAccountId,
          aiProfileId: aiProfileId,
        );
        step('checkpoints', true);
      } catch (_) {
        step('checkpoints', false, 'purge_failed');
      }
    } else {
      step('checkpoints', true, 'not_wired');
    }

    // 5. Unresolved operations: dropped for the whole owner (delete/logout/
    // switch), scoped by the stable operationKey owner prefix so another
    // owner's evidence is never wiped. On a single-AI revoke they are kept as
    // read-only evidence: the original external action may still have run and
    // must stay verifiable.
    var unresolvedRemoved = 0;
    final unresolved = unresolvedOperationStore;
    if (unresolved != null) {
      try {
        if (operation == OfficialAgentIdentityOperation.revoke) {
          step('unresolved', true, 'kept_read_only');
        } else {
          unresolvedRemoved = await unresolved.removeWhere(
            (record) => record.operationKey.startsWith('$ownerAccountId|'),
          );
          step('unresolved', true, 'removed=$unresolvedRemoved');
        }
      } catch (_) {
        step('unresolved', false, 'clear_failed');
      }
    } else {
      step('unresolved', true, 'not_wired');
    }

    // 6. Writeback outbox/ledgers (no old identity may deliver afterwards).
    if (clearWriteback != null) {
      try {
        await clearWriteback!();
        step('writeback', true);
      } catch (_) {
        step('writeback', false, 'clear_failed');
      }
    } else {
      step('writeback', true, 'not_wired');
    }

    // 7. Private runtime owner revocation (cancel tasks, purge binding).
    if (revokeRuntime != null) {
      try {
        await revokeRuntime!(ownerAccountId);
        step('runtime', true);
      } catch (_) {
        step('runtime', false, 'revoke_failed');
      }
    } else {
      step('runtime', true, 'not_wired');
    }

    return OfficialAgentInvalidationResult(
      operation: operation,
      ownerAccountId: ownerAccountId,
      aiProfileId: aiProfileId,
      invalidatedMappings: invalidated,
      tombstonesKept: tombstones,
      cacheKeys: List<String>.unmodifiable(cacheKeys),
      resumeInvalidated: resumeInvalidated,
      unresolvedRemoved: unresolvedRemoved,
      materialRetired: retired,
      steps: List<Map<String, Object?>>.unmodifiable(steps),
    );
  }
}
