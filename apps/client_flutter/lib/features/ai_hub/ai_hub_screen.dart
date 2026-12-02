import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:material_ui/material_ui.dart';

import '../../app/android_private_ai_route.dart';
import '../../app/runtime.dart';
import '../../app/shell_view_model.dart';
import '../../app/status_panel.dart';
import '../../ui/ui.dart';
import '../settings/ai_config_route.dart';
import '../world/live2d_avatar_card.dart';
import '../world/live2d_kept_models.dart';

/// The AI page: the owner's own AIs, their avatar preview and the two ways to
/// talk to them.
///
/// It is the second primary destination of the shell, so it owns no AppBar or
/// bottom navigation. The page performs no host request of its own: rows are
/// wired to the shell's existing `loadOwnAi`/`createOwnAi`/`removeOwnAi` and
/// to the same Android private-chat route and AI configuration editor that
/// Settings used before the move. Every write is refused after a lock, logout,
/// account switch or session reset, and a failed refresh stays on this page.
class AiHubScreen extends StatefulWidget {
  const AiHubScreen({
    super.key,
    required this.model,
    this.onOpenOwnAiChat,
    this.checkingOwnAiAccount,
    this.avatarRevision = 0,
    this.onOpenWorld,
  });

  final ShellViewModel model;

  /// Opens the canonical owner↔own-AI conversation in the chat destination.
  /// Null hides that shortcut; the Android private-chat row stays available.
  final Future<void> Function(BuildContext, String)? onOpenOwnAiChat;

  /// The AI whose chat entry is being checked by the shell, if any.
  final String? checkingOwnAiAccount;

  /// Bumped when the World page enables another Live2D model.
  final int avatarRevision;

  /// Switches the shell to the World destination. Null hides that action.
  final VoidCallback? onOpenWorld;

  @override
  State<AiHubScreen> createState() => _AiHubScreenState();
}

class _AiHubScreenState extends State<AiHubScreen> {
  ShellViewModel get model => widget.model;
  late final _session = model.ownAiSessionContext;
  late final _owner = model.connectedAccountId;
  bool _lost = false;
  bool _refreshing = false;
  String? _refreshError;

  bool get _android => defaultTargetPlatform == TargetPlatform.android;

  bool get _current =>
      !_lost &&
      model.authenticated &&
      !model.locked &&
      model.connectedAccountId == _owner &&
      model.ownAiSessionContext == _session;

  @override
  void initState() {
    super.initState();
    _lost = !_current;
    model.addListener(_sessionChanged);
  }

  @override
  void dispose() {
    model.removeListener(_sessionChanged);
    super.dispose();
  }

  void _sessionChanged() {
    if (!_lost && !_current) setState(() => _lost = true);
  }

  bool _canWrite(Object? interaction) =>
      mounted &&
      _current &&
      model.online &&
      !model.busy &&
      interaction != null &&
      identical(model.ownAiDirectContext, interaction);

  /// Session-wide list writes (refresh, create, remove) need the same live
  /// session as the Android directory, but not a rendered interaction epoch:
  /// those actions reload the list themselves instead of acting on one row.
  bool get _canManage => mounted && _current && model.online && !model.busy;

  bool _sameAi(ShellOwnedAi ai) => model.ownAiAccounts.any(
    (row) =>
        row.accountId == ai.accountId &&
        row.displayName == ai.displayName &&
        row.disabled == ai.disabled,
  );

  /// Refreshes from this page and keeps the outcome on it: the shell's error
  /// banner sits under the content and cannot be seen while it covers it.
  Future<void> _refresh() async {
    if (_refreshing || !_canManage) return;
    setState(() {
      _refreshing = true;
      _refreshError = null;
    });
    try {
      await model.loadOwnAi();
    } finally {
      if (mounted) {
        setState(() {
          _refreshing = false;
          _refreshError = _current ? model.error : null;
        });
      }
    }
  }

  /// Hides a failed refresh. The same text also waits in the shell's banner
  /// under this page, so it is cleared there too unless a newer error replaced
  /// it.
  void _dismissRefreshError() {
    final shown = _refreshError;
    setState(() => _refreshError = null);
    if (shown != null && model.error == shown) model.clearError();
  }

