import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../../app/runtime.dart';
import '../../app/shell_view_model.dart';
import '../../app/status_panel.dart';
import '../../net/mood_api.dart';
import '../../ui/jy_palette.dart';
import '../../ui/jy_presence.dart';
import '../../ui/jy_surfaces.dart';
import '../../ui/jy_tokens.dart';
import '../../ui/jy_typography.dart';
import '../favorites/favorites_screen.dart';
import '../group_tools/group_tools_hub.dart';
import '../sticky/sticky_chat_banner.dart';
import '../plugins/plugin_controller.dart';
import '../plugins/plugin_message_card.dart';
import '../plugins/plugin_slot_view.dart';
import 'chat_mood_strip.dart';
import 'chat_pins_dialog.dart';
import 'flash_photo_view.dart';
import 'message_favorite_action.dart';
import 'message_operations_ui.dart';
import 'scheduled_messages_dialog.dart';
import 'voice_message_playback.dart';
import 'voice_recorder_control.dart';
import 'voice_transcription_control.dart';

class ConversationList extends StatelessWidget {
  const ConversationList({
    super.key,
    required this.model,
    required this.onSelected,
  });
  final ShellViewModel model;
  final ValueChanged<String> onSelected;
  Future<void> create(BuildContext context) async {
    final before = model.selectedConversationId;
    await showDialog<void>(
      context: context,
      builder: (_) => _GroupActionDialog(model: model),
    );
    final selected = model.selectedConversationId;
    if (context.mounted &&
        selected != null &&
        selected != before &&
        model.error == null) {
      onSelected(selected);
    }
  }

  @override
  Widget build(BuildContext context) => Column(
    children: [
      // One compact action row (pages/conversations.md section 2); it wraps
      // on small screens and large text instead of scrolling sideways.
      Padding(
        padding: const EdgeInsets.fromLTRB(
          JySpace.lg,
          JySpace.md,
          JySpace.lg,
          JySpace.sm,
        ),
        child: Align(
          alignment: AlignmentDirectional.centerStart,
          child: Wrap(
            spacing: JySpace.sm,
            runSpacing: JySpace.sm,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              FilledButton.icon(
                key: const Key('create-group'),
                onPressed:
                    model.authenticated &&
                        model.online &&
                        !model.locked &&
                        !model.busy
                    ? () => create(context)
                    : null,
                icon: const Icon(Icons.group_add_outlined),
                label: const Text('创建群聊'),
              ),
              TextButton.icon(
                key: const Key('refresh-conversations'),
                onPressed: model.authenticated && !model.locked && !model.busy
                    ? model.refreshConversations
                    : null,
                icon: const Icon(Icons.refresh_rounded),
                label: const Text('刷新会话'),
              ),
              if (FavoritesScreen.canOpen(model))
                TextButton.icon(
                  key: const Key('open-favorites'),
                  onPressed: () => FavoritesScreen.open(context, model),
                  icon: const Icon(Icons.bookmark_border_rounded),
                  label: const Text('我的收藏'),
                ),
            ],
          ),
        ),
      ),
      Expanded(
        child: model.conversations.isEmpty
            ? _ConversationsStatus(model: model)
            : ListView(
                padding: const EdgeInsets.symmetric(
                  horizontal: JySpace.sm,
                  vertical: JySpace.xs,
                ),
                children: [
                  for (final conversation in model.conversations)
                    _ConversationRow(
                      conversation: conversation,
                      selected: model.selectedConversationId == conversation.id,
                      onTap: model.busy
                          ? null
                          : () => onSelected(conversation.id),
                    ),
                ],
              ),
      ),
    ],
  );
}

/// One conversation: a 44dp avatar (two stacked discs for a group), the
/// title, a one-line preview, and the time above the unread badge. The
/// selected row gets a signalSoft fill and a 3dp signal bar on its leading
/// edge, so the selection does not rely on colour alone.
class _ConversationRow extends StatelessWidget {
  const _ConversationRow({
    required this.conversation,
    required this.selected,
    required this.onTap,
  });
  final ShellConversation conversation;
  final bool selected;
  final VoidCallback? onTap;

