import 'package:material_ui/material_ui.dart';

import '../../app/runtime.dart';
import '../../app/shell_view_model.dart';
import '../../net/ai_config_write_api.dart';
import '../../net/model_access_api.dart';
import '../../net/usage_attempts_api.dart';
import '../model_center/model_access_screen.dart';

/// Opens the owner-facing model-access page (FR-57/58) for [model]'s session.
///
/// This is the single guarded route used by Settings and by feature pages
/// (diary, companion, voice call, AI hub) that offer a "去配置模型与预算"
/// action. When the session is not usable the route is not pushed: the caller
/// keeps its honest text and a SnackBar explains the precondition. A lock,
/// logout or account switch after the tap invalidates the page's writes via
/// the pinned [ModelAccessScreen.isSessionCurrent] fence. The budget writer
/// opts out of authentication replay so a 401 cannot replay a write after the
/// interaction that authorized it has been invalidated.
void openModelAccess(BuildContext context, ShellViewModel model) {
  final shell = model;
  final runtime = shell is ClientRuntime ? shell : null;
  final connection = shell.authenticated && !shell.locked
      ? runtime?.connection
      : null;
  if (connection == null) {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('连接宿主并解锁后才能管理模型接入。')),
    );
    return;
  }
  final owner = shell.connectedAccountId;
  final epoch = shell.ownAiSessionContext;
  bool isCurrent() =>
      shell.authenticated &&
      !shell.locked &&
      shell.connectedAccountId == owner &&
      shell.ownAiSessionContext == epoch;
  Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => ModelAccessScreen(
        api: ModelAccessApi(connection),
        budgetWriter: AiConfigWriteApi(connection, retryAuthentication: false),
        // Read-only R3/T4 用量与对账 reader; the same pinned fence drops a
        // response that arrives after lock, logout or an account switch.
        usageAttemptsApi: UsageAttemptsClient(connection),
        isSessionCurrent: isCurrent,
      ),
    ),
  );
}
