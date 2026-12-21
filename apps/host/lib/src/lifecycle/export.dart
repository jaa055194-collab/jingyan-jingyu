/// M12 用户导出（口径 A-12 / AC-29 / NFR-11；P2-10 分域能力）。
///
/// 按数据源的覆盖范围导出用户数据，形成可校验的数据包：
/// * `manifest.json`：格式版本、账号、生成时间、对象计数、已排除项、
///   按数据域与版本声明的导出/导入能力（`domains` / `coverage`）；
/// * `SHA256SUMS`：每个数据文件的 sha256，供导入前校验；
/// * `conversations/<id>.jsonl`：每个会话的消息逐行 JSON；
/// * `memories.json`：记忆快照（**不含 T2 明文**）；
/// * `attachments.json`：附件索引（传输预算内的 blob 以 base64 内联）；
/// * `persona.json`：AI 配置/人格卡（**剥离 BYOK 明文密钥**）。
///
/// 本文件只做纯内存组装，不写真实文件系统；落盘/打包（tar + age）由宿主适配器负责。
/// 单次 JSON 传输受 [ExportService.maxImportRequestBytes] 约束：附件字节只在剩余
/// 预算内内联，放不下的条目标 `bytesIncluded=false` 并在 manifest 中计数，绝不截断。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';

import 'export_capabilities.dart';

/// 导出用消息（与 StoredMessage.toPayload 同构）。
class ExportMessage {
  const ExportMessage({
    required this.messageId,
    this.conversationId = '',
    required this.seq,
    required this.senderId,
    required this.kind,
    required this.body,
    required this.sentAt,
  });

  final String messageId;
  final String conversationId;
  final int seq;
  final String senderId;
  final String kind;
  final Map<String, Object?> body;
  final DateTime sentAt;

  Map<String, Object?> toJson() => {
    'messageId': messageId,
    'conversationId': conversationId,
    'seq': seq,
    'senderId': senderId,
    'kind': kind,
    'body': body,
    'sentAt': sentAt.toUtc().toIso8601String(),
  };

  factory ExportMessage.fromJson(Map<String, Object?> json) => ExportMessage(
    messageId: json['messageId']! as String,
    conversationId: (json['conversationId'] as String?) ?? '',
    seq: (json['seq']! as num).toInt(),
    senderId: json['senderId']! as String,
    kind: json['kind']! as String,
    body: (json['body'] as Map).cast<String, Object?>(),
    sentAt: DateTime.parse(json['sentAt']! as String),
  );

  ExportMessage copyWith({String? messageId, String? conversationId}) =>
      ExportMessage(
        messageId: messageId ?? this.messageId,
        conversationId: conversationId ?? this.conversationId,
        seq: seq,
        senderId: senderId,
        kind: kind,
        body: body,
        sentAt: sentAt,
      );
}

/// 导出用会话。
class ExportConversation {
  const ExportConversation({
    required this.conversationId,
    required this.messages,
  });

  final String conversationId;
  final List<ExportMessage> messages;
}

/// 导出数据源契约。持久化实现（SQLite）按 owner 过滤后返回。
abstract class ExportSource {
  Future<Map<String, Object?>?> persona(String ownerAccountId);

  Future<List<ExportConversation>> conversations(String ownerAccountId);

  /// 每条记忆必须带 `tier` 字段（T0/T1/T2），导出会剔除 T2。
  Future<List<Map<String, Object?>>> memories(String ownerAccountId);

  Future<List<Map<String, Object?>>> attachments(String ownerAccountId);
}

/// Optional declaration of the data domains a source actually supplies.
///
/// A source that does not declare coverage is assumed to supply every
/// export-supported capability domain. `ChatHistoryExportSource` declares only
/// `chatHistory`, so persona/memories/attachments stay explicitly excluded
/// instead of being misreported as "empty".
abstract interface class ExportCoveredDomains {
  Set<String> get coveredDomains;
}

