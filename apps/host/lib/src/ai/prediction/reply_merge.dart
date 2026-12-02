import 'package:jingyu_core/jingyu_core.dart';

import '../../messages/message_store.dart';

/// 连发合并等待（v2.1 §2.4 第 1 步）：
/// 收到一条消息后等 [quiet]（默认 1.5 秒）没有新消息就开始处理；期间有新消息
/// 就顺延，但总等待不超过 [maxTotal]（默认 3 秒）。
///
/// 语义与不静默丢消息：
/// - 同一会话内第一条消息成为 leader，负责收集整批并返回；批内包含每一条原文；
/// - 后到的消息只登记进当前批并立即返回 null（内容已并入 leader 的批，不会被丢）；
/// - 只有 leader 触发一次回复；跟随消息不重复生成回复。
///
/// 时间与等待都可注入，测试用 [FakeClock]+自定义 delay 即可确定性验证 1.5s/3s。
final class ReplyMergeWaiter {
  ReplyMergeWaiter({
    required Clock clock,
    Future<void> Function(Duration)? delay,
    this.quiet = const Duration(milliseconds: 1500),
    this.maxTotal = const Duration(seconds: 3),
  }) : _clock = clock,
       _delay = delay ?? _realDelay,
       assert(quiet > Duration.zero),
       assert(maxTotal >= quiet);

  final Clock _clock;
  final Future<void> Function(Duration) _delay;
  final Duration quiet;
  final Duration maxTotal;
  final Map<String, _PendingBatch> _pending = {};

  /// 登记一条消息；leader 返回完整批（至少含 [message]），跟随者返回 null。
  Future<List<StoredMessage>?> collect({
    required String conversationId,
    required StoredMessage message,
  }) async {
    var batch = _pending[conversationId];
    if (batch == null) {
      batch = _PendingBatch(_clock.now());
      _pending[conversationId] = batch;
      batch.messages.add(message);
      return _lead(conversationId, batch);
    }
    batch.messages.add(message);
    return null;
  }

  Future<List<StoredMessage>> _lead(
    String conversationId,
    _PendingBatch batch,
  ) async {
    try {
      var seen = batch.messages.length;
      while (true) {
        final elapsed = _clock.now().difference(batch.firstAt);
        final remaining = maxTotal - elapsed;
        if (remaining <= Duration.zero) break;
        final wait = remaining < quiet ? remaining : quiet;
        await _delay(wait);
        if (batch.messages.length > seen) {
          seen = batch.messages.length;
          continue;
        }
        // No new message in this window: the quiet period is satisfied.
        break;
      }
      return List<StoredMessage>.unmodifiable(batch.messages);
    } finally {
      _pending.remove(conversationId);
    }
  }
}

final class _PendingBatch {
  _PendingBatch(this.firstAt);

  final DateTime firstAt;
  final List<StoredMessage> messages = [];
}

/// 生产默认等待：真实计时器。
Future<void> _realDelay(Duration duration) => Future<void>.delayed(duration);