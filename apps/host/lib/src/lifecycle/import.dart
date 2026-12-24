/// M12 用户导入（口径 A-12 / AC-29 / NFR-11）。
///
/// * 导入前用 `SHA256SUMS` 校验完整性，任何篡改/缺失即拒绝；
/// * 校验和通过不代表结构可导入：先完整解析本模式要消费的数据，
///   损坏的包在任何落点写入之前被整体拒绝（FR-65 / AC-29，无部分写入）；
/// * 支持"仅人格"与"人格 + 聊天记录"两种模式；
/// * 与既有数据冲突时不覆盖：生成新 id 并在报告中列出；
/// * 记忆里若混入 T2 也再次剔除（纵深防御）；
/// * 导入前可用 [ImportService.preflight] 做只读预检：按能力表报告包内各域
///   是否可导入、哪些域当前宿主不支持、哪些目标条件（如唯一 AI profile）缺失；
///   包中声明/携带能力表之外的域时整体拒绝（fail-closed）。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';

import 'export.dart';
import 'export_capabilities.dart';

/// 导入范围。
enum ImportMode { personaOnly, personaAndConversations }

/// 一条冲突（旧 id → 新 id）。
class ImportConflict {
  const ImportConflict({
    required this.kind,
    required this.oldId,
    required this.newId,
  });

  final String kind;
  final String oldId;
  final String newId;

  Map<String, Object?> toJson() => {
    'kind': kind,
    'oldId': oldId,
    'newId': newId,
  };
}

/// 导入结果。
class ImportReport {
  const ImportReport({
    required this.mode,
    required this.checksumVerified,
    required this.importedPersona,
    required this.importedConversations,
    required this.importedMessages,
    required this.importedMemories,
    required this.importedAttachments,
    required this.conflicts,
    this.memorySourceMissing = 0,
    this.memoryWatermarkHits = 0,
  });

  final ImportMode mode;
  final bool checksumVerified;
  final int importedPersona;
  final int importedConversations;
  final int importedMessages;
  final int importedMemories;
  final int importedAttachments;
  final List<ImportConflict> conflicts;

  /// Memory source links removed because the source message was absent from
  /// the package and was not tombstoned by this import.
  final int memorySourceMissing;

  /// Memory source links removed because the original source message id was
  /// tombstoned in the target before any id remapping.
  final int memoryWatermarkHits;

  /// v1 路由 wire 形状（客户端 `LifecycleImportReport.fromJson` 严格按
  /// `{mode,checksumVerified,imported,conflicts}` 解析）：不得追加字段。
  /// 记忆来源统计只通过 [toV2Json] 进入 v2 批次回执。
  Map<String, Object?> toJson() => <String, Object?>{
    'mode': mode.name,
    'checksumVerified': checksumVerified,
    'imported': {
      'persona': importedPersona,
      'conversations': importedConversations,
      'messages': importedMessages,
      'memories': importedMemories,
      'attachments': importedAttachments,
    },
    'conflicts': [for (final c in conflicts) c.toJson()],
  };

  /// v2 批次回执使用的完整形状（含记忆来源统计）。
  Map<String, Object?> toV2Json() => <String, Object?>{
    ...toJson(),
    'memorySourceMissing': memorySourceMissing,
    'memoryWatermarkHits': memoryWatermarkHits,
  };
}

/// 导入包含当前宿主不支持的域（persona/memories/attachments 等）。
///
/// fail-closed 信号：导入服务必须整体回滚并显式失败，绝不返回成功计数。
class ImportUnsupported implements Exception {
  const ImportUnsupported(this.reason);

  /// 安全、无正文的原因说明（只描述域，不含用户数据）。
  final String reason;

  @override
  String toString() => 'ImportUnsupported($reason)';
}

/// 导入数据本身不可落库（字段非法/主键冲突等）。
class ImportRejected implements Exception {
  const ImportRejected(this.reason);

  final String reason;

  @override
  String toString() => 'ImportRejected($reason)';
}

/// 导入落点契约：检查/写入一个 owner 的数据。
///
/// 写阶段前必须调用 [begin] 开启事务，全部写入成功后 [commit]；任一失败由
/// 导入服务调用 [rollback]，保证不出现部分写入或"计数先于持久化"。
abstract class ImportSink {
  Future<void> begin();

  Future<void> commit();

  Future<void> rollback();

  Future<bool> hasPersona(String ownerAccountId);

  Future<void> putPersona(String ownerAccountId, Map<String, Object?> persona);

  Future<bool> hasConversation(String ownerAccountId, String conversationId);