/// Optional export preflight probe: per-domain presence/counts for the owner.
///
/// Keys follow the capability domain ids; a value is a JSON-safe map (for
/// example `{'count': 3}` or `{'conversations': 2, 'messages': 5}`). A source
/// that cannot cheaply answer a domain simply omits the key.
abstract interface class ExportDomainPresence {
  Future<Map<String, Object?>> domainPresence(String ownerAccountId);
}

/// Optional source for attachment blob bytes (bounded by the export transport).
///
/// Called only for index entries whose declared size plausibly fits the
/// remaining transport budget. Returning null means the bytes are unavailable.
abstract interface class ExportAttachmentContent {
  Future<Uint8List?> attachmentBytes(
    String ownerAccountId,
    Map<String, Object?> attachment,
  );
}

/// R3/A4-2 导出冻结范围持有：导出开始时为当前未到期对象登记有界持有，
/// 结束时释放。到期前取得持有的导出可在有界期限内完成；到期后不再取得新持有。
abstract interface class ExportAttachmentHolds {
  /// Returns the holder id to release, or null when holds are unavailable.
  Future<String?> beginAttachmentHold(String ownerAccountId);

  Future<void> endAttachmentHold(String ownerAccountId, String holderId);
}

/// 内存数据源：测试与框架示例使用。
class InMemoryExportSource implements ExportSource, ExportDomainPresence {
  Map<String, Object?>? _persona;
  final List<ExportConversation> _conversations = <ExportConversation>[];
  final List<Map<String, Object?>> _memories = <Map<String, Object?>>[];
  final List<Map<String, Object?>> _attachments = <Map<String, Object?>>[];

  void setPersona(Map<String, Object?> persona) => _persona = persona;

  void addConversation(ExportConversation conversation) =>
      _conversations.add(conversation);

  void addMemory(Map<String, Object?> memory) => _memories.add(memory);

  void addAttachment(Map<String, Object?> attachment) =>
      _attachments.add(attachment);

  @override
  Future<Map<String, Object?>?> persona(String ownerAccountId) async =>
      _persona;

  @override
  Future<List<ExportConversation>> conversations(String ownerAccountId) async =>
      List<ExportConversation>.of(_conversations);

  @override
  Future<List<Map<String, Object?>>> memories(String ownerAccountId) async =>
      List<Map<String, Object?>>.of(_memories);

  @override
  Future<List<Map<String, Object?>>> attachments(String ownerAccountId) async =>
      List<Map<String, Object?>>.of(_attachments);

  @override
  Future<Map<String, Object?>> domainPresence(String ownerAccountId) async {
    var messageCount = 0;
    for (final conversation in _conversations) {
      messageCount += conversation.messages.length;
    }
    final persona = _persona;
    final excludedT2 = _memories.where((memory) => memory['tier'] == 'T2').length;
    return <String, Object?>{
      'chatHistory': <String, Object?>{
        'conversations': _conversations.length,
        'messages': messageCount,
      },
      'persona': <String, Object?>{
        'count': persona == null ? 0 : personaEntryCount(persona),
      },
      'memories': <String, Object?>{
        'count': _memories.length - excludedT2,
        'excludedT2': excludedT2,
      },
      'attachments': <String, Object?>{'count': _attachments.length},
    };
  }
}

/// 人格/配置域的条目数：新格式 `{personas:[...]}` 按列表长度；旧平面 map 非空计 1。
int personaEntryCount(Map<String, Object?> persona) {
  final personas = persona['personas'];
  if (personas is List) return personas.length;
  return persona.isEmpty ? 0 : 1;
}

/// 不应进入导出包的敏感字段名（BYOK 明文密钥、token 等）。
const Set<String> exportSecretKeys = {
  'apiKey',
  'api_key',
  'key',
  'token',
  'secret',
  'refreshToken',
  'refresh_token',
  'accessToken',
  'access_token',
  'ak',
  'sk',
};

