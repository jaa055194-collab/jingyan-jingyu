/// R3/E1 PR2：v2 账号导入包闭环（宿主）。
///
/// 与 v1 JSON 导入（[ImportService]）并存，v1 路由与 wire 形状不变。
///
/// 批次状态机：`staged → mapped → publishing → published/failed`。
/// * 登记（manifest + SHA256SUMS）：逐文件校验相对路径/长度/sha256/重复项/总量上限，
///   `manifest.json` 的摘要必须与 SHA256SUMS 一致，SHA256SUMS 必须恰好覆盖
///   `manifest.json` + 全部数据文件。同 owner 同 packageDigest 重复登记返回既有批次。
/// * 分块上传：JSON base64；同位置同内容重传幂等，内容/位置冲突 409；
///   整文件写满后按声明摘要核验（`verified`），不符不删除字节，由预检报 blocker。
/// * 预检：只读。`declaredMissing`（manifest/索引明确声明导出时缺失的字节）不是 blocker；
///   manifest `files[]` 列出但包内缺件或摘要/长度不符才是 blocker。
/// * 映射：冻结 AI 映射并分配 mappingVersion；`create:true` 预分配目标账号/profile id
///   并持久绑定批次（发布成功前不对外可见，续跑/重试复用）。
/// * 发布：数据写入、对象映射与回执在**同一个数据库事务**内落库，因此
///   "提交成功但回执丢失"只会表现为批次已 published（重试直接返回原回执），
///   "发布中崩溃"表现为 publishing（重启回退为可重试），都不会重复建 AI/消息/记忆。
///
/// 暂存字节在 `<stagingRoot>/<batchId>/files/<path>`；路径穿越一律拒绝。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';

import '../storage/database.dart';
import 'export.dart';
import 'export_package.dart';

/// 导入包内的一个文件及其上传进度。
class ImportBatchFile {
  const ImportBatchFile({
    required this.path,
    required this.size,
    required this.sha256,
    required this.kind,
    required this.domain,
    this.uploadedBytes = 0,
    this.verified = false,
    this.ranges = const <List<int>>[],
  });

  final String path;
  final int size;
  final String sha256;
  final String kind;
  final String domain;

  /// 已写入暂存文件的字节数（已写区间并集）。
  final int uploadedBytes;

  /// 整文件写满且摘要与声明一致。
  final bool verified;

  /// 已写区间 `[start, end)`（按起点升序、互不相交）。
  final List<List<int>> ranges;

  ImportBatchFile copyWith({
    int? uploadedBytes,
    bool? verified,
    List<List<int>>? ranges,
  }) => ImportBatchFile(
    path: path,
    size: size,
    sha256: sha256,
    kind: kind,
    domain: domain,
    uploadedBytes: uploadedBytes ?? this.uploadedBytes,
    verified: verified ?? this.verified,
    ranges: ranges ?? this.ranges,
  );

  int chunkCount(int chunkSize) =>
      size == 0 ? 0 : (size + chunkSize - 1) ~/ chunkSize;

  Map<String, Object?> toWire(int chunkSize) => <String, Object?>{
    'path': path,
    'size': size,
    'sha256': sha256,
    'kind': kind,
    'domain': domain,
    'chunkCount': chunkCount(chunkSize),
    'uploadedBytes': uploadedBytes,
    'verified': verified,
  };

  Map<String, Object?> toStorage() => <String, Object?>{
    'path': path,
    'size': size,
    'sha256': sha256,
    'kind': kind,
    'domain': domain,
    'uploadedBytes': uploadedBytes,
    'verified': verified,
    'ranges': [for (final range in ranges) range],
  };

  static ImportBatchFile fromStorage(Map<String, Object?> json) {
    final rawRanges = json['ranges'];
    return ImportBatchFile(
      path: json['path']! as String,
      size: (json['size']! as num).toInt(),
      sha256: json['sha256']! as String,
      kind: (json['kind'] as String?) ?? 'text',
      domain: (json['domain'] as String?) ?? '',
      uploadedBytes: ((json['uploadedBytes'] as num?) ?? 0).toInt(),
      verified: json['verified'] == true,
      ranges: <List<int>>[
        if (rawRanges is List)
          for (final range in rawRanges)
            if (range is List && range.length == 2)
              [(range[0] as num).toInt(), (range[1] as num).toInt()],
      ],
    );
  }
}

/// 导入批次（持久化在 `import_batches`）。
class ImportBatch {
  ImportBatch({
    required this.id,
    required this.ownerAccountId,
    required this.packageDigest,
    required this.mappingVersion,
    required this.state,
    required this.manifest,
    required this.sha256sums,
    required this.files,
    required this.sourceAiProfiles,
    required this.declaredMissing,
    required this.stagingDir,
    required this.createdAt,
    required this.updatedAt,
    this.mappingDigest,
    this.failureReason,
    this.aiMapping = const <String, Object?>{},
    this.targetProfiles = const <String, String>{},
    this.createdProfiles = const <Map<String, Object?>>[],
    this.blockers = const <Map<String, Object?>>[],
    this.problems = const <Map<String, Object?>>[],
    this.receipt,
  });

  final String id;
  final String ownerAccountId;
  final String packageDigest;
  final int mappingVersion;
  final String state;
  final Map<String, Object?> manifest;
  final String sha256sums;
  final Map<String, ImportBatchFile> files;
  final List<Map<String, Object?>> sourceAiProfiles;
  final List<Map<String, Object?>> declaredMissing;
  final String stagingDir;
  final DateTime createdAt;
  final DateTime updatedAt;
  final String? mappingDigest;
  final String? failureReason;
  final Map<String, Object?> aiMapping;
  final Map<String, String> targetProfiles;
  final List<Map<String, Object?>> createdProfiles;
  final List<Map<String, Object?>> blockers;
  final List<Map<String, Object?>> problems;
  final Map<String, Object?>? receipt;

  int get chunkSizeBytes {
    final raw = manifest['chunkSizeBytes'];
    if (raw is num && raw > 0) return raw.toInt();
    return 256 * 1024;
  }

  int get totalBytes =>
      files.values.fold<int>(0, (sum, file) => sum + file.size);

  bool get ready => blockers.isEmpty && problems.isEmpty;

  bool get published => state == 'published';

  List<Map<String, Object?>> filesWire() => <Map<String, Object?>>[
    for (final path in files.keys.toList()..sort())
      files[path]!.toWire(chunkSizeBytes),
  ];

  /// 登记响应。
  Map<String, Object?> toRegisterJson() => <String, Object?>{
    'batchId': id,
    'state': state,
    'packageDigest': packageDigest,
    'mappingVersion': mappingVersion,
    'files': filesWire(),
    'totalBytes': totalBytes,
  };