  /// 写入一个会话，并返回**实际写入/跳过**的消息数：落点必须先按
  /// **原始消息 ID** 复验删除水位、过滤墓碑，再调用 [messageIdFor] 为保留
  /// 消息分配目标 ID。`messageIdFor` 仅对实际写入的消息调用；回调可以返回
  /// 原 ID。回执中的映射只包含实际成功写入的消息。
  Future<ImportConversationResult> putConversation(
    String ownerAccountId,
    String conversationId,
    List<ExportMessage> messages, {
    String Function(String sourceMessageId)? messageIdFor,
  });

  /// 写入记忆，并返回**实际写入**的条数（已存在的同 owner 条目可跳过，
  /// 回执必须反映真实结果而不是请求条数）。
  ///
  /// R3/E1：提供 [linkContext] 时，来源消息引用只能从本批次实际写入的
  /// 映射重建，禁止按目标库存在同 ID 消息自动建立关联。
  Future<int> putMemories(
    String ownerAccountId,
    List<Map<String, Object?>> memories, {
    ImportMemoryLinkContext? linkContext,
  });

  Future<void> putAttachments(
    String ownerAccountId,
    List<Map<String, Object?>> attachments,
  );
}

/// 本批次消息映射及记忆来源过滤统计。
///
/// 映射在会话写入期间填充；`tombstonedSourceIds` 单独保留命中删除水位的
/// 原始 ID，供记忆来源重建区分「删除水位命中」和「来源缺失」。
class ImportMemoryLinkContext {
  ImportMemoryLinkContext({
    Map<String, String>? messageIdMap,
    Set<String>? tombstonedSourceIds,
  }) : messageIdMap = messageIdMap ?? <String, String>{},
       tombstonedSourceIds = tombstonedSourceIds ?? <String>{};

  final Map<String, String> messageIdMap;
  final Set<String> tombstonedSourceIds;
  int sourceMissing = 0;
  int watermarkHits = 0;
}

/// 可选落点能力探测：供导入预检判断目标宿主是否具备落库前提。
///
/// 未实现本接口的落点（如测试用的 [InMemoryImportSink]）在预检中不产生目标
/// 条件 blocker；实现方（默认装配的 SQLite 落点）如实报告目标事实。
abstract interface class ImportTargetProbe {
  /// JSON-safe 目标事实，例如 `{'aiProfiles': 1}`（目标账号自有的 AI profile 数）。
  Future<Map<String, Object?>> targetCapabilities(String ownerAccountId);

  /// 是否接受只有索引、没有 blob 字节的附件条目（默认装配不接受，缺字节即拒绝）。
  bool get acceptsAttachmentIndexOnly;
}

/// 一个会话的导入计数。
class ImportConversationResult {
  const ImportConversationResult({
    required this.written,
    required this.skipped,
    this.messageIdMap = const <String, String>{},
    this.tombstonedSourceIds = const <String>{},
  });

  /// 实际写入的消息数。
  final int written;

  /// 因删除水位等原因跳过的消息数。
  final int skipped;

  /// 本批次实际写入的消息：原始 ID → 目标 ID（含未改变的原 ID）。
  final Map<String, String> messageIdMap;

  /// 在 ID 重分配之前命中删除水位的原始消息 ID。
  final Set<String> tombstonedSourceIds;
}

/// 内存落点：测试与框架示例使用，附只读查询便于断言。
class InMemoryImportSink implements ImportSink {
  final Map<String, Map<String, Object?>> _personas = {};
  final Map<String, Map<String, List<ExportMessage>>> _conversations = {};
  final Map<String, List<Map<String, Object?>>> _memories = {};
  final Map<String, List<Map<String, Object?>>> _attachments = {};

  Map<String, Map<String, Object?>>? _personaSnapshot;
  Map<String, Map<String, List<ExportMessage>>>? _conversationSnapshot;
  Map<String, List<Map<String, Object?>>>? _memorySnapshot;
  Map<String, List<Map<String, Object?>>>? _attachmentSnapshot;

  @override
  Future<void> begin() async {
    _personaSnapshot = {
      for (final entry in _personas.entries)
        entry.key: Map<String, Object?>.of(entry.value),
    };
    _conversationSnapshot = {
      for (final entry in _conversations.entries)
        entry.key: {
          for (final conversation in entry.value.entries)
            conversation.key: List<ExportMessage>.of(conversation.value),
        },
    };
    _memorySnapshot = {
      for (final entry in _memories.entries)
        entry.key: [
          for (final memory in entry.value) Map<String, Object?>.of(memory),
        ],
    };
    _attachmentSnapshot = {
      for (final entry in _attachments.entries)
        entry.key: [
          for (final attachment in entry.value)
            Map<String, Object?>.of(attachment),
        ],
    };
  }

  @override
  Future<void> commit() async {
    _personaSnapshot = null;
    _conversationSnapshot = null;
    _memorySnapshot = null;
    _attachmentSnapshot = null;
  }