  Future<void> _confirmRemove(ShellOwnedAi ai) async {
    bool current() => _canManage && _sameAi(ai);
    if (!current()) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => ListenableBuilder(
        listenable: model,
        builder: (_, _) => !current()
            ? _expired(dialogContext)
            : AlertDialog(
                title: const Text('移除这个 AI？'),
                content: Text(
                  '将从“我的 AI”移除「${ai.displayName}」并停止使用。'
                  '不会删除服务器上已有的聊天记录或其他历史；此操作不可撤销。',
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(dialogContext, false),
                    child: const Text('取消'),
                  ),
                  FilledButton(
                    key: const Key('android-ai-remove-confirm'),
                    style: FilledButton.styleFrom(
                      backgroundColor: Theme.of(
                        dialogContext,
                      ).colorScheme.error,
                      foregroundColor: Theme.of(
                        dialogContext,
                      ).colorScheme.onError,
                    ),
                    onPressed: () => Navigator.pop(dialogContext, true),
                    child: const Text('确认移除'),
                  ),
                ],
              ),
      ),
    );
    if (confirmed != true || !current()) return;
    await model.removeOwnAi(ai.accountId);
    _showError();
  }

  Future<void> _create() async {
    if (!_canManage) return;
    await showDialog<void>(
      context: context,
      builder: (_) => _CreateOwnAiDialog(model: model),
    );
  }

  void _showError() {
    if (mounted && _current && model.error != null) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(model.error!)));
    }
  }

  Widget _expired(BuildContext dialogContext) => AlertDialog(
    title: const Text('此操作已失效'),
    content: const Text('请返回列表后重新操作。'),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(dialogContext),
        child: const Text('关闭'),
      ),
    ],
  );

  /// Why host-backed rows cannot be used right now, or null when they can.
  String? _hostReason(Object? interaction) {
    if (!model.online) return '需要连接宿主';
    if (model.busy) return '请等当前操作完成';
    if (interaction == null) return '暂时无法使用';
    return null;
  }

  /// Pushes the existing Android private-chat route for [ai].
  void _openPrivateChat(ShellOwnedAi ai, Object interaction) {
    final shell = model;
    if (shell is! ClientRuntime ||
        !shell.authenticated ||
        shell.locked ||
        !identical(shell.ownAiDirectContext, interaction) ||
        !shell.ownAiAccounts.any(
          (row) => row.accountId == ai.accountId && !row.disabled,
        )) {
      return;
    }
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => AndroidPrivateAiRoute(
          runtime: shell,
          ai: ai,
          interaction: interaction,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    return ListenableBuilder(
      listenable: model,
      builder: (_, _) {
        if (!_current) {
          return const StatusPanel(
            key: Key('ai-hub-session-lost'),
            fill: true,
            icon: Icons.lock_outline,
            title: '账号或解锁状态已变更，请返回后重新打开。',
          );
        }
        final interaction = model.ownAiDirectContext;
        final canManage = _canManage;
        final canWrite = _canWrite(interaction);
        final hostReason = _hostReason(interaction);
        final empty = model.ownAiAccounts.isEmpty;
        return ListView(
          padding: const EdgeInsets.fromLTRB(
            JySpace.pageNarrow,
            JySpace.sm,
            JySpace.pageNarrow,
            JySpace.xxl,
          ),
          children: [
            const JySectionHeader(title: '形象预览'),
            if (_android)
              Live2DAvatarCard(
                key: const Key('ai-hub-preview'),
                openStore: openDeviceLive2DStore,
                supported: true,
                revision: widget.avatarRevision,
                vrmFallback: true,
                onOpenWorld: widget.onOpenWorld,
              )
            else
              JySlab(
                key: const Key('ai-hub-preview-unavailable'),
                tone: JyTone.raised,
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    ExcludeSemantics(
                      child: JyPresenceOrb(
                        size: 40,
                        state: model.online
                            ? JyPresence.idle
                            : JyPresence.offline,
                      ),
                    ),
                    const SizedBox(width: JySpace.md),
                    Expanded(
                      child: Text(
                        '形象预览在 Android 客户端可用；'
                        '你仍可在这里管理 AI，或去世界页设置本机形象。',
                        style: Theme.of(
                          context,
                        ).textTheme.bodyMedium?.copyWith(color: palette.text2),
                      ),
                    ),
                  ],
                ),
              ),
            if (_android)
              Padding(
                padding: const EdgeInsets.only(
                  top: JySpace.sm,
                  left: JySpace.xs,
                ),
                child: Text(
                  '形象来自本机已启用的 Live2D 模型；未启用时可去世界页设置。',
                  style: Theme.of(
                    context,
                  ).textTheme.bodySmall?.copyWith(color: palette.text3),
                ),
              ),
            JySectionHeader(
              title: '我的 AI',
            ),
            Padding(
              padding: const EdgeInsets.only(bottom: JySpace.sm),
              child: Text(
                '预览形象、私聊、调整模型与人格，都在这里。',
                style: Theme.of(
                  context,
                ).textTheme.bodySmall?.copyWith(color: palette.text3),
              ),
            ),
            Wrap(
              spacing: JySpace.sm,
              runSpacing: JySpace.sm,
              children: [
                OutlinedButton.icon(
                  key: const Key('own-ai-refresh'),
                  onPressed: canManage && !_refreshing
                      ? _refresh
                      : null,
                  icon: _refreshing
                      ? const SizedBox.square(
                          dimension: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.refresh),
                  label: Text(_refreshing ? '正在刷新…' : '刷新'),
                ),
                FilledButton.icon(
                  key: const Key('own-ai-create'),
                  onPressed: canManage ? _create : null,
                  icon: const Icon(Icons.add),
                  label: const Text('创建 AI 账户'),
                ),
              ],
            ),
            if (!model.online)
              const _InlineNote(
                key: Key('ai-hub-offline'),
                icon: Icons.cloud_off_outlined,
                text: '宿主未连接：已缓存的 AI 仍可查看；创建、设置与移除需要联网。',
              ),
            if (_refreshError case final error?)
              StatusPanel(
                key: const Key('ai-hub-error'),
                tone: StatusTone.error,
                icon: Icons.error_outline,
                title: '没能刷新我的 AI',
                detail: error,
                action: Wrap(
                  spacing: JySpace.sm,
                  runSpacing: JySpace.sm,
                  alignment: WrapAlignment.center,
                  children: [
                    OutlinedButton(
                      key: const Key('ai-hub-retry'),
                      onPressed: canManage && !_refreshing
                          ? _refresh
                          : null,
                      child: const Text('重试'),
                    ),
                    TextButton(
                      key: const Key('ai-hub-error-dismiss'),
                      onPressed: _dismissRefreshError,
                      child: const Text('关闭'),
                    ),
                  ],
                ),
              ),
            if (model.ownAiNotice case final notice?)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: JySpace.sm),
                child: SelectableText(
                  notice,
                  style: Theme.of(
                    context,
                  ).textTheme.bodySmall?.copyWith(color: palette.text2),
                ),
              ),
            if (empty && _refreshError == null)
              model.ownAiLoaded
                  ? StatusPanel(
                      key: const Key('ai-hub-empty'),
                      icon: Icons.smart_toy_outlined,
                      title: '你还没有 AI 账户',
                      detail: '创建后，可以在这里与它私聊，或管理它的模型与人格。',
                      action: FilledButton.icon(
                        key: const Key('ai-hub-empty-create'),
                        onPressed: canManage ? _create : null,
                        icon: const Icon(Icons.add),
                        label: const Text('创建 AI 账户'),
                      ),
                    )
                  : StatusPanel(
                      key: const Key('ai-hub-unloaded'),
                      tone: model.online
                          ? StatusTone.empty
                          : StatusTone.offline,
                      icon: Icons.cloud_download_outlined,
                      title: '尚未读取 AI 列表',
                      detail: model.online
                          ? '点“刷新”，从宿主读取。'
                          : '连接宿主后，点“刷新”读取。',
                      action: OutlinedButton(
                        key: const Key('ai-hub-unloaded-refresh'),
                        onPressed: canManage && !_refreshing
                            ? _refresh
                            : null,
                        child: const Text('刷新'),
                      ),
                    ),
            for (final ai in model.ownAiAccounts)
              Padding(
                padding: const EdgeInsets.only(top: JySpace.sm),
                child: _AiRow(
                  model: model,
                  ai: ai,
                  android: _android,
                  canManage: canManage,
                  canWrite: canWrite,
                  hostReason: hostReason,
                  chatAvailable:
                      interaction != null &&
                      !model.busy &&
                      !ai.disabled &&
                      _android,
                  interaction: interaction,
                  checkingAccount: widget.checkingOwnAiAccount,
                  onOpenChat:
                      widget.onOpenOwnAiChat == null
                          ? null
                          : (context, id) => widget.onOpenOwnAiChat!(
                              context,
                              id,
                            ),
                  onOpenPrivateChat: _openPrivateChat,
                  onOpenConfig: () => openAiConfigEditor(
                    context,
                    model,
                    androidAi: _android ? ai : null,
                    renderedInteraction: interaction,
                  ),
                  onRemove: () => _confirmRemove(ai),
                ),
              ),
          ],
        );
      },
    );
  }
}

