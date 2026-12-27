/// 有机体 O6 组合根：组装四个宿主服务与 `OrganismModule`。
///
/// 跨域读取（`social/owner_ai_direct_consent.dart`）只在组合根适配为中立端口
/// [OrganismAuthorizationPort]，`ai/organism/**` 不反向 import `social/**`，
/// 保持架构 import 门禁 0 new edges。
library;

import 'package:jingyu_core/jingyu_core.dart';

import '../ai/context/organism_instance_ports.dart';
import '../ai/organism/organism_action_preference_store.dart';
import '../ai/organism/organism_instance_service.dart';
import '../ai/organism/organism_module.dart';
import '../ai/organism/organism_state_head_store.dart';
import '../ai/organism/organism_storage_upgrade.dart';
import '../social/owner_ai_direct_consent.dart';
import '../storage/database.dart';

typedef OrganismInputs = ({
  Database database,
  Clock clock,
  bool autoRun,
  int batchSize,
});

typedef OrganismComposition = ({
  OrganismInstanceService instances,
  OrganismStateHeadStore heads,
  OrganismActionPreferenceStore preferences,
  OrganismStorageUpgradeService upgrade,
  OrganismModule module,
});

/// 直连授权端口适配：代次取 `owner_ai_direct_grants.revision`。
///
/// 有效授权必须经过 `OwnerAiDirectConsent.resolveForAiInTx`（canonical 会话、
/// enabled=1、双方账号未禁用、operator 仍在、未拉黑）；已撤权时仍返回最近一次
/// 的 `revision` 作为当前代次（供比对旧行是否过期），但 `activeGrant=false`。
final class HostOrganismAuthorization implements OrganismAuthorizationPort {
  const HostOrganismAuthorization();

  @override
  Future<OrganismAuthorizationSnapshot> readInTx(
    Tx tx, {
    required String ownerId,
    required String aiProfileId,
  }) async {
    final grant = await OwnerAiDirectConsent.resolveForAiInTx(
      tx,
      ownerAccountId: ownerId,
      aiProfileId: aiProfileId,
    );
    if (grant != null) {
      return (
        authEpoch: grant.revision,
        activeGrant: true,
        aiAccountId: grant.aiAccountId,
        conversationId: grant.conversationId,
      );
    }
    final installed = await tx.query(
      "SELECT 1 FROM sqlite_master WHERE type='table' AND name='owner_ai_direct_grants'",
    );
    if (installed.isEmpty) {
      return (
        authEpoch: 0,
        activeGrant: false,
        aiAccountId: null,
        conversationId: null,
      );
    }
    final rows = await tx.query(
      'SELECT revision, ai_account_id FROM owner_ai_direct_grants '
      'WHERE owner_account_id=? AND ai_profile_id=? '
      'ORDER BY revision DESC LIMIT 1',
      [ownerId, aiProfileId],
    );
    if (rows.isEmpty) {
      return (
        authEpoch: 0,
        activeGrant: false,
        aiAccountId: null,
        conversationId: null,
      );
    }
    return (
      authEpoch: (rows.single['revision'] as int? ?? 0),
      activeGrant: false,
      aiAccountId: rows.single['ai_account_id'] as String?,
      conversationId: null,
    );
  }
}

/// 组装 O6 的四个宿主服务与模块（纯构造，不做 IO）。
OrganismComposition composeOrganism(OrganismInputs inputs) {
  const authorization = HostOrganismAuthorization();
  final instances = SqliteOrganismInstanceService(
    database: inputs.database,
    clock: inputs.clock,
    authorization: authorization,
  );
  final heads = SqliteOrganismStateHeadStore(
    database: inputs.database,
    clock: inputs.clock,
    authorization: authorization,
  );
  final preferences = SqliteOrganismActionPreferenceStore(
    database: inputs.database,
    clock: inputs.clock,
    authorization: authorization,
  );
  final upgrade = SqliteOrganismStorageUpgradeService(
    database: inputs.database,
    clock: inputs.clock,
    authorization: authorization,
    batchSize: inputs.batchSize,
  );
  return (
    instances: instances,
    heads: heads,
    preferences: preferences,
    upgrade: upgrade,
    module: OrganismModule(
      instances: instances,
      heads: heads,
      preferences: preferences,
      upgrade: upgrade,
      clock: inputs.clock,
      autoRun: inputs.autoRun,
    ),
  );
}
