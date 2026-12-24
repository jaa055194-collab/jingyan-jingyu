import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:client_flutter/features/lifecycle/local_package_picker.dart';
import 'package:client_flutter/features/lifecycle/import_package_flow.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/lifecycle_api.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:jingyu_core/jingyu_core.dart';

Uint8List _u8(String value) => Uint8List.fromList(utf8.encode(value));

/// A complete, internally consistent v2 account package zip for recovery
/// tests. `chunkSizeBytes` is tiny so every file is multiple chunks.
class ImportPackageZipFixture {
  ImportPackageZipFixture._({
    required this.zipBytes,
    required this.manifest,
    required this.manifestBytes,
    required this.fileList,
    required this.totalBytes,
    required this.chunkSizeBytes,
  });

  final Uint8List zipBytes;
  final Map<String, Object?> manifest;
  final Uint8List manifestBytes;
  final List<Map<String, Object?>> fileList;
  final int totalBytes;
  final int chunkSizeBytes;

  String get packageId => manifest['packageId']! as String;

  Uint8List fileBytes(String path) {
    final archive = ZipDecoder().decodeBytes(zipBytes);
    for (final file in archive.files) {
      if (file.isFile && file.name == path) {
        return Uint8List.fromList(file.content as List<int>);
      }
    }
    throw StateError('fixture has no file $path');
  }
}

ImportPackageZipFixture buildImportPackageZipFixture({
  int chunkSizeBytes = 8,
  // Test hooks:
  String? swapFileShaPath, // manifest + sums agree on a wrong digest
  bool omitManifestFile = false, // manifest lists a file missing from the zip
  String sumsDigestPath = '', // break SHA256SUMS for one file
  bool addUndeclaredEntry = false, // extra zip entry not in manifest
  String manifestFormatVersion = 'v2', // 'v2' | 'v1' | 'bogus'
  bool declaredMissing = true,
}) {
  const packageId = 'exp-import-fixture-1';
  const generatedAt = '2026-12-24T02:00:00.000Z';
  final binary = Uint8List.fromList(
    List<int>.generate(20, (index) => (index * 7) % 251),
  );
  final files = <String, Uint8List>{
    'attachments/att-1': binary,
    'conversations/conv-1.jsonl': _u8(
      '{"messageId":"m-1","seq":1,"body":{"text":"你好"}}\n'
      '{"messageId":"m-2","seq":2,"body":{"text":"再见"}}',
    ),
    'memories.json': _u8(
      jsonEncode({
        'memories': [
          {'memoryId': 'mem-1', 'tier': 'T0', 'text': '喜欢咖啡'},
        ],
        'excludedT2Count': 0,
      }),
    ),
    'persona.json': _u8(
      jsonEncode({
        'personas': [
          {'aiProfileId': 'profile-src', 'name': '小鲸'},
        ],
      }),
    ),
  };

  String domainOf(String path) {
    if (path == 'persona.json') return 'persona';
    if (path == 'memories.json') return 'memories';
    if (path.startsWith('conversations/')) return 'chatHistory';
    return 'attachments';
  }

  final paths = files.keys.toList()..sort();
  final fileList = <Map<String, Object?>>[];
  var totalBytes = 0;
  for (final path in paths) {
    final bytes = files[path]!;
    totalBytes += bytes.length;
    fileList.add({
      'path': path,
      'size': bytes.length,
      'sha256': path == swapFileShaPath
          ? crypto.sha256.convert(const <int>[]).toString()
          : crypto.sha256.convert(bytes).toString(),
      'kind': path.startsWith('attachments/') ? 'binary' : 'text',
      'domain': domainOf(path),
      'chunkCount': (bytes.length + chunkSizeBytes - 1) ~/ chunkSizeBytes,
    });
  }

  final manifest = <String, Object?>{
    'formatVersion': manifestFormatVersion == 'v2' ? 2 : manifestFormatVersion,
    'capabilityVersion': 2,
    'packageId': packageId,
    'ownerAccountId': 'owner',
    'generatedAt': generatedAt,
    'chunkSizeBytes': chunkSizeBytes,
    'totalBytes': totalBytes,
    'counts': {
      'conversations': 1,
      'messages': 2,
      'memories': 1,
      'attachments': 1,
      'persona': 1,
      'providers': 0,
      'bindings': 0,
      'models': 1,
    },
    'missing': ?(declaredMissing
        ? [
            {
              'domain': 'uploadedModelAssets',
              'assetId': 'model-missing',
              'displayName': '旧模型',
              'reason': 'bytesUnavailable',
            },
          ]
        : null),
    'domains': const <Object?>[],
    'files': omitManifestFile
        ? fileList.where((file) => file['path'] != 'attachments/att-1').toList()
        : fileList,
    'coverage': {
      'scope': 'accountData',
      'completeAccountExport': true,
      'includedDomains': ['chatHistory', 'persona', 'memories', 'attachments'],
      'emptyDomains': <Object?>[],
      'partialDomains': <Object?>[],
      'excludedDomains': <Object?>[],
      'unsupportedDomains': <Object?>[],
    },
  };
  final manifestBytes = Uint8List.fromList(utf8.encode(jsonEncode(manifest)));

  final digests = <String, String>{
    'manifest.json': crypto.sha256.convert(manifestBytes).toString(),
    for (final file in fileList)
      file['path']! as String: sumsDigestPath == file['path']
          ? crypto.sha256.convert(const <int>[]).toString()
          : file['sha256']! as String,
  };
  final sums = (digests.keys.toList()..sort())
      .map((path) => '${digests[path]}  $path')
      .join('\n');

  final archive = Archive()
    ..addFile(ArchiveFile('manifest.json', manifestBytes.length, manifestBytes))
    ..addFile(ArchiveFile('SHA256SUMS', sums.length, utf8.encode(sums)));
  for (final path in paths) {
    if (omitManifestFile && path == swapFileShaPath) {
      continue;
    }
    if (omitManifestFile && path == 'attachments/att-1') {
      // manifest omits it, but the zip still contains it → undeclared entry.
      archive.addFile(ArchiveFile(path, files[path]!.length, files[path]!));
      continue;
    }
    archive.addFile(ArchiveFile(path, files[path]!.length, files[path]!));
  }
  if (addUndeclaredEntry) {
    archive.addFile(ArchiveFile('extra/secret.txt', 6, _u8('hidden')));
  }
  final zipBytes = ZipEncoder().encode(archive)!;
  return ImportPackageZipFixture._(
    zipBytes: Uint8List.fromList(zipBytes),
    manifest: manifest,
    manifestBytes: manifestBytes,
    fileList: fileList,
    totalBytes: totalBytes,
    chunkSizeBytes: chunkSizeBytes,
  );
}

