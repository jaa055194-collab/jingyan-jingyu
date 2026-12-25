// R3/G7 PR1: identity invalidation orchestration (logout / switch / revoke /
// delete) — real mapping store + real material ledger + real unresolved store,
// faked bridge/checkpoint port callbacks. No host / network / device.

import 'package:client_flutter/app/notifications/notification_center.dart';
import 'package:client_flutter/features/official_agent/official_agent_lifecycle.dart';
import 'package:client_flutter/features/official_agent/official_local_material.dart';
import 'package:client_flutter/features/official_agent/official_migration_bundle.dart';
import 'package:client_flutter/features/official_agent/official_migration_restore.dart';
import 'package:client_flutter/features/official_agent/official_runtime_models.dart';
import 'package:client_flutter/features/official_agent/official_session_mapping.dart';
import 'package:client_flutter/features/official_agent/official_task_recovery.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/official_session.dart';

const String _ownerA = 'owner-a';
const String _ownerB = 'owner-b';
const String _ai1 = 'ai-1';
const String _ai2 = 'ai-2';
const String _dim =
    'ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff';

String _key(String owner, String ai, String conversation) =>
    officialSessionLogicalKey(owner, 'profile-$ai', conversation);

OfficialSessionMapping _mapping({
  required String owner,
  required String ai,
  String conversation = 'conv-1',
  String sessionId = 'dsh-1',
}) => OfficialSessionMapping(
  ownerAccountId: owner,
  aiProfileId: 'profile-$ai',
  aiAccountId: ai,
  aiDisplayName: '小鲸',
  conversationId: conversation,
  sessionId: sessionId,
  sessionGeneration: 1,
  authGeneration: 1,
  personaVersion: 1,
  bindingDigest: _dim,
  expectedBoundary: 10,
  sourceCutoffSeq: 3,
  sourceRevision: 1,
  seedDigest: 'seed-1',
  importBatchId: 'batch-1',
  state: OfficialSessionMappingState.active,
  createdAtMs: 1000,
  updatedAtMs: 2000,
);

OfficialSessionSourceMap _sourceMap({
  required String owner,
  required String ai,
  String conversation = 'conv-1',
}) => OfficialSessionSourceMap(
  ownerAccountId: owner,
  aiProfileId: 'profile-$ai',
  conversationId: conversation,
  sources: const <OfficialSessionSourceRecord>[
    OfficialSessionSourceRecord(
      messageId: 'u0',
      seq: 1,
      revision: 0,
      role: OfficialHistoryRole.user,
      digest: 'du0',
      eventStart: 0,
      eventEnd: 0,
    ),
  ],
  updatedAtMs: 2000,
);

Future<OfficialSessionMappingStore> _mappingStore({
  OfficialSessionMappingPersistence? persistence,
}) async {
  final store = await OfficialSessionMappingStore.load(
    persistence ?? InMemoryOfficialSessionMappingPersistence(),
  );
  for (final mapping in <OfficialSessionMapping>[
    _mapping(owner: _ownerA, ai: _ai1, sessionId: 'dsh-a1'),
    _mapping(owner: _ownerA, ai: _ai2, conversation: 'conv-2', sessionId: 'dsh-a2'),
    _mapping(owner: _ownerB, ai: _ai1, sessionId: 'dsh-b1'),
  ]) {
    await store.commitCheckpoint(
      mapping: mapping,
      sourceMap: _sourceMap(
        owner: mapping.ownerAccountId,
        ai: mapping.aiProfileId.replaceFirst('profile-', ''),
        conversation: mapping.conversationId,
      ),
    );
  }
  return store;
}

LocalPersonaSnapshot _persona() => LocalPersonaSnapshot.fromText(
  version: 1,
  text: 'P0：名字=小鲸',
);

