import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, TargetPlatform;
import 'package:material_ui/material_ui.dart';

import '../../app/runtime.dart';
import '../../app/shell_view_model.dart';
import '../../data/companion_cache.dart';
import '../../net/companion_api.dart';
import '../../net/own_ai_api.dart';
import '../../ui/jy_session_dismiss.dart';
import '../companion/companion_home_screen.dart';
import 'ai_config_route.dart';
import 'model_access_route.dart';

/// Opens the phase-two memory & companionship surface (FR-51/52/53/56).
///
/// The home screen owns its honest unbound state, so the entry stays visible
/// without a live connection. On Android the API receives the same encrypted
/// client persistence used for the account snapshot, giving a read-only local
/// cache while the host is unreachable.
void openCompanionHome(
  BuildContext context,
  ShellViewModel model, {
  String? aiAccountId,
}) {
  final shell = model;
  final runtime = shell is ClientRuntime ? shell : null;
  final connection = runtime?.connection;
  final sessionBound = shell.authenticated && !shell.locked;
  // A retained connection object can outlive connectivity. Offline runtime
  // must read its encrypted own-AI snapshot, never issue a network refresh.
  final canReadNetwork =
      sessionBound && connection != null && (runtime?.online ?? true);
  final cache = runtime == null ? null : CompanionCache(runtime.storage);
  final companionApi = canReadNetwork
      ? CompanionApi(connection, cache: cache)
      : null;
  final ownAiApi = canReadNetwork ? OwnAiApi(connection) : null;
  final cachedOwnAi = <OwnedAiAccount>[
    if (runtime != null)
      for (final ai in runtime.ownAiAccounts)
        if (!ai.disabled)
          OwnedAiAccount(
            accountId: ai.accountId,
            displayName: ai.displayName,
            disabled: ai.disabled,
          ),
  ];
  Future<List<OwnedAiAccount>> loadDirectory() async {
    // The runtime-restored directory is the offline authority. A network
    // refresh is attempted only online and only replaces a successful read;
    // offline or failed reads keep the encrypted snapshot, including an
    // honest empty list instead of a failed state.
    if (runtime != null) {
      if (runtime.online && ownAiApi != null) {
        try {
          return await ownAiApi.list();
        } catch (_) {
          return cachedOwnAi;
        }
      }
      return cachedOwnAi;
    }
    if (ownAiApi != null) {
      try {
        return await ownAiApi.list();
      } catch (_) {
        if (cachedOwnAi.isNotEmpty) return cachedOwnAi;
        rethrow;
      }
    }
    return cachedOwnAi;
  }

  // From a conversation, only open the requested, still authorized partner.
  // The general entry keeps the full selector.
  Future<List<OwnedAiAccount>> loadOwnedAi() async {
    final rows = await loadDirectory();
    if (aiAccountId == null) return rows;
    return rows
        .where((ai) => ai.accountId == aiAccountId && !ai.disabled)
        .toList();
  }

  final stickyContext = shell.ownAiSessionContext;
  final stickyOwner = shell.connectedAccountId;
  bool stickySessionActive(String aiAccountId) =>
      runtime?.stickySessionActive(
        aiAccountId,
        expectedContext: stickyContext,
        expectedAccount: stickyOwner,
      ) ??
      false;

  bool sessionActive() {
    if (!sessionBound) return false;
    final activeRuntime = shell;
    return activeRuntime.authenticated &&
        !activeRuntime.locked &&
        activeRuntime.connectedAccountId == stickyOwner &&
        activeRuntime.ownAiSessionContext == stickyContext;
  }

  final sessionChanges = sessionBound ? shell : null;
  Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => JySessionDismiss(
        active: sessionActive,
        changes: sessionChanges,
        child: CompanionHomeScreen(
          api: companionApi,
          loadOwnedAi: runtime != null || ownAiApi != null ? loadOwnedAi : null,
          stickyRepositoryFor: runtime?.stickyRepositoryFor,
          stickyActionsFor: runtime?.stickyApiFor,
          stickySessionActive: runtime == null ? null : stickySessionActive,
          sessionContext: sessionChanges == null
              ? null
              : () => shell.ownAiSessionContext,
          sessionChanges: sessionChanges,
          // Feature pages have no ShellViewModel; inject the guarded route
          // so diary/budget dead-ends can reach 模型接入. Null when the
          // session is unusable: the pages keep their honest text only.
          onOpenModelAccess: sessionBound
              ? () => openModelAccess(context, model)
              : null,
          // The memory library's unauthorized state must not be a dead end:
          // it opens this AI's configuration, where 「自动记忆」 lives.
          onOpenAiSettings: sessionBound
              ? (aiAccountId) {
                  final owned = runtime?.ownAiAccounts
                      .where(
                        (row) => row.accountId == aiAccountId && !row.disabled,
                      )
                      .firstOrNull;
                  openAiConfigEditor(
                    context,
                    model,
                    androidAi: defaultTargetPlatform == TargetPlatform.android
                        ? owned
                        : null,
                    renderedInteraction: shell.ownAiDirectContext,
                  );
                }
              : null,
        ),
      ),
    ),
  );
}
