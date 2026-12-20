/// R3/W5 FR-37 接待问候门控：主人缺席且 `aiReceivesWhileAbsent=true` 时，访客
/// 室内拜访受理后由主人 AI 发一条问候——**每个 visitId 至多一条**，持久去重
/// （`world_visits.greeting_sent_at`），投递前复核撤权/关系/会话仍有效。
///
/// 边界（PR1 已知限制）：
/// * **实际发送、预算、静默窗与日上限**由装配侧注入的 [VisitGreetingPort] 提供；
///   本服务不自建绕过 T2 的发送通道。T2 主动槽位（`proactive_slots` / 用量预算 /
///   静默窗）与消息模块的适配器尚未接入（跨模块装配留待后续），未注入端口时
///   `maybeGreet` 直接返回 false、不写去重标记（不会丢问候也不会重复发）。
/// * 端口实现必须：
///   1) `canDeliverNow` 复核 T2 静默窗、日上限、用量预算与主人 L0 静默等；
///   2) `deliverGreeting` 走现有主动消息通道（`proactive_*` 源类型）并返回是否
///      真正投递；未投递（如预算不足）返回 false，本服务不写去重标记，允许后续重试。
library;

import 'package:jingyu_core/jingyu_core.dart';

import 'presence.dart';

/// 接待问候发送端口（由 composition 装配；T2/消息模块适配器可注入）。
abstract interface class VisitGreetingPort {
  /// 预算/静默窗/日上限复核：允许此刻投递才返回 true。
  Future<bool> canDeliverNow({
    required String hostOwnerId,
    required String visitorId,
    required DateTime now,
  });

  /// 实际发送（走既有主动消息通道）。成功投递返回 true。
  Future<bool> deliverGreeting({
    required String visitId,
    required String hostOwnerId,
    required String visitorId,
    required DateTime now,
  });
}

class VisitGreetingService {
  VisitGreetingService({
    required this.presence,
    required this.policy,
    required this.clock,
    this.port,
  });

  final PresenceService presence;
  final VisitAccessPolicy policy;
  final Clock clock;
  final VisitGreetingPort? port;

  Future<bool> _blockedPair(String visitorId, String hostOwnerId) async {
    try {
      return await policy.isBlocked(visitorId, hostOwnerId) ||
          await policy.isBlocked(hostOwnerId, visitorId);
    } catch (_) {
      return true; // fail-closed
    }
  }

  /// 对一次室内拜访尝试发送接待问候；返回是否真正投递（并首次写入去重标记）。
  Future<bool> maybeGreet(VisitSession visit) async {
    final greetingPort = port;
    if (greetingPort == null) return false;
    if (visit.location != VisitLocation.indoor || !visit.isActive) return false;
    final hostOwnerId = visit.hostOwnerId;
    final visitorId = visit.visitorId;
    final now = clock.now().toUtc();
    try {
      // 主人在场不需要 AI 接待问候；接待开关关闭同样不问候。
      if (await policy.isHostPresent(hostOwnerId)) return false;
      if (!await policy.aiReceivesWhileAbsent(hostOwnerId)) return false;
      if (await _blockedPair(visitorId, hostOwnerId)) return false;
      if (!await policy.areFriends(visitorId, hostOwnerId)) return false;
    } catch (_) {
      return false; // 策略读取失败：fail-closed，不问候。
    }
    // 投递前复核：会话仍 active、未过期/未暂停（撤回权立即阻断）。
    final current = await presence.getVisit(visit.visitId);
    if (current.isErr) return false;
    final live = current.value;
    if (!live.isActive || live.isPaused) return false;
    if (live.expiresAt != null && !live.expiresAt!.isAfter(now)) return false;
    // 预算/静默窗/日上限复核由端口负责（复用 T2 口径）。
    bool allowed;
    try {
      allowed = await greetingPort.canDeliverNow(
        hostOwnerId: hostOwnerId,
        visitorId: visitorId,
        now: now,
      );
    } catch (_) {
      allowed = false;
    }
    if (!allowed) return false;
    // 持久去重：先占位再投递（并发/重试/重连/重启下每 visitId 至多一条）。
    // 先写标记可避免并发重复；投递失败时释放标记允许后续重试。
    final claimed = await presence.markGreetingSent(visit.visitId, now);
    if (!claimed) return false;
    bool delivered;
    try {
      delivered = await greetingPort.deliverGreeting(
        visitId: visit.visitId,
        hostOwnerId: hostOwnerId,
        visitorId: visitorId,
        now: now,
      );
    } catch (_) {
      delivered = false;
    }
    if (!delivered) {
      await presence.clearGreetingSent(visit.visitId);
    }
    return delivered;
  }
}
