import 'package:material_ui/material_ui.dart';

import '../../app/shell_view_model.dart';
import '../../ui/ui.dart';
import '../ai_hub/ai_hub_screen.dart';
import '../companion/companion_home_screen.dart';
import '../profile/profile_avatar.dart';
import '../profile/profile_screen.dart';
import '../settings/settings_screen.dart';
import '../world/world_screen.dart';

/// The redesigned personal destination.
///
/// The page owns the account summary and the four high-value entry points. A
/// shell can supply builders or callbacks for its already-wired routes. When a
/// callback is omitted, the existing page is opened locally with the same
/// [ShellViewModel], preserving an honest unbound state for unavailable data.
class MyScreen extends StatelessWidget {
  const MyScreen({
    super.key,
    required this.model,
    this.onOpenProfile,
    this.onOpenAiHub,
    this.onOpenCompanion,
    this.onOpenSettings,
    this.onOpenWorld,
    this.onOpenAppearance,
    this.profileBuilder,
    this.aiHubBuilder,
    this.companionBuilder,
    this.settingsBuilder,
    this.worldBuilder,
  });

  final ShellViewModel model;

  /// Route callbacks from the shell. Builders are useful when the shell must
  /// preserve private dependencies such as its plugin and official-agent host.
  final VoidCallback? onOpenProfile;
  final VoidCallback? onOpenAiHub;
  final VoidCallback? onOpenCompanion;
  final VoidCallback? onOpenSettings;
  final VoidCallback? onOpenWorld;
  final VoidCallback? onOpenAppearance;
  final WidgetBuilder? profileBuilder;
  final WidgetBuilder? aiHubBuilder;
  final WidgetBuilder? companionBuilder;
  final WidgetBuilder? settingsBuilder;
  final WidgetBuilder? worldBuilder;

  String get _displayName {
    final String local = model.profileDisplayName.trim();
    if (local.isNotEmpty) return local;
    final String account = model.connectedAccountId?.trim() ?? '';
    return account.isEmpty ? '我' : account;
  }

  String get _connectionLabel {
    if (model.locked) return '应用已锁定';
    if (!model.authenticated) return '未连接宿主';
    return model.online ? '已连接 · 在线' : '已连接 · 离线';
  }

  Color _connectionColor(JyPalette palette) {
    if (model.locked) return palette.warning;
    if (!model.authenticated || !model.online) return palette.text3;
    return palette.success;
  }

  String _themeLabel(ThemeMode mode) => switch (mode) {
    ThemeMode.system => '跟随系统',
    ThemeMode.light => '海盐白',
    ThemeMode.dark => '深海夜',
  };

  void _push(BuildContext context, WidgetBuilder? builder) {
    if (builder == null) return;
    Navigator.of(context).push(MaterialPageRoute<void>(builder: builder));
  }

  void _openProfile(BuildContext context) {
    final callback = onOpenProfile;
    if (callback != null) {
      callback();
      return;
    }
    _push(context, profileBuilder ?? (_) => ProfileScreen(model: model));
  }

  void _openAiHub(BuildContext context) {
    final callback = onOpenAiHub;
    if (callback != null) {
      callback();
      return;
    }
    _push(context, aiHubBuilder ?? (_) => AiHubScreen(model: model));
  }

  void _openCompanion(BuildContext context) {
    final callback = onOpenCompanion;
    if (callback != null) {
      callback();
      return;
    }
    _push(context, companionBuilder ?? (_) => const CompanionHomeScreen());
  }

  void _openSettings(BuildContext context) {
    final callback = onOpenSettings;
    if (callback != null) {
      callback();
      return;
    }
    _push(
      context,
      settingsBuilder ??
          (_) => SettingsScreen(
            model: model,
            onBack: () => Navigator.of(context).pop(),
          ),
    );
  }

  void _openWorld(BuildContext context) {
    final callback = onOpenWorld;
    if (callback != null) {
      callback();
      return;
    }
    _push(
      context,
      worldBuilder ?? (_) => WorldScreen(model: model, onOpenSetup: () {}),
    );
  }

  void _openAppearance(BuildContext context) {
    final callback = onOpenAppearance ?? onOpenSettings;
    if (callback != null) {
      callback();
      return;
    }
    _openSettings(context);
  }

