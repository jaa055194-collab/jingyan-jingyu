// R3/G7 PR1: device-migration restore.
//
// Real mapping store (in-memory persistence), real bundle codec, injectable
// ports faked at the boundary. No host, account, DSH runtime or network: a
// local-only bundle restores with a synthetic owner id and no E1 object map.

import 'dart:convert';
import 'dart:typed_data';

import 'package:client_flutter/features/official_agent/official_migration_bundle.dart';
import 'package:client_flutter/features/official_agent/official_migration_restore.dart';
import 'package:client_flutter/features/official_agent/official_session_mapping.dart';
import 'package:client_flutter/features/official_agent/official_task_recovery.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/official_session.dart';

const String _sourceOwner = 'local_old';
const String _targetOwner = 'local_new';
const String _aiProfile = 'p1';
const String _targetAiProfile = 'target-p1';
const String _conversation = 'conv-1';
const String _dim =
    'dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd';
const int _now = 6000;

String _sourceKey(String conversation) =>
    officialSessionLogicalKey(_sourceOwner, _aiProfile, conversation);

String _targetKey(String conversation) =>
    officialSessionLogicalKey(_targetOwner, _targetAiProfile, conversation);

OfficialSessionMapping _sourceMapping({
  String conversation = _conversation,
  String sessionId = 'src-session-1',
  int generation = 2,
}) => OfficialSessionMapping(
  ownerAccountId: _sourceOwner,
  aiProfileId: _aiProfile,
  aiAccountId: 'ai-1',
  aiDisplayName: '小鲸',
  conversationId: conversation,
  sessionId: sessionId,
  sessionGeneration: generation,
  authGeneration: 3,
  personaVersion: 2,
  bindingDigest: _dim,
  expectedBoundary: 40,
  sourceCutoffSeq: 11,
  sourceRevision: 2,
  seedDigest: 'seed-1',
  importBatchId: 'batch-1',
  state: OfficialSessionMappingState.active,
  createdAtMs: 1000,
  updatedAtMs: 2000,
);