/// Host-side import batch state machine per e1-pr2-contract.md, with failure
/// injection hooks for every step.
class FakeImportPackageTransport implements ImportPackageTransport {
  FakeImportPackageTransport(this.fixture);

  final ImportPackageZipFixture fixture;

  int registerCalls = 0;
  int chunkCalls = 0;
  int preflightCalls = 0;
  int mappingCalls = 0;
  int commitCalls = 0;
  int getBatchCalls = 0;

  static const String batchId = 'imp-fixture-1';
  static const String packageDigest =
      'a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2';

  /// Bytes already on the host at registration time (resume fixture).
  final Map<String, int> preUploaded = {};

  /// 0-based chunk-call index that throws the paired error.
  final Map<int, Object?> chunkErrorOn = {};
  Object? registerError;
  Object? preflightError;
  Object? mappingError;
  Object? commitError;

  /// When set, the Nth commit fails even though the host already published.
  bool published = false;
  Completer<void>? registerGate;
  Completer<void>? chunkGate;

  final List<({String batchId, String path, int offset, String sha256})>
  uploadRequests = [];
  final List<
    ({
      Map<String, Object?> manifest,
      String? manifestText,
      String sha256sums,
      int? mappingVersion,
      bool confirmCreateCopy,
    })
  >
  registerRequests = [];
  final List<Map<String, Map<String, Object?>>> mappingRequests = [];
  String? lastCommittedBatchId;

  /// Host Q5: batch ids actually created by the host (a refused copy
  /// confirmation must NOT add one).
  final List<String> createdBatchIds = [];

  /// Host Q5: highest mapping version already frozen/published. A register at a
  /// version above it without `confirmCreateCopy` answers 409 and creates no
  /// batch.
  int maxFrozenVersion = 0;

  /// Host Q5: make the next freezeMapping answer the copy-required 409.
  bool freezeCopyRequired = false;

  /// Batch id → reserved mapping version (host Q5 copies freeze at theirs).
  final Map<String, int> reservedVersions = {};

  List<Map<String, Object?>> _batchFiles({
    required bool includeAll,
    int? mappingVersion,
  }) => [
    for (final file in fixture.fileList)
      {
        ...file,
        'uploadedBytes': (preUploaded[file['path']] ?? 0).clamp(
          0,
          file['size']! as int,
        ),
        'verified':
            includeAll || (preUploaded[file['path']] ?? 0) == file['size'],
        'mappingVersion': ?mappingVersion,
      },
  ];