  static String _timeLabel(DateTime at, DateTime now) {
    final local = at.toLocal();
    String two(int value) => value.toString().padLeft(2, '0');
    if (local.year == now.year &&
        local.month == now.month &&
        local.day == now.day) {
      return '${two(local.hour)}:${two(local.minute)}';
    }
    if (local.year == now.year) return '${local.month}/${local.day}';
    return '${local.year}/${local.month}/${local.day}';
  }

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final at = conversation.lastActivityAt;
    final unread = conversation.unread > 0;
    final shape = JyShapes.rounded(JyRadius.md);
    final tile = ListTile(
      key: ValueKey(conversation.id),
      selected: selected,
      minTileHeight: 64,
      shape: shape,
      selectedTileColor: palette.signalSoft,
      contentPadding: const EdgeInsetsDirectional.only(
        start: JySpace.md,
        end: JySpace.md,
      ),
      leading: JyAvatar(
        label: conversation.title.isEmpty
            ? '?'
            : conversation.title.characters.first,
        kind: conversation.kind == 'group'
            ? JyAvatarKind.group
            : JyAvatarKind.person,
      ),
      title: Text(
        conversation.title,
        style: text.titleMedium?.copyWith(
          color: selected ? palette.onSignalSoft : palette.text1,
          fontWeight: unread ? FontWeight.w700 : null,
        ),
      ),
      subtitle: Text(
        conversation.preview,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: text.bodyMedium?.copyWith(color: palette.text2),
      ),
      trailing: at == null && !unread
          ? null
          : Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.end,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (at != null)
                  Text(
                    _timeLabel(at, DateTime.now()),
                    style: text.labelSmall?.copyWith(
                      color: palette.text3,
                      fontFeatures: JyTypography.tabularFigures,
                    ),
                  ),
                if (at != null && unread) const SizedBox(height: JySpace.xs),
                if (unread) JyBadge(count: conversation.unread),
              ],
            ),
      onTap: onTap,
    );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Stack(
        children: [
          tile,
          if (selected)
            PositionedDirectional(
              start: 0,
              top: JySpace.md,
              bottom: JySpace.md,
              child: IgnorePointer(
                child: SizedBox(
                  width: 3,
                  child: DecoratedBox(
                    decoration: ShapeDecoration(
                      color: palette.signal,
                      shape: JyShapes.pill,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// Why the conversation list is empty, most specific cause first: not signed
/// in, offline, a failed read, then an account that simply has no chats yet.
class _ConversationsStatus extends StatelessWidget {
  const _ConversationsStatus({required this.model});
  final ShellViewModel model;

  @override
  Widget build(BuildContext context) {
    if (!model.authenticated) {
      return const StatusPanel(
        key: ValueKey('conversations-signed-out'),
        fill: true,
        tone: StatusTone.offline,
        icon: Icons.link_off,
        title: '尚未连接宿主',
        detail: '登录宿主后，这里会显示你的聊天。',
      );
    }
    if (!model.online) {
      return const StatusPanel(
        key: ValueKey('conversations-offline'),
        fill: true,
        tone: StatusTone.offline,
        icon: Icons.cloud_off_outlined,
        title: '暂时离线',
        detail: '恢复连接后，会显示你的聊天。',
      );
    }
    if (model.error != null) {
      return StatusPanel(
        key: const ValueKey('conversations-error'),
        fill: true,
        tone: StatusTone.error,
        icon: Icons.error_outline,
        title: '没有可显示的会话',
        detail: '出错原因见页面顶部的提示。可以重新读取，或稍后再试。',
        action: OutlinedButton(
          key: const Key('conversations-retry'),
          onPressed: model.locked || model.busy
              ? null
              : model.refreshConversations,
          child: const Text('重新读取'),
        ),
      );
    }
    return const StatusPanel(
      key: ValueKey('conversations-empty'),
      fill: true,
      icon: Icons.forum_outlined,
      title: '暂无会话',
      detail: '可以创建群聊，或等好友发来消息。',
    );
  }
}

class _GroupActionDialog extends StatefulWidget {
  const _GroupActionDialog({
    required this.model,
    this.groupId,
    this.mentionDraft,
  });
  final ShellViewModel model;
  final String? groupId;
  final String? mentionDraft;
  @override
  State<_GroupActionDialog> createState() => _GroupActionDialogState();
}

class _GroupActionDialogState extends State<_GroupActionDialog> {
  final input = TextEditingController();
  final form = GlobalKey<FormState>();
  bool submitting = false;
  String? failure;
  late final String? initialAccount;
  bool invalidated = false;
  bool get mentioning => widget.mentionDraft != null;
  bool get adding => widget.groupId != null && !mentioning;
  @override
  void initState() {
    super.initState();
    initialAccount = widget.model.connectedAccountId;
  }

  @override
  void dispose() {
    input.dispose();
    super.dispose();
  }

  Future<void> submit() async {
    final model = widget.model;
    if (invalidated ||
        submitting ||
        model.busy ||
        !model.authenticated ||
        model.locked ||
        (!mentioning && !model.online) ||
        form.currentState?.validate() != true) {
      return;
    }
    setState(() {
      submitting = true;
      failure = null;
    });
    if (mentioning) {
      await model.sendMentionedMessage(
        conversationId: widget.groupId!,
        expectedDraft: widget.mentionDraft!,
        aiAccountId: input.text.trim(),
      );
    } else if (adding) {
      await model.addGroupMember(widget.groupId!, input.text.trim());
    } else {
      await model.createGroup(input.text);
    }
    if (!mounted || invalidated) return;
    if (model.authenticated &&
        !model.locked &&
        model.error == null &&
        (adding || model.selectedConversationId != null)) {
      Navigator.of(context).pop();
    } else {
      setState(() {
        submitting = false;
        failure = model.error ?? '会话已变化，请重新操作';
      });
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.model,
    builder: (context, _) {
      final model = widget.model;
      if (!model.authenticated ||
          model.locked ||
          model.connectedAccountId != initialAccount ||
          (mentioning &&
              !submitting &&
              (model.selectedConversationId != widget.groupId ||
                  model.draft != widget.mentionDraft))) {
        invalidated = true;
      }
      if (invalidated) {
        return AlertDialog(
          title: const Text('会话已锁定或登录已变化'),
          content: const Text('已隐藏输入，请关闭后重新操作。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('关闭'),
            ),
          ],
        );
      }
      final permitted =
          model.authenticated && !model.locked && (mentioning || model.online);
      return PopScope(
        canPop: !submitting,
        child: AlertDialog(
          title: Text(
            mentioning
                ? '提及 AI 并发送本条消息'
                : adding
                ? '添加群成员'
                : '创建群聊',
          ),
          content: SingleChildScrollView(
            child: Form(
              key: form,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    mentioning
                        ? '输入已知 AI 账户 ID，仅本条消息提及。是否回复由宿主策略决定；不保证模型回复。'
                        : adding
                        ? '输入对方已知的账户 ID。仅群主可添加成员。'
                        : '先创建群聊，再单独添加已知账户 ID。',
                  ),
                  if (mentioning)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Text(
                        widget.mentionDraft!,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  const SizedBox(height: 16),
                  TextFormField(
                    key: Key(
                      mentioning
                          ? 'mention-ai-id'
                          : adding
                          ? 'member-account-id'
                          : 'group-name',
                    ),
                    controller: input,
                    autofocus: true,
                    enabled: permitted && !submitting,
                    decoration: InputDecoration(
                      labelText: mentioning
                          ? 'AI 账户 ID'
                          : adding
                          ? '账户 ID'
                          : '群名称',
                    ),
                    validator: (value) {
                      final text = value ?? '';
                      if (!adding && !mentioning) {
                        return text.trim().isEmpty || text.length > 100
                            ? '请输入1–100个字符的群名'
                            : null;
                      }
                      try {
                        AccountId.parse(text.trim());
                        return null;
                      } on FormatException {
                        return '请输入有效账户 ID';
                      }
                    },
                    onFieldSubmitted: (_) => submit(),
                  ),
                  if (!permitted) const Text('请解锁并重新连接宿主后操作。'),
                  if (failure != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 16),
                      child: Text(
                        failure!,
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.error,
                        ),
                      ),
                    ),
                  if (submitting)
                    const Padding(
                      padding: EdgeInsets.only(top: 16),
                      child: LinearProgressIndicator(),
                    ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: submitting ? null : () => Navigator.of(context).pop(),
              child: const Text('取消'),
            ),
            FilledButton(
              key: Key(
                mentioning
                    ? 'confirm-mention-message'
                    : adding
                    ? 'confirm-add-member'
                    : 'confirm-create-group',
              ),
              onPressed: permitted && !submitting && !model.busy
                  ? submit
                  : null,
              child: Text(
                mentioning
                    ? '确认提及并发送'
                    : adding
                    ? '添加'
                    : '创建',
              ),
            ),
          ],
        ),
      );
    },
  );
}

/// One chat header action, rendered inline when it fits and moved into the
/// "更多" menu on a narrow pane. [primary] marks entries that stay visible
/// when space is tight (群工具 / 语音通话).
class _ChatHeaderAction {
  const _ChatHeaderAction({
    required this.key,
    required this.tooltip,
    required this.icon,
    required this.onPressed,
    this.primary = false,
  });

  final Key key;
  final String tooltip;
  final IconData icon;
  final VoidCallback? onPressed;
  final bool primary;
}

class ChatPane extends StatefulWidget {
  const ChatPane({
    super.key,
    required this.model,
    this.onBack,
    this.openRevision = 0,
    this.avatar,
    this.stickyBinding,
    this.visible = true,
    this.onOpenVoiceCall,
    this.onOpenVoiceRoom,
    this.plugins,
  });
  final ShellViewModel model;
  final PluginController? plugins;
  final VoidCallback? onBack;
  final int openRevision;

  /// 阶段七：由 app 层接线。为 null 时不显示对应入口（未接线/平台不支持）。
  /// 通话入口只对 1:1 会话显示；语音房入口只对群会话显示。
  final Future<void> Function(BuildContext context, String conversationId)?
  onOpenVoiceCall;
  final Future<void> Function(BuildContext context, String conversationId)?
  onOpenVoiceRoom;

  /// Shown fixed (not scrolling) between the header and the messages; the
  /// shell passes the Live2D avatar card on Android.
  final Widget? avatar;

  /// Test/explicit binding for the canonical owner↔own-AI sticky banner. The
  /// production shell resolves the same binding from the runtime, never from a
  /// conversation title or a group chat.
  final StickyConversationBinding? stickyBinding;

  /// Whether the shell currently shows this pane. The real shell switches
  /// Settings and tabs by rebuilding an [Offstage] branch instead of pushing a
  /// route, so the pane's [ModalRoute] stays current and neither deactivate
  /// nor dispose runs when the chat leaves the screen.
  final bool visible;
  @override
  State<ChatPane> createState() => _ChatPaneState();
}

class _ChatPaneState extends State<ChatPane> {
  final composer = TextEditingController();

  /// Drives the reversed message list, whose offset zero is the newest edge.
  /// Without it a reversed list cannot follow a row inserted at that edge: the
  /// framework keeps the old visible content, so a send stays below the fold.
  final messageScroll = ScrollController();

  /// How close to the newest edge still counts as "following the chat".
  static const double _newestEdgeTolerance = 48;

  /// Identity of the list currently rendered; a new identity starts at offset 0.
  Object? _messageListScope;
  int _knownMessageCount = 0;
  String? _knownNewestMessageId;
  bool _messageListAtNewest = true;
  bool _revealScheduled = false;

  /// Set by a send from this pane. Kept until the appended row is rendered so
  /// the user's own message is revealed even from deep history.
  bool _revealAfterOwnSend = false;
  bool _ownSendFinished = false;

  ModalRoute<dynamic>? _voiceRoute;
  bool _paneActive = true;
  late bool _paneVisible = widget.visible;
  int _favoriteViewRevision = 0;
  int _stickyBannerRevision = 0;
  List<Listenable> _navigationChanges = const [];
  bool _favoriteViewRefreshQueued = false;
  // Keep one tear-off so an old pane can stop only the attempt it owns.
  late final bool Function() _voiceViewIsCurrent = _isVoiceViewCurrent;
  StickyConversationBinding? _runtimeStickyBinding(
    ShellViewModel model,
    String conversationId,
  ) {
    if (model is! ClientRuntime) return null;
    final aiAccountId = model.stickyAiForConversation(conversationId);
    if (aiAccountId == null) return null;
    final repository = model.stickyRepositoryFor(aiAccountId);
    if (repository == null) return null;
    final ai = model.ownAiAccounts.where((row) => row.accountId == aiAccountId);
    final expectedContext = model.ownAiSessionContext;
    final expectedAccount = model.connectedAccountId;
    return StickyConversationBinding(
      conversationId: conversationId,
      aiAccountId: aiAccountId,
      aiDisplayName: ai.isEmpty ? '她的便利贴' : ai.first.displayName,
      repository: repository,
      actions: model.stickyApiFor(aiAccountId),
      sessionContext: () => model.ownAiSessionContext,
      sessionChanges: model,
      active: () => model.stickySessionActive(
        aiAccountId,
        expectedContext: expectedContext,
        expectedAccount: expectedAccount,
      ),
    );
  }

  bool _isVoiceViewCurrent() =>
      mounted &&
      _paneActive &&
      _paneVisible &&
      (_voiceRoute?.isCurrent ?? true);

  /// 设备当前 UTC offset，显式传给宿主计算日键（客户端不传日期）。宿主接受
  /// 的真实时区范围是 -720..840，超出时按边界截断而不是伪造日期。
  static int _deviceUtcOffsetMinutes() {
    final value = DateTime.now().timeZoneOffset.inMinutes;
    if (value < MoodApi.minUtcOffsetMinutes) {
      return MoodApi.minUtcOffsetMinutes;
    }
    if (value > MoodApi.maxUtcOffsetMinutes) {
      return MoodApi.maxUtcOffsetMinutes;
    }
    return value;
  }

  @override
  void initState() {
    super.initState();
    messageScroll.addListener(_onMessageScroll);
  }

  void _onMessageScroll() {
    if (!messageScroll.hasClients) return;
    _messageListAtNewest = messageScroll.offset <= _newestEdgeTolerance;
  }

  /// Sending from this pane always reveals the appended row once it is built.
  /// The send future can complete either before or after that frame, so the
  /// reveal stays armed until the list change is observed (or the send ends
  /// without one).
  Future<void> _sendMessage() async {
    _revealAfterOwnSend = true;
    _ownSendFinished = false;
    // The submitted row can only reach the local list on a later sync, after
    // the send future has already returned. Waiting for the row to appear
    // therefore leaves a send from deep history below the fold; return to the
    // newest edge as soon as the send starts, and the appended row lands there.
    _revealNewestEdge();
    try {
      await widget.model.sendMessage();
    } finally {
      _ownSendFinished = true;
    }
  }

  /// Watches the newest row of the reversed list. A new row inserted at the
  /// leading edge does not move the viewport by itself, so follow it when the
  /// user was at the newest edge, when this pane sent the message, or when the
  /// empty state is replaced by the first row.
  void _trackMessageList(Object scope, List<ShellMessage> messages) {
    final newestId = messages.isEmpty ? null : messages.last.id;
    if (scope != _messageListScope) {
      // A new list identity (conversation, account or open revision) starts at
      // offset zero; seed the tracker instead of scrolling a fresh list.
      _messageListScope = scope;
      _knownMessageCount = messages.length;
      _knownNewestMessageId = newestId;
      _messageListAtNewest = true;
      _revealAfterOwnSend = false;
      _ownSendFinished = false;
      return;
    }
    final newestChanged = newestId != _knownNewestMessageId;
    final firstMessage = messages.isNotEmpty && _knownMessageCount == 0;
    _knownMessageCount = messages.length;
    _knownNewestMessageId = newestId;
    if (!newestChanged) {
      if (_revealAfterOwnSend && _ownSendFinished) {
        _revealAfterOwnSend = false;
        _ownSendFinished = false;
      }
      return;
    }
    final reveal =
        messages.isNotEmpty &&
        (_revealAfterOwnSend || _messageListAtNewest || firstMessage);
    _revealAfterOwnSend = false;
    _ownSendFinished = false;
    if (!reveal || _revealScheduled) return;
    _revealScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _revealScheduled = false;
      _revealNewestEdge();
    });
  }

  void _revealNewestEdge() {
    if (!mounted || !messageScroll.hasClients) return;
    if (messageScroll.offset == 0) return;
    messageScroll.jumpTo(0);
  }

  /// Narrow headers keep at most two high-value entries inline; the remaining
  /// actions stay reachable from one "更多" menu instead of squeezing the title.
  static (List<_ChatHeaderAction>, List<_ChatHeaderAction>) _splitHeaderActions(
    List<_ChatHeaderAction> actions,
    bool compact,
  ) {
    if (!compact || actions.length <= 2) {
      return (actions, const <_ChatHeaderAction>[]);
    }
    final inline = [
      for (final action in actions)
        if (action.primary) action,
    ];
    if (inline.length > 2) inline.removeRange(2, inline.length);
    if (inline.isEmpty) inline.add(actions.first);
    final inlineKeys = {for (final action in inline) action.key};
    return (
      inline,
      [
        for (final action in actions)
          if (!inlineKeys.contains(action.key)) action,
      ],
    );
  }

  Widget _buildChatHeader({
    required String title,
    required ShellViewModel model,
    required List<_ChatHeaderAction> actions,
  }) => LayoutBuilder(
    builder: (context, constraints) {
      // Collapse by available pane width, and also when large text makes the
      // same layout too tight even on a wider pane.
      final textScale = MediaQuery.textScalerOf(context).scale(14) / 14;
      final compact = constraints.maxWidth < 480 || textScale > 1.3;
      final (inline, overflow) = _splitHeaderActions(actions, compact);
      final theme = Theme.of(context);
      return Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(
          JySpace.sm,
          JySpace.xs,
          JySpace.sm,
          JySpace.xs,
        ),
        child: Row(
          children: [
            if (widget.onBack != null)
              IconButton(
                tooltip: '返回会话列表',
                icon: const Icon(Icons.arrow_back),
                onPressed: widget.onBack,
              ),
            Expanded(
              child: Semantics(
                header: true,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Tooltip(
                      message: title,
                      child: Text(
                        title,
                        key: const Key('chat-title'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleMedium,
                      ),
                    ),
                    Text(
                      model.online ? '已连接' : '离线 · 消息将加入待发送队列',
                      key: const Key('chat-status'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall,
                    ),
                  ],
                ),
              ),
            ),
            for (final action in inline)
              IconButton(
                key: action.key,
                tooltip: action.tooltip,
                onPressed: action.onPressed,
                icon: Icon(action.icon),
              ),
            if (overflow.isNotEmpty)
              PopupMenuButton<_ChatHeaderAction>(
                key: const Key('chat-more-actions'),
                tooltip: '更多',
                icon: const Icon(Icons.more_vert),
                onSelected: (action) => action.onPressed?.call(),
                itemBuilder: (context) => [
                  for (final action in overflow)
                    PopupMenuItem<_ChatHeaderAction>(
                      key: action.key,
                      value: action,
                      enabled: action.onPressed != null,
                      child: Text(action.tooltip),
                    ),
                ],
              ),
          ],
        ),
      );
    },
  );

  void _onFavoriteNavigationChanged() {
    // The shell's Navigator observer reports even a push and pop between
    // frames. Retire the old control synchronously before any callback runs.
    _favoriteViewRevision++;
    _stickyBannerRevision++;
    if (_favoriteViewRefreshQueued) return;
    _favoriteViewRefreshQueued = true;
    scheduleMicrotask(() {
      _favoriteViewRefreshQueued = false;
      if (mounted && _paneActive) setState(() {});
    });
  }

  void _removeNavigationListeners() {
    for (final changes in _navigationChanges) {
      changes.removeListener(_onFavoriteNavigationChanged);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of(context);
    if (!identical(route, _voiceRoute) || route?.isCurrent == false) {
      _favoriteViewRevision++;
      _stickyBannerRevision++;
    }
    _voiceRoute = route;
    _removeNavigationListeners();
    _navigationChanges =
        route?.navigator?.widget.observers.whereType<Listenable>().toList() ??
        const [];
    for (final changes in _navigationChanges) {
      changes.addListener(_onFavoriteNavigationChanged);
    }
    if (!_voiceViewIsCurrent()) _stopVoice();
  }

  @override
  void didUpdateWidget(ChatPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.visible != widget.visible) {
      _paneVisible = widget.visible;
      if (!widget.visible) {
        // The shell hid the chat inside its single route (Settings, a tab
        // switch or the narrow back button), so no route change, deactivate or
        // dispose follows. Retire pending action callbacks and release the
        // shared playback slot exactly as leaving a route does.
        _favoriteViewRevision++;
        _stopVoice();
      } else {
        // Returning from the inbox/target board must re-read the board so a
        // newly approved sticky note appears without restarting the chat.
        _stickyBannerRevision++;
      }
    }
    if (!identical(oldWidget.model, widget.model)) {
      _favoriteViewRevision++;
      oldWidget.model.stopVoicePlayback(viewIsCurrent: _voiceViewIsCurrent);
      oldWidget.model.stopAssistantVoice(viewIsCurrent: _voiceViewIsCurrent);
    }
  }

  @override
  void activate() {
    super.activate();
    _paneActive = true;
  }

  @override
  void deactivate() {
    _paneActive = false;
    _favoriteViewRevision++;
    _stopVoice();
    super.deactivate();
  }

  @override
  void dispose() {
    _removeNavigationListeners();
    _stopVoice();
    composer.dispose();
    messageScroll
      ..removeListener(_onMessageScroll)
      ..dispose();
    super.dispose();
  }

  // One lifecycle stop for this pane: both the audio-attachment player and the
  // AI text read-aloud player share the runtime's single playback slot.
  void _stopVoice() {
    widget.model.stopVoicePlayback(viewIsCurrent: _voiceViewIsCurrent);
    widget.model.stopAssistantVoice(viewIsCurrent: _voiceViewIsCurrent);
  }

  void _playVoice(ShellMessage message) {
    widget.model.playVoiceMessage(
      message.id,
      viewIsCurrent: _voiceViewIsCurrent,
      waitForView: () => WidgetsBinding.instance.endOfFrame,
    );
  }

  void _playAssistantVoice(ShellMessage message) {
    widget.model.playAssistantVoice(
      message.id,
      viewIsCurrent: _voiceViewIsCurrent,
      waitForView: () => WidgetsBinding.instance.endOfFrame,
    );
  }

  void _stopAssistantVoice() {
    widget.model.stopAssistantVoice(viewIsCurrent: _voiceViewIsCurrent);
  }

  Future<void> _openMessageActions(
    ShellMessage message, {
    required Object expectedContext,
    required bool Function() viewIsCurrent,
  }) async {
    if (!_isVoiceViewCurrent() || !viewIsCurrent()) return;
    await openMessageActions(
      context,
      model: widget.model,
      message: message,
      conversationId: widget.model.selectedConversationId!,
      expectedContext: expectedContext,
      viewIsCurrent: viewIsCurrent,
    );
  }

  /// Explicit, bounded image open. Nothing is fetched until the user taps.
  Future<void> _openImage(ShellMessage message) async {
    final model = widget.model;
    final account = model.connectedAccountId;
    final conversation = model.selectedConversationId;
    final image = await model.openImageAttachment(message.id);
    if (!mounted) return;
    if (image == null) {
      if (!model.locked) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(const SnackBar(content: Text('图片暂不可用；不会自动重试。')));
      }
      return;
    }
    if (!model.authenticated ||
        model.locked ||
        model.connectedAccountId != account ||
        model.selectedConversationId != conversation) {
      return;
    }
    // Decode inside a bounded 1080 px box while keeping the original
    // proportions; evicting this same provider frees the decoded pixels.
    final provider = ResizeImage(
      MemoryImage(image.bytes),
      width: 1080,
      height: 1080,
      policy: ResizeImagePolicy.fit,
    );
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        key: const Key('message-image-dialog'),
        title: Text(message.attachmentName ?? '图片'),
        content: SizedBox(
          width: 360,
          child: InteractiveViewer(
            key: const Key('message-image-viewer'),
            minScale: 1,
            maxScale: 4,
            child: Image(
              image: provider,
              fit: BoxFit.contain,
              errorBuilder: (_, _, _) => const Text('图片无法显示。'),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () {
              provider.evict();
              Navigator.of(dialogContext).pop();
            },
            child: const Text('关闭'),
          ),
        ],
      ),
    );
    provider.evict();
  }

  /// One explicit, host-authorised flash open. The countdown comes from the
  /// host (`expiresInMs`); the bytes live only inside this dialog. When the
  /// view ends (countdown or close) the row is burned locally and the burn is
  /// reported; a failed burn never resurrects the content.
  Future<void> _openFlash(ShellMessage message) async {
    final model = widget.model;
    final account = model.connectedAccountId;
    final conversation = model.selectedConversationId;
    final session = model.ownAiSessionContext;
    if (!_isVoiceViewCurrent() || account == null || conversation == null) {
      return;
    }
    final photo = await model.openFlashPhoto(message.id);
    if (!mounted) return;
    if (photo == null) {
      if (!model.locked) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(const SnackBar(content: Text('闪照暂不可用；不会自动重试。')));
      }
      return;
    }
    if (!model.authenticated ||
        model.locked ||
        model.connectedAccountId != account ||
        model.selectedConversationId != conversation ||
        model.ownAiSessionContext != session) {
      return;
    }
    // Decode inside a bounded 1080 px box; the dialog evicts both providers.
    final provider = ResizeImage(
      MemoryImage(photo.bytes),
      width: 1080,
      height: 1080,
      policy: ResizeImagePolicy.fit,
    );
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) =>
          FlashPhotoView(provider: provider, expiresInMs: photo.expiresInMs),
    );
    await model.consumeFlashPhoto(message.id);
  }

  Future<void> attach(String kind) async {
    final model = widget.model;
    final account = model.connectedAccountId;
    final conversation = model.selectedConversationId;
    final session = model.ownAiSessionContext;
    bool current() =>
        mounted &&
        identical(widget.model, model) &&
        account != null &&
        conversation != null &&
        model.connectedAccountId == account &&
        model.selectedConversationId == conversation &&
        model.ownAiSessionContext == session &&
        model.authenticated &&
        !model.busy &&
        !model.locked;

    if (!current()) return;
    if (!model.aiConsentGranted) {
      final granted = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('允许 AI 读取附件？'),
          content: const Text(
            '你选择的图片或文件可能发送至宿主配置的 AI 服务，用于理解附件内容。仅在你明确允许后继续。可在设置中撤销。',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('暂不允许'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('允许并继续'),
            ),
          ],
        ),
      );
      if (granted != true || !current()) return;
      await model.setAiConsent(true);
      if (!current() || !model.aiConsentGranted || model.error != null) return;
    }
    await model.attachFile(kind);
  }

  @override
  Widget build(BuildContext context) {
    final model = widget.model;
    final conversationId = model.selectedConversationId;
    if (conversationId == null) {
      return const StatusPanel(
        fill: true,
        icon: Icons.chat_bubble_outline,
        title: '选择一个会话，开始聊天',
      );
    }
    final messages = model.messages;
    final pluginCards = <String, PluginMessageCardContent>{};
    if (widget.plugins != null &&
        model is ClientRuntime &&
        model.ready &&
        model.authenticated &&
        !model.locked) {
      for (final row in model.shell.messagesFor(conversationId)) {
        if (row.kind != MessageKind.card) continue;
        final content = PluginMessageCardContent.fromBody(
          row.messageId,
          row.body,
        );
        if (content != null) pluginCards[row.messageId] = content;
      }
    }
    final messageIndices = {
      for (var i = 0; i < messages.length; i++)
        messages[i].id: messages.length - 1 - i,
    };
    final favoriteContext = model.messageFavoriteContext;
    final favoriteViewRevision = _favoriteViewRevision;
    final favoriteAccount = model.connectedAccountId;
    final favoriteSession = model.ownAiSessionContext;
    _trackMessageList((
      model,
      favoriteAccount,
      favoriteSession,
      conversationId,
      widget.openRevision,
    ), messages);
    bool favoriteViewIsCurrent() =>
        mounted &&
        _paneActive &&
        _paneVisible &&
        identical(widget.model, model) &&
        _favoriteViewRevision == favoriteViewRevision &&
        _voiceRoute?.isCurrent == true &&
        model.authenticated &&
        !model.locked &&
        model.connectedAccountId == favoriteAccount &&
        model.ownAiSessionContext == favoriteSession &&
        model.selectedConversationId == conversationId &&
        model.messageFavoriteContext == favoriteContext;

    final operationsContext = model.messageOperationsContext;
    // Our own sheet/confirmation routes cover this pane, so they use the
    // session and selection pins rather than requiring the pane's route on top.
    bool operationsViewIsCurrent() =>
        mounted &&
        _paneActive &&
        _paneVisible &&
        identical(widget.model, model) &&
        model.authenticated &&
        !model.locked &&
        model.selectedConversationId == conversationId &&
        model.messageOperationsContext == operationsContext;

    if (composer.text != model.draft) {
      composer.value = TextEditingValue(
        text: model.draft,
        selection: TextSelection.collapsed(offset: model.draft.length),
      );
    }
    final selected = model.conversations.where(
      (c) => c.id == model.selectedConversationId,
    );
    final selectedConversation = selected.isEmpty ? null : selected.first;
    final title = selected.isEmpty ? '聊天' : selected.first.title;
    final attachmentName = model.selectedAttachmentName;
    final canManageAttachment =
        model.authenticated && !model.busy && !model.locked;
    final canSendAttachment = canManageAttachment && model.online;
    final recording = model.supportsVoiceRecording && model.voiceRecording;
    final canRecord =
        model.supportsVoiceRecording &&
        model.authenticated &&
        model.online &&
        !model.locked &&
        !model.busy;
    final showVoice =
        model.supportsVoicePlayback && model.authenticated && !model.locked;
    // Read-aloud is offered only where the host-synthesised audio can actually
    // reach the same Android playback channel; no local TTS fallback exists.
    final showAssistantVoice = showVoice && model.supportsAssistantVoice;
    final voice = showVoice ? model.voicePlayback : null;
    final assistantVoice = showAssistantVoice
        ? model.assistantVoicePlayback
        : null;
    bool isPlaying(ShellVoicePlayback? playback) =>
        playback?.phase == ShellVoicePhase.loading ||
        playback?.phase == ShellVoicePhase.playing;
    final voiceActive = isPlaying(voice);
    // Both controls share the runtime's single playback slot.
    final playbackActive = voiceActive || isPlaying(assistantVoice);
    final scheduleScope = model.scheduledMessagesScope(conversationId);
    final isGroup = model.conversations.any(
      (item) => item.id == conversationId && item.kind == 'group',
    );
    final stickyBinding = isGroup
        ? null
        : widget.stickyBinding ?? _runtimeStickyBinding(model, conversationId);
    // CR-04 情绪天气常驻条：只有「本人 ↔ 本人 AI」的 canonical 1:1 会话才解析
    // 出 aiId；分组、好友私聊、锁屏/离线/切换中、非本人 AI 都返回 null，整条不
    // 渲染。会话代次变化时 key 变化，让条先清空再从宿主重读，绝不显示旧会话数据。
    final moodAiAccountId = isGroup
        ? null
        : model.stickyAiForConversation(conversationId);
    final moodApi = moodAiAccountId == null
        ? null
        : model.moodApiFor(moodAiAccountId);
    var moodAiDisplayName = 'TA';
    if (moodAiAccountId != null) {
      for (final ai in model.ownAiAccounts) {
        if (ai.accountId == moodAiAccountId) {
          moodAiDisplayName = ai.displayName;
          break;
        }
      }
    }
    final moodSession = model.ownAiSessionContext;
    final moodAccount = model.connectedAccountId;
    bool moodSessionActive() =>
        mounted &&
        _paneActive &&
        identical(widget.model, model) &&
        model.authenticated &&
        !model.locked &&
        model.connectedAccountId == moodAccount &&
        model.ownAiSessionContext == moodSession &&
        model.selectedConversationId == conversationId &&
        moodAiAccountId != null &&
        model.moodApiFor(moodAiAccountId) != null;
    final chatActions = <_ChatHeaderAction>[
      if (isGroup)
        _ChatHeaderAction(
          key: const Key('open-group-tools'),
          tooltip: '群工具',
          icon: Icons.widgets_outlined,
          primary: true,
          onPressed: model.busy
              ? null
              : () {
                  if (!_isVoiceViewCurrent()) return;
                  openGroupTools(context, model, conversationId);
                },
        ),
      if (scheduleScope != null)
        _ChatHeaderAction(
          key: const Key('open-scheduled-messages'),
          tooltip: '定时消息',
          icon: Icons.schedule_send_outlined,
          onPressed: () {
            if (!_isVoiceViewCurrent() || !scheduleScope.isCurrent()) return;
            openScheduledMessages(
              context,
              model: model,
              conversationId: conversationId,
              scope: scheduleScope,
            );
          },
        ),
      if (model.supportsChatPins && operationsContext != null)
        _ChatHeaderAction(
          key: const Key('open-chat-pins'),
          tooltip: '置顶消息',
          icon: Icons.push_pin_outlined,
          onPressed: () {
            if (!_isVoiceViewCurrent() || !operationsViewIsCurrent()) return;
            openChatPins(
              context,
              model: model,
              conversationId: conversationId,
              expectedContext: operationsContext,
              viewIsCurrent: operationsViewIsCurrent,
            );
          },
        ),
      if (model.canAddMembersToSelectedGroup)
        _ChatHeaderAction(
          key: const Key('add-group-member'),
          tooltip: '添加成员',
          icon: Icons.person_add_outlined,
          onPressed: !model.busy && model.online && !model.locked
              ? () => showDialog<void>(
                  context: context,
                  builder: (_) => _GroupActionDialog(
                    model: model,
                    groupId: model.selectedConversationId,
                  ),
                )
              : null,
        ),
      // 阶段七：1:1 会话显示语音通话入口；群会话显示群语音房入口。
      // 回调为 null 表示当前平台/runtime 未接线，入口完全不渲染（不伪造可用）。
      if (widget.onOpenVoiceCall != null &&
          selectedConversation != null &&
          selectedConversation.kind != 'group')
        _ChatHeaderAction(
          key: const Key('open-voice-call'),
          tooltip: '语音通话（仅本人 AI 私聊）',
          icon: Icons.call_outlined,
          primary: true,
          onPressed: !model.busy && model.online && !model.locked
              ? () {
                  if (!_isVoiceViewCurrent()) return;
                  widget.onOpenVoiceCall!(context, conversationId);
                }
              : null,
        ),
      if (widget.onOpenVoiceRoom != null &&
          selectedConversation != null &&
          selectedConversation.kind == 'group')
        _ChatHeaderAction(
          key: const Key('open-voice-room'),
          tooltip: '群语音房',
          icon: Icons.mic_none_outlined,
          onPressed: !model.busy && !model.locked
              ? () {
                  if (!_isVoiceViewCurrent()) return;
                  widget.onOpenVoiceRoom!(context, conversationId);
                }
              : null,
        ),
    ];
    return Column(
      children: [
        _buildChatHeader(title: title, model: model, actions: chatActions),
        const Divider(height: 1),
        if (moodApi != null && moodAiAccountId != null)
          ChatMoodStrip(
            key: ValueKey((
              'chat-mood',
              conversationId,
              moodAiAccountId,
              moodSession,
            )),
            api: moodApi,
            aiAccountId: moodAiAccountId,
            aiDisplayName: moodAiDisplayName,
            utcOffsetMinutes: _deviceUtcOffsetMinutes(),
            sessionActive: moodSessionActive,
            sessionChanges: model,
          ),
        ?widget.avatar,
        if (stickyBinding != null)
          StickyChatBanner(
            binding: stickyBinding,
            revision: _stickyBannerRevision + widget.openRevision,
            visible: widget.visible,
          ),
        if (showVoice && model.assistantVoiceNotice != null)
          Padding(
            key: const Key('assistant-voice-notice'),
            padding: const EdgeInsets.fromLTRB(
              JySpace.lg,
              JySpace.sm,
              JySpace.lg,
              0,
            ),
            child: Semantics(
              liveRegion: true,
              child: Text(
                model.assistantVoiceNotice!,
                style: Theme.of(context).textTheme.bodySmall
                    ?.copyWith(color: JyPalette.of(context).text2),
              ),
            ),
          ),
        if (model.queuedCount > 0)
          Padding(
            padding: const EdgeInsets.all(8),
            child: Text(
              '${model.queuedCount} 条待发送 · 联网后自动重试',
              key: const Key('queue-status'),
            ),
          ),
        Expanded(
          child: messages.isEmpty
              ? StatusPanel(
                  key: ValueKey(('no-messages', conversationId)),
                  fill: true,
                  tone: model.online ? StatusTone.empty : StatusTone.offline,
                  icon: model.online
                      ? Icons.chat_outlined
                      : Icons.cloud_off_outlined,
                  title: '还没有消息',
                  detail: model.online
                      ? '发一条消息，开始这段对话。'
                      : '离线时发出的文字消息会先排队，联网后会自动尝试发送。',
                )
              : ListView.builder(
                  key: ValueKey((
                    model,
                    favoriteAccount,
                    favoriteSession,
                    conversationId,
                    widget.openRevision,
                  )),
                  controller: messageScroll,
                  // Offset zero is the newest edge, even for lazily laid-out
                  // history. Invert indices so rows still read oldest to newest.
                  reverse: true,
                  padding: const EdgeInsets.all(16),
                  itemCount: messages.length,
                  findChildIndexCallback: (key) => key is ValueKey<String>
                      ? messageIndices[key.value]
                      : null,
                  itemBuilder: (context, index) {
                    final message = messages[messages.length - 1 - index];
                    final pluginCard =
                        message.operationEligible && !message.recalled
                        ? pluginCards[message.id]
                        : null;
                    Widget plainText() => SelectableText(
                      message.text,
                      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        color: message.outgoing
                            ? JyPalette.of(context).onSignal
                            : JyPalette.of(context).text1,
                      ),
                    );
                    return Align(
                      key: ValueKey(message.id),
                      alignment: message.outgoing
                          ? Alignment.centerRight
                          : Alignment.centerLeft,
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 560),
                        child: Container(
                          margin: const EdgeInsets.only(bottom: 16),
                          padding: const EdgeInsets.all(12),
                          decoration: ShapeDecoration(
                            color: message.outgoing
                                ? JyPalette.of(context).signal
                                : JyPalette.of(context).raised,
                            shape: JyShapes.bubble(mine: message.outgoing),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              if (message.recalled)
                                Text(
                                  '消息已撤回',
                                  key: Key('message-recalled-${message.id}'),
                                  style: Theme.of(context).textTheme.bodyMedium
                                      ?.copyWith(
                                        fontStyle: FontStyle.italic,
                                        color: JyPalette.of(context).text2,
                                      ),
                                )
                              else if (message.viewOnce)
                                Text(
                                  message.text,
                                  key: Key(
                                    message.outgoing
                                        ? 'flash-sent-${message.id}'
                                        : message.viewOnceOpenedLocal
                                        ? 'flash-destroyed-${message.id}'
                                        : 'flash-hint-${message.id}',
                                  ),
                                  style: Theme.of(context).textTheme.bodyMedium
                                      ?.copyWith(
                                        color: message.outgoing
                                            ? JyPalette.of(context).onSignal
                                            : JyPalette.of(context).text1,
                                      ),
                                )
                              else if (pluginCard != null &&
                                  widget.plugins != null)
                                PluginMessageCardView(
                                  controller: widget.plugins!,
                                  content: pluginCard,
                                  fallback: plainText(),
                                )
                              else
                                plainText(),
                              if (!message.recalled &&
                                  message.viewOnce &&
                                  !message.outgoing &&
                                  !message.viewOnceOpenedLocal)
                                Align(
                                  alignment: Alignment.centerLeft,
                                  child: TextButton.icon(
                                    key: Key('open-flash-${message.id}'),
                                    onPressed: model.online && !model.busy
                                        ? () => _openFlash(message)
                                        : null,
                                    icon: const Icon(
                                      Icons.visibility_outlined,
                                      size: 18,
                                    ),
                                    label: const Text('查看闪照（仅一次）'),
                                  ),
                                ),
                              if (!message.recalled &&
                                  message.imageAttachment &&
                                  message.attachmentId != null)
                                Align(
                                  alignment: Alignment.centerLeft,
                                  child: TextButton.icon(
                                    key: Key('open-image-${message.id}'),
                                    onPressed: model.busy || model.locked
                                        ? null
                                        : () => _openImage(message),
                                    icon: const Icon(
                                      Icons.image_outlined,
                                      size: 18,
                                    ),
                                    label: const Text('查看图片'),
                                  ),
                                ),
                              if (!message.recalled &&
                                  showVoice &&
                                  message.voiceAttachment)
                                // Playback and transcription share one wrapped
                                // row so an extra control never pushes the
                                // oldest bubbles out of the pane.
                                Wrap(
                                  crossAxisAlignment: WrapCrossAlignment.start,
                                  spacing: JySpace.sm,
                                  runSpacing: JySpace.xs,
                                  children: [
                                    VoiceMessagePlaybackControl(
                                      messageId: message.id,
                                      phase: voice?.messageId == message.id
                                          ? voice?.phase
                                          : null,
                                      onPlay:
                                          model.online &&
                                              !model.busy &&
                                              !playbackActive
                                          ? () => _playVoice(message)
                                          : null,
                                      onStop: _stopVoice,
                                    ),
                                    VoiceTranscriptionControl(
                                      messageId: message.id,
                                      transcript: message.transcript,
                                      pending: message.transcriptPending,
                                      onTranscribe: model.online && !model.busy
                                          ? () => model.transcribeVoice(
                                              message.id,
                                              viewIsCurrent:
                                                  _voiceViewIsCurrent,
                                            )
                                          : null,
                                    ),
                                  ],
                                ),
                              if (!message.recalled &&
                                  showAssistantVoice &&
                                  message.assistantVoiceEligible)
                                AssistantReadAloudControl(
                                  messageId: message.id,
                                  phase: assistantVoice?.messageId == message.id
                                      ? assistantVoice?.phase
                                      : null,
                                  onPlay:
                                      model.online &&
                                          !model.busy &&
                                          !playbackActive
                                      ? () => _playAssistantVoice(message)
                                      : null,
                                  onStop: _stopAssistantVoice,
                                ),
                              if (!message.recalled &&
                                  message.favoriteEligible &&
                                  favoriteContext != null &&
                                  favoriteViewIsCurrent())
                                MessageFavoriteAction(
                                  key: ValueKey((
                                    favoriteViewRevision,
                                    favoriteContext,
                                    conversationId,
                                    message.id,
                                  )),
                                  model: model,
                                  conversationId: conversationId,
                                  messageId: message.id,
                                  expectedContext: favoriteContext,
                                  viewIsCurrent: favoriteViewIsCurrent,
                                ),
                              if (!message.recalled) ...[
                                const SizedBox(height: 4),
                                Wrap(
                                  crossAxisAlignment: WrapCrossAlignment.center,
                                  spacing: 8,
                                  children: [
                                    Text(
                                      message.status,
                                      style: Theme.of(context)
                                          .textTheme
                                          .labelSmall,
                                    ),
                                    if (message.edited)
                                      Text(
                                        '已编辑',
                                        key: Key(
                                          'message-edited-${message.id}',
                                        ),
                                        style: Theme.of(context)
                                            .textTheme
                                            .labelSmall,
                                      ),
                                    if (operationsContext != null &&
                                        (message.canCopy ||
                                            message.canEdit ||
                                            message.canRecall ||
                                            (message.operationEligible &&
                                                (model.supportsChatPins ||
                                                    model
                                                        .supportsMessageReactions))))
                                      IconButton(
                                        key: Key(
                                          'message-actions-${message.id}',
                                        ),
                                        tooltip: '消息操作',
                                        onPressed: () => _openMessageActions(
                                          message,
                                          expectedContext: operationsContext,
                                          viewIsCurrent:
                                              operationsViewIsCurrent,
                                        ),
                                        icon: const Icon(
                                          Icons.more_horiz,
                                          size: 20,
                                        ),
                                      ),
                                  ],
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                    );
                  },
                ),
        ),
        const Divider(height: 1),
        if (model.conversations.any(
          (item) =>
              item.id == model.selectedConversationId && item.kind == 'group',
        ))
          Align(
            alignment: Alignment.centerRight,
            child: TextButton.icon(
              key: const Key('mention-ai-message'),
              onPressed: model.canMentionAi
                  ? () {
                      final groupId = model.selectedConversationId;
                      final draft = model.draft;
                      showDialog<void>(
                        context: context,
                        builder: (_) => _GroupActionDialog(
                          model: model,
                          groupId: groupId,
                          mentionDraft: draft,
                        ),
                      );
                    }
                  : null,
              icon: const Icon(Icons.alternate_email),
              label: const Text('提及 AI 并发送'),
            ),
          ),
        if (attachmentName != null)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Row(
              children: [
                Expanded(
                  child: Tooltip(
                    message: attachmentName,
                    child: Text(
                      attachmentName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
                TextButton(
                  onPressed: canManageAttachment
                      ? model.discardSelectedAttachment
                      : null,
                  child: const Text('取消附件'),
                ),
                FilledButton(
                  onPressed: canSendAttachment
                      ? model.sendSelectedAttachment
                      : null,
                  child: const Text('发送附件'),
                ),
              ],
            ),
          ),
        Padding(
          padding: const EdgeInsets.all(JySpace.sm),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              JySlab(
                tone: JyTone.overlay,
                floating: true,
                radius: JyRadius.xl,
                padding: const EdgeInsets.symmetric(
                  horizontal: JySpace.sm,
                  vertical: JySpace.xs,
                ),
                child: recording
                    ? Align(
                        alignment: AlignmentDirectional.centerStart,
                        child: VoiceRecorderControl(
                          recording: true,
                          enabled: true,
                          onStart: model.startVoiceRecording,
                          onStop: model.stopVoiceRecording,
                          onCancel: model.cancelVoiceRecording,
                        ),
                      )
                    : Row(
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: [
                          if (model.supportsVoiceRecording)
                            VoiceRecorderControl(
                              recording: false,
                              enabled: canRecord,
                              onStart: model.startVoiceRecording,
                              onStop: model.stopVoiceRecording,
                              onCancel: model.cancelVoiceRecording,
                            ),
                          if (model.supportsFlashPhoto)
                            IconButton(
                              key: const Key('send-flash-photo'),
                              tooltip: '发送闪照（查看后销毁）',
                              onPressed: canSendAttachment && !model.busy
                                  ? model.sendFlashPhoto
                                  : null,
                              icon: const Icon(Icons.visibility_outlined),
                            ),
                          IconButton(
                            tooltip: '添加图片',
                            onPressed: canManageAttachment
                                ? () => attach('image')
                                : null,
                            icon: const Icon(Icons.image_outlined),
                          ),
                          IconButton(
                            tooltip: '添加文件',
                            onPressed: canManageAttachment
                                ? () => attach('file')
                                : null,
                            icon: const Icon(Icons.attach_file),
                          ),
                          if (widget.plugins != null)
                            PluginSlotView(
                              controller: widget.plugins!,
                              slot: 'conversation.composer.actions',
                            ),
                          Expanded(
                            child: TextField(
                              key: const Key('composer'),
                              controller: composer,
                              minLines: 1,
                              maxLines: 5,
                              // Stays enabled while busy: disabling it drops focus
                              // and closes the keyboard mid-typing. Only sending
                              // waits.
                              onChanged: model.updateDraft,
                              decoration: const InputDecoration(
                                hintText: '输入消息',
                                border: OutlineInputBorder(),
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          IconButton.filled(
                            tooltip: '发送',
                            onPressed: model.busy || model.draft.trim().isEmpty
                                ? null
                                : _sendMessage,
                            icon: const Icon(Icons.send),
                          ),
                        ],
                      ),
              ),
              if (widget.plugins != null)
                PluginSlotView(
                  controller: widget.plugins!,
                  slot: 'conversation.composer.dock',
                ),
            ],
          ),
        ),
      ],
    );
  }
}