  @override
  Future<void> rollback() async {
    void restore<T>(Map<String, T> target, Map<String, T>? snapshot) {
      target
        ..clear()
        ..addAll(snapshot ?? const {});
    }

    restore(_personas, _personaSnapshot);
    restore(_conversations, _conversationSnapshot);
    restore(_memories, _memorySnapshot);
    restore(_attachments, _attachmentSnapshot);
    _personaSnapshot = null;
    _conversationSnapshot = null;
    _memorySnapshot = null;
    _attachmentSnapshot = null;
  }

  @override
  Future<bool> hasPersona(String ownerAccountId) async =>
      _personas.containsKey(ownerAccountId);

  @override
  Future<void> putPersona(
    String ownerAccountId,
    Map<String, Object?> persona,
  ) async {
    _personas[ownerAccountId] = Map<String, Object?>.of(persona);
  }

  @override
  Future<bool> hasConversation(
    String ownerAccountId,
    String conversationId,
  ) async =>
      _conversations[ownerAccountId]?.containsKey(conversationId) ?? false;

  @override
  Future<ImportConversationResult> putConversation(
    String ownerAccountId,
    String conversationId,
    List<ExportMessage> messages, {
    String Function(String sourceMessageId)? messageIdFor,
  }) async {
    final stored = <ExportMessage>[];
    final map = <String, String>{};
    for (final message in messages) {
      final targetId =
          messageIdFor?.call(message.messageId) ?? message.messageId;
      map[message.messageId] = targetId;
      stored.add(
        message.messageId == targetId &&
                message.conversationId == conversationId
            ? message
            : message.copyWith(
                messageId: targetId,
                conversationId: conversationId,
              ),
      );
    }
    (_conversations.putIfAbsent(
      ownerAccountId,
      () => <String, List<ExportMessage>>{},
    ))[conversationId] = stored;
    return ImportConversationResult(
      written: stored.length,
      skipped: 0,
      messageIdMap: map,
    );
  }

  @override
  Future<int> putMemories(
    String ownerAccountId,
    List<Map<String, Object?>> memories, {
    ImportMemoryLinkContext? linkContext,
  }) async {
    final rebuilt = <Map<String, Object?>>[];
    for (final memory in memories) {
      var stored = memory;
      final context = linkContext;
      if (context != null) {
        final rawLinks = memory['sourceMessageIds'];
        if (rawLinks is List) {
          final targets = <String>{};
          for (final raw in rawLinks) {
            if (raw is! String) continue;
            final target = context.messageIdMap[raw];
            if (target != null) {
              targets.add(target);
            } else if (context.tombstonedSourceIds.contains(raw)) {
              context.watermarkHits++;
            } else {
              context.sourceMissing++;
            }
          }
          stored = <String, Object?>{
            ...memory,
            'sourceMessageIds': targets.toList()..sort(),
          };
        }
      }
      rebuilt.add(stored);
    }
    _memories
        .putIfAbsent(ownerAccountId, () => <Map<String, Object?>>[])
        .addAll(rebuilt);
    return rebuilt.length;
  }

  @override
  Future<void> putAttachments(
    String ownerAccountId,
    List<Map<String, Object?>> attachments,
  ) async {
    _attachments
        .putIfAbsent(ownerAccountId, () => <Map<String, Object?>>[])
        .addAll(attachments);
  }

  Map<String, Object?>? personaFor(String ownerAccountId) =>
      _personas[ownerAccountId];

  int conversationCount(String ownerAccountId) =>
      _conversations[ownerAccountId]?.length ?? 0;

  List<ExportMessage> messagesFor(
    String ownerAccountId,
    String conversationId,
  ) =>
      _conversations[ownerAccountId]?[conversationId] ??
      const <ExportMessage>[];

  int messageCount(String ownerAccountId) =>
      _conversations[ownerAccountId]?.values.fold<int>(
        0,
        (sum, list) => sum + list.length,
      ) ??
      0;

  List<Map<String, Object?>> memoriesFor(String ownerAccountId) =>
      _memories[ownerAccountId] ?? const <Map<String, Object?>>[];

  List<Map<String, Object?>> attachmentsFor(String ownerAccountId) =>
      _attachments[ownerAccountId] ?? const <Map<String, Object?>>[];
}

/// 解析后的会话：由 JSONL 路径推导出的原会话 id 与消息列表。
class _ParsedConversation {
  const _ParsedConversation({required this.oldId, required this.messages});

  final String oldId;
  final List<ExportMessage> messages;
}

/// 导入服务。
class ImportService {
  ImportService({String Function(String kind)? newId})
    : _newId = newId ?? _counterIds();

  final String Function(String kind) _newId;

  static String Function(String) _counterIds() {
    var n = 0;
    return (kind) => '$kind-imported-${++n}';
  }