  @override
  Future<ImportBatch> registerPackage({
    required Map<String, Object?> manifest,
    String? manifestText,
    required String sha256sums,
    int? mappingVersion,
    bool confirmCreateCopy = false,
    bool retryAuthentication = true,
  }) async {
    registerCalls++;
    registerRequests.add((
      manifest: manifest,
      manifestText: manifestText,
      sha256sums: sha256sums,
      mappingVersion: mappingVersion,
      confirmCreateCopy: confirmCreateCopy,
    ));
    final gate = registerGate;
    if (gate != null) await gate.future;
    final error = registerError;
    if (error != null) throw error;
    if (mappingVersion != null &&
        mappingVersion > maxFrozenVersion &&
        !confirmCreateCopy) {
      // Host Q5: no batch is created without an explicit confirmation.
      throw HostRequestException(
        Failure(
          FailureCode.conflict,
          '宿主请求失败 (409)',
          details: {
            'reason': 'confirmCreateCopyRequired',
            'willCreateCopy': true,
            'mappingVersion': mappingVersion,
          },
        ),
      );
    }
    final id = mappingVersion == null
        ? batchId
        : '$batchId-copy-$mappingVersion';
    if (!createdBatchIds.contains(id)) createdBatchIds.add(id);
    reservedVersions[id] = mappingVersion ?? 0;
    return ImportBatch.fromJson({
      'batchId': id,
      'state': 'staged',
      'packageDigest': packageDigest,
      'mappingVersion': mappingVersion ?? 0,
      'files': _batchFiles(includeAll: false),
      'totalBytes': fixture.totalBytes,
      if (confirmCreateCopy) 'newCopy': true,
      if (confirmCreateCopy) 'copyOf': batchId,
    });
  }

  @override
  Future<ImportChunkReceipt> uploadChunk({
    required String batchId,
    required String path,
    required int offset,
    required String dataBase64,
    required String sha256,
    bool retryAuthentication = true,
  }) async {
    final call = chunkCalls++;
    uploadRequests.add((
      batchId: batchId,
      path: path,
      offset: offset,
      sha256: sha256,
    ));
    final gate = chunkGate;
    if (gate != null) await gate.future;
    final error = chunkErrorOn[call];
    if (error != null) throw error;
    final bytes = base64Decode(dataBase64);
    if (crypto.sha256.convert(bytes).toString() != sha256) {
      throw StateError('fake host: chunk digest mismatch');
    }
    final file = fixture.fileList.firstWhere((item) => item['path'] == path);
    final size = file['size']! as int;
    if (offset + bytes.length > size) {
      throw const HostRequestException(
        Failure(FailureCode.conflict, 'chunk conflict'),
      );
    }
    return ImportChunkReceipt.fromJson({
      'batchId': batchId,
      'path': path,
      'uploadedBytes': offset + bytes.length,
      'size': size,
      'verified': offset + bytes.length == size,
    });
  }

  @override
  Future<ImportPreflightResponse> preflightPackage(
    String batchId, {
    bool retryAuthentication = true,
  }) async {
    preflightCalls++;
    final error = preflightError;
    if (error != null) throw error;
    return ImportPreflightResponse.fromJson({
      'batchId': batchId,
      'state': 'staged',
      'ready': true,
      'packageDigest': packageDigest,
      'mappingVersion': reservedVersions[batchId] ?? 0,
      'files': _batchFiles(includeAll: true),
      'sourceAiProfiles': [
        {
          'sourceAiProfileId': 'profile-src',
          'sourceAiAccountId': 'ai-src',
          'displayName': '小鲸',
        },
        {
          'sourceAiProfileId': 'profile-old',
          'sourceAiAccountId': 'ai-old',
          'displayName': '老鲸',
        },
      ],
      'declaredMissing': [
        {'assetId': 'model-missing', 'reason': 'bytesUnavailable'},
      ],
      'blockers': const <Object?>[],
      'problems': const <Object?>[],
      'counts': {
        'conversations': 1,
        'messages': 2,
        'memories': 1,
        'attachments': 1,
        'persona': 1,
        'providers': 0,
        'bindings': 0,
        'models': 1,
      },
    });
  }