/// One owned AI on the page: name, account id, private chat, configuration,
/// removal and the existing private-chat authorization controls.
class _AiRow extends StatelessWidget {
  const _AiRow({
    required this.model,
    required this.ai,
    required this.android,
    required this.canManage,
    required this.canWrite,
    required this.hostReason,
    required this.chatAvailable,
    required this.interaction,
    required this.checkingAccount,
    required this.onOpenChat,
    required this.onOpenPrivateChat,
    required this.onOpenConfig,
    required this.onRemove,
  });

  final ShellViewModel model;
  final ShellOwnedAi ai;
  final bool android;
  final bool canManage;
  final bool canWrite;
  final String? hostReason;
  final bool chatAvailable;
  final Object? interaction;
  final String? checkingAccount;
  final Future<void> Function(BuildContext, String)? onOpenChat;
  final void Function(ShellOwnedAi, Object) onOpenPrivateChat;
  final VoidCallback onOpenConfig;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final hostReason = this.hostReason;
    return JySlab(
      key: Key('android-ai-row-${ai.accountId}'),
      padding: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ListTile(
            leading: JyAvatar(label: ai.displayName, kind: JyAvatarKind.ai),
            title: Text(
              ai.displayName,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: text.titleMedium?.copyWith(color: palette.text1),
            ),
            subtitle: Text(
              ai.disabled ? '已停用' : ai.accountId,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: text.bodySmall?.copyWith(
                color: palette.text3,
                fontFeatures: JyTypography.tabularFigures,
              ),
            ),
          ),
          if (!ai.disabled) ...[
            if (android)
              ListTile(
                key: Key('android-ai-open-chat-${ai.accountId}'),
                leading: const Icon(Icons.forum_outlined),
                trailing: const Icon(Icons.chevron_right),
                title: const Text('私聊我的 AI'),
                subtitle: Text(
                  chatAvailable
                      ? '直连模型服务；设置好后，宿主离线也能用'
                      : model.busy
                      ? '请等当前操作完成'
                      : '暂时无法打开',
                ),
                enabled: chatAvailable && interaction != null,
                onTap: chatAvailable && interaction != null
                    ? () => onOpenPrivateChat(ai, interaction!)
                    : null,
              ),
            ListTile(
              key: Key('android-ai-open-config-${ai.accountId}'),
              leading: const Icon(Icons.tune_outlined),
              trailing: const Icon(Icons.chevron_right),
              title: const Text('模型、人格与活人感'),
              subtitle: Text(hostReason ?? '读取和修改宿主上保存的配置'),
              enabled: canWrite,
              onTap: canWrite ? onOpenConfig : null,
            ),
          ] else
            Padding(
              padding: const EdgeInsets.fromLTRB(
                JySpace.lg,
                0,
                JySpace.lg,
                JySpace.sm,
              ),
              child: Text(
                '已停用：在“模型、人格与活人感”里重新启用后才能私聊。',
                style: text.bodySmall?.copyWith(color: palette.text3),
              ),
            ),
          ListTile(
            key: Key('android-ai-remove-${ai.accountId}'),
            leading: Icon(Icons.delete_outline, color: palette.danger),
            title: Text(
              '从我的 AI 移除',
              style: text.bodyLarge?.copyWith(color: palette.danger),
            ),
            subtitle: const Text('停止使用；不删除已有聊天或共享历史'),
            enabled: canManage,
            onTap: canManage ? onRemove : null,
          ),
          if (!ai.disabled) ...[
            Divider(height: 1, color: palette.hairline),
          ],
          _OwnAiConsentControls(
            model: model,
            ai: ai,
            interaction: interaction,
            checkingAccount: checkingAccount,
            onOpenChat: onOpenChat,
          ),
        ],
      ),
    );
  }
}

