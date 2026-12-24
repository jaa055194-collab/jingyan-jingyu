import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:client_flutter/features/lifecycle/export_package_flow.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/lifecycle_api.dart';
import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';

Uint8List _u8(String value) => Uint8List.fromList(utf8.encode(value));

/// A complete, internally consistent v2 export package fixture. Its manifest
/// bytes are exactly [manifestBytes], and [sha256sums] covers manifest + every
/// data file. Tests may load it into a fake transport, a fake store or a local
/// HTTP server.
class ExportPackageFixture {
  ExportPackageFixture._({
    required this.preflightJson,
    required this.packageJson,
    required this.files,
    required this.manifestBytes,
    required this.packageId,
  });

  final Map<String, Object?> preflightJson;
  final Map<String, Object?> packageJson;
  final Map<String, Uint8List> files;
  final Uint8List manifestBytes;
  final String packageId;

  /// Parsed through a JSON round trip, like the real host transport.
  late final LifecycleExportPreflightV2 preflight =
      LifecycleExportPreflightV2.fromJson(
        (jsonDecode(jsonEncode(preflightJson)) as Map).cast<String, Object?>(),
      );

  late final LifecycleExportPackage package = LifecycleExportPackage.fromJson(
    (jsonDecode(jsonEncode(packageJson)) as Map).cast<String, Object?>(),
  );

  int get chunkSizeBytes => package.chunkSizeBytes;
  int get totalBytes => package.totalBytes;
}