  /// 状态查询响应。
  Map<String, Object?> toStatusJson() => <String, Object?>{
    'batchId': id,
    'state': state,
    'packageDigest': packageDigest,
    'mappingVersion': mappingVersion,
    if (mappingDigest != null) 'mappingDigest': mappingDigest,
    'files': filesWire(),
    'totalBytes': totalBytes,
    'chunkSizeBytes': chunkSizeBytes,
    if (failureReason != null) 'failureReason': failureReason,
    'sourceAiProfiles': sourceAiProfiles,
    'declaredMissing': declaredMissing,
    'targetProfiles': targetProfiles,
    'createdProfiles': createdProfiles,
    if (receipt != null) 'receipt': receipt,
  };

  /// 发布响应（已发布重试返回同一份）。
  Map<String, Object?> toCommitJson() {
    final body = receipt ?? const <String, Object?>{};
    return <String, Object?>{
      'batchId': id,
      'state': state,
      'packageDigest': packageDigest,
      'mappingVersion': mappingVersion,
      'receipt': body['receipt'] ?? body,
      'imported': body['imported'] ?? const <String, Object?>{},
      'conflicts': body['conflicts'] ?? const <Object?>[],
      'memorySourceMissing': body['memorySourceMissing'] ?? 0,
      'memoryWatermarkHits': body['memoryWatermarkHits'] ?? 0,
      'createdProfiles': createdProfiles,
      'domains': body['domains'] ?? const <Object?>[],
      'declaredMissing': declaredMissing,
    };
  }

  ImportBatch copyWith({
    int? mappingVersion,
    String? state,
    String? mappingDigest,
    String? failureReason,
    bool clearFailureReason = false,
    Map<String, Object?>? aiMapping,
    Map<String, String>? targetProfiles,
    List<Map<String, Object?>>? createdProfiles,
    Map<String, ImportBatchFile>? files,
    List<Map<String, Object?>>? sourceAiProfiles,
    List<Map<String, Object?>>? declaredMissing,
    List<Map<String, Object?>>? blockers,
    List<Map<String, Object?>>? problems,
    Map<String, Object?>? receipt,
    DateTime? updatedAt,
  }) => ImportBatch(
    id: id,
    ownerAccountId: ownerAccountId,
    packageDigest: packageDigest,
    mappingVersion: mappingVersion ?? this.mappingVersion,
    state: state ?? this.state,
    manifest: manifest,
    sha256sums: sha256sums,
    files: files ?? this.files,
    sourceAiProfiles: sourceAiProfiles ?? this.sourceAiProfiles,
    declaredMissing: declaredMissing ?? this.declaredMissing,
    stagingDir: stagingDir,
    createdAt: createdAt,
    updatedAt: updatedAt ?? this.updatedAt,
    mappingDigest: mappingDigest ?? this.mappingDigest,
    failureReason: clearFailureReason
        ? null
        : (failureReason ?? this.failureReason),
    aiMapping: aiMapping ?? this.aiMapping,
    targetProfiles: targetProfiles ?? this.targetProfiles,
    createdProfiles: createdProfiles ?? this.createdProfiles,
    blockers: blockers ?? this.blockers,
    problems: problems ?? this.problems,
    receipt: receipt ?? this.receipt,
  );
}

/// 暂存包读取（发布与预检共用；只读）。
class ImportPackageReader {
  ImportPackageReader(this.batchId, this.stagingDir);

  final String batchId;
  final String stagingDir;

  String pathOf(String path) => '$stagingDir/files/$path';

  File file(String path) => File(pathOf(path));

  Future<bool> exists(String path) => file(path).exists();

  Future<Uint8List> readBytes(String path) async {
    final bytes = await file(path).readAsBytes();
    return Uint8List.fromList(bytes);
  }

  Future<String> readText(String path) async =>
      utf8.decode(await readBytes(path));
}

/// 解析后的会话。
class ImportParsedConversation {
  const ImportParsedConversation({
    required this.path,
    required this.oldId,
    required this.messages,
  });

  final String path;
  final String oldId;
  final List<ExportMessage> messages;
}

/// 解析后的 v2 包内容（预检只读解析与发布写入共用同一解析器）。
class ImportPackageContents {
  ImportPackageContents({
    required this.persona,
    required this.personaCards,
    required this.memories,
    required this.attachments,
    required this.providers,
    required this.bindings,
    required this.modelAssets,
    required this.conversations,
    required this.problems,
    this.excludedT2 = 0,
  });

  final Map<String, Object?>? persona;
  final List<Map<String, Object?>> personaCards;
  final List<Map<String, Object?>> memories;
  final List<Map<String, Object?>> attachments;
  final List<Map<String, Object?>> providers;
  final List<Map<String, Object?>> bindings;
  final List<Map<String, Object?>> modelAssets;
  final List<ImportParsedConversation> conversations;
  final List<Map<String, Object?>> problems;
  final int excludedT2;

  /// 源包涉及的 AI profile（persona / memories / ai_config 三处汇总）。
  List<Map<String, Object?>> sourceAiProfiles() {
    final profiles = <String, Map<String, Object?>>{};
    void note(Object? rawProfile, Object? rawAccount, Object? rawName) {
      if (rawProfile is! String || rawProfile.isEmpty) return;
      final entry = profiles.putIfAbsent(
        rawProfile,
        () => <String, Object?>{
          'sourceAiProfileId': rawProfile,
          if (rawAccount is String && rawAccount.isNotEmpty)
            'sourceAiAccountId': rawAccount,
        },
      );
      if (rawName is String && rawName.isNotEmpty) {
        entry['displayName'] = rawName;
      }
    }

    for (final card in personaCards) {
      note(card['aiProfileId'], card['aiAccountId'], card['displayName']);
    }
    for (final memory in memories) {
      note(memory['aiProfileId'], memory['aiAccountId'], null);
    }
    for (final binding in bindings) {
      note(binding['aiProfileId'], null, null);
    }
    final ids = profiles.keys.toList()..sort();
    return <Map<String, Object?>>[for (final id in ids) profiles[id]!];
  }

  Map<String, Object?> counts() => <String, Object?>{
    'conversations': conversations.length,
    'messages': conversations.fold<int>(
      0,
      (sum, conversation) => sum + conversation.messages.length,
    ),
    'memories': memories.length,
    'attachments': attachments.length,
    'persona': personaCards.length,
    'providers': providers.length,
    'bindings': bindings.length,
    'models': modelAssets.where((asset) => asset['state'] == 'included').length,
  };

  /// manifest/索引明确声明导出时缺失的字节（不是 blocker）。
  List<Map<String, Object?>> declaredMissing(Map<String, Object?> manifest) {
    final seen = <String>{};
    final missing = <Map<String, Object?>>[];
    void add(String id, Object? reason, String domain) {
      if (!seen.add('$domain:$id')) return;
      missing.add(<String, Object?>{
        'assetId': id,
        'domain': domain,
        if (reason is String && reason.isNotEmpty) 'reason': reason,
      });
    }

    final rawMissing = manifest['missing'];
    if (rawMissing is List) {
      for (final item in rawMissing) {
        if (item is! Map) continue;
        final assetId = item['assetId'];
        if (assetId is! String || assetId.isEmpty) continue;
        add(
          assetId,
          item['reason'],
          (item['domain'] as String?) ?? 'uploadedModelAssets',
        );
      }
    }
    for (final asset in modelAssets) {
      if (asset['state'] == 'missing') {
        final assetId = asset['assetId'];
        if (assetId is String) {
          add(assetId, asset['reason'], 'uploadedModelAssets');
        }
      }
    }
    for (final attachment in attachments) {
      if (attachment['bytesIncluded'] == false) {
        final id = attachment['attachmentId'];
        if (id is String) {
          add(id, 'bytesUnavailable', 'attachments');
        }
      }
    }
    return missing;
  }
}