Future<LocalAgentMaterialStore> _materialStore() async {
  final store = await LocalAgentMaterialStore.load(
    InMemoryLocalAgentMaterialPersistence(),
  );
  for (final entry in <(String owner, String ai, String profileId)>[
    (_ownerA, _ai1, 'profile-$_ai1'),
    (_ownerA, _ai2, 'profile-$_ai2'),
    (_ownerB, _ai1, 'profile-$_ai1'),
  ]) {
    final profile = LocalAgentProfile.local(
      ownerAccountId: entry.$1,
      aiAccountId: entry.$2,
      aiDisplayName: '小鲸',
      persona: _persona(),
      aiProfileId: entry.$3,
    );
    final auth = LocalAgentAuthorization.local(
      ownerAccountId: entry.$1,
      aiAccountId: entry.$2,
      conversationId: 'conv-1',
    );
    store.upsertProfile(profile);
    store.setAuthorization(auth);
    store.syncBinding(
      ownerAccountId: entry.$1,
      aiAccountId: entry.$2,
      profile: profile,
      evidence: LocalBindingEvidence.fromAuthorization(
        profile: profile,
        authorization: auth,
      ),
      nowMs: 100,
    );
  }
  await store.flush();
  return store;
}

class _CheckpointPort implements OfficialTaskCheckpointPort {
  _CheckpointPort(this.slots);
  final Map<String, OfficialTaskCheckpoint> slots;
  final List<Map<String, Object?>> purgeCalls = [];

  @override
  Future<List<OfficialTaskCheckpoint>> exportTaskCheckpoints({
    required String ownerAccountId,
  }) async => slots.values.where((c) => c.accountId == ownerAccountId).toList();

  @override
  Future<int> importTaskCheckpoints({
    required String ownerAccountId,
    required String batchId,
    required List<OfficialTaskCheckpoint> checkpoints,
  }) async => 0;

  @override
  Future<void> purgeTaskCheckpoints({
    required String ownerAccountId,
    String? aiProfileId,
  }) async {
    purgeCalls.add(<String, Object?>{
      'owner': ownerAccountId,
      'aiProfileId': aiProfileId,
    });
    slots.removeWhere(
      (_, checkpoint) =>
          checkpoint.accountId == ownerAccountId &&
          (aiProfileId == null || checkpoint.aiProfileId == aiProfileId),
    );
  }
}

_CheckpointPort _checkpoints() => _CheckpointPort(<String, OfficialTaskCheckpoint>{
  'slot-a1': const OfficialTaskCheckpoint(
    slotId: 'slot-a1',
    accountId: _ownerA,
    aiProfileId: 'profile-$_ai1',
    sessionId: 'dsh-a1',
    dueAtMs: 100,
    validUntilMs: 9000,
    state: OfficialTaskCheckpointStates.pending,
    pendingReason: OfficialTaskCheckpointPendingReasons.executionUnknown,
    requiresResumeConfirmation: true,
  ),
  'slot-a2': const OfficialTaskCheckpoint(
    slotId: 'slot-a2',
    accountId: _ownerA,
    aiProfileId: 'profile-$_ai2',
    sessionId: 'dsh-a2',
    dueAtMs: 100,
    validUntilMs: 9000,
    state: OfficialTaskCheckpointStates.pending,
    pendingReason: OfficialTaskCheckpointPendingReasons.executionUnknown,
    requiresResumeConfirmation: true,
  ),
  'slot-b1': const OfficialTaskCheckpoint(
    slotId: 'slot-b1',
    accountId: _ownerB,
    aiProfileId: 'profile-$_ai1',
    sessionId: 'dsh-b1',
    dueAtMs: 100,
    validUntilMs: 9000,
    state: OfficialTaskCheckpointStates.pending,
    pendingReason: OfficialTaskCheckpointPendingReasons.executionUnknown,
    requiresResumeConfirmation: true,
  ),
});

