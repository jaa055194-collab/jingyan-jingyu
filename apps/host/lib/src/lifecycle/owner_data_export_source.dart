/// P2-10：默认装配的 owner 级导出数据源。
///
/// 组合聊天历史源（可见后缀 + 删除空洞证明）与 owner 名下的持久化数据域：
/// 记忆快照（C2）、人格卡（C3）、附件索引与字节（C4）。每个域只在实现并经过
/// 测试后才在 [coveredDomains] 中声明；未声明的域在 manifest/预检中显式标为
/// `excluded(sourceNotProvided)`，不会被伪装成"空"。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../storage/cipher.dart';
import '../storage/database.dart';
import '../references/content_references.dart';
import 'attachment_reclaim.dart';
import 'export.dart';

/// owner 级默认导出源。
class OwnerDataExportSource
    implements
        ExportSource,
        ExportCoveredDomains,
        ExportDomainPresence,
        ExportAttachmentContent,
        ExportAttachmentHolds {
  OwnerDataExportSource({
    required ExportSource chat,
    required Database database,
    required ColumnCipher cipher,
    String? mediaDir,
    ContentReferenceService? references,
    AttachmentReclaimService? reclaim,
  }) : _chat = chat,
       _database = database,
       _cipher = cipher,
       _mediaDir = mediaDir,
       _references = references,
       _reclaim = reclaim;

  final ExportSource _chat;
  final Database _database;
  final ColumnCipher _cipher;

  /// R3/A4-2 导出冻结范围持有；未接线时导出不含任何在途持有。
  final AttachmentReclaimService? _reclaim;

  @override
  Future<String?> beginAttachmentHold(String ownerAccountId) async =>
      _reclaim?.beginExportHolds(ownerAccountId);

  @override
  Future<void> endAttachmentHold(String ownerAccountId, String holderId) async {
    await _reclaim?.endExportHolds(holderId);
  }

  /// R3/A1 unified reference decision. When wired, the attachment domain
  /// exports only objects with at least one currently visible reference for the
  /// owner, and blob reads re-check visibility before delivery.
  final ContentReferenceService? _references;

  /// 附件根目录（默认装配为 `<dataDir>/media`）；为空时只导出索引、不读 blob。
  final String? _mediaDir;

  @override
  Set<String> get coveredDomains => const {
    'chatHistory',
    'persona',
    'memories',
    'attachments',
  };

  @override
  Future<Map<String, Object?>?> persona(String ownerAccountId) async {
    final rows = await _database.query(
      '''
SELECT pc.ai_profile_id, pc.version, pc.locked, pc.encrypted_card,
       p.account_id AS ai_account_id
FROM persona_cards pc
LEFT JOIN ai_profile p ON p.id = pc.ai_profile_id
WHERE pc.owner_id = ?
ORDER BY pc.ai_profile_id''',
      [ownerAccountId],
    );
    final personas = <Map<String, Object?>>[];
    for (final row in rows) {
      final profile = row['ai_profile_id']! as String;
      final version = (row['version']! as num).toInt();
      final sealed = row['encrypted_card']! as String;
      final opened = _cipher.decrypt(
        sealed,
        aad: jsonEncode([ownerAccountId, profile, version, 'card']),
      );
      if (opened.isErr) throw StateError('Unreadable persona card');
      final decoded = jsonDecode(opened.value);
      if (decoded is! Map) throw StateError('Invalid persona card');
      personas.add(<String, Object?>{
        'aiProfileId': profile,
        'aiAccountId': row['ai_account_id'],
        'version': version,
        'locked': row['locked'] == 1,
        'layers': decoded.cast<String, Object?>(),
      });
    }
    return <String, Object?>{'personas': personas};
  }

  @override
  Future<List<ExportConversation>> conversations(String ownerAccountId) =>
      _chat.conversations(ownerAccountId);

  @override
  Future<List<Map<String, Object?>>> memories(String ownerAccountId) async {
    // rowid 保留导出时的稳定插入顺序；同一时刻的记忆按导入顺序可复现。
    final rows = await _database.query(
      '''
SELECT m.id, m.owning_operator_id, m.ai_profile_id,
       p.account_id AS ai_account_id, m.source_account_id, m.about_account_id,
       m.scope_key, m.tier, m.status, m.evidence, m.encrypted_body,
       m.created_at
FROM encrypted_memory m
LEFT JOIN ai_profile p ON p.id = m.ai_profile_id
WHERE m.owning_operator_id = ?
ORDER BY m.rowid''',
      [ownerAccountId],
    );
    final entries = <Map<String, Object?>>[];
    for (final row in rows) {
      final id = row['id']! as String;
      final tier = switch (row['tier']) {
        't0' => 'T0',
        't1' => 'T1',
        't2' => 'T2',
        _ => throw StateError('Unknown memory tier'),
      };
      if (tier == 'T2') {
        // T2 私密记忆只上报计数：不读取、不解密、不导出正文（FR-49 / FR-65）。
        entries.add(<String, Object?>{'memoryId': id, 'tier': 'T2'});
        continue;
      }
      final owning = row['owning_operator_id']! as String;
      final profile = row['ai_profile_id']! as String;
      final scope = row['scope_key']! as String;
      final sealed = row['encrypted_body']! as String;
      final opened = _cipher.decrypt(
        sealed,
        aad: jsonEncode([owning, profile, scope, id]),
      );
      if (opened.isErr) throw StateError('Unreadable memory body');
      final links = await _database.query(
        'SELECT source_message_id FROM memory_source_messages '
        'WHERE memory_id = ? ORDER BY source_message_id',
        [id],
      );
      entries.add(<String, Object?>{
        'memoryId': id,
        'tier': tier,
        'status': row['status'],
        'evidence': row['evidence'],
        'text': opened.value,
        'owningOperatorId': owning,
        'aiProfileId': profile,
        'aiAccountId': row['ai_account_id'],
        'sourceAccountId': row['source_account_id'],
        'aboutAccountId': row['about_account_id'],
        // 不叫 scopeKey：导出清洗器会剥掉任何名字里含 key/token/secret 的字段。
        'scope': scope,
        'sourceMessageIds': [
          for (final link in links) link['source_message_id']! as String,
        ],
        'createdAt': row['created_at'],
      });
    }
    return entries;
  }

  @override
  Future<List<Map<String, Object?>>> attachments(String ownerAccountId) async {
    final visible = await _references?.visibleAttachmentIds(
      ownerAccountId,
      ownerAccountId: ownerAccountId,
      purpose: 'export',
    );
    final rows = await _database.query(
      '''
SELECT id, conversation_id, kind, mime, size, sha256, width, height,
       duration_ms, extraction_status, extracted_text, created_at
FROM attachments
WHERE owner_account_id = ?
ORDER BY rowid''',
      [ownerAccountId],
    );
    final entries = <Map<String, Object?>>[];
    for (final row in rows) {
      final id = row['id']! as String;
      if (visible != null && !visible.contains(id)) continue;
      final sealedText = row['extracted_text'];
      String? extractedText;
      if (sealedText is String) {
        final opened = _cipher.decrypt(
          sealedText,
          aad: 'attachments:text:$id',
        );
        if (opened.isErr) throw StateError('Unreadable attachment text');
        extractedText = opened.value;
      }
      final entry = <String, Object?>{
        'attachmentId': id,
        'conversationId': row['conversation_id'],
        'kind': row['kind'],
        'mime': row['mime'],
        'size': row['size'],
        'sha256': row['sha256'],
        'width': row['width'],
        'height': row['height'],
        'durationMs': row['duration_ms'],
        'extractionStatus': row['extraction_status'],
        'createdAt': row['created_at'],
      };
      if (extractedText != null) entry['extractedText'] = extractedText;
      entries.add(entry);
    }
    return entries;
  }

  /// 读取 owner 附件 blob（有界：只读声明大小 + 1 字节以检测增长）。
  /// 摘要校验由 ExportService 统一执行；读不到/长度不符返回 null（不内联）。
  @override
  Future<Uint8List?> attachmentBytes(
    String ownerAccountId,
    Map<String, Object?> attachment,
  ) async {
    final mediaDir = _mediaDir;
    final id = attachment['attachmentId'];
    final size = attachment['size'];
    if (mediaDir == null || id is! String || size is! int || size < 0) {
      return null;
    }
    final refs = _references;
    if (refs != null) {
      // Delivery-time recheck: an object whose reference was revoked or deleted
      // between the index snapshot and blob read is never inlined.
      final visible = await refs.resolveAttachment(
        principal: ownerAccountId,
        attachmentId: id,
        purpose: 'export',
      );
      if (visible.isErr) return null;
    }
    try {
      final file = File('$mediaDir/$ownerAccountId/$id');
      if (!await file.exists()) return null;
      final handle = await file.open();
      try {
        if (await handle.length() != size) return null;
        final bytes = await handle.read(size + 1);
        return bytes.length == size ? bytes : null;
      } finally {
        await handle.close();
      }
    } catch (_) {
      return null;
    }
  }

  @override
  Future<Map<String, Object?>> domainPresence(String ownerAccountId) async {
    final presence = <String, Object?>{};
    final chat = _chat;
    if (chat is ExportDomainPresence) {
      presence.addAll(
        await (chat as ExportDomainPresence).domainPresence(ownerAccountId),
      );
    }
    final counts = await _database.query(
      'SELECT tier, COUNT(*) AS n FROM encrypted_memory '
      'WHERE owning_operator_id = ? GROUP BY tier',
      [ownerAccountId],
    );
    var exported = 0;
    var excludedT2 = 0;
    for (final row in counts) {
      final count = (row['n'] as num?)?.toInt() ?? 0;
      switch (row['tier']) {
        case 't0':
        case 't1':
          exported += count;
        case 't2':
          excludedT2 = count;
      }
    }
    presence['memories'] = <String, Object?>{
      'count': exported,
      'excludedT2': excludedT2,
    };
    final personaRows = await _database.query(
      'SELECT COUNT(*) AS n FROM persona_cards WHERE owner_id = ?',
      [ownerAccountId],
    );
    presence['persona'] = <String, Object?>{
      'count': (personaRows.single['n'] as num?)?.toInt() ?? 0,
    };
    final attachmentRows = await _database.query(
      'SELECT COUNT(*) AS n, COALESCE(SUM(size), 0) AS b FROM attachments '
      'WHERE owner_account_id = ?',
      [ownerAccountId],
    );
    final visibleAttachments = await _references?.visibleAttachmentIds(
      ownerAccountId,
      ownerAccountId: ownerAccountId,
      purpose: 'export',
    );
    var attachmentCount = (attachmentRows.single['n'] as num?)?.toInt() ?? 0;
    var attachmentBytes = (attachmentRows.single['b'] as num?)?.toInt() ?? 0;
    if (visibleAttachments != null) {
      // Keep preflight counts consistent with the filtered export domain.
      attachmentCount = visibleAttachments.length;
      attachmentBytes = 0;
      final rows = await _database.query(
        'SELECT id, size FROM attachments WHERE owner_account_id = ?',
        [ownerAccountId],
      );
      for (final row in rows) {
        if (visibleAttachments.contains(row['id'])) {
          attachmentBytes += (row['size'] as num).toInt();
        }
      }
    }
    presence['attachments'] = <String, Object?>{
      'count': attachmentCount,
      'bytes': attachmentBytes,
    };
    return presence;
  }
}
