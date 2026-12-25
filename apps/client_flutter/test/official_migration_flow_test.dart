// R3/G7 PR1: production migration flow — export bytes/manifest + restore.
//
// Real mapping store, real bundle codec, real zip round trip (archive
// package), injected ports faked at the boundary. No host / network / device.

import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:client_flutter/features/official_agent/official_local_material.dart';
import 'package:client_flutter/features/official_agent/official_migration_bundle.dart';
import 'package:client_flutter/features/official_agent/official_migration_flow.dart';
import 'package:client_flutter/features/official_agent/official_migration_restore.dart';
import 'package:client_flutter/features/official_agent/official_session_mapping.dart';
import 'package:client_flutter/features/official_agent/official_task_recovery.dart';
import 'package:client_flutter/net/lifecycle_api.dart' show ImportMappingResponse;
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/official_session.dart';

const String _owner = 'local_dev1';
const String _targetOwner = 'local_dev2';
const String _aiProfile = 'profile-1';
const String _conversation = 'conv-1';
const String _dim =
    'eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee';

String _key(String owner, String aiProfile, String conversation) =>
    officialSessionLogicalKey(owner, aiProfile, conversation);

OfficialSessionMapping _mapping({
  String owner = _owner,
  String aiProfile = _aiProfile,
  String conversation = _conversation,
  String sessionId = 'src-session-1',
  int generation = 2,
}) => OfficialSessionMapping(
  ownerAccountId: owner,
  aiProfileId: aiProfile,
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
  String owner = _owner,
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

Future<OfficialSessionMappingStore> _seedSourceStore() async {
  final store = await OfficialSessionMappingStore.load(
    InMemoryOfficialSessionMappingPersistence(),
  );
  await store.commitCheckpoint(
    mapping: _mapping(),
    sourceMap: _sourceMap(),
  );
  await store.commitCheckpoint(
    mapping: _mapping(
      owner: _owner,
      aiProfile: 'profile-2',
      conversation: 'conv-2',
      sessionId: 'src-session-2',
    ),
    sourceMap: _sourceMap(aiProfile: 'profile-2', conversation: 'conv-2'),
  );
  return store;
}

class _CheckpointPort implements OfficialTaskCheckpointPort {
  final Map<String, OfficialTaskCheckpoint> slots = {};
  int importCalls = 0;
  final List<String> purgedOwners = [];

  @override
  Future<List<OfficialTaskCheckpoint>> exportTaskCheckpoints({
    required String ownerAccountId,
  }) async => slots.values.where((c) => c.accountId == ownerAccountId).toList();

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
    purgedOwners.add(ownerAccountId);
    slots.removeWhere((_, checkpoint) => checkpoint.accountId == ownerAccountId);
  }
}

class _Env {
  _Env({
    required this.mappingStore,
    required this.checkpointPort,
    required this.journal,
    required this.unresolvedStore,
    required this.flow,
  });

  final OfficialSessionMappingStore mappingStore;
  final _CheckpointPort checkpointPort;
  final InMemoryOfficialMigrationRestoreJournal journal;
  final OfficialUnresolvedOperationStore unresolvedStore;
  final OfficialMigrationFlow flow;
}