ExportPackageFixture buildExportPackageFixture({
  int chunkSizeBytes = 256 * 1024,
  int binarySize = 600 * 1024,
  int modelSize = 12 * 1024,
  String? tamperFileShaPath,
}) {
  final packageId = 'exp-fixture-1';
  final generatedAt = '2026-12-24T02:00:00.000Z';
  final binary = Uint8List.fromList(
    List<int>.generate(binarySize, (index) => index % 251),
  );
  final model = Uint8List.fromList(
    List<int>.generate(modelSize, (index) => index % 239),
  );
  final files = <String, Uint8List>{
    'attachments/att-big': binary,
    'attachments/att-empty': Uint8List(0),
    'attachments.json': _u8(
      jsonEncode({
        'attachments': [
          {
            'attachmentId': 'att-big',
            'kind': 'file',
            'size': binary.length,
            'bytesIncluded': true,
            'file': 'attachments/att-big',
          },
          {
            'attachmentId': 'att-empty',
            'kind': 'file',
            'size': 0,
            'bytesIncluded': true,
            'file': 'attachments/att-empty',
          },
        ],
      }),
    ),
    'conversations/conv-1.jsonl': _u8(
      '{"messageId":"m-1","seq":1,"body":{"text":"你好"}}\n'
      '{"messageId":"m-2","seq":2,"body":{"text":"再见"}}\n'
      '{"messageId":"m-3","seq":3,"body":{"text":"晚安"}}',
    ),
    'memories.json': _u8(
      jsonEncode({
        'memories': [
          {'memoryId': 'mem-1', 'tier': 'T0', 'text': '喜欢咖啡'},
        ],
        'excludedT2Count': 1,
      }),
    ),
    'models/index.json': _u8(
      jsonEncode({
        'assets': [
          {
            'assetId': 'model-ok',
            'displayName': '小鲸模型',
            'state': 'included',
            'file': 'models/model-ok.vrm',
          },
          {
            'assetId': 'model-missing',
            'displayName': '旧模型',
            'state': 'missing',
            'reason': 'bytesUnavailable',
          },
        ],
      }),
    ),
    'models/model-ok.vrm': model,
    'persona.json': _u8(
      jsonEncode({
        'personas': [
          {'aiProfileId': 'profile-src', 'name': '小鲸'},
        ],
      }),
    ),
  };

  String kindOf(String path) =>
      path == 'attachments.json' ||
          path == 'models/index.json' ||
          path == 'persona.json' ||
          path == 'memories.json' ||
          path.startsWith('conversations/')
      ? 'text'
      : 'binary';

  String domainOf(String path) {
    if (path == 'persona.json') return 'persona';
    if (path == 'memories.json') return 'memories';
    if (path.startsWith('conversations/')) return 'chatHistory';
    if (path == 'attachments.json' || path.startsWith('attachments/')) {
      return 'attachments';
    }
    if (path.startsWith('models/')) return 'uploadedModelAssets';
    return 'persona';
  }

  final paths = files.keys.toList()..sort();
  final fileList = <Map<String, Object?>>[];
  var totalBytes = 0;
  for (final path in paths) {
    final bytes = files[path]!;
    totalBytes += bytes.length;
    final actualSha = sha256.convert(bytes).toString();
    fileList.add({
      'path': path,
      'size': bytes.length,
      // Test hook: the manifest and SHA256SUMS agree on a wrong digest, so the
      // flow's final per-file verification (not the sums check) must catch it.
      'sha256': path == tamperFileShaPath
          ? sha256.convert(const <int>[]).toString()
          : actualSha,
      'kind': kindOf(path),
      'domain': domainOf(path),
      'chunkCount': bytes.isEmpty
          ? 0
          : (bytes.length + chunkSizeBytes - 1) ~/ chunkSizeBytes,
    });
  }

  final preflightDomains = <Map<String, Object?>>[
    {
      'id': 'chatHistory',
      'version': 2,
      'exportSupported': true,
      'importSupported': true,
      'summary': '会话与消息',
      'state': 'included',
      'counts': {'conversations': 1, 'messages': 3},
    },
    {
      'id': 'persona',
      'version': 2,
      'exportSupported': true,
      'importSupported': true,
      'summary': '人格',
      'state': 'included',
      'counts': {'count': 1},
    },
    {
      'id': 'memories',
      'version': 2,
      'exportSupported': true,
      'importSupported': true,
      'summary': '记忆',
      'state': 'included',
      'counts': {'count': 1, 'excludedT2': 1},
    },
    {
      'id': 'attachments',
      'version': 2,
      'exportSupported': true,
      'importSupported': true,
      'summary': '附件',
      'state': 'included',
      'counts': {'count': 2, 'bytes': binarySize},
    },
    {
      'id': 'aiProviders',
      'version': 2,
      'exportSupported': true,
      'importSupported': true,
      'summary': 'AI 配置',
      'state': 'excluded',
      'reason': 'sourceNotProvided',
    },
    {
      'id': 'uploadedModelAssets',
      'version': 2,
      'exportSupported': true,
      'importSupported': true,
      'summary': 'VRM 模型资产',
      'state': 'included',
      'counts': {'count': 2, 'bytes': modelSize},
    },
    {
      'id': 'accountSettings',
      'version': 2,
      'exportSupported': false,
      'importSupported': false,
      'summary': '账号设置',
      'boundary': '账号设置不随包迁移。',
      'state': 'unsupported',
    },
    {
      'id': 'deviceLocalModels',
      'version': 2,
      'exportSupported': false,
      'importSupported': false,
      'summary': '设备本地模型',
      'boundary': '设备本地模型不随包迁移。',
      'state': 'unsupported',
    },
  ];

  final preflightJson = <String, Object?>{
    'formatVersion': 2,
    'capabilityVersion': 2,
    'domains': preflightDomains,
    'includedDomains': [
      'chatHistory',
      'persona',
      'memories',
      'attachments',
      'uploadedModelAssets',
    ],
    'emptyDomains': <Object?>[],
    'excludedDomains': ['aiProviders'],
    'unsupportedDomains': [
      {'id': 'accountSettings', 'reason': '账号设置不随包迁移。'},
      {'id': 'deviceLocalModels', 'reason': '设备本地模型不随包迁移。'},
    ],
    'complete': false,
    'notes': const ['v2 包按域导出；账号设置与设备本地模型不随包迁移。'],
  };

  final missing = [
    {
      'domain': 'uploadedModelAssets',
      'assetId': 'model-missing',
      'displayName': '旧模型',
      'reason': 'bytesUnavailable',
    },
  ];
  final manifest = <String, Object?>{
    'formatVersion': 2,
    'capabilityVersion': 2,
    'packageId': packageId,
    'ownerAccountId': 'owner',
    'generatedAt': generatedAt,
    'chunkSizeBytes': chunkSizeBytes,
    'totalBytes': totalBytes,
    'counts': {
      'conversations': 1,
      'messages': 3,
      'memories': 1,
      'attachments': 2,
      'persona': 1,
      'providers': 0,
      'bindings': 0,
      'models': 1,
    },
    'excluded': {
      't2Memories': 1,
      'byokSecrets': 'stripped',
      'attachmentBytes': 0,
      'providerSecrets': 'placeholder',
      'modelBytesMissing': 1,
    },
    'missing': missing,
    'domains': preflightDomains,
    'files': fileList,
    'coverage': {
      'scope': 'accountData',
      'completeAccountExport': false,
      'supportedDomainsComplete': false,
      'includedDomains': [
        'chatHistory',
        'persona',
        'memories',
        'attachments',
        'uploadedModelAssets',
      ],
      'emptyDomains': <Object?>[],
      'partialDomains': ['uploadedModelAssets'],
      'excludedDomains': ['aiProviders'],
      'unsupportedDomains': [
        {'id': 'accountSettings', 'reason': '账号设置不随包迁移。'},
        {'id': 'deviceLocalModels', 'reason': '设备本地模型不随包迁移。'},
      ],
    },
  };
  final manifestBytes = Uint8List.fromList(utf8.encode(jsonEncode(manifest)));
  final digests = <String, String>{
    'manifest.json': sha256.convert(manifestBytes).toString(),
    for (final file in fileList)
      file['path']! as String: file['sha256']! as String,
  };
  final sums = (digests.keys.toList()..sort())
      .map((path) => '${digests[path]}  $path')
      .join('\n');

  final packageJson = <String, Object?>{
    'packageId': packageId,
    'formatVersion': 2,
    'capabilityVersion': 2,
    'ownerAccountId': 'owner',
    'generatedAt': generatedAt,
    'chunkSizeBytes': chunkSizeBytes,
    'totalBytes': totalBytes,
    'manifest': manifest,
    'sha256sums': sums,
    'files': fileList,
  };
  return ExportPackageFixture._(
    preflightJson: preflightJson,
    packageJson: packageJson,
    files: files,
    manifestBytes: manifestBytes,
    packageId: packageId,
  );
}