  static const Set<String> _knownPackageFiles = {
    ExportService.checksumsFile,
    ExportService.manifestFile,
    ExportService.personaFile,
    ExportService.memoriesFile,
    ExportService.attachmentsFile,
  };

  bool _isKnownPackageFile(String path) {
    if (_knownPackageFiles.contains(path)) return true;
    // Mirror the import parser's conversation-file filter exactly.
    return path.startsWith(ExportService.conversationsPrefix) &&
        path.endsWith('.jsonl');
  }

  /// 包中携带了能力表之外的域/文件，或声明了不支持导入的数据域时返回安全原因；
  /// 否则 null（旧聊天包没有 `domains` 字段，按 v1 默认处理，不受影响）。
  String? _packageIncompatibility(ExportBundle bundle) {
    final manifestText = bundle.file(ExportService.manifestFile);
    if (manifestText != null) {
      Object? decoded;
      try {
        decoded = jsonDecode(manifestText);
      } on FormatException {
        return '导出包清单损坏';
      }
      if (decoded is! Map) return '导出包清单损坏';
      final manifest = decoded.cast<String, Object?>();
      final version = manifest['formatVersion'];
      if (version is num && version > ExportService.formatVersion) {
        return '导出包版本不受支持';
      }
      final domains = manifest['domains'];
      if (domains is List) {
        for (final item in domains) {
          if (item is! Map) continue;
          final id = item['id'];
          final state = item['state'];
          if (id is! String) continue;
          final carried =
              state == null || state == 'included' || state == 'partial';
          if (!carried) continue;
          final capability = exportDomainCapability(id);
          if (capability == null || !capability.importSupported) {
            return '导入包含当前宿主暂不支持的域';
          }
        }
      }
    }
    for (final path in bundle.files.keys) {
      if (!_isKnownPackageFile(path)) {
        return '导出包包含当前宿主不支持的数据域';
      }
    }
    return null;
  }

  Map<String, Object?>? _manifestOrNull(
    ExportBundle bundle,
    List<Map<String, Object?>> problems,
  ) {
    final manifestText = bundle.file(ExportService.manifestFile);
    if (manifestText == null) return null;
    final parsed = _parseJsonMap(ExportService.manifestFile, manifestText);
    if (parsed.isErr) {
      problems.add(<String, Object?>{'code': 'manifest'});
      return null;
    }
    return parsed.value;
  }

  /// 附件索引中缺少可校验 blob 字节的条目数（旧索引-only 包或超预算条目）。
  int _countMissingAttachmentBytes(List<Map<String, Object?>> attachments) {
    var missing = 0;
    for (final entry in attachments) {
      final inline = entry['blobBase64'];
      final size = entry['size'];
      final digest = entry['sha256'];
      if (inline is! String || size is! int || digest is! String) {
        missing++;
        continue;
      }
      try {
        final bytes = base64Decode(inline);
        if (bytes.length != size ||
            sha256.convert(bytes).toString() != digest) {
          missing++;
        }
      } catch (_) {
        missing++;
      }
    }
    return missing;
  }

