import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../app/runtime.dart';
import '../../app/shell_view_model.dart';
import '../../data/companion_cache.dart';
import '../../net/companion_api.dart';
import '../../net/creative_api.dart';
import '../../net/device_sessions_api.dart';
import '../../net/goals_api.dart';
import '../../net/lifecycle_api.dart';
import '../../net/own_ai_api.dart';
import '../../net/owner_rule_greeting_api.dart';
import '../../net/time_capsules_api.dart';
import '../../platform/native_platform.dart';
import '../../ui/ui.dart';
import '../capsules/time_capsules_screen.dart';
import '../companion/companion_home_screen.dart';
import '../creative/creative_screen.dart';
import '../goals/goals_screen.dart';
import '../lifecycle/backup_file_preview_panel.dart';
import '../lifecycle/backup_files.dart';
import '../lifecycle/backup_quota_screen.dart';
import '../plugins/plugin_center_screen.dart';
import '../plugins/plugin_controller.dart';
import '../plugins/plugin_slot_view.dart';
import '../profile/profile_avatar.dart';
import 'developer_settings_screen.dart';
import 'device_sessions_screen.dart';
import 'owner_rule_greeting_settings_panel.dart';

class SettingsScreen extends StatelessWidget {
  const SettingsScreen({
    super.key,
    required this.model,
    required this.onBack,
    this.onOpenOwnAiChat,
    this.checkingOwnAiAccount,
    this.onOpenProfile,
    this.plugins,
  });
  final ShellViewModel model;
  final VoidCallback onBack;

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

