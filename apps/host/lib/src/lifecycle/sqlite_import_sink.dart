/// [ImportSink] 的 SQLite 实现（审计 A-02 修复）。
///
/// 默认装配必须注入本实现，导入才会真实落库：会话/成员/消息/消息头写入生产
/// 表结构，正文使用生产 AES-GCM 列加密（AAD 与 `SqliteMessageStore` 相同），
/// 因此关闭重开后仍可按 owner 通过 HTTP 同步读回。
///
/// 事务语义：`ImportService` 在写阶段前调用 [begin]，全部写入成功后 [commit]；
/// 任一写入失败由调用方 [rollback]。数据库事务在整个写阶段保持打开（排队等待），
/// 因此不会出现部分写入或"成功计数先于持久化"。
///
/// fail-closed：非空人格/附件等暂不可安全恢复的域抛 [ImportUnsupported] 显式
/// 失败，绝不谎报成功计数；P2-10 起记忆域可真实恢复（见 [putMemories]）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../storage/cipher.dart';
import '../storage/database.dart';
import '../storage/delete_watermark.dart';
import 'export.dart';
import 'import.dart';

/// 事务回滚信号（不会泄漏到 HTTP 层）。
class _Rollback implements Exception {
  const _Rollback();
}

class SqliteImportSink implements ImportSink, ImportTargetProbe {
  SqliteImportSink({
    required Database database,
    required ColumnCipher cipher,
    this.clock = const SystemClock(),
    String? mediaDir,
  }) : _database = database,
       _cipher = cipher,
       _mediaDir = mediaDir;

  final Database _database;
  final ColumnCipher _cipher;
  final Clock clock;

  /// 附件根目录（默认装配为 `<dataDir>/media`）；为空时非空附件导入 fail-closed。
  final String? _mediaDir;

  /// 本次事务内已写入的 blob 路径；回滚/提交失败时删除，避免孤儿字节。
  final List<String> _writtenBlobs = <String>[];

  Future<void> _deleteWrittenBlobs() async {
    final paths = List<String>.of(_writtenBlobs);
    _writtenBlobs.clear();
    for (final path in paths) {
      try {
        final file = File(path);
        if (await file.exists()) await file.delete();
      } catch (_) {
        // 清理尽力而为；回滚原因保留给调用方。
      }
    }
  }

  /// v2 发布事务回滚后，删除本次已写入的 blob 字节（避免孤儿文件）。
  Future<void> discardWrittenBlobs() => _deleteWrittenBlobs();

  Tx? _tx;
  Completer<bool>? _release;
  Future<void>? _transaction;

  /// 开启导入事务。
  ///
  /// 事务可能在**进入回调之前**就失败（数据库已关闭时 `transaction` 直接返回
  /// `Future.error`，或 `BEGIN IMMEDIATE` 抛错）。旧实现只在回调内完成
  /// [entered]，于是 `begin()` 永久挂起、`_transaction` 也不复位，后续导入持续
  /// 得到"落点不可用"。这里把启动错误交给 `entered.completeError`，并且只在
  /// 本次事务仍是当前事务时复位状态（提交/回滚/并发拒绝共用同一生命周期）。
  @override
  Future<void> begin() async {
    if (_transaction != null) {
      throw StateError('Import transaction already active');
    }
    _writtenBlobs.clear();
    final entered = Completer<void>();
    final release = Completer<bool>();
    _release = release;
    late final Future<void> future;
    future = _database.transaction((tx) async {
      _tx = tx;
      if (!entered.isCompleted) entered.complete();
      final commit = await release.future;
      if (!commit) throw const _Rollback();
    });
    _transaction = future;
    // 必须先挂 error handler：既避免未处理错误，也保证启动失败时 begin() 有界
    // 失败而不是等待一个永远不会完成的 entered。
    unawaited(
      future.then<void>(
        (_) {},
        onError: (Object error, StackTrace stack) {
          if (identical(_transaction, future)) {
            _transaction = null;
            _release = null;
            _tx = null;
          }
          if (!entered.isCompleted) entered.completeError(error, stack);
        },
      ),
    );
    await entered.future;
  }

  @override
  Future<void> commit() async {
    final future = _transaction;
    final release = _release;
    if (future == null || release == null) {
      throw StateError('No active import transaction');
    }
    _transaction = null;
    _release = null;
    release.complete(true);
    try {
      await future;
      _writtenBlobs.clear();
    } catch (_) {
      // 提交失败等同回滚：本次已写 blob 不得残留。
      await _deleteWrittenBlobs();
      rethrow;
    } finally {
      _tx = null;
    }
  }