  /// 导入前只读预检：校验完整性/结构，按能力表报告包内各域的存在性、可导入性
  /// 与目标 blocker；不写入任何数据。与正式导入共用解析器与能力表。
  Future<Result<Map<String, Object?>>> preflight({
    required ExportBundle bundle,
    required String ownerAccountId,
    required ImportSink sink,
    ImportMode mode = ImportMode.personaAndConversations,
  }) async {
    if (ownerAccountId.trim().isEmpty) {
      return err(FailureCode.invalidArgument, '账号标识不能为空');
    }
    final scoped = mode != ImportMode.personaOnly;
    final problems = <Map<String, Object?>>[];
    final checksum = _verifyChecksums(bundle);
    if (checksum.isErr) problems.add(<String, Object?>{'code': 'checksum'});

    final manifest = _manifestOrNull(bundle, problems);
    if (_packageIncompatibility(bundle) != null) {
      problems.add(<String, Object?>{'code': 'packageIncompatible'});
    }

    final personaText = bundle.file(ExportService.personaFile);
    final memoriesText = bundle.file(ExportService.memoriesFile);
    if (personaText == null || memoriesText == null) {
      problems.add(<String, Object?>{'code': 'missingRequiredFile'});
    }
    var personaCount = 0;
    var legacyPersona = false;
    if (personaText != null) {
      final parsed = _parseJsonMap(ExportService.personaFile, personaText);
      if (parsed.isErr) {
        problems.add(<String, Object?>{'code': 'personaStructure'});
      } else {
        personaCount = personaEntryCount(parsed.value);
        legacyPersona =
            parsed.value['personas'] is! List && parsed.value.isNotEmpty;
      }
    }

    var memoryCount = 0;
    var excludedT2 = 0;
    final memoryProfiles = <String>{};
    if (scoped && memoriesText != null) {
      final root = _parseJsonMap(ExportService.memoriesFile, memoriesText);
      if (root.isErr) {
        problems.add(<String, Object?>{'code': 'memoriesStructure'});
      } else {
        final rawExcluded = root.value['excludedT2Count'];
        if (rawExcluded is num) excludedT2 = rawExcluded.toInt();
        final parsed = _parseMemories(ExportService.memoriesFile, memoriesText);
        if (parsed.isErr) {
          problems.add(<String, Object?>{'code': 'memoriesStructure'});
        } else {
          for (final memory in parsed.value) {
            if (memory['tier'] == 'T2') continue;
            memoryCount++;
            final profile = memory['aiProfileId'];
            if (profile is String && profile.isNotEmpty) {
              memoryProfiles.add(profile);
            }
          }
        }
      }
    }

    var attachmentCount = 0;
    var missingAttachmentBytes = 0;
    final attachments = <Map<String, Object?>>[];
    final attachmentsText = bundle.file(ExportService.attachmentsFile);
    if (scoped && attachmentsText != null) {
      final parsed = _parseAttachments(
        ExportService.attachmentsFile,
        attachmentsText,
      );
      if (parsed.isErr) {
        problems.add(<String, Object?>{'code': 'attachmentsStructure'});
      } else {
        attachments.addAll(parsed.value);
        attachmentCount = parsed.value.length;
        missingAttachmentBytes = _countMissingAttachmentBytes(parsed.value);
      }
    }

    var conversationFiles = 0;
    var messageCount = 0;
    if (scoped) {
      for (final entry in bundle.files.entries) {
        final path = entry.key;
        if (!path.startsWith(ExportService.conversationsPrefix) ||
            !path.endsWith('.jsonl')) {
          continue;
        }
        conversationFiles++;
        final parsed = _parseConversation(path, entry.value);
        if (parsed.isErr) {
          problems.add(<String, Object?>{'code': 'conversationStructure'});
        } else {
          messageCount += parsed.value.length;
        }
      }
    }

    final blockers = <Map<String, Object?>>[];
    final probe = sink is ImportTargetProbe ? sink as ImportTargetProbe : null;
    if (probe != null) {
      var aiProfiles = 0;
      try {
        final capabilities = await probe.targetCapabilities(ownerAccountId);
        aiProfiles = (capabilities['aiProfiles'] as num?)?.toInt() ?? 0;
      } catch (_) {
        blockers.add(<String, Object?>{
          'domain': 'target',
          'code': 'targetUnavailable',
        });
      }
      if (personaCount > 0) {
        if (legacyPersona) {
          blockers.add(<String, Object?>{
            'domain': 'persona',
            'code': 'legacyPersonaNotImportable',
          });
        } else if (personaCount > 1) {
          blockers.add(<String, Object?>{
            'domain': 'persona',
            'code': 'multiplePersonaCards',
          });
        } else if (aiProfiles != 1) {
          blockers.add(<String, Object?>{
            'domain': 'persona',
            'code': 'requiresSingleAiProfile',
            'aiProfiles': aiProfiles,
          });
        }
      }
      if (scoped && memoryCount > 0 && aiProfiles != 1) {
        blockers.add(<String, Object?>{
          'domain': 'memories',
          'code': 'requiresSingleAiProfile',
          'aiProfiles': aiProfiles,
        });
      }
      if (scoped && memoryProfiles.length > 1) {
        blockers.add(<String, Object?>{
          'domain': 'memories',
          'code': 'multipleSourceAiProfiles',
          'count': memoryProfiles.length,
        });
      }
      if (scoped &&
          attachmentCount > 0 &&
          !probe.acceptsAttachmentIndexOnly &&
          missingAttachmentBytes > 0) {
        blockers.add(<String, Object?>{
          'domain': 'attachments',
          'code': 'missingAttachmentBytes',
          'count': missingAttachmentBytes,
        });
      }
    }

    final present = <String, bool>{
      'chatHistory': scoped && conversationFiles > 0,
      'persona': personaCount > 0,
      'memories': scoped && memoryCount > 0,
      'attachments': scoped && attachmentCount > 0,
    };
    final counts = <String, Map<String, Object?>>{
      'chatHistory': {
        'conversations': conversationFiles,
        'messages': messageCount,
      },
      'persona': {'count': personaCount},
      'memories': {'count': memoryCount, 'excludedT2': excludedT2},
      'attachments': {
        'count': attachmentCount,
        'bytesMissing': missingAttachmentBytes,
      },
    };
    final domains = <Map<String, Object?>>[];
    final unsupported = <Map<String, Object?>>[];
    for (final capability in exportDomainCapabilities) {
      final domainBlockers = [
        for (final blocker in blockers)
          if (blocker['domain'] == capability.id) blocker,
      ];
      final isPresent = present[capability.id] ?? false;
      final action = !capability.importSupported
          ? 'unsupported'
          : (isPresent
                ? (domainBlockers.isEmpty ? 'import' : 'blocked')
                : 'skip');
      if (!capability.importSupported) {
        unsupported.add(<String, Object?>{
          'id': capability.id,
          'reason': capability.boundary ?? capability.summary,
        });
      }
      domains.add(<String, Object?>{
        'id': capability.id,
        'version': capability.version,
        'importSupported': capability.importSupported,
        'present': isPresent,
        'action': action,
        if (capability.boundary != null) 'boundary': capability.boundary,
        if (isPresent || capability.id == 'memories')
          'counts': counts[capability.id],
        if (domainBlockers.isNotEmpty) 'blockers': domainBlockers,
      });
    }

    final notIncluded = <Map<String, Object?>>[];
    final coverage = manifest?['coverage'];
    if (coverage is Map) {
      final declaredUnsupported = coverage['unsupportedDomains'];
      if (declaredUnsupported is List) {
        for (final item in declaredUnsupported) {
          if (item is Map) {
            notIncluded.add(<String, Object?>{
              'id': item['id'],
              'state': 'unsupported',
            });
          }
        }
      }
      final declaredExcluded = coverage['excludedDomains'];
      if (declaredExcluded is List) {
        for (final item in declaredExcluded) {
          if (item is String) {
            notIncluded.add(<String, Object?>{
              'id': item,
              'state': 'notIncluded',
            });
          }
        }
      }
      // 旧聊天包（P2-10 修复前）的 manifest 用 pendingDomains 声明"待支持域"；
      // 仍可读，并在预检里明确列出这些域没有随包导出。
      final legacyPending = coverage['pendingDomains'];
      if (legacyPending is List) {
        for (final item in legacyPending) {
          if (item is String) {
            notIncluded.add(<String, Object?>{'id': item, 'state': 'pending'});
          }
        }
      }
    }

    return Ok(<String, Object?>{
      'capabilityVersion': exportCapabilityVersion,
      'formatVersion':
          manifest?['formatVersion'] ?? ExportService.formatVersion,
      'mode': mode.name,
      'checksumVerified': checksum.isOk,
      'importable': problems.isEmpty && blockers.isEmpty,
      'domains': domains,
      'unsupportedDomains': unsupported,
      'notIncludedDomains': notIncluded,
      'blockers': blockers,
      'problems': problems,
    });
  }

