/// R3/E2 未验证恢复目录的只读宿主模块（FR-64，F22）。
///
/// 当宿主数据目录带有恢复标记但尚未通过最终验证时，[buildHost] 不打开数据库、
/// 不装配任何调度/代理/投递模块，只挂载这一公开只读状态路由，返回
/// `pending_verification` 与原因码（不含任何用户内容或凭据）。
library;

import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../lifecycle/restore_data_dir_guard.dart';

/// 只读恢复状态模块。
class RestoreReadOnlyModule extends HostModule {
  RestoreReadOnlyModule(this.state);

  final RestoreDataDirState state;

  @override
  String get name => 'restore-read-only';

  @override
  void mount(Router router) {
    router.get(Routes.lifecycleRestoreStatus, _status, access: Access.public);
  }

  Future<HostResponse> _status(HostRequest request) async {
    return HostResponse.ok({
      ...state.toJson(),
      'restoreOnly': true,
      'writesEnabled': false,
    });
  }
}