  @override
  Future<ImportMappingResponse> freezeMapping(
    String batchId, {
    required Map<String, Map<String, Object?>> aiMapping,
    bool retryAuthentication = true,
  }) async {
    mappingCalls++;
    final error = mappingError;
    if (error != null) throw error;
    if (freezeCopyRequired) {
      // Host Q5: this batch's mapping version is already frozen; a new mapping
      // needs an explicitly confirmed copy. No state changes here.
      freezeCopyRequired = false;
      throw HostRequestException(
        Failure(
          FailureCode.conflict,
          '宿主请求失败 (409)',
          details: const {
            'reason': 'confirmCreateCopyRequired',
            'willCreateCopy': true,
            'mappingVersion': 2,
          },
        ),
      );
    }
    mappingRequests.add(aiMapping);
    final targets = <String, String>{};
    final created = <Map<String, Object?>>[];
    for (final entry in aiMapping.entries) {
      final choice = entry.value;
      if (choice['create'] == true) {
        final target = 'ai-created-${entry.key}';
        targets[entry.key] = target;
        created.add({
          'sourceAiProfileId': entry.key,
          'targetAiProfileId': target,
          'targetAiAccountId': target,
        });
      } else {
        targets[entry.key] = choice['targetAiProfileId']! as String;
      }
    }
    frozenCreated = List<Map<String, Object?>>.unmodifiable(created);
    final reserved = reservedVersions[batchId] ?? 0;
    return ImportMappingResponse.fromJson({
      'batchId': batchId,
      'state': 'mapped',
      'mappingVersion': reserved >= 1 ? reserved : 1,
      'mappingDigest':
          'b1c2d3e4f5061728394a5b6c7d8e9f0a1b2c3d4e5f60718293a4b5c6d7e8f9a0b',
      'targetProfiles': targets,
      'createdProfiles': created,
    });
  }

  /// Created profiles from the last freezeMapping, reused by commit (the
  /// host binds create:true identities to the batch and reports them again).
  List<Map<String, Object?>> frozenCreated = const <Map<String, Object?>>[];

  @override
  Future<ImportCommitResponse> commitPackage(
    String batchId, {
    bool retryAuthentication = true,
  }) async {
    commitCalls++;
    final error = commitError;
    if (error != null) throw error;
    published = true;
    lastCommittedBatchId = batchId;
    return ImportCommitResponse.fromJson({
      'batchId': batchId,
      'state': 'published',
      'receipt': {
        'batchId': batchId,
        'packageDigest': packageDigest,
        'mappingVersion': 1,
      },
      'imported': {
        'persona': 1,
        'conversations': 1,
        'messages': 2,
        'memories': 1,
        'attachments': 1,
        'providers': 0,
        'bindings': 0,
        'models': 0,
      },
      'conflicts': [
        {
          'kind': 'conversation',
          'oldId': 'conv-1',
          'newId': 'conversation-target-1',
        },
      ],
      'memorySourceMissing': 1,
      'memoryWatermarkHits': 2,
      'createdProfiles': frozenCreated,
      'domains': [
        {'domain': 'persona', 'state': 'imported', 'count': 1},
        {'domain': 'chatHistory', 'state': 'imported', 'count': 1},
        {'domain': 'memories', 'state': 'imported', 'count': 1},
        {'domain': 'attachments', 'state': 'imported', 'count': 1},
      ],
    });
  }

  @override
  Future<ImportBatchStatus> getImportBatch(
    String batchId, {
    bool retryAuthentication = true,
  }) async {
    getBatchCalls++;
    final reserved = reservedVersions[batchId] ?? 0;
    return ImportBatchStatus.fromJson({
      'batchId': batchId,
      'state': published ? 'published' : 'staged',
      'mappingVersion': reserved >= 1 ? reserved : (published ? 1 : 0),
      if (published) 'receipt': {'batchId': batchId},
    });
  }
}

/// A picker whose bytes are already in memory (no platform dialog).
class FakeLocalPackagePicker implements LocalPackagePicker {
  FakeLocalPackagePicker(
    this.bytes, {
    this.name = 'jingyu-account-package.zip',
  });

  Uint8List? bytes;
  String name;
  int calls = 0;
  bool cancel = false;

  @override
  Future<PickedLocalPackage?> pick() async {
    calls++;
    final data = bytes;
    if (cancel || data == null) return null;
    return PickedLocalPackage(name: name, bytes: data);
  }
}

/// Fixed target list for mapping tests / widget pumps.
List<ImportTargetProfile> fixtureImportTargets() => const [
  ImportTargetProfile(id: 'ai-target-1', displayName: '新鲸'),
  ImportTargetProfile(id: 'ai-target-2', displayName: '旧鲸'),
];

Map<String, Object?> fixtureQuotaJson() => {
  'usedBytes': 5 * 1024 * 1024,
  'quotaBytes': 20 * 1024 * 1024 * 1024,
  'diskFreeBytes': 100 * 1024 * 1024 * 1024,
  'diskTotalBytes': 200 * 1024 * 1024 * 1024,
};

Map<String, Object?> fixtureSurveyJson() => {
  'objectCounts': {'conversations': 1, 'messages': 3},
  'momentsToAnonymize': 0,
  'totalObjects': 4,
};

Map<String, Object?> fixtureCleanupJson() => {
  'dayKey': '2026-12-24',
  'remindSoon': {'video': 0, 'voice': 0},
  'expiring': {'video': 0, 'voice': 0},
  'totalHeld': {'video': 0, 'voice': 0},
};
