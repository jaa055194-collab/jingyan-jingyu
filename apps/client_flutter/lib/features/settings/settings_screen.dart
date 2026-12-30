import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../../app/runtime.dart';
import '../../app/shell_view_model.dart';
import '../../net/attachment_api.dart';
import '../../net/creative_api.dart';
import '../../net/device_sessions_api.dart';
import '../../net/goals_api.dart';
import '../../net/lifecycle_api.dart';
import '../../net/meme_api.dart';
import '../../net/own_ai_api.dart';
import '../../net/owner_ai_direct_api.dart';
import '../../net/owner_rule_greeting_api.dart';
import '../../net/time_capsules_api.dart';
import '../../platform/native_platform.dart';
import '../../ui/ui.dart';
import '../app_update/app_update_controller.dart';
import '../app_update/app_update_gateway.dart';
import '../app_update/app_update_screen.dart';
import '../capsules/time_capsules_screen.dart';
import '../brain/meme_library_screen.dart';
import '../creative/creative_screen.dart';
import '../goals/goals_screen.dart';
import '../lifecycle/backup_files.dart';
import '../lifecycle/backup_quota_screen.dart';
import '../plugins/plugin_center_screen.dart';
import '../plugins/plugin_controller.dart';
import '../plugins/plugin_slot_view.dart';
import '../agent/agent_api_client.dart';
import '../agent/agent_switch_center_screen.dart';
import '../attachments/attachments_list_screen.dart';
import '../attachments/my_attachments_screen.dart';
import '../official_agent/official_web_entry.dart';
import '../profile/profile_avatar.dart';
import '../world/street3d_quality.dart';
import '../voice/voice_workbench_launcher.dart';
import 'companion_route.dart';
import 'connection_security_notice.dart';
import 'developer_settings_screen.dart';
import 'device_sessions_screen.dart';
import 'model_access_route.dart';
import 'runtime_diagnostics_screen.dart';
import 'owner_rule_greeting_settings_panel.dart';

enum SettingsSection {
  appearance('外观'),
  notifications('通知与提醒'),
  privacy('隐私与设备');

  const SettingsSection(this.title);
  final String title;
}

class SettingsScreen extends StatelessWidget {
  const SettingsScreen({
    super.key,
    required this.model,
    required this.onBack,
    this.section,
    this.onOpenOwnAiChat,
    this.checkingOwnAiAccount,
    this.onOpenProfile,
    this.plugins,
    this.officialAgent,
    this.street3dQuality,
    this.onStreet3DQualityChanged,
  });
  final ShellViewModel model;
  final VoidCallback onBack;
  final SettingsSection? section;

  /// Shortcuts from My share the actual settings controls and persistence.
  static Future<void> openAppearance(
    BuildContext context,
    ShellViewModel model,
  ) => _openSection(context, model, SettingsSection.appearance);

  static Future<void> openNotifications(
    BuildContext context,
    ShellViewModel model,
  ) => _openSection(context, model, SettingsSection.notifications);

  static Future<void> openPrivacy(BuildContext context, ShellViewModel model) =>
      _openSection(context, model, SettingsSection.privacy);