  @override
  Widget build(BuildContext context) {
    final JyPalette palette = JyPalette.of(context);
    final double pagePad = MediaQuery.sizeOf(context).width < 720
        ? JySpace.pageNarrow
        : JySpace.pageWide;
    final String signature = model.profileSignature.trim();
    final int enabledAiCount = model.ownAiAccounts
        .where((ai) => !ai.disabled)
        .length;
    return Scaffold(
      key: const Key('my-page'),
      backgroundColor: palette.canvas,
      body: SafeArea(
        child: ListView(
          padding: EdgeInsetsDirectional.fromSTEB(
            pagePad,
            JySpace.lg,
            pagePad,
            JySpace.x5,
          ),
          children: <Widget>[
            _profileCard(context, palette, signature),
            const SizedBox(height: JySpace.lg),
            JyGroup(
              key: const Key('my-shortcuts'),
              header: '快捷入口',
              children: <Widget>[
                _MyEntryRow(
                  key: const Key('my-open-partners'),
                  icon: Icons.auto_awesome_rounded,
                  iconColor: palette.ember,
                  title: '我的伙伴',
                  subtitle: enabledAiCount == 0
                      ? '管理 AI 伙伴、会话与本机模型'
                      : '$enabledAiCount 位伙伴 · 管理会话与模型',
                  onTap: () => _openAiHub(context),
                ),
                _MyEntryRow(
                  key: const Key('my-open-companion'),
                  icon: Icons.favorite_rounded,
                  iconColor: palette.ember,
                  title: '记忆与陪伴',
                  subtitle: '查看关于我、记忆库、日记、约定和待决定事项',
                  onTap: () => _openCompanion(context),
                ),
                _MyEntryRow(
                  key: const Key('my-open-world'),
                  icon: Icons.public_rounded,
                  iconColor: palette.signal,
                  title: '我的世界',
                  subtitle: '管理家的静态入口、形象与街区',
                  onTap: () => _openWorld(context),
                ),
              ],
            ),
            const SizedBox(height: JySpace.lg),
            JyGroup(
              key: const Key('my-settings-group'),
              header: '设置',
              children: <Widget>[
                _MyEntryRow(
                  key: const Key('my-open-appearance'),
                  icon: Icons.palette_outlined,
                  title: '外观',
                  subtitle:
                      '${_themeLabel(model.themeMode)} · 字号 ${(model.fontScale * 100).round()}%',
                  onTap: () => _openAppearance(context),
                ),
                _MyEntryRow(
                  key: const Key('my-open-settings'),
                  icon: Icons.settings_outlined,
                  title: '完整设置',
                  subtitle: '通知、隐私、设备、模型、插件与备份',
                  onTap: () => _openSettings(context),
                ),
              ],
            ),
            const SizedBox(height: JySpace.lg),
            _statusNote(context, palette),
          ],
        ),
      ),
    );
  }

  Widget _profileCard(
    BuildContext context,
    JyPalette palette,
    String signature,
  ) {
    final TextTheme text = Theme.of(context).textTheme;
    final Color connectionColor = _connectionColor(palette);
    return JySlab(
      key: const Key('my-profile-card'),
      tone: JyTone.slab,
      padding: const EdgeInsets.all(JySpace.lg),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: <Widget>[
          ProfileAvatar(
            styleId: model.profileAvatarStyle,
            label: _displayName,
            size: 68,
          ),
          const SizedBox(width: JySpace.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Semantics(
                  header: true,
                  child: Text(
                    _displayName,
                    key: const Key('my-display-name'),
                    style: text.titleLarge?.copyWith(color: palette.text1),
                  ),
                ),
                const SizedBox(height: JySpace.xs),
                Text(
                  signature.isEmpty ? '把日常和想法留在这里。' : signature,
                  key: const Key('my-signature'),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: text.bodyMedium?.copyWith(color: palette.text2),
                ),
                const SizedBox(height: JySpace.sm),
                Semantics(
                  label: _connectionLabel,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      ExcludeSemantics(
                        child: Icon(
                          Icons.circle,
                          size: 10,
                          color: connectionColor,
                        ),
                      ),
                      const SizedBox(width: JySpace.xs),
                      Text(
                        _connectionLabel,
                        style: text.labelMedium?.copyWith(
                          color: connectionColor,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          IconButton(
            key: const Key('my-edit-profile'),
            tooltip: '编辑个人资料',
            onPressed: () => _openProfile(context),
            icon: const Icon(Icons.edit_outlined),
          ),
        ],
      ),
    );
  }

  Widget _statusNote(BuildContext context, JyPalette palette) {
    final String message = model.locked
        ? '应用已锁定。解锁后才能编辑资料、伙伴和设置。'
        : model.authenticated
        ? (model.online
              ? '账号数据来自当前宿主会话；本机头像、昵称和签名只保存在这台设备。'
              : '当前离线。本机缓存仍可查看，需联网的操作会明确提示。')
        : '还没有连接宿主。先连接后即可使用伙伴、记忆和同步功能。';
    return Semantics(
      container: true,
      liveRegion: true,
      child: JyBanner(
        key: const Key('my-status-note'),
        message: message,
        kind: model.locked || !model.authenticated
            ? JyBannerKind.info
            : JyBannerKind.success,
      ),
    );
  }
}

class _MyEntryRow extends StatelessWidget {
  const _MyEntryRow({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.iconColor,
  });

  final IconData icon;
  final Color? iconColor;
  final String title;
  final String subtitle;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final JyPalette palette = JyPalette.of(context);
    final TextTheme text = Theme.of(context).textTheme;
    return Semantics(
      container: true,
      button: onTap != null,
      enabled: onTap != null,
      label: '$title，$subtitle',
      onTap: onTap,
      child: InkWell(
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: JySpace.rowMinHeight),
          child: Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(
              JySpace.lg,
              JySpace.sm,
              JySpace.md,
              JySpace.sm,
            ),
            child: Row(
              children: <Widget>[
                JyIconTile(icon: icon, color: iconColor),
                const SizedBox(width: JySpace.md),
                Expanded(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        title,
                        style: text.titleSmall?.copyWith(color: palette.text1),
                      ),
                      const SizedBox(height: JySpace.xs),
                      Text(
                        subtitle,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: text.bodySmall?.copyWith(color: palette.text3),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: JySpace.sm),
                ExcludeSemantics(
                  child: Icon(
                    Icons.chevron_right_rounded,
                    color: palette.text3,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