Future<_Env> _env({
  OfficialSessionMappingStore? mappingStore,
  _CheckpointPort? checkpointPort,
  bool withArchivePorts = true,
  bool withCheckpointPort = true,
  List<OfficialMigrationApprovedMemory> memories = const <OfficialMigrationApprovedMemory>[],
  List<OfficialMigrationFileIndexEntry> files = const <OfficialMigrationFileIndexEntry>[],
  List<OfficialMigrationModelIndexEntry> models = const <OfficialMigrationModelIndexEntry>[],
  OfficialMigrationBindingRebuilder? bindingRebuilder,
}) async {
  final store = mappingStore ??
      await OfficialSessionMappingStore.load(
        InMemoryOfficialSessionMappingPersistence(),
      );
  final journal = InMemoryOfficialMigrationRestoreJournal();
  final unresolvedStore = await OfficialUnresolvedOperationStore.load(
    InMemoryOfficialUnresolvedOperationPersistence(),
  );
  final port = checkpointPort ?? _CheckpointPort();
  final flow = OfficialMigrationFlow(
    mappingStore: store,
    journal: journal,
    unresolvedOperationStore: unresolvedStore,
    taskCheckpointPort: withCheckpointPort ? port : null,
    archiveExporter: withArchivePorts
        ? ({required ownerAccountId, required aiProfileId, required sessionId}) async =>
            Uint8List.fromList(utf8.encode('{"session":"$sessionId"}\n'))
        : null,
    archiveImporter: withArchivePorts
        ? (request) async => OfficialMigrationArchiveBinding(
              sessionId: 'new-${request.entry.sessionId}',
              workspaceId: 'ws-new',
              expectedBoundary: 80,
              seedDigest: 'seed-new',
            )
        : null,
    bindingRebuilder: bindingRebuilder ??
        (request) async => <OfficialMigrationAiBinding>[
              for (final profile in request.sourceAiProfiles)
                OfficialMigrationAiBinding(
                  sourceAiProfileId: profile.sourceAiProfileId,
                  targetOwnerAccountId: request.targetOwnerAccountId,
                  targetAiProfileId: 'target-${profile.sourceAiProfileId}',
                  targetAiAccountId: 'target-ai-${profile.sourceAiProfileId}',
                  targetAiDisplayName: '目标小鲸',
                  personaVersion: 5,
                  authGeneration: 2,
                  bindingDigest: 'target-digest',
                ),
            ],
    approvedMemoriesProvider: (owner) async => memories,
    fileIndexProvider: (owner) async => files,
    modelIndexProvider: (owner) async => models,
    clock: () => 6000,
  );
  return _Env(
    mappingStore: store,
    checkpointPort: port,
    journal: journal,
    unresolvedStore: unresolvedStore,
    flow: flow,
  );
}