/// v2 包内容解析器（只读，结构损坏只记 problem，不抛异常）。
class ImportPackageParser {
  const ImportPackageParser();

  static const String personaFile = 'persona.json';
  static const String memoriesFile = 'memories.json';
  static const String attachmentsFile = 'attachments.json';
  static const String aiConfigFile = 'ai_config.json';
  static const String modelIndexFile = 'models/index.json';
  static const String conversationsPrefix = 'conversations/';

  Future<ImportPackageContents> parse(
    ImportPackageReader reader,
    Map<String, ImportBatchFile> files,
  ) async {
    final problems = <Map<String, Object?>>[];

    Future<Map<String, Object?>?> readMap(String path, String code) async {
      if (!files.containsKey(path)) return null;
      try {
        final decoded = jsonDecode(await reader.readText(path));
        if (decoded is Map) return decoded.cast<String, Object?>();
        problems.add(<String, Object?>{'code': code, 'path': path});
      } on FormatException {
        problems.add(<String, Object?>{'code': code, 'path': path});
      } catch (_) {
        problems.add(<String, Object?>{'code': code, 'path': path});
      }
      return null;
    }

    List<Map<String, Object?>> listOf(Object? raw, String code, String path) {
      if (raw == null) return const <Map<String, Object?>>[];
      if (raw is! List) {
        problems.add(<String, Object?>{'code': code, 'path': path});
        return const <Map<String, Object?>>[];
      }
      final out = <Map<String, Object?>>[];
      for (final item in raw) {
        if (item is! Map) {
          problems.add(<String, Object?>{'code': code, 'path': path});
          return const <Map<String, Object?>>[];
        }
        out.add(item.cast<String, Object?>());
      }
      return out;
    }

    // 人格。
    final persona = await readMap(personaFile, 'personaStructure');
    final personaCards = <Map<String, Object?>>[];
    if (persona != null) {
      final rawCards = persona['personas'];
      if (rawCards is List) {
        personaCards.addAll(listOf(rawCards, 'personaStructure', personaFile));
      } else if (persona.isNotEmpty) {
        // 旧平面 AI 配置 map 没有规范落点。
        problems.add(<String, Object?>{
          'code': 'personaStructure',
          'path': personaFile,
        });
      }
    }

    // 记忆（再次剔除 T2，纵深防御）。
    final memoriesRoot = await readMap(memoriesFile, 'memoriesStructure');
    final memories = <Map<String, Object?>>[];
    var excludedT2 = 0;
    if (memoriesRoot != null) {
      final rawExcluded = memoriesRoot['excludedT2Count'];
      if (rawExcluded is num) excludedT2 = rawExcluded.toInt();
      for (final memory in listOf(
        memoriesRoot['memories'],
        'memoriesStructure',
        memoriesFile,
      )) {
        if (memory['tier'] == 'T2') {
          excludedT2++;
          continue;
        }
        memories.add(memory);
      }
    }

    // 附件索引。
    final attachmentsRoot = await readMap(
      attachmentsFile,
      'attachmentsStructure',
    );
    final attachments = attachmentsRoot == null
        ? const <Map<String, Object?>>[]
        : listOf(
            attachmentsRoot['attachments'],
            'attachmentsStructure',
            attachmentsFile,
          );
    for (final attachment in attachments) {
      if (attachment['bytesIncluded'] != true) continue;
      final file = attachment['file'];
      if (file is! String || !files.containsKey(file)) {
        problems.add(<String, Object?>{
          'code': 'attachmentFile',
          'path': attachmentsFile,
        });
        break;
      }
    }

    // 非密钥 AI 配置。
    final aiConfig = await readMap(aiConfigFile, 'aiConfigStructure');
    final providers = aiConfig == null
        ? const <Map<String, Object?>>[]
        : listOf(aiConfig['providers'], 'aiConfigStructure', aiConfigFile);
    final bindings = aiConfig == null
        ? const <Map<String, Object?>>[]
        : listOf(aiConfig['bindings'], 'aiConfigStructure', aiConfigFile);

    // 模型索引。
    final modelRoot = await readMap(modelIndexFile, 'modelIndexStructure');
    final modelAssets = modelRoot == null
        ? const <Map<String, Object?>>[]
        : listOf(modelRoot['assets'], 'modelIndexStructure', modelIndexFile);
    for (final asset in modelAssets) {
      if (asset['state'] != 'included') continue;
      final file = asset['file'];
      if (file is! String || !files.containsKey(file)) {
        problems.add(<String, Object?>{
          'code': 'modelFile',
          'path': modelIndexFile,
        });
        break;
      }
    }

    // 会话 JSONL。
    final conversations = <ImportParsedConversation>[];
    final conversationPaths =
        files.keys
            .where(
              (path) =>
                  path.startsWith(conversationsPrefix) &&
                  path.endsWith('.jsonl'),
            )
            .toList()
          ..sort();
    for (final path in conversationPaths) {
      final messages = <ExportMessage>[];
      var broken = false;
      try {
        final text = await reader.readText(path);
        for (final line in text.split('\n')) {
          if (line.trim().isEmpty) continue;
          final decoded = jsonDecode(line);
          if (decoded is! Map) {
            broken = true;
            break;
          }
          messages.add(ExportMessage.fromJson(decoded.cast<String, Object?>()));
        }
      } on FormatException {
        broken = true;
      } on TypeError {
        broken = true;
      } catch (_) {
        broken = true;
      }
      if (broken) {
        problems.add(<String, Object?>{
          'code': 'conversationStructure',
          'path': path,
        });
        continue;
      }
      conversations.add(
        ImportParsedConversation(
          path: path,
          oldId: path.substring(
            conversationsPrefix.length,
            path.length - '.jsonl'.length,
          ),
          messages: messages,
        ),
      );
    }

    return ImportPackageContents(
      persona: persona,
      personaCards: personaCards,
      memories: memories,
      attachments: attachments,
      providers: providers,
      bindings: bindings,
      modelAssets: modelAssets,
      conversations: conversations,
      problems: problems,
      excludedT2: excludedT2,
    );
  }
}

/// 发布端口：由 SQLite 发布器实现（数据 + 对象映射 + 回执同一事务）。
abstract interface class ImportPackagePublisher {
  /// 目标账号当前可承接的有效自有 AI profile：`{profileId: aiAccountId}`。
  Future<Map<String, String>> ownedTargetProfiles(String ownerAccountId);

