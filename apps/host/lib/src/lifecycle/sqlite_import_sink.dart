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
/// fail-closed：persona / memories / attachments 目前没有可安全恢复的规范落点
/// （导出包只有索引、没有人格目标 AI、没有附件 blob），非空内容一律抛
/// [ImportUnsupported] 显式失败，绝不谎报成功计数。
library;

import 'dart:async';
import 'dart:convert';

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

class SqliteImportSink implements ImportSink {
  SqliteImportSink({
    required Database database,
    required ColumnCipher cipher,
    this.clock = const SystemClock(),
  }) : _database = database,
       _cipher = cipher;

  final Database _database;
  final ColumnCipher _cipher;
  final Clock clock;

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
    if (future == null || release == null) return;
    if (!release.isCompleted) release.complete(false);
    try {
      await future;
    } catch (_) {
      // 回滚路径吞掉事务错误：调用方保留原始失败原因。
    }
  }

  Tx get _active {
    final tx = _tx;
    if (tx == null) throw StateError('Import transaction is not active');
    return tx;
  }

  // --- ImportSink ------------------------------------------------------------

  @override
  Future<bool> hasPersona(String ownerAccountId) async => false;

  @override
  Future<void> putPersona(
    String ownerAccountId,
    Map<String, Object?> persona,
  ) async {
    if (persona.isEmpty) return;
    throw const ImportUnsupported('persona');
  }

  @override
  Future<bool> hasConversation(
    String ownerAccountId,
    String conversationId,
  ) async {
    final rows = await _active.query(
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
  Future<Set<String>> _tombstonedMessageIds(List<String> messageIds) async {
    final tx = _active;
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
    List<ExportMessage> messages,
  ) async {
    final tx = _active;
    _validateId(conversationId);
    final tombstoned = await _tombstonedMessageIds([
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
      final sealed = _cipher.encrypt(
        encoded,
        aad: 'messages:body:${message.messageId}',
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
          message.messageId,
          conversationId,
          seq,
          message.senderId,
          clientMsgId,
          kind.wire,
          sealed,
          message.sentAt.toUtc().toIso8601String(),
        ],
      );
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
    );
  }

  @override
  Future<void> putMemories(
    String ownerAccountId,
    List<Map<String, Object?>> memories,
  ) async {
    if (memories.isEmpty) return;
    throw const ImportUnsupported('memories');
  }

  @override
  Future<void> putAttachments(
    String ownerAccountId,
    List<Map<String, Object?>> attachments,
  ) async {
    if (attachments.isEmpty) return;
    // 导出包只有附件索引、没有 blob 字节；恢复悬挂索引会制造"已恢复"假象。
    throw const ImportUnsupported('attachments');
  }

  /// 会话/消息/账号 id 的生产字符集（与 `validateId` 一致：`[A-Za-z0-9_-]{1,128}`）。
  static final RegExp _idPattern = RegExp(r'^[A-Za-z0-9_-]{1,128}$');

  static void _validateId(String value) {
    if (!_idPattern.hasMatch(value)) throw const ImportRejected('id');
  }
}
