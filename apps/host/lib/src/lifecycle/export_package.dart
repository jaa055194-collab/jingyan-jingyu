/// R3/E1：v2 账号导出包（可离线恢复的二进制包）。
///
/// 与 v1 JSON 包（[ExportService]，四域、1 MiB 传输预算）并存：
/// * v2 包文件：`manifest.json`、`SHA256SUMS`、`conversations/<id>.jsonl`、
///   `persona.json`、`memories.json`、`attachments.json`（索引）、
///   `attachments/<id>`（二进制字节）、`ai_config.json`（非密钥 AI 配置）、
///   `models/index.json`、`models/<assetId>.vrm`（VRM 字节）。
/// * 预检/清单/进度走 JSON，字节走有界分块（默认 256 KiB），清单逐文件记录
///   相对路径、大小与 sha256；空文件 chunkCount=0。
/// * 导出开始时冻结范围（沿用 A4 `ExportAttachmentHolds`），按 A1 可见性导出；
///   每次清单/分块读取按当前授权重算范围指纹，授权或数据变化后旧包立即失效
///   （conflict，客户端需重新创建），避免把旧清单当成仍然有效的下载凭据。
/// * VRM 只导出本人已完成的资产，经 [ExportModelAssetSource] 端口读取（由装配层
///   适配 W7 的 `VrmAssetService`，与普通上传共用服务层配额/串行裁决）；源端字节
///   缺失或摘要不符的模型记 `missing`，不随包携带。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';

import 'export.dart';
import 'export_capabilities.dart';
import 'owner_ai_config_export_source.dart';

/// 导出侧模型资产投影（装配层把 `VrmAssetMeta` 映射到此）。
class ExportModelAsset {
  const ExportModelAsset({
    required this.assetId,
    required this.sha256,
    required this.sizeBytes,
    required this.visibility,
    required this.createdAt,
    required this.updatedAt,
    this.displayName,
  });

  final String assetId;
  final String? displayName;
  final String sha256;
  final int sizeBytes;
  final String visibility;
  final DateTime createdAt;
  final DateTime updatedAt;
}

/// 导出侧模型资产端口：只列已完成资产并按服务层授权读取字节。
abstract interface class ExportModelAssetSource {
  Future<List<ExportModelAsset>> listCompleted(String ownerAccountId);

  Future<Uint8List?> readBytes(String ownerAccountId, ExportModelAsset asset);
}

/// 导出包内的一个文件（数据文件，不含 manifest/SHA256SUMS）。
class ExportPackageFileInfo {
  const ExportPackageFileInfo({
    required this.path,
    required this.size,
    required this.sha256,
    required this.kind,
    required this.domain,
  });

  final String path;
  final int size;
  final String sha256;
  final String kind;
  final String domain;

  int chunkCount(int chunkSize) =>
      size == 0 ? 0 : (size + chunkSize - 1) ~/ chunkSize;

  Map<String, Object?> toJson(int chunkSize) => <String, Object?>{
    'path': path,
    'size': size,
    'sha256': sha256,
    'kind': kind,
    'domain': domain,
    'chunkCount': chunkCount(chunkSize),
  };
}

/// 导出包的文件存储（包私有目录）。
abstract interface class ExportPackageStore {
  Future<void> write(String packageId, String path, List<int> bytes);

  Future<Uint8List?> readRange(
    String packageId,
    String path,
    int offset,
    int length,
  );

  Future<void> deletePackage(String packageId);

  Future<void> clear();
}

/// 仅用于测试的内存存储。
class InMemoryExportPackageStore implements ExportPackageStore {
  final Map<String, Map<String, Uint8List>> _files = {};

  Map<String, Uint8List> filesOf(String packageId) =>
      Map.unmodifiable(_files[packageId] ?? const {});

  @override
  Future<void> write(String packageId, String path, List<int> bytes) async {
    _files.putIfAbsent(packageId, () => {})[path] = Uint8List.fromList(bytes);
  }

