/// 有机体 O6 宿主模块：`HostServices` 接线 + 启动时幂等回填/切换。
///
/// * 在 `configure` 登记四个服务接口（同类型重复登记会抛错，不悄悄覆盖）：
///   `OrganismInstanceService`、`OrganismStateHeadStore`、
///   `OrganismActionPreferenceStore`、`OrganismStorageUpgradeService`。
/// * `start` 在存储模块（含全部迁移）就绪后做一次幂等有界回填/校验/cutover。
///   失败**不阻断宿主启动**（与 A1/B1/M2 的 UpgradeModule 一致），未通过验证
///   或回滚时写者门保持关闭，读取仍可用。只有本次启动真的推进了升级状态时，
///   才写一条无正文审计，因此重复启动不会产生重复审计或额外状态。
/// * 不挂载任何路由、不启动定时器、不订阅外部事件，零模型/消息/计费调用。
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';

import '../../audit/audit_log.dart';
import 'organism_action_preference_store.dart';
import 'organism_instance_service.dart';
import 'organism_state_head_store.dart';
import 'organism_storage_upgrade.dart';

final class OrganismModule extends HostModule {
  OrganismModule({
    required this.instances,
    required this.heads,
    required this.preferences,
    required this.upgrade,
    required this.clock,
    this.autoRun = true,
  });

  final OrganismInstanceService instances;
  final OrganismStateHeadStore heads;
  final OrganismActionPreferenceStore preferences;
  final OrganismStorageUpgradeService upgrade;
  final Clock clock;

  /// 启动时是否自动执行回填/校验/cutover（测试可关闭以直接驱动）。
  final bool autoRun;

  AuditLog? _audit;

  @override
  String get name => 'organism';

  @override
  List<String> get dependsOn => const ['storage'];

  @override
  Future<void> configure(HostServices services) async {
    services
      ..provide<OrganismInstanceService>(instances, owner: name)
      ..provide<OrganismStateHeadStore>(heads, owner: name)
      ..provide<OrganismActionPreferenceStore>(preferences, owner: name)
      ..provide<OrganismStorageUpgradeService>(upgrade, owner: name);
    _audit = services.maybeGet<AuditLog>();
  }

  @override
  Future<void> start() async {
    if (!autoRun) return;
    try {
      final before = await upgrade.state();
      final report = await upgrade.runAndCutover();
      final after = report.state;
      final changed =
          before == null ||
          after == null ||
          before.status != after.status ||
          before.cursor != after.cursor ||
          before.processed != after.processed ||
          before.verificationDigest != after.verificationDigest;
      if (changed) {
        await _audit?.record(
          AuditEntry(
            at: clock.now().toUtc(),
            actorId: 'host',
            action: 'organism.state_upgrade',
            targetKind: 'storage_upgrade',
            targetId: OrganismStorageUpgradeService.upgradeName,
            meta: <String, Object?>{
              'status': after?.status.name,
              'processed': after?.processed,
              'cutover': report.cutover,
            },
          ),
        );
      }
    } catch (_) {
      // Fail closed without blocking startup: readers keep existing state,
      // writers stay gated until a later run reconciles and verifies.
    }
  }
}