/// Fake transport matching the host contract, with hooks for the failure paths.
class FakeExportPackageTransport implements ExportPackageTransport {
  FakeExportPackageTransport(this.fixture);

  final ExportPackageFixture fixture;

  int preflightCalls = 0;
  int createCalls = 0;
  int getCalls = 0;
  int downloadCalls = 0;
  final List<String> downloadedPaths = [];
  final List<int> downloadedChunkIndexes = [];

  Object? preflightError;
  Object? createError;
  Object? getError;

  /// 0-based download-call index that answers conflict / not found / corrupt.
  int? conflictOnDownload;
  int? notFoundOnDownload;
  int? corruptOnDownload;

  /// When set, [createPackage] waits for it after recording the call.
  Completer<void>? createGate;

  @override
  Future<LifecycleExportPreflightV2> preflightV2({
    bool retryAuthentication = true,
  }) async {
    preflightCalls++;
    final error = preflightError;
    if (error != null) throw error;
    return fixture.preflight;
  }

  @override
  Future<LifecycleExportPackage> createPackage({
    bool retryAuthentication = true,
  }) async {
    createCalls++;
    final gate = createGate;
    if (gate != null) await gate.future;
    final error = createError;
    if (error != null) throw error;
    return fixture.package;
  }

  @override
  Future<LifecycleExportPackage> getPackage(
    String packageId, {
    bool retryAuthentication = true,
  }) async {
    getCalls++;
    final error = getError;
    if (error != null) throw error;
    return fixture.package;
  }

  @override
  Future<LifecycleExportChunk> downloadChunk({
    required String packageId,
    required String path,
    required int chunkIndex,
    required int maxChunkBytes,
  }) async {
    final call = downloadCalls++;
    downloadedPaths.add(path);
    downloadedChunkIndexes.add(chunkIndex);
    if (conflictOnDownload == call) {
      throw const HostRequestException(
        Failure(FailureCode.conflict, 'export package outdated'),
      );
    }
    if (notFoundOnDownload == call) {
      throw const HostRequestException(
        Failure(FailureCode.notFound, 'export package not found'),
      );
    }
    final package = fixture.package;
    final file = package.file(path);
    if (file == null) throw StateError('fixture has no file $path');
    final offset = chunkIndex * package.chunkSizeBytes;
    final end = offset + package.chunkSizeBytes > file.size
        ? file.size
        : offset + package.chunkSizeBytes;
    var bytes = Uint8List.fromList(fixture.files[path]!.sublist(offset, end));
    if (bytes.length > maxChunkBytes) {
      throw StateError('chunk exceeds the caller bound');
    }
    if (corruptOnDownload == call && bytes.isNotEmpty) {
      bytes[0] = bytes[0] ^ 0xff;
    }
    return LifecycleExportChunk(
      packageId: packageId,
      path: path,
      index: chunkIndex,
      chunkCount: file.chunkCount,
      offset: offset,
      fileSize: file.size,
      fileSha256: file.sha256,
      chunkSha256: sha256
          .convert(fixture.files[path]!.sublist(offset, end))
          .toString(),
      contentType: file.kind == 'binary'
          ? 'application/octet-stream'
          : 'text/plain; charset=utf-8',
      bytes: bytes,
    );
  }
}

class FakeBackupPackageStore implements BackupPackageStore {
  bool cancel = false;
  Object? error;
  int calls = 0;
  String? lastName;
  Uint8List? lastBytes;

  @override
  Future<SavedBackupPackage?> savePackage(
    String suggestedName,
    Uint8List bytes,
  ) async {
    calls++;
    lastName = suggestedName;
    lastBytes = Uint8List.fromList(bytes);
    final failure = error;
    if (failure != null) throw failure;
    if (cancel) return null;
    return SavedBackupPackage(name: suggestedName, bytes: bytes.length);
  }
}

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