  Future<Result<ImportReport>> import({
    required ExportBundle bundle,
    required ImportMode mode,
    required String ownerAccountId,
    required ImportSink sink,
  }) async {
    if (ownerAccountId.trim().isEmpty) {
      return err(FailureCode.invalidArgument, '账号标识不能为空');
    }
    final checksum = _verifyChecksums(bundle);
    if (checksum.isErr) return Err(checksum.failureOrNull!);
    final incompatibility = _packageIncompatibility(bundle);
    if (incompatibility != null) {
      return err(FailureCode.invalidArgument, incompatibility);
    }

    final personaText = bundle.file(ExportService.personaFile);
    final memoriesText = bundle.file(ExportService.memoriesFile);
    if (personaText == null || memoriesText == null) {
      return err(FailureCode.invalidArgument, '导出包缺少必要文件');
    }

    // SHA256SUMS 只证明包未被篡改，不证明结构可导入。在任何落点写入
    // 之前，先完整解析本模式要消费的数据；损坏的包在此整体拒绝，
    // 不产生部分写入（FR-65 / AC-29）。
    final personaParsed = _parseJsonMap(ExportService.personaFile, personaText);
    if (personaParsed.isErr) return Err(personaParsed.failureOrNull!);
    final persona = personaParsed.value;

    final conversations = <_ParsedConversation>[];
    final memories = <Map<String, Object?>>[];
    List<Map<String, Object?>>? attachments;
    if (mode != ImportMode.personaOnly) {
      final conversationPaths =
          bundle.files.keys
              .where(
                (path) =>
                    path.startsWith(ExportService.conversationsPrefix) &&
                    path.endsWith('.jsonl'),
              )
              .toList()
            ..sort();
      for (final path in conversationPaths) {
        final parsed = _parseConversation(path, bundle.file(path)!);
        if (parsed.isErr) return Err(parsed.failureOrNull!);
        conversations.add(
          _ParsedConversation(
            oldId: path.substring(
              ExportService.conversationsPrefix.length,
              path.length - '.jsonl'.length,
            ),
            messages: parsed.value,
          ),
        );
      }

      final memoriesParsed = _parseMemories(
        ExportService.memoriesFile,
        memoriesText,
      );
      if (memoriesParsed.isErr) return Err(memoriesParsed.failureOrNull!);
      memories.addAll(
        memoriesParsed.value.where((memory) => memory['tier'] != 'T2').toList(),
      );

      final attachmentsText = bundle.file(ExportService.attachmentsFile);
      if (attachmentsText != null) {
        final attachmentsParsed = _parseAttachments(
          ExportService.attachmentsFile,
          attachmentsText,
        );
        if (attachmentsParsed.isErr) {
          return Err(attachmentsParsed.failureOrNull!);
        }
        attachments = attachmentsParsed.value;
      }
    }

    // 解析全部通过，开启导入事务后写入；任何失败整体回滚，绝不返回成功计数。
    final conflicts = <ImportConflict>[];
    final conversationIdMap = <String, String>{};
    final messageIdMap = <String, String>{};
    final tombstonedSourceIds = <String>{};
    var importedPersona = 0;
    var importedConversations = 0;
    var importedMessages = 0;
    var importedMemories = 0;
    var importedAttachments = 0;
    var memorySourceMissing = 0;
    var memoryWatermarkHits = 0;

    try {
      await sink.begin();
    } catch (_) {
      return err(FailureCode.unavailable, '导入落点不可用');
    }

    try {
      if (await sink.hasPersona(ownerAccountId)) {
        conflicts.add(
          const ImportConflict(
            kind: 'persona',
            oldId: 'persona',
            newId: 'existing',
          ),
        );
      } else {
        await sink.putPersona(ownerAccountId, persona);
        importedPersona = personaEntryCount(persona);
      }

      if (mode != ImportMode.personaOnly) {
        for (final conversation in conversations) {
          final conflicting = await sink.hasConversation(
            ownerAccountId,
            conversation.oldId,
          );
          var targetConversationId = conversation.oldId;
          if (conflicting) {
            targetConversationId = _newId('conversation');
            conversationIdMap[conversation.oldId] = targetConversationId;
            conflicts.add(
              ImportConflict(
                kind: 'conversation',
                oldId: conversation.oldId,
                newId: targetConversationId,
              ),
            );
          }
          // 固定顺序：落点先按原始 ID 复验水位并过滤，再为保留消息
          // 分配目标 ID；不能在进入落点前换号，否则墓碑会被绕过。
          final written = await sink.putConversation(
            ownerAccountId,
            targetConversationId,
            conversation.messages,
            messageIdFor: conflicting ? (_) => _newId('message') : null,
          );
          messageIdMap.addAll(written.messageIdMap);
          tombstonedSourceIds.addAll(written.tombstonedSourceIds);
          for (final entry in written.messageIdMap.entries) {
            if (entry.key != entry.value) {
              conflicts.add(
                ImportConflict(
                  kind: 'message',
                  oldId: entry.key,
                  newId: entry.value,
                ),
              );
            }
          }
          importedConversations++;
          // 回执按落点真实写入数计；被删除水位丢弃的消息不算"已导入"。
          importedMessages += written.written;
        }

        // 回执按落点真实写入数计（已存在而跳过的条目不计数）。
        final linkContext = ImportMemoryLinkContext(
          messageIdMap: messageIdMap,
          tombstonedSourceIds: tombstonedSourceIds,
        );
        importedMemories = await sink.putMemories(
          ownerAccountId,
          memories,
          linkContext: linkContext,
        );
        memorySourceMissing = linkContext.sourceMissing;
        memoryWatermarkHits = linkContext.watermarkHits;

        if (attachments != null) {
          // 会话冲突改名时，附件索引里的 conversationId 引用随之重建，
          // 否则附件会挂在旧 id 上（owner 可见性/发送校验都依赖这一引用）。
          final rebuilt = <Map<String, Object?>>[
            for (final attachment in attachments)
              if (attachment['conversationId'] case final String conversationId
                  when conversationIdMap.containsKey(conversationId))
                <String, Object?>{
                  ...attachment,
                  'conversationId': conversationIdMap[conversationId],
                }
              else
                attachment,
          ];
          await sink.putAttachments(ownerAccountId, rebuilt);
          importedAttachments = rebuilt.length;
        }
      }

      // 只有事务提交成功后才允许构造/返回成功计数（fail-closed）。
      await sink.commit();
    } on ImportUnsupported catch (_) {
      await sink.rollback();
      return err(FailureCode.invalidArgument, '导入包含当前宿主暂不支持的域');
    } on ImportRejected catch (_) {
      await sink.rollback();
      return err(FailureCode.invalidArgument, '导入数据不可写入');
    } catch (_) {
      await sink.rollback();
      return err(FailureCode.internal, '导入未完成');
    }

    return Ok(
      ImportReport(
        mode: mode,
        checksumVerified: true,
        importedPersona: importedPersona,
        importedConversations: importedConversations,
        importedMessages: importedMessages,
        importedMemories: importedMemories,
        importedAttachments: importedAttachments,
        conflicts: conflicts,
        memorySourceMissing: memorySourceMissing,
        memoryWatermarkHits: memoryWatermarkHits,
      ),
    );
  }

