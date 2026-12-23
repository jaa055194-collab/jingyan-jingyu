/// 消息内核：会话内单调 seq、client_msg_id 幂等、差集同步（FR-14、AC-18）。
///
/// 这里给出接口与内存实现。持久化实现（SQLite）必须通过同一组契约测试
/// `test/message_store_contract.dart`，见 docs/modules/M03-messages.md。
library;

import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../storage/message_append_port.dart';

// P2-14：消息记录与事务内追加端口定义在共享内核（storage/），这里重导出以保持
// 既有 `import 'message_store.dart'` 的调用方不变。
export '../storage/message_append_port.dart' show AppendResult, StoredMessage;

/// 差集一页。
class SyncPage {
  const SyncPage(this.messages, {required this.hasMore});

  final List<StoredMessage> messages;
  final bool hasMore;
}

/// 修订增量一页（编辑/撤回后的当前状态，按修订号升序）。
class RevisionPage {
  const RevisionPage(this.messages, {required this.hasMore});

  final List<StoredMessage> messages;
  final bool hasMore;
}

/// 撤回结果：撤回后的占位消息（含新的修订号）。
class RecallResult {
  const RecallResult(this.message);

  final StoredMessage message;

  int get revision => message.revision;
}

/// 一条编辑历史版本（旧正文加密存储）。
class EditVersion {
  const EditVersion({
    required this.editId,
    required this.messageId,
    required this.editorId,
    required this.body,
    required this.editedAt,
  });

  final String editId;
  final String messageId;
  final String editorId;
  final Map<String, Object?> body;
  final DateTime editedAt;
}

/// 编辑结果：新消息与本次产生的旧版本 id（审计只存该 id）。
class EditResult {
  const EditResult(this.message, this.editId);

  final StoredMessage message;
  final String editId;
}

/// 消息存储契约。
abstract class MessageStore {
  /// 追加消息。同一 (conversationId, senderId, clientMsgId) 只写一次。
  Future<Result<AppendResult>> append({
    required String conversationId,
    required String senderId,
    required String clientMsgId,
    required MessageKind kind,
    required Map<String, Object?> body,
  });

  /// 取 seq > [afterSeq] 的消息，按 seq 升序，最多 [limit] 条。
  Future<Result<SyncPage>> since({
    required String conversationId,
    required int afterSeq,
    int limit = 200,
  });

  /// 记录设备已读位点，只前进不后退（按设备取最大值）。
  ///
  /// [accountId] 存在时在同一次写入中推进账号+会话合并已读上界（所有设备
  /// 最大值）；旧调用方不传时只保留设备游标，行为不变。
  Future<int> ack({
    required String conversationId,
    required String deviceId,
    required int seq,
    String? accountId,
  });

  /// 账号+会话合并已读上界（该账号各设备已读的最大 seq）；没有记录为 0。
  ///
  /// 与设备游标分开持久化：设备撤销或 ACK 重放都不应让上界倒退。
  Future<int> accountReadSeq({
    required String conversationId,
    required String accountId,
  });

  /// 会话当前最大 seq。
  Future<int> headSeq(String conversationId);

  /// 读取单条消息；不存在或跨会话一律 notFound。授权由调用方判定。
  Future<Result<StoredMessage>> read({
    required String conversationId,
    required String messageId,
  });

  /// 撤回自己的消息：仅发送者、24 小时内、未撤回时成功。
  /// 成功后正文替换为 `{"recalled": true}` 占位，seq 保持不变（留痕与分页稳定），
  /// 并分配一个新的会话修订号让已同步设备增量收敛。
  Future<Result<RecallResult>> recall({
    required String conversationId,
    required String messageId,
    required String senderId,
    int? expectedRefRevision,
  });

  /// 编辑自己的未撤回消息：旧正文写入加密编辑历史，返回新消息与旧版本 id。
  Future<Result<EditResult>> edit({
    required String conversationId,
    required String messageId,
    required String senderId,
    required Map<String, Object?> body,
  });

  /// 取修订号 > [afterRevision] 的消息当前状态（编辑/撤回都保留原 seq）。
  ///
  /// [minSeq] 是调用者（按成员历史下界）可见的最小序号：过滤必须在分页
  /// `LIMIT` **之前**生效，否则下界之外的大量修订会占满一页配额，让可见
  /// 修订永远轮不到下发（客户端修订游标也无法前进）。
  Future<Result<RevisionPage>> changesSince({
    required String conversationId,
    required int afterRevision,
    int limit = 200,
    int minSeq = 1,
  });

