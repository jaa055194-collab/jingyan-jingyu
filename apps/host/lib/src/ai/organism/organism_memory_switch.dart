/// PR-3A 开关：`JINGYU_ORGANISM_MEMORY_PROJECTION`。
///
/// 三态（GPT 2026-12-25 21:24 裁决）：
/// * `off`（缺省 / 缺失 / 非法 / 实例不匹配）：不采集、不检索、不整理；撤权、
///   更正、删除效果继续执行。
/// * `shadow`：同样执行 I6 授权校验，只登记 experience 事件（仅引用/元数据），
///   零新增模型调用、投递、配额与**正式记忆生效**（不写长期记忆、不注入）。
/// * `pilot:<ownerId>:<aiProfileId>`：完全匹配的实例才写长期记忆并允许检索/整理
///   生效；其它实例按 off。
///
/// 语法严格匹配，不做空白清洗或大小写归一：`" shadow "`、`"Shadow"` 均非法 → off。
library;

/// 一个 `(owner, aiProfile)` 实例上的记忆有效模式。
enum OrganismMemoryMode { off, shadow, pilot }

/// 解析后的开关（不可变值对象）。
final class OrganismMemorySwitch {
  const OrganismMemorySwitch._(this.mode, this.ownerId, this.aiProfileId);

  static const OrganismMemorySwitch off = OrganismMemorySwitch._(
    OrganismMemoryMode.off,
    null,
    null,
  );

  static const OrganismMemorySwitch shadow = OrganismMemorySwitch._(
    OrganismMemoryMode.shadow,
    null,
    null,
  );

  factory OrganismMemorySwitch.pilot({
    required String ownerId,
    required String aiProfileId,
  }) {
    if (!_validId(ownerId) || !_validId(aiProfileId)) {
      throw ArgumentError('Invalid pilot instance ids');
    }
    return OrganismMemorySwitch._(
      OrganismMemoryMode.pilot,
      ownerId,
      aiProfileId,
    );
  }

  static OrganismMemorySwitch parse(String? raw) {
    if (raw == null) return off;
    if (raw == 'off' || raw.isEmpty) return off;
    if (raw == 'shadow') return shadow;
    if (raw.startsWith('pilot:')) {
      final parts = raw.split(':');
      if (parts.length != 3) return off;
      final owner = parts[1];
      final ai = parts[2];
      if (!_validId(owner) || !_validId(ai)) return off;
      return OrganismMemorySwitch._(OrganismMemoryMode.pilot, owner, ai);
    }
    return off;
  }

  final OrganismMemoryMode mode;
  final String? ownerId;
  final String? aiProfileId;

  /// 是否采集/计算（shadow 全部实例；pilot 仅匹配实例）。
  bool collectsFor({required String ownerId, required String aiProfileId}) =>
      effectiveFor(ownerId: ownerId, aiProfileId: aiProfileId) !=
      OrganismMemoryMode.off;

  /// 该实例上的有效模式：pilot 只对匹配的 owner+ai 生效，其余按 off。
  OrganismMemoryMode effectiveFor({
    required String ownerId,
    required String aiProfileId,
  }) {
    switch (mode) {
      case OrganismMemoryMode.off:
        return OrganismMemoryMode.off;
      case OrganismMemoryMode.shadow:
        return OrganismMemoryMode.shadow;
      case OrganismMemoryMode.pilot:
        return ownerId == this.ownerId && aiProfileId == this.aiProfileId
            ? OrganismMemoryMode.pilot
            : OrganismMemoryMode.off;
    }
  }

  String get normalized => switch (mode) {
    OrganismMemoryMode.off => 'off',
    OrganismMemoryMode.shadow => 'shadow',
    OrganismMemoryMode.pilot => 'pilot:$ownerId:$aiProfileId',
  };

  static bool _validId(String raw) =>
      RegExp(r'^[A-Za-z0-9_-]{1,64}$').hasMatch(raw);
}