OfficialSessionSourceMap _sourceMap({
  String owner = _sourceOwner,
  String aiProfile = _aiProfile,
  String conversation = _conversation,
}) => OfficialSessionSourceMap(
  ownerAccountId: owner,
  aiProfileId: aiProfile,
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

OfficialSessionMapping _targetMapping({
  String conversation = _conversation,
  String sessionId = 'target-old',
  int generation = 5,
}) => OfficialSessionMapping(
  ownerAccountId: _targetOwner,
  aiProfileId: _targetAiProfile,
  aiAccountId: 'target-ai-$_aiProfile',
  aiDisplayName: '目标小鲸',
  conversationId: conversation,
  sessionId: sessionId,
  sessionGeneration: generation,
  authGeneration: 1,
  personaVersion: 1,
  bindingDigest: 'old-target-digest',
  expectedBoundary: 20,
  sourceCutoffSeq: 5,
  sourceRevision: 1,
  seedDigest: 'old-seed',
  importBatchId: 'earlier-batch',
  state: OfficialSessionMappingState.active,
  createdAtMs: 500,
  updatedAtMs: 600,
);

/// Source store: one active mapping, one retired mapping, one revoked mapping.
Future<OfficialSessionMappingStore> _sourceStore() async {
  final store = await OfficialSessionMappingStore.load(
    InMemoryOfficialSessionMappingPersistence(),
  );
  await store.commitCheckpoint(
    mapping: _sourceMapping(),
    sourceMap: _sourceMap(),
  );
  await store.commitCheckpoint(
    mapping: _sourceMapping(
      conversation: 'conv-retired',
      sessionId: 'src-session-retired',
      generation: 1,
    ),
    sourceMap: _sourceMap(conversation: 'conv-retired'),
  );
  await store.fence(
    logicalKey: _sourceKey('conv-retired'),
    state: OfficialSessionMappingState.retired,
    reason: 'rebuilt',
    nowMs: 1500,
  );
  await store.commitCheckpoint(
    mapping: _sourceMapping(
      conversation: 'conv-revoked',
      sessionId: 'src-session-revoked',
      generation: 1,
    ),
    sourceMap: _sourceMap(conversation: 'conv-revoked'),
  );
  await store.fence(
    logicalKey: _sourceKey('conv-revoked'),
    state: OfficialSessionMappingState.revoked,
    reason: 'revoked',
    nowMs: 1600,
  );
  return store;
}

OfficialMigrationArchiveEntry _archive({
  String archiveId = 'a1',
  String sessionId = 'src-session-1',
}) => OfficialMigrationArchiveEntry(
  archiveId: archiveId,
  sessionId: sessionId,
  aiProfileId: _aiProfile,
  ownerAccountId: _sourceOwner,
  bytes: Uint8List.fromList(utf8.encode('{"session":"$sessionId"}\n')),
);

OfficialMigrationBundle _bundle({
  OfficialMappingMigrationExport? export,
  List<OfficialTaskCheckpoint> taskCheckpoints = const <OfficialTaskCheckpoint>[],
  List<OfficialUnresolvedOperation> unresolved = const <OfficialUnresolvedOperation>[
    OfficialUnresolvedOperation(
      operationKey: 'op-1',
      kind: 'external_action',
      verificationState: OfficialUnresolvedOperationStates.unknown,
      sideEffect: true,
      source: 'old_device',
      sourceGeneration: 4,
      updatedAtMs: 10,
    ),
  ],
  List<OfficialMigrationArchiveEntry> archives =
      const <OfficialMigrationArchiveEntry>[],
  List<OfficialMigrationModelIndexEntry> modelIndex =
      const <OfficialMigrationModelIndexEntry>[
        OfficialMigrationModelIndexEntry(assetId: 'vrm-missing', size: 34, missing: true),
      ],
  List<OfficialMigrationApprovedMemory> memories =
      const <OfficialMigrationApprovedMemory>[
        OfficialMigrationApprovedMemory(
          memoryId: 'mem-1',
          aiProfileId: _aiProfile,
          scopeKey: 'scope-1',
        ),
      ],
  List<OfficialMigrationFileIndexEntry> files =
      const <OfficialMigrationFileIndexEntry>[
        OfficialMigrationFileIndexEntry(id: 'att-1', size: 12, sha256: 'abc'),
      ],
}) => OfficialMigrationBundle(
  createdAtMs: 5000,
  mode: OfficialMigrationModes.localOnly,
  sourceOwnerAccountId: _sourceOwner,
  aiProfiles: const <OfficialMigrationAiProfileRef>[
    OfficialMigrationAiProfileRef(
      sourceAiProfileId: _aiProfile,
      sourceAiAccountId: 'ai-1',
      displayName: '小鲸',
    ),
  ],
  mappingExport: export,
  taskCheckpoints: taskCheckpoints,
  unresolvedOperations: unresolved,
  approvedMemories: memories,
  fileIndex: files,
  modelIndex: modelIndex,
  sessionArchives: archives,
);

OfficialMigrationBundle _decoded(OfficialMigrationBundle bundle) =>
    OfficialMigrationBundleCodec.decode(
      OfficialMigrationBundleCodec.encode(bundle),
    );

OfficialTaskCheckpoint _checkpoint({
  String slotId = 'slot-pending',
  String state = OfficialTaskCheckpointStates.claimed,
  String? pendingReason,
  int dueAtMs = 1000,
  int validUntilMs = 9000,
}) => OfficialTaskCheckpoint(
  slotId: slotId,
  accountId: _sourceOwner,
  aiProfileId: _aiProfile,
  sessionId: 'src-session-1',
  dueAtMs: dueAtMs,
  validUntilMs: validUntilMs,
  revision: 2,
  state: state,
  pendingReason: pendingReason,
  requiresResumeConfirmation: false,
  attemptCount: 1,
  generation: 7,
  updatedAtMs: 50,
);

class _ArchiveImporter {
  int calls = 0;
  final List<String> archiveIds = <String>[];

  /// When set, the importer hands back this session id (used to prove a
  /// tombstoned/reused session id is rejected by the mapping store).
  String? sessionIdOverride;

  Future<OfficialMigrationArchiveBinding?> call(
    OfficialMigrationArchiveRequest request,
  ) async {
    calls++;
    archiveIds.add(request.entry.archiveId);
    return OfficialMigrationArchiveBinding(
      sessionId: sessionIdOverride ?? 'new-session-${request.entry.archiveId}',
      workspaceId: 'ws-new',
      expectedBoundary: 80,
      seedDigest: 'seed-new',
    );
  }
}

class _CheckpointPort implements OfficialTaskCheckpointPort {
  final Map<String, OfficialTaskCheckpoint> slots = <String, OfficialTaskCheckpoint>{};
  int exportCalls = 0;
  int importCalls = 0;

  @override
  Future<List<OfficialTaskCheckpoint>> exportTaskCheckpoints({
    required String ownerAccountId,
  }) async {
    exportCalls++;
    return slots.values.where((c) => c.accountId == ownerAccountId).toList();
  }

  @override
  Future<int> importTaskCheckpoints({
    required String ownerAccountId,
    required String batchId,
    required List<OfficialTaskCheckpoint> checkpoints,
  }) async {
    importCalls++;
    var written = 0;
    for (final checkpoint in checkpoints) {
      if (slots.containsKey(checkpoint.slotId)) continue;
      slots[checkpoint.slotId] = checkpoint;
      written++;
    }
    return written;
  }

  @override
  Future<void> purgeTaskCheckpoints({
    required String ownerAccountId,
    String? aiProfileId,
  }) async {
    slots.removeWhere(
      (_, checkpoint) =>
          checkpoint.accountId == ownerAccountId &&
          (aiProfileId == null || checkpoint.aiProfileId == aiProfileId),
    );
  }
}

class _FlakyJournal implements OfficialMigrationRestoreJournal {
  _FlakyJournal(this.inner);
  final InMemoryOfficialMigrationRestoreJournal inner;
  bool failNextPublishedWrite = false;

  @override
  Future<OfficialMigrationRestoreState?> read(String batchId) => inner.read(batchId);

  @override
  Future<void> write(OfficialMigrationRestoreState state) async {
    if (state.phase == OfficialMigrationRestorePhases.published &&
        failNextPublishedWrite) {
      failNextPublishedWrite = false;
      throw StateError('simulated crash while writing the receipt');
    }
    await inner.write(state);
  }
}

class _Env {
  _Env({
    required this.persistence,
    required this.mappingStore,
    required this.journal,
    required this.checkpointPort,
    required this.unresolvedPersistence,
    required this.unresolvedStore,
    required this.archiveImporter,
  });

  final InMemoryOfficialSessionMappingPersistence persistence;
  final OfficialSessionMappingStore mappingStore;
  final OfficialMigrationRestoreJournal journal;
  final _CheckpointPort checkpointPort;
  final InMemoryOfficialUnresolvedOperationPersistence unresolvedPersistence;
  final OfficialUnresolvedOperationStore unresolvedStore;
  final _ArchiveImporter? archiveImporter;
  final List<OfficialMigrationBindingRequest> bindingRequests =
      <OfficialMigrationBindingRequest>[];

  bool bindingsEmpty = false;

  OfficialMigrationRestoreService get service => OfficialMigrationRestoreService(
    mappingStore: mappingStore,
    journal: journal,
    bindingRebuilder: (request) async {
      bindingRequests.add(request);
      if (bindingsEmpty) return const <OfficialMigrationAiBinding>[];
      return <OfficialMigrationAiBinding>[
        for (final profile in request.sourceAiProfiles)
          OfficialMigrationAiBinding(
            sourceAiProfileId: profile.sourceAiProfileId,
            targetOwnerAccountId: request.targetOwnerAccountId,
            targetAiProfileId: 'target-${profile.sourceAiProfileId}',
            targetAiAccountId: 'target-ai-${profile.sourceAiProfileId}',
            targetAiDisplayName: '目标小鲸',
            personaVersion: 5,
            authGeneration: 2,
            bindingDigest: 'tgtdigest',
          ),
      ];
    },
    archiveImporter: archiveImporter == null
        ? null
        : (request) => archiveImporter!.call(request),
    taskCheckpointPort: checkpointPort,
    unresolvedOperationStore: unresolvedStore,
    clock: () => _now,
  );
}

Future<_Env> _env({
  bool withImporter = true,
  OfficialMigrationRestoreJournal? journal,
  bool seedTarget = false,
}) async {
  final persistence = InMemoryOfficialSessionMappingPersistence();
  final mappingStore = await OfficialSessionMappingStore.load(persistence);
  if (seedTarget) {
    await mappingStore.commitCheckpoint(
      mapping: _targetMapping(),
      sourceMap: _sourceMap(
        owner: _targetOwner,
        aiProfile: _targetAiProfile,
        conversation: _conversation,
      ),
    );
  }
  final resolvedJournal =
      journal ?? InMemoryOfficialMigrationRestoreJournal();
  final unresolvedPersistence =
      InMemoryOfficialUnresolvedOperationPersistence();
  final unresolvedStore = await OfficialUnresolvedOperationStore.load(
    unresolvedPersistence,
  );
  return _Env(
    persistence: persistence,
    mappingStore: mappingStore,
    journal: resolvedJournal,
    checkpointPort: _CheckpointPort(),
    unresolvedPersistence: unresolvedPersistence,
    unresolvedStore: unresolvedStore,
    archiveImporter: withImporter ? _ArchiveImporter() : null,
  );
}

OfficialMigrationRestoreTarget _target({String mode = OfficialMigrationModes.localOnly}) =>
    OfficialMigrationRestoreTarget(ownerAccountId: _targetOwner, mode: mode);

void main() {
  group('happy path (local-only, synthetic owner, no account/host)', () {
    test('rewrites mappings to new sessions (generation+1, fresh stamps), keeps tombstones, imports checkpoints and unresolved ops', () async {
      final source = await _sourceStore();
      final export = await source.exportMigration(ownerAccountId: _sourceOwner);
      final bundle = _decoded(
        _bundle(
          export: export,
          archives: <OfficialMigrationArchiveEntry>[_archive()],
          taskCheckpoints: <OfficialTaskCheckpoint>[
            _checkpoint(),
            _checkpoint(
              slotId: 'slot-expired',
              state: OfficialTaskCheckpointStates.scheduled,
              validUntilMs: 5000,
            ),
          ],
        ),
      );
      final env = await _env();
      final result = await env.service.restore(bundle, target: _target());

      expect(result.outcome, OfficialMigrationRestoreOutcome.published, reason: result.message);
      final receipt = result.receipt!;
      final batchId = officialMigrationRestoreBatchId(
        bundle.bundleDigest,
        _targetOwner,
      );
      expect(receipt.batchId, batchId);
      expect(receipt.mappingsActive, 1);
      expect(receipt.mappingsNeedsRebuild, 0);
      expect(receipt.mappingsTombstoned, 2);
      expect(receipt.mappingsSkipped, 0);
      expect(receipt.sessionArchivesImported, 1);
      expect(receipt.sessionArchivesPending, 0);
      expect(receipt.taskCheckpointsPending, 1);
      expect(receipt.taskCheckpointsExpired, 1);
      expect(receipt.unresolvedOperations, <Map<String, Object?>>[
        <String, Object?>{'operationKey': 'op-1', 'verificationState': 'unknown'},
      ]);
      expect(receipt.operationsPersisted, isTrue);
      expect(receipt.pendingRebuild, isEmpty);
      expect(receipt.skippedDomains, isEmpty);
      expect(receipt.approvedMemories, 1);
      expect(receipt.fileIndex, 1);
      expect(receipt.modelIndex, 1);
      expect(receipt.missingModels, <String>['vrm-missing']);
      expect(receipt.excluded, containsAll(officialMigrationRequiredExcludedDomains));

      // Target mapping: new session, generation+1, fresh binding stamps.
      final targetKey = _targetKey(_conversation);
      final restored = env.mappingStore.mappingFor(targetKey)!;
      expect(restored.ownerAccountId, _targetOwner);
      expect(restored.aiProfileId, _targetAiProfile);
      expect(restored.aiAccountId, 'target-ai-$_aiProfile');
      expect(restored.aiDisplayName, '目标小鲸');
      expect(restored.sessionId, 'new-session-a1');
      expect(restored.sessionGeneration, 3);
      expect(restored.authGeneration, 2);
      expect(restored.personaVersion, 5);
      expect(restored.bindingDigest, 'tgtdigest');
      expect(restored.expectedBoundary, 80);
      expect(restored.seedDigest, 'seed-new');
      expect(restored.workspaceId, 'ws-new');
      expect(restored.importBatchId, batchId);
      expect(restored.state, OfficialSessionMappingState.active);
      expect(restored.logicalKey, targetKey);

      // Old source session + generation are fenced; the new session is owned.
      expect(env.mappingStore.isFenced(targetKey, sessionId: 'src-session-1'), isTrue);
      expect(env.mappingStore.ownerKeyForSession('new-session-a1'), targetKey);
      expect(env.mappingStore.isFenced(targetKey, sessionGeneration: 2), isTrue);
      final restoredSources = env.mappingStore.sourceMapFor(targetKey)!;
      expect(restoredSources.ownerAccountId, _targetOwner);
      expect(restoredSources.aiProfileId, _targetAiProfile);
      expect(restoredSources.sources.single.messageId, 'u0');

      // Retired/revoked rows stay retired/revoked with tombstones (never active).
      final retiredKey = _targetKey('conv-retired');
      final revokedKey = _targetKey('conv-revoked');
      expect(env.mappingStore.mappingFor(retiredKey)!.state,
          OfficialSessionMappingState.retired);
      expect(env.mappingStore.mappingFor(revokedKey)!.state,
          OfficialSessionMappingState.revoked);
      expect(env.mappingStore.isFenced(retiredKey, sessionId: 'src-session-retired'), isTrue);
      expect(env.mappingStore.isFenced(revokedKey, sessionId: 'src-session-revoked'), isTrue);
      expect(
        env.mappingStore.mappings.where((m) => m.isActive),
        hasLength(1),
        reason: 'only the active source mapping becomes active',
      );
      final activeStates = env.mappingStore.mappings
          .where((m) => m.ownerAccountId == _targetOwner && m.isActive);
      expect(activeStates.single.sessionId, 'new-session-a1');

      // Source store untouched.
      expect(source.mappingFor(_sourceKey(_conversation))!.state,
          OfficialSessionMappingState.active);

      // Checkpoints: pending + execution_unknown requires explicit resume; expired stays expired.
      final pending = env.checkpointPort.slots['slot-pending']!;
      expect(pending.state, OfficialTaskCheckpointStates.pending);
      expect(
        pending.pendingReason,
        OfficialTaskCheckpointPendingReasons.executionUnknown,
      );
      expect(pending.requiresResumeConfirmation, isTrue);
      expect(pending.accountId, _targetOwner);
      expect(pending.revision, 2);
      expect(pending.sessionId, 'src-session-1');
      final expired = env.checkpointPort.slots['slot-expired']!;
      expect(expired.state, OfficialTaskCheckpointStates.expired);
      expect(expired.requiresResumeConfirmation, isFalse);

      // Unresolved ops are persisted read-only.
      expect(env.unresolvedStore.isBlocked('op-1'), isTrue);
      expect(env.unresolvedStore.hasIndependentLocalTask('op-1'), isFalse);
      final record = env.unresolvedStore.recordFor('op-1')!;
      expect(record.verificationState, OfficialUnresolvedOperationStates.unknown);
      expect(record.readOnly, isTrue);
      expect(record.batchId, batchId);
      expect(record.source, 'old_device');

      // Journal: published with the original receipt + indexes snapshot.
      final state = await env.journal.read(batchId);
      expect(state!.phase, OfficialMigrationRestorePhases.published);
      expect(state.receiptJson, isNotNull);
      expect(
        OfficialMigrationRestoreReceipt.fromJson(state.receiptJson).toJson(),
        receipt.toJson(),
      );
      expect((state.indexesJson!['missingModels']! as List), <Object?>['vrm-missing']);
      expect((state.indexesJson!['modelIndex']! as List), hasLength(1));
      expect((state.indexesJson!['approvedMemories']! as List), hasLength(1));

      // Binding rebuild request carried the local target owner, mode and no E1 map.
      final request = env.bindingRequests.single;
      expect(request.mode, OfficialMigrationModes.localOnly);
      expect(request.targetOwnerAccountId, _targetOwner);
      expect(request.sourceOwnerAccountId, _sourceOwner);
      expect(request.e1ObjectMap, isEmpty);
      expect(request.bundleDigest, bundle.bundleDigest);
    });

    test('repeated restore of the same bundle returns the original receipt and mutates nothing', () async {
      final source = await _sourceStore();
      final export = await source.exportMigration(ownerAccountId: _sourceOwner);
      final bundle = _decoded(
        _bundle(
          export: export,
          archives: <OfficialMigrationArchiveEntry>[_archive()],
          taskCheckpoints: <OfficialTaskCheckpoint>[_checkpoint()],
        ),
      );
      final env = await _env();
      final first = await env.service.restore(bundle, target: _target());
      expect(first.outcome, OfficialMigrationRestoreOutcome.published);
      final writes = env.persistence.writeAttempts;
      final bindingCalls = env.bindingRequests.length;
      final importerCalls = env.archiveImporter!.calls;
      final checkpointImports = env.checkpointPort.importCalls;
      final unresolvedWrites = env.unresolvedPersistence.writes;

      final second = await env.service.restore(bundle, target: _target());

      expect(second.outcome, OfficialMigrationRestoreOutcome.alreadyPublished);
      expect(second.receipt!.toJson(), first.receipt!.toJson());
      expect(env.persistence.writeAttempts, writes);
      expect(env.bindingRequests.length, bindingCalls);
      expect(env.archiveImporter!.calls, importerCalls);
      expect(env.checkpointPort.importCalls, checkpointImports);
      expect(env.unresolvedPersistence.writes, unresolvedWrites);
    });
  });

  group('archive import', () {
    test('without an importer active mappings stay needs_rebuild; old sessions are fenced and never activated', () async {
      final source = await _sourceStore();
      final export = await source.exportMigration(ownerAccountId: _sourceOwner);
      final bundle = _decoded(
        _bundle(
          export: export,
          archives: <OfficialMigrationArchiveEntry>[_archive()],
        ),
      );
      final env = await _env(withImporter: false);
      final result = await env.service.restore(bundle, target: _target());

      expect(result.outcome, OfficialMigrationRestoreOutcome.published);
      final receipt = result.receipt!;
      final batchId = officialMigrationRestoreBatchId(bundle.bundleDigest, _targetOwner);
      final targetKey = _targetKey(_conversation);
      expect(receipt.mappingsActive, 0);
      expect(receipt.mappingsNeedsRebuild, 1);
      expect(receipt.sessionArchivesImported, 0);
      expect(receipt.sessionArchivesPending, 1);
      expect(receipt.pendingRebuild, <Map<String, Object?>>[
        <String, Object?>{
          'logicalKey': targetKey,
          'sourceAiProfileId': _aiProfile,
          'reason': 'archive_unavailable',
        },
      ]);
      expect(receipt.skippedDomains, <Map<String, Object?>>[
        <String, Object?>{'domain': 'sessionArchives', 'reason': 'archive_importer_unavailable'},
      ]);
      final mapping = env.mappingStore.mappingFor(targetKey)!;
      expect(mapping.state, OfficialSessionMappingState.needsRebuild);
      // The old session id is only a marker; it is tombstoned, never active.
      expect(mapping.sessionId, 'src-session-1');
      expect(mapping.sessionGeneration, 3);
      expect(mapping.importBatchId, batchId);
      expect(mapping.isActive, isFalse);
      expect(env.mappingStore.isFenced(targetKey, sessionId: 'src-session-1'), isTrue);
      expect(env.mappingStore.mappings.where((m) => m.isActive), isEmpty);
      // A late writer reusing the old session id is refused.
      await expectLater(
        env.mappingStore.commitCheckpoint(
          mapping: OfficialSessionMapping(
            ownerAccountId: _targetOwner,
            aiProfileId: _targetAiProfile,
            aiAccountId: 'target-ai-$_aiProfile',
            aiDisplayName: '目标小鲸',
            conversationId: _conversation,
            sessionId: 'src-session-1',
            sessionGeneration: 4,
            authGeneration: 1,
            personaVersion: 1,
            bindingDigest: 'x',
            expectedBoundary: 1,
            sourceCutoffSeq: 1,
            sourceRevision: 1,
            seedDigest: 's',
            importBatchId: 'late',
            state: OfficialSessionMappingState.active,
            createdAtMs: 1,
            updatedAtMs: 1,
          ),
          sourceMap: _sourceMap(owner: _targetOwner, aiProfile: _targetAiProfile),
        ),
        throwsA(isA<OfficialSessionMappingConflict>()),
      );
    });

    test('an importer result that reuses a tombstoned session id is ignored (needs_rebuild)', () async {
      final source = await _sourceStore();
      final export = await source.exportMigration(ownerAccountId: _sourceOwner);
      final bundle = _decoded(
        _bundle(
          export: export,
          archives: <OfficialMigrationArchiveEntry>[_archive()],
        ),
      );
      final env = await _env();
      // The importer wrongly hands back the old source session id.
      env.archiveImporter!.sessionIdOverride = 'src-session-1';
      final result = await env.service.restore(bundle, target: _target());
      expect(result.outcome, OfficialMigrationRestoreOutcome.published);
      final receipt = result.receipt!;
      expect(receipt.mappingsActive, 0);
      expect(receipt.mappingsNeedsRebuild, 1);
      expect(receipt.sessionArchivesPending, 1);
      final targetKey = _targetKey(_conversation);
      final mapping = env.mappingStore.mappingFor(targetKey)!;
      expect(mapping.state, OfficialSessionMappingState.needsRebuild);
      expect(env.mappingStore.mappings.where((m) => m.isActive), isEmpty);
    });
  });

  group('bindings', () {
    test('missing AI binding is reported, not fabricated; strict mode fails closed', () async {
      final source = await _sourceStore();
      final export = await source.exportMigration(ownerAccountId: _sourceOwner);
      final bundle = _decoded(_bundle(export: export));

      final env = await _env();
      env.bindingsEmpty = true;
      final result = await env.service.restore(bundle, target: _target());
      expect(result.outcome, OfficialMigrationRestoreOutcome.published);
      final receipt = result.receipt!;
      expect(receipt.mappingsActive, 0);
      expect(receipt.mappingsNeedsRebuild, 0);
      // 一条 active + 两条 retired/revoked 都缺少目标 AI 绑定：全部如实跳过并
      // 进入待重建清单（不伪造目标身份，不激活/不落库）。
      expect(receipt.mappingsSkipped, 3);
      expect(receipt.pendingRebuild, hasLength(3));
      expect(
        receipt.pendingRebuild.any(
          (row) =>
              row['logicalKey'] == _sourceKey(_conversation) &&
              row['sourceAiProfileId'] == _aiProfile &&
              row['reason'] == 'missing_ai_binding',
        ),
        isTrue,
      );
      expect(env.mappingStore.mappings, isEmpty);
      expect(env.persistence.writeAttempts, 0);

      final strictEnv = await _env();
      strictEnv.bindingsEmpty = true;
      final strict = await strictEnv.service.restore(
        bundle,
        target: _target(),
        options: const OfficialMigrationRestoreOptions(strictBindings: true),
      );
      expect(strict.outcome, OfficialMigrationRestoreOutcome.failed);
      expect(strict.code, 'missing_ai_binding');
      expect(strictEnv.mappingStore.mappings, isEmpty);
      final batchId = officialMigrationRestoreBatchId(bundle.bundleDigest, _targetOwner);
      expect(
        (await strictEnv.journal.read(batchId))!.phase,
        OfficialMigrationRestorePhases.failed,
      );
    });

    test('restoring into a target with an existing generation never moves backwards and tombstones the old target session', () async {
      final source = await _sourceStore();
      final export = await source.exportMigration(ownerAccountId: _sourceOwner);
      final bundle = _decoded(
        _bundle(
          export: export,
          archives: <OfficialMigrationArchiveEntry>[_archive()],
        ),
      );
      final env = await _env(seedTarget: true);
      final targetKey = _targetKey(_conversation);
      expect(env.mappingStore.mappingFor(targetKey)!.sessionGeneration, 5);

      final result = await env.service.restore(bundle, target: _target());
      expect(result.outcome, OfficialMigrationRestoreOutcome.published);

      final mapping = env.mappingStore.mappingFor(targetKey)!;
      expect(mapping.sessionGeneration, 6, reason: 'max(source+1, target latest+1)');
      expect(mapping.sessionId, 'new-session-a1');
      expect(mapping.isActive, isTrue);
      // The previous target session and the source session are both tombstoned.
      expect(env.mappingStore.isFenced(targetKey, sessionId: 'target-old'), isTrue);
      expect(env.mappingStore.isFenced(targetKey, sessionId: 'src-session-1'), isTrue);
      final generation = mapping.sessionGeneration;
      await expectLater(
        env.mappingStore.commitCheckpoint(
          mapping: OfficialSessionMapping(
            ownerAccountId: _targetOwner,
            aiProfileId: _targetAiProfile,
            aiAccountId: 'target-ai-$_aiProfile',
            aiDisplayName: '目标小鲸',
            conversationId: _conversation,
            sessionId: 'another-session',
            sessionGeneration: generation,
            authGeneration: 1,
            personaVersion: 1,
            bindingDigest: 'x',
            expectedBoundary: 1,
            sourceCutoffSeq: 1,
            sourceRevision: 1,
            seedDigest: 's',
            importBatchId: 'late',
            state: OfficialSessionMappingState.active,
            createdAtMs: 1,
            updatedAtMs: 1,
          ),
          sourceMap: _sourceMap(owner: _targetOwner, aiProfile: _targetAiProfile),
        ),
        throwsA(isA<OfficialSessionMappingConflict>()),
      );
    });
  });

  group('mode and target', () {
    test('mode mismatch is refused unless explicitly allowed', () async {
      final source = await _sourceStore();
      final export = await source.exportMigration(ownerAccountId: _sourceOwner);
      final bundle = _decoded(_bundle(export: export));

      final env = await _env();
      final rejected = await env.service.restore(
        bundle,
        target: _target(mode: OfficialMigrationModes.hostBound),
      );
      expect(rejected.outcome, OfficialMigrationRestoreOutcome.rejected);
      expect(rejected.code, 'mode_mismatch');
      expect(env.mappingStore.mappings, isEmpty);

      final allowed = await env.service.restore(
        bundle,
        target: _target(mode: OfficialMigrationModes.hostBound),
        options: const OfficialMigrationRestoreOptions(allowModeChange: true),
      );
      expect(allowed.outcome, OfficialMigrationRestoreOutcome.published);
      // Target owner is still the explicit target; the binding rebuilder saw it.
      expect(env.bindingRequests.last.targetOwnerAccountId, _targetOwner);
      expect(
        env.mappingStore.mappingFor(_targetKey(_conversation))!.ownerAccountId,
        _targetOwner,
      );
    });

    test('empty target owner is rejected', () async {
      final env = await _env();
      final bundle = _decoded(_bundle());
      final result = await env.service.restore(
        bundle,
        target: const OfficialMigrationRestoreTarget(
          ownerAccountId: '  ',
          mode: OfficialMigrationModes.localOnly,
        ),
      );
      expect(result.outcome, OfficialMigrationRestoreOutcome.rejected);
      expect(result.code, 'invalid_target');
    });
  });

  group('interruption / resume', () {
    test('a crash before the receipt is written resumes idempotently; the retried receipt matches a fresh run', () async {
      final source = await _sourceStore();
      final export = await source.exportMigration(ownerAccountId: _sourceOwner);
      final bundle = _decoded(
        _bundle(
          export: export,
          archives: <OfficialMigrationArchiveEntry>[_archive()],
          taskCheckpoints: <OfficialTaskCheckpoint>[_checkpoint()],
        ),
      );

      // Fresh reference run.
      final freshEnv = await _env();
      final fresh = await freshEnv.service.restore(bundle, target: _target());
      expect(fresh.outcome, OfficialMigrationRestoreOutcome.published);

      final flaky = _FlakyJournal(InMemoryOfficialMigrationRestoreJournal());
      final env = await _env(journal: flaky);
      flaky.failNextPublishedWrite = true;
      final first = await env.service.restore(bundle, target: _target());
      expect(first.outcome, OfficialMigrationRestoreOutcome.failed);
      expect(first.code, 'journal_write_failed');
      final batchId = officialMigrationRestoreBatchId(bundle.bundleDigest, _targetOwner);
      expect(
        (await flaky.read(batchId))!.phase,
        OfficialMigrationRestorePhases.staged,
        reason: 'the batch stays resumable; no receipt was acknowledged',
      );
      // The publish steps already happened (idempotent on resume).
      expect(env.mappingStore.mappingFor(_targetKey(_conversation))!.isActive, isTrue);
      expect(env.archiveImporter!.calls, 1);
      expect(env.checkpointPort.importCalls, 1);

      final mappingWrites = env.persistence.writeAttempts;
      final second = await env.service.restore(bundle, target: _target());
      expect(second.outcome, OfficialMigrationRestoreOutcome.published);
      expect(second.receipt!.toJson(), fresh.receipt!.toJson());
      expect(env.archiveImporter!.calls, 1, reason: 'no second archive import');
      expect(env.checkpointPort.importCalls, 1, reason: 'no second checkpoint import');
      expect(env.persistence.writeAttempts, mappingWrites, reason: 'no second mapping write');
      expect((await flaky.read(batchId))!.phase, OfficialMigrationRestorePhases.published);
    });

    test('a corrupt published receipt fails closed', () async {
      final bundle = _decoded(_bundle());
      final journal = InMemoryOfficialMigrationRestoreJournal();
      final batchId = officialMigrationRestoreBatchId(bundle.bundleDigest, _targetOwner);
      await journal.write(
        OfficialMigrationRestoreState(
          batchId: batchId,
          bundleDigest: bundle.bundleDigest,
          targetOwnerAccountId: _targetOwner,
          mode: OfficialMigrationModes.localOnly,
          phase: OfficialMigrationRestorePhases.published,
          createdAtMs: 1,
          updatedAtMs: 1,
          receiptJson: const <String, Object?>{'bad': 1},
        ),
      );
      final env = await _env(journal: journal);
      final result = await env.service.restore(bundle, target: _target());
      expect(result.outcome, OfficialMigrationRestoreOutcome.failed);
      expect(result.code, 'journal_corrupt');
    });
  });

  group('optional ports and unresolved operations', () {
    test('missing task-checkpoint port is reported as skipped, not faked', () async {
      final bundle = _decoded(
        _bundle(taskCheckpoints: <OfficialTaskCheckpoint>[_checkpoint()]),
      );
      final env = await _env();
      final service = OfficialMigrationRestoreService(
        mappingStore: env.mappingStore,
        journal: env.journal,
        unresolvedOperationStore: env.unresolvedStore,
        clock: () => _now,
      );
      final result = await service.restore(bundle, target: _target());
      expect(result.outcome, OfficialMigrationRestoreOutcome.published);
      expect(result.receipt!.taskCheckpointsPending, 0);
      expect(result.receipt!.skippedDomains, <Map<String, Object?>>[
        <String, Object?>{'domain': 'taskCheckpoints', 'reason': 'port_unavailable'},
      ]);
    });

    test('missing unresolved-operation store is reported honestly', () async {
      final bundle = _decoded(_bundle());
      final env = await _env();
      final service = OfficialMigrationRestoreService(
        mappingStore: env.mappingStore,
        journal: env.journal,
        clock: () => _now,
      );
      final result = await service.restore(bundle, target: _target());
      expect(result.outcome, OfficialMigrationRestoreOutcome.published);
      expect(result.receipt!.operationsPersisted, isFalse);
      expect(result.receipt!.unresolvedOperations, hasLength(1));
    });

    test('unresolved operations stay blocked/read-only; an independent local task never re-executes the original', () async {
      final bundle = _decoded(_bundle());
      final env = await _env();
      final result = await env.service.restore(bundle, target: _target());
      expect(result.outcome, OfficialMigrationRestoreOutcome.published);
      expect(env.unresolvedStore.isBlocked('op-1'), isTrue);
      expect(env.unresolvedStore.all, hasLength(1));

      expect(await env.unresolvedStore.markIndependentLocalTask('op-1', nowMs: 7000), isTrue);
      expect(env.unresolvedStore.isBlocked('op-1'), isTrue, reason: 'original stays unresolved');
      expect(env.unresolvedStore.hasIndependentLocalTask('op-1'), isTrue);
      final record = env.unresolvedStore.recordFor('op-1')!;
      expect(record.readOnly, isTrue);
      expect(record.resolution, OfficialUnresolvedOperationResolution.independentLocalTask);

      // Restart + re-import: the resolution marker is kept, never reset.
      final reloaded = await OfficialUnresolvedOperationStore.load(env.unresolvedPersistence);
      expect(reloaded.hasIndependentLocalTask('op-1'), isTrue);
      final added = await reloaded.importOperations(
        const <OfficialUnresolvedOperation>[
          OfficialUnresolvedOperation(operationKey: 'op-1', verificationState: 'pending_verification'),
          OfficialUnresolvedOperation(operationKey: 'op-2', verificationState: 'unknown'),
        ],
        batchId: 'another-batch',
        nowMs: 8000,
      );
      expect(added, 1);
      expect(reloaded.recordFor('op-1')!.resolution, OfficialUnresolvedOperationResolution.independentLocalTask);
      expect(reloaded.recordFor('op-1')!.batchId, result.receipt!.batchId);
      expect(reloaded.isBlocked('op-2'), isTrue);
      expect(await reloaded.markIndependentLocalTask('missing'), isFalse);
    });

    test('a published batch of many unresolved operations keeps their keys and states', () async {
      final ops = <OfficialUnresolvedOperation>[
        for (var i = 0; i < 5; i++)
          OfficialUnresolvedOperation(
            operationKey: 'op-$i',
            verificationState: i.isEven
                ? OfficialUnresolvedOperationStates.unknown
                : OfficialUnresolvedOperationStates.pendingVerification,
          ),
      ];
      final bundle = _decoded(_bundle(unresolved: ops));
      final env = await _env();
      final result = await env.service.restore(bundle, target: _target());
      expect(result.outcome, OfficialMigrationRestoreOutcome.published);
      expect(result.receipt!.unresolvedOperations, hasLength(5));
      for (var i = 0; i < 5; i++) {
        expect(env.unresolvedStore.isBlocked('op-$i'), isTrue);
      }
    });
  });
}