Future<OfficialUnresolvedOperationStore> _unresolvedStore() async {
  final store = await OfficialUnresolvedOperationStore.load(
    InMemoryOfficialUnresolvedOperationPersistence(),
  );
  await store.importOperations(
    const <OfficialUnresolvedOperation>[
      OfficialUnresolvedOperation(operationKey: 'owner-a|ai-1|conv-1|op-1'),
      OfficialUnresolvedOperation(operationKey: 'owner-a|ai-2|conv-2|op-2'),
      OfficialUnresolvedOperation(operationKey: 'owner-b|ai-1|conv-1|op-3'),
    ],
    batchId: 'b-1',
    nowMs: 1,
  );
  return store;
}

class _FakeBridge implements OfficialTaskRecoveryBridge {
  final List<Map<String, Object?>> published = <Map<String, Object?>>[];

  @override
  Future<void> publishSnapshot({required Map<String, Object?> snapshot}) async {
    published.add(snapshot);
  }

  @override
  Future<AgentRecoveryPlan> plan({
    required String? phase,
    required bool authorizationValid,
  }) async => const AgentRecoveryPlan();

  @override
  Future<bool> showTaskNotification(AgentTaskNotice notice) async => true;

  @override
  Future<void> cancelTaskNotification(String rowKey) async {}

  @override
  Future<OfficialResumeReference?> savedResumeReference() async => null;

  @override
  Future<Map<String, Object?>?> confirmSlotResume({
    required String slotId,
    required String sessionId,
    required String? phase,
    required bool authorizationValid,
    required int expectedRevision,
  }) async => null;

  @override
  Future<void> cancelSlotResume(String slotId) async {}

  @override
  Future<void> openOfficialUi() async {}

  @override
  Future<void> setCompensationEnabled(bool enabled) async {}
}

OfficialRuntimeStatus _interrupted() => const OfficialRuntimeStatus(
  phase: OfficialRuntimePhase.interrupted,
  desiredEnabled: true,
  account: _ownerA,
  generation: 7,
  activeGeneration: null,
  installedVersion: '1.0.0',
  baseUrl: null,
  launchToken: null,
  pageOpen: false,
  pageTarget: null,
  error: null,
  exitEvidence: null,
  stopTimedOut: false,
  installProgress: null,
  runningTasks: 0,
  pendingApprovals: 0,
  queuedTasks: 0,
  updatedAtMs: 1,
);

class _Harness {
  _Harness({
    required this.mappingStore,
    required this.materialStore,
    required this.checkpoints,
    required this.unresolved,
    required this.journal,
    required this.clearCalls,
    required this.writebackCalls,
    required this.runtimeCalls,
    required this.coordinator,
  });

  final OfficialSessionMappingStore mappingStore;
  final LocalAgentMaterialStore materialStore;
  final _CheckpointPort checkpoints;
  final OfficialUnresolvedOperationStore unresolved;
  final InMemoryOfficialMigrationRestoreJournal journal;
  final List<List<String>> clearCalls;
  final List<String> writebackCalls;
  final List<String> runtimeCalls;
  final OfficialTaskRecoveryCoordinator coordinator;

  OfficialAgentLifecycle get lifecycle => OfficialAgentLifecycle(
    mappingStore: mappingStore,
    taskRecovery: coordinator,
    checkpointPort: checkpoints,
    unresolvedOperationStore: unresolved,
    materialStore: materialStore,
    clearCaches: (keys) async => clearCalls.add(keys),
    clearWriteback: () async => writebackCalls.add('clear'),
    revokeRuntime: (owner) async => runtimeCalls.add(owner),
    clock: () => 5000,
  );
}