  Result<void> _verifyChecksums(ExportBundle bundle) {
    final sumsText = bundle.file(ExportService.checksumsFile);
    if (sumsText == null || sumsText.trim().isEmpty) {
      return err(FailureCode.invalidArgument, '缺少 SHA256SUMS');
    }
    final verified = <String>{};
    for (final line in sumsText.split('\n')) {
      if (line.trim().isEmpty) continue;
      final separator = line.indexOf('  ');
      if (separator <= 0) {
        return err(FailureCode.invalidArgument, 'SHA256SUMS 格式错误');
      }
      final expected = line.substring(0, separator);
      final path = line.substring(separator + 2);
      if (path == ExportService.checksumsFile) continue;
      final content = bundle.file(path);
      if (content == null) {
        return err(FailureCode.invalidArgument, '缺少导出文件 $path');
      }
      final actual = sha256.convert(utf8.encode(content)).toString();
      if (actual != expected) {
        return err(FailureCode.invalidArgument, 'SHA256 校验失败：$path');
      }
      verified.add(path);
    }
    if (bundle.files.keys.any(
      (path) => path != ExportService.checksumsFile && !verified.contains(path),
    )) {
      return err(FailureCode.invalidArgument, 'SHA256SUMS 未覆盖全部导出文件');
    }
    return const Ok<void>(null);
  }