  @override
  Future<void> rollback() async {
    final future = _transaction;
    final release = _release;
    _transaction = null;
    _release = null;
    _tx = null;
    if (future == null || release == null) {
      await _deleteWrittenBlobs();
      return;
    }
    if (!release.isCompleted) release.complete(false);
    try {
      await future;
    } catch (_) {
      // 回滚路径吞掉事务错误：调用方保留原始失败原因。
    }
    await _deleteWrittenBlobs();
  }

  Tx get _active {
    final tx = _tx;
    if (tx == null) throw StateError('Import transaction is not active');
    return tx;
  }

  // --- ImportTargetProbe -----------------------------------------------------

  /// 附件索引离开 blob 字节就会变成"已恢复"假象：默认装配不接受索引-only 条目。
  @override
  bool get acceptsAttachmentIndexOnly => false;

  @override
  Future<Map<String, Object?>> targetCapabilities(String ownerAccountId) async {
    final rows = await _database.query(_ownedAiProfilesSql, [ownerAccountId]);
    return <String, Object?>{'aiProfiles': rows.length};
  }

  /// 目标账号当前自有（仍是 operator、账号有效）的 AI profile：
  /// 人格与记忆导入都绑定到这个唯一槽位，必须有且仅有一个。
  static const String _ownedAiProfilesSql = '''
SELECT p.id AS profile_id, p.account_id AS ai_account_id
FROM ai_profile p
JOIN account a ON a.id = p.account_id AND a.kind = 'ai' AND a.disabled = 0
JOIN ai_operator o ON o.ai_id = a.id
JOIN account owner ON owner.id = o.operator_id AND owner.kind = 'human' AND owner.disabled = 0
WHERE o.operator_id = ?''';

  Future<({String id, String aiAccountId})> _singleOwnedAiProfile(
    Tx tx,
    String ownerAccountId,
  ) async {
    final rows = await tx.query(_ownedAiProfilesSql, [ownerAccountId]);
    if (rows.length != 1) throw const ImportUnsupported('aiProfile');
    final row = rows.single;
    return (
      id: row['profile_id']! as String,
      aiAccountId: row['ai_account_id']! as String,
    );
  }

  /// R3/E1 PR2：v2 批次显式指定目标 AI profile 时，仍按与 v1 相同的自有/有效
  /// 规则复核（profile 属于本 owner、AI 账号有效、owner 有效），不接受任意 id。
  Future<({String id, String aiAccountId})> _explicitOwnedAiProfile(
    Tx tx,
    String ownerAccountId,
    String targetProfileId,
  ) async {
    final rows = await tx.query('$_ownedAiProfilesSql AND p.id = ?', [
      ownerAccountId,
      targetProfileId,
    ]);
    if (rows.length != 1) throw const ImportRejected('targetAiProfile');
    final row = rows.single;
    return (
      id: row['profile_id']! as String,
      aiAccountId: row['ai_account_id']! as String,
    );
  }

  /// 账户引用重建：源 owner / 源 AI 账户 → 目标 owner / 目标 AI 账户；
  /// 其它账户若在目标存在则保留，否则返回 null（调用方决定归并/置空）。
  Future<String?> _resolveMemoryAccount(
    Tx tx,
    String raw, {
    required String owner,
    required String aiAccountId,
    required String? oldOwner,
    required String? oldAiAccount,
  }) async {
    if (raw == owner || raw == aiAccountId) return raw;
    if (oldOwner != null && raw == oldOwner) return owner;
    if (oldAiAccount != null && raw == oldAiAccount) return aiAccountId;
    final rows = await tx.query('SELECT 1 FROM account WHERE id = ?', [raw]);
    return rows.isEmpty ? null : raw;
  }

  static const Set<String> _memoryStatuses = {
    'pending',
    'active',
    'rejected',
    'superseded',
    'archived',
    'deleted',
  };

  static const Set<String> _memoryEvidences = {
    'userConfirmed',
    'userStated',
    'inferred',
    'modelClaim',
  };

