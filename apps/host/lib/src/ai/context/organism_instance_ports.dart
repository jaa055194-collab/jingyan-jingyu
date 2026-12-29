/// 有机体 O6 的中立端口与偏好语义。
///
/// 放在 `src/ai/context/`（架构门禁 sharedPaths 白名单），因此 `ai/organism/**`
/// 与 `lifecycle/**` 都能复用同一套语义而不产生新的跨模块 import 边：
/// * `ai/organism` 的存储实现靠 [OrganismAuthorizationPort] 读取当前授权代次，
///   不反向 import `social/**`；组合根用 `OwnerAiDirectConsent` 实现该端口。
/// * `lifecycle` 的恢复重放与 `ai/organism` 的偏好存储共用同一份"只收紧"
///   严格度定义，避免两条路径漂移。
library;

import 'package:jingyu_core/organism_capabilities.dart';

import '../../storage/database.dart';

/// 一次授权快照（只含代次与是否当前有效，不含任何正文或凭据）。
///
/// `authEpoch` 适配 `owner_ai_direct_grants.revision`：从未有过授权行时为 0；
/// `activeGrant` 为真时必须已经过 canonical 归属/会话/双方账号/拉黑复核。
typedef OrganismAuthorizationSnapshot = ({
  int authEpoch,
  bool activeGrant,
  String? aiAccountId,
  String? conversationId,
});

/// 授权读取端口：在调用方已开启的事务里取当前授权代次。
abstract interface class OrganismAuthorizationPort {
  Future<OrganismAuthorizationSnapshot> readInTx(
    Tx tx, {
    required String ownerId,
    required String aiProfileId,
  });
}

/// 能力目录版本（O2 `scenarioActions` 未接生产时的首个版本）。
const int organismCapabilityCatalogRev = 1;

/// 偏好严格度：allow(0) < ask(1) < disabled(2)。
int organismPreferenceStrictness(Preference preference) => switch (preference) {
  Preference.allow => 0,
  Preference.ask => 1,
  Preference.disabled => 2,
};

/// 两者中更严格的一个；恢复重放只收紧、绝不放宽。
Preference organismStricterPreference(Preference left, Preference right) =>
    organismPreferenceStrictness(left) >= organismPreferenceStrictness(right)
    ? left
    : right;

/// 线值解析；未知值返回 null（调用方按不支持处理）。
Preference? organismPreferenceFromWire(String? value) => switch (value) {
  'allow' => Preference.allow,
  'ask' => Preference.ask,
  'disabled' => Preference.disabled,
  _ => null,
};

String organismPreferenceWire(Preference preference) => preference.name;

/// 当前 O2 目录中的动作定义；未知动作返回 null（发现不等于获准）。
Capability? organismCapabilityFor(String actionId) {
  for (final capability in scenarioActions) {
    if (capability.id == actionId) return capability;
  }
  return null;
}

/// 新实例的安全默认偏好：未设置过任何行时，回退到目录默认值（O2 四个动作
/// 当前均为 `ask`，即默认需要确认，绝不默认放行）。
Preference? organismDefaultPreferenceFor(String actionId) =>
    organismCapabilityFor(actionId)?.defaultPreference;