  /// 解析一个 JSON 对象文件。语法或顶层结构损坏映射为安全 invalidArgument；
  /// 失败信息只含文件路径，不回显数据内容（NFR-06）。
  Result<Map<String, Object?>> _parseJsonMap(String path, String text) {
    try {
      final decoded = jsonDecode(text);
      if (decoded is Map) {
        return Ok(decoded.cast<String, Object?>());
      }
    } on FormatException {
      return err(FailureCode.invalidArgument, '导出包 JSON 损坏：$path');
    }
    return err(FailureCode.invalidArgument, '导出包数据结构损坏：$path');
  }

  /// 逐行解析会话 JSONL。损坏行（语法、顶层结构、字段类型）映射为安全
  /// invalidArgument，不在失败信息中回显行内容。
  Result<List<ExportMessage>> _parseConversation(String path, String text) {
    final messages = <ExportMessage>[];
    for (final line in text.split('\n')) {
      if (line.trim().isEmpty) continue;
      try {
        final decoded = jsonDecode(line);
        if (decoded is! Map) {
          return err(FailureCode.invalidArgument, '导出包会话行结构损坏：$path');
        }
        messages.add(ExportMessage.fromJson(decoded.cast<String, Object?>()));
      } on FormatException {
        return err(FailureCode.invalidArgument, '导出包会话行损坏：$path');
      } on TypeError {
        return err(FailureCode.invalidArgument, '导出包会话字段类型损坏：$path');
      }
    }
    return Ok(messages);
  }

  /// 解析 memories.json。列表/条目/字段类型损坏映射为安全 invalidArgument。
  Result<List<Map<String, Object?>>> _parseMemories(String path, String text) {
    final root = _parseJsonMap(path, text);
    if (root.isErr) return Err(root.failureOrNull!);
    final rawList = root.value['memories'];
    if (rawList != null && rawList is! List) {
      return err(FailureCode.invalidArgument, '导出包记忆列表结构损坏：$path');
    }
    final memories = <Map<String, Object?>>[];
    for (final item in (rawList as List? ?? const [])) {
      if (item is! Map) {
        return err(FailureCode.invalidArgument, '导出包记忆条目结构损坏：$path');
      }
      final memory = item.cast<String, Object?>();
      final tier = memory['tier'];
      if (tier != null && tier is! String) {
        return err(FailureCode.invalidArgument, '导出包记忆字段类型损坏：$path');
      }
      memories.add(memory);
    }
    return Ok(memories);
  }

  /// 解析 attachments.json（可选文件）。列表/条目损坏映射为安全 invalidArgument。
  Result<List<Map<String, Object?>>> _parseAttachments(
    String path,
    String text,
  ) {
    final root = _parseJsonMap(path, text);
    if (root.isErr) return Err(root.failureOrNull!);
    final rawList = root.value['attachments'];
    if (rawList != null && rawList is! List) {
      return err(FailureCode.invalidArgument, '导出包附件列表结构损坏：$path');
    }
    final attachments = <Map<String, Object?>>[];
    for (final item in (rawList as List? ?? const [])) {
      if (item is! Map) {
        return err(FailureCode.invalidArgument, '导出包附件条目结构损坏：$path');
      }
      attachments.add(item.cast<String, Object?>());
    }
    return Ok(attachments);
  }
}
