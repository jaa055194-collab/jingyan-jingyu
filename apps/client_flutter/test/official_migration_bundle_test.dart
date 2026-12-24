// R3/G7 PR1: device-migration bundle format — validation, version gate,
// forbidden domains, path/size limits and round trip.
//
// Pure Dart + real SHA-256: no host, account, DSH runtime or network.

import 'dart:convert';
import 'dart:typed_data';

import 'package:client_flutter/features/official_agent/official_migration_bundle.dart';
import 'package:client_flutter/features/official_agent/official_session_mapping.dart';
import 'package:client_flutter/features/official_agent/official_task_recovery.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/official_session.dart';

const String _owner = 'local_dev1';
const String _aiProfile = 'profile-1';
const String _aiAccount = 'ai-account-1';
const String _conversation = 'conv-1';
const String _digest =
    'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';

OfficialSessionMapping _mapping({
  String sessionId = 'src-session-1',
  int generation = 2,
  OfficialSessionMappingState state = OfficialSessionMappingState.active,
  String? retiredReason,
  String conversation = _conversation,
}) => OfficialSessionMapping(
  ownerAccountId: _owner,
  aiProfileId: _aiProfile,
  aiAccountId: _aiAccount,
  aiDisplayName: '小鲸',
  conversationId: conversation,
  sessionId: sessionId,
  sessionGeneration: generation,
  authGeneration: 3,
  personaVersion: 2,
  bindingDigest: _digest,
  expectedBoundary: 40,
  sourceCutoffSeq: 11,
  sourceRevision: 2,
  seedDigest: 'seed-1',
  importBatchId: 'batch-1',
  state: state,
  retiredReason: retiredReason,
  createdAtMs: 1000,
  updatedAtMs: 2000,
);