/// The existing private-chat authorization state and its two explicit writes.
class _OwnAiConsentControls extends StatelessWidget {
  const _OwnAiConsentControls({
    required this.model,
    required this.ai,
    required this.interaction,
    required this.checkingAccount,
    required this.onOpenChat,
  });

  final ShellViewModel model;
  final ShellOwnedAi ai;
  final Object? interaction;
  final String? checkingAccount;
  final Future<void> Function(BuildContext, String)? onOpenChat;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final state = model.ownAiDirectState(ai.accountId);
    final checking = checkingAccount == ai.accountId;
    final anyChecking = checkingAccount != null;
    final available =
        model.authenticated &&
        model.online &&
        !model.locked &&
        !model.busy &&
        !ai.disabled;
    final ready =
        state.phase == ShellOwnAiDirectPhase.ready &&
        state.profileId != null &&
        state.profileId!.isNotEmpty &&
        state.revision != null &&
        state.enabled != null &&
        model.ownAiDirectContext != null;
    final status = switch (state.phase) {
      ShellOwnAiDirectPhase.unknown => '私聊授权：尚未确认，请刷新状态。',
      ShellOwnAiDirectPhase.loading => '私聊授权：正在读取状态…',
      ShellOwnAiDirectPhase.uncertain => '私聊授权：结果未确认，请刷新状态，不会自动重试。',
      ShellOwnAiDirectPhase.ready =>
        ready ? (state.enabled! ? '私聊授权：已开启' : '私聊授权：已关闭') : '私聊授权：尚未确认，请刷新状态。',
    };
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        JySpace.lg,
        JySpace.sm,
        JySpace.lg,
        JySpace.md,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            status,
            style: Theme.of(
              context,
            ).textTheme.bodySmall?.copyWith(color: palette.text2),
          ),
          if (state.notice != null)
            Text(
              state.notice!,
              style: Theme.of(
                context,
              ).textTheme.bodySmall?.copyWith(color: palette.text3),
            ),
          Wrap(
            spacing: JySpace.sm,
            runSpacing: JySpace.xs,
            children: [
              TextButton(
                key: Key('own-ai-direct-refresh-${ai.accountId}'),
                onPressed:
                    available && state.phase != ShellOwnAiDirectPhase.loading
                    ? () => model.loadOwnAiDirectConsent(ai.accountId)
                    : null,
                child: const Text('刷新授权状态'),
              ),
              if (ready)
                TextButton(
                  key: Key('own-ai-direct-toggle-${ai.accountId}'),
                  onPressed: available
                      ? () => showDialog<void>(
                          context: context,
                          barrierDismissible: false,
                          builder: (_) => _OwnAiDirectDialog(
                            model: model,
                            ai: ai,
                            state: state,
                          ),
                        )
                      : null,
                  child: Text(state.enabled! ? '撤销私聊授权' : '授权主人私聊'),
                ),
              if (ready &&
                  state.enabled == true &&
                  state.conversationId?.isNotEmpty == true &&
                  onOpenChat != null)
                TextButton(
                  key: Key('own-ai-direct-chat-${ai.accountId}'),
                  onPressed: available && !anyChecking
                      ? () => onOpenChat!(context, ai.accountId)
                      : null,
                  child: Text(checking ? '正在核对私聊…' : '打开私聊'),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

/// A one-line explanation that stays in the list flow, for a condition that
/// limits some rows without replacing the whole page.
class _InlineNote extends StatelessWidget {
  const _InlineNote({super.key, required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final color = theme.colorScheme.onSurfaceVariant;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: JySpace.sm),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 20, color: color),
          const SizedBox(width: JySpace.sm),
          Expanded(
            child: Text(
              text,
              style: theme.textTheme.bodyMedium?.copyWith(color: color),
            ),
          ),
        ],
      ),
    );
  }
}