  @override
  Future<Uint8List?> readRange(
    String packageId,
    String path,
    int offset,
    int length,
  ) async {
    final file = _files[packageId]?[path];
    if (file == null) return null;
    final end = offset + length > file.length ? file.length : offset + length;
    if (offset > end) return null;
    return Uint8List.fromList(file.sublist(offset, end));
  }

  @override
  Future<void> deletePackage(String packageId) async {
    _files.remove(packageId);
  }

  @override
  Future<void> clear() async {
    _files.clear();
  }
}

/// 磁盘存储：`<root>/<packageId>/<path>`；拒绝路径穿越。
class DiskExportPackageStore implements ExportPackageStore {
  DiskExportPackageStore({required Directory rootDirectory})
    : _root = rootDirectory;

  final Directory _root;

  String _safePath(String packageId, String path) {
    if (packageId.isEmpty ||
        packageId.contains('/') ||
        packageId.contains('\\') ||
        packageId.contains('..')) {
      throw ArgumentError('bad package id');
    }
    if (path.isEmpty) return '${_root.path}/$packageId';
    if (path.startsWith('/') ||
        path.contains('\\') ||
        path.split('/').any((part) => part == '..' || part.isEmpty)) {
      throw ArgumentError('bad package file path');
    }
    return '${_root.path}/$packageId/$path';
  }

  @override
  Future<void> write(String packageId, String path, List<int> bytes) async {
    final file = File(_safePath(packageId, path));
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes, flush: true);
  }

  @override
  Future<Uint8List?> readRange(
    String packageId,
    String path,
    int offset,
    int length,
  ) async {
    final file = File(_safePath(packageId, path));
    if (!await file.exists()) return null;
    final handle = await file.open();
    try {
      await handle.setPosition(offset);
      return await handle.read(length);
    } finally {
      await handle.close();
    }
  }

  @override
  Future<void> deletePackage(String packageId) async {
    final dir = Directory(_safePath(packageId, ''));
    if (await dir.exists()) await dir.delete(recursive: true);
  }

  @override
  Future<void> clear() async {
    if (await _root.exists()) await _root.delete(recursive: true);
  }
}

/// 已创建导出包的状态（manifest 与分块清单随创建响应返回）。
class ExportPackageJob {
  const ExportPackageJob({
    required this.packageId,
    required this.ownerAccountId,
    required this.generatedAt,
    required this.manifest,
    required this.sha256sums,
    required this.files,
    required this.fingerprint,
    required this.totalBytes,
    required this.chunkSizeBytes,
  });

  final String packageId;
  final String ownerAccountId;
  final DateTime generatedAt;
  final Map<String, Object?> manifest;
  final String sha256sums;
  final Map<String, ExportPackageFileInfo> files;
  final String fingerprint;
  final int totalBytes;
  final int chunkSizeBytes;

  Map<String, Object?> toJson() => <String, Object?>{
    'packageId': packageId,
    'formatVersion': 2,
    'capabilityVersion': exportCapabilityVersionV2,
    'ownerAccountId': ownerAccountId,
    'generatedAt': generatedAt.toUtc().toIso8601String(),
    'chunkSizeBytes': chunkSizeBytes,
    'totalBytes': totalBytes,
    'manifest': manifest,
    'sha256sums': sha256sums,
    'files': [
      for (final path in files.keys.toList()..sort())
        files[path]!.toJson(chunkSizeBytes),
    ],
  };
}

/// 一个分块读取结果。
class ExportPackageChunk {
  const ExportPackageChunk({
    required this.path,
    required this.index,
    required this.chunkCount,
    required this.offset,
    required this.fileSize,
    required this.fileSha256,
    required this.chunkSha256,
    required this.contentType,
    required this.bytes,
  });

  final String path;
  final int index;
  final int chunkCount;
  final int offset;
  final int fileSize;
  final String fileSha256;
  final String chunkSha256;
  final String contentType;
  final Uint8List bytes;
}

