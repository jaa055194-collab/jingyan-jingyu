import 'package:material_ui/material_ui.dart';

import '../../app/runtime.dart';
import '../../app/shell_view_model.dart';
import '../../data/companion_cache.dart';
import '../../net/ai_config_write_api.dart';
import '../../net/friends_api.dart';
import '../../net/image_generation_api.dart';
import '../../net/life_api.dart';
import '../../net/model_diagnostics_api.dart';
import '../../net/owner_ai_direct_api.dart';
import '../../net/owner_ai_readiness_api.dart';
import '../../net/owner_auto_memory_api.dart';
import '../../net/owner_history_context_api.dart';
import '../../net/owner_recall_authorization_api.dart';
import '../../net/owner_image_vision_api.dart';
import '../../net/owner_memory_notes_api.dart';
import '../../net/owner_model_proactive_api.dart';
import '../../net/owner_reply_preferences_api.dart';
import '../../net/owner_rule_greeting_api.dart';
import '../../net/owner_semantic_memory_api.dart';
import '../../net/owner_social_level_api.dart';
import '../../net/persona_history_api.dart';
import '../../net/persona_v2_api.dart';
import '../../net/reply_policy_api.dart';
import '../../net/skipped_messages_api.dart';
import '../ai_config/ai_config_editor.dart';
import '../ai_config/persona_file_picker.dart';
import '../life/life_screen.dart';
import 'model_access_route.dart';

/// Opens the existing AI configuration editor for [model]'s session.
///
/// Settings' developer area opens it without an [androidAi] to edit the host
/// configuration; the AI page passes one owned AI on Android to get the
/// per-AI identity, social level and readiness sections. Both callers keep the
/// editor's session guards: a lock, logout, account change or connection swap
/// after the tap makes the route read nothing and show its honest expired
/// state. Opens no route and performs no host request when the session is not
/// usable.
void openAiConfigEditor(
  BuildContext context,
  ShellViewModel model, {
  ShellOwnedAi? androidAi,
  Object? renderedInteraction,
}) {
  final shell = model;
  final runtime = shell is ClientRuntime ? shell : null;
  final owner = shell.connectedAccountId;
  final epoch = shell.ownAiSessionContext;
  // Also catch a lock between the tap and the editor's first frame.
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
  if (androidAi != null &&
      (connection == null ||
          !shell.online ||
          shell.busy ||
          !identical(lockEpoch, renderedInteraction) ||
          !shell.ownAiAccounts.any(
            (ai) =>
                ai.accountId == androidAi.accountId &&
                ai.displayName == androidAi.displayName &&
                !ai.disabled,
          ))) {
    return;
  }
  final owned = connection == null
      ? const <String>[]
      : androidAi != null
      ? [androidAi.accountId]
      : [
          for (final ai in shell.ownAiAccounts)
            if (!ai.disabled) ai.accountId,
        ];
  final writer = connection == null
      ? null
      : AiConfigWriteApi(
          connection,
          retryAuthentication: false,
          allowMultilinePersona: androidAi != null,
        );
  final direct = connection == null ? null : OwnerAiDirectApi(connection);
  final catalog = connection == null ? null : ModelDiagnosticsApi(connection);
  final history = connection == null ? null : PersonaHistoryApi(connection);
  final personaV2Api = connection == null ? null : PersonaV2Api(connection);
  final androidDetails =
      androidAi == null || connection == null || direct == null || owner == null
      ? null
      : (
          aiLabel: androidAi.displayName,
          resolveIdentity: (String accountId) => direct.registerOrResolve(
            accountId,
            expectedOwnerAccountId: owner,
            retryAuthentication: false,
          ),
          readiness: OwnerAiReadinessApi(connection),
        );
  AiConfigEditor buildEditor() => AiConfigEditor(
    writer: writer,
    androidDetails: androidDetails,
    imageGeneration: connection == null ? null : ImageGenerationApi(connection),
    friends: connection == null ? null : FriendsApi(connection),
    resolveProfileId: direct == null || owner == null || androidAi != null
        ? null
        : (accountId) => direct
              .registerOrResolve(accountId, expectedOwnerAccountId: owner)
              .then((identity) => identity.profileId),
    readCatalog: catalog == null
        ? null
        : (providerId) =>
              catalog.readModelCatalog(providerId, retryAuthentication: false),
    readProviders: catalog == null
        ? null
        : () => catalog.readProviders(retryAuthentication: false),
    readPersonaHistory: history?.read,
    // v2.1：回不回开关、略过消息、人格卡 v2 读写、她的生活入口（仅追加可选注入）。
    replyPolicy: connection == null ? null : ReplyPolicyApi(connection),
    skippedMessages: connection == null ? null : SkippedMessagesApi(connection),
    personaV2Load: personaV2Api?.loadCard,
    personaV2Save: personaV2Api?.saveV2,
    onOpenLife: connection == null || runtime == null
        ? null
        : (profileId, aiLabel) {
            Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => LifeScreen(
                  api: LifeApi(
                    connection,
                    cache: CompanionCache(runtime.storage),
                  ),
                  aiProfileId: profileId,
                  aiDisplayName: aiLabel,
                  sessionContext: () => runtime.ownAiSessionContext,
                  sessionChanges: runtime,
                ),
              ),
            );
          },
    replyPreferences: connection == null
        ? null
        : OwnerReplyPreferencesApi(connection),
    socialLevel: androidDetails == null || connection == null
        ? null
        : OwnerSocialLevelApi(connection),
    ruleGreeting: connection == null ? null : OwnerRuleGreetingApi(connection),
    memoryNotes: connection == null ? null : OwnerMemoryNotesApi(connection),
    autoMemory: connection == null ? null : OwnerAutoMemoryApi(connection),
    semanticMemory: connection == null
        ? null
        : OwnerSemanticMemoryApi(connection),
    historyContext: connection == null
        ? null
        : OwnerHistoryContextApi(connection),
    recallAuthorization: connection == null
        ? null
        : OwnerRecallAuthorizationApi(connection),
    imageVision: connection == null ? null : OwnerImageVisionApi(connection),
    modelProactive: connection == null
        ? null
        : OwnerModelProactiveApi(connection),
    personaFilePicker: connection == null ? null : NativePersonaFilePicker(),
    onOpenModelAccess: connection == null
        ? null
        : () => openModelAccess(context, model),
    session: connection == null
        ? null
        : (model: shell, isCurrent: sessionCurrent),
    ownedAiAccountIds: owned,
  );

  // Navigator can rebuild the page on ordinary shell updates. Keep the
  // Android editor's inputs (including API identities used as child keys)
  // stable for this route; the editor still listens to the pinned session.
  final androidEditor = androidDetails == null ? null : buildEditor();
  Navigator.of(context).push(
    MaterialPageRoute<void>(builder: (_) => androidEditor ?? buildEditor()),
  );
}
