/// 可在调用方事务内追加消息的窄接口（P2-14）。
///
/// 放在共享内核，而不是 `messages/` 模块内：主动问候、模型主动消息、私聊入站、
/// 私聊回复观察者与时间胶囊等跨模块投递来源只依赖本接口，由装配层注入具体
/// 实现（SQLite 消息存储），不再 import 具体的消息存储实现文件。差集同步、
/// 搜索、修订等其余能力仍走既有消息模块路由/观察者。
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'database.dart';

/// 已存储的消息。
class StoredMessage {
  const StoredMessage({
    required this.conversationId,
    required this.seq,
    required this.messageId,
    required this.senderId,
    required this.clientMsgId,
    required this.kind,
    required this.body,
    required this.sentAt,
    this.revision = 0,
  });

  final String conversationId;
  final int seq;
  final String messageId;
  final String senderId;
  final String clientMsgId;
  final MessageKind kind;
  final Map<String, Object?> body;
  final DateTime sentAt;

  /// 会话内单调修订号（P1-03）；0 表示从未编辑/撤回。
  ///
  /// 编辑与撤回原地更新正文并保留 [seq]，已同步的设备只能靠修订号增量合并。
  final int revision;

  /// 下发给客户端的载荷（与 MessageEventFrame.payload 同构）。
  Map<String, Object?> toPayload() => {
    'conversationId': conversationId,
    'seq': seq,
    'messageId': messageId,
    'senderId': senderId,
    'kind': kind.wire,
    'body': body,
    'sentAt': sentAt.toUtc().toIso8601String(),
    if (revision > 0) 'revision': revision,
  };
}

/// 追加结果：[duplicate] 为 true 表示命中幂等，返回的是首次写入的那条。
class AppendResult {
  const AppendResult(this.message, {required this.duplicate});

  final StoredMessage message;
  final bool duplicate;
}

/// 事务内消息追加端口（P2-14）：由装配层注入 SQLite 存储实现。
///
/// 实现必须在 [tx] 内完成幂等查重与写入：相同 (conversationId, senderId,
/// clientMsgId) 只写一次并返回 `duplicate: true`；调用方在事务内抛出时随事务
/// 回滚；提交前消息对其它请求不可见。本接口只承诺写入，不承诺实时发布或
/// 搜索索引；需要这些下游动作的来源按显式策略在提交后处理。
abstract interface class MessageTxAppender {
  Future<Result<AppendResult>> appendInTransaction(
    Tx tx, {
    required String conversationId,
    required String senderId,
    required String clientMsgId,
    required MessageKind kind,
    required Map<String, Object?> body,
  });
}