class _ExportOutdated implements Exception {
  const _ExportOutdated();
}

/// v2 导出包服务：预检、创建（冻结范围并落盘）、清单查询与分块下载。
class ExportPackageService {
  ExportPackageService({
    required ExportSource source,
    required this.clock,
    required ExportPackageStore store,
    ExportModelAssetSource? models,
    AiConfigExportSource? aiConfig,
    this.chunkSizeBytes = 256 * 1024,
    this.ttl = const Duration(hours: 1),
  }) : _source = source,
       _store = store,
       _models = models,
       _aiConfig = aiConfig;

  final ExportSource _source;
  final Clock clock;
  final ExportPackageStore _store;
  final ExportModelAssetSource? _models;
  final AiConfigExportSource? _aiConfig;
  final int chunkSizeBytes;
  final Duration ttl;

  final Map<String, ExportPackageJob> _jobs = <String, ExportPackageJob>{};

  static const String manifestFile = 'manifest.json';
  static const String checksumsFile = 'SHA256SUMS';
  static const int formatVersion = 2;

  static String _newPackageId() {
    final random = Random.secure();
    final bytes = List<int>.generate(16, (_) => random.nextInt(256));
    return 'exp-${base64Url.encode(bytes).replaceAll('=', '')}';
  }

  // --- 预检 ------------------------------------------------------------------

  Future<Result<Map<String, Object?>>> preflight(String ownerAccountId) async {
    if (ownerAccountId.trim().isEmpty) {
      return err(FailureCode.invalidArgument, '账号标识不能为空');
    }
    try {
      final persona = await _source.persona(ownerAccountId);
      final conversations = await _source.conversations(ownerAccountId);
      final memories = await _source.memories(ownerAccountId);
      final attachments = await _source.attachments(ownerAccountId);
      final aiConfig = _aiConfig;
      final ai = aiConfig == null
          ? null
          : await aiConfig.aiConfig(ownerAccountId);
      final models = await _modelMetas(ownerAccountId);
      final messageCount = conversations.fold<int>(
        0,
        (sum, conversation) => sum + conversation.messages.length,
      );
      var exportedMemories = 0;
      var excludedT2 = 0;
      for (final memory in memories) {
        if (memory['tier'] == 'T2') {
          excludedT2++;
        } else {
          exportedMemories++;
        }
      }
      final attachmentBytes = attachments.fold<int>(
        0,
        (sum, entry) => sum + ((entry['size'] as num?)?.toInt() ?? 0),
      );
      final modelBytes = models.fold<int>(
        0,
        (sum, meta) => sum + meta.sizeBytes,
      );
      final providers = (ai?['providers'] as List?)?.length ?? 0;
      final bindings = (ai?['bindings'] as List?)?.length ?? 0;

      final included = <String>[];
      final empty = <String>[];
      final excluded = <String>[];
      final unsupported = <Map<String, Object?>>[];
      final domains = <Map<String, Object?>>[];
      for (final capability in exportDomainCapabilitiesV2) {
        final entry = capability.toJson();
        if (!capability.exportSupported) {
          entry['state'] = 'unsupported';
          unsupported.add(<String, Object?>{
            'id': capability.id,
            'reason': capability.boundary ?? capability.summary,
          });
          domains.add(entry);
          continue;
        }
        if (capability.id == 'aiProviders' && _aiConfig == null ||
            capability.id == 'uploadedModelAssets' && _models == null) {
          entry['state'] = 'excluded';
          entry['reason'] = 'sourceNotProvided';
          excluded.add(capability.id);
          domains.add(entry);
          continue;
        }
        final counts = switch (capability.id) {
          'chatHistory' => <String, Object?>{
            'conversations': conversations.length,
            'messages': messageCount,
          },
          'persona' => <String, Object?>{
            'count': personaEntryCount(persona ?? const {}),
          },
          'memories' => <String, Object?>{
            'count': exportedMemories,
            'excludedT2': excludedT2,
          },
          'attachments' => <String, Object?>{
            'count': attachments.length,
            'bytes': attachmentBytes,
          },
          'aiProviders' => <String, Object?>{
            'providers': providers,
            'bindings': bindings,
          },
          'uploadedModelAssets' => <String, Object?>{
            'count': models.length,
            'bytes': modelBytes,
          },
          _ => const <String, Object?>{},
        };
        final hasData = switch (capability.id) {
          'chatHistory' => conversations.isNotEmpty,
          'persona' => (counts['count'] as num) > 0,
          'memories' => exportedMemories > 0,
          'attachments' => attachments.isNotEmpty,
          'aiProviders' => providers > 0 || bindings > 0,
          'uploadedModelAssets' => models.isNotEmpty,
          _ => false,
        };
        entry['counts'] = counts;
        entry['state'] = hasData ? 'included' : 'empty';
        (hasData ? included : empty).add(capability.id);
        domains.add(entry);
      }
      return Ok(<String, Object?>{
        'formatVersion': formatVersion,
        'capabilityVersion': exportCapabilityVersionV2,
        'domains': domains,
        'includedDomains': included,
        'emptyDomains': empty,
        'excludedDomains': excluded,
        'unsupportedDomains': unsupported,
        'complete': unsupported.isEmpty && excluded.isEmpty,
        'notes': const <String>[
          'v2 包为可离线恢复的二进制包：预检/清单/进度走 JSON，字节按 256 KiB 分块下载。',
          '附件与模型字节的缺件以实际导出清单为准，预检不伪造可恢复。',
          '账号设置与设备本地模型不随包迁移。',
          '有机体动作偏好默认不随包迁移：新实例按安全默认（需确认）初始化并需重新授权；旧备份恢复按独立证据只收紧重放撤权。',
          '有机体实例头/来源游标/初始化回执按目标实例重新建立，不随包迁移。',
        ],
      });
    } catch (_) {
      return err(FailureCode.internal, 'Could not build export preflight');
    }
  }