  /// 预留/复核 `create:true` 的目标身份（必须尚未被占用）。
  Future<bool> identityAvailable(String ownerAccountId, String id);

  /// 发布一个批次；成功时必须已在同一事务内把批次置为 `published` 并写入回执。
  /// 失败时抛 [ImportPublishException]。
  Future<Map<String, Object?>> publish(ImportPublishRequest request);
}

/// 发布请求。
class ImportPublishRequest {
  const ImportPublishRequest({
    required this.batch,
    required this.reader,
    required this.contents,
    required this.targetProfiles,
    required this.createdProfiles,
    required this.newId,
  });

  final ImportBatch batch;
  final ImportPackageReader reader;
  final ImportPackageContents contents;
  final Map<String, String> targetProfiles;
  final List<Map<String, Object?>> createdProfiles;
  final String Function(String kind) newId;
}

/// 发布失败（安全代码，不含用户数据）。
class ImportPublishException implements Exception {
  const ImportPublishException(this.code, {this.conflict = false});

  final String code;
  final bool conflict;

  @override
  String toString() => 'ImportPublishException($code)';
}

/// v2 导入包服务。
class ImportPackageService {
  ImportPackageService({
    required Database database,
    required Directory stagingRoot,
    required ImportPackagePublisher publisher,
    this.clock = const SystemClock(),
    this.maxTotalBytes = 4 * 1024 * 1024 * 1024,
    this.maxFileCount = 20000,
    this.maxChunkBytes = 1024 * 1024,
    String Function(String kind)? newId,
    Random? random,
  }) : _database = database,
       _stagingRoot = stagingRoot,
       _publisher = publisher,
       _random = random ?? Random.secure(),
       _newId = newId ?? _defaultIds();

  final Database _database;
  final Directory _stagingRoot;
  final ImportPackagePublisher _publisher;
  final Clock clock;
  final int maxTotalBytes;
  final int maxFileCount;
  final int maxChunkBytes;
  final Random _random;
  final String Function(String kind) _newId;
  final ImportPackageParser _parser = const ImportPackageParser();

  static const String _manifestFile = ExportPackageService.manifestFile;
  static const String _checksumsFile = ExportPackageService.checksumsFile;

  static final RegExp _sha256Pattern = RegExp(r'^[0-9a-f]{64}$');

  static String Function(String) _defaultIds() {
    final random = Random.secure();
    return (kind) {
      final bytes = List<int>.generate(12, (_) => random.nextInt(256));
      return '$kind-${base64Url.encode(bytes).replaceAll('=', '')}';
    };
  }

  String _newBatchId() {
    final bytes = List<int>.generate(16, (_) => _random.nextInt(256));
    return 'imp-${base64Url.encode(bytes).replaceAll('=', '')}';
  }

  String _newAiProfileId() {
    final bytes = List<int>.generate(24, (_) => _random.nextInt(256));
    return 'ai_${bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join()}';
  }

  String _newAiAccountId() {
    final bytes = List<int>.generate(16, (_) => _random.nextInt(256));
    return base64Url.encode(bytes).replaceAll('=', '');
  }

  static bool _safePath(String path) {
    if (path.isEmpty || path.length > 255) return false;
    if (path.startsWith('/') || path.contains('\\')) return false;
    if (RegExp(r'[\x00-\x1f\x7f]').hasMatch(path)) return false;
    final parts = path.split('/');
    return parts.every(
      (part) => part.isNotEmpty && part != '.' && part != '..',
    );
  }

  static String _now(Clock clock) => clock.now().toUtc().toIso8601String();

  // --- 登记 ------------------------------------------------------------------