  static String _randomMemoryId() {
    final random = Random.secure();
    return List.generate(
      24,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  // --- ImportSink ------------------------------------------------------------

  @override
  Future<bool> hasPersona(String ownerAccountId) async {
    // ImportService 在 begin() 之后调用本方法：必须走当前导入事务的 Tx，
    // 不能再经 _database 排队（事务未提交前会与串行队列互等）。owner 已有
    // 任意人格卡即按冲突跳过（不覆盖，也不因目标有多个 AI profile 误删已有卡）。
    return hasAnyPersonaCard(_active, ownerAccountId);
  }

  /// 是否存在该 owner 的任意人格卡（v1/v2 共用）。
  Future<bool> hasAnyPersonaCard(Tx tx, String ownerAccountId) async {
    final rows = await tx.query(
      'SELECT 1 FROM persona_cards WHERE owner_id = ? LIMIT 1',
      [ownerAccountId],
    );
    return rows.isNotEmpty;
  }

  /// 是否存在该 owner 的某个目标 AI profile 的人格卡（v2 按 profile 冲突判定）。
  Future<bool> hasPersonaCardFor(
    Tx tx,
    String ownerAccountId,
    String targetProfileId,
  ) async {
    final rows = await tx.query(
      'SELECT 1 FROM persona_cards WHERE owner_id = ? AND ai_profile_id = ? LIMIT 1',
      [ownerAccountId, targetProfileId],
    );
    return rows.isNotEmpty;
  }

  /// 导入当前人格卡：新格式 `{personas:[{aiProfileId, aiAccountId, version,
  /// locked, layers}]}`，绑定到目标账号唯一的自有 AI profile，按目标 AAD 重加密
  /// 并以 version=1 写入 `persona_cards` + 一条 `initialize` 人格历史。
  ///
  /// 旧平面 AI 配置 map 没有规范落点，保持 `ImportUnsupported('persona')`。
  @override
  Future<void> putPersona(
    String ownerAccountId,
    Map<String, Object?> persona,
  ) async {
    if (persona.isEmpty) return;
    final rawList = persona['personas'];
    if (rawList is! List) {
      throw const ImportUnsupported('persona');
    }
    if (rawList.isEmpty) return;
    if (rawList.length != 1) throw const ImportRejected('personaCards');
    final rawCard = rawList.single;
    if (rawCard is! Map) throw const ImportRejected('personaCard');
    final card = rawCard.cast<String, Object?>();
    final tx = _active;
    final profile = await _singleOwnedAiProfile(tx, ownerAccountId);
    await writePersonaCard(tx, ownerAccountId, profile.id, card);
  }

  /// 把一个规范人格卡写到指定目标 AI profile（v1 单 profile / v2 显式映射共用）。
  ///
  /// 新格式 `{aiProfileId, aiAccountId, version, locked, layers}`；按目标 AAD 重加密
  /// 并以 version=1 写入 `persona_cards` + 一条 `initialize` 人格历史。
  /// 调用方负责冲突判定（目标 profile 已有卡时保留目标、不调用本方法）。
  Future<void> writePersonaCard(
    Tx tx,
    String ownerAccountId,
    String targetProfileId,
    Map<String, Object?> card,
  ) async {
    final layers = _validatePersonaLayers(card['layers']);
    final locked = card['locked'] == true;
    final existing = await tx.query(
      'SELECT 1 FROM persona_cards WHERE owner_id = ? AND ai_profile_id = ? LIMIT 1',
      [ownerAccountId, targetProfileId],
    );
    if (existing.isNotEmpty) throw const ImportRejected('personaExists');

    const version = 1;
    String seal(String field, Object? value) => _cipher.encrypt(
      jsonEncode(value),
      aad: jsonEncode([ownerAccountId, targetProfileId, version, field]),
    );
    await tx.execute(
      '''INSERT INTO persona_cards
         (owner_id, ai_profile_id, version, locked, encrypted_card)
         VALUES (?, ?, ?, ?, ?)''',
      [
        ownerAccountId,
        targetProfileId,
        version,
        locked ? 1 : 0,
        seal('card', layers),
      ],
    );
    final diff = <String, Object?>{
      'p0': layers['p0'],
      'p1': layers['p1'],
      'p2': layers['p2'],
      if (layers.containsKey('v2')) 'v2': layers['v2'],
    };
    await tx.execute(
      '''INSERT INTO persona_history
         (id, owner_id, ai_profile_id, version, kind, actor_id, at,
          locked_before, locked_after, reverts_change_id,
          encrypted_before, encrypted_after, encrypted_diff,
          encrypted_reason, encrypted_evidence)
         VALUES (?, ?, ?, ?, 'initialize', ?, ?, NULL, ?, NULL, ?, ?, ?, ?, ?)''',
      [
        _personaChangeId(),
        ownerAccountId,
        targetProfileId,
        version,
        ownerAccountId,
        clock.now().toUtc().toIso8601String(),
        locked ? 1 : 0,
        seal('before', null),
        seal('after', layers),
        seal('diff', diff),
        seal('reason', 'Imported from export package'),
        seal('evidence', const <String>[]),
      ],
    );
  }

  /// 复用 `jingyu_core` 的整卡校验（p0/p1/p2 非空、每层条目/键/值上限、
  /// 控制字符、v2 子模型与整卡 64 KiB）；失败只抛安全 ImportRejected。
  Map<String, Object?> _validatePersonaLayers(Object? raw) {
    if (raw is! Map) throw const ImportRejected('personaCard');
    try {
      // 规范化成 Map<String, dynamic>，交给 PersonaCardDocument 严格校验。
      final normalized = jsonDecode(jsonEncode(raw));
      return PersonaCardDocument.fromJson(normalized).toJson();
    } on FormatException {
      throw const ImportRejected('personaCard');
    } on TypeError {
      throw const ImportRejected('personaCard');
    }
  }

  static String _personaChangeId() {
    final random = Random.secure();
    return 'persona_${List.generate(24, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join()}';
  }

  @override
  Future<bool> hasConversation(String ownerAccountId, String conversationId) =>
      conversationExists(_active, conversationId);

  /// 目标库是否已占用该会话 id（群聊或私聊；v1/v2 共用）。
  Future<bool> conversationExists(Tx tx, String conversationId) async {
    final rows = await tx.query(
      'SELECT 1 FROM social_conversations WHERE id = ? '
      'UNION SELECT 1 FROM direct_conversations WHERE id = ?',
      [conversationId, conversationId],
    );
    return rows.isNotEmpty;
  }

  /// 636: ids that a deletion already tombstoned must never come back through
  /// an older export package.
  ///
  /// The lookup is **by message id across every owner**: an export carries all
  /// messages of a conversation with their original senders, and a message
  /// deleted by account A (tombstoned under A) must not be resurrected by
  /// account B importing the same old package. Message ids are globally unique,
  /// so matching on `item_id` alone cannot miss a tombstone.
  ///
  /// The watermark tables are optional in reduced migration sets, so their
  /// absence degrades to the old behaviour.
  Future<Set<String>> _tombstonedMessageIds(
    Tx tx,
    List<String> messageIds,
  ) async {
    if (messageIds.isEmpty) return const <String>{};
    final present = await tx.query(
      "SELECT 1 FROM sqlite_master WHERE type='table' "
      "AND name='owner_delete_tombstones' LIMIT 1",
    );
    if (present.isEmpty) return const <String>{};
    final tombstoned = <String>{};
    for (var start = 0; start < messageIds.length; start += 400) {
      final chunk = messageIds.sublist(
        start,
        start + 400 > messageIds.length ? messageIds.length : start + 400,
      );
      final rows = await tx.query(
        'SELECT DISTINCT item_id FROM owner_delete_tombstones '
        'WHERE kind=? AND item_id IN '
        '(${List.filled(chunk.length, '?').join(',')})',
        [DeleteWatermarkKind.message.name, ...chunk],
      );
      tombstoned.addAll({for (final row in rows) row['item_id']! as String});
    }
    return tombstoned;
  }

  @override
  Future<ImportConversationResult> putConversation(
    String ownerAccountId,
    String conversationId,
    List<ExportMessage> messages, {
    String Function(String sourceMessageId)? messageIdFor,
  }) => writeConversation(
    _active,
    ownerAccountId,
    conversationId,
    messages,
    messageIdFor: messageIdFor,
  );

  /// 在给定事务内写入一个会话与消息（v1/v2 共用；v2 由批次发布事务直接调用）。
  Future<ImportConversationResult> writeConversation(
    Tx tx,
    String ownerAccountId,
    String conversationId,
    List<ExportMessage> messages, {
    String Function(String sourceMessageId)? messageIdFor,
  }) async {
    _validateId(conversationId);
    final tombstoned = await _tombstonedMessageIds(tx, [
      for (final message in messages) message.messageId,
    ]);
    final now = clock.now().toUtc();
    // P1-02：导出可以是可见后缀（首序号不是 1）或含合法删除空洞。导入副本按
    // 实际保留行**连续重编号**（保持原顺序），owner 的 first_visible_seq=1 与
    // 连续 seq 因此总是自洽：客户端从 1 读取不会遇到格式错误，也不会把"已删除"
    // 与"存储损坏"混在一起。消息 id 不变，正文不重写。
    final retained =
        <ExportMessage>[
          for (final message in messages)
            if (!tombstoned.contains(message.messageId)) message,
        ]..sort((a, b) {
          final bySeq = a.seq.compareTo(b.seq);
          return bySeq != 0 ? bySeq : a.messageId.compareTo(b.messageId);
        });
    // 导出包 v1 只携带 conversationId + 消息，**没有**会话类型/名称/参与者
    // （`ExportConversation` 仅这两项）。因此无法忠实区分私聊与群聊：
    // * 不把它误写成可被未来成员读取的 'all' 群：导入历史只对 owner 可见；
    // * 使用 'joined' 语义，之后加入的成员从 head+1 起可见，不会读到导入历史
    //   （AC-01 跨用户隐私）；owner 的 first_visible_seq=1 保证 owner 可读回；
    // * 忠实恢复私聊/原群名需要扩展导出包格式（未来工单，已记录为残余项）。
    await tx.execute(
      '''INSERT INTO social_conversations
         (id, owner_account_id, name, history_visibility, created_at)
         VALUES (?, ?, ?, 'joined', ?)''',
      [conversationId, ownerAccountId, '导入的历史会话', now.millisecondsSinceEpoch],
    );
    await tx.execute(
      '''INSERT INTO social_members
         (conversation_id, account_id, joined_at, first_visible_seq)
         VALUES (?, ?, ?, 1)''',
      [conversationId, ownerAccountId, now.millisecondsSinceEpoch],
    );
    var seq = 0;
    var written = 0;
    final messageIdMap = <String, String>{};
    for (final message in retained) {
      _validateId(message.messageId);
      _validateId(message.senderId);
      if (message.seq <= 0) {
        throw const ImportRejected('seq');
      }
      final kind = MessageKind.tryParse(message.kind);
      if (kind == null) throw const ImportRejected('kind');
      final String encoded;
      try {
        encoded = jsonEncode(message.body);
      } catch (_) {
        throw const ImportRejected('body');
      }
      // 原始 ID 已先通过删除水位复验；只有保留消息才在这里分配目标 ID。
      final targetMessageId =
          messageIdFor?.call(message.messageId) ?? message.messageId;
      _validateId(targetMessageId);
      final sealed = _cipher.encrypt(
        encoded,
        aad: 'messages:body:$targetMessageId',
      );
      seq += 1;
      final clientMsgId = 'imported-$seq';
      if (clientMsgId.length > 64) throw const ImportRejected('seq');
      await tx.execute(
        '''INSERT INTO messages
           (message_id, conversation_id, seq, sender_id, client_msg_id, kind,
            body, sent_at)
           VALUES (?, ?, ?, ?, ?, ?, ?, ?)''',
        [
          targetMessageId,
          conversationId,
          seq,
          message.senderId,
          clientMsgId,
          kind.wire,
          sealed,
          message.sentAt.toUtc().toIso8601String(),
        ],
      );
      messageIdMap[message.messageId] = targetMessageId;
      written++;
    }
    await tx.execute(
      '''INSERT INTO message_heads(conversation_id, seq) VALUES (?, ?)
         ON CONFLICT(conversation_id) DO UPDATE SET seq = excluded.seq''',
      [conversationId, seq],
    );
    return ImportConversationResult(
      written: written,
      skipped: messages.length - written,
      messageIdMap: messageIdMap,
      tombstonedSourceIds: tombstoned,
    );
  }

  @override
  Future<int> putMemories(
    String ownerAccountId,
    List<Map<String, Object?>> memories, {
    ImportMemoryLinkContext? linkContext,
  }) => writeMemories(
    _active,
    ownerAccountId,
    memories,
    linkContext: linkContext,
  );

  /// 在给定事务内写入记忆（v1/v2 共用）。
  ///
  /// * v1（未传 [targetProfileId]）：沿用「目标账号唯一自有 AI profile」「单来源
  ///   AI profile」规则。
  /// * v2（[targetProfileId] 显式指定，来自冻结映射）：只写到一个目标 profile，
  ///   调用方按来源 AI profile 分组，因此不再要求目标只有唯一 profile。
  Future<int> writeMemories(
    Tx tx,
    String ownerAccountId,
    List<Map<String, Object?>> memories, {
    ImportMemoryLinkContext? linkContext,
    String? targetProfileId,
  }) async {
    if (memories.isEmpty) return 0;
    final profile = targetProfileId == null
        ? await _singleOwnedAiProfile(tx, ownerAccountId)
        : await _explicitOwnedAiProfile(tx, ownerAccountId, targetProfileId);

    // 一个目标 AI profile 只能承接一个来源 AI profile 的记忆；多个来源在
    // scope 重映射后会合并语义（不同 AI 的记忆混在一起），必须整包拒绝。
    // v2 调用方已按来源分组，这里只对 v1 的「一次写入混合来源」拒绝。
    if (targetProfileId == null) {
      final sourceProfiles = <String>{};
      for (final memory in memories) {
        final source = memory['aiProfileId'];
        if (source is String && source.isNotEmpty) {
          if (!_idPattern.hasMatch(source)) {
            throw const ImportRejected('memoryProfile');
          }
          sourceProfiles.add(source);
        }
      }
      if (sourceProfiles.length > 1) {
        throw const ImportRejected('memoryProfiles');
      }
    }

    var imported = 0;
    for (final memory in memories) {
      final oldId = memory['memoryId'];
      if (oldId is! String || !_idPattern.hasMatch(oldId)) {
        throw const ImportRejected('memoryId');
      }
      final String dbTier;
      switch (memory['tier']) {
        case 'T0':
          dbTier = 't0';
        case 'T1':
          dbTier = 't1';
        default:
          throw const ImportRejected('memoryTier');
      }
      final text = memory['text'];
      if (text is! String || text.trim().isEmpty) {
        throw const ImportRejected('memoryBody');
      }
      final status = memory['status'] ?? 'active';
      if (status is! String || !_memoryStatuses.contains(status)) {
        throw const ImportRejected('memoryStatus');
      }
      final evidence = memory['evidence'] ?? 'userStated';
      if (evidence is! String || !_memoryEvidences.contains(evidence)) {
        throw const ImportRejected('memoryEvidence');
      }
      final createdRaw = memory['createdAt'];
      final DateTime createdAt;
      if (createdRaw == null) {
        createdAt = clock.now().toUtc();
      } else if (createdRaw is String &&
          DateTime.tryParse(createdRaw) != null) {
        createdAt = DateTime.parse(createdRaw).toUtc();
      } else {
        throw const ImportRejected('memoryCreatedAt');
      }

      final oldOwnerRaw = memory['owningOperatorId'];
      final oldAiRaw = memory['aiAccountId'];
      final oldOwner = oldOwnerRaw is String && _idPattern.hasMatch(oldOwnerRaw)
          ? oldOwnerRaw
          : null;
      final oldAiAccount = oldAiRaw is String && _idPattern.hasMatch(oldAiRaw)
          ? oldAiRaw
          : null;
      final sourceProfileRaw = memory['aiProfileId'];
      final sourceProfile =
          sourceProfileRaw is String && sourceProfileRaw.isNotEmpty
          ? sourceProfileRaw
          : null;

      // scope 重映射：AI profile 段换成目标 profile；private 的 peer 账户按
      // owner/AI/已存在账户重映射；group/topic 的会话/话题 id 保持原值。
      // 字段名用 `scope`（`scopeKey` 会被导出清洗器当作敏感字段剥掉）。
      final scopeRaw = memory['scope'] ?? memory['scopeKey'];
      if (scopeRaw is! String) {
        throw const ImportRejected('memoryScope');
      }
      final scopeParts = scopeRaw.split(':');
      final scopeKind = scopeParts.first;
      final expectedLength = switch (scopeKind) {
        'private' => 3,
        'group' => 3,
        'topic' => 4,
        _ => 0,
      };
      if (expectedLength == 0 ||
          scopeParts.length != expectedLength ||
          !scopeParts.every(_idPattern.hasMatch)) {
        throw const ImportRejected('memoryScope');
      }
      if (sourceProfile != null && scopeParts[1] != sourceProfile) {
        throw const ImportRejected('memoryScope');
      }
      final remappedParts = List<String>.of(scopeParts);
      remappedParts[1] = profile.id;
      if (scopeKind == 'private') {
        remappedParts[2] =
            await _resolveMemoryAccount(
              tx,
              scopeParts[2],
              owner: ownerAccountId,
              aiAccountId: profile.aiAccountId,
              oldOwner: oldOwner,
              oldAiAccount: oldAiAccount,
            ) ??
            ownerAccountId;
      }
      final scope = remappedParts.join(':');

      final sourceRaw = memory['sourceAccountId'];
      if (sourceRaw != null && sourceRaw is! String) {
        throw const ImportRejected('memoryAccount');
      }
      final String sourceAccount;
      if (sourceRaw is String) {
        if (!_idPattern.hasMatch(sourceRaw)) {
          throw const ImportRejected('memoryAccount');
        }
        sourceAccount =
            await _resolveMemoryAccount(
              tx,
              sourceRaw,
              owner: ownerAccountId,
              aiAccountId: profile.aiAccountId,
              oldOwner: oldOwner,
              oldAiAccount: oldAiAccount,
            ) ??
            ownerAccountId;
      } else {
        sourceAccount = ownerAccountId;
      }

      final aboutRaw = memory['aboutAccountId'];
      if (aboutRaw != null && aboutRaw is! String) {
        throw const ImportRejected('memoryAccount');
      }
      String? aboutAccount;
      if (aboutRaw is String) {
        if (!_idPattern.hasMatch(aboutRaw)) {
          throw const ImportRejected('memoryAccount');
        }
        aboutAccount = await _resolveMemoryAccount(
          tx,
          aboutRaw,
          owner: ownerAccountId,
          aiAccountId: profile.aiAccountId,
          oldOwner: oldOwner,
          oldAiAccount: oldAiAccount,
        );
      }

      var newId = oldId;
      final existing = await tx.query(
        'SELECT owning_operator_id FROM encrypted_memory WHERE id = ?',
        [oldId],
      );
      if (existing.isNotEmpty) {
        if (existing.single['owning_operator_id'] == ownerAccountId) {
          // 已导入过（同 owner）：跳过，不覆盖、不重复计数。
          continue;
        }
        do {
          newId = _randomMemoryId();
        } while ((await tx.query(
          'SELECT 1 FROM encrypted_memory WHERE id = ?',
          [newId],
        )).isNotEmpty);
      }

      final sealed = _cipher.encrypt(
        text,
        aad: jsonEncode([ownerAccountId, profile.id, scope, newId]),
      );
      await tx.execute(
        '''INSERT INTO encrypted_memory
           (id, owning_operator_id, ai_profile_id, source_account_id,
            about_account_id, scope_key, tier, status, evidence,
            encrypted_body, created_at, capture_key)
           VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL)''',
        [
          newId,
          ownerAccountId,
          profile.id,
          sourceAccount,
          aboutAccount,
          scope,
          dbTier,
          status,
          evidence,
          sealed,
          createdAt.toIso8601String(),
        ],
      );

      // R3/E1：提供批次上下文时，来源链接只能由本批次实际写入的消息映射
      // 重建；禁止仅凭目标库存在同 ID 消息自动关联。缺失与删除水位命中
      // 分别计数，且同一原始 ID 只计一次。
      final rawLinks = memory['sourceMessageIds'];
      if (rawLinks != null && rawLinks is! List) {
        throw const ImportRejected('memorySource');
      }
      final sourceLinks = <String>{};
      if (rawLinks is List) {
        for (final link in rawLinks) {
          if (link is! String || !_idPattern.hasMatch(link)) {
            throw const ImportRejected('memorySource');
          }
          sourceLinks.add(link);
        }
      }
      final targetLinks = <String>{};
      if (linkContext == null) {
        // 旧调用方（直接使用落点的测试/工具）保留存在性过滤；正式导入服务
        // 始终提供 linkContext，因此不会走这条兼容路径。
        for (var start = 0; start < sourceLinks.length; start += 400) {
          final linkList = sourceLinks.toList()..sort();
          final chunk = linkList.sublist(
            start,
            min(start + 400, linkList.length),
          );
          final rows = await tx.query(
            'SELECT message_id FROM messages WHERE message_id IN '
            '(${List.filled(chunk.length, '?').join(',')})',
            chunk,
          );
          targetLinks.addAll({
            for (final row in rows) row['message_id']! as String,
          });
        }
      } else {
        for (final sourceId in sourceLinks) {
          final targetId = linkContext.messageIdMap[sourceId];
          if (targetId != null) {
            targetLinks.add(targetId);
          } else if (linkContext.tombstonedSourceIds.contains(sourceId)) {
            linkContext.watermarkHits++;
          } else {
            linkContext.sourceMissing++;
          }
        }
      }
      for (final targetId in targetLinks.toList()..sort()) {
        await tx.execute(
          'INSERT OR IGNORE INTO memory_source_messages '
          '(memory_id, source_message_id) VALUES (?, ?)',
          [newId, targetId],
        );
      }
      imported++;
    }
    return imported;
  }

  static const Set<String> _extractionStatuses = {
    'extracted',
    'unsupported',
    'empty',
    'error',
  };

  /// 导入 owner 附件：索引 + 内联 blob（base64）校验通过后落 blob 与索引行。
  ///
  /// * 缺 `blobBase64`（旧索引-only 包 / 超预算条目）→ `ImportUnsupported`，整包回滚；
  /// * blob 解码长度/sha256 与索引不符 → `ImportRejected`，整包回滚；
  /// * id 已存在且同 owner 同 sha256 → 跳过（消息引用继续指向既有附件）；
  /// * id 被其他 owner 或不同内容占用 → `ImportRejected`（不改写消息 body 里的
  ///   attachmentId，避免悬挂引用）；
  /// * blob 写在 `{mediaDir}/{owner}/{id}`，事务回滚/提交失败时删除本次已写 blob。
  @override
  Future<void> putAttachments(
    String ownerAccountId,
    List<Map<String, Object?>> attachments,
  ) async {
    await writeAttachments(_active, ownerAccountId, attachments);
  }

  /// 在给定事务内写入附件（v1/v2 共用），返回**实际写入**的条数
  /// （同 owner 同 sha256 的既有条目跳过，不计数）。
  ///
  /// v2 包字节走分块落到暂存目录：条目带 `file`（包内相对路径）时由
  /// [stagedFiles] 映射到磁盘绝对路径读取字节，不再要求 `blobBase64`；
  /// 字节仍校验长度与 sha256，确认后写入 `{mediaDir}/{owner}/{id}`。
  Future<int> writeAttachments(
    Tx tx,
    String ownerAccountId,
    List<Map<String, Object?>> attachments, {
    Map<String, String>? stagedFiles,
  }) async {
    if (attachments.isEmpty) return 0;
    final mediaDir = _mediaDir;
    if (mediaDir == null) throw const ImportUnsupported('attachments');
    var inserted = 0;

    for (final attachment in attachments) {
      final rawId = attachment['attachmentId'];
      if (rawId is! String || !_idPattern.hasMatch(rawId)) {
        throw const ImportRejected('attachmentId');
      }
      final kind = attachment['kind'];
      if (kind is! String || kind.isEmpty || kind.length > 32) {
        throw const ImportRejected('attachmentKind');
      }
      final mime = attachment['mime'];
      if (mime is! String || mime.trim().isEmpty || mime.length > 255) {
        throw const ImportRejected('attachmentMime');
      }
      final size = attachment['size'];
      final digest = attachment['sha256'];
      if (size is! int || size < 0 || digest is! String || digest.isEmpty) {
        throw const ImportRejected('attachmentIndex');
      }
      final inline = attachment['blobBase64'];
      final List<int> bytes;
      final stagedPath = stagedFiles == null
          ? null
          : stagedFiles[attachment['file']];
      if (inline is String) {
        try {
          bytes = base64Decode(inline);
        } catch (_) {
          throw const ImportRejected('attachmentBlob');
        }
      } else if (stagedPath != null) {
        try {
          bytes = await File(stagedPath).readAsBytes();
        } catch (_) {
          throw const ImportRejected('attachmentBlob');
        }
      } else {
        throw const ImportUnsupported('attachments');
      }
      if (bytes.length != size || sha256.convert(bytes).toString() != digest) {
        throw const ImportRejected('attachmentBlob');
      }
      final conversationRaw = attachment['conversationId'];
      String? conversationId;
      if (conversationRaw != null) {
        if (conversationRaw is! String ||
            !_idPattern.hasMatch(conversationRaw)) {
          throw const ImportRejected('attachmentConversation');
        }
        conversationId = conversationRaw;
      }
      final statusRaw = attachment['extractionStatus'];
      final status =
          statusRaw is String && _extractionStatuses.contains(statusRaw)
          ? statusRaw
          : 'unsupported';
      final extractedRaw = attachment['extractedText'];
      if (extractedRaw != null && extractedRaw is! String) {
        throw const ImportRejected('attachmentText');
      }
      if (status == 'extracted' && extractedRaw is! String) {
        // 声称抽取成功却没有正文：拒绝，不写"看起来已抽取"的假状态。
        throw const ImportRejected('attachmentText');
      }
      int? optionalInt(String field) {
        final value = attachment[field];
        if (value == null) return null;
        if (value is! int || value < 0) {
          throw const ImportRejected('attachmentIndex');
        }
        return value;
      }

      final width = optionalInt('width');
      final height = optionalInt('height');
      final durationMs = optionalInt('durationMs');
      final createdRaw = attachment['createdAt'];
      final DateTime createdAt;
      if (createdRaw is String && DateTime.tryParse(createdRaw) != null) {
        createdAt = DateTime.parse(createdRaw).toUtc();
      } else {
        createdAt = clock.now().toUtc();
      }

      final existing = await tx.query(
        'SELECT owner_account_id, sha256 FROM attachments WHERE id = ?',
        [rawId],
      );
      if (existing.isNotEmpty) {
        final row = existing.single;
        if (row['owner_account_id'] == ownerAccountId &&
            row['sha256'] == digest) {
          // 同一附件已存在（重复导入）：跳过，消息引用仍指向它。
          continue;
        }
        throw const ImportRejected('attachmentConflict');
      }

      final ownerDir = Directory('$mediaDir/$ownerAccountId');
      await ownerDir.create(recursive: true);
      final file = File('$mediaDir/$ownerAccountId/$rawId');
      await file.writeAsBytes(bytes, flush: true);
      _writtenBlobs.add(file.path);

      String? sealedText;
      if (extractedRaw is String && status == 'extracted') {
        sealedText = _cipher.encrypt(
          extractedRaw,
          aad: 'attachments:text:$rawId',
        );
      }
      await tx.execute(
        '''INSERT INTO attachments
           (id, owner_account_id, conversation_id, kind, mime, size, sha256,
            rel_path, width, height, duration_ms, extracted_text,
            extraction_status, created_at)
           VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)''',
        [
          rawId,
          ownerAccountId,
          conversationId,
          kind,
          mime,
          size,
          digest,
          '$ownerAccountId/$rawId',
          width,
          height,
          durationMs,
          sealedText,
          status,
          createdAt.toIso8601String(),
        ],
      );
      inserted++;
    }
    return inserted;
  }

  /// 会话/消息/账号 id 的生产字符集（与 `validateId` 一致：`[A-Za-z0-9_-]{1,128}`）。
  static final RegExp _idPattern = RegExp(r'^[A-Za-z0-9_-]{1,128}$');

  static void _validateId(String value) {
    if (!_idPattern.hasMatch(value)) throw const ImportRejected('id');
  }
}
