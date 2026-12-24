/// PR-1 开关：`JINGYU_ORGANISM_COMMITMENT_PROJECTION`。
///
/// 三态（共同稿 v2 §11 GPT 裁决 4）：
///
/// * `off`（缺省 / 缺失 / 非法 / 实例不匹配）：不采集事件、不推理投影、不
///   投递；关闭时废弃试点遗留的待发正文；撤权 / 取消 / 删除效果继续生效。
/// * `shadow`（旁路计算）：照常记录事件并计算投影，但**不**驱动生成、投递或
///   配额；追问仍走旧 `life_followups` 路径。
/// * `pilot:<ownerId>:<aiProfileId>`（试点生效）：只有完全匹配该
///   owner + AI 档案的实例用投影候选驱动生成与投递；其它实例一律按 `off`。
///
/// 语法：`off` | `shadow` | `pilot:<ownerId>:<aiProfileId>`。其余任何值
/// （含大小写不符、缺字段、多余字段、空白）一律解析为 `off`；绝不做"清洗后
/// 继续用"的容错。环境变量控制整进程，单实例试点还须匹配明确的两个 id。
library;

/// 一个 `(owner, aiProfile)` 实例上的有效模式。
enum OrganismCommitmentMode { off, shadow, pilot }

/// 解析后的开关。不可变值对象。
final class OrganismCommitmentSwitch {
  const OrganismCommitmentSwitch._(this.mode, this.ownerId, this.aiProfileId);

  /// 关闭（缺省）。
  static const OrganismCommitmentSwitch off = OrganismCommitmentSwitch._(
    OrganismCommitmentMode.off,
    null,
    null,
  );

  /// 旁路只计算。
  static const OrganismCommitmentSwitch shadow = OrganismCommitmentSwitch._(
    OrganismCommitmentMode.shadow,
    null,
    null,
  );

  /// 单实例试点；[ownerId] 与 [aiProfileId] 必须是合法标识。
  factory OrganismCommitmentSwitch.pilot({
    required String ownerId,
    required String aiProfileId,
  }) {
    if (!_validId(ownerId) || !_validId(aiProfileId)) {
      throw ArgumentError('Invalid pilot instance ids');
    }
    return OrganismCommitmentSwitch._(
      OrganismCommitmentMode.pilot,
      ownerId,
      aiProfileId,
    );
  }

  /// 解析环境变量原值。缺失 / 非法 / 实例不匹配一律 `off`。
  ///
  /// 严格匹配，不做空白清洗或大小写归一：`" shadow "`、`"Shadow"` 都是非法值。
  static OrganismCommitmentSwitch parse(String? raw) {
    if (raw == null) return off;
    if (raw == 'off' || raw.isEmpty) return off;
    if (raw == 'shadow') return shadow;
    if (raw.startsWith('pilot:')) {
      final parts = raw.split(':');
      if (parts.length != 3) return off;
      final owner = parts[1];
      final ai = parts[2];
      if (!_validId(owner) || !_validId(ai)) return off;
      return OrganismCommitmentSwitch._(
        OrganismCommitmentMode.pilot,
        owner,
        ai,
      );
    }
    return off;
  }

  final OrganismCommitmentMode mode;
  final String? ownerId;
  final String? aiProfileId;

  /// 该实例上是否采集事件 / 计算投影（shadow 全部实例；pilot 仅匹配实例）。
  bool collectsFor({required String ownerId, required String aiProfileId}) =>
      effectiveFor(ownerId: ownerId, aiProfileId: aiProfileId) !=
      OrganismCommitmentMode.off;

  /// 该实例上的有效模式：pilot 只对匹配的 owner+ai 生效，其余按 off。
  OrganismCommitmentMode effectiveFor({
    required String ownerId,
    required String aiProfileId,
  }) {
    switch (mode) {
      case OrganismCommitmentMode.off:
        return OrganismCommitmentMode.off;
      case OrganismCommitmentMode.shadow:
        return OrganismCommitmentMode.shadow;
      case OrganismCommitmentMode.pilot:
        return ownerId == this.ownerId && aiProfileId == this.aiProfileId
            ? OrganismCommitmentMode.pilot
            : OrganismCommitmentMode.off;
    }
  }

  /// 规范化回写形式（诊断 / 测试用）：非法即 `off`。
  String get normalized => switch (mode) {
    OrganismCommitmentMode.off => 'off',
    OrganismCommitmentMode.shadow => 'shadow',
    OrganismCommitmentMode.pilot => 'pilot:$ownerId:$aiProfileId',
  };

  static bool _validId(String raw) =>
      RegExp(r'^[A-Za-z0-9_-]{1,64}$').hasMatch(raw);
}