  // --- 创建 ------------------------------------------------------------------

  Future<Result<ExportPackageJob>> create(String ownerAccountId) async {
    if (ownerAccountId.trim().isEmpty) {
      return err(FailureCode.invalidArgument, '账号标识不能为空');
    }
    final packageId = _newPackageId();
    final holds = _source is ExportAttachmentHolds
        ? _source as ExportAttachmentHolds
        : null;
    String? holderId;
    try {
      holderId = await holds?.beginAttachmentHold(ownerAccountId);
      final job = await _buildPackage(ownerAccountId, packageId);
      _jobs[packageId] = job;
      // 同账号只保留最新导出任务：旧任务与旧清单立即失效。
      final stale = _jobs.values
          .where(
            (other) =>
                other.ownerAccountId == ownerAccountId &&
                other.packageId != packageId,
          )
          .toList();
      for (final other in stale) {
        _jobs.remove(other.packageId);
        await _store.deletePackage(other.packageId);
      }
      await _evictExpired();
      return Ok(job);
    } on _ExportOutdated {
      return err(FailureCode.conflict, 'export scope changed');
    } catch (_) {
      try {
        await _store.deletePackage(packageId);
      } catch (_) {}
      return err(FailureCode.internal, 'Could not build export package');
    } finally {
      final active = holderId;
      if (holds != null && active != null) {
        try {
          await holds.endAttachmentHold(ownerAccountId, active);
        } catch (_) {}
      }
    }
  }