OfficialSessionSourceMap _sourceMap({String conversation = _conversation}) =>
    OfficialSessionSourceMap(
      ownerAccountId: _owner,
      aiProfileId: _aiProfile,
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

OfficialMappingMigrationExport _export() => OfficialMappingMigrationExport(
  ownerAccountId: _owner,
  exportedAtMs: 1000,
  mappings: <OfficialSessionMapping>[
    _mapping(),
    _mapping(
      sessionId: 'src-session-old',
      generation: 1,
      state: OfficialSessionMappingState.retired,
      retiredReason: 'rebuilt',
      conversation: 'conv-old',
    ),
  ],
  sourceMaps: <OfficialSessionSourceMap>[_sourceMap()],
  retired: const <String, List<OfficialSessionRetiredRecord>>{
    'local_dev1\u0000profile-1\u0000conv-old': <OfficialSessionRetiredRecord>[
      OfficialSessionRetiredRecord(
        sessionId: 'src-session-old',
        sessionGeneration: 1,
        authGeneration: 3,
        reason: 'rebuilt',
        retiredAtMs: 1500,
      ),
    ],
  },
);

OfficialMigrationBundle _bundle({
  int version = officialMigrationBundleVersion,
  String mode = OfficialMigrationModes.localOnly,
  bool withArchive = true,
}) => OfficialMigrationBundle(
  createdAtMs: 5000,
  mode: mode,
  sourceOwnerAccountId: _owner,
  aiProfiles: const <OfficialMigrationAiProfileRef>[
    OfficialMigrationAiProfileRef(
      sourceAiProfileId: _aiProfile,
      sourceAiAccountId: _aiAccount,
      displayName: '小鲸',
    ),
  ],
  mappingExport: _export(),
  taskCheckpoints: const <OfficialTaskCheckpoint>[
    OfficialTaskCheckpoint(
      slotId: 'slot-1',
      accountId: _owner,
      aiProfileId: _aiProfile,
      sessionId: 'src-session-1',
      dueAtMs: 100,
      validUntilMs: 1000,
      revision: 2,
      state: OfficialTaskCheckpointStates.scheduled,
      generation: 4,
      updatedAtMs: 10,
    ),
  ],
  unresolvedOperations: const <OfficialUnresolvedOperation>[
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
  approvedMemories: const <OfficialMigrationApprovedMemory>[
    OfficialMigrationApprovedMemory(
      memoryId: 'mem-1',
      aiProfileId: _aiProfile,
      scopeKey: 'scope-1',
    ),
  ],
  fileIndex: const <OfficialMigrationFileIndexEntry>[
    OfficialMigrationFileIndexEntry(id: 'att-1', size: 12, sha256: 'abc'),
  ],
  modelIndex: const <OfficialMigrationModelIndexEntry>[
    OfficialMigrationModelIndexEntry(assetId: 'vrm-1', size: 34, missing: true),
  ],
  sessionArchives: withArchive
      ? <OfficialMigrationArchiveEntry>[
          OfficialMigrationArchiveEntry(
            archiveId: 'a1',
            sessionId: 'src-session-1',
            aiProfileId: _aiProfile,
            ownerAccountId: _owner,
            bytes: Uint8List.fromList(utf8.encode('{"type":"session"}\n')),
          ),
        ]
      : const <OfficialMigrationArchiveEntry>[],
  bundleVersion: version,
);

Map<String, List<int>> _encoded([OfficialMigrationBundle? bundle]) =>
    OfficialMigrationBundleCodec.encode(bundle ?? _bundle());

Map<String, Object?> _manifest(Map<String, List<int>> files) =>
    (jsonDecode(utf8.decode(files[officialMigrationManifestFile]!)) as Map)
        .cast<String, Object?>();

Map<String, List<int>> _withManifest(
  Map<String, List<int>> files,
  Map<String, Object?> manifest,
) => <String, List<int>>{
  ...files,
  officialMigrationManifestFile: utf8.encode(jsonEncode(manifest)),
};

Matcher _bundleError(String code) => throwsA(
  isA<OfficialMigrationBundleException>().having(
    (error) => error.code,
    'code',
    code,
  ),
);

void main() {
  group('round trip', () {
    test('a local-only bundle works without any account or host', () {
      final bundle = _bundle();
      final files = OfficialMigrationBundleCodec.encode(bundle);
      final decoded = OfficialMigrationBundleCodec.decode(files);

      expect(decoded.mode, OfficialMigrationModes.localOnly);
      expect(decoded.sourceOwnerAccountId, _owner);
      expect(decoded.bundleDigest, hasLength(64));
      expect(
        decoded.bundleDigest,
        sha256Hex(utf8.encode(utf8.decode(files[officialMigrationSumsFile]!))),
      );
      expect(
        decoded.domains,
        <String>[
          'mappings',
          'taskCheckpoints',
          'unresolvedOperations',
          'approvedMemories',
          'fileIndex',
          'modelIndex',
          'sessionArchives',
        ],
      );
      expect(decoded.mappingExport!.ownerAccountId, _owner);
      expect(decoded.mappingExport!.mappings, hasLength(2));
      expect(decoded.taskCheckpoints.single.slotId, 'slot-1');
      expect(decoded.taskCheckpoints.single.state, 'scheduled');
      expect(decoded.unresolvedOperations.single.operationKey, 'op-1');
      expect(decoded.unresolvedOperations.single.readOnly, isTrue);
      expect(decoded.approvedMemories.single.memoryId, 'mem-1');
      expect(decoded.modelIndex.single.missing, isTrue);
      expect(decoded.sessionArchives.single.archiveId, 'a1');
      expect(decoded.sessionArchives.single.path, 'archives/a1.jsonl');
      expect(
        utf8.decode(decoded.sessionArchives.single.bytes),
        '{"type":"session"}\n',
      );
      expect(decoded.excluded, containsAll(officialMigrationRequiredExcludedDomains));

      // The digest is stable across another encode/decode round trip.
      final again = OfficialMigrationBundleCodec.decode(
        OfficialMigrationBundleCodec.encode(decoded),
      );
      expect(again.bundleDigest, decoded.bundleDigest);
      expect(
        OfficialMigrationBundleCodec.digestOf(decoded),
        decoded.bundleDigest,
      );
    });

    test('a bundle with only indexes/checkpoints (no mappings, no archive) is valid', () {
      final bundle = OfficialMigrationBundle(
        createdAtMs: 1,
        mode: OfficialMigrationModes.localOnly,
        sourceOwnerAccountId: _owner,
        aiProfiles: const <OfficialMigrationAiProfileRef>[],
        taskCheckpoints: _bundle().taskCheckpoints,
      );
      final decoded = OfficialMigrationBundleCodec.decode(
        OfficialMigrationBundleCodec.encode(bundle),
      );
      expect(decoded.mappingExport, isNull);
      expect(decoded.sessionArchives, isEmpty);
      expect(decoded.domains, <String>['taskCheckpoints']);
      expect(decoded.taskCheckpoints, hasLength(1));
    });

    test('SHA256SUMS lists every payload file once and never manifest/SHA256SUMS', () {
      final files = _encoded();
      final lines = const LineSplitter()
          .convert(utf8.decode(files[officialMigrationSumsFile]!))
          .where((line) => line.isNotEmpty)
          .toList();
      expect(lines, hasLength(files.length - 2));
      for (final line in lines) {
        final path = line.substring(66);
        expect(path, isNot(officialMigrationManifestFile));
        expect(path, isNot(officialMigrationSumsFile));
        expect(files.containsKey(path), isTrue);
      }
    });
  });

  group('version and manifest gates', () {
    test('old and unknown bundle versions are refused, never best-effort read', () {
      expect(
        () => OfficialMigrationBundleCodec.encode(_bundle(version: 0)),
        _bundleError(OfficialMigrationBundleCodes.bundleVersionUnsupported),
      );
      final files = _encoded();
      final manifest = _manifest(files);
      manifest['bundleVersion'] = 0;
      expect(
        () => OfficialMigrationBundleCodec.decode(_withManifest(files, manifest)),
        _bundleError(OfficialMigrationBundleCodes.bundleVersionUnsupported),
      );
      manifest['bundleVersion'] = 2;
      expect(
        () => OfficialMigrationBundleCodec.decode(_withManifest(files, manifest)),
        _bundleError(OfficialMigrationBundleCodes.bundleVersionUnsupported),
      );
    });

    test('manifest and SHA256SUMS are required', () {
      final files = _encoded();
      expect(
        () => OfficialMigrationBundleCodec.decode(
          Map<String, List<int>>.of(files)..remove(officialMigrationManifestFile),
        ),
        _bundleError(OfficialMigrationBundleCodes.manifestMissing),
      );
      expect(
        () => OfficialMigrationBundleCodec.decode(
          Map<String, List<int>>.of(files)..remove(officialMigrationSumsFile),
        ),
        _bundleError(OfficialMigrationBundleCodes.sumsMissing),
      );
    });

    test('forbidden domains are refused by name even in a valid manifest', () {
      final files = _encoded();
      final manifest = _manifest(files);
      final domains = (manifest['domains']! as Map).cast<String, Object?>();
      for (final forbidden in <String>[
        'deviceCredentials',
        'executionLeases',
        'pendingApprovals',
        'outboundQueues',
      ]) {
        final patched = Map<String, Object?>.of(domains)
          ..[forbidden] = <String, Object?>{
            'count': 0,
            'bytes': 0,
            'files': <Object?>[],
          };
        final next = Map<String, Object?>.of(manifest)..['domains'] = patched;
        expect(
          () => OfficialMigrationBundleCodec.decode(_withManifest(files, next)),
          _bundleError(OfficialMigrationBundleCodes.forbiddenDomain),
        );
      }
      final unknown = Map<String, Object?>.of(domains)
        ..['mystery'] = <String, Object?>{
          'count': 0,
          'bytes': 0,
          'files': <Object?>[],
        };
      final next = Map<String, Object?>.of(manifest)..['domains'] = unknown;
      expect(
        () => OfficialMigrationBundleCodec.decode(_withManifest(files, next)),
        _bundleError(OfficialMigrationBundleCodes.unknownDomain),
      );
    });

    test('the manifest must declare the required exclusions', () {
      final files = _encoded();
      final manifest = _manifest(files);
      manifest['excluded'] = <Object?>['deviceCredentials'];
      expect(
        () => OfficialMigrationBundleCodec.decode(_withManifest(files, manifest)),
        _bundleError(OfficialMigrationBundleCodes.manifestInvalid),
      );
    });

    test('unknown top-level manifest fields are refused', () {
      final files = _encoded();
      final manifest = _manifest(files);
      manifest['deviceToken'] = 'secret';
      expect(
        () => OfficialMigrationBundleCodec.decode(_withManifest(files, manifest)),
        _bundleError(OfficialMigrationBundleCodes.manifestInvalid),
      );
    });
  });

  group('file integrity and limits', () {
    test('tampered payload, size, missing/extra file and sums all fail closed', () {
      final files = _encoded();
      final checkpointPath = officialMigrationDomainPaths['taskCheckpoints']!;

      final tampered = <String, List<int>>{
        ...files,
        checkpointPath: <int>[...files[checkpointPath]!, 0x20],
      };
      expect(
        () => OfficialMigrationBundleCodec.decode(tampered),
        _bundleError(OfficialMigrationBundleCodes.sizeMismatch),
      );

      final flipped = <String, List<int>>{
        ...files,
        checkpointPath: <int>[...files[checkpointPath]!],
      };
      final bytes = flipped[checkpointPath]!;
      // Flip a byte inside a JSON string without changing the file length.
      bytes[bytes.length - 2] = bytes[bytes.length - 2] == 0x20 ? 0x21 : 0x20;
      expect(
        () => OfficialMigrationBundleCodec.decode(flipped),
        _bundleError(OfficialMigrationBundleCodes.digestMismatch),
      );

      final missing = Map<String, List<int>>.of(files)..remove(checkpointPath);
      expect(
        () => OfficialMigrationBundleCodec.decode(missing),
        _bundleError(OfficialMigrationBundleCodes.missingFile),
      );

      final extra = <String, List<int>>{
        ...files,
        'archives/extra.jsonl': utf8.encode('x'),
      };
      expect(
        () => OfficialMigrationBundleCodec.decode(extra),
        _bundleError(OfficialMigrationBundleCodes.unlistedFile),
      );

      final sums = utf8.decode(files[officialMigrationSumsFile]!);
      final mutatedSums = <String, List<int>>{
        ...files,
        officialMigrationSumsFile: utf8.encode(
          sums.replaceFirst(RegExp(r'^[0-9a-f]{64}'), '0' * 64),
        ),
      };
      expect(
        () => OfficialMigrationBundleCodec.decode(mutatedSums),
        _bundleError(OfficialMigrationBundleCodes.digestMismatch),
      );
    });

    test('path traversal / absolute / unlisted paths are refused', () {
      final files = _encoded();
      final manifest = _manifest(files);
      final domains = (manifest['domains']! as Map).cast<String, Object?>();
      final task = (domains['taskCheckpoints']! as Map).cast<String, Object?>();
      final filesList = (task['files']! as List).cast<Map<String, Object?>>();
      final patchedFile = Map<String, Object?>.of(filesList.single)
        ..['path'] = '../tasks/checkpoints.json';
      final patchedTask = Map<String, Object?>.of(task)
        ..['files'] = <Object?>[patchedFile];
      final patchedDomains = Map<String, Object?>.of(domains)
        ..['taskCheckpoints'] = patchedTask;
      final next = Map<String, Object?>.of(manifest)..['domains'] = patchedDomains;
      final patchedFiles = <String, List<int>>{
        ...files,
        '../tasks/checkpoints.json': files[officialMigrationDomainPaths['taskCheckpoints']!]!,
      };
      expect(
        () => OfficialMigrationBundleCodec.decode(_withManifest(patchedFiles, next)),
        _bundleError(OfficialMigrationBundleCodes.pathInvalid),
      );
    });

    test('size limits bound unpack work', () {
      final files = _encoded();
      expect(
        () => OfficialMigrationBundleCodec.decode(
          files,
          limits: const OfficialMigrationBundleLimits(maxFileBytes: 16),
        ),
        _bundleError(OfficialMigrationBundleCodes.limitExceeded),
      );
      expect(
        () => OfficialMigrationBundleCodec.decode(
          files,
          limits: const OfficialMigrationBundleLimits(maxFiles: 3),
        ),
        _bundleError(OfficialMigrationBundleCodes.limitExceeded),
      );
      expect(
        () => OfficialMigrationBundleCodec.decode(
          files,
          limits: const OfficialMigrationBundleLimits(maxManifestBytes: 16),
        ),
        _bundleError(OfficialMigrationBundleCodes.manifestTooLarge),
      );
    });
  });

  group('domain content', () {
    test('domain count mismatch is refused', () {
      final files = _encoded();
      final manifest = _manifest(files);
      final domains = (manifest['domains']! as Map).cast<String, Object?>();
      final task = (domains['taskCheckpoints']! as Map).cast<String, Object?>();
      task['count'] = 5;
      final next = Map<String, Object?>.of(manifest)
        ..['domains'] = <String, Object?>{...domains, 'taskCheckpoints': task};
      expect(
        () => OfficialMigrationBundleCodec.decode(_withManifest(files, next)),
        _bundleError(OfficialMigrationBundleCodes.domainCountMismatch),
      );
    });

    test('an unresolved operation may only be unknown/pending_verification', () {
      final bundle = OfficialMigrationBundle(
        createdAtMs: 1,
        mode: OfficialMigrationModes.localOnly,
        sourceOwnerAccountId: _owner,
        aiProfiles: const <OfficialMigrationAiProfileRef>[],
        unresolvedOperations: const <OfficialUnresolvedOperation>[
          OfficialUnresolvedOperation(
            operationKey: 'op-1',
            verificationState: 'succeeded',
          ),
        ],
      );
      final files = OfficialMigrationBundleCodec.encode(bundle);
      expect(
        () => OfficialMigrationBundleCodec.decode(files),
        _bundleError(OfficialMigrationBundleCodes.domainInvalid),
      );
    });

    test('duplicate entries and duplicate archive ids are refused on encode', () {
      final checkpoint = _bundle().taskCheckpoints.single;
      final duplicate = OfficialMigrationBundle(
        createdAtMs: 1,
        mode: OfficialMigrationModes.localOnly,
        sourceOwnerAccountId: _owner,
        aiProfiles: const <OfficialMigrationAiProfileRef>[],
        taskCheckpoints: <OfficialTaskCheckpoint>[checkpoint, checkpoint],
      );
      expect(
        () => OfficialMigrationBundleCodec.encode(duplicate),
        _bundleError(OfficialMigrationBundleCodes.domainInvalid),
      );
      final archive = OfficialMigrationArchiveEntry(
        archiveId: 'a1',
        sessionId: 's-1',
        bytes: Uint8List.fromList(utf8.encode('x')),
      );
      final duplicateArchive = OfficialMigrationBundle(
        createdAtMs: 1,
        mode: OfficialMigrationModes.localOnly,
        sourceOwnerAccountId: _owner,
        aiProfiles: const <OfficialMigrationAiProfileRef>[],
        sessionArchives: <OfficialMigrationArchiveEntry>[
          archive,
          OfficialMigrationArchiveEntry(
            archiveId: 'a1',
            sessionId: 's-2',
            bytes: Uint8List.fromList(utf8.encode('y')),
          ),
        ],
      );
      expect(
        () => OfficialMigrationBundleCodec.encode(duplicateArchive),
        _bundleError(OfficialMigrationBundleCodes.archiveInvalid),
      );
    });
  });
}