/// Moves the moved-from-Settings dialog verbatim, keeping its two keys.
class _CreateOwnAiDialog extends StatefulWidget {
  const _CreateOwnAiDialog({required this.model});
  final ShellViewModel model;
  @override
  State<_CreateOwnAiDialog> createState() => _CreateOwnAiDialogState();
}

class _CreateOwnAiDialogState extends State<_CreateOwnAiDialog> {
  final input = TextEditingController();
  final form = GlobalKey<FormState>();
  late final String? account;
  late final Object? sessionContext;
  bool invalidated = false, saving = false;
  @override
  void initState() {
    super.initState();
    account = widget.model.connectedAccountId;
    sessionContext = widget.model.ownAiSessionContext;
  }

  @override
  void dispose() {
    input.dispose();
    super.dispose();
  }

  Future<void> submit() async {
    final model = widget.model;
    if (invalidated ||
        saving ||
        model.busy ||
        model.ownAiSessionContext != sessionContext ||
        !model.authenticated ||
        model.locked ||
        !model.online ||
        form.currentState?.validate() != true) {
      return;
    }
    setState(() => saving = true);
    await model.createOwnAi(input.text);
    if (!mounted || invalidated) return;
    final creationConfirmed = model.ownAiNotice?.contains('AI账户已创建：') == true;
    if (creationConfirmed ||
        (model.error == null && model.authenticated && !model.locked)) {
      Navigator.of(context).pop();
    } else {
      setState(() => saving = false);
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.model,
    builder: (context, _) {
      final model = widget.model;
      if (!model.authenticated ||
          model.locked ||
          model.connectedAccountId != account ||
          model.ownAiSessionContext != sessionContext) {
        invalidated = true;
      }
      if (invalidated) {
        return AlertDialog(
          title: const Text('登录已变化或应用已锁定'),
          content: const Text('已隐藏输入，请关闭后重新操作。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('关闭'),
            ),
          ],
        );
      }
      return PopScope(
        canPop: !saving,
        child: AlertDialog(
          title: const Text('创建 AI 账户'),
          content: SingleChildScrollView(
            child: Form(
              key: form,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text('仅创建当前账号拥有的独立 AI 账户，不自动开启回复。'),
                  TextFormField(
                    key: const Key('own-ai-name'),
                    controller: input,
                    autofocus: true,
                    enabled: !saving && model.online,
                    decoration: const InputDecoration(labelText: '显示名称'),
                    validator: (value) =>
                        value == null ||
                            value.trim().isEmpty ||
                            value.length > 100
                        ? '请输入1–100个字符'
                        : null,
                    onFieldSubmitted: (_) => submit(),
                  ),
                  if (model.error != null)
                    Text(
                      model.error!,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  if (saving) const LinearProgressIndicator(),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: saving ? null : () => Navigator.of(context).pop(),
              child: const Text('取消'),
            ),
            FilledButton(
              key: const Key('own-ai-confirm'),
              onPressed: !saving && !model.busy && model.online ? submit : null,
              child: const Text('创建'),
            ),
          ],
        ),
      );
    },
  );
}

/// The existing explicit private-chat authorization confirmation, unchanged
/// apart from its new host page.
class _OwnAiDirectDialog extends StatefulWidget {
  const _OwnAiDirectDialog({
    required this.model,
    required this.ai,
    required this.state,
  });
  final ShellViewModel model;
  final ShellOwnedAi ai;
  final ShellOwnAiDirectState state;
  @override
  State<_OwnAiDirectDialog> createState() => _OwnAiDirectDialogState();
}

class _OwnAiDirectDialogState extends State<_OwnAiDirectDialog> {
  late final String? owner;
  late final Object? interaction;
  late final Object? session;
  late final String profile;
  late final int revision;
  late final bool enable;
  bool invalidated = false, saving = false, submitted = false;
  bool confirmed = false;