Future<_Harness> _harness({
  OfficialSessionMappingPersistence? persistence,
  bool withCoordinator = true,
}) async {
  final mappingStore = await _mappingStore(persistence: persistence);
  final materialStore = await _materialStore();
  final checkpoints = _checkpoints();
  final unresolved = await _unresolvedStore();
  final journal = InMemoryOfficialMigrationRestoreJournal();
  final clearCalls = <List<String>>[];
  final writebackCalls = <String>[];
  final runtimeCalls = <String>[];
  final coordinator = OfficialTaskRecoveryCoordinator(
    bridge: _FakeBridge(),
    center: NotificationIntentCenter(agentNotificationsEnabled: true),
    signedInAccountId: () => withCoordinator ? _ownerA : null,
    appForeground: () => false,
    notificationAllowed: () => true,
    authorizationValid: () => true,
  );
  return _Harness(
    mappingStore: mappingStore,
    materialStore: materialStore,
    checkpoints: checkpoints,
    unresolved: unresolved,
    journal: journal,
    clearCalls: clearCalls,
    writebackCalls: writebackCalls,
    runtimeCalls: runtimeCalls,
    coordinator: coordinator,
  );
}

void _grantPermit(OfficialTaskRecoveryCoordinator coordinator) {
  coordinator.gate.sync(
    signedInAccountId: _ownerA,
    status: _interrupted(),
    reference: const OfficialResumeReference(
      sessionId: 'dsh-a1',
      slotId: 'slot-a1',
      revision: 2,
      generation: 7,
    ),
  );
  coordinator.gate.present();
  final permit = coordinator.gate
      .confirmResume(
        signedInAccountId: _ownerA,
        status: _interrupted(),
        sessionId: 'dsh-a1',
      )
      .permit!;
  coordinator.recordResumePermit(permit);
}