  /// 会话当前修订号；0 表示该会话还没有任何编辑/撤回。
  Future<int> revision(String conversationId);

  /// 读取某消息的编辑历史（仅供管理员路由使用）。
  Future<Result<List<EditVersion>>> editHistory({
    required String conversationId,
    required String messageId,
  });
}

/// 内存实现。
class InMemoryMessageStore implements MessageStore {
  InMemoryMessageStore({
    this.clock = const SystemClock(),
    String Function()? newId,
  }) : _newId = newId ?? _counterIds();

  final Clock clock;
  final String Function() _newId;

  final Map<String, List<StoredMessage>> _byConversation = {};
  final Map<String, StoredMessage> _byIdempotencyKey = {};
  final Map<String, int> _acks = {};
  final Map<String, int> _accountReads = {};
  final Set<String> _recalled = {};
  final Map<String, int> _revisions = {};
  final Map<String, List<EditVersion>> _edits = {};

  static String Function() _counterIds() {
    var n = 0;
    return () => 'm${++n}';
  }

  @override
  Future<Result<AppendResult>> append({
    required String conversationId,
    required String senderId,
    required String clientMsgId,
    required MessageKind kind,
    required Map<String, Object?> body,
  }) async {
    if (clientMsgId.isEmpty || clientMsgId.length > 64) {
      return err(FailureCode.invalidArgument, 'clientMsgId 长度必须为 1–64');
    }
    final key = '$conversationId|$senderId|$clientMsgId';
    final existing = _byIdempotencyKey[key];
    if (existing != null) return Ok(AppendResult(existing, duplicate: true));

    final list = _byConversation.putIfAbsent(conversationId, () => []);
    final message = StoredMessage(
      conversationId: conversationId,
      seq: list.length + 1,
      messageId: _newId(),
      senderId: senderId,
      clientMsgId: clientMsgId,
      kind: kind,
      body: Map.unmodifiable(body),
      sentAt: clock.now().toUtc(),
    );
    list.add(message);
    _byIdempotencyKey[key] = message;
    return Ok(AppendResult(message, duplicate: false));
  }

  @override
  Future<Result<SyncPage>> since({
    required String conversationId,
    required int afterSeq,
    int limit = 200,
  }) async {
    if (afterSeq < 0) return err(FailureCode.invalidArgument, 'afterSeq 不能为负');
    if (limit <= 0 || limit > 1000) {
      return err(FailureCode.invalidArgument, 'limit 必须在 1–1000');
    }
    final list = _byConversation[conversationId] ?? const <StoredMessage>[];
    final tail = list.where((m) => m.seq > afterSeq).toList();
    return Ok(
      SyncPage(tail.take(limit).toList(), hasMore: tail.length > limit),
    );
  }

  @override
  Future<int> ack({
    required String conversationId,
    required String deviceId,
    required int seq,
    String? accountId,
  }) async {
    final key = '$conversationId|$deviceId';
    final head = await headSeq(conversationId);
    final clamped = seq > head ? head : seq;
    final current = _acks[key] ?? 0;
    final next = clamped > current ? clamped : current;
    _acks[key] = next;
    if (accountId != null) {
      final accountKey = '$conversationId|$accountId';
      final accountCurrent = _accountReads[accountKey] ?? 0;
      _accountReads[accountKey] = next > accountCurrent ? next : accountCurrent;
    }
    return next;
  }

  @override
  Future<int> accountReadSeq({
    required String conversationId,
    required String accountId,
  }) async => _accountReads['$conversationId|$accountId'] ?? 0;

  @override
  Future<int> headSeq(String conversationId) async =>
      _byConversation[conversationId]?.length ?? 0;

  @override
  Future<Result<StoredMessage>> read({
    required String conversationId,
    required String messageId,
  }) async {
    final list = _byConversation[conversationId];
    final message = list
        ?.where((candidate) => candidate.messageId == messageId)
        .firstOrNull;
    if (message == null) return err(FailureCode.notFound, 'message not found');
    return Ok(message);
  }