/// 字段名是否像密钥/口令（大小写不敏感，覆盖 apiKey、providerToken 等变体）。
bool isSecretKey(String key) {
  if (exportSecretKeys.contains(key)) return true;
  final lower = key.toLowerCase();
  return lower.contains('token') ||
      lower.contains('key') ||
      lower.contains('secret');
}

/// 递归剥离敏感字段，返回新结构（不修改入参）。
Map<String, Object?> sanitizeForExport(Map<String, Object?> input) {
  final output = <String, Object?>{};
  for (final entry in input.entries) {
    if (isSecretKey(entry.key)) continue;
    final value = entry.value;
    if (value is Map) {
      output[entry.key] = sanitizeForExport(value.cast<String, Object?>());
    } else if (value is List) {
      output[entry.key] = [
        for (final item in value)
          if (item is Map)
            sanitizeForExport(item.cast<String, Object?>())
          else
            item,
      ];
    } else {
      output[entry.key] = value;
    }
  }
  return output;
}

/// 导出包：文件路径 → 文本内容。
class ExportBundle {
  const ExportBundle({required this.ownerAccountId, required this.files});

  final String ownerAccountId;
  final Map<String, String> files;

  String? file(String path) => files[path];

  Map<String, Object?> manifest() =>
      (jsonDecode(files['manifest.json']!) as Map).cast<String, Object?>();

  String sha256Sums() => files['SHA256SUMS'] ?? '';

  /// 全包文本，用于 NFR-11 明文扫描测试。
  String allText() => files.values.join('\n');
}

/// 导出服务。
class ExportService {
  ExportService({
    required ExportSource source,
    this.clock = const SystemClock(),
    this.maxImportRequestBytes,
  }) : _source = source;

  final ExportSource _source;
  final Clock clock;

  /// Optional transport bound for the complete version-1 JSON import request.
  /// Null preserves legacy source behavior; exceeding a bound fails, never trims.
  /// Attachment blob bytes are inlined only while they fit this bound; entries
  /// that do not fit are marked `bytesIncluded=false` and counted in the manifest.
  final int? maxImportRequestBytes;

  static const String manifestFile = 'manifest.json';
  static const String checksumsFile = 'SHA256SUMS';
  static const String personaFile = 'persona.json';
  static const String memoriesFile = 'memories.json';
  static const String attachmentsFile = 'attachments.json';
  static const String conversationsPrefix = 'conversations/';
  static const int formatVersion = 1;

  Future<Result<ExportBundle>> export(String ownerAccountId) async {
    if (ownerAccountId.trim().isEmpty) {
      return err(FailureCode.invalidArgument, '账号标识不能为空');
    }

    final holds = _source is ExportAttachmentHolds
        ? _source as ExportAttachmentHolds
        : null;
    String? holderId;
    try {
      holderId = await holds?.beginAttachmentHold(ownerAccountId);
      return Ok(await _buildBundle(ownerAccountId));
    } catch (_) {
      // Source and serialization errors may include private storage data.
      return err(FailureCode.internal, 'Could not build export');
    } finally {
      final active = holderId;
      if (holds != null && active != null) {
        try {
          await holds.endAttachmentHold(ownerAccountId, active);
        } catch (_) {}
      }
    }
  }

  /// 导出前预检：明示将包含/为空/明确排除/不支持的域与原因（只读，不产出包）。
  Future<Result<Map<String, Object?>>> preflightExport(
    String ownerAccountId,
  ) async {
    if (ownerAccountId.trim().isEmpty) {
      return err(FailureCode.invalidArgument, '账号标识不能为空');
    }
    try {
      return Ok(await _buildPreflight(ownerAccountId));
    } catch (_) {
      return err(FailureCode.internal, 'Could not build export preflight');
    }
  }