  @override
  void initState() {
    super.initState();
    owner = widget.model.connectedAccountId;
    interaction = widget.model.ownAiDirectContext;
    session = widget.model.ownAiSessionContext;
    profile = widget.state.profileId!;
    revision = widget.state.revision!;
    enable = !widget.state.enabled!;
    widget.model.addListener(changed);
  }

  @override
  void dispose() {
    widget.model.removeListener(changed);
    super.dispose();
  }

  bool identityValid() {
    final model = widget.model;
    final matching = model.ownAiAccounts.where(
      (row) =>
          row.accountId == widget.ai.accountId &&
          row.displayName == widget.ai.displayName &&
          row.disabled == widget.ai.disabled &&
          !row.disabled,
    );
    return model.authenticated &&
        !model.locked &&
        owner != null &&
        model.connectedAccountId == owner &&
        interaction != null &&
        model.ownAiSessionContext == session &&
        (submitted || model.ownAiDirectContext == interaction) &&
        matching.length == 1;
  }

  void changed() {
    // Listener latches even a lock/unlock cycle that happens before next frame.
    if (!identityValid()) invalidated = true;
    final state = widget.model.ownAiDirectState(widget.ai.accountId);
    if (!submitted &&
        (state.phase != ShellOwnAiDirectPhase.ready ||
            state.profileId != profile ||
            state.revision != revision ||
            state.enabled != !enable)) {
      invalidated = true;
    }
    if (mounted) setState(() {});
  }

