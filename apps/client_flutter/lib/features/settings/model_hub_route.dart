import 'package:material_ui/material_ui.dart';

import '../../app/runtime.dart';
import '../../app/shell_view_model.dart';
import '../../net/ai_config_write_api.dart';
import '../../net/model_diagnostics_api.dart';
import '../../net/owner_ai_direct_api.dart';
import '../../net/owner_ai_readiness_api.dart';
import '../model_hub/model_hub_screen.dart';

/// Opens FR-57's independent model-access page for the current owner session.
///
/// The page remains reachable offline so it can report an honest unavailable
/// state. A lock, logout, owner switch or connection swap after this tap
/// invalidates every in-flight read/write before another host call is accepted.
void openModelHub(BuildContext context, ShellViewModel model) {
  final shell = model;
  final runtime = shell is ClientRuntime ? shell : null;
  final owner = shell.connectedAccountId;
  final epoch = shell.ownAiSessionContext;
  final lockEpoch = shell.ownAiDirectContext;
  final connection =
      shell.authenticated &&
          !shell.locked &&
          owner != null &&
          epoch != null &&
          lockEpoch != null
      ? runtime?.connection
      : null;
  bool sessionCurrent() =>
      shell.authenticated &&
      !shell.locked &&
      shell.connectedAccountId == owner &&
      shell.ownAiSessionContext == epoch &&
      identical(shell.ownAiDirectContext, lockEpoch) &&
      identical(runtime?.connection, connection);

  final owned = connection == null
      ? const <String>[]
      : [
          for (final ai in shell.ownAiAccounts)
            if (!ai.disabled) ai.accountId,
        ];
  final direct = connection == null ? null : OwnerAiDirectApi(connection);
  final readiness = connection == null ? null : OwnerAiReadinessApi(connection);
  final diagnostics = connection == null
      ? null
      : ModelDiagnosticsApi(connection);

  Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => ModelHubScreen(
        writer: connection == null
            ? null
            : AiConfigWriteApi(connection, retryAuthentication: false),
        resolveIdentity: direct == null || owner == null
            ? null
            : (accountId) => direct.registerOrResolve(
                accountId,
                expectedOwnerAccountId: owner,
                retryAuthentication: false,
              ),
        readBindings: readiness == null
            ? null
            : (identity) =>
                  readiness.readBindings(identity, retryAuthentication: false),
        readProviders: diagnostics == null
            ? null
            : () => diagnostics.readProviders(retryAuthentication: false),
        session: connection == null
            ? null
            : (model: shell, isCurrent: sessionCurrent),
        ownedAiAccountIds: owned,
      ),
    ),
  );
}