  Set<String>? get _coveredDomains {
    final source = _source;
    return source is ExportCoveredDomains
        ? (source as ExportCoveredDomains).coveredDomains
        : null;
  }

  Future<Map<String, Object?>> _buildPreflight(String ownerAccountId) async {
    final covered = _coveredDomains;
    var presence = const <String, Object?>{};
    final source = _source;
    if (source is ExportDomainPresence) {
      presence = await (source as ExportDomainPresence).domainPresence(
        ownerAccountId,
      );
    }
    final domains = <Map<String, Object?>>[];
    final included = <String>[];
    final empty = <String>[];
    final excluded = <String>[];
    final unsupported = <Map<String, Object?>>[];
    for (final capability in exportDomainCapabilities) {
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
      if (covered != null && !covered.contains(capability.id)) {
        entry['state'] = 'excluded';
        entry['reason'] = 'sourceNotProvided';
        excluded.add(capability.id);
        domains.add(entry);
        continue;
      }
      final info = presence[capability.id];
      if (info is Map) {
        entry['counts'] = info;
        final hasData = _presenceHasData(capability.id, info);
        entry['state'] = hasData ? 'included' : 'empty';
        (hasData ? included : empty).add(capability.id);
      } else {
        // Unknown presence: the domain is still exported; state is optimistic
        // only in preflight, the manifest records what was actually built.
        entry['state'] = 'included';
        included.add(capability.id);
      }
      domains.add(entry);
    }
    return <String, Object?>{
      'capabilityVersion': exportCapabilityVersion,
      'formatVersion': formatVersion,
      if (maxImportRequestBytes != null)
        'maxTransferBytes': maxImportRequestBytes,
      'domains': domains,
      'includedDomains': included,
      'emptyDomains': empty,
      'excludedDomains': excluded,
      'unsupportedDomains': unsupported,
      'complete': unsupported.isEmpty && excluded.isEmpty,
      'notes': const <String>[
        '附件 blob 字节只在单次 JSON 传输预算内内联；超出预算的条目标 bytesIncluded=false，并以实际 manifest 为准。',
      ],
    };
  }

  bool _presenceHasData(String domainId, Map<Object?, Object?> info) {
    if (domainId == 'chatHistory') {
      final conversations = info['conversations'];
      return conversations is num && conversations > 0;
    }
    final count = info['count'];
    return count is num && count > 0;
  }