  Future<ExportPackageJob> _buildPackage(
    String ownerAccountId,
    String packageId,
  ) async {
    final generatedAt = clock.now().toUtc();
    final files = <String, ExportPackageFileInfo>{};
    Future<void> add(
      String path,
      List<int> bytes,
      String domain,
      String kind,
    ) async {
      await _store.write(packageId, path, bytes);
      files[path] = ExportPackageFileInfo(
        path: path,
        size: bytes.length,
        sha256: sha256.convert(bytes).toString(),
        kind: kind,
        domain: domain,
      );
    }

    // 人格（不含密钥）。
    final persona = sanitizeForExport(
      await _source.persona(ownerAccountId) ?? const <String, Object?>{},
    );
    await add(
      'persona.json',
      utf8.encode(jsonEncode(persona)),
      'persona',
      'text',
    );

    // 会话与消息（可见后缀 + 删除空洞证明）。
    final conversations = await _source.conversations(ownerAccountId);
    var messageCount = 0;
    for (final conversation in conversations) {
      messageCount += conversation.messages.length;
      await add(
        'conversations/${conversation.conversationId}.jsonl',
        utf8.encode(
          conversation.messages.map((m) => jsonEncode(m.toJson())).join('\n'),
        ),
        'chatHistory',
        'text',
      );
    }

    // 记忆：剔除 T2，只计数。
    final memories = <Map<String, Object?>>[];
    var excludedT2 = 0;
    for (final memory in await _source.memories(ownerAccountId)) {
      if ((memory['tier'] as String?) == 'T2') {
        excludedT2++;
        continue;
      }
      memories.add(sanitizeForExport(memory));
    }
    await add(
      'memories.json',
      utf8.encode(
        jsonEncode({'memories': memories, 'excludedT2Count': excludedT2}),
      ),
      'memories',
      'text',
    );

    // 附件索引 + 独立字节文件。
    final attachmentEntries = <Map<String, Object?>>[];
    var attachmentBytesTotal = 0;
    var attachmentMissing = 0;
    for (final raw in await _source.attachments(ownerAccountId)) {
      final entry = sanitizeForExport(raw);
      entry.remove('blobBase64');
      final id = entry['attachmentId'];
      final size = entry['size'];
      final digest = entry['sha256'];
      var included = false;
      if (id is String &&
          id.isNotEmpty &&
          size is int &&
          size >= 0 &&
          digest is String &&
          digest.isNotEmpty) {
        final bytes = await _attachmentBytes(
          ownerAccountId,
          entry,
          size,
          digest,
        );
        if (bytes != null) {
          await add('attachments/$id', bytes, 'attachments', 'binary');
          included = true;
          attachmentBytesTotal += bytes.length;
        }
      }
      entry['bytesIncluded'] = included;
      if (included) {
        entry['file'] = 'attachments/$id';
      } else {
        attachmentMissing++;
      }
      attachmentEntries.add(entry);
    }
    await add(
      'attachments.json',
      utf8.encode(jsonEncode({'attachments': attachmentEntries})),
      'attachments',
      'text',
    );

    // 非密钥 AI 配置。
    Map<String, Object?> ai = const <String, Object?>{};
    final aiConfig = _aiConfig;
    if (aiConfig != null) {
      ai = await aiConfig.aiConfig(ownerAccountId);
      await add(
        'ai_config.json',
        utf8.encode(jsonEncode(ai)),
        'aiProviders',
        'text',
      );
    }

    // 服务端模型资产：只导出已完成且字节/摘要可核验的模型。
    final modelIndex = <Map<String, Object?>>[];
    final missingModels = <Map<String, Object?>>[];
    var modelBytesTotal = 0;
    if (_models != null) {
      for (final meta in await _modelMetas(ownerAccountId)) {
        final bytes = await _modelBytes(ownerAccountId, meta);
        if (bytes == null) {
          missingModels.add(<String, Object?>{
            'domain': 'uploadedModelAssets',
            'assetId': meta.assetId,
            'displayName': meta.displayName,
            'reason': 'bytesUnavailable',
          });
          modelIndex.add(<String, Object?>{
            'assetId': meta.assetId,
            'displayName': meta.displayName,
            'sha256': meta.sha256,
            'sizeBytes': meta.sizeBytes,
            'state': 'missing',
            'reason': 'bytesUnavailable',
          });
          continue;
        }
        await add(
          'models/${meta.assetId}.vrm',
          bytes,
          'uploadedModelAssets',
          'binary',
        );
        modelBytesTotal += bytes.length;
        modelIndex.add(<String, Object?>{
          'assetId': meta.assetId,
          'displayName': meta.displayName,
          'sha256': meta.sha256,
          'sizeBytes': meta.sizeBytes,
          'visibility': meta.visibility,
          'state': 'included',
          'file': 'models/${meta.assetId}.vrm',
          'createdAt': meta.createdAt.toUtc().toIso8601String(),
          'updatedAt': meta.updatedAt.toUtc().toIso8601String(),
        });
      }
      await add(
        'models/index.json',
        utf8.encode(jsonEncode({'assets': modelIndex})),
        'uploadedModelAssets',
        'text',
      );
    }

    final providers = (ai['providers'] as List?)?.length ?? 0;
    final bindings = (ai['bindings'] as List?)?.length ?? 0;
    final domains = <Map<String, Object?>>[];
    final included = <String>[];
    final empty = <String>[];
    final partial = <String>[];
    final excluded = <String>[];
    final unsupported = <Map<String, Object?>>[];
    for (final capability in exportDomainCapabilitiesV2) {
      final entry = capability.toJson();
      if (!capability.exportSupported) {
        entry['state'] = 'unsupported';
        unsupported.add(<String, Object?>{
          'id': capability.id,
          'reason': capability.boundary ?? capability.summary,
        });
        domains.add(entry);
        continue;
      }
      if (capability.id == 'aiProviders' && _aiConfig == null ||
          capability.id == 'uploadedModelAssets' && _models == null) {
        entry['state'] = 'excluded';
        entry['reason'] = 'sourceNotProvided';
        excluded.add(capability.id);
        domains.add(entry);
        continue;
      }
      final domainFiles =
          files.values.where((file) => file.domain == capability.id).toList()
            ..sort((a, b) => a.path.compareTo(b.path));
      entry['files'] = [
        for (final file in domainFiles) file.toJson(chunkSizeBytes),
      ];
      switch (capability.id) {
        case 'chatHistory':
          entry['counts'] = {
            'conversations': conversations.length,
            'messages': messageCount,
          };
          entry['state'] = conversations.isEmpty ? 'empty' : 'included';
        case 'persona':
          entry['counts'] = {'count': personaEntryCount(persona)};
          entry['state'] = personaEntryCount(persona) == 0
              ? 'empty'
              : 'included';
        case 'memories':
          entry['counts'] = {
            'count': memories.length,
            'excludedT2': excludedT2,
          };
          entry['state'] = memories.isEmpty ? 'empty' : 'included';
        case 'attachments':
          entry['counts'] = {
            'count': attachmentEntries.length,
            'bytes': attachmentBytesTotal,
            'bytesMissing': attachmentMissing,
          };
          entry['state'] = attachmentEntries.isEmpty ? 'empty' : 'included';
          if (attachmentMissing > 0) {
            entry['partial'] = true;
            partial.add(capability.id);
          }
        case 'aiProviders':
          entry['counts'] = {'providers': providers, 'bindings': bindings};
          entry['state'] = providers == 0 && bindings == 0
              ? 'empty'
              : 'included';
        case 'uploadedModelAssets':
          entry['counts'] = {
            'count': modelIndex
                .where((asset) => asset['state'] == 'included')
                .length,
            'bytes': modelBytesTotal,
            'missing': missingModels.length,
          };
          entry['state'] = modelIndex.isEmpty ? 'empty' : 'included';
          if (missingModels.isNotEmpty) {
            entry['partial'] = true;
            partial.add(capability.id);
          }
          if (missingModels.isNotEmpty) entry['missing'] = missingModels;
      }
      if (entry['state'] == 'included') {
        included.add(capability.id);
      } else if (entry['state'] == 'empty') {
        empty.add(capability.id);
      }
      domains.add(entry);
    }

    final totalBytes = files.values.fold<int>(
      0,
      (sum, file) => sum + file.size,
    );
    final manifest = <String, Object?>{
      'formatVersion': formatVersion,
      'capabilityVersion': exportCapabilityVersionV2,
      'packageId': packageId,
      'ownerAccountId': ownerAccountId,
      'generatedAt': generatedAt.toIso8601String(),
      'chunkSizeBytes': chunkSizeBytes,
      'totalBytes': totalBytes,
      'counts': {
        'conversations': conversations.length,
        'messages': messageCount,
        'memories': memories.length,
        'attachments': attachmentEntries.length,
        'persona': personaEntryCount(persona),
        'providers': providers,
        'bindings': bindings,
        'models': modelIndex
            .where((asset) => asset['state'] == 'included')
            .length,
      },
      'excluded': {
        't2Memories': excludedT2,
        'byokSecrets': 'stripped',
        'attachmentBytes': attachmentMissing,
        'providerSecrets': 'placeholder',
        'modelBytesMissing': missingModels.length,
      },
      'missing': missingModels,
      'domains': domains,
      'files': [
        for (final path in files.keys.toList()..sort())
          files[path]!.toJson(chunkSizeBytes),
      ],
      'coverage': <String, Object?>{
        'scope': 'accountData',
        'completeAccountExport':
            unsupported.isEmpty && excluded.isEmpty && partial.isEmpty,
        'supportedDomainsComplete': excluded.isEmpty && partial.isEmpty,
        'includedDomains': included,
        'emptyDomains': empty,
        'partialDomains': partial,
        'excludedDomains': excluded,
        'unsupportedDomains': unsupported,
      },
    };
    final manifestBytes = utf8.encode(jsonEncode(manifest));
    await _store.write(packageId, manifestFile, manifestBytes);

    // SHA256SUMS：覆盖所有数据文件与 manifest（不含自身）。
    final digests = <String, String>{
      for (final entry in files.entries) entry.key: entry.value.sha256,
      manifestFile: sha256.convert(manifestBytes).toString(),
    };
    final sumsText = (digests.keys.toList()..sort())
        .map((path) => '${digests[path]}  $path')
        .join('\n');
    await _store.write(packageId, checksumsFile, utf8.encode(sumsText));

    return ExportPackageJob(
      packageId: packageId,
      ownerAccountId: ownerAccountId,
      generatedAt: generatedAt,
      manifest: manifest,
      sha256sums: sumsText,
      files: files,
      fingerprint: await _fingerprint(ownerAccountId),
      totalBytes: totalBytes,
      chunkSizeBytes: chunkSizeBytes,
    );
  }