  Future<Result<Map<String, Object?>>> register(
    String ownerAccountId,
    Map<String, Object?> body,
  ) async {
    if (ownerAccountId.trim().isEmpty) {
      return err(FailureCode.invalidArgument, '账号标识不能为空');
    }
    final rawManifest = body['manifest'];
    final rawSums = body['sha256sums'];
    if (rawManifest is! Map || rawSums is! String) {
      return err(FailureCode.invalidArgument, 'bad import package');
    }
    final manifest = rawManifest.cast<String, Object?>();
    if (manifest['formatVersion'] != ExportPackageService.formatVersion) {
      return err(FailureCode.invalidArgument, 'unsupported package format');
    }
    final manifestText = body['manifestText'] is String
        ? body['manifestText']! as String
        : jsonEncode(manifest);
    final packageDigest = sha256.convert(utf8.encode(manifestText)).toString();

    final rawFiles = manifest['files'];
    if (rawFiles is! List) {
      return err(FailureCode.invalidArgument, 'bad manifest files');
    }
    if (rawFiles.length > maxFileCount) {
      return err(FailureCode.invalidArgument, 'too many package files');
    }
    final files = <String, ImportBatchFile>{};
    var total = 0;
    for (final entry in rawFiles) {
      if (entry is! Map) {
        return err(FailureCode.invalidArgument, 'bad manifest file entry');
      }
      final json = entry.cast<String, Object?>();
      final path = json['path'];
      final size = json['size'];
      final digest = json['sha256'];
      if (path is! String ||
          !_safePath(path) ||
          path == _manifestFile ||
          path == _checksumsFile) {
        return err(FailureCode.invalidArgument, 'bad manifest file path');
      }
      if (files.containsKey(path)) {
        return err(FailureCode.invalidArgument, 'duplicate manifest file path');
      }
      if (size is! int || size < 0) {
        return err(FailureCode.invalidArgument, 'bad manifest file size');
      }
      if (digest is! String || !_sha256Pattern.hasMatch(digest)) {
        return err(FailureCode.invalidArgument, 'bad manifest file sha256');
      }
      total += size;
      if (total > maxTotalBytes) {
        return err(FailureCode.invalidArgument, 'package exceeds size limit');
      }
      files[path] = ImportBatchFile(
        path: path,
        size: size,
        sha256: digest,
        kind: (json['kind'] as String?) ?? 'text',
        domain: (json['domain'] as String?) ?? '',
      );
    }

    final sums = <String, String>{};
    for (final line in rawSums.split('\n')) {
      if (line.trim().isEmpty) continue;
      final separator = line.indexOf('  ');
      if (separator <= 0) {
        return err(FailureCode.invalidArgument, 'bad SHA256SUMS');
      }
      final digest = line.substring(0, separator);
      final path = line.substring(separator + 2);
      if (path == _checksumsFile || !_sha256Pattern.hasMatch(digest)) {
        return err(FailureCode.invalidArgument, 'bad SHA256SUMS');
      }
      if (sums.containsKey(path)) {
        return err(FailureCode.invalidArgument, 'duplicate SHA256SUMS path');
      }
      sums[path] = digest;
    }
    if (sums[_manifestFile] != packageDigest) {
      return err(FailureCode.invalidArgument, 'manifest checksum mismatch');
    }
    if (sums.length != files.length + 1) {
      return err(FailureCode.invalidArgument, 'SHA256SUMS coverage mismatch');
    }
    for (final entry in files.entries) {
      if (sums[entry.key] != entry.value.sha256) {
        return err(FailureCode.invalidArgument, 'SHA256SUMS coverage mismatch');
      }
    }

    // 同 owner 同 packageDigest：
    // * 默认登记幂等：返回该包当前最新映射版本对应的批次（不新建）；
    // * 显式 `mappingVersion`（新版本，须 > 既有最大版本）且 `confirmCreateCopy: true`
    //   时创建一份新批次（新副本，独立暂存与映射版本）；同一显式请求重复提交返回同一批次；
    // * 版本不够大 / 未确认建副本 / 该版本已被不同映射冻结 → 409（明确告知会产生新副本）。
    final requestedRaw = body['mappingVersion'];
    int? requestedVersion;
    if (requestedRaw != null) {
      if (requestedRaw is! int || requestedRaw < 1) {
        return err(FailureCode.invalidArgument, 'bad mapping version');
      }
      requestedVersion = requestedRaw;
    }
    final confirmCreateCopy = body['confirmCreateCopy'] == true;
    final existingRows = await _database.query(
      'SELECT * FROM import_batches WHERE owner_account_id = ? AND package_digest = ? '
      'ORDER BY mapping_version DESC, updated_at DESC',
      [ownerAccountId, packageDigest],
    );
    final existing = <ImportBatch>[
      for (final row in existingRows) _batchFromRow(row),
    ];
    if (requestedVersion == null) {
      if (existing.isNotEmpty) {
        return Ok(existing.first.toRegisterJson());
      }
    } else {
      for (final batch in existing) {
        if (batch.mappingVersion == requestedVersion) {
          // 同一显式请求重复提交：返回该版本批次（不新建）。
          return Ok(batch.toRegisterJson());
        }
      }
      final maxVersion = existing.isEmpty ? 0 : existing.first.mappingVersion;
      if (requestedVersion <= maxVersion) {
        return err(FailureCode.conflict, 'mappingVersionUnavailable');
      }
      if (existing.isNotEmpty && !confirmCreateCopy) {
        // 需要显式确认：新的映射版本会**再创建一份数据副本**（不是替换旧批次）。
        return err(FailureCode.conflict, 'confirmCreateCopyRequired');
      }
    }

    final reservedVersion = requestedVersion ?? 0;
    final batchId = _newBatchId();
    final stagingDir = '${_stagingRoot.path}/$batchId';
    await Directory('$stagingDir/files').create(recursive: true);
    final now = _now(clock);
    try {
      await _database.execute(
        '''INSERT INTO import_batches
           (id, owner_account_id, package_digest, mapping_version, state,
            manifest_json, sha256sums, files_json, source_ai_profiles_json,
            declared_missing_json, staging_dir, created_at, updated_at)
           VALUES (?, ?, ?, ?, 'staged', ?, ?, ?, '[]', '[]', ?, ?, ?)''',
        [
          batchId,
          ownerAccountId,
          packageDigest,
          reservedVersion,
          jsonEncode(manifest),
          rawSums,
          jsonEncode(<String, Object?>{
            for (final entry in files.entries)
              entry.key: entry.value.toStorage(),
          }),
          stagingDir,
          now,
          now,
        ],
      );
    } on Exception catch (_) {
      // 并发登记同一 (owner, digest, version)：唯一约束兜底，回读既有批次。
      final raced = await _database.query(
        'SELECT * FROM import_batches WHERE owner_account_id = ? AND package_digest = ? '
        'AND mapping_version = ?',
        [ownerAccountId, packageDigest, reservedVersion],
      );
      if (raced.isNotEmpty) {
        return Ok(_batchFromRow(raced.single).toRegisterJson());
      }
      return err(FailureCode.conflict, 'mappingVersionUnavailable');
    }
    final created = await _load(ownerAccountId, batchId);
    if (created == null) {
      return err(FailureCode.internal, 'import batch unavailable');
    }
    final response = created.toRegisterJson();
    if (requestedVersion != null && existing.isNotEmpty) {
      // 明确告知：这是新映射版本的副本批次，不会覆盖旧版本批次/数据。
      response['newCopy'] = true;
      response['copyOf'] = existing.first.id;
    }
    return Ok(response);
  }

  // --- 分块上传 --------------------------------------------------------------

  Future<Result<Map<String, Object?>>> uploadChunk(
    String ownerAccountId,
    String batchId,
    Map<String, Object?> body,
  ) async {
    final batch = await _load(ownerAccountId, batchId);
    if (batch == null) {
      return err(FailureCode.notFound, 'import batch not found');
    }
    if (batch.state == 'publishing' || batch.state == 'published') {
      return err(FailureCode.conflict, 'import batch is not accepting bytes');
    }
    final path = body['path'];
    final offset = body['offset'];
    final dataBase64 = body['dataBase64'];
    final chunkSha = body['sha256'];
    if (path is! String ||
        offset is! int ||
        offset < 0 ||
        dataBase64 is! String ||
        chunkSha is! String ||
        !_sha256Pattern.hasMatch(chunkSha)) {
      return err(FailureCode.invalidArgument, 'bad chunk');
    }
    final file = batch.files[path];
    if (file == null) {
      return err(FailureCode.invalidArgument, 'unknown package file');
    }
    if (offset > file.size) {
      return err(FailureCode.invalidArgument, 'chunk offset out of range');
    }
    final List<int> bytes;
    try {
      bytes = base64Decode(dataBase64);
    } catch (_) {
      return err(FailureCode.invalidArgument, 'bad chunk encoding');
    }
    if (bytes.isEmpty || bytes.length > maxChunkBytes) {
      return err(FailureCode.invalidArgument, 'bad chunk size');
    }
    if (offset + bytes.length > file.size) {
      return err(
        FailureCode.invalidArgument,
        'chunk exceeds declared file size',
      );
    }
    if (sha256.convert(bytes).toString() != chunkSha) {
      return err(FailureCode.invalidArgument, 'chunk checksum mismatch');
    }
    final reader = ImportPackageReader(batch.id, batch.stagingDir);
    final end = offset + bytes.length;
    final target = reader.file(path);

    // 同位置重传：内容相同幂等，内容不同冲突。
    if (_covered(file.ranges, offset, end)) {
      List<int> existingBytes;
      try {
        final handle = await target.open();
        try {
          await handle.setPosition(offset);
          existingBytes = await handle.read(bytes.length);
        } finally {
          await handle.close();
        }
      } catch (_) {
        return err(FailureCode.internal, 'staged file unavailable');
      }
      if (existingBytes.length != bytes.length ||
          !_sameBytes(existingBytes, bytes)) {
        return err(FailureCode.conflict, 'chunk content conflict');
      }
      return Ok(<String, Object?>{
        'batchId': batch.id,
        'path': path,
        'uploadedBytes': file.uploadedBytes,
        'size': file.size,
        'verified': file.verified,
      });
    }
    // 位置重叠但起点不同的已写字节：直接判冲突（不允许静默改写已上传内容）。
    for (final range in file.ranges) {
      if (range[0] < end && offset < range[1]) {
        return err(FailureCode.conflict, 'chunk overlaps uploaded bytes');
      }
    }

    try {
      await target.parent.create(recursive: true);
      final handle = await target.open(mode: FileMode.write);
      try {
        await handle.setPosition(offset);
        await handle.writeFrom(bytes);
        await handle.flush();
      } finally {
        await handle.close();
      }
    } catch (_) {
      return err(FailureCode.internal, 'staged file unavailable');
    }

    final ranges = _mergeRange(file.ranges, offset, end);
    final uploaded = ranges.fold<int>(
      0,
      (sum, range) => sum + range[1] - range[0],
    );
    var updated = file.copyWith(
      uploadedBytes: uploaded,
      ranges: ranges,
      verified: false,
    );
    if (uploaded == file.size) {
      try {
        final whole = await reader.readBytes(path);
        updated = updated.copyWith(
          verified: sha256.convert(whole).toString() == file.sha256,
        );
      } catch (_) {
        updated = updated.copyWith(verified: false);
      }
    }
    final files = <String, ImportBatchFile>{...batch.files, path: updated};
    await _save(batch.copyWith(files: files, updatedAt: clock.now().toUtc()));
    return Ok(<String, Object?>{
      'batchId': batch.id,
      'path': path,
      'uploadedBytes': updated.uploadedBytes,
      'size': updated.size,
      'verified': updated.verified,
    });
  }