  /// Builds the existing lifecycle screen; Settings pins optional local preview
  /// access when the route opens, not when the shell later rebuilds.
  static BackupQuotaScreen lifecycleScreenFor(
    ShellViewModel model, {
    BackupFilePreviewAccess? filePreview,
  }) {
    final connection = model is ClientRuntime ? model.connection : null;
    return BackupQuotaScreen(
      api: connection == null ? null : LifecycleApi(connection),
      backupFiles: connection == null
          ? null
          : NativeBackupFileStore(NativePlatform()),
      filePreview: filePreview,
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

  /// Opens the phase-two memory & companionship surface (FR-51/52/53/56).
  ///
  /// The home screen owns its honest unbound state, so the entry stays visible
  /// without a live connection. On Android the API receives the same encrypted
  /// client persistence used for the account snapshot, giving a read-only local
  /// cache while the host is unreachable.
  void _openCompanion(BuildContext context) {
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
    Future<List<OwnedAiAccount>> loadOwnedAi() async {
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

    final stickyContext = runtime?.ownAiSessionContext;
    final stickyOwner = runtime?.connectedAccountId;
    bool stickySessionActive(String aiAccountId) =>
        runtime?.stickySessionActive(
          aiAccountId,
          expectedContext: stickyContext,
          expectedAccount: stickyOwner,
        ) ??
        false;

    bool sessionActive() {
      if (!sessionBound) return false;
      final activeRuntime = runtime;
      if (activeRuntime == null) return true;
      return activeRuntime.authenticated &&
          !activeRuntime.locked &&
          activeRuntime.connectedAccountId == stickyOwner &&
          activeRuntime.ownAiSessionContext == stickyContext;
    }

    final sessionChanges = sessionBound ? runtime : null;
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => JySessionDismiss(
          active: sessionActive,
          changes: sessionChanges,
          child: CompanionHomeScreen(
            api: companionApi,
            loadOwnedAi: runtime != null || ownAiApi != null
                ? loadOwnedAi
                : null,
            stickyRepositoryFor: runtime?.stickyRepositoryFor,
            stickyActionsFor: runtime?.stickyApiFor,
            stickySessionActive: runtime == null ? null : stickySessionActive,
            sessionContext: sessionChanges == null
                ? null
                : () => runtime!.ownAiSessionContext,
            sessionChanges: sessionChanges,
          ),
        ),
      ),
    );
  }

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

  /// Opens the existing read-only creative surface (CR-03/CR-07) from Settings.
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

  Widget _accountCard(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final account = model.connectedAccountId;
    final onOpenProfile = this.onOpenProfile;
    final localName = model.profileDisplayName.trim();
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        ListTile(
          key: const Key('settings-account-card'),
          contentPadding: const EdgeInsets.symmetric(
            horizontal: JySpace.lg,
            vertical: JySpace.sm,
          ),
          leading: ProfileAvatar(
            styleId: model.profileAvatarStyle,
            label: localName.isEmpty ? (account ?? '?') : localName,
          ),
          title: Text(
            localName.isEmpty ? (account ?? '未登录') : localName,
            style: text.titleLarge?.copyWith(color: palette.text1),
          ),
          subtitle: Text(
            model.online ? '已连接宿主' : '未连接到宿主',
            style: text.bodySmall?.copyWith(color: palette.text2),
          ),
          trailing: onOpenProfile == null
              ? null
              : ExcludeSemantics(
                  child: Icon(Icons.chevron_right, color: palette.text3),
                ),
          onTap: onOpenProfile,
        ),
        Divider(height: 1, thickness: 1, color: palette.hairline),
      ],
    );
  }

  Widget _appearance(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: JySpace.lg),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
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
                onSelected: model.busy
                    ? null
                    : (_) => model.setThemeMode(item.key),
              ),
          ],
        ),
        const SizedBox(height: JySpace.xl),
        _FontScaleControl(model: model),
        const SizedBox(height: JySpace.xs),
        Text(
          '外观即时生效；字号在松开后保存。',
          style: Theme.of(context).textTheme.bodySmall
              ?.copyWith(color: JyPalette.of(context).text2),
        ),
        const SizedBox(height: JySpace.xs),
        Text(
          '字号同时应用于导航和消息。',
          style: Theme.of(context).textTheme.bodySmall
              ?.copyWith(color: JyPalette.of(context).text3),
        ),
        const SizedBox(height: JySpace.sm),
        SwitchListTile(
          key: const Key('reduce-motion'),
          contentPadding: EdgeInsets.zero,
          title: const Text('减少动效'),
          subtitle: const Text('关闭位移、缩放与弹簧动画，只保留短淡入淡出'),
          value: model.reduceMotion,
          onChanged: model.busy ? null : model.setReduceMotion,
        ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) => Column(
    children: [
      ListTile(
        leading: IconButton(
          tooltip: '返回',
          onPressed: onBack,
          icon: const Icon(Icons.arrow_back),
        ),
        title: Semantics(
          header: true,
          child: Text(
            '设置',
            style: Theme.of(context).textTheme.headlineSmall
                ?.copyWith(color: JyPalette.of(context).text1),
          ),
        ),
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
            const JySectionHeader(title: '外观'),
            _appearance(context),
            const JySectionHeader(title: '隐私与安全'),
            _SettingsGroup(
              children: [
                SwitchListTile(
                  title: const Text('应用锁'),
                  subtitle: const Text('用 PIN 保护本机聊天'),
                  value: model.appLockEnabled,
                  onChanged: model.busy
                      ? null
                      : (value) => editLock(context, value),
                ),
                SwitchListTile(
                  title: const Text('隐藏通知正文'),
                  subtitle: const Text('通知只显示有新消息'),
                  value: model.hideNotificationBody,
                  onChanged: model.busy ? null : model.setHideNotificationBody,
                ),
                SwitchListTile(
                  title: const Text('允许 AI 读取附件'),
                  subtitle: Text(
                    model.selectedConversationId == null
                        ? '请先选择会话'
                        : '仅对当前会话生效',
                  ),
                  value: model.aiConsentGranted,
                  onChanged: model.busy || model.selectedConversationId == null
                      ? null
                      : model.setAiConsent,
                ),
                ListTile(
                  key: const Key('open-device-sessions'),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: JySpace.lg,
                  ),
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
            const JySectionHeader(title: '创作与陪伴'),
            _SettingsGroup(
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
                  subtitle: const Text('只读查看关系周报、年报与深夜电台'),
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
            _SettingsGroup(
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
            _SettingsGroup(
              children: [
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
            _SettingsGroup(
              children: [
                SwitchListTile(
                  title: const Text('开机自启动'),
                  subtitle: const Text('由设备平台能力决定是否可用'),
                  value: model.autoStart,
                  onChanged: model.busy ? null : model.setAutoStart,
                ),
              ],
            ),
            const JySectionHeader(title: '开发者'),
            _SettingsGroup(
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

/// Settings rows sit on the page canvas and use only hairline separators.
/// Keeping this local avoids changing the slab-based groups on unmigrated pages.
class _SettingsGroup extends StatelessWidget {
  const _SettingsGroup({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var i = 0; i < children.length; i++) ...[
          if (i > 0)
            Divider(
              height: 1,
              thickness: 1,
              indent: JySpace.lg,
              color: palette.hairline,
            ),
          children[i],
        ],
      ],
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
    final palette = JyPalette.of(context);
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
        Row(
          children: [
            Expanded(child: Text('字体大小 · $percent')),
            IconButton(
              key: const Key('font-scale-reset'),
              tooltip: '恢复默认字号',
              onPressed: value == 1.0 && _pending == null
                  ? null
                  : () => _save(1.0),
              icon: const Icon(Icons.restart_alt),
            ),
          ],
        ),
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
            color: palette.raised,
            borderRadius: BorderRadius.circular(JyRadius.md),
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