  static Future<void> _openSection(
    BuildContext context,
    ShellViewModel model,
    SettingsSection section,
  ) async {
    if (model.locked) return;
    final owner = model.connectedAccountId;
    final session = model.ownAiSessionContext;
    final authenticated = model.authenticated;
    bool active() =>
        !model.locked &&
        model.authenticated == authenticated &&
        model.connectedAccountId == owner &&
        model.ownAiSessionContext == session;
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (routeContext) => JySessionDismiss(
          changes: model,
          active: active,
          child: ListenableBuilder(
            listenable: model,
            builder: (_, _) => active()
                ? SettingsScreen(
                    model: model,
                    section: section,
                    onBack: () => Navigator.of(routeContext).pop(),
                  )
                : const SizedBox.shrink(),
          ),
        ),
      ),
    );
  }

  /// R3/W6 explicit 3D street quality tier. When omitted the screen reads the
  /// runtime preference; tests pass it together with [onStreet3DQualityChanged].
  final Street3DQuality? street3dQuality;

  /// Persists a picked tier. Null keeps the selector read-only (no runtime).
  final Future<void> Function(Street3DQuality)? onStreet3DQualityChanged;

  /// Opens the account's profile page. The shell wires this when the profile
  /// surface is available; a null callback keeps the card inert.
  final VoidCallback? onOpenProfile;

  /// Retained for existing callers; own-AI management (and its chat shortcut)
  /// moved to the AI page, so Settings no longer reads this.
  final Future<void> Function(BuildContext, String)? onOpenOwnAiChat;

  /// Retained for existing callers; own-AI management moved to the AI page.
  final String? checkingOwnAiAccount;

  /// 插件中心控制器；为空时入口仍显示，插件中心显示诚实不可用状态。
  final PluginController? plugins;

  /// 本机 Agent（官方 DSH 界面）入口宿主；为空时（非真实运行时/旧调用方）
  /// 只显示诚实的不可用开关。
  final OfficialAgentController? officialAgent;

  /// Builds the existing lifecycle screen for the current account session.
  static BackupQuotaScreen lifecycleScreenFor(ShellViewModel model) {
    final connection = model is ClientRuntime ? model.connection : null;
    return BackupQuotaScreen(
      api: connection == null ? null : LifecycleApi(connection),
      backupFiles: connection == null
          ? null
          : NativeBackupFileStore(NativePlatform()),
      canWritePlaintext: model.authenticated && !model.locked,
    );
  }

  void _openGreetingStop(BuildContext context) {
    final shell = model;
    final runtime = shell is ClientRuntime ? shell : null;
    final connection = runtime?.connection;
    final owner = shell.connectedAccountId;
    final session = shell.ownAiSessionContext;
    final lock = shell.ownAiDirectContext;
    if (connection == null ||
        owner == null ||
        session == null ||
        lock == null) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('解锁并连接宿主后才能管理账户级停止。')));
      return;
    }
    bool isCurrent() =>
        shell.authenticated &&
        !shell.locked &&
        shell.connectedAccountId == owner &&
        shell.ownAiSessionContext == session &&
        identical(shell.ownAiDirectContext, lock) &&
        identical(runtime?.connection, connection);
    if (!isCurrent()) return;
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => OwnerRuleGreetingStopScreen(
          api: OwnerRuleGreetingApi(connection),
          session: shell,
          isCurrent: isCurrent,
        ),
      ),
    );
  }

  /// Opens the CR-06 shared-goal surface. The screen owns its honest unbound
  /// state, so the entry stays visible even without a live connection.
  void _openGoals(BuildContext context) {
    final shell = model;
    final runtime = shell is ClientRuntime ? shell : null;
    final connection = runtime?.connection;
    final owner = shell.connectedAccountId;
    final sessionBound = shell.authenticated && !shell.locked;
    final canRead = sessionBound && connection != null && owner != null;
    final goalsApi = canRead ? GoalsApi(connection) : null;
    final ownAiApi = canRead ? OwnAiApi(connection) : null;
    final sessionChanges = sessionBound ? runtime : null;
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => GoalsScreen(
          ownAccountId: owner,
          sessionContext: sessionChanges == null
              ? null
              : () => runtime!.ownAiSessionContext,
          sessionChanges: sessionChanges,
          loadGoals: goalsApi?.list,
          loadSubjects: ownAiApi == null
              ? null
              : () async => [
                  for (final ai in await ownAiApi.list())
                    if (!ai.disabled)
                      GoalSubject(
                        accountId: ai.accountId,
                        displayName: ai.displayName,
                      ),
                ],
          createGoal: goalsApi?.create,
          setArchived: goalsApi == null
              ? null
              : (goalId, archived) =>
                    goalsApi.setArchived(goalId, archived: archived),
          checkIn: goalsApi?.checkIn,
          undoCheck: goalsApi?.undoCheck,
        ),
      ),
    );
  }

  /// Opens the FR-47 three-layer meme library. The screen owns its honest
  /// unbound state; AI profiles are resolved only for the selected owner.
  void _openMemeLibrary(BuildContext context) {
    final shell = model;
    final runtime = shell is ClientRuntime ? shell : null;
    final connection = runtime?.connection;
    final owner = shell.connectedAccountId;
    final sessionBound = shell.authenticated && !shell.locked;
    final canRead = sessionBound && connection != null && owner != null;
    final api = canRead ? MemeLibraryApi(connection) : null;
    final ownAi = canRead ? OwnAiApi(connection) : null;
    final direct = canRead ? OwnerAiDirectApi(connection) : null;
    Future<List<MemeAiProfile>> loadProfiles() async {
      final localOwnAi = ownAi;
      final localDirect = direct;
      if (localOwnAi == null || localDirect == null || owner == null) {
        return const <MemeAiProfile>[];
      }
      return <MemeAiProfile>[
        for (final ai in await localOwnAi.list())
          if (!ai.disabled)
            MemeAiProfile(
              id: (await localDirect.registerOrResolve(
                ai.accountId,
                expectedOwnerAccountId: owner,
                retryAuthentication: false,
              )).profileId,
              displayName: ai.displayName,
            ),
      ];
    }

    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => MemeLibraryScreen(
          loadProfiles: api == null ? null : loadProfiles,
          loadMemes: api?.listMemes,
          createMeme: api?.createMeme,
          updateMeme: api?.updateMeme,
          deleteMeme: api?.deleteMeme,
          loadProposals: api?.listProposals,
          decideProposal: api?.decideProposal,
          sessionContext: runtime == null
              ? null
              : () => runtime.ownAiSessionContext,
          sessionChanges: sessionBound ? runtime : null,
        ),
      ),
    );
  }

  void _openCompanion(BuildContext context) =>
      openCompanionHome(context, model);

  Future<void> editLock(BuildContext context, bool enable) async {
    final controller = TextEditingController();
    String? validation;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setState) => AlertDialog(
          title: Text(enable ? '设置应用锁 PIN' : '关闭应用锁'),
          content: TextField(
            key: const Key('new-pin'),
            controller: controller,
            obscureText: true,
            keyboardType: TextInputType.number,
            decoration: InputDecoration(
              labelText: enable ? '新 PIN（4–12 位数字）' : '当前 PIN',
              errorText: validation,
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () async {
                if (!RegExp(r'^\d{4,12}$').hasMatch(controller.text)) {
                  setState(() => validation = '请输入 4–12 位数字 PIN');
                  return;
                }
                model.clearError();
                await model.setAppLock(enable, controller.text);
                if (dialogContext.mounted && model.error == null) {
                  Navigator.pop(dialogContext);
                } else if (dialogContext.mounted) {
                  setState(() => validation = model.error);
                }
              },
              child: const Text('保存'),
            ),
          ],
        ),
      ),
    );
    // Dialog exit animation may still reference the controller; disposal follows
    // its route removal rather than the button's synchronous callback.
  }

  /// Opens the creative surface (CR-03/CR-07) from Settings.
  ///
  /// The main "动态" tab now belongs to the FR-26/27 moments feed; reports stay
  /// reachable here without becoming a second implementation. Loaders reuse the
  /// same runtime connection, and CreativeScreen keeps its own session-clearing
  /// semantics: a lock/logout/account change discards loaded reports.
  void _openCreativeReports(BuildContext context) {
    final runtime = model is ClientRuntime ? model as ClientRuntime : null;
    final connection =
        runtime != null && runtime.authenticated && !runtime.locked
        ? runtime.connection
        : null;
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) {
          const title = '关系周报与电台';
          if (runtime == null || connection == null) {
            return Scaffold(
              appBar: AppBar(title: const Text(title)),
              body: const CreativeScreen(),
            );
          }
          final activeRuntime = runtime;
          final api = CreativeApi(connection);
          final platform = NativePlatform();
          return Scaffold(
            appBar: AppBar(title: const Text(title)),
            body: CreativeScreen(
              loadReports: api.listReports,
              loadRadio: api.listRadio,
              loadAuthorizationTargets: api.listAuthorizations,
              readAuthorization: api.readAuthorization,
              saveAuthorization: api.setAuthorization,
              // CR-03 / REQ-118: save the rendered share card as a real PNG
              // through the same explicit destination picker as backups. This
              // is a local file save, not a moments/OS share intent.
              saveShareImage: (bytes) => platform.saveImageFile(
                suggestedName: '鲸言鲸语-分享图.png',
                bytes: bytes,
              ),
              sessionChanges: activeRuntime,
              sessionContext: () {
                final epoch = activeRuntime.ownAiSessionContext;
                if (!activeRuntime.authenticated ||
                    activeRuntime.locked ||
                    epoch == null ||
                    !identical(activeRuntime.connection, connection)) {
                  return null;
                }
                return (activeRuntime.connectedAccountId, epoch, connection);
              },
            ),
          );
        },
      ),
    );
  }

  Future<void> _confirmLogout(BuildContext context) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('退出登录？'),
        content: const Text(
          '会退出当前账号并回到连接页。退出后可重新填写宿主地址或换账号登录；本机已缓存内容按现有清理规则处理。',
        ),
        actions: [
          TextButton(
            key: const Key('settings-logout-cancel'),
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('settings-logout-confirm'),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('退出登录'),
          ),
        ],
      ),
    );
    if (confirmed == true &&
        model.authenticated &&
        !model.locked &&
        !model.busy) {
      await model.logout();
    }
  }

  Widget _accountCard(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final account = model.connectedAccountId;
    final onOpenProfile = this.onOpenProfile;
    final localName = model.profileDisplayName.trim();
    return Padding(
      padding: const EdgeInsets.only(bottom: JySpace.sm),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          key: const Key('settings-account-card'),
          onTap: onOpenProfile,
          borderRadius: BorderRadius.circular(JyRadius.md),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: JySpace.sm,
              vertical: JySpace.md,
            ),
            child: Row(
              children: [
                ProfileAvatar(
                  styleId: model.profileAvatarStyle,
                  label: localName.isEmpty ? (account ?? '?') : localName,
                ),
                const SizedBox(width: JySpace.md),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        localName.isEmpty ? (account ?? '未登录') : localName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: text.titleMedium?.copyWith(color: palette.text1),
                      ),
                      Text(
                        model.online ? '已连接宿主' : '未连接到宿主',
                        style: text.bodySmall?.copyWith(color: palette.text3),
                      ),
                    ],
                  ),
                ),
                if (onOpenProfile != null)
                  ExcludeSemantics(
                    child: Icon(Icons.chevron_right, color: palette.text3),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _restoreAppearanceDefaults() async {
    // 外观默认：杏仁茶、跟随系统、100% 字号、正常动效。每一项都立即
    // 生效并保存，旧用户的其他本机数据不受影响。
    await Future.wait<void>([
      model.setPalettePreset(JyPalettePreset.almondTea),
      model.setThemeMode(ThemeMode.system),
      model.setFontScale(1),
      model.setReduceMotion(false),
    ]);
  }

  /// 应用内更新只在已连接、已解锁的 Android 客户端上可用；
  /// 其余情况更新页如实说明不可用，不伪造检查结果。
  AppUpdatePort? _appUpdatePort() {
    final runtime = model;
    if (runtime is! ClientRuntime ||
        !runtime.authenticated ||
        runtime.locked ||
        !Platform.isAndroid) {
      return null;
    }
    final connection = runtime.connection;
    if (connection == null) return null;
    return AppUpdateController(
      gateway: HostAppUpdateGateway(
        connection: connection,
        platform: NativePlatform(),
      ),
    );
  }

  Future<void> _choosePalette(
    BuildContext context,
    JyPalettePreset preset,
  ) async {
    final bool dark = Theme.of(context).brightness == Brightness.dark;
    // Apply changes within the same event. A later tap must not be overwritten
    // by a second update after an earlier disk write has finished.
    await Future.wait<void>([
      model.setPalettePreset(preset),
      if (preset == JyPalettePreset.deepSea)
        model.setThemeMode(ThemeMode.dark)
      else if (preset != JyPalettePreset.custom &&
          (model.themeMode == ThemeMode.dark || dark))
        model.setThemeMode(ThemeMode.light),
    ]);
  }

  Future<void> _chooseMode(ThemeMode mode) async {
    await Future.wait<void>([
      model.setThemeMode(mode),
      if (mode != ThemeMode.dark &&
          model.palettePreset == JyPalettePreset.deepSea)
        model.setPalettePreset(JyPalettePreset.almondTea),
    ]);
  }

  Widget _appearance(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final selected = JyPalette.effectivePreset(
      Theme.of(context).brightness,
      model.palettePreset,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        _AppearancePreview(model: model),
        const SizedBox(height: JySpace.md),
        Wrap(
          spacing: JySpace.sm,
          runSpacing: JySpace.sm,
          children: [
            for (final JyPalettePreset preset in JyPalettePreset.values)
              ChoiceChip(
                key: Key('appearance-palette-${preset.wire}'),
                avatar: CircleAvatar(
                  radius: 8,
                  backgroundColor: JyPalette.forPreset(
                    preset,
                    customAccent: model.customAccent,
                  ).signal,
                ),
                label: Text(preset.label),
                selected: selected == preset,
                onSelected: model.busy
                    ? null
                    : (_) => _choosePalette(context, preset),
              ),
          ],
        ),
        if (model.palettePreset == JyPalettePreset.custom) ...[
          const SizedBox(height: JySpace.sm),
          _CustomAccentPicker(model: model),
        ],
        const SizedBox(height: JySpace.xl),
        Text('亮暗模式', style: text.titleSmall),
        const SizedBox(height: JySpace.sm),
        Wrap(
          spacing: JySpace.sm,
          runSpacing: JySpace.sm,
          children: [
            for (final item in const {
              ThemeMode.system: '跟随系统',
              ThemeMode.light: '浅色',
              ThemeMode.dark: '深色',
            }.entries)
              ChoiceChip(
                label: Text(item.value),
                selected: model.themeMode == item.key,
                onSelected: model.busy ? null : (_) => _chooseMode(item.key),
              ),
          ],
        ),
        const SizedBox(height: JySpace.xl),
        _FontScaleControl(model: model),
        Text(
          '外观、字号与动效设置立即生效并保存到本机。',
          style: text.bodySmall?.copyWith(color: palette.text3),
        ),
        const SizedBox(height: JySpace.sm),
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: TextButton(
            key: const Key('appearance-restore-defaults'),
            onPressed: model.busy ? null : _restoreAppearanceDefaults,
            child: const Text('恢复默认外观'),
          ),
        ),
        SwitchListTile(
          key: const Key('reduce-motion'),
          contentPadding: EdgeInsets.zero,
          title: const Text('减少动效'),
          subtitle: const Text('关闭位移、缩放与弹簧动画，只保留短淡入淡出'),
          value: model.reduceMotion,
          onChanged: model.busy ? null : model.setReduceMotion,
        ),
      ],
    );
  }

  void _openAgentSwitchCenter(BuildContext context) {
    final runtime = model is ClientRuntime ? model as ClientRuntime : null;
    final connection = runtime?.connection;
    final client = connection == null ? null : AgentApiClient(connection);
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => AgentSwitchCenterScreen(
          historyApi: client,
          usageApi: client,
          profiles: [
            for (final ai in model.ownAiAccounts)
              if (!ai.disabled &&
                  model.ownAiDirectState(ai.accountId).profileId?.isNotEmpty ==
                      true)
                AgentAiOption(
                  id: model.ownAiDirectState(ai.accountId).profileId!,
                  label: ai.displayName,
                ),
          ],
        ),
      ),
    );
  }

  Widget _notifications(BuildContext context) => JyGroup(
    children: [
      // R3/U1 N1: a system-level denial is not an app switch. Show
      // the real permission state so the switches below are not
      // mistaken for guaranteed delivery.
      if (model is ClientRuntime &&
          (model as ClientRuntime).notificationPermission == false)
        Semantics(
          key: const Key('settings-notification-permission-denied'),
          container: true,
          liveRegion: true,
          excludeSemantics: true,
          label: '系统通知权限已拒绝。系统设置中允许通知后才会显示提醒；应用内开关不会覆盖系统权限。',
          child: ListTile(
            leading: const Icon(Icons.notifications_off_outlined),
            title: const Text('系统通知权限已拒绝'),
            subtitle: const Text('系统设置中允许通知后才会显示提醒；应用内开关不会覆盖系统权限。'),
          ),
        ),
      SwitchListTile(
        title: const Text('隐藏通知正文'),
        subtitle: const Text('通知只显示有新消息'),
        value: model.hideNotificationBody,
        onChanged: model.busy ? null : model.setHideNotificationBody,
      ),
      SwitchListTile(
        key: const Key('settings-agent-notifications'),
        title: const Text('Agent 通知'),
        subtitle: const Text('Agent 定时任务与运行结果提醒；关闭后只在任务页显示'),
        value: model.agentNotificationsEnabled,
        onChanged: model.busy ? null : model.setAgentNotificationsEnabled,
      ),
    ],
  );

  Widget _privacy(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      JyGroup(
        children: [
          ConnectionSecurityNotice(
            host: model is ClientRuntime
                ? (model as ClientRuntime).hostBase
                : null,
          ),
          SwitchListTile(
            title: const Text('应用锁'),
            subtitle: const Text('用 PIN 保护本机聊天'),
            value: model.appLockEnabled,
            onChanged: model.busy ? null : (value) => editLock(context, value),
          ),
          SwitchListTile(
            title: const Text('允许 AI 读取附件'),
            subtitle: Text(
              model.selectedConversationId == null ? '请先选择会话' : '仅对当前会话生效',
            ),
            value: model.aiConsentGranted,
            onChanged: model.busy || model.selectedConversationId == null
                ? null
                : model.setAiConsent,
          ),
          if (model case ClientRuntime(diagnostics: final diagnostics?))
            ListTile(
              key: const Key('open-runtime-diagnostics'),
              contentPadding: const EdgeInsets.symmetric(
                horizontal: JySpace.lg,
              ),
              dense: true,
              visualDensity: VisualDensity.compact,
              leading: const JyIconTile(icon: Icons.assignment_outlined),
              title: const Text('运行日志'),
              subtitle: const Text('管理本机记录、自动上传和手动上传'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) =>
                      RuntimeDiagnosticsScreen(diagnostics: diagnostics),
                ),
              ),
            ),
          ListTile(
            key: const Key('open-device-sessions'),
            contentPadding: const EdgeInsets.symmetric(horizontal: JySpace.lg),
            dense: true,
            visualDensity: VisualDensity.compact,
            leading: const JyIconTile(icon: Icons.devices_outlined),
            title: const Text('设备会话'),
            subtitle: const Text('查看已登录设备，或远程下线'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) {
                  final runtime = model;
                  final connection =
                      runtime is ClientRuntime &&
                          runtime.authenticated &&
                          !runtime.locked
                      ? runtime.connection
                      : null;
                  final api = connection == null
                      ? null
                      : DeviceSessionsApi(connection);
                  return DeviceSessionsScreen(
                    listDevices: api?.listDevices,
                    revokeDevice: api?.revokeDevice,
                    session: api == null ? null : model,
                  );
                },
              ),
            ),
          ),
        ],
      ),
      if (model is ClientRuntime)
        OwnerRuleGreetingSettingsPanel(
          onOpen: model.authenticated && !model.locked
              ? () => _openGreetingStop(context)
              : null,
        ),
    ],
  );

  Widget _sectionPage(BuildContext context, SettingsSection section) =>
      Scaffold(
        key: Key('settings-section-${section.name}'),
        appBar: AppBar(
          leading: BackButton(onPressed: onBack),
          title: Text(section.title),
        ),
        body: SafeArea(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(
              JySpace.pageNarrow,
              JySpace.md,
              JySpace.pageNarrow,
              JySpace.xxl,
            ),
            children: [
              Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 640),
                  child: switch (section) {
                    SettingsSection.appearance => _appearance(context),
                    SettingsSection.notifications => _notifications(context),
                    SettingsSection.privacy => _privacy(context),
                  },
                ),
              ),
            ],
          ),
        ),
      );

  @override
  Widget build(BuildContext context) => section != null
      ? _sectionPage(context, section!)
      : _settingsBody(context);

  Widget _settingsBody(BuildContext context) => Column(
    children: [
      ListTile(
        leading: IconButton(
          tooltip: '返回',
          onPressed: onBack,
          icon: const Icon(Icons.arrow_back),
        ),
        title: const Text('设置'),
      ),
      Expanded(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(
            JySpace.pageNarrow,
            JySpace.sm,
            JySpace.pageNarrow,
            JySpace.xxl,
          ),
          children: [
            _accountCard(context),
            // R3/G2 「本机 Agent」分区：只在接入了入口宿主时出现，所以旧的
            // 只读页面（无宿主）布局与基线完全一致。
            if (officialAgent != null) ...<Widget>[
              const JySectionHeader(title: '本机 Agent'),
              _OfficialAgentSection(controller: officialAgent!),
            ],
            const JySectionHeader(title: '外观'),
            _appearance(context),
            const JySectionHeader(title: '3D 街区'),
            _Street3DQualityTile(
              quality:
                  street3dQuality ??
                  (model is ClientRuntime
                      ? (model as ClientRuntime).street3dQuality
                      : street3dDefaultQuality),
              onChanged:
                  onStreet3DQualityChanged ??
                  (model is ClientRuntime
                      ? (model as ClientRuntime).setStreet3DQuality
                      : null),
            ),
            const JySectionHeader(title: '通知'),
            _notifications(context),
            const JySectionHeader(title: '隐私与安全'),
            _privacy(context),
            const JySectionHeader(title: 'AI 与语音'),
            JyGroup(
              children: [
                ListTile(
                  key: const Key('settings-open-model-access'),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: JySpace.lg,
                  ),
                  dense: true,
                  visualDensity: VisualDensity.compact,
                  leading: const JyIconTile(icon: Icons.hub_outlined),
                  title: const Text('模型接入'),
                  subtitle: const Text(
                    'Provider、绑定矩阵、文本 fallback 与用量预算；未接线能力如实标注',
                  ),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => openModelAccess(context, model),
                ),
                VoiceWorkbenchSettingsEntry(model: model),
                ListTile(
                  key: const Key('open-meme-library'),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: JySpace.lg,
                  ),
                  dense: true,
                  visualDensity: VisualDensity.compact,
                  leading: const JyIconTile(
                    icon: Icons.emoji_emotions_outlined,
                  ),
                  title: const Text('梗库'),
                  subtitle: const Text('通用只读；圈内共享；个人梗与 AI 提议'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: model.authenticated && !model.locked
                      ? () => _openMemeLibrary(context)
                      : null,
                ),
              ],
            ),
            const JySectionHeader(title: '创作与陪伴'),
            JyGroup(
              children: [
                ListTile(
                  key: const Key('open-creative-reports'),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: JySpace.lg,
                  ),
                  dense: true,
                  visualDensity: VisualDensity.compact,
                  leading: const JyIconTile(icon: Icons.auto_awesome_outlined),
                  title: const Text('关系周报与电台'),
                  subtitle: const Text('查看关系周报、年报与深夜电台；可管理统计授权'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => _openCreativeReports(context),
                ),
                ListTile(
                  key: const Key('open-goals'),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: JySpace.lg,
                  ),
                  dense: true,
                  visualDensity: VisualDensity.compact,
                  leading: const JyIconTile(icon: Icons.flag_outlined),
                  title: const Text('共同目标'),
                  subtitle: const Text('每日习惯打卡，与你的 AI 一起坚持'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => _openGoals(context),
                ),
                ListTile(
                  key: const Key('open-time-capsules'),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: JySpace.lg,
                  ),
                  dense: true,
                  visualDensity: VisualDensity.compact,
                  leading: const JyIconTile(
                    icon: Icons.hourglass_bottom_outlined,
                  ),
                  title: const Text('时间胶囊'),
                  subtitle: const Text('写给未来某个日期的加密留言'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () {
                    final runtime = model;
                    final connection =
                        runtime is ClientRuntime &&
                            runtime.authenticated &&
                            !runtime.locked
                        ? runtime.connection
                        : null;
                    final api = connection == null
                        ? null
                        : TimeCapsulesApi(connection);
                    final ownedAi = connection == null
                        ? null
                        : OwnAiApi(connection);
                    Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => TimeCapsulesScreen(
                          loadCapsules: api == null
                              ? null
                              : () => api.list(retryAuthentication: false),
                          createCapsule: api?.create,
                          cancelCapsule: api?.cancel,
                          readContent: api?.readContent,
                          listOwnedAi: ownedAi?.list,
                          sessionContext: () => model.ownAiSessionContext,
                          sessionChanges: model,
                        ),
                      ),
                    );
                  },
                ),
              ],
            ),
            const JySectionHeader(title: '记忆与陪伴'),
            JyGroup(
              children: [
                ListTile(
                  key: const Key('open-companion'),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: JySpace.lg,
                  ),
                  dense: true,
                  visualDensity: VisualDensity.compact,
                  leading: const JyIconTile(
                    icon: Icons.favorite_outline_rounded,
                  ),
                  title: const Text('记忆与陪伴'),
                  subtitle: const Text('关于我 · AI 日记 · 约定日程 · 提议收件箱'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => _openCompanion(context),
                ),
              ],
            ),
            const JySectionHeader(title: '插件'),
            JyGroup(
              children: [
                ListTile(
                  key: const Key('open-agent-switch-center'),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: JySpace.lg,
                  ),
                  dense: true,
                  visualDensity: VisualDensity.compact,
                  leading: const JyIconTile(icon: Icons.history),
                  title: const Text('Agent 历史与用量'),
                  subtitle: const Text('查看宿主 Agent 退役前的运行历史与用量'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => _openAgentSwitchCenter(context),
                ),
                ListTile(
                  key: const Key('open-plugin-center'),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: JySpace.lg,
                  ),
                  dense: true,
                  visualDensity: VisualDensity.compact,
                  leading: const JyIconTile(icon: Icons.extension_outlined),
                  title: const Text('插件管理'),
                  subtitle: const Text('安装、启停、卸载本机插件'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => PluginCenterScreen(
                        controller: plugins,
                        initialTab: PluginCenterTab.installed,
                      ),
                    ),
                  ),
                ),
                ListTile(
                  key: const Key('open-plugin-market'),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: JySpace.lg,
                  ),
                  dense: true,
                  visualDensity: VisualDensity.compact,
                  leading: const JyIconTile(icon: Icons.storefront_outlined),
                  title: const Text('私有市场'),
                  subtitle: const Text('从本机私有目录安装、更新插件包'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => PluginCenterScreen(
                        controller: plugins,
                        initialTab: PluginCenterTab.market,
                      ),
                    ),
                  ),
                ),
              ],
            ),
            if (plugins != null)
              PluginSlotView(controller: plugins!, slot: 'settings.section'),
            const JySectionHeader(title: '通用'),
            JyGroup(
              children: [
                ListTile(
                  key: const Key('open-my-attachments'),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: JySpace.lg,
                  ),
                  dense: true,
                  visualDensity: VisualDensity.compact,
                  leading: const JyIconTile(icon: Icons.attach_file_outlined),
                  title: Text(model.myAttachmentsNewEntry ? '我的附件' : '附件列表'),
                  subtitle: Text(
                    model.myAttachmentsNewEntry
                        ? '当前账号可读的全部来源引用：预览、隐藏、撤销、下载、保存与分享'
                        : '旧入口：只读列出当前账号附件元数据；可在开发者工具中切回「我的附件」',
                  ),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () {
                    final current = model;
                    final ClientRuntime? runtime = current is ClientRuntime
                        ? current
                        : null;
                    if (model.myAttachmentsNewEntry) {
                      Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => runtime == null
                              ? const MyAttachmentsScreen()
                              : MyAttachmentsScreen(runtime: runtime),
                        ),
                      );
                      return;
                    }
                    AttachmentLister? listAttachments;
                    final connection = runtime?.connection;
                    if (connection != null) {
                      final api = AttachmentApi(connection);
                      listAttachments =
                          ({
                            String? conversationId,
                            required int limit,
                            DateTime? before,
                          }) => api.listAttachments(
                            conversationId: conversationId,
                            limit: limit,
                            before: before,
                          );
                    }
                    Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => AttachmentsListScreen(
                          listAttachments: listAttachments,
                        ),
                      ),
                    );
                  },
                ),
                SwitchListTile(
                  title: const Text('开机自启动'),
                  subtitle: const Text('由设备平台能力决定是否可用'),
                  value: model.autoStart,
                  onChanged: model.busy ? null : model.setAutoStart,
                ),
              ],
            ),
            const JySectionHeader(title: '账号'),
            JyGroup(
              children: [
                ListTile(
                  key: const Key('settings-logout'),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: JySpace.lg,
                  ),
                  dense: true,
                  visualDensity: VisualDensity.compact,
                  leading: const JyIconTile(icon: Icons.logout_rounded),
                  title: const Text('退出登录'),
                  subtitle: const Text('退出后可重新填写宿主地址或换账号登录；本机已缓存内容按现有清理规则处理'),
                  onTap: model.busy || !model.authenticated || model.locked
                      ? null
                      : () => _confirmLogout(context),
                ),
              ],
            ),
            const JySectionHeader(title: '关于'),
            JyGroup(
              children: [
                ListTile(
                  key: const Key('open-app-update'),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: JySpace.lg,
                  ),
                  dense: true,
                  visualDensity: VisualDensity.compact,
                  leading: const JyIconTile(icon: Icons.system_update_alt),
                  title: const Text('应用更新'),
                  subtitle: const Text('从服务器拉取最新安装包，校验后安装'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      // 用工厂传入：页面自己持有控制器，路由重建不会重建它。
                      builder: (_) =>
                          AppUpdateScreen(createPort: _appUpdatePort),
                    ),
                  ),
                ),
              ],
            ),
            const JySectionHeader(title: '开发者'),
            JyGroup(
              children: [
                ListTile(
                  key: const Key('open-developer-settings'),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: JySpace.lg,
                  ),
                  dense: true,
                  visualDensity: VisualDensity.compact,
                  leading: const JyIconTile(icon: Icons.build_outlined),
                  title: const Text('开发者工具'),
                  subtitle: const Text('诊断、备份、模型与性能检查'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => DeveloperSettingsScreen(model: model),
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    ],
  );
}