  // --- 清单与分块 ------------------------------------------------------------

  Future<Result<ExportPackageJob>> status(
    String ownerAccountId,
    String packageId,
  ) async {
    final job = _jobs[packageId];
    if (job == null || job.ownerAccountId != ownerAccountId) {
      return err(FailureCode.notFound, 'export package not found');
    }
    try {
      await _verifyFresh(job);
      return Ok(job);
    } on _ExportOutdated {
      return err(FailureCode.conflict, 'export package outdated');
    } catch (_) {
      return err(FailureCode.internal, 'export package unavailable');
    }
  }

  Future<Result<ExportPackageChunk>> readChunk(
    String ownerAccountId,
    String packageId,
    String path,
    int index,
  ) async {
    final job = _jobs[packageId];
    if (job == null || job.ownerAccountId != ownerAccountId) {
      return err(FailureCode.notFound, 'export package not found');
    }
    try {
      await _verifyFresh(job);
    } on _ExportOutdated {
      return err(FailureCode.conflict, 'export package outdated');
    }
    final info = job.files[path];
    if (info == null) {
      return err(FailureCode.invalidArgument, 'bad export file path');
    }
    final count = info.chunkCount(chunkSizeBytes);
    if (index < 0 || index >= count) {
      return err(FailureCode.invalidArgument, 'chunk index out of range');
    }
    final offset = index * chunkSizeBytes;
    final remaining = info.size - offset;
    final length = remaining < chunkSizeBytes ? remaining : chunkSizeBytes;
    final bytes = await _store.readRange(packageId, path, offset, length);
    if (bytes == null || bytes.length != length) {
      return err(FailureCode.internal, 'export file unavailable');
    }
    return Ok(
      ExportPackageChunk(
        path: path,
        index: index,
        chunkCount: count,
        offset: offset,
        fileSize: info.size,
        fileSha256: info.sha256,
        chunkSha256: sha256.convert(bytes).toString(),
        contentType: info.kind == 'binary'
            ? 'application/octet-stream'
            : 'text/plain; charset=utf-8',
        bytes: bytes,
      ),
    );
  }