  Future<ExportBundle> _buildBundle(String ownerAccountId) async {
    final source = _source;
    final persona = sanitizeForExport(
      await source.persona(ownerAccountId) ?? const <String, Object?>{},
    );
    final conversations = await source.conversations(ownerAccountId);

    final memories = <Map<String, Object?>>[];
    var excludedT2 = 0;
    for (final memory in await source.memories(ownerAccountId)) {
      if ((memory['tier'] as String?) == 'T2') {
        excludedT2++;
        continue;
      }
      memories.add(sanitizeForExport(memory));
    }

    final rawAttachments = [
      for (final attachment in await source.attachments(ownerAccountId))
        sanitizeForExport(attachment),
    ];
    // Index entries are copied; any inline `blobBase64` supplied by the source
    // is pulled out as a candidate so the transport budget can decide whether
    // it is actually carried.
    final entries = <Map<String, Object?>>[];
    final candidateBytes = <int, Uint8List?>{};
    for (var index = 0; index < rawAttachments.length; index++) {
      final entry = Map<String, Object?>.of(rawAttachments[index]);
      final inline = entry.remove('blobBase64');
      final id = entry['attachmentId'];
      final size = entry['size'];
      final digest = entry['sha256'];
      if (id is String &&
          id.isNotEmpty &&
          size is int &&
          size >= 0 &&
          digest is String &&
          digest.isNotEmpty) {
        Uint8List? bytes;
        if (inline is String) {
          try {
            bytes = _verifiedBytes(base64Decode(inline), size, digest);
          } catch (_) {
            bytes = null;
          }
        } else if (source is ExportAttachmentContent) {
          final estimated = ((size + 2) ~/ 3) * 4 + 256;
          final limit = maxImportRequestBytes;
          if (limit == null || estimated <= limit) {
            final loaded = await (source as ExportAttachmentContent)
                .attachmentBytes(ownerAccountId, entry);
            if (loaded != null) {
              bytes = _verifiedBytes(loaded, size, digest);
            }
          }
        }
        entry['bytesIncluded'] = false;
        candidateBytes[index] = bytes;
      }
      entries.add(entry);
    }

    final covered = _coveredDomains;
    var includedBlobs = <int>{};

    Map<String, String> assemble(Set<int> included) {
      final files = <String, String>{};
      files[personaFile] = jsonEncode(persona);
      files[memoriesFile] = jsonEncode({
        'memories': memories,
        'excludedT2Count': excludedT2,
      });
      final attachmentList = <Map<String, Object?>>[];
      for (var index = 0; index < entries.length; index++) {
        final entry = Map<String, Object?>.of(entries[index]);
        if (candidateBytes.containsKey(index)) {
          final bytes = candidateBytes[index];
          final carry = included.contains(index) && bytes != null;
          entry['bytesIncluded'] = carry;
          if (carry) entry['blobBase64'] = base64Encode(bytes);
        }
        attachmentList.add(entry);
      }
      files[attachmentsFile] = jsonEncode({'attachments': attachmentList});
      var messageCount = 0;
      for (final conversation in conversations) {
        messageCount += conversation.messages.length;
        files['$conversationsPrefix${conversation.conversationId}.jsonl'] =
            conversation.messages.map((m) => jsonEncode(m.toJson())).join('\n');
      }
      final bytesExcluded = candidateBytes.keys
          .where((index) => !included.contains(index))
          .length;
      final domains = _domainDeclarations(
        covered: covered,
        conversationCount: conversations.length,
        messageCount: messageCount,
        personaCount: personaEntryCount(persona),
        memoryCount: memories.length,
        attachmentCount: entries.length,
        bytesExcluded: bytesExcluded,
      );
      final includedDomains = <String>[];
      final emptyDomains = <String>[];
      final partialDomains = <String>[];
      final excludedDomains = <String>[];
      final unsupportedDomains = <Map<String, Object?>>[];
      for (final domain in domains) {
        final id = domain['id']! as String;
        switch (domain['state']) {
          case 'included':
            includedDomains.add(id);
            if (domain['partial'] == true) partialDomains.add(id);
          case 'empty':
            emptyDomains.add(id);
          case 'excluded':
            excludedDomains.add(id);
          case 'unsupported':
            unsupportedDomains.add(<String, Object?>{
              'id': id,
              'reason': domain['boundary'] ?? '',
            });
        }
      }
      final manifest = <String, Object?>{
        'formatVersion': formatVersion,
        'capabilityVersion': exportCapabilityVersion,
        'ownerAccountId': ownerAccountId,
        'generatedAt': clock.now().toUtc().toIso8601String(),
        'counts': {
          'conversations': conversations.length,
          'messages': messageCount,
          'memories': memories.length,
          'attachments': entries.length,
          'persona': personaEntryCount(persona),
        },
        'excluded': {
          't2Memories': excludedT2,
          'byokSecrets': 'stripped',
          'attachmentBytes': bytesExcluded,
        },
        'domains': domains,
        'coverage': <String, Object?>{
          'scope': 'accountData',
          'completeAccountExport':
              unsupportedDomains.isEmpty &&
              excludedDomains.isEmpty &&
              partialDomains.isEmpty,
          'supportedDomainsComplete':
              excludedDomains.isEmpty && partialDomains.isEmpty,
          'includedDomains': includedDomains,
          'emptyDomains': emptyDomains,
          'partialDomains': partialDomains,
          'excludedDomains': excludedDomains,
          'unsupportedDomains': unsupportedDomains,
        },
      };
      files[manifestFile] = jsonEncode(manifest);
      final paths = files.keys.toList()..sort();
      files[checksumsFile] = paths
          .map((p) => '${sha256.convert(utf8.encode(files[p]!))}  $p')
          .join('\n');
      return files;
    }

    int? requestSize(Map<String, String> files) {
      final limit = maxImportRequestBytes;
      if (limit == null) return null;
      return utf8
          .encode(jsonEncode({'mode': 'personaAndConversations', 'files': files}))
          .length;
    }

    final limit = maxImportRequestBytes;
    var files = assemble(includedBlobs);
    if (limit != null && requestSize(files)! > limit) {
      throw StateError('Export exceeds import transport limit');
    }
    if (limit == null) {
      includedBlobs = {
        for (final entry in candidateBytes.entries)
          if (entry.value != null) entry.key,
      };
      files = assemble(includedBlobs);
    } else {
      for (final entry in candidateBytes.entries) {
        final bytes = entry.value;
        if (bytes == null) continue;
        final current = requestSize(files)!;
        // Base64 length plus room for the field name/quotes and checksum line.
        final estimated = ((bytes.length + 2) ~/ 3) * 4 + 128;
        if (current + estimated > limit) continue;
        final trial = {...includedBlobs, entry.key};
        final candidate = assemble(trial);
        if (requestSize(candidate)! <= limit) {
          includedBlobs = trial;
          files = candidate;
        }
      }
      // Re-assemble once so the final byte accounting is exactly the chosen set.
      files = assemble(includedBlobs);
      if (requestSize(files)! > limit) {
        throw StateError('Export exceeds import transport limit');
      }
    }
    return ExportBundle(ownerAccountId: ownerAccountId, files: files);
  }

