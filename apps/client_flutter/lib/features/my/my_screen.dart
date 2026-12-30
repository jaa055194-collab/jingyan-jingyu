import 'package:material_ui/material_ui.dart';

import '../../app/shell_view_model.dart';
import '../../ui/ui.dart';
import '../profile/profile_avatar.dart';

/// Personal shortcuts use the same guarded routes as the rest of the shell.
class MyScreen extends StatelessWidget {
  const MyScreen({
    super.key,
    required this.model,
    required this.onOpenProfile,
    required this.onOpenAiHub,
    required this.onOpenCompanion,
    required this.onOpenSettings,
    required this.onOpenWorld,
    required this.onOpenContacts,
    required this.onOpenInbox,
    required this.onOpenFavorites,
    required this.onOpenAppearance,
    required this.onOpenNotifications,
    required this.onOpenPrivacy,
  });

  final ShellViewModel model;
  final VoidCallback onOpenProfile;
  final VoidCallback onOpenAiHub;
  final VoidCallback onOpenCompanion;
  final VoidCallback onOpenSettings;
  final VoidCallback onOpenWorld;
  final VoidCallback onOpenContacts;
  final VoidCallback onOpenInbox;
  final VoidCallback? onOpenFavorites;
  final VoidCallback onOpenAppearance;
  final VoidCallback onOpenNotifications;
  final VoidCallback onOpenPrivacy;

  String get _displayName {
    final String local = model.profileDisplayName.trim();
    if (local.isNotEmpty) return local;
    final String account = model.connectedAccountId?.trim() ?? '';
    return account.isEmpty ? '我' : account;
  }

  @override
  Widget build(BuildContext context) {
    final p = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final scale = MediaQuery.textScalerOf(context).scale(1);
    final partners = model.ownAiAccounts.where((row) => !row.disabled).toList();
    final summary = switch (partners.length) {
      0 => '添加与管理',
      1 => partners.first.displayName,
      _ => '${partners.length} 位伙伴',
    };
    final signature = model.profileSignature.trim();
    final shortcuts = [
      _Shortcut(
        key: const Key('my-open-partners'),
        icon: Icons.favorite_border_rounded,
        title: '我的伙伴',
        subtitle: summary,
        onTap: onOpenAiHub,
        featured: true,
      ),
      _Shortcut(
        key: const Key('my-open-companion'),
        icon: Icons.history_edu_outlined,
        title: '记忆与陪伴',
        subtitle: '日记、约定与记忆库',
        onTap: onOpenCompanion,
      ),
    ];
    return Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 720),
        child: ListView(
          key: const PageStorageKey('my-page'),
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 28),
          children: [
            ListTile(
              key: const Key('my-profile-card'),
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 4,
                vertical: 4,
              ),
              leading: ProfileAvatar(
                styleId: model.profileAvatarStyle,
                label: _displayName,
                size: 52,
              ),
              title: Text(
                _displayName,
                key: const Key('my-display-name'),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: text.titleLarge,
              ),
              subtitle: Text(
                signature.isEmpty ? '本机资料' : signature,
                key: const Key('my-signature'),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: const Icon(
                Icons.chevron_right_rounded,
                key: Key('my-edit-profile'),
              ),
              onTap: onOpenProfile,
            ),
            const SizedBox(height: 12),
            LayoutBuilder(
              builder: (context, c) {
                if (c.maxWidth < 300 * scale) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      shortcuts[0],
                      const SizedBox(height: 10),
                      shortcuts[1],
                    ],
                  );
                }
                return IntrinsicHeight(
                  child: Row(
                    key: const Key('my-shortcuts'),
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(child: shortcuts[0]),
                      const SizedBox(width: 10),
                      Expanded(child: shortcuts[1]),
                    ],
                  ),
                );
              },
            ),
            const SizedBox(height: 14),
            JyGroup(
              key: const Key('my-settings-group'),
              children: [
                _Entry(
                  key: const Key('my-open-appearance'),
                  icon: Icons.palette_outlined,
                  title: '外观',
                  value: JyPalette.effectivePreset(
                    Theme.of(context).brightness,
                    model.palettePreset,
                  ).label,
                  onTap: onOpenAppearance,
                ),
                _Entry(
                  key: const Key('my-open-notifications'),
                  icon: Icons.notifications_none_rounded,
                  title: '通知与提醒',
                  onTap: onOpenNotifications,
                ),
                _Entry(
                  key: const Key('my-open-privacy'),
                  icon: Icons.shield_outlined,
                  title: '隐私与设备',
                  onTap: onOpenPrivacy,
                ),
              ],
            ),
            const SizedBox(height: 14),
            JyGroup(
              key: const Key('my-library-group'),
              children: [
                _Entry(
                  key: const Key('my-open-contacts'),
                  icon: Icons.people_outline,
                  title: '联系人',
                  onTap: onOpenContacts,
                ),
                _Entry(
                  key: const Key('my-open-inbox'),
                  icon: Icons.inbox_outlined,
                  title: '收件箱',
                  onTap: onOpenInbox,
                ),
                _Entry(
                  key: const Key('my-open-favorites'),
                  icon: Icons.bookmark_outline,
                  title: '我的收藏',
                  value: onOpenFavorites == null ? '连接宿主后可用' : null,
                  onTap: onOpenFavorites,
                ),
                _Entry(
                  key: const Key('my-open-world'),
                  icon: Icons.public_rounded,
                  title: '我的世界',
                  onTap: onOpenWorld,
                ),
              ],
            ),
            const SizedBox(height: 14),
            JyGroup(
              children: [
                _Entry(
                  key: const Key('my-open-settings'),
                  icon: Icons.tune_rounded,
                  title: '完整设置',
                  value: '模型、声音、插件与备份',
                  onTap: onOpenSettings,
                ),
              ],
            ),
            if (!model.authenticated || !model.online)
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 8,
                  vertical: 14,
                ),
                child: Text(
                  model.authenticated ? '当前离线，部分功能只能查看本机缓存。' : '连接宿主后可同步伙伴与记忆。',
                  key: const Key('my-status-note'),
                  style: text.bodySmall?.copyWith(color: p.text2),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _Shortcut extends StatelessWidget {
  const _Shortcut({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.featured = false,
  });
  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;
  final bool featured;

  @override
  Widget build(BuildContext context) {
    final p = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    return Material(
      color: featured ? Color.lerp(p.slab, p.signalSoft, .43) : p.slab,
      borderRadius: BorderRadius.circular(22),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(15),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(icon, color: p.signal),
              const SizedBox(height: 10),
              Text(title, style: text.titleMedium),
              const SizedBox(height: 4),
              Text(
                subtitle,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: text.bodySmall?.copyWith(color: p.text2),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Entry extends StatelessWidget {
  const _Entry({
    super.key,
    required this.icon,
    required this.title,
    this.value,
    required this.onTap,
  });
  final IconData icon;
  final String title;
  final String? value;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final p = JyPalette.of(context);
    final style = Theme.of(context).textTheme;
    return InkWell(
      onTap: onTap,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 58),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          child: Row(
            children: [
              Icon(icon, size: 22, color: onTap == null ? p.text2 : p.signal),
              const SizedBox(width: 12),
              Expanded(child: Text(title, style: style.bodyLarge)),
              if (value != null) ...[
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    value!,
                    textAlign: TextAlign.end,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: style.bodySmall?.copyWith(color: p.text2),
                  ),
                ),
              ],
              const SizedBox(width: 5),
              if (onTap != null)
                Icon(Icons.chevron_right_rounded, size: 20, color: p.text2),
            ],
          ),
        ),
      ),
    );
  }
}