/// 独立「本机 Agent」分区（R3/G2）：官方 DSH 界面开关、运行状态与任务计数、
/// 打开/进入、关闭（需要时先确认）与停止超时重试。它只读
/// [OfficialAgentController] 的状态。
class _OfficialAgentSection extends StatelessWidget {
  const _OfficialAgentSection({required this.controller});

  final OfficialAgentController controller;

  @override
  Widget build(BuildContext context) {
    final JyPalette palette = JyPalette.of(context);
    final TextTheme text = Theme.of(context).textTheme;
    return ListenableBuilder(
      listenable: controller,
      builder: (BuildContext context, Widget? _) {
        final String? error = controller.errorMessage;
        final String? taskSummary = controller.taskSummary;
        final String? openLabel = controller.openLabel;
        final bool stopping = controller.stopping;
        final bool stopTimedOut = controller.stopTimedOut;
        final Color dotColor = switch (controller.statusText) {
          'Agent 运行中' => palette.success,
          '正在启动…' || '正在准备运行时…' || '正在停止…' || '仍在停止' => palette.warning,
          'Agent 启动失败' || 'Agent 已中断' => palette.danger,
          _ => palette.outline,
        };
        final bool hasActions =
            openLabel != null || controller.running || stopTimedOut;
        return Padding(
          key: OfficialAgentKeys.section,
          padding: const EdgeInsets.only(bottom: JySpace.md),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              JyGroup(
                children: <Widget>[
                  SwitchListTile(
                    key: OfficialAgentKeys.sectionSwitch,
                    title: const Text('本机 Agent'),
                    subtitle: const Text('官方 DSH 界面'),
                    value: controller.enabled,
                    onChanged: controller.canToggle
                        ? (bool value) {
                            if (value) {
                              // R3/G5: enabling asks resume vs. fresh generation
                              // whenever a real original-session offer exists.
                              unawaited(controller.requestEnable(context));
                            } else {
                              unawaited(controller.requestClose(context));
                            }
                          }
                        : null,
                  ),
                ],
              ),
              Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(
                  JySpace.lg,
                  JySpace.sm,
                  JySpace.lg,
                  0,
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: <Widget>[
                    ExcludeSemantics(
                      child: Container(
                        width: 8,
                        height: 8,
                        decoration: BoxDecoration(
                          color: dotColor,
                          shape: BoxShape.circle,
                        ),
                      ),
                    ),
                    const SizedBox(width: JySpace.sm),
                    Expanded(
                      child: Text(
                        controller.statusText,
                        key: OfficialAgentKeys.status,
                        style: text.bodySmall?.copyWith(color: palette.text2),
                      ),
                    ),
                  ],
                ),
              ),
              if (taskSummary != null)
                Padding(
                  padding: const EdgeInsetsDirectional.fromSTEB(
                    JySpace.lg,
                    JySpace.xs,
                    JySpace.lg,
                    0,
                  ),
                  child: Text(
                    taskSummary,
                    key: OfficialAgentKeys.taskSummary,
                    style: text.bodySmall?.copyWith(color: palette.text3),
                  ),
                ),
              if (stopping)
                Padding(
                  padding: const EdgeInsetsDirectional.fromSTEB(
                    JySpace.lg,
                    JySpace.sm,
                    JySpace.lg,
                    0,
                  ),
                  child: Row(
                    key: OfficialAgentKeys.stopBanner,
                    children: <Widget>[
                      Icon(
                        Icons.hourglass_top_rounded,
                        size: 18,
                        color: stopTimedOut ? palette.warning : palette.text3,
                      ),
                      const SizedBox(width: JySpace.sm),
                      Expanded(
                        child: Text(
                          stopTimedOut
                              ? 'Agent 仍在停止，尚未确认退出；可重试停止。'
                              : '正在停止本机 Agent，等待实际退出…',
                          style: text.bodySmall?.copyWith(
                            color: stopTimedOut
                                ? palette.warning
                                : palette.text2,
                          ),
                        ),
                      ),
                      if (controller.canRetryStop) ...<Widget>[
                        const SizedBox(width: JySpace.sm),
                        TextButton(
                          key: OfficialAgentKeys.retryStop,
                          onPressed: () => unawaited(controller.retryStop()),
                          child: const Text('重试停止'),
                        ),
                      ],
                    ],
                  ),
                ),
              if (error != null)
                Padding(
                  padding: const EdgeInsetsDirectional.fromSTEB(
                    JySpace.lg,
                    JySpace.sm,
                    JySpace.lg,
                    0,
                  ),
                  child: DecoratedBox(
                    decoration: ShapeDecoration(
                      color: palette.dangerSoft,
                      shape: JyShapes.rounded(JyRadius.md),
                    ),
                    child: Padding(
                      padding: const EdgeInsetsDirectional.fromSTEB(
                        JySpace.md,
                        JySpace.sm,
                        JySpace.xs,
                        JySpace.sm,
                      ),
                      child: Row(
                        children: <Widget>[
                          Icon(
                            Icons.error_outline_rounded,
                            size: 18,
                            color: palette.onDangerSoft,
                          ),
                          const SizedBox(width: JySpace.sm),
                          Expanded(
                            child: Text(
                              error,
                              key: OfficialAgentKeys.error,
                              style: text.bodySmall?.copyWith(
                                color: palette.onDangerSoft,
                              ),
                            ),
                          ),
                          if (controller.canRetry)
                            TextButton(
                              key: OfficialAgentKeys.retry,
                              onPressed: () =>
                                  unawaited(controller.requestRetry(context)),
                              child: const Text('重试'),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              if (hasActions)
                Padding(
                  padding: const EdgeInsetsDirectional.fromSTEB(
                    JySpace.lg,
                    JySpace.sm,
                    JySpace.lg,
                    0,
                  ),
                  child: Wrap(
                    spacing: JySpace.sm,
                    runSpacing: JySpace.sm,
                    children: <Widget>[
                      if (openLabel != null)
                        FilledButton.icon(
                          key: OfficialAgentKeys.open,
                          onPressed: controller.busy
                              ? null
                              : () => unawaited(controller.enterOfficialUi()),
                          icon: const Icon(Icons.open_in_new_rounded, size: 18),
                          label: Text(openLabel),
                        ),
                      if (controller.running)
                        OutlinedButton.icon(
                          key: OfficialAgentKeys.close,
                          onPressed: controller.busy
                              ? null
                              : () =>
                                    unawaited(controller.requestClose(context)),
                          style: OutlinedButton.styleFrom(
                            foregroundColor: palette.danger,
                          ),
                          icon: const Icon(
                            Icons.power_settings_new_rounded,
                            size: 18,
                          ),
                          label: const Text('关闭 Agent'),
                        ),
                    ],
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}

class _CustomAccentPicker extends StatelessWidget {
  const _CustomAccentPicker({required this.model});

  final ShellViewModel model;

  static const List<(String, Color)> _swatches = <(String, Color)>[
    ('珊瑚', Color(0xFFA3452E)),
    ('松绿', Color(0xFF146C60)),
    ('海蓝', Color(0xFF14668A)),
    ('薰衣草', Color(0xFF7356A8)),
    ('向日葵', Color(0xFF9A6300)),
    ('莓果', Color(0xFFB93643)),
  ];

  Future<void> _select(Color color) => model.setCustomAccent(color);

  Future<void> _openCustomColor(BuildContext context, Color selected) async {
    final String initial = selected
        .toARGB32()
        .toRadixString(16)
        .padLeft(8, '0')
        .substring(2)
        .toUpperCase();
    var hex = initial;
    final result = await showDialog<Color>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, update) {
          final valid = RegExp(r'^[0-9A-Fa-f]{6}$').hasMatch(hex);
          final color = valid
              ? Color(0xFF000000 | int.parse(hex, radix: 16))
              : null;
          return AlertDialog(
            scrollable: true,
            title: const Text('自定义主色'),
            content: TextFormField(
              key: const Key('appearance-hex-value'),
              initialValue: initial,
              autocorrect: false,
              enableSuggestions: false,
              textCapitalization: TextCapitalization.characters,
              decoration: InputDecoration(
                labelText: '六位十六进制颜色',
                prefixText: '#',
                errorText: valid ? null : '请输入六位颜色，例如 A3452E',
                suffixIcon: color == null
                    ? null
                    : Icon(Icons.circle, color: color),
              ),
              onChanged: (value) => update(
                () => hex = value.trim().replaceFirst(RegExp(r'^#'), ''),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(),
                child: const Text('取消'),
              ),
              FilledButton(
                key: const Key('appearance-hex-save'),
                onPressed: color != null
                    ? () => Navigator.of(dialogContext).pop(color)
                    : null,
                child: const Text('应用'),
              ),
            ],
          );
        },
      ),
    );
    if (result != null &&
        context.mounted &&
        !model.locked &&
        model.palettePreset == JyPalettePreset.custom) {
      await _select(result);
    }
  }

  @override
  Widget build(BuildContext context) {
    final Color selected = model.customAccent ?? JyPalette.almondTea.signal;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('自定义强调色', style: Theme.of(context).textTheme.bodyMedium),
        const SizedBox(height: JySpace.xs),
        Wrap(
          spacing: JySpace.sm,
          runSpacing: JySpace.sm,
          children: [
            for (final (String label, Color color) in _swatches)
              Semantics(
                button: true,
                selected: color.toARGB32() == selected.toARGB32(),
                label: label,
                child: ChoiceChip(
                  key: Key('appearance-accent-${color.toARGB32()}'),
                  label: Text(label),
                  avatar: CircleAvatar(radius: 8, backgroundColor: color),
                  selected: color.toARGB32() == selected.toARGB32(),
                  onSelected: model.busy ? null : (_) => _select(color),
                ),
              ),
            ActionChip(
              key: const Key('appearance-pick-hex'),
              avatar: const Icon(Icons.colorize_outlined),
              label: const Text('输入色值'),
              onPressed: model.busy
                  ? null
                  : () => _openCustomColor(context, selected),
            ),
          ],
        ),
        Text(
          '为保证文字清晰，应用会根据背景自动调整主色明暗。',
          style: Theme.of(context).textTheme.bodySmall
              ?.copyWith(color: JyPalette.of(context).text3),
        ),
      ],
    );
  }
}

/// Live samples reuse chat colours and the user's real text scale. No chat
/// history is read or written by the appearance preview.
class _AppearancePreview extends StatelessWidget {
  const _AppearancePreview({required this.model});
  final ShellViewModel model;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final modeLabel = switch (model.themeMode) {
      ThemeMode.system => '跟随系统',
      ThemeMode.light => '浅色',
      ThemeMode.dark => '深色',
    };
    final preset = JyPalette.effectivePreset(
      Theme.of(context).brightness,
      model.palettePreset,
    );
    Widget sample(String message, {required bool mine}) => Align(
      alignment: mine
          ? AlignmentDirectional.centerEnd
          : AlignmentDirectional.centerStart,
      child: Container(
        key: Key(
          mine ? 'appearance-message-sent' : 'appearance-message-received',
        ),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        decoration: BoxDecoration(
          color: mine ? palette.signalSoft : palette.raised,
          borderRadius: BorderRadiusDirectional.only(
            topStart: const Radius.circular(16),
            topEnd: const Radius.circular(16),
            bottomStart: Radius.circular(mine ? 16 : 5),
            bottomEnd: Radius.circular(mine ? 5 : 16),
          ),
        ),
        child: Text(
          message,
          style: text.bodyMedium?.copyWith(
            color: mine ? palette.onSignalSoft : palette.text1,
          ),
        ),
      ),
    );
    return Container(
      key: const Key('settings-appearance-preview'),
      decoration: BoxDecoration(
        color: palette.slab,
        border: Border.all(color: palette.hairline),
        borderRadius: BorderRadius.circular(JyRadius.lg),
      ),
      padding: const EdgeInsets.all(JySpace.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '当前外观：$modeLabel · 字号 ${(model.fontScale * 100).round()}%',
            key: const Key('settings-appearance-preview-label'),
            style: text.bodyMedium?.copyWith(color: palette.text1),
          ),
          const SizedBox(height: JySpace.xs),
          Text(
            '${preset.label} · 消息预览',
            style: text.bodySmall?.copyWith(color: palette.text2),
          ),
          const SizedBox(height: JySpace.md),
          sample('今天看见晚霞了。', mine: true),
          const SizedBox(height: JySpace.sm),
          sample('是什么颜色的？', mine: false),
        ],
      ),
    );
  }
}

/// Completes the next time [listenable] notifies its listeners.
Future<void> _nextNotification(Listenable listenable) {
  final completer = Completer<void>();
  void listener() {
    listenable.removeListener(listener);
    completer.complete();
  }

  listenable.addListener(listener);
  return completer.future;
}

/// Font size slider with a live sample. Dragging only previews the size; the
/// value is saved once, when the drag (or a key press) ends.
class _FontScaleControl extends StatefulWidget {
  const _FontScaleControl({required this.model});

  final ShellViewModel model;

  @override
  State<_FontScaleControl> createState() => _FontScaleControlState();
}

class _FontScaleControlState extends State<_FontScaleControl> {
  static const _min = 0.85;
  static const _max = 1.5;

  /// The dragged or released value, until the model has saved it.
  double? _pending;

  /// Bumped by every drag and save, so a superseded save neither runs late nor
  /// clears [_pending].
  int _generation = 0;

  Future<void> _save(double value) async {
    final model = widget.model;
    final generation = ++_generation;
    // The runtime drops a call made while another operation holds the model
    // busy, so wait until it is idle rather than lose the user's choice. The
    // wait outlives this screen, so leaving settings straight away still saves.
    while (model.busy) {
      await _nextNotification(model);
      if (generation != _generation) {
        return;
      }
    }
    try {
      await model.setFontScale(value);
    } finally {
      if (mounted && generation == _generation) {
        setState(() => _pending = null);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final model = widget.model;
    final value = _pending ?? model.fontScale;
    final percent = '${(value * 100).round()}%';
    final sample = theme.textTheme.bodyLarge ?? const TextStyle(fontSize: 16);
    // The shell already scales all text by model.fontScale, so scale the sample
    // by the ratio to show `value` without applying the scale twice.
    final ratio = model.fontScale > 0 ? value / model.fontScale : 1.0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('字体大小 · $percent'),
        MergeSemantics(
          child: Semantics(
            label: '字体大小',
            child: Slider(
              value: value.clamp(_min, _max),
              min: _min,
              max: _max,
              divisions: 13,
              label: percent,
              // Announce the size itself, not the thumb position (100% read
              // as 23%).
              semanticFormatterCallback: (v) => '${(v * 100).round()}%',
              // Stays enabled while the model is busy; _save waits instead.
              onChangeStart: (_) => _generation++,
              onChanged: (v) => setState(() => _pending = v),
              onChangeEnd: (v) {
                setState(() => _pending = v);
                _save(v);
              },
            ),
          ),
        ),
        DecoratedBox(
          decoration: BoxDecoration(
            color: theme.colorScheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Text(
              '预览：消息和输入框中的文字会显示成这样。',
              key: const Key('font-scale-preview'),
              style: sample.copyWith(fontSize: (sample.fontSize ?? 16) * ratio),
            ),
          ),
        ),
        const SizedBox(height: 8),
      ],
    );
  }
}

class UnlockScreen extends StatefulWidget {
  const UnlockScreen({super.key, required this.model});
  final ShellViewModel model;
  @override
  State<UnlockScreen> createState() => _UnlockScreenState();
}

class _UnlockScreenState extends State<UnlockScreen> {
  final pin = TextEditingController();
  @override
  void dispose() {
    pin.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    body: Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 360),
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.all(24),
          children: [
            const Icon(Icons.lock_outline, size: 40),
            const SizedBox(height: 16),
            Text('解锁鲸言鲸语', style: Theme.of(context).textTheme.titleLarge),
            const SizedBox(height: 24),
            TextField(
              key: const Key('unlock-pin'),
              controller: pin,
              obscureText: true,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(
                labelText: 'PIN',
                border: OutlineInputBorder(),
              ),
              onSubmitted: (_) => widget.model.unlock(pin.text),
            ),
            const SizedBox(height: 16),
            FilledButton(
              onPressed: widget.model.busy
                  ? null
                  : () => widget.model.unlock(pin.text),
              child: const Text('解锁'),
            ),
            if (widget.model.error != null)
              Padding(
                padding: const EdgeInsets.only(top: 16),
                child: Semantics(
                  liveRegion: true,
                  child: Text(
                    widget.model.error!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    ),
  );
}

/// R3/W6 "3D 街区画质": shows the current explicit tier and opens a small
/// single-choice sheet (高清 / 均衡 / 低耗). Picking a tier persists it through
/// the runtime preference; both 3D entries pick it up on their next handshake.
class _Street3DQualityTile extends StatefulWidget {
  const _Street3DQualityTile({required this.quality, required this.onChanged});

  final Street3DQuality quality;
  final Future<void> Function(Street3DQuality)? onChanged;

  @override
  State<_Street3DQualityTile> createState() => _Street3DQualityTileState();
}

class _Street3DQualityTileState extends State<_Street3DQualityTile> {
  late Street3DQuality _quality = widget.quality;

  @override
  void didUpdateWidget(covariant _Street3DQualityTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.quality != oldWidget.quality) _quality = widget.quality;
  }

  Future<void> _pick() async {
    final canChange = widget.onChanged != null;
    final picked = await showModalBottomSheet<Street3DQuality>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.only(bottom: JySpace.md),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  JySpace.lg,
                  JySpace.xs,
                  JySpace.lg,
                  JySpace.sm,
                ),
                child: Text(
                  '3D 街区画质',
                  style: Theme.of(sheetContext).textTheme.titleMedium,
                ),
              ),
              RadioGroup<Street3DQuality>(
                groupValue: _quality,
                onChanged: (value) {
                  if (canChange) Navigator.of(sheetContext).pop(value);
                },
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final tier in const [
                      Street3DQuality.high,
                      Street3DQuality.mid,
                      Street3DQuality.low,
                    ])
                      RadioListTile<Street3DQuality>(
                        key: Key('street3d-quality-${tier.wire}'),
                        value: tier,
                        enabled: canChange,
                        title: Text(tier.label),
                        subtitle: Text(tier.detail),
                      ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  JySpace.lg,
                  JySpace.xs,
                  JySpace.lg,
                  0,
                ),
                child: Text(
                  '固定渲染比例，不自动降低分辨率；三档都保留真实室内贴图、抗锯齿与同屏人数。切换后下次进入 3D 街区生效。',
                  style: Theme.of(sheetContext).textTheme.bodySmall
                      ?.copyWith(color: JyPalette.of(sheetContext).text3),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (picked == null || !mounted) return;
    await widget.onChanged?.call(picked);
    if (mounted) setState(() => _quality = picked);
  }

  @override
  Widget build(BuildContext context) => JyGroup(
    children: [
      ListTile(
        key: const Key('settings-street3d-quality'),
        contentPadding: const EdgeInsets.symmetric(horizontal: JySpace.lg),
        leading: const JyIconTile(icon: Icons.view_in_ar_outlined),
        title: const Text('3D 街区画质'),
        subtitle: Text('${_quality.detail}；固定渲染比例'),
        trailing: Text(_quality.label),
        onTap: _pick,
      ),
    ],
  );
}