  Uint8List? _verifiedBytes(Object raw, int size, String digest) {
    if (raw is! List<int>) return null;
    if (raw.length != size) return null;
    if (sha256.convert(raw).toString() != digest) return null;
    return Uint8List.fromList(raw);
  }

  List<Map<String, Object?>> _domainDeclarations({
    required Set<String>? covered,
    required int conversationCount,
    required int messageCount,
    required int personaCount,
    required int memoryCount,
    required int attachmentCount,
    required int bytesExcluded,
  }) {
    final domains = <Map<String, Object?>>[];
    for (final capability in exportDomainCapabilities) {
      final entry = <String, Object?>{
        'id': capability.id,
        'version': capability.version,
        'exportSupported': capability.exportSupported,
        'importSupported': capability.importSupported,
        if (capability.boundary != null) 'boundary': capability.boundary,
      };
      if (!capability.exportSupported) {
        entry['state'] = 'unsupported';
        domains.add(entry);
        continue;
      }
      if (covered != null && !covered.contains(capability.id)) {
        entry['state'] = 'excluded';
        entry['reason'] = 'sourceNotProvided';
        domains.add(entry);
        continue;
      }
      switch (capability.id) {
        case 'chatHistory':
          entry['count'] = conversationCount;
          entry['counts'] = {
            'conversations': conversationCount,
            'messages': messageCount,
          };
          entry['state'] = conversationCount == 0 ? 'empty' : 'included';
        case 'persona':
          entry['count'] = personaCount;
          entry['state'] = personaCount == 0 ? 'empty' : 'included';
        case 'memories':
          entry['count'] = memoryCount;
          entry['state'] = memoryCount == 0 ? 'empty' : 'included';
        case 'attachments':
          entry['count'] = attachmentCount;
          entry['bytesExcluded'] = bytesExcluded;
          entry['state'] = attachmentCount == 0 ? 'empty' : 'included';
          if (bytesExcluded > 0) entry['partial'] = true;
        default:
          entry['state'] = 'empty';
      }
      domains.add(entry);
    }
    return domains;
  }
}