  Future<void> submit() async {
    final model = widget.model;
    if (invalidated ||
        submitted ||
        saving ||
        !identityValid() ||
        !model.online ||
        model.busy) {
      return;
    }
    final current = model.ownAiDirectState(widget.ai.accountId);
    if (current.phase != ShellOwnAiDirectPhase.ready ||
        current.profileId != profile ||
        current.revision != revision ||
        current.enabled != !enable) {
      setState(() => invalidated = true);
      return;
    }
    setState(() {
      submitted = true;
      saving = true;
    });
    try {
      await model.setOwnAiDirectConsent(
        widget.ai.accountId,
        profileId: profile,
        expectedRevision: revision,
        enabled: enable,
        interactionContext: interaction!,
      );
    } catch (_) {
      // Result is uncertain; never resubmit this confirmation or expose details.
    }
    if (!mounted) return;
    if (!identityValid()) invalidated = true;
    final result = model.ownAiDirectState(widget.ai.accountId);
    confirmed =
        !invalidated &&
        model.error == null &&
        result.phase == ShellOwnAiDirectPhase.ready &&
        result.profileId == profile &&
        result.enabled == enable &&
        result.revision != null &&
        result.revision == revision + 1;
    if (confirmed) {
      Navigator.of(context).pop();
      return;
    }
    setState(() => saving = false);
  }

  @override
  Widget build(BuildContext context) {
    final model = widget.model;
    if (!identityValid()) invalidated = true;
    if (invalidated) {
      return AlertDialog(
        title: const Text('授权操作已失效'),
        content: const Text('登录、授权上下文已变化或应用已锁定。已隐藏详情，请关闭后重新操作。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('关闭'),
          ),
        ],
      );
    }
    return PopScope(
      canPop: !saving,
      child: AlertDialog(
        title: Text(enable ? '确认授权主人私聊' : '确认撤销私聊授权'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(widget.ai.displayName),
              Text('AI账户：${widget.ai.accountId}'),
              Text('档案：$profile · 版本：$revision'),
              const SizedBox(height: JySpace.sm),
              Text(
                enable
                    ? '仅在你主动发送时，把当前单条文本与已保存的人格发送给宿主已配置的模型。'
                          '不包含群聊、历史、记忆。开启后可刷新会话列表查看私聊；回复仍需宿主模型配置。授权不会自动发送消息、配置模型或跳转会话。'
                    : '撤销后不再允许本授权的后续回复；保留已有历史。不会自动发送消息。',
              ),
              if (submitted && !saving && !confirmed)
                const Text('结果未确认或授权版本已变化，请关闭后刷新状态；不会自动重试。'),
              if (saving)
                const Padding(
                  padding: EdgeInsets.only(top: JySpace.sm),
                  child: LinearProgressIndicator(),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: saving ? null : () => Navigator.of(context).pop(),
            child: Text(submitted ? '关闭' : '取消'),
          ),
          if (!submitted || saving)
            TextButton(
              key: const Key('own-ai-direct-confirm'),
              onPressed: !submitted && !saving && !model.busy && model.online
                  ? submit
                  : null,
              child: Text(enable ? '确认授权' : '确认撤销'),
            ),
        ],
      ),
    );
  }
}
