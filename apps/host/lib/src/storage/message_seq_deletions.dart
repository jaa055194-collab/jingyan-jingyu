/// 会话内被删除消息的序号记录（P1-01）。
///
/// 账号离开宿主时（FR-49）保留群只删除离开者的消息，`seq` 不会重新编号：
/// 这会在会话里留下真实的序号空洞。空洞只有在**存在删除记录**时才是合法
/// 删除；没有记录的缺号仍然是存储损坏，必须显式失败。差集同步与账号导出
/// 共用本文件的判定，避免两处规则漂移。
library;

import '../storage/database.dart';

/// 删除标记的只读查询契约。
abstract interface class MessageDeletionLog {
  /// 返回 `(fromSeq, toSeq]` 内已记录的删除序号；范围外一律不返回。
  Future<Set<int>> deletedSeqs(
    String conversationId, {
    required int fromSeq,
    required int toSeq,
  });
}

/// SQLite 实现：与消息删除在**同一事务**内写入，只记序号，不记正文。
class SqliteMessageDeletionLog implements MessageDeletionLog {
  SqliteMessageDeletionLog({required Database database}) : _database = database;

  final Database _database;

  static const String table = 'message_seq_deletions';

  /// 在调用方的事务内记录被删除的序号。
  ///
  /// 精简迁移集没有该表时直接跳过（与删除水位表的降级策略一致），不阻断
  /// 删除本身。
  static Future<void> recordInTx(
    Tx tx, {
    required String conversationId,
    required Iterable<int> seqs,
    required DateTime deletedAt,
  }) async {
    final values = seqs.where((seq) => seq > 0).toSet();
    if (values.isEmpty) return;
    final present = await tx.query(
      "SELECT 1 FROM sqlite_master WHERE type='table' AND name=? LIMIT 1",
      [table],
    );
    if (present.isEmpty) return;
    final at = deletedAt.toUtc().millisecondsSinceEpoch;
    for (final seq in values) {
      await tx.execute(
        'INSERT OR IGNORE INTO $table(conversation_id, seq, deleted_at) '
        'VALUES (?, ?, ?)',
        [conversationId, seq, at],
      );
    }
  }

  @override
  Future<Set<int>> deletedSeqs(
    String conversationId, {
    required int fromSeq,
    required int toSeq,
  }) async {
    if (toSeq < fromSeq) return const <int>{};
    final present = await _database.query(
      "SELECT 1 FROM sqlite_master WHERE type='table' AND name=? LIMIT 1",
      [table],
    );
    if (present.isEmpty) return const <int>{};
    final rows = await _database.query(
      'SELECT seq FROM $table WHERE conversation_id=? AND seq>=? AND seq<=?',
      [conversationId, fromSeq, toSeq],
    );
    return {for (final row in rows) row['seq']! as int};
  }
}

/// 缺口判定结果：[seqs] 为空表示缺口都可解释。
class MessageSeqGaps {
  const MessageSeqGaps(this.seqs);

  final List<int> seqs;

  bool get isEmpty => seqs.isEmpty;
}

/// 找出 `(fromSeq, toSeq]` 内既没有消息、也没有删除记录的序号。
///
/// [presentSeqs] 是同一范围内实际存在的消息序号（可以是全量或超集）。
/// 没有注入 [deletions]（或迁移集缺少删除表）时，任何缺号都按损坏返回，
/// 保持旧的严格语义。
Future<MessageSeqGaps> unexplainedSeqGaps({
  required String conversationId,
  required int fromSeq,
  required int toSeq,
  required Set<int> presentSeqs,
  MessageDeletionLog? deletions,
}) async {
  if (toSeq < fromSeq) return const MessageSeqGaps(<int>[]);
  final present = [
    for (final seq in presentSeqs)
      if (seq >= fromSeq && seq <= toSeq) seq,
  ]..sort();
  final missing = <int>[];
  var cursor = fromSeq;
  for (final seq in present) {
    for (var candidate = cursor; candidate < seq; candidate++) {
      missing.add(candidate);
    }
    cursor = seq + 1;
  }
  for (var candidate = cursor; candidate <= toSeq; candidate++) {
    missing.add(candidate);
  }
  if (missing.isEmpty) return const MessageSeqGaps(<int>[]);
  if (deletions == null) return MessageSeqGaps(List<int>.unmodifiable(missing));
  final recorded = await deletions.deletedSeqs(
    conversationId,
    fromSeq: fromSeq,
    toSeq: toSeq,
  );
  return MessageSeqGaps(
    List<int>.unmodifiable([
      for (final seq in missing)
        if (!recorded.contains(seq)) seq,
    ]),
  );
}