void main() {
  group('logout', () {
    test('invalidates only that owner: mappings, material, checkpoints, unresolved, writeback, caches, resume permit', () async {
      final h = await _harness();
      _grantPermit(h.coordinator);
      expect(h.coordinator.pendingResumePermit, isNotNull);

      final result = await h.lifecycle.logout(ownerAccountId: _ownerA);

      expect(result.operation, OfficialAgentIdentityOperation.logout);
      expect(result.invalidatedMappings, 2);
      expect(result.tombstonesKept, 2);
      expect(result.materialRetired, 2);
      expect(result.unresolvedRemoved, 2);
      expect(result.resumeInvalidated, isTrue);
      expect(result.allSucceeded, isTrue, reason: result.steps.toString());
      expect(h.clearCalls.single, isNot(contains(OfficialMappingCacheKeys.sourceMaps)));
      expect(h.clearCalls.single, contains(OfficialMappingCacheKeys.recentViews));
      expect(h.writebackCalls, <String>['clear']);
      expect(h.runtimeCalls, <String>[_ownerA]);
      expect(h.coordinator.pendingResumePermit, isNull);
      expect(h.coordinator.gate.offer, isNull);
      expect(
        h.checkpoints.purgeCalls,
        <Map<String, Object?>>[
          <String, Object?>{'owner': _ownerA, 'aiProfileId': null},
        ],
      );
      // Checkpoints: owner A gone, owner B kept.
      expect(h.checkpoints.slots.keys.toList(), <String>['slot-b1']);
      // Unresolved: owner A gone, owner B kept.
      expect(
        h.unresolved.all.map((r) => r.operationKey).toList(),
        <String>['owner-b|ai-1|conv-1|op-3'],
      );
      // Mappings: owner A revoked + tombstoned, owner B active.
      expect(h.mappingStore.mappingFor(_key(_ownerA, _ai1, 'conv-1'))!.state,
          OfficialSessionMappingState.revoked);
      expect(h.mappingStore.mappingFor(_key(_ownerA, _ai2, 'conv-2'))!.state,
          OfficialSessionMappingState.revoked);
      expect(h.mappingStore.mappingFor(_key(_ownerB, _ai1, 'conv-1'))!.state,
          OfficialSessionMappingState.active);
      expect(h.mappingStore.retiredFor(_key(_ownerA, _ai1, 'conv-1')), hasLength(1));
      // Material: owner A bindings retired, owner B active.
      expect(h.materialStore.activeBindingsForOwner(_ownerA), isEmpty);
      expect(h.materialStore.activeBindingsForOwner(_ownerB), hasLength(1));
      expect(result.steps.map((s) => s['step']).toList(), <String>[
        'material',
        'mappings',
        'caches',
        'resume',
        'checkpoints',
        'unresolved',
        'writeback',
        'runtime',
      ]);
      expect(result.steps.where((s) => s['ok'] == true), hasLength(8));
      expect(result.toJson()['steps'], isA<List>());
    });

    test('a late writer cannot resurrect an old session after logout', () async {
      final h = await _harness();
      await h.lifecycle.logout(ownerAccountId: _ownerA);
      await expectLater(
        h.mappingStore.commitCheckpoint(
          mapping: _mapping(owner: _ownerA, ai: _ai1, sessionId: 'dsh-a1'),
          sourceMap: _sourceMap(owner: _ownerA, ai: _ai1),
        ),
        throwsA(isA<OfficialSessionMappingConflict>()),
      );
      await expectLater(
        h.mappingStore.commitCheckpoint(
          mapping: _mapping(owner: _ownerA, ai: _ai1, sessionId: 'dsh-a1-new'),
          sourceMap: _sourceMap(owner: _ownerA, ai: _ai1),
        ),
        throwsA(isA<OfficialSessionMappingConflict>()),
      );
      expect(h.mappingStore.mappings.where((m) => m.isActive && m.ownerAccountId == _ownerA), isEmpty);
    });

    test('repeated logout is idempotent and still reports every step', () async {
      final h = await _harness();
      final first = await h.lifecycle.logout(ownerAccountId: _ownerA);
      final second = await h.lifecycle.logout(ownerAccountId: _ownerA);
      expect(first.invalidatedMappings, 2);
      expect(second.invalidatedMappings, 0);
      expect(second.tombstonesKept, 2);
      expect(second.materialRetired, 0);
      expect(second.unresolvedRemoved, 0);
      expect(second.allSucceeded, isTrue);
      expect(h.runtimeCalls, <String>[_ownerA, _ownerA]);
    });

    test('switchAccount reports the switch operation', () async {
      final h = await _harness();
      final result = await h.lifecycle.switchAccount(previousOwnerAccountId: _ownerA);
      expect(result.operation, OfficialAgentIdentityOperation.switchAccount);
      expect(result.invalidatedMappings, 2);
      expect(result.materialRetired, 2);
      expect(result.unresolvedRemoved, 2);
      expect(h.checkpoints.slots.keys.toList(), <String>['slot-b1']);
      expect(h.unresolved.all, hasLength(1));
    });
  });

  group('revoke one AI', () {
    test('scopes mapping/material/checkpoint invalidation to the AI; unresolved ops stay read-only', () async {
      final h = await _harness();
      final result = await h.lifecycle.revoke(
        ownerAccountId: _ownerA,
        aiProfileId: 'profile-$_ai1',
      );
      expect(result.operation, OfficialAgentIdentityOperation.revoke);
      expect(result.aiProfileId, 'profile-$_ai1');
      expect(result.invalidatedMappings, 1);
      expect(result.materialRetired, 1);
      expect(result.unresolvedRemoved, 0);
      expect(result.allSucceeded, isTrue, reason: result.steps.toString());
      // ai-2 mapping/binding still active; ai-1 revoked.
      expect(h.mappingStore.mappingFor(_key(_ownerA, _ai1, 'conv-1'))!.state,
          OfficialSessionMappingState.revoked);
      expect(h.mappingStore.mappingFor(_key(_ownerA, _ai2, 'conv-2'))!.state,
          OfficialSessionMappingState.active);
      expect(
        h.materialStore.activeBindingsForOwner(_ownerA).map((b) => b.aiProfileId).toList(),
        <String>['profile-$_ai2'],
      );
      expect(
        h.checkpoints.purgeCalls.single,
        <String, Object?>{'owner': _ownerA, 'aiProfileId': 'profile-$_ai1'},
      );
      expect(h.checkpoints.slots.keys.toList()..sort(), <String>['slot-a2', 'slot-b1']);
      // Unresolved operations are evidence of an external action: kept read-only.
      expect(h.unresolved.all, hasLength(3));
      expect(h.unresolved.isBlocked('owner-a|ai-1|conv-1|op-1'), isTrue);
      // ai-2 can still append to its own active generation.
      final active = h.mappingStore.mappingFor(_key(_ownerA, _ai2, 'conv-2'))!;
      await h.mappingStore.commitCheckpoint(
        mapping: active.copyWith(expectedBoundary: 12, updatedAtMs: 6000),
        sourceMap: _sourceMap(owner: _ownerA, ai: _ai2, conversation: 'conv-2'),
        expectedCurrentGeneration: 1,
      );
      expect(h.mappingStore.mappingFor(_key(_ownerA, _ai2, 'conv-2'))!.expectedBoundary, 12);
    });

    test('empty aiProfileId is rejected', () async {
      final h = await _harness();
      expect(
        () => h.lifecycle.revoke(ownerAccountId: _ownerA, aiProfileId: ' '),
        throwsA(isA<FormatException>()),
      );
    });
  });

  group('delete', () {
    test('drops source maps, keeps tombstones, clears all unresolved and lists sourceMaps cache', () async {
      final persistence = InMemoryOfficialSessionMappingPersistence();
      final h = await _harness(persistence: persistence);
      final result = await h.lifecycle.delete(ownerAccountId: _ownerA);

      expect(result.operation, OfficialAgentIdentityOperation.delete);
      expect(result.invalidatedMappings, 2);
      expect(result.materialRetired, 2);
      expect(result.unresolvedRemoved, 2);
      expect(result.allSucceeded, isTrue, reason: result.steps.toString());
      expect(h.clearCalls.single, contains(OfficialMappingCacheKeys.sourceMaps));
      expect(h.mappingStore.sourceMapFor(_key(_ownerA, _ai1, 'conv-1')), isNull);
      expect(h.mappingStore.retiredFor(_key(_ownerA, _ai1, 'conv-1')), hasLength(1));
      // Owner B untouched.
      expect(h.mappingStore.mappingFor(_key(_ownerB, _ai1, 'conv-1'))!.state,
          OfficialSessionMappingState.active);
      expect(h.mappingStore.sourceMapFor(_key(_ownerB, _ai1, 'conv-1')), isNotNull);
      // Durable section: revoked + tombstone + no source map.
      final reloaded = await OfficialSessionMappingStore.load(persistence);
      expect(reloaded.mappingFor(_key(_ownerA, _ai1, 'conv-1'))!.state,
          OfficialSessionMappingState.revoked);
      expect(reloaded.sourceMapFor(_key(_ownerA, _ai1, 'conv-1')), isNull);
      expect(reloaded.retiredFor(_key(_ownerA, _ai1, 'conv-1')), hasLength(1));
      // Late writer can never resurrect.
      await expectLater(
        reloaded.commitCheckpoint(
          mapping: _mapping(owner: _ownerA, ai: _ai1, sessionId: 'dsh-a1'),
          sourceMap: _sourceMap(owner: _ownerA, ai: _ai1),
        ),
        throwsA(isA<OfficialSessionMappingConflict>()),
      );
    });
  });

  group('failure handling', () {
    test('optional ports absent are reported as not_wired, not failed', () async {
      final mappingStore = await _mappingStore();
      final lifecycle = OfficialAgentLifecycle(mappingStore: mappingStore);
      final result = await lifecycle.logout(ownerAccountId: _ownerA);
      expect(result.invalidatedMappings, 2);
      expect(result.allSucceeded, isTrue);
      final details = <String, Object?>{
        for (final step in result.steps) step['step']! as String: step['detail'],
      };
      expect(details['material'], 'no_ledger');
      expect(details['caches'], 'not_wired');
      expect(details['resume'], 'not_wired');
      expect(details['checkpoints'], 'not_wired');
      expect(details['unresolved'], 'not_wired');
      expect(details['writeback'], 'not_wired');
      expect(details['runtime'], 'not_wired');
    });

    test('a failing callback is recorded and does not stop the remaining steps', () async {
      final mappingStore = await _mappingStore();
      final unresolved = await _unresolvedStore();
      final lifecycle = OfficialAgentLifecycle(
        mappingStore: mappingStore,
        unresolvedOperationStore: unresolved,
        clearCaches: (_) async => throw StateError('cache failure'),
        clearWriteback: () async => throw StateError('writeback failure'),
        revokeRuntime: (_) async => throw StateError('runtime failure'),
      );
      final result = await lifecycle.logout(ownerAccountId: _ownerA);
      expect(result.allSucceeded, isFalse);
      expect(result.invalidatedMappings, 2);
      expect(result.unresolvedRemoved, 2);
      final failures = <String>{
        for (final step in result.steps)
          if (step['ok'] != true) step['step']! as String,
      };
      expect(failures, <String>{'caches', 'writeback', 'runtime'});
      // The mapping fence still happened.
      expect(mappingStore.mappingFor(_key(_ownerA, _ai1, 'conv-1'))!.state,
          OfficialSessionMappingState.revoked);
    });

    test('a failed durable mapping write still fences in memory and the next call retries persisting it', () async {
      final inner = InMemoryOfficialSessionMappingPersistence();
      final failing = _FailingPersistence(inner);
      final h = await _harness(persistence: failing);
      failing.failNextWrite = true;

      final first = await h.lifecycle.logout(ownerAccountId: _ownerA);
      expect(first.invalidatedMappings, 0, reason: 'durable write failed; reported as step failure');
      final mappingStep = first.steps.firstWhere((s) => s['step'] == 'mappings');
      expect(mappingStep['ok'], isFalse);
      // In-memory fence is immediate: a late writer is refused.
      await expectLater(
        h.mappingStore.commitCheckpoint(
          mapping: _mapping(owner: _ownerA, ai: _ai1, sessionId: 'dsh-a1'),
          sourceMap: _sourceMap(owner: _ownerA, ai: _ai1),
        ),
        throwsA(isA<OfficialSessionMappingConflict>()),
      );
      // Durable copy was not updated yet.
      final beforeRetry = await OfficialSessionMappingStore.load(inner);
      expect(beforeRetry.mappingFor(_key(_ownerA, _ai1, 'conv-1'))!.state,
          OfficialSessionMappingState.active);

      // Retry: no live rows remain in memory, but the pending durable fence is
      // persisted so a restart cannot resurrect the old mapping.
      final second = await h.lifecycle.logout(ownerAccountId: _ownerA);
      expect(second.invalidatedMappings, 0);
      expect(second.allSucceeded, isTrue, reason: second.steps.toString());
      final afterRetry = await OfficialSessionMappingStore.load(inner);
      expect(afterRetry.mappingFor(_key(_ownerA, _ai1, 'conv-1'))!.state,
          OfficialSessionMappingState.revoked);
      expect(afterRetry.retiredFor(_key(_ownerA, _ai1, 'conv-1')), hasLength(1));
    });
  });
}

class _FailingPersistence implements OfficialSessionMappingPersistence {
  _FailingPersistence(this.inner);
  final InMemoryOfficialSessionMappingPersistence inner;
  bool failNextWrite = false;

  @override
  Future<Map<String, Object?>?> read() => inner.read();

  @override
  Future<void> write(Map<String, Object?> data) async {
    if (failNextWrite) {
      failNextWrite = false;
      throw StateError('disk full');
    }
    await inner.write(data);
  }
}
