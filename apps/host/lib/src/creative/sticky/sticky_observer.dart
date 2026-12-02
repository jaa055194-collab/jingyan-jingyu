/// CR-12 规则候选观察者。
///
/// 在 `AcceptedMessageFanout` 中最后追加。只读取消息本身；真正的来源证明
/// 与当前归属/授权复核在 [StickyNoteService.proposeFromAcceptedMessage]
/// 的同一事务里完成。读不到 `owner_ai_direct_sources` mapping、群聊、第三人、
/// AI 自己消息或普通闲聊都静默不写。
///
/// 观察者失败不得影响已接受消息：fanout 已隔离每次调用异常，这里再兜底吞掉
/// 异常且不记录正文（避免日志泄露）。
library;

import 'package:jingyu_core/jingyu_core.dart';

import '../../messages/accepted_message_observer.dart';
import '../../messages/message_store.dart';
import 'sticky_service.dart';

/// 规则优先、无模型调用的便利贴候选观察者。
final class StickyNoteObserver implements AcceptedMessageObserver {
  StickyNoteObserver({required this.service});

  final StickyNoteService service;

  /// 测试/诊断入口；返回真实的校验或幂等结果。
  Future<Result<Map<String, Object?>>> observe(StoredMessage message) =>
      service.proposeFromAcceptedMessage(message: message);

  @override
  Future<void> onAccepted(StoredMessage message) async {
    try {
      await observe(message);
    } catch (_) {
      // Accepted input is already committed. Never let an observer failure or
      // private exception text escape into logs.
    }
  }
}
