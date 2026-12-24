/// PR-2B：短期 P2 投影读取端口 + 组合根接线槽位。
///
/// 两条人格提示读取路径（结构化层组装 `brain/owner_ai_direct_reply_observer`
/// 与 raw-JSON 回退 `models/stateless_owner_chat`）共同经由本端口取短期动态状态
/// （当前心情 / 能量 / 近期关注话题 / 当前所在）。唯一生产实现是
/// `LifePersonaSync.projectedShortTerm`（organism 账本重放 + 世界快照）；空 map
/// 表示全部未知。
library;

/// 读取一个 (owner, ai) 实例当前的短期 P2 值（只含已知键；未知省略）。
typedef ShortTermP2Reader =
    Future<Map<String, String>> Function({
      required String ownerId,
      required String aiProfileId,
    });

/// 组合根装配期槽位：模型/回复链路先于生活模块构造，因此用可变槽位后接实现。
/// 未接线或实现失败时一律退化为空投影（动态键仅被滤除，绝不编造）。
final class ShortTermP2Slot {
  ShortTermP2Reader? reader;

  Future<Map<String, String>> read({
    required String ownerId,
    required String aiProfileId,
  }) async {
    final current = reader;
    if (current == null) return const <String, String>{};
    try {
      return await current(ownerId: ownerId, aiProfileId: aiProfileId);
    } catch (_) {
      // 生活投影失败绝不能让回复失败；退化为"全部未知"。
      return const <String, String>{};
    }
  }
}