  @override
  Future<Result<RecallResult>> recall({
    required String conversationId,
    required String messageId,
    required String senderId,
    int? expectedRefRevision,
  }) async {
    final list = _byConversation[conversationId];
    final index = list == null
        ? -1
        : list.indexWhere((m) => m.messageId == messageId);
    if (index < 0) return err(FailureCode.notFound, 'message not found');
    final message = list![index];
    if (message.senderId != senderId) {
      return err(FailureCode.forbidden, 'only the sender can recall');
    }
    if (clock.now().toUtc().difference(message.sentAt) >
        const Duration(hours: 24)) {
      return err(FailureCode.forbidden, 'recall window expired');
    }
    if (_recalled.contains(messageId)) {
      return err(FailureCode.invalidArgument, 'already recalled');
    }
    final tombstone = StoredMessage(
      conversationId: message.conversationId,
      seq: message.seq,
      messageId: message.messageId,
      senderId: message.senderId,
      clientMsgId: message.clientMsgId,
      kind: message.kind,
      body: Map<String, Object?>.unmodifiable({'recalled': true}),
      sentAt: message.sentAt,
      revision: _nextRevision(conversationId),
    );
    list[index] = tombstone;
    _recalled.add(messageId);
    _byIdempotencyKey['$conversationId|$senderId|${message.clientMsgId}'] =
        tombstone;
    return Ok(RecallResult(tombstone));
  }

  @override
  Future<Result<EditResult>> edit({
    required String conversationId,
    required String messageId,
    required String senderId,
    required Map<String, Object?> body,
  }) async {
    final list = _byConversation[conversationId];
    final index = list == null
        ? -1
        : list.indexWhere((m) => m.messageId == messageId);
    if (index < 0) return err(FailureCode.notFound, 'message not found');
    final message = list![index];
    if (message.senderId != senderId) {
      return err(FailureCode.forbidden, 'only the sender can edit');
    }
    if (_recalled.contains(messageId)) {
      return err(
        FailureCode.invalidArgument,
        'recalled message cannot be edited',
      );
    }
    final String encoded;
    try {
      encoded = jsonEncode(body);
    } on JsonUnsupportedObjectError {
      return err(FailureCode.invalidArgument, 'Body must be a JSON object');
    }
    final editId = _newId();
    final editedAt = clock.now().toUtc();
    _edits
        .putIfAbsent('$conversationId|$messageId', () => [])
        .add(
          EditVersion(
            editId: editId,
            messageId: messageId,
            editorId: senderId,
            body: message.body,
            editedAt: editedAt,
          ),
        );
    final updated = StoredMessage(
      conversationId: message.conversationId,
      seq: message.seq,
      messageId: message.messageId,
      senderId: message.senderId,
      clientMsgId: message.clientMsgId,
      kind: message.kind,
      body: Map<String, Object?>.unmodifiable(
        jsonDecode(encoded) as Map<String, dynamic>,
      ),
      sentAt: message.sentAt,
      revision: _nextRevision(conversationId),
    );
    list[index] = updated;
    _byIdempotencyKey['$conversationId|$senderId|${message.clientMsgId}'] =
        updated;
    return Ok(EditResult(updated, editId));
  }

  @override
  Future<Result<RevisionPage>> changesSince({
    required String conversationId,
    required int afterRevision,
    int limit = 200,
    int minSeq = 1,
  }) async {
    if (afterRevision < 0 || minSeq < 1) {
      return err(FailureCode.invalidArgument, 'afterRevision/minSeq 无效');
    }
    if (limit <= 0 || limit > 1000) {
      return err(FailureCode.invalidArgument, 'limit 必须在 1–1000');
    }
    final list = _byConversation[conversationId] ?? const <StoredMessage>[];
    final tail = [
      for (final message in list)
        if (message.revision > afterRevision && message.seq >= minSeq) message,
    ]..sort((a, b) => a.revision.compareTo(b.revision));
    return Ok(
      RevisionPage(tail.take(limit).toList(), hasMore: tail.length > limit),
    );
  }

  @override
  Future<int> revision(String conversationId) async =>
      _revisions[conversationId] ?? 0;

  int _nextRevision(String conversationId) {
    final next = (_revisions[conversationId] ?? 0) + 1;
    _revisions[conversationId] = next;
    return next;
  }

  @override
  Future<Result<List<EditVersion>>> editHistory({
    required String conversationId,
    required String messageId,
  }) async => Ok(
    List<EditVersion>.unmodifiable(
      _edits['$conversationId|$messageId'] ?? const [],
    ),
  );
}
