/// 有机体 O6 宿主模块：`HostServices` 接线 + 启动时幂等回填/切换。
///
/// * 在 `configure` 登记四个服务接口（同类型重复登记会抛错，不悄悄覆盖）：
///   `OrganismInstanceService`、`OrganismStateHeadStore`、
///   `OrganismActionPreferenceStore`、`OrganismStorageUpgradeService`。
/// * `start` 在存储模块（含全部迁移）就绪后做一次幂等有界回填/校验/cutover。
///   失败**不阻断宿主启动**（与 A1/B1/M2 的 UpgradeModule 一致），未通过验证
///   或回滚时写者门保持关闭，读取仍可用。升级游标、状态与事件保存在
///   `storage_upgrade*` 表中，不写入共享管理员 `AuditLog`。
/// * 不挂载任何路由、不启动定时器、不订阅外部事件，零模型/消息/计费调用。
library;

import 'package:jingyu_host_kit/jingyu_host_kit.dart';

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
    this.autoRun = true,
  });

  final OrganismInstanceService instances;
  final OrganismStateHeadStore heads;
  final OrganismActionPreferenceStore preferences;
  final OrganismStorageUpgradeService upgrade;

  /// 启动时是否自动执行回填/校验/cutover（测试可关闭以直接驱动）。
  final bool autoRun;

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
  }

  @override
  Future<void> start() async {
    if (!autoRun) return;
    try {
      await upgrade.runAndCutover();
    } catch (_) {
      // Fail closed without blocking startup: readers keep existing state,
      // writers stay gated until a later run reconciles and verifies.
    }
  }
}