void main() {
  group('export', () {
    test('assembles a real bundle from mapping store, checkpoint port, unresolved store and providers', () async {
      final source = await _seedSourceStore();
      final unresolvedStore = await OfficialUnresolvedOperationStore.load(
        InMemoryOfficialUnresolvedOperationPersistence(),
      );
      await unresolvedStore.importOperations(
        const <OfficialUnresolvedOperation>[
          OfficialUnresolvedOperation(
            operationKey: 'op-1',
            verificationState: OfficialUnresolvedOperationStates.unknown,
            sideEffect: true,
          ),
        ],
        batchId: 'b-1',
        nowMs: 1000,
      );
      final checkpointPort = _CheckpointPort();
      checkpointPort.slots['slot-1'] = const OfficialTaskCheckpoint(
        slotId: 'slot-1',
        accountId: _owner,
        aiProfileId: _aiProfile,
        sessionId: 'src-session-1',
        dueAtMs: 100,
        validUntilMs: 9000,
        revision: 2,
        state: OfficialTaskCheckpointStates.claimed,
        requiresResumeConfirmation: false,
        attemptCount: 1,
        generation: 4,
        updatedAtMs: 10,
      );
      checkpointPort.slots['slot-other'] = const OfficialTaskCheckpoint(
        slotId: 'slot-other',
        accountId: 'other-account',
        sessionId: 'src-session-9',
        dueAtMs: 100,
        validUntilMs: 9000,
        revision: 1,
        state: OfficialTaskCheckpointStates.scheduled,
        updatedAtMs: 10,
      );

      final flow = OfficialMigrationFlow(
        mappingStore: source,
        journal: InMemoryOfficialMigrationRestoreJournal(),
        unresolvedOperationStore: unresolvedStore,
        taskCheckpointPort: checkpointPort,
        archiveExporter: ({required ownerAccountId, required aiProfileId, required sessionId}) async =>
            Uint8List.fromList(utf8.encode('{"session":"$sessionId"}\n')),
        approvedMemoriesProvider: (owner) async => const <OfficialMigrationApprovedMemory>[
          OfficialMigrationApprovedMemory(memoryId: 'mem-1', aiProfileId: _aiProfile, scopeKey: 's1'),
        ],
        fileIndexProvider: (owner) async => const <OfficialMigrationFileIndexEntry>[
          OfficialMigrationFileIndexEntry(id: 'att-1', size: 12, sha256: 'abc'),
        ],
        modelIndexProvider: (owner) async => const <OfficialMigrationModelIndexEntry>[
          OfficialMigrationModelIndexEntry(assetId: 'vrm-1', size: 34, missing: true),
        ],
        clock: () => 5000,
      );

      final result = await flow.exportBundle(ownerAccountId: _owner, localOnly: true);
      expect(result.ownerAccountId, _owner);
      expect(result.mode, OfficialMigrationModes.localOnly);
      expect(result.bytes, isNotEmpty);
      expect(result.bundleDigest, hasLength(64));
      expect(result.missingModels, <String>['vrm-1']);
      expect(result.counts['mappings'], 2);
      expect(result.counts['taskCheckpoints'], 1);
      expect(result.counts['unresolvedOperations'], 1);
      expect(result.counts['approvedMemories'], 1);
      expect(result.counts['fileIndex'], 1);
      expect(result.counts['modelIndex'], 1);
      expect(result.counts['sessionArchives'], 2);
      expect(result.skipped, isEmpty);
      expect(result.manifest['format'], officialMigrationFormat);
      expect(result.manifest['bundleVersion'], 1);
      final domains = (result.manifest['domains']! as Map).cast<String, Object?>();
      expect(domains.keys.toSet(), containsAll(<String>{
        'mappings',
        'taskCheckpoints',
        'unresolvedOperations',
        'approvedMemories',
        'fileIndex',
        'modelIndex',
        'sessionArchives',
      }));
      expect(domains.keys, isNot(contains('deviceCredentials')));
      expect(domains.keys, isNot(contains('executionLeases')));
      expect(domains.keys, isNot(contains('pendingApprovals')));
      expect(domains.keys, isNot(contains('outboundQueues')));

      // Restore the exported zip on a second device-like target.
      final targetEnv = await _env();
      final restore = await targetEnv.flow.restoreArchive(
        archiveBytes: result.bytes,
        ownerAccountId: _targetOwner,
        localOnly: true,
      );
      expect(restore.outcome, OfficialMigrationRestoreOutcome.published, reason: restore.message);
      expect(restore.receipt!.mappingsActive, 2);
      expect(restore.receipt!.mappingsNeedsRebuild, 0);
      expect(restore.receipt!.unresolvedOperations.single['operationKey'], 'op-1');
      expect(restore.receipt!.taskCheckpointsPending, 1);
      expect(targetEnv.unresolvedStore.isBlocked('op-1'), isTrue);
      final newKey = _key(_targetOwner, 'target-profile-1', _conversation);
      final restored = targetEnv.mappingStore.mappingFor(newKey)!;
      expect(restored.sessionId, 'new-src-session-1');
      expect(restored.sessionGeneration, 3);
      expect(restored.authGeneration, 2);
      expect(restored.personaVersion, 5);
      expect(restored.isActive, isTrue);
      final pending = targetEnv.checkpointPort.slots['slot-1']!;
      expect(pending.state, OfficialTaskCheckpointStates.pending);
      expect(pending.pendingReason, OfficialTaskCheckpointPendingReasons.executionUnknown);
      expect(pending.requiresResumeConfirmation, isTrue);
      expect(pending.accountId, _targetOwner);
    });

    test('missing ports/providers are reported, never faked', () async {
      final source = await _seedSourceStore();
      final env = await _env(
        mappingStore: source,
        withArchivePorts: false,
        withCheckpointPort: false,
        memories: const [],
      );
      // No providers configured in this variant.
      final flow = OfficialMigrationFlow(
        mappingStore: source,
        journal: env.journal,
        unresolvedOperationStore: env.unresolvedStore,
        taskCheckpointPort: null,
        archiveExporter: null,
        archiveImporter: null,
        clock: () => 5000,
      );
      final result = await flow.exportBundle(ownerAccountId: _owner, localOnly: true);
      expect(result.skipped, <Map<String, Object?>>[
        <String, Object?>{'domain': 'taskCheckpoints', 'reason': 'port_unavailable'},
        <String, Object?>{'domain': 'approvedMemories', 'reason': 'provider_unavailable'},
        <String, Object?>{'domain': 'fileIndex', 'reason': 'provider_unavailable'},
        <String, Object?>{'domain': 'modelIndex', 'reason': 'provider_unavailable'},
        <String, Object?>{'domain': 'sessionArchives', 'reason': 'archive_exporter_unavailable'},
      ]);
      expect(result.counts['mappings'], 2);
      expect(result.counts.containsKey('taskCheckpoints'), isFalse);
      // Restoring without the archive importer: active mappings stay needs_rebuild.
      final targetEnv = await _env();
      final restore = await targetEnv.flow.restoreArchive(
        archiveBytes: result.bytes,
        ownerAccountId: _targetOwner,
        localOnly: true,
      );
      expect(restore.outcome, OfficialMigrationRestoreOutcome.published);
      expect(restore.receipt!.mappingsActive, 0);
      expect(restore.receipt!.mappingsNeedsRebuild, 2);
      expect(restore.receipt!.sessionArchivesPending, 2);
      expect(targetEnv.mappingStore.mappings.where((m) => m.isActive), isEmpty);
    });

    test('blank owner is rejected', () async {
      final env = await _env();
      expect(
        () => env.flow.exportBundle(ownerAccountId: ' ', localOnly: true),
        throwsA(isA<OfficialMigrationFlowException>()),
      );
    });
  });

  group('restore', () {
    test('repeated import of the same archive returns the original receipt without mutation', () async {
      final source = await _seedSourceStore();
      final env = await _env(mappingStore: source);
      final exported = await env.flow.exportBundle(ownerAccountId: _owner, localOnly: true);

      final target = await _env();
      final first = await target.flow.restoreArchive(
        archiveBytes: exported.bytes,
        ownerAccountId: _targetOwner,
        localOnly: true,
      );
      expect(first.outcome, OfficialMigrationRestoreOutcome.published);
      final checkpointImports = target.checkpointPort.importCalls;
      final second = await target.flow.restoreArchive(
        archiveBytes: exported.bytes,
        ownerAccountId: _targetOwner,
        localOnly: true,
      );
      expect(second.outcome, OfficialMigrationRestoreOutcome.alreadyPublished);
      expect(second.receipt!.toJson(), first.receipt!.toJson());
      expect(target.checkpointPort.importCalls, checkpointImports);
    });

    test('an old bundle version is rejected, not best-effort read', () async {
      final source = await _seedSourceStore();
      final env = await _env(mappingStore: source);
      final exported = await env.flow.exportBundle(ownerAccountId: _owner, localOnly: true);

      // Flip the manifest version inside the zip and re-zip.
      final archive = ZipDecoder().decodeBytes(exported.bytes, verify: true);
      final patched = Archive();
      for (final file in archive) {
        final content = file.content as List<int>;
        if (file.name == officialMigrationManifestFile) {
          final manifest = (jsonDecode(utf8.decode(content)) as Map).cast<String, Object?>();
          manifest['bundleVersion'] = 0;
          final bytes = utf8.encode(jsonEncode(manifest));
          patched.addFile(ArchiveFile(file.name, bytes.length, bytes));
        } else {
          patched.addFile(ArchiveFile(file.name, content.length, content));
        }
      }
      final tampered = ZipEncoder().encode(patched)!;

      final target = await _env();
      final result = await target.flow.restoreArchive(
        archiveBytes: tampered,
        ownerAccountId: _targetOwner,
        localOnly: true,
      );
      expect(result.outcome, OfficialMigrationRestoreOutcome.rejected);
      expect(result.code, OfficialMigrationBundleCodes.bundleVersionUnsupported);
      expect(target.mappingStore.mappings, isEmpty);
    });

    test('a corrupted zip / oversized archive is rejected', () async {
      final target = await _env();
      final result = await target.flow.restoreArchive(
        archiveBytes: <int>[1, 2, 3, 4],
        ownerAccountId: _targetOwner,
        localOnly: true,
      );
      expect(result.outcome, OfficialMigrationRestoreOutcome.rejected);
      expect(result.code, 'archive_invalid');
      expect(target.mappingStore.mappings, isEmpty);

      final big = OfficialMigrationFlow(
        mappingStore: target.mappingStore,
        journal: target.journal,
        unresolvedOperationStore: target.unresolvedStore,
        maxArchiveBytes: 8,
      );
      final tooBig = await big.restoreArchive(
        archiveBytes: List<int>.filled(32, 0),
        ownerAccountId: _targetOwner,
        localOnly: true,
      );
      expect(tooBig.outcome, OfficialMigrationRestoreOutcome.rejected);
      expect(tooBig.code, 'archive_too_large');
    });

    test('local-only restore works without an account or host binding', () async {
      final source = await _seedSourceStore();
      final env = await _env(mappingStore: source);
      final exported = await env.flow.exportBundle(ownerAccountId: _owner, localOnly: true);
      final target = await _env();
      final result = await target.flow.restoreArchive(
        archiveBytes: exported.bytes,
        ownerAccountId: _targetOwner,
        localOnly: true,
      );
      expect(result.ok, isTrue);
      expect(result.missingModels, isEmpty);
      expect(result.bundleDigest, exported.bundleDigest);
      expect(result.receipt!.mode, OfficialMigrationModes.localOnly);
      expect(result.receipt!.targetOwnerAccountId, _targetOwner);
    });
  });

  group('E1 mapping adapter + real local material binding rebuilder', () {
    test('adapts ImportMappingResponse targetProfiles/createdProfiles', () {
      final response = ImportMappingResponse.fromJson(<String, Object?>{
        'batchId': 'b-1',
        'state': 'mapped',
        'mappingVersion': 1,
        'mappingDigest': 'digest-1',
        'targetProfiles': <String, Object?>{
          'profile-1': 'target-profile-1',
          'profile-2': 'target-profile-2',
        },
        'createdProfiles': <Object?>[
          <String, Object?>{
            'sourceAiProfileId': 'profile-2',
            'targetAiProfileId': 'target-profile-2',
            'targetAiAccountId': 'ai-t2',
          },
        ],
      });
      final targets = officialE1TargetProfiles(response);
      expect(targets, hasLength(2));
      final bySource = <String, OfficialE1TargetProfile>{
        for (final target in targets) target.sourceAiProfileId: target,
      };
      expect(bySource['profile-1']!.targetAiProfileId, 'target-profile-1');
      expect(bySource['profile-1']!.targetAiAccountId, isNull);
      expect(bySource['profile-2']!.targetAiProfileId, 'target-profile-2');
      expect(bySource['profile-2']!.targetAiAccountId, 'ai-t2');
    });

    test('builds bindings from the real material ledger; never invents a digest when no active binding exists', () async {
      final material = await _targetMaterialStore();
      final binding1 = material.activeBinding(_targetOwner, 'ai-t1')!;
      final binding2 = material.activeBinding(_targetOwner, 'ai-t2')!;
      final rebuilder = officialLocalBindingRebuilder(
        materialStore: material,
        e1Targets: const <OfficialE1TargetProfile>[
          OfficialE1TargetProfile(
            sourceAiProfileId: 'profile-1',
            targetAiProfileId: 'target-profile-1',
          ),
          OfficialE1TargetProfile(
            sourceAiProfileId: 'profile-2',
            targetAiProfileId: 'target-profile-2',
          ),
        ],
      );
      final bindings = await rebuilder(
        const OfficialMigrationBindingRequest(
          bundleDigest: 'd',
          mode: OfficialMigrationModes.localOnly,
          sourceOwnerAccountId: _owner,
          targetOwnerAccountId: _targetOwner,
          sourceAiProfiles: <OfficialMigrationAiProfileRef>[
            OfficialMigrationAiProfileRef(
              sourceAiProfileId: 'profile-1',
              sourceAiAccountId: 'ai-1',
            ),
            OfficialMigrationAiProfileRef(
              sourceAiProfileId: 'profile-2',
              sourceAiAccountId: 'ai-2',
            ),
            OfficialMigrationAiProfileRef(
              sourceAiProfileId: 'profile-missing',
              sourceAiAccountId: 'ai-missing',
            ),
          ],
          e1ObjectMap: <OfficialE1ObjectMapEntry>[],
        ),
      );
      expect(bindings, hasLength(2));
      final first = bindings.firstWhere((b) => b.sourceAiProfileId == 'profile-1');
      expect(first.targetOwnerAccountId, _targetOwner);
      expect(first.targetAiProfileId, 'target-profile-1');
      expect(first.targetAiAccountId, 'ai-t1');
      expect(first.targetAiDisplayName, '目标小鲸1');
      expect(first.authGeneration, binding1.authGeneration);
      expect(first.personaVersion, binding1.personaVersion);
      expect(first.bindingDigest, binding1.bindingDigest);
      final second = bindings.firstWhere((b) => b.sourceAiProfileId == 'profile-2');
      expect(second.targetAiProfileId, 'target-profile-2');
      expect(second.bindingDigest, binding2.bindingDigest);
      // No binding for the unknown source AI → omitted (restore reports missing_ai_binding).
      expect(bindings.any((b) => b.sourceAiProfileId == 'profile-missing'), isFalse);
    });

    test('restore end-to-end with the material rebuilder activates mappings under the real local profiles', () async {
      final source = await _seedSourceStore();
      final env = await _env(mappingStore: source);
      final exported = await env.flow.exportBundle(ownerAccountId: _owner, localOnly: true);

      final target = await _env();
      final material = await _targetMaterialStore();
      final flow = OfficialMigrationFlow(
        mappingStore: target.mappingStore,
        journal: target.journal,
        unresolvedOperationStore: target.unresolvedStore,
        taskCheckpointPort: target.checkpointPort,
        archiveImporter: (request) async => OfficialMigrationArchiveBinding(
          sessionId: 'new-${request.entry.sessionId}',
          workspaceId: 'ws-new',
          expectedBoundary: 80,
          seedDigest: 'seed-new',
        ),
        bindingRebuilder: officialLocalBindingRebuilder(
          materialStore: material,
          e1Targets: const <OfficialE1TargetProfile>[
            OfficialE1TargetProfile(
              sourceAiProfileId: 'profile-1',
              targetAiProfileId: 'target-profile-1',
            ),
            OfficialE1TargetProfile(
              sourceAiProfileId: 'profile-2',
              targetAiProfileId: 'target-profile-2',
            ),
          ],
        ),
        clock: () => 6000,
      );
      final restored = await flow.restoreArchive(
        archiveBytes: exported.bytes,
        ownerAccountId: _targetOwner,
        localOnly: true,
      );
      expect(restored.outcome, OfficialMigrationRestoreOutcome.published, reason: restored.message);
      expect(restored.receipt!.mappingsActive, 2);
      expect(restored.receipt!.mappingsNeedsRebuild, 0);
      expect(restored.receipt!.pendingRebuild, isEmpty);

      final binding1 = material.activeBinding(_targetOwner, 'ai-t1')!;
      final firstKey = _key(_targetOwner, 'target-profile-1', 'conv-1');
      final first = target.mappingStore.mappingFor(firstKey)!;
      expect(first.isActive, isTrue);
      expect(first.sessionId, 'new-src-session-1');
      expect(first.sessionGeneration, 3);
      expect(first.aiAccountId, 'ai-t1');
      expect(first.aiDisplayName, '目标小鲸1');
      expect(first.bindingDigest, binding1.bindingDigest);
      expect(first.authGeneration, binding1.authGeneration);
      expect(first.personaVersion, binding1.personaVersion);
      expect(first.importBatchId, restored.batchId);

      final secondKey = _key(_targetOwner, 'target-profile-2', 'conv-2');
      final second = target.mappingStore.mappingFor(secondKey)!;
      expect(second.isActive, isTrue);
      expect(second.sessionId, 'new-src-session-2');
      expect(second.aiAccountId, 'ai-t2');
      // Old source sessions are fenced.
      expect(target.mappingStore.isFenced(firstKey, sessionId: 'src-session-1'), isTrue);
      expect(target.mappingStore.isFenced(secondKey, sessionId: 'src-session-2'), isTrue);
    });

    test('without a material binding the restore reports missing_ai_binding instead of inventing one', () async {
      final source = await _seedSourceStore();
      final env = await _env(mappingStore: source);
      final exported = await env.flow.exportBundle(ownerAccountId: _owner, localOnly: true);
      final target = await _env();
      final emptyMaterial = await LocalAgentMaterialStore.load(
        InMemoryLocalAgentMaterialPersistence(),
      );
      final flow = OfficialMigrationFlow(
        mappingStore: target.mappingStore,
        journal: target.journal,
        unresolvedOperationStore: target.unresolvedStore,
        taskCheckpointPort: target.checkpointPort,
        archiveImporter: (request) async => OfficialMigrationArchiveBinding(
          sessionId: 'new-${request.entry.sessionId}',
        ),
        bindingRebuilder: officialLocalBindingRebuilder(materialStore: emptyMaterial),
        clock: () => 6000,
      );
      final restored = await flow.restoreArchive(
        archiveBytes: exported.bytes,
        ownerAccountId: _targetOwner,
        localOnly: true,
      );
      expect(restored.outcome, OfficialMigrationRestoreOutcome.published);
      expect(restored.receipt!.mappingsActive, 0);
      expect(restored.receipt!.mappingsSkipped, 2);
      expect(
        restored.receipt!.pendingRebuild.every((entry) => entry['reason'] == 'missing_ai_binding'),
        isTrue,
      );
      expect(target.mappingStore.mappings, isEmpty);
    });
  });
}

Future<LocalAgentMaterialStore> _targetMaterialStore() async {
  final store = await LocalAgentMaterialStore.load(
    InMemoryLocalAgentMaterialPersistence(),
  );
  for (final entry in <(String aiAccount, String profileId, String name)>[
    ('ai-t1', 'target-profile-1', '目标小鲸1'),
    ('ai-t2', 'target-profile-2', '目标小鲸2'),
  ]) {
    final profile = LocalAgentProfile.local(
      ownerAccountId: _targetOwner,
      aiAccountId: entry.$1,
      aiDisplayName: entry.$3,
      persona: LocalPersonaSnapshot.fromText(version: 1, text: 'P0：名字=小鲸'),
      aiProfileId: entry.$2,
    );
    final auth = LocalAgentAuthorization.local(
      ownerAccountId: _targetOwner,
      aiAccountId: entry.$1,
      conversationId: 'conv-1',
    );
    store.upsertProfile(profile);
    store.setAuthorization(auth);
    store.syncBinding(
      ownerAccountId: _targetOwner,
      aiAccountId: entry.$1,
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