  Future<void> _verifyFresh(ExportPackageJob job) async {
    final current = await _fingerprint(job.ownerAccountId);
    if (current != job.fingerprint) {
      _jobs.remove(job.packageId);
      await _store.deletePackage(job.packageId);
      throw const _ExportOutdated();
    }
  }

  Future<void> _evictExpired() async {
    final cutoff = clock.now().subtract(ttl);
    final expired = _jobs.values
        .where((job) => job.generatedAt.isBefore(cutoff))
        .toList();
    for (final job in expired) {
      _jobs.remove(job.packageId);
      await _store.deletePackage(job.packageId);
    }
  }

  /// 模块停止时清理全部导出任务与临时字节。
  Future<void> clear() async {
    _jobs.clear();
    await _store.clear();
  }

  // --- 范围指纹（授权/数据变化检测） ----------------------------------------

  Future<String> _fingerprint(String ownerAccountId) async {
    final attachments = await _source.attachments(ownerAccountId);
    final models = await _modelMetas(ownerAccountId);
    final aiConfig = _aiConfig;
    final ai = aiConfig == null
        ? const <String, Object?>{}
        : await aiConfig.aiConfig(ownerAccountId);
    final canonical = <String, Object?>{
      'attachments': [
        for (final entry in attachments)
          <String, Object?>{
            'id': entry['attachmentId'],
            'size': entry['size'],
            'sha256': entry['sha256'],
          },
      ]..sort((a, b) => (a['id']! as String).compareTo(b['id']! as String)),
      'models': [
        for (final meta in models)
          <String, Object?>{
            'id': meta.assetId,
            'sha256': meta.sha256,
            'size': meta.sizeBytes,
          },
      ]..sort((a, b) => (a['id']! as String).compareTo(b['id']! as String)),
      'providers': ai['providers'] ?? const [],
      'bindings': ai['bindings'] ?? const [],
    };
    return sha256.convert(utf8.encode(jsonEncode(canonical))).toString();
  }

  Future<List<ExportModelAsset>> _modelMetas(String ownerAccountId) async {
    final models = _models;
    if (models == null) return const [];
    return models.listCompleted(ownerAccountId);
  }

  Future<Uint8List?> _attachmentBytes(
    String ownerAccountId,
    Map<String, Object?> entry,
    int size,
    String digest,
  ) async {
    if (_source is! ExportAttachmentContent) return null;
    try {
      final loaded = await (_source as ExportAttachmentContent).attachmentBytes(
        ownerAccountId,
        entry,
      );
      if (loaded == null || loaded.length != size) return null;
      if (sha256.convert(loaded).toString() != digest) return null;
      return loaded;
    } catch (_) {
      return null;
    }
  }

  Future<Uint8List?> _modelBytes(
    String ownerAccountId,
    ExportModelAsset meta,
  ) async {
    final models = _models;
    if (models == null) return null;
    try {
      final bytes = await models.readBytes(ownerAccountId, meta);
      if (bytes == null || bytes.length != meta.sizeBytes) return null;
      if (sha256.convert(bytes).toString() != meta.sha256) return null;
      return bytes;
    } catch (_) {
      return null;
    }
  }
}