  static bool _sameBytes(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static bool _covered(List<List<int>> ranges, int start, int end) {
    for (final range in ranges) {
      if (range[0] <= start && end <= range[1]) return true;
    }
    return false;
  }

  static List<List<int>> _mergeRange(
    List<List<int>> ranges,
    int start,
    int end,
  ) {
    final merged = <List<int>>[
      for (final range in ranges) <int>[range[0], range[1]],
      <int>[start, end],
    ]..sort((a, b) => a[0].compareTo(b[0]));
    final out = <List<int>>[];
    for (final range in merged) {
      if (out.isEmpty || out.last[1] < range[0]) {
        out.add(range);
      } else if (range[1] > out.last[1]) {
        out.last[1] = range[1];
      }
    }
    return out;
  }

  // --- 预检 ------------------------------------------------------------------

  Future<Result<Map<String, Object?>>> preflight(
    String ownerAccountId,
    String batchId,
  ) async {
    final batch = await _load(ownerAccountId, batchId);
    if (batch == null) {
      return err(FailureCode.notFound, 'import batch not found');
    }
    if (batch.state == 'publishing') {
      return err(FailureCode.conflict, 'import batch is publishing');
    }
    final evaluated = await _evaluate(batch);
    return Ok(<String, Object?>{
      'batchId': evaluated.batch.id,
      'state': evaluated.batch.state,
      'ready': evaluated.batch.ready,
      'packageDigest': evaluated.batch.packageDigest,
      'mappingVersion': evaluated.batch.mappingVersion,
      'files': evaluated.batch.filesWire(),
      'totalBytes': evaluated.batch.totalBytes,
      'sourceAiProfiles': evaluated.batch.sourceAiProfiles,
      'declaredMissing': evaluated.batch.declaredMissing,
      'blockers': evaluated.batch.blockers,
      'problems': evaluated.batch.problems,
      'counts': evaluated.counts,
    });
  }

  /// 逐文件复核 + 只读解析；结果写回批次（blockers/problems/源 AI profile/缺件）。
  Future<({ImportBatch batch, Map<String, Object?> counts})> _evaluate(
    ImportBatch batch,
  ) async {
    final blockers = <Map<String, Object?>>[];
    final reader = ImportPackageReader(batch.id, batch.stagingDir);
    final files = <String, ImportBatchFile>{};
    for (final path in batch.files.keys.toList()..sort()) {
      final file = batch.files[path]!;
      var verified = false;
      var uploaded = file.uploadedBytes;
      try {
        final target = reader.file(path);
        if (await target.exists()) {
          final length = await target.length();
          uploaded = length;
          if (length == file.size) {
            final whole = await reader.readBytes(path);
            verified = sha256.convert(whole).toString() == file.sha256;
          } else {
            blockers.add(<String, Object?>{
              'domain': 'package',
              'code': length > file.size ? 'fileSize' : 'fileMissing',
              'path': path,
            });
          }
        } else if (file.size > 0) {
          uploaded = 0;
          blockers.add(<String, Object?>{
            'domain': 'package',
            'code': 'fileMissing',
            'path': path,
          });
        } else {
          verified = true;
        }
      } catch (_) {
        blockers.add(<String, Object?>{
          'domain': 'package',
          'code': 'fileMissing',
          'path': path,
        });
      }
      if (verified != file.verified || uploaded != file.uploadedBytes) {
        files[path] = file.copyWith(
          verified: verified,
          uploadedBytes: uploaded,
        );
      } else {
        files[path] = file;
      }
      if (!verified && !blockers.any((b) => b['path'] == path)) {
        blockers.add(<String, Object?>{
          'domain': 'package',
          'code': 'fileChecksum',
          'path': path,
        });
      }
    }

    // 包内声明的域必须全部是当前宿主可导入的域（fail-closed）。
    final supported = <String>{
      'chatHistory',
      'persona',
      'memories',
      'attachments',
      'aiProviders',
      'uploadedModelAssets',
    };
    final rawDomains = batch.manifest['domains'];
    if (rawDomains is List) {
      for (final item in rawDomains) {
        if (item is! Map) continue;
        final id = item['id'];
        final state = item['state'];
        if (id is! String) continue;
        final carried =
            state == null || state == 'included' || state == 'partial';
        if (carried && !supported.contains(id)) {
          blockers.add(<String, Object?>{
            'domain': id,
            'code': 'domainUnsupported',
          });
        }
      }
    }

    ImportPackageContents contents = ImportPackageContents(
      persona: null,
      personaCards: const <Map<String, Object?>>[],
      memories: const <Map<String, Object?>>[],
      attachments: const <Map<String, Object?>>[],
      providers: const <Map<String, Object?>>[],
      bindings: const <Map<String, Object?>>[],
      modelAssets: const <Map<String, Object?>>[],
      conversations: const <ImportParsedConversation>[],
      problems: const <Map<String, Object?>>[],
    );
    if (blockers.isEmpty) {
      contents = await _parser.parse(reader, files);
    }
    final problems = <Map<String, Object?>>[...contents.problems];
    final declaredMissing = contents.declaredMissing(batch.manifest);
    final updated = batch.copyWith(
      files: files,
      blockers: blockers,
      problems: problems,
      sourceAiProfiles: contents.sourceAiProfiles(),
      declaredMissing: declaredMissing,
      updatedAt: clock.now().toUtc(),
    );
    await _save(updated);
    return (batch: updated, counts: contents.counts());
  }

  // --- 映射 ------------------------------------------------------------------

  Future<Result<Map<String, Object?>>> freezeMapping(
    String ownerAccountId,
    String batchId,
    Map<String, Object?> body,
  ) async {
    final loaded = await _load(ownerAccountId, batchId);
    if (loaded == null) {
      return err(FailureCode.notFound, 'import batch not found');
    }
    if (loaded.state == 'publishing' || loaded.state == 'published') {
      return err(FailureCode.conflict, 'import batch mapping is frozen');
    }
    if (loaded.mappingDigest != null && loaded.state == 'failed') {
      // 已冻结过映射的失败批次：映射保持不变，只允许重试发布。
      return err(FailureCode.conflict, 'import batch mapping is frozen');
    }
    final rawMapping = body['aiMapping'];
    if (rawMapping is! Map) {
      return err(FailureCode.invalidArgument, 'bad aiMapping');
    }
    final evaluated = (await _evaluate(loaded)).batch;
    if (!evaluated.ready) {
      return err(FailureCode.conflict, 'import batch is not ready');
    }

    final request = <String, Object?>{};
    for (final entry in rawMapping.entries) {
      final source = entry.key;
      final value = entry.value;
      if (source is! String || source.isEmpty || value is! Map) {
        return err(FailureCode.invalidArgument, 'bad aiMapping entry');
      }
      final json = value.cast<String, Object?>();
      final target = json['targetAiProfileId'];
      final create = json['create'] == true;
      if (create) {
        if (target != null) {
          return err(FailureCode.invalidArgument, 'bad aiMapping entry');
        }
        request[source] = <String, Object?>{'create': true};
      } else {
        if (target is! String || target.isEmpty) {
          return err(FailureCode.invalidArgument, 'bad aiMapping entry');
        }
        request[source] = <String, Object?>{'targetAiProfileId': target};
      }
    }

    // 漏映射 fail-closed。
    for (final profile in evaluated.sourceAiProfiles) {
      final source = profile['sourceAiProfileId']! as String;
      if (!request.containsKey(source)) {
        return err(FailureCode.invalidArgument, 'missing aiMapping for source');
      }
    }

    final owned = await _publisher.ownedTargetProfiles(ownerAccountId);
    final targetProfiles = <String, String>{};
    final createdProfiles = <Map<String, Object?>>[];
    final usedTargets = <String>{};
    final usedIds = <String>{};
    for (final source in request.keys.toList()..sort()) {
      final entry = (request[source]! as Map).cast<String, Object?>();
      if (entry['create'] == true) {
        Map<String, Object?>? reused;
        for (final created in evaluated.createdProfiles) {
          if (created['sourceAiProfileId'] == source) {
            reused = created;
            break;
          }
        }
        if (reused != null) {
          final profileId = reused['targetAiProfileId']! as String;
          final accountId = reused['targetAiAccountId']! as String;
          if (!usedTargets.add(profileId)) {
            return err(FailureCode.conflict, 'duplicate target AI profile');
          }
          targetProfiles[source] = profileId;
          createdProfiles.add(<String, Object?>{
            'sourceAiProfileId': source,
            'targetAiProfileId': profileId,
            'targetAiAccountId': accountId,
          });
          usedIds.add(profileId);
          usedIds.add(accountId);
          continue;
        }
        String profileId;
        String accountId;
        var attempts = 0;
        do {
          profileId = _newAiProfileId();
          accountId = _newAiAccountId();
          attempts++;
          if (attempts > 8) {
            return err(FailureCode.internal, 'identity allocation failed');
          }
        } while (usedIds.contains(profileId) ||
            usedIds.contains(accountId) ||
            !await _publisher.identityAvailable(ownerAccountId, profileId) ||
            !await _publisher.identityAvailable(ownerAccountId, accountId));
        usedTargets.add(profileId);
        usedIds.add(profileId);
        usedIds.add(accountId);
        targetProfiles[source] = profileId;
        createdProfiles.add(<String, Object?>{
          'sourceAiProfileId': source,
          'targetAiProfileId': profileId,
          'targetAiAccountId': accountId,
        });
      } else {
        final target = entry['targetAiProfileId']! as String;
        if (!owned.containsKey(target)) {
          // 未知/非本账号/停用/已转交：一律拒绝（不泄露目标账号事实）。
          return err(
            FailureCode.invalidArgument,
            'target AI profile unavailable',
          );
        }
        if (!usedTargets.add(target)) {
          return err(FailureCode.conflict, 'duplicate target AI profile');
        }
        targetProfiles[source] = target;
      }
    }

    final mappingDigest = sha256
        .convert(
          utf8.encode(
            jsonEncode(<String, Object?>{
              for (final source in targetProfiles.keys.toList()..sort())
                source: targetProfiles[source],
            }),
          ),
        )
        .toString();

    if (evaluated.mappingDigest != null) {
      if (evaluated.mappingDigest == mappingDigest) {
        // 同版本同映射：幂等返回。
        return Ok(_mappingJson(evaluated));
      }
      return err(FailureCode.conflict, 'mapping version already frozen');
    }

    // 显式登记的新映射版本（`mappingVersion > 0`）已在登记时预留版本号：
    // 冻结时沿用预留版本，不再自增；普通批次（0）冻结为版本 1。
    final version = evaluated.mappingVersion > 0
        ? evaluated.mappingVersion
        : evaluated.mappingVersion + 1;
    final updated = evaluated.copyWith(
      mappingVersion: version,
      mappingDigest: mappingDigest,
      state: 'mapped',
      aiMapping: request,
      targetProfiles: targetProfiles,
      createdProfiles: createdProfiles,
      clearFailureReason: true,
      updatedAt: clock.now().toUtc(),
    );
    await _save(updated);
    for (final created in createdProfiles) {
      await _database.execute(
        '''INSERT INTO import_object_map (batch_id, kind, source_id, target_id, detail_json)
           VALUES (?, 'aiProfile', ?, ?, ?)
           ON CONFLICT(batch_id, kind, source_id) DO NOTHING''',
        [
          updated.id,
          created['sourceAiProfileId'],
          created['targetAiProfileId'],
          jsonEncode(<String, Object?>{
            'targetAiAccountId': created['targetAiAccountId'],
          }),
        ],
      );
    }
    return Ok(_mappingJson(updated));
  }

  static Map<String, Object?> _mappingJson(ImportBatch batch) =>
      <String, Object?>{
        'batchId': batch.id,
        'state': batch.state,
        'mappingVersion': batch.mappingVersion,
        'mappingDigest': batch.mappingDigest,
        'targetProfiles': batch.targetProfiles,
        'createdProfiles': batch.createdProfiles,
      };

  // --- 发布 ------------------------------------------------------------------

  Future<Result<Map<String, Object?>>> commit(
    String ownerAccountId,
    String batchId,
  ) async {
    final loaded = await _load(ownerAccountId, batchId);
    if (loaded == null) {
      return err(FailureCode.notFound, 'import batch not found');
    }
    if (loaded.published) {
      // 已发布重试：直接返回原回执。
      return Ok(loaded.toCommitJson());
    }
    if (loaded.mappingVersion == 0 || loaded.mappingDigest == null) {
      // 预留了版本但尚未冻结映射的批次同样不得直接发布。
      return err(FailureCode.conflict, 'import batch mapping is required');
    }
    final evaluated = (await _evaluate(loaded)).batch;
    if (!evaluated.ready) {
      await _save(
        evaluated.copyWith(
          state: 'failed',
          failureReason: 'notReady',
          updatedAt: clock.now().toUtc(),
        ),
      );
      return err(FailureCode.conflict, 'import batch is not ready');
    }

    final publishing = evaluated.copyWith(
      state: 'publishing',
      clearFailureReason: true,
      updatedAt: clock.now().toUtc(),
    );
    await _save(publishing);
    final reader = ImportPackageReader(publishing.id, publishing.stagingDir);
    final contents = await _parser.parse(reader, publishing.files);
    try {
      await _publisher.publish(
        ImportPublishRequest(
          batch: publishing,
          reader: reader,
          contents: contents,
          targetProfiles: publishing.targetProfiles,
          createdProfiles: publishing.createdProfiles,
          newId: _newId,
        ),
      );
    } on ImportPublishException catch (error) {
      await _save(
        publishing.copyWith(
          state: 'failed',
          failureReason: error.code,
          updatedAt: clock.now().toUtc(),
        ),
      );
      return err(
        error.conflict ? FailureCode.conflict : FailureCode.internal,
        error.code,
      );
    } catch (_) {
      await _save(
        publishing.copyWith(
          state: 'failed',
          failureReason: 'publishFailed',
          updatedAt: clock.now().toUtc(),
        ),
      );
      return err(FailureCode.internal, 'import publish failed');
    }
    final published = await _load(ownerAccountId, batchId);
    if (published == null || !published.published) {
      return err(FailureCode.internal, 'import receipt unavailable');
    }
    return Ok(published.toCommitJson());
  }

  // --- 状态 ------------------------------------------------------------------

  Future<Result<Map<String, Object?>>> status(
    String ownerAccountId,
    String batchId,
  ) async {
    final batch = await _load(ownerAccountId, batchId);
    if (batch == null) {
      return err(FailureCode.notFound, 'import batch not found');
    }
    return Ok(batch.toStatusJson());
  }

  /// 模块启动时把崩溃遗留的 `publishing` 批次回退为可重试（`mapped`）。
  /// 数据与回执在同一事务落库：真已提交成功的批次状态必为 `published`。
  Future<void> recover() async {
    await _database.execute(
      "UPDATE import_batches SET state = CASE WHEN mapping_version > 0 "
      "THEN 'mapped' ELSE 'staged' END, failure_reason = 'interrupted', "
      'updated_at = ? WHERE state = ?',
      [_now(clock), 'publishing'],
    );
  }

  // --- 持久化 ----------------------------------------------------------------

  Future<ImportBatch?> _load(String ownerAccountId, String batchId) async {
    if (batchId.isEmpty) return null;
    final rows = await _database.query(
      'SELECT * FROM import_batches WHERE id = ? AND owner_account_id = ?',
      [batchId, ownerAccountId],
    );
    if (rows.isEmpty) return null;
    return _batchFromRow(rows.single);
  }

  Future<void> _save(ImportBatch batch) async {
    await _database.execute(
      '''UPDATE import_batches
         SET mapping_version = ?, mapping_digest = ?, state = ?, failure_reason = ?,
             files_json = ?, ai_mapping_json = ?, target_profiles_json = ?,
             created_profiles_json = ?, source_ai_profiles_json = ?,
             declared_missing_json = ?, blockers_json = ?, problems_json = ?,
             receipt_json = ?, updated_at = ?
         WHERE id = ? AND owner_account_id = ?''',
      [
        batch.mappingVersion,
        batch.mappingDigest,
        batch.state,
        batch.failureReason,
        jsonEncode(<String, Object?>{
          for (final entry in batch.files.entries)
            entry.key: entry.value.toStorage(),
        }),
        batch.aiMapping.isEmpty ? null : jsonEncode(batch.aiMapping),
        batch.targetProfiles.isEmpty ? null : jsonEncode(batch.targetProfiles),
        jsonEncode(batch.createdProfiles),
        jsonEncode(batch.sourceAiProfiles),
        jsonEncode(batch.declaredMissing),
        jsonEncode(batch.blockers),
        jsonEncode(batch.problems),
        batch.receipt == null ? null : jsonEncode(batch.receipt),
        _now(clock),
        batch.id,
        batch.ownerAccountId,
      ],
    );
  }

  static ImportBatch _batchFromRow(Map<String, Object?> row) {
    Map<String, Object?> decodeMap(Object? raw) {
      if (raw is! String || raw.isEmpty) return const <String, Object?>{};
      try {
        final decoded = jsonDecode(raw);
        return decoded is Map ? decoded.cast<String, Object?>() : const {};
      } catch (_) {
        return const <String, Object?>{};
      }
    }

    List<Map<String, Object?>> decodeList(Object? raw) {
      if (raw is! String || raw.isEmpty) return const <Map<String, Object?>>[];
      try {
        final decoded = jsonDecode(raw);
        if (decoded is! List) return const <Map<String, Object?>>[];
        return <Map<String, Object?>>[
          for (final item in decoded)
            if (item is Map) item.cast<String, Object?>(),
        ];
      } catch (_) {
        return const <Map<String, Object?>>[];
      }
    }

    final rawFiles = decodeMap(row['files_json']);
    final files = <String, ImportBatchFile>{
      for (final entry in rawFiles.entries)
        entry.key: ImportBatchFile.fromStorage(
          (entry.value as Map).cast<String, Object?>(),
        ),
    };
    final targetProfiles = <String, String>{
      for (final entry in decodeMap(row['target_profiles_json']).entries)
        if (entry.value is String) entry.key: entry.value! as String,
    };
    return ImportBatch(
      id: row['id']! as String,
      ownerAccountId: row['owner_account_id']! as String,
      packageDigest: row['package_digest']! as String,
      mappingVersion: (row['mapping_version'] as num).toInt(),
      state: row['state']! as String,
      manifest: decodeMap(row['manifest_json']),
      sha256sums: row['sha256sums']! as String,
      files: files,
      sourceAiProfiles: decodeList(row['source_ai_profiles_json']),
      declaredMissing: decodeList(row['declared_missing_json']),
      stagingDir: row['staging_dir']! as String,
      createdAt: DateTime.parse(row['created_at']! as String),
      updatedAt: DateTime.parse(row['updated_at']! as String),
      mappingDigest: row['mapping_digest'] as String?,
      failureReason: row['failure_reason'] as String?,
      aiMapping: decodeMap(row['ai_mapping_json']),
      targetProfiles: targetProfiles,
      createdProfiles: decodeList(row['created_profiles_json']),
      blockers: decodeList(row['blockers_json']),
      problems: decodeList(row['problems_json']),
      receipt: row['receipt_json'] == null
          ? null
          : decodeMap(row['receipt_json']),
    );
  }
}
