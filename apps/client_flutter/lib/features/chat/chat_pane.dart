import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../../app/notifications/notification_tap.dart';
import '../../app/runtime.dart';
import '../../app/shell_view_model.dart';
import '../../app/status_panel.dart';
import '../../net/attachment_api.dart';
import '../../net/host_connection.dart';
import '../../net/image_generation_api.dart';
import '../../net/mood_api.dart';
import '../../ui/jy_interaction.dart';
import '../../ui/jy_motion.dart';
import '../../ui/jy_palette.dart';
import '../../ui/jy_presence.dart';
import '../../ui/jy_surfaces.dart';
import '../../ui/jy_tokens.dart';
import '../../ui/jy_typography.dart';
import '../favorites/favorites_screen.dart';
import '../group_tools/group_tools_hub.dart';
import '../settings/model_access_route.dart';
import '../sticky/sticky_chat_banner.dart';
import 'chat_file_download_card.dart';
import '../plugins/plugin_controller.dart';
import '../plugins/plugin_message_card.dart';
import '../plugins/plugin_slot_view.dart';
import 'image_generation_workbench.dart';
import 'chat_image_preview.dart';
import 'chat_interactions.dart';
import 'chat_mood_strip.dart';
import 'chat_pins_dialog.dart';
import 'flash_photo_view.dart';
import 'message_favorite_action.dart';
import 'message_image_viewer.dart';
import 'message_operations_ui.dart';
import 'peer_identity.dart';
import 'peer_remark_dialog.dart';
import 'scheduled_messages_dialog.dart';
import 'voice_message_playback.dart';
import 'voice_recorder_control.dart';
import 'voice_transcription_control.dart';

/// v3 聊天版面的宽度上限（规格 2.3）：宽屏时消息列与输入区居中。
const double _chatContentMaxWidth = 760;

/// 气泡最大宽度（规格 2.4 / 本批简报 2.2.3）：可用宽度的 80%，且不超过 560。
/// 图片缩略图有自己的固定宽度，窄屏时给气泡留出它的最小可用宽度。
const double _bubbleMaxWidth = 560;
const double _bubbleMinWidth = 248;

/// 首屏进入动效最多作用于几条消息（简报 2.2.3：≤8 项，只播一次）。
const int _maxEntranceItems = 8;

/// 同一方向相邻消息在此时长内才收紧间距、合并相邻圆角。
const Duration _messageJoinWindow = Duration(minutes: 5);

/// 跨天或超过此时长插入时间胶囊（简报 2.2.3）。
const Duration _messageTimeGap = Duration(minutes: 10);

/// Formats the centered time capsule. It never claims a year or a day that the
/// host did not send; rows without a host timestamp simply get no capsule.
String _timeCapsuleLabel(DateTime at) {
  final DateTime local = at.toLocal();
  final DateTime now = DateTime.now();
  String two(int value) => value.toString().padLeft(2, '0');
  final DateTime today = DateTime(now.year, now.month, now.day);
  final DateTime day = DateTime(local.year, local.month, local.day);
  final int days = today.difference(day).inDays;
  final String time = '${two(local.hour)}:${two(local.minute)}';
  if (days == 0) return '今天 $time';
  if (days == 1) return '昨天 $time';
  if (local.year == now.year) return '${local.month}月${local.day}日 $time';
  return '${local.year}年${local.month}月${local.day}日 $time';
}

/// Whether a time capsule separates message [index] from the row before it.
bool _needsTimeCapsule(List<ShellMessage> messages, int index) {
  final DateTime? at = messages[index].sentAt;
  if (at == null) return false;
  if (index == 0) return true;
  final DateTime? before = messages[index - 1].sentAt;
  if (before == null) return true;
  final DateTime current = at.toLocal();
  final DateTime previous = before.toLocal();
  if (current.year != previous.year ||
      current.month != previous.month ||
      current.day != previous.day) {
    return true;
  }
  return current.difference(previous).abs() > _messageTimeGap;
}

/// Whether two adjacent rows may share their touching corners and 4dp gap.
/// The message model carries no sender id, so peer rows in a group never join;
/// recalled rows and rows separated by a time capsule stay apart as well.
bool _canJoinMessages(
  ShellMessage previous,
  ShellMessage current, {
  required bool isGroup,
}) {
  if (previous.outgoing != current.outgoing) return false;
  if (previous.recalled || current.recalled) return false;
  if (!current.outgoing && isGroup) return false;
  final DateTime? before = previous.sentAt;
  final DateTime? at = current.sentAt;
  if (before == null || at == null) return true;
  final Duration gap = at.toLocal().difference(before.toLocal());
  return !gap.isNegative && gap <= _messageJoinWindow;
}

class ConversationList extends StatefulWidget {
  const ConversationList({
    super.key,
    required this.model,
    required this.onSelected,
  });
  final ShellViewModel model;
  final ValueChanged<String> onSelected;

  @override
  State<ConversationList> createState() => _ConversationListState();
}

class _ConversationListState extends State<ConversationList> {
  ShellViewModel get model => widget.model;
  ValueChanged<String> get onSelected => widget.onSelected;
  String? _query;
  Object? _searchOwner;

  Object get _scope =>
      (model, model.connectedAccountId, model.ownAiSessionContext);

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

  /// The user's own AI direct chat, or null.
  ///
  /// Two real proofs are accepted: the loaded owner-AI list with a ready and
  /// enabled direct-consent read, or the runtime's live/cached membership
  /// proof for the canonical owner+AI pair (the same proof the sticky banner
  /// uses). A missing or unconfirmed proof keeps every row plain; nothing is
  /// invented.
  ShellConversation? _partnerConversation() {
    if (model.ownAiLoaded) {
      final String? directId = model.partnerConversationId;
      if (directId != null && directId.isNotEmpty) {
        for (final ShellOwnedAi ai in model.ownAiAccounts) {
          if (ai.disabled) continue;
          final ShellOwnAiDirectState state = model.ownAiDirectState(
            ai.accountId,
          );
          if (state.conversationId != directId) continue;
          if (state.phase == ShellOwnAiDirectPhase.ready &&
              state.enabled == true) {
            for (final ShellConversation conversation in model.conversations) {
              if (conversation.id == directId) return conversation;
            }
          }
          break;
        }
      }
    }
    for (final ShellConversation conversation in model.conversations) {
      if (conversation.kind == 'group') continue;
      if (model.stickyAiForConversation(conversation.id) != null) {
        return conversation;
      }
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final JyPalette palette = JyPalette.of(context);
    if (_searchOwner != _scope || !model.authenticated || model.locked) {
      _query = null;
    }
    final query = _query?.trim().toLowerCase() ?? '';
    bool matches(ShellConversation c) =>
        query.isEmpty ||
        c.displayTitle.toLowerCase().contains(query) ||
        (c.peer?.defaultName.toLowerCase().contains(query) ?? false) ||
        c.preview.toLowerCase().contains(query);
    final pinned = _partnerConversation();
    final partner = pinned != null && matches(pinned) ? pinned : null;
    final List<ShellConversation> rows = <ShellConversation>[
      for (final ShellConversation conversation in model.conversations)
        if (conversation.id != partner?.id && matches(conversation))
          conversation,
    ];
    // Rows stay open; inset hairlines group them without wrapping each one in
    // a card (v3 spec 2.4).
    Widget hairline() => Divider(
      height: 1,
      thickness: 1,
      indent: JySpace.lg,
      endIndent: JySpace.lg,
      color: palette.hairline,
    );
    return Column(
      children: [
        if (_query != null)
          Padding(
            padding: const EdgeInsets.all(JySpace.sm),
            child: TextField(
              key: const Key('conversation-search-field'),
              autofocus: true,
              textInputAction: TextInputAction.search,
              onChanged: (value) => setState(() => _query = value),
              decoration: InputDecoration(
                hintText: '搜索名称、备注或最近消息',
                prefixIcon: const Icon(Icons.search),
                suffixIcon: IconButton(
                  tooltip: '结束搜索',
                  onPressed: () => setState(() => _query = null),
                  icon: const Icon(Icons.close),
                ),
              ),
            ),
          )
        else
          Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(
              JySpace.sm,
              JySpace.xs,
              JySpace.sm,
              JySpace.xs,
            ),
            child: Align(
              alignment: AlignmentDirectional.centerStart,
              child: Wrap(
                spacing: JySpace.xs,
                runSpacing: JySpace.xs,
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
                  IconButton(
                    key: const Key('conversation-search'),
                    tooltip: '搜索会话',
                    onPressed: !model.authenticated || model.locked
                        ? null
                        : () {
                            setState(() {
                              _searchOwner = _scope;
                              _query = '';
                            });
                          },
                    icon: const Icon(Icons.search_rounded),
                  ),
                  IconButton(
                    key: const Key('refresh-conversations'),
                    tooltip: '刷新会话',
                    onPressed:
                        model.authenticated && !model.locked && !model.busy
                        ? model.refreshConversations
                        : null,
                    icon: const Icon(Icons.refresh_rounded),
                  ),
                  if (FavoritesScreen.canOpen(model))
                    IconButton(
                      key: const Key('open-favorites'),
                      tooltip: '我的收藏',
                      onPressed: () => FavoritesScreen.open(context, model),
                      icon: const Icon(Icons.star_outline_rounded),
                    ),
                ],
              ),
            ),
          ),
        Expanded(
          child: model.conversations.isEmpty
              ? _ConversationsStatus(model: model)
              : partner == null && rows.isEmpty
              ? const Center(child: Text('没有匹配的会话'))
              : ListView(
                  keyboardDismissBehavior:
                      ScrollViewKeyboardDismissBehavior.onDrag,
                  padding: const EdgeInsets.symmetric(
                    horizontal: JySpace.sm,
                    vertical: JySpace.xs,
                  ),
                  children: [
                    if (partner != null) ...[
                      Material(
                        key: const Key('chat-pinned-companion'),
                        color: palette.slab,
                        shape: JyShapes.rounded(JyRadius.lg),
                        clipBehavior: Clip.antiAlias,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Padding(
                              padding: const EdgeInsetsDirectional.fromSTEB(
                                16,
                                12,
                                16,
                                0,
                              ),
                              child: Row(
                                children: [
                                  Icon(
                                    Icons.favorite_outline_rounded,
                                    color: palette.signal,
                                    size: 16,
                                  ),
                                  const SizedBox(width: JySpace.xs),
                                  Text(
                                    '我的伙伴',
                                    style: Theme.of(context)
                                        .textTheme
                                        .labelMedium
                                        ?.copyWith(color: palette.signal),
                                  ),
                                ],
                              ),
                            ),
                            _ConversationRow(
                              conversation: partner,
                              companion: true,
                              selected:
                                  model.selectedConversationId == partner.id,
                              onTap: model.busy
                                  ? null
                                  : () => onSelected(partner.id),
                            ),
                          ],
                        ),
                      ),
                      if (rows.isNotEmpty) const SizedBox(height: JySpace.md),
                    ],
                    for (int i = 0; i < rows.length; i++) ...[
                      if (i > 0) hairline(),
                      _ConversationRow(
                        conversation: rows[i],
                        selected: model.selectedConversationId == rows[i].id,
                        onTap: model.busy ? null : () => onSelected(rows[i].id),
                      ),
                    ],
                  ],
                ),
        ),
      ],
    );
  }
}

/// One conversation: a 44dp avatar (two stacked discs for a group), the title,
/// one caption line, and the time above the unread badge. The selected row
/// gets a signalSoft fill and a 3dp signal bar on its leading edge, so the
/// selection does not rely on colour alone. Rows sit open between hairlines.
///
/// A verified companion gets a separate surface without losing its preview,
/// activity timestamp, selection or unread count.
class _ConversationRow extends StatelessWidget {
  const _ConversationRow({
    required this.conversation,
    required this.selected,
    required this.onTap,
    this.companion = false,
  });
  final ShellConversation conversation;
  final bool selected;
  final bool companion;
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
    // A direct chat shows who it is with: the peer's private remark or default
    // name, and the AI glyph when the peer is one of the user's own AIs.
    final name = conversation.displayTitle;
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
      horizontalTitleGap: JySpace.md,
      leading: JyAvatar(
        label: name.isEmpty ? '?' : name.characters.first,
        kind: conversation.kind == 'group'
            ? JyAvatarKind.group
            : companion || conversation.peer?.isAi == true
            ? JyAvatarKind.ai
            : JyAvatarKind.person,
      ),
      title: Text(
        name,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: text.titleMedium?.copyWith(
          color: selected ? palette.onSignalSoft : palette.text1,
          fontWeight: unread ? FontWeight.w700 : null,
        ),
      ),
      subtitle: Text(
        conversation.preview,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: text.bodySmall?.copyWith(color: palette.text2),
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
                    style: text.bodySmall?.copyWith(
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

enum _ChatAttachment { image, file, flash, generate }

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
    this.onOpenCompanion,
    this.onOpenDshAssistant,
    this.plugins,
  });
  final ShellViewModel model;
  final PluginController? plugins;

  final VoidCallback? onBack;
  final ValueChanged<String>? onOpenCompanion;
  final Future<void> Function(
    BuildContext context,
    String conversationId,
    String aiAccountId,
  )?
  onOpenDshAssistant;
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
  Object? _intentOwner;
  Object? _dshAttempt;

  String? _companionId(ShellConversation? conversation) {
    final model = widget.model;
    if (conversation == null ||
        conversation.kind != 'direct' ||
        !model.authenticated ||
        model.locked) {
      return null;
    }
    final peer = conversation.peer;
    if (peer?.accountId != null && !peer!.isAi) return null;
    String? id =
        peer?.accountId ?? model.stickyAiForConversation(conversation.id);
    if (id == null) {
      for (final ai in model.ownAiAccounts) {
        final state = model.ownAiDirectState(ai.accountId);
        if (!ai.disabled &&
            state.phase == ShellOwnAiDirectPhase.ready &&
            state.enabled == true &&
            state.conversationId == conversation.id) {
          id = ai.accountId;
          break;
        }
      }
    }
    if (id == null || id.isEmpty) return null;
    final ai = model.ownAiAccounts
        .where((entry) => entry.accountId == id)
        .firstOrNull;
    if (ai?.disabled == true || (model.ownAiLoaded && ai == null)) return null;
    return id;
  }

  Future<void> _openDsh((String, String) scope) async {
    final model = widget.model;
    final owner = _intentOwner;
    bool current() =>
        _isVoiceViewCurrent() &&
        identical(widget.model, model) &&
        owner ==
            (
              model,
              model.connectedAccountId,
              model.ownAiSessionContext,
              scope,
            ) &&
        model.selectedConversationId == scope.$1 &&
        _companionId(
              model.conversations.where((c) => c.id == scope.$1).firstOrNull,
            ) ==
            scope.$2;

    if (_dshAttempt != null || !current()) return;
    if (model.supportsVoiceRecording && model.voiceRecording) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('请先结束录音，再打开本机 DSH 助手。')));
      return;
    }
    final open = widget.onOpenDshAssistant;
    if (open == null) {
      showDshUnavailable(context);
      return;
    }
    final attempt = Object();
    setState(() => _dshAttempt = attempt);
    try {
      await open(context, scope.$1, scope.$2);
    } catch (_) {
      if (mounted && identical(_dshAttempt, attempt) && current()) {
        showDshUnavailable(context);
      }
    } finally {
      if (mounted && identical(_dshAttempt, attempt)) {
        setState(() => _dshAttempt = null);
      }
    }
  }

  Future<void> _chooseStarter((String, String) scope) async {
    if (_dshAttempt != null) return;
    final model = widget.model;
    final owner = _intentOwner;
    final draft = model.draft;
    final starter = await chooseChatStarter(context);
    if (starter == null ||
        !_isVoiceViewCurrent() ||
        !identical(model, widget.model) ||
        owner !=
            (
              model,
              model.connectedAccountId,
              model.ownAiSessionContext,
              scope,
            ) ||
        model.selectedConversationId != scope.$1 ||
        _dshAttempt != null ||
        model.draft != draft ||
        model.locked ||
        !model.authenticated ||
        _companionId(
              model.conversations.where((c) => c.id == scope.$1).firstOrNull,
            ) !=
            scope.$2) {
      return;
    }
    final text = '$starter\n$draft';
    model.updateDraft(text);
    composerFocus.requestFocus();
  }

  ImageGenerationSettings? _imageSettings;
  Object? _imageReadKey;
  bool _imageBusy = false;
  String? _imageNotice;
  bool _imageNoticeError = false;

  /// Focus of the real composer field. The focal empty state moves keyboard
  /// focus here as its one honest next step; nothing is sent by itself.
  final composerFocus = FocusNode(debugLabel: 'chat-composer');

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

  /// One-time message entrance bookkeeping (v3: only once, never on scroll).
  /// [_openingMessages] covers the first screenful after a conversation opens;
  /// [_pendingEntranceIds] covers rows that really arrived at the newest edge
  /// later. [_enteredMessageIds] makes every row animate at most once.
  bool _openingMessages = false;
  int _openingEntranceCount = 0;
  final Set<String> _enteredMessageIds = <String>{};
  final Set<String> _pendingEntranceIds = <String>{};

  /// Set by a send from this pane. Kept until the appended row is rendered so
  /// the user's own message is revealed even from deep history.
  bool _revealAfterOwnSend = false;
  bool _ownSendFinished = false;

  /// R3/N1 locate bookkeeping: each published open request is consumed once;
  /// [_locateTargetId] is the row that may carry a key for `ensureVisible`
  /// while locating; [_locatedMessageId] is the row that stays highlighted for
  /// a moment after a real locate.
  ///
  /// R3/M4 three-state locate: [_locateRevision] is the request revision this
  /// pane is currently locating (a newer request supersedes an older loop and
  /// stale callbacks are dropped); [_locateAccountId] pins the locate to the
  /// account that issued it; [_locateUnavailableMessageId] shows the honest
  /// 「原消息暂不可查看」 notice when the target is still missing after the
  /// bounded history load or is recalled/deleted. A failed/ongoing locate never
  /// scrolls to the newest edge and never releases the read position;
  /// [_locateHoldAtNewest] keeps a failure at the already-visible newest edge
  /// from releasing it until the user really leaves and returns.
  static const int _maxLocateAttempts = 200;
  static const Duration _locateHighlight = Duration(milliseconds: 1600);
  int _consumedLocateRevision = 0;
  int _locateRevision = 0;
  String? _locateAccountId;
  String? _locateTargetId;
  String? _locatedMessageId;
  String? _locateUnavailableMessageId;
  bool _locateHoldAtNewest = false;
  Timer? _locateHighlightTimer;
  bool _locateInFlight = false;
  final Map<String, GlobalKey> _locateKeys = <String, GlobalKey>{};

  ModalRoute<dynamic>? _voiceRoute;
  bool _paneActive = true;
  late bool _paneVisible = widget.visible;
  int _favoriteViewRevision = 0;
  int _stickyBannerRevision = 0;
  List<Listenable> _navigationChanges = const [];
  bool _favoriteViewRefreshQueued = false;

  /// Bounded, session-scoped cache for inline chat images. Rows read once;
  /// scrolling and rebuilds reuse it, and a session change drops every byte.
  late final ChatImageStore _imageStore = ChatImageStore(
    readModel: () => widget.model,
  );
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
    final atNewest = messageScroll.offset <= _newestEdgeTolerance;
    _messageListAtNewest = atNewest;
    if (!atNewest) {
      // The user left the newest edge; a failed locate may be released when
      // they genuinely come back to it.
      _locateHoldAtNewest = false;
      return;
    }
    // R3/M4: while locating, the pane itself reports the shown target; a
    // layout/attach notification at the newest edge must not release the read
    // ceiling before the target is actually displayed.
    if (_locateInFlight || _locateHoldAtNewest) return;
    if (_locateUnavailableMessageId != null) {
      setState(() => _locateUnavailableMessageId = null);
    }
    _reportNewestEdge();
  }

  /// R3/N1：聊天回到最新边时释放点击定位的已读上界（运行时才知道是否真有上界）。
  void _reportNewestEdge() {
    final conversationId = widget.model.selectedConversationId;
    if (conversationId == null) return;
    widget.model.chatReachedNewestEdge(conversationId);
  }

  void _scheduleLocate(NotificationOpenRequest request) {
    _locateHighlightTimer?.cancel();
    _locateHighlightTimer = null;
    _locatedMessageId = null;
    _locateKeys.clear();
    _locateRevision = request.revision;
    _locateAccountId = widget.model.connectedAccountId;
    _locateInFlight = true;
    _locateUnavailableMessageId = null;
    _locateHoldAtNewest = false;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) {
        if (_locateRevision == request.revision) _locateInFlight = false;
        return;
      }
      unawaited(_runLocate(request));
    });
  }

  /// Whether this pane still owns the locate for [request] on the same account.
  bool _ownsLocate(NotificationOpenRequest request) =>
      mounted &&
      _locateRevision == request.revision &&
      widget.model.selectedConversationId == request.conversationId &&
      widget.model.connectedAccountId == _locateAccountId;

  /// Drops the locate loop's local state only when it still owns it; a newer
  /// request (or a cleared state) is left untouched.
  void _abandonLocate(NotificationOpenRequest request) {
    if (_locateRevision != request.revision) return;
    if (mounted) {
      setState(_clearLocateState);
    } else {
      _clearLocateState();
    }
  }

  /// Reports that the locate target cannot be displayed. R3/M4: the read
  /// position is preserved (no newest-edge reveal, no read release), only a
  /// live-region notice is shown in the pane.
  void _failLocate(NotificationOpenRequest request) {
    _locateInFlight = false;
    if (!mounted || _locateRevision != request.revision) return;
    setState(() {
      _locateTargetId = null;
      _locatedMessageId = null;
      _locateUnavailableMessageId = request.messageId;
      _locateHoldAtNewest = _messageListAtNewest;
    });
    widget.model.chatLocateFailed(
      request.conversationId,
      messageId: request.messageId,
      seq: request.seq,
      revision: request.revision,
    );
  }

  /// Reveals the located message. The list is reversed and lazily built, so an
  /// older target is approached by jumping one viewport at a time until its row
  /// is built, then aligned with `ensureVisible`.
  ///
  /// R3/M4 three-state locate:
  /// - A target that is not loaded yet is first given one bounded history load
  ///   around its seq; if it is still missing (or it is a recalled/deleted
  ///   row) the pane reports `unavailable`, shows 「原消息暂不可查看」 and keeps
  ///   the current read position (never falls back to the newest edge).
  /// - Only once the target is actually displayed does the pane report `shown`
  ///   so the runtime commits the read through the target seq.
  /// - A target at the newest edge is revealed there and reported as shown +
  ///   newest edge.
  Future<void> _runLocate(NotificationOpenRequest request) async {
    // A newer open request supersedes this loop (the state was reset by
    // `_scheduleLocate`); a disposed pane has nothing to report.
    if (!mounted || _locateRevision != request.revision) return;
    if (!_ownsLocate(request)) {
      _abandonLocate(request);
      return;
    }
    var messages = widget.model.messages;
    var index = messages.indexWhere(
      (message) => message.id == request.messageId,
    );
    if (index < 0) {
      bool loaded = false;
      try {
        loaded = await widget.model.loadMessageHistoryAround(
          conversationId: request.conversationId,
          messageId: request.messageId,
          seq: request.seq,
        );
      } on Object {
        loaded = false;
      }
      if (!mounted || _locateRevision != request.revision) return;
      if (!_ownsLocate(request)) {
        _abandonLocate(request);
        return;
      }
      messages = widget.model.messages;
      index = messages.indexWhere((message) => message.id == request.messageId);
      if (!loaded || index < 0) {
        _failLocate(request);
        return;
      }
    }
    if (messages[index].recalled) {
      // A recalled target is a tombstone, not viewable original content.
      _failLocate(request);
      return;
    }
    if (index == messages.length - 1) {
      // The target is the newest row: reveal the newest edge and commit.
      _locateInFlight = false;
      widget.model.chatLocatedTarget(
        request.conversationId,
        messageId: request.messageId,
        seq: request.seq,
        revision: request.revision,
      );
      _revealNewestEdge();
      _reportNewestEdge();
      return;
    }
    // The target row only carries its locate key after a rebuild.
    setState(() => _locateTargetId = request.messageId);
    for (var attempt = 0; attempt < _maxLocateAttempts; attempt++) {
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted || _locateRevision != request.revision) return;
      if (!_ownsLocate(request)) {
        _abandonLocate(request);
        return;
      }
      // The list may not be attached yet while the shell is still navigating.
      if (!messageScroll.hasClients) continue;
      final target = _locateKeys[request.messageId]?.currentContext;
      if (target != null) {
        if (!target.mounted) break;
        await Scrollable.ensureVisible(target, alignment: 0.5);
        if (!mounted) return;
        if (_locateRevision != request.revision) return;
        if (!_ownsLocate(request)) {
          _abandonLocate(request);
          return;
        }
        _locateInFlight = false;
        widget.model.chatLocatedTarget(
          request.conversationId,
          messageId: request.messageId,
          seq: request.seq,
          revision: request.revision,
        );
        _highlightLocated(request.messageId);
        return;
      }
      final position = messageScroll.position;
      if (position.pixels >= position.maxScrollExtent) break;
      // Step by most of a viewport so the next frame keeps an overlap and never
      // skips the row it is looking for.
      final step = math.max(position.viewportDimension * 0.8, 120.0);
      position.jumpTo(
        math.min(position.pixels + step, position.maxScrollExtent),
      );
    }
    if (!mounted || _locateRevision != request.revision) return;
    if (!_ownsLocate(request)) {
      _abandonLocate(request);
      return;
    }
    // The row was loaded but could not be brought on screen: honest failure,
    // preserve the read position.
    _failLocate(request);
  }

  void _highlightLocated(String messageId) {
    _locateHighlightTimer?.cancel();
    setState(() => _locatedMessageId = messageId);
    _locateHighlightTimer = Timer(_locateHighlight, () {
      if (!mounted) return;
      setState(() {
        _locatedMessageId = null;
        _locateTargetId = null;
      });
      _locateKeys.remove(messageId);
    });
  }

  void _clearLocateState() {
    _locateHighlightTimer?.cancel();
    _locateHighlightTimer = null;
    _locateInFlight = false;
    _locateRevision = 0;
    _locateAccountId = null;
    _locateTargetId = null;
    _locatedMessageId = null;
    _locateUnavailableMessageId = null;
    _locateHoldAtNewest = false;
    _locateKeys.clear();
  }

  /// Sending from this pane always reveals the appended row once it is built.
  /// The send future can complete either before or after that frame, so the
  /// reveal stays armed until the list change is observed (or the send ends
  /// without one).
  Future<void> _sendMessage() async {
    if (_dshAttempt != null) return;
    final draft = widget.model.draft;
    if (_isImageCommand(draft)) {
      await _generateImage();
      return;
    }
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

  static bool _isImageCommand(String raw) {
    final text = raw.trim();
    return text == '/画图' || text.startsWith('/画图 ') || text.startsWith('/画图\n');
  }

  static String _imagePrompt(String raw) {
    final text = raw.trim();
    return text.length <= '/画图'.length
        ? ''
        : text.substring('/画图'.length).trim();
  }

  Future<void> _openImageWorkbench() async {
    if (_imageBusy || _imageSettings?.generateImageVisible != true) return;
    await showImageGenerationWorkbench(
      context,
      onGenerate: (request) => _performImageGeneration(request),
      onOpenModelAccess: () => openModelAccess(context, widget.model),
    );
  }

  Future<void> _generateImage() async {
    final prompt = _imagePrompt(widget.model.draft);
    if (prompt.isEmpty) {
      setState(() {
        _imageNotice = '请在 /画图 后输入提示词';
        _imageNoticeError = true;
      });
      return;
    }
    try {
      await _performImageGeneration(
        ImageGenerationWorkbenchRequest(prompt: prompt, aspectRatio: '1:1'),
      );
      widget.model.updateDraft('');
    } on FormatException catch (error) {
      if (!mounted) return;
      setState(() {
        _imageNotice = error.message;
        _imageNoticeError = true;
      });
    }
  }

  Future<void> _performImageGeneration(
    ImageGenerationWorkbenchRequest request,
  ) async {
    final model = widget.model;
    final conversationId = model.selectedConversationId;
    if (conversationId == null ||
        _imageSettings?.generateImageVisible != true) {
      throw const FormatException('画图工具未绑定或已关闭');
    }
    setState(() {
      _imageBusy = true;
      _imageNotice = null;
      _imageNoticeError = false;
    });
    try {
      final record = await model.generateImageFor(
        conversationId,
        prompt: request.prompt,
        negativePrompt: request.negativePrompt,
        style: request.style,
        aspectRatio: request.aspectRatio,
        seed: request.seed,
      );
      if (record == null) {
        throw const FormatException('画图工具未绑定或已关闭');
      }
      if (!mounted || model.selectedConversationId != conversationId) return;
      setState(() {
        _imageNotice = '图片已生成并发送到当前会话';
        _imageNoticeError = false;
      });
    } on HostRequestException catch (error) {
      throw FormatException(_imageFailureMessage(error));
    } finally {
      if (mounted) setState(() => _imageBusy = false);
    }
  }

  static String _imageFailureMessage(HostRequestException error) {
    final category = error.failure.details['category'];
    if (category is String) {
      return switch (category) {
        'realPerson' => '不支持真人肖像，请修改提示词。',
        'publicFigure' => '不支持公众人物形象，请修改提示词。',
        'minor' => '不支持未成年人形象，请修改提示词。',
        'impersonation' => '不支持冒充他人，请修改提示词。',
        _ => '提示词未通过生图策略，请修改后重试。',
      };
    }
    final cap = error.failure.details['dailyCap'];
    if (cap is int) return '今日生成额度已用完（每日上限 $cap 张）。';
    return switch (error.failure.code) {
      FailureCode.notFound => '画图工具未绑定或已关闭',
      FailureCode.modelUnavailable ||
      FailureCode.unavailable => '生图模型暂不可用；不会自动重复请求。',
      FailureCode.conflict => '上次生成结果未确认；不会自动重复请求。',
      FailureCode.unauthenticated => '登录状态已失效，请重新连接宿主。',
      _ => '生成失败，请检查提示词或稍后重试。',
    };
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
      // R3/N1：打开请求触发的列表重建（shell 会推进 openRevision）不得清掉正在
      // 进行中的定位；只有确实换了会话/账号时才重置。
      if (!_locateInFlight) _clearLocateState();
      _revealAfterOwnSend = false;
      _ownSendFinished = false;
      _enteredMessageIds.clear();
      _pendingEntranceIds.clear();
      _openingMessages = messages.isNotEmpty;
      _openingEntranceCount = 0;
      if (messages.isNotEmpty) {
        // The first screenful gets one short staggered entrance; after this
        // frame no scroll or rebuild may replay it.
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _openingMessages = false;
        });
      }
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
    // A row that really arrived at the newest edge animates once, when it is
    // built. Rows revealed by scrolling history are not in this set.
    if (newestId != null) _pendingEntranceIds.add(newestId);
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

  /// Whether [messageId] should play its one-time entrance now, and which
  /// stagger slot it takes (0 for a row that simply arrived later). Called
  /// from the item builder, so the bookkeeping is synchronous with the build.
  (bool, int) _takeMessageEntrance(String messageId) {
    if (!_enteredMessageIds.add(messageId)) return (false, 0);
    if (_pendingEntranceIds.remove(messageId)) return (true, 0);
    if (_openingMessages && _openingEntranceCount < _maxEntranceItems) {
      final int slot = _openingEntranceCount++;
      return (true, slot);
    }
    return (false, 0);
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

  /// The v3 chat header: back, one identity (avatar + name), one short
  /// connection status, then the existing actions. On a narrow pane (or with
  /// large text) only the primary entries stay inline; the rest stay reachable
  /// from one 「更多」 menu, so the title never gets squeezed out.
  Widget _buildChatHeader({
    required String title,
    required ShellViewModel model,
    required List<_ChatHeaderAction> actions,
    required JyAvatarKind avatarKind,
    required (String, String)? companion,
  }) => LayoutBuilder(
    builder: (context, constraints) {
      // Collapse by available pane width, and also when large text makes the
      // same layout too tight even on a wider pane.
      final textScale = MediaQuery.textScalerOf(context).scale(14) / 14;
      final compact = constraints.maxWidth < 480 || textScale > 1.3;
      final (inline, overflow) = companion != null && actions.length > 1
          ? (const <_ChatHeaderAction>[], actions)
          : _splitHeaderActions(actions, compact);
      final wrapMode = constraints.maxWidth < 316 || textScale > 1.24;
      final modes = companion == null
          ? null
          : ChatIntentSwitch(
              opening: _dshAttempt != null,
              onOpen: () => unawaited(_openDsh(companion)),
            );
      final theme = Theme.of(context);
      final palette = JyPalette.of(context);
      // Only the short status is shown here; the full offline explanation
      // stays in the empty state / queue strip and is not hidden.
      // The status line has fixed height. A snackbar here would cover the
      // composer and swallow an immediate tap on the new tools.
      final status = !model.online
          ? '离线 · 消息将加入待发送队列'
          : companion != null &&
                model.messages.any((m) => m.aiDraft && !m.aiDraftFailed)
          ? '正在回复中'
          : '已连接';
      final avatar = JyAvatar(label: title, size: 40, kind: avatarKind);
      return Material(
        color: palette.slab,
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: JySpace.xs,
            vertical: JySpace.xs,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  if (widget.onBack != null)
                    IconButton(
                      tooltip: '返回会话列表',
                      icon: const Icon(Icons.chevron_left_rounded),
                      onPressed: widget.onBack,
                    ),
                  Padding(
                    padding: EdgeInsetsDirectional.only(
                      start: widget.onBack == null ? JySpace.xs : 0,
                      end: JySpace.sm,
                    ),
                    child: companion != null && widget.onOpenCompanion != null
                        ? IconButton(
                            key: const Key('chat-companion-profile'),
                            padding: EdgeInsets.zero,
                            tooltip: '查看$title的伙伴资料',
                            onPressed: () {
                              if (!_isVoiceViewCurrent() ||
                                  model.selectedConversationId !=
                                      companion.$1) {
                                return;
                              }
                              final current = model.conversations
                                  .where((c) => c.id == companion.$1)
                                  .firstOrNull;
                              if (_companionId(current) == companion.$2) {
                                widget.onOpenCompanion!(companion.$2);
                              }
                            },
                            icon: avatar,
                          )
                        : avatar,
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
                              style: theme.textTheme.titleLarge,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Row(
                            children: [
                              JyStatusDot(online: model.online),
                              const SizedBox(width: JySpace.sm),
                              Flexible(
                                child: Text(
                                  status,
                                  key: const Key('chat-status'),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    color: palette.text2,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                  if (!wrapMode && modes != null) modes,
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
                      icon: const Icon(Icons.more_horiz_rounded),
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
              if (wrapMode && modes != null) modes,
            ],
          ),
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
      _imageReadKey = null;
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
        _imageReadKey = null;
      }
    }
    if (!identical(oldWidget.model, widget.model)) {
      _favoriteViewRevision++;
      _imageReadKey = null;
      _imageStore.reset();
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
    _clearLocateState();
    _imageStore.dispose();
    composer.dispose();
    composerFocus.dispose();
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

  /// Opens the immersive viewer with bytes the inline row already read.
  /// Nothing is fetched here, so a tap never repeats the host read.
  Future<void> _openImageViewer(
    ShellMessage message,
    MessageImage image,
  ) async {
    final model = widget.model;
    if (!mounted || !model.authenticated || model.locked) return;
    await MessageImageViewer.open(
      context,
      image: image,
      name: message.attachmentName ?? '图片',
    );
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

  void _ensureImageRead(String conversationId) {
    final model = widget.model;
    final key = (
      model,
      conversationId,
      model.connectedAccountId,
      model.ownAiSessionContext,
      model.online,
      model.locked,
    );
    if (key == _imageReadKey) return;
    _imageReadKey = key;
    _imageSettings = null;
    _imageNotice = null;
    if (!model.online || model.locked || !model.authenticated) return;
    scheduleMicrotask(() async {
      try {
        final settings = await model.imageGenerationSettingsFor(conversationId);
        if (!mounted || key != _imageReadKey) return;
        setState(() => _imageSettings = settings);
      } catch (_) {
        if (!mounted || key != _imageReadKey) return;
        // A failed capability read fails closed: no visible command and no
        // fallback that would turn /画图 into an ordinary chat message.
        setState(() => _imageSettings = null);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final model = widget.model;
    final conversationId = model.selectedConversationId;
    if (conversationId == null) {
      _dshAttempt = null;
      _intentOwner = null;
      return const StatusPanel(
        fill: true,
        icon: Icons.chat_bubble_outline,
        title: '选择一个会话，开始聊天',
      );
    }
    final messages = model.messages;
    // A new account, conversation or lock state drops every cached image.
    _imageStore.syncSession();
    _ensureImageRead(conversationId);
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
    // R3/N1：每个通知打开请求只消费一次；定位只属于被点开的那个会话，并且只有
    // 聊天表面真正可见时才消费（shell 的导航把面板变为可见后才定位）。
    final openRequest = model.notificationOpenRequest;
    if (openRequest != null &&
        widget.visible &&
        openRequest.hasLocate &&
        openRequest.conversationId == conversationId &&
        openRequest.revision != _consumedLocateRevision) {
      _consumedLocateRevision = openRequest.revision;
      _scheduleLocate(openRequest);
    }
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
    final companionId = _companionId(selectedConversation);
    final companion = companionId == null
        ? null
        : (conversationId, companionId);
    final owner = (
      model,
      model.connectedAccountId,
      model.ownAiSessionContext,
      companion,
    );
    if (_intentOwner != owner) {
      _dshAttempt = null;
      _intentOwner = owner;
    }
    // A direct chat names its peer (private remark first, then default name).
    final title = selected.isEmpty ? '聊天' : selected.first.displayTitle;
    final attachmentName = model.selectedAttachmentName;
    final canManageAttachment =
        model.authenticated &&
        !model.busy &&
        !model.locked &&
        _dshAttempt == null;
    final canSendAttachment = canManageAttachment && model.online;
    final collapseAttachments =
        companion != null || model.supportsVoiceRecording;
    // Inline images follow the same session gates as an explicit read: no
    // bytes are requested while locked, signed out, offline or busy.
    final imageAccess = !model.authenticated
        ? ChatImageAccess.signedOut
        : model.locked
        ? ChatImageAccess.locked
        : !model.online
        ? ChatImageAccess.offline
        : model.busy
        ? ChatImageAccess.busy
        : ChatImageAccess.ready;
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
      // A direct chat with a known peer offers the private remark editor. It
      // is a local-only note: nothing typed here is sent to the host. The
      // editor needs the peer's account id, so a chat whose member pair is
      // not known (a cached chat before the next host read) has no entry.
      if (selectedConversation?.peer case final ShellPeer peer
          when peer.canEditRemark)
        _ChatHeaderAction(
          key: const Key('open-peer-remark'),
          tooltip: '备注',
          icon: Icons.edit_outlined,
          primary: true,
          onPressed: !model.busy && !model.locked
              ? () {
                  if (!_isVoiceViewCurrent()) return;
                  showPeerRemarkDialog(context, model: model, peer: peer);
                }
              : null,
        ),
    ];
    // ai 光核 / 群头像 / 单人身份：头部与空会话焦点共用同一判断（v3 5.1）。
    final bool partnerDirect =
        !isGroup && model.partnerConversationId == conversationId;
    final bool peerIsAi =
        companion != null ||
        (selectedConversation?.peer?.isAi ?? partnerDirect);
    final JyAvatarKind avatarKind = isGroup
        ? JyAvatarKind.group
        : peerIsAi
        ? JyAvatarKind.ai
        : JyAvatarKind.person;
    final _ChatMessageEnv messageEnv = _ChatMessageEnv(
      model: model,
      conversationId: conversationId,
      isGroup: isGroup,
      partnerDirect: peerIsAi && !isGroup,
      imageAccess: imageAccess,
      pluginCards: pluginCards,
      showVoice: showVoice,
      showAssistantVoice: showAssistantVoice,
      voice: voice,
      assistantVoice: assistantVoice,
      playbackActive: playbackActive,
      favoriteContext: favoriteContext,
      favoriteViewRevision: favoriteViewRevision,
      favoriteViewIsCurrent: favoriteViewIsCurrent,
      operationsContext: operationsContext,
      operationsViewIsCurrent: operationsViewIsCurrent,
    );
    // 时间胶囊和相邻气泡的合并一起算：胶囊把两段消息分开，跨胶囊不合并。
    final List<bool> joinedAbove = List<bool>.filled(messages.length, false);
    final List<bool> joinedBelow = List<bool>.filled(messages.length, false);
    final List<String?> timeCapsules = List<String?>.filled(
      messages.length,
      null,
    );
    for (var i = 0; i < messages.length; i++) {
      final message = messages[i];
      final at = message.sentAt;
      if (at != null && _needsTimeCapsule(messages, i)) {
        timeCapsules[i] = _timeCapsuleLabel(at);
      }
      if (i == 0 || timeCapsules[i] != null) continue;
      if (_canJoinMessages(messages[i - 1], message, isGroup: isGroup)) {
        joinedAbove[i] = true;
        joinedBelow[i - 1] = true;
      }
    }

    final chatView = Column(
      children: [
        _buildChatHeader(
          title: title,
          model: model,
          actions: chatActions,
          avatarKind: avatarKind,
          companion: companion,
        ),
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
        if (model.queuedWaitingCount > 0)
          _QueueStrip(count: model.queuedWaitingCount),
        Expanded(
          child: messages.isEmpty
              // 空会话是这一页的焦点（v3 5.1），不是一块卡片；文案与旧面板
              // 逐字一致，在线时只多一个真实的下一步：把焦点放进输入框。
              ? _ChatFocalEmpty(
                  key: ValueKey(('no-messages', conversationId)),
                  title: title,
                  kind: avatarKind,
                  online: model.online,
                  detail: model.online
                      ? '发一条消息，开始这段对话。'
                      : '离线时发出的文字消息会先排队，联网后会自动尝试发送。',
                  canStart:
                      model.authenticated &&
                      model.online &&
                      !model.locked &&
                      !model.busy,
                  onStart: composerFocus.requestFocus,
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
                  padding: const EdgeInsetsDirectional.fromSTEB(
                    JySpace.lg,
                    JySpace.md,
                    JySpace.lg,
                    JySpace.md,
                  ),
                  itemCount: messages.length,
                  findChildIndexCallback: (key) => key is ValueKey<String>
                      ? messageIndices[key.value]
                      : null,
                  itemBuilder: (context, index) {
                    final messageIndex = messages.length - 1 - index;
                    final message = messages[messageIndex];
                    final (bool animate, int staggerIndex) =
                        _takeMessageEntrance(message.id);
                    Widget row = _buildMessageRow(
                      context,
                      messageEnv,
                      message: message,
                      joinedAbove: joinedAbove[messageIndex],
                      joinedBelow: joinedBelow[messageIndex],
                      timeCapsule: timeCapsules[messageIndex],
                      animate: animate,
                      staggerIndex: staggerIndex,
                    );
                    if (_locatedMessageId == message.id) {
                      row = Container(
                        key: Key('message-locate-${message.id}'),
                        color: JyPalette.of(context).signal
                            .withValues(alpha: 0.12),
                        child: row,
                      );
                    }
                    if (_locateTargetId == message.id) {
                      row = KeyedSubtree(
                        key: _locateKeys.putIfAbsent(message.id, GlobalKey.new),
                        child: row,
                      );
                    }
                    return KeyedSubtree(key: ValueKey(message.id), child: row);
                  },
                ),
        ),
        // R3/M4 定位失败：搜索/通知定位的目标在补拉历史后仍不可查看（或已撤回/删除）
        // 时如实提示，保留当前滚动与阅读位置，绝不回最新边清未读。
        if (_locateUnavailableMessageId != null)
          Padding(
            key: const Key('message-locate-unavailable'),
            padding: const EdgeInsetsDirectional.fromSTEB(
              JySpace.lg,
              JySpace.sm,
              JySpace.lg,
              0,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const JyBanner(
                  kind: JyBannerKind.info,
                  message: '原消息暂不可查看',
                  messageKey: Key('message-locate-unavailable-message'),
                ),
                Padding(
                  padding: const EdgeInsets.only(top: JySpace.xs),
                  child: Text(
                    '目标消息可能已被撤回或删除；已保留当前阅读位置，回到最新消息后才继续推进已读。',
                    key: const Key('message-locate-unavailable-detail'),
                    style: Theme.of(context).textTheme.bodySmall
                        ?.copyWith(color: JyPalette.of(context).text3),
                  ),
                ),
              ],
            ),
          ),
        // 浮动输入胶囊（v3 2.2.4）：overlay 面、左右内缩、离底留白。待发附件
        // 条和「提及 AI 并发送」在胶囊上方，仍沿用原来的控件与文案。
        Padding(
          padding: const EdgeInsetsDirectional.fromSTEB(
            JySpace.md,
            JySpace.sm,
            JySpace.md,
            JySpace.md,
          ),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: _chatContentMaxWidth),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (isGroup)
                    Align(
                      alignment: AlignmentDirectional.centerEnd,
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
                      padding: const EdgeInsets.symmetric(
                        horizontal: JySpace.xs,
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: Tooltip(
                              message: attachmentName,
                              child: Text(
                                attachmentName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(context).textTheme.bodyMedium
                                    ?.copyWith(
                                      color: JyPalette.of(context).text2,
                                    ),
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
                                ? () async {
                                    if (_dshAttempt == null) {
                                      await model.sendSelectedAttachment();
                                    }
                                  }
                                : null,
                            child: const Text('发送附件'),
                          ),
                        ],
                      ),
                    ),
                  if (_imageBusy)
                    Semantics(
                      label: '正在生成并发送图片',
                      child: const LinearProgressIndicator(minHeight: 2),
                    ),
                  if (_imageNotice != null)
                    Semantics(
                      liveRegion: true,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: JySpace.xs,
                          vertical: JySpace.xs,
                        ),
                        child: Text(
                          _imageNotice!,
                          style: Theme.of(context).textTheme.bodySmall
                              ?.copyWith(
                                color: _imageNoticeError
                                    ? Theme.of(context).colorScheme.error
                                    : JyPalette.of(context).text2,
                              ),
                        ),
                      ),
                    ),
                  if (_imageNotice != null &&
                      _imageNoticeError &&
                      isImageConfigDeadEnd(_imageNotice!))
                    Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: TextButton(
                        key: const Key('chat-image-open-model-access'),
                        onPressed: () => openModelAccess(context, widget.model),
                        child: const Text('去配置生图模型'),
                      ),
                    ),
                  if (widget.plugins != null)
                    SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: PluginSlotView(
                        controller: widget.plugins!,
                        slot: 'conversation.composer.actions',
                      ),
                    ),
                  JySlab(
                    key: const Key('chat-composer-capsule'),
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
                              if (collapseAttachments)
                                PopupMenuButton<_ChatAttachment>(
                                  key: const Key('chat-add-attachment'),
                                  tooltip: '添加附件',
                                  icon: const Icon(
                                    Icons.add_circle_outline_rounded,
                                  ),
                                  enabled: canManageAttachment,
                                  onSelected: (item) {
                                    if (!operationsViewIsCurrent() ||
                                        model.connectedAccountId !=
                                            favoriteAccount ||
                                        model.ownAiSessionContext !=
                                            favoriteSession ||
                                        model.busy) {
                                      return;
                                    }
                                    switch (item) {
                                      case _ChatAttachment.image:
                                        attach('image');
                                      case _ChatAttachment.file:
                                        attach('file');
                                      case _ChatAttachment.flash:
                                        if (model.online &&
                                            model.supportsFlashPhoto) {
                                          model.sendFlashPhoto();
                                        }
                                      case _ChatAttachment.generate:
                                        if (model.online &&
                                            !_imageBusy &&
                                            _imageSettings
                                                    ?.generateImageVisible ==
                                                true) {
                                          _openImageWorkbench();
                                        }
                                    }
                                  },
                                  itemBuilder: (context) => [
                                    const PopupMenuItem(
                                      value: _ChatAttachment.image,
                                      child: Text('添加图片'),
                                    ),
                                    const PopupMenuItem(
                                      value: _ChatAttachment.file,
                                      child: Text('添加文件'),
                                    ),
                                    if (model.supportsFlashPhoto)
                                      PopupMenuItem(
                                        key: const Key('send-flash-photo'),
                                        value: _ChatAttachment.flash,
                                        enabled: canSendAttachment,
                                        child: const Text('发送闪照（查看后销毁）'),
                                      ),
                                    if (_imageSettings?.generateImageVisible ==
                                        true)
                                      PopupMenuItem(
                                        key: const Key(
                                          'image-generation-command',
                                        ),
                                        value: _ChatAttachment.generate,
                                        enabled: model.online && !_imageBusy,
                                        child: const Text('/画图 · 打开生图工作台'),
                                      ),
                                  ],
                                ),
                              if (!collapseAttachments) ...[
                                if (model.supportsFlashPhoto)
                                  IconButton(
                                    key: const Key('send-flash-photo'),
                                    tooltip: '发送闪照（查看后销毁）',
                                    onPressed: canSendAttachment && !model.busy
                                        ? model.sendFlashPhoto
                                        : null,
                                    icon: const Icon(Icons.visibility_outlined),
                                  ),
                                if (_imageSettings?.generateImageVisible ==
                                    true)
                                  IconButton(
                                    key: const Key('image-generation-command'),
                                    tooltip: '/画图 · 打开生图工作台',
                                    onPressed: model.online && !_imageBusy
                                        ? _openImageWorkbench
                                        : null,
                                    icon: const Icon(Icons.brush_outlined),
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
                              ],
                              Expanded(
                                child: TextField(
                                  key: const Key('composer'),
                                  controller: composer,
                                  focusNode: composerFocus,
                                  minLines: 1,
                                  maxLines: 5,
                                  style: Theme.of(context).textTheme.bodyLarge,
                                  // Stays enabled while busy: disabling it
                                  // drops focus and closes the keyboard
                                  // mid-typing. Only sending waits.
                                  onChanged: model.updateDraft,
                                  decoration: InputDecoration(
                                    hintText: companion == null
                                        ? '输入消息'
                                        : '给$title发消息…',
                                    hintMaxLines: 1,
                                    // 胶囊本身就是输入面：主题的描边输入框
                                    // 会把「盒子里再套一个盒子」，这里全部去掉。
                                    border: InputBorder.none,
                                    enabledBorder: InputBorder.none,
                                    focusedBorder: InputBorder.none,
                                    disabledBorder: InputBorder.none,
                                    errorBorder: InputBorder.none,
                                    focusedErrorBorder: InputBorder.none,
                                    filled: false,
                                    isDense: true,
                                    contentPadding: const EdgeInsets.symmetric(
                                      horizontal: JySpace.sm,
                                      vertical: JySpace.md,
                                    ),
                                  ),
                                ),
                              ),
                              if (companion != null)
                                IconButton(
                                  key: const Key('chat-intent-tools'),
                                  tooltip: '任务模板与聊天开场白',
                                  icon: const Icon(Icons.edit_note_rounded),
                                  onPressed: _dshAttempt == null
                                      ? () => _chooseStarter(companion)
                                      : null,
                                ),
                              if (model.supportsVoiceRecording)
                                VoiceRecorderControl(
                                  recording: false,
                                  enabled: canRecord,
                                  onStart: model.startVoiceRecording,
                                  onStop: model.stopVoiceRecording,
                                  onCancel: model.cancelVoiceRecording,
                                ),
                              const SizedBox(width: JySpace.xs),
                              // 按下有 80ms 的按压反馈；禁用时不反馈，也不抢
                              // IconButton 自己的 onPressed。
                              JyPressable(
                                pressedScale: 0.92,
                                borderRadius: const BorderRadius.all(
                                  Radius.circular(JySpace.xxl),
                                ),
                                enabled:
                                    !model.busy &&
                                    !_imageBusy &&
                                    _dshAttempt == null &&
                                    model.draft.trim().isNotEmpty,
                                child: IconButton.filled(
                                  tooltip: '发送',
                                  onPressed:
                                      model.busy ||
                                          _imageBusy ||
                                          _dshAttempt != null ||
                                          model.draft.trim().isEmpty
                                      ? null
                                      : _sendMessage,
                                  icon: const Icon(Icons.send),
                                ),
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
          ),
        ),
      ],
    );
    return ChatWorkspaceGuard(opening: _dshAttempt != null, child: chatView);
  }

  /// One message row: optional centered time capsule, the bubble itself, and
  /// the honest status / edit marker / 48dp actions below it. Consecutive
  /// same-direction rows tighten to 4dp and square their touching corners.
  Widget _buildMessageRow(
    BuildContext context,
    _ChatMessageEnv env, {
    required ShellMessage message,
    required bool joinedAbove,
    required bool joinedBelow,
    required String? timeCapsule,
    required bool animate,
    required int staggerIndex,
  }) {
    final palette = JyPalette.of(context);
    final textTheme = Theme.of(context).textTheme;
    final bool outgoing = message.outgoing;
    final bool recalled = message.recalled;
    return _ChatMessageEntrance(
      animate: animate,
      staggerIndex: staggerIndex,
      child: LayoutBuilder(
        builder: (context, constraints) {
          // 气泡最大 = 可用宽 80%，且 ≤560；图片缩略图有固定宽度，窄屏时
          // 至少给它留出可用的最小宽度，避免溢出。
          final showFace = env.partnerDirect && !outgoing && !recalled;
          final double available =
              math.min(constraints.maxWidth, _chatContentMaxWidth) -
              (showFace ? 38 : 0);
          final double bubbleMax = math.min(
            available,
            math.max(
              _bubbleMinWidth,
              math.min(available * 0.8, _bubbleMaxWidth),
            ),
          );
          final hasActions = _hasMessageActions(env, message);
          final action = hasActions
              ? IconButton(
                  key: Key('message-actions-${message.id}'),
                  tooltip: '消息操作',
                  onPressed: () => _openMessageActions(
                    message,
                    expectedContext: env.operationsContext!,
                    viewIsCurrent: env.operationsViewIsCurrent,
                  ),
                  icon: const Icon(Icons.more_horiz, size: 19),
                  style: IconButton.styleFrom(
                    foregroundColor: palette.text2,
                    minimumSize: const Size.square(JySpace.touchTarget),
                  ),
                )
              : null;
          final Widget bubble = Container(
            key: Key('message-bubble-${message.id}'),
            constraints: BoxConstraints(maxWidth: bubbleMax),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: ShapeDecoration(
              // A local echo is the same bubble, visibly not yet confirmed.
              color: recalled
                  ? palette.raised
                  : outgoing
                  ? (message.pending
                        ? Color.lerp(palette.slab, palette.signalSoft, .65)
                        : palette.signalSoft)
                  : palette.slab,
              shape: _bubbleShape(
                mine: outgoing,
                joinedAbove: joinedAbove,
                joinedBelow: joinedBelow,
                border: outgoing && !recalled
                    ? BorderSide.none
                    : BorderSide(color: palette.hairline),
              ),
            ),
            child: _buildMessageContent(
              context,
              env,
              message,
              outgoing: outgoing,
              recalled: recalled,
              textTheme: textTheme,
              palette: palette,
            ),
          );
          final Widget? footer = _buildMessageFooter(
            context,
            env,
            message,
            outgoing: outgoing,
            textTheme: textTheme,
            palette: palette,
          );
          final Widget block = Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (timeCapsule != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: JySpace.sm),
                  child: Center(
                    child: _TimeCapsule(
                      messageId: message.id,
                      label: timeCapsule,
                    ),
                  ),
                ),
              Align(
                alignment: outgoing
                    ? AlignmentDirectional.centerEnd
                    : AlignmentDirectional.centerStart,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    if (showFace)
                      SizedBox(
                        width: 38,
                        child: joinedBelow
                            ? null
                            : Align(
                                alignment: AlignmentDirectional.centerStart,
                                child: ExcludeSemantics(
                                  child: CircleAvatar(
                                    key: Key('chat-reply-avatar-${message.id}'),
                                    radius: 15,
                                    backgroundColor: palette.signalSoft,
                                    foregroundColor: palette.onSignalSoft,
                                    child: const Icon(
                                      Icons.smart_toy_outlined,
                                      size: 17,
                                    ),
                                  ),
                                ),
                              ),
                      ),
                    if (outgoing && action != null) action,
                    Flexible(child: ChatBubbleFeedback(child: bubble)),
                    if (!outgoing && action != null) action,
                  ],
                ),
              ),
              if (footer != null)
                Align(
                  alignment: outgoing
                      ? AlignmentDirectional.centerEnd
                      : AlignmentDirectional.centerStart,
                  child: ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: bubbleMax),
                    child: footer,
                  ),
                ),
            ],
          );
          return Padding(
            padding: EdgeInsets.only(
              // A visible status/edit row belongs to the bubble above it: keep
              // it close to that bubble and open the gap before the next one,
              // so the label can never read as the next bubble's state.
              bottom: footer != null
                  ? JySpace.sm
                  : joinedBelow
                  ? JySpace.xs
                  : JySpace.lg,
            ),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(
                  maxWidth: _chatContentMaxWidth,
                ),
                child: block,
              ),
            ),
          );
        },
      ),
    );
  }

  /// The bubble body: every existing message kind and behaviour is kept; only
  /// the typography, colours and the 48dp action target move outside.
  Widget _buildMessageContent(
    BuildContext context,
    _ChatMessageEnv env,
    ShellMessage message, {
    required bool outgoing,
    required bool recalled,
    required TextTheme textTheme,
    required JyPalette palette,
  }) {
    final model = env.model;
    final Color ink = outgoing ? palette.onSignalSoft : palette.text1;
    Widget plainText() => SelectableText(
      message.text,
      style: textTheme.bodyLarge?.copyWith(color: ink, height: 1.45),
    );
    final pluginCard = message.operationEligible && !message.recalled
        ? env.pluginCards[message.id]
        : null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (recalled)
          Text(
            '消息已撤回',
            key: Key('message-recalled-${message.id}'),
            style: textTheme.bodyLarge?.copyWith(
              fontStyle: FontStyle.italic,
              color: palette.text2,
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
            style: textTheme.bodyLarge?.copyWith(color: ink),
          )
        else if (pluginCard != null && widget.plugins != null)
          PluginMessageCardView(
            controller: widget.plugins!,
            content: pluginCard,
            fallback: plainText(),
          )
        else if (message.fileAttachment)
          // R3/A3: canonical `file` messages render the shared download card
          // (deterministic refId from the message id); names stay safe.
          ChatFileDownloadCard(
            model: model,
            messageId: message.id,
            conversationId: env.conversationId,
            name: message.attachmentName,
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
              icon: const Icon(Icons.visibility_outlined, size: 18),
              label: const Text('查看闪照（仅一次）'),
            ),
          ),
        if (!message.recalled &&
            message.generated &&
            message.generatedLabel != null)
          Padding(
            padding: const EdgeInsets.only(top: JySpace.xs),
            child: Semantics(
              label: 'AI 生成图片',
              child: Container(
                key: Key('generated-label-${message.id}'),
                padding: const EdgeInsets.symmetric(
                  horizontal: JySpace.sm,
                  vertical: JySpace.xs,
                ),
                decoration: BoxDecoration(
                  border: Border.all(color: palette.hairline),
                  borderRadius: BorderRadius.circular(JySpace.xs),
                ),
                child: Text(
                  message.generatedLabel!,
                  style: textTheme.labelMedium?.copyWith(color: palette.text2),
                ),
              ),
            ),
          ),
        if (!message.recalled &&
            message.imageAttachment &&
            message.attachmentId != null)
          Padding(
            padding: const EdgeInsets.only(top: JySpace.sm),
            child: ChatImagePreview(
              store: _imageStore,
              messageId: message.id,
              name: message.attachmentName,
              access: env.imageAccess,
              onOpen: (MessageImage image) => _openImageViewer(message, image),
            ),
          ),
        if (!message.recalled && env.showVoice && message.voiceAttachment)
          // Playback and transcription share one wrapped row so an extra
          // control never pushes the oldest bubbles out of the pane.
          Wrap(
            crossAxisAlignment: WrapCrossAlignment.start,
            spacing: JySpace.sm,
            runSpacing: JySpace.xs,
            children: [
              VoiceMessagePlaybackControl(
                messageId: message.id,
                phase: env.voice?.messageId == message.id
                    ? env.voice?.phase
                    : null,
                onPlay: model.online && !model.busy && !env.playbackActive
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
                        viewIsCurrent: _voiceViewIsCurrent,
                      )
                    : null,
              ),
            ],
          ),
        if (!message.recalled &&
            env.showAssistantVoice &&
            message.assistantVoiceEligible)
          AssistantReadAloudControl(
            messageId: message.id,
            phase: env.assistantVoice?.messageId == message.id
                ? env.assistantVoice?.phase
                : null,
            onPlay: model.online && !model.busy && !env.playbackActive
                ? () => _playAssistantVoice(message)
                : null,
            onStop: _stopAssistantVoice,
          ),
        if (!message.recalled && message.sentAt != null)
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Text(
              _messageClock(message.sentAt!),
              key: Key('chat-sent-time-${message.id}'),
              style: textTheme.labelSmall?.copyWith(
                color: outgoing ? palette.onSignalSoft : palette.text2,
                fontFeatures: JyTypography.tabularFigures,
              ),
            ),
          ),
        if (!message.recalled &&
            !_hasMessageActions(env, message) &&
            message.favoriteEligible &&
            env.favoriteContext != null &&
            env.favoriteViewIsCurrent())
          MessageFavoriteAction(
            key: ValueKey((
              env.favoriteViewRevision,
              env.favoriteContext,
              env.conversationId,
              message.id,
            )),
            model: model,
            conversationId: env.conversationId,
            messageId: message.id,
            expectedContext: env.favoriteContext!,
            viewIsCurrent: env.favoriteViewIsCurrent,
          ),
      ],
    );
  }

  bool _hasMessageActions(_ChatMessageEnv env, ShellMessage message) =>
      !message.recalled &&
      env.operationsContext != null &&
      (message.canCopy ||
          message.canEdit ||
          message.canRecall ||
          (message.operationEligible &&
              (env.model.supportsChatPins ||
                  env.model.supportsMessageReactions)));

  // Status stays directly below its bubble. Normal messages need no extra row.
  Widget? _buildMessageFooter(
    BuildContext context,
    _ChatMessageEnv env,
    ShellMessage message, {
    required bool outgoing,
    required TextTheme textTheme,
    required JyPalette palette,
  }) {
    if (message.recalled) return null;
    final model = env.model;
    final String status = message.status.trim();
    final bool showStatus = status.isNotEmpty && status != '已发送';
    final bool showEdited = message.edited;
    final bool showRetry = message.retryable && message.clientMsgId != null;
    if (!showStatus && !showEdited && !showRetry) return null;
    return Padding(
      padding: const EdgeInsets.only(top: 2),
      child: Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: JySpace.sm,
        runSpacing: JySpace.xs,
        children: [
          if (showStatus)
            Text(
              status,
              key: Key('message-status-${message.id}'),
              style: textTheme.bodySmall?.copyWith(
                color: _statusColor(palette, status),
              ),
            ),
          if (message.aiDraft && !message.aiDraftFailed)
            // A static marker on purpose: the preview is already animated by
            // the streaming text itself, and an endless spinner would keep the
            // pane from ever settling. A failed preview is finished, so it
            // shows its reason only.
            Icon(
              Icons.more_horiz,
              key: Key('ai-draft-progress-${message.id}'),
              size: 16,
              color: palette.text3,
            ),
          if (showRetry)
            TextButton(
              key: Key('message-retry-${message.id}'),
              onPressed: model.busy
                  ? null
                  : () => model.retryFailedMessage(message.clientMsgId!),
              style: TextButton.styleFrom(
                minimumSize: const Size.square(JySpace.touchTarget),
                padding: const EdgeInsets.symmetric(horizontal: JySpace.sm),
              ),
              child: const Text('重试'),
            ),
          if (showEdited)
            Text(
              '已编辑',
              key: Key('message-edited-${message.id}'),
              style: textTheme.bodySmall?.copyWith(color: palette.text3),
            ),
        ],
      ),
    );
  }
}

/// Build-scope values every message row needs, kept together so the item
/// builder stays readable and nothing is recomputed per row.
class _ChatMessageEnv {
  const _ChatMessageEnv({
    required this.model,
    required this.conversationId,
    required this.isGroup,
    required this.partnerDirect,
    required this.imageAccess,
    required this.pluginCards,
    required this.showVoice,
    required this.showAssistantVoice,
    required this.voice,
    required this.assistantVoice,
    required this.playbackActive,
    required this.favoriteContext,
    required this.favoriteViewRevision,
    required this.favoriteViewIsCurrent,
    required this.operationsContext,
    required this.operationsViewIsCurrent,
  });

  final ShellViewModel model;
  final String conversationId;
  final bool isGroup;
  final bool partnerDirect;
  final ChatImageAccess imageAccess;
  final Map<String, PluginMessageCardContent> pluginCards;
  final bool showVoice;
  final bool showAssistantVoice;
  final ShellVoicePlayback? voice;
  final ShellVoicePlayback? assistantVoice;
  final bool playbackActive;
  final Object? favoriteContext;
  final int favoriteViewRevision;
  final bool Function() favoriteViewIsCurrent;
  final Object? operationsContext;
  final bool Function() operationsViewIsCurrent;
}

/// One short message entrance: fade in and rise 8dp over 220ms (plus a 30ms
/// stagger for the first screenful). It runs only when the row really arrived
/// once; reduced motion shows the row at once. The controller is finite, so
/// no test or frame loop can be held open by it.
class _ChatMessageEntrance extends StatefulWidget {
  const _ChatMessageEntrance({
    required this.animate,
    required this.staggerIndex,
    required this.child,
  });

  final bool animate;
  final int staggerIndex;
  final Widget child;

  @override
  State<_ChatMessageEntrance> createState() => _ChatMessageEntranceState();
}

class _ChatMessageEntranceState extends State<_ChatMessageEntrance>
    with SingleTickerProviderStateMixin {
  AnimationController? _controller;
  bool _decided = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_decided) {
      if (JyMotion.reducedOf(context) && _controller != null) {
        _controller!.dispose();
        _controller = null;
      }
      return;
    }
    _decided = true;
    if (!widget.animate || JyMotion.reducedOf(context)) return;
    _controller = AnimationController(
      vsync: this,
      duration:
          JyDurations.standard + JyDurations.stagger * widget.staggerIndex,
    )..forward();
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    if (controller == null) return widget.child;
    final double start = widget.staggerIndex == 0
        ? 0
        : ((JyDurations.stagger * widget.staggerIndex).inMicroseconds /
                  controller.duration!.inMicroseconds)
              .clamp(0.0, 0.9);
    final Interval interval = Interval(start, 1, curve: JyCurves.enter);
    return RepaintBoundary(
      child: AnimatedBuilder(
        animation: controller,
        child: widget.child,
        builder: (BuildContext context, Widget? child) {
          final double t = interval.transform(controller.value);
          return Opacity(
            opacity: t,
            child: Transform.translate(
              offset: Offset(0, 8 * (1 - t)),
              child: child,
            ),
          );
        },
      ),
    );
  }
}

/// A centered time capsule: caption size, text3, tabular digits, quiet pill.
class _TimeCapsule extends StatelessWidget {
  const _TimeCapsule({required this.messageId, required this.label});

  final String messageId;
  final String label;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    return DecoratedBox(
      decoration: ShapeDecoration(color: palette.raised, shape: JyShapes.pill),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: JySpace.md,
          vertical: 3,
        ),
        child: Text(
          label,
          key: Key('message-time-$messageId'),
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
            color: palette.text3,
            fontFeatures: JyTypography.tabularFigures,
          ),
        ),
      ),
    );
  }
}

/// The focal empty conversation. Identity + one short honest line + (only
/// while sending is really possible) one next step that focuses the composer.
/// Offline never looks online: a grey dot and the queued-message explanation
/// are shown instead of an action.
class _ChatFocalEmpty extends StatefulWidget {
  const _ChatFocalEmpty({
    super.key,
    required this.title,
    required this.kind,
    required this.online,
    required this.detail,
    required this.canStart,
    required this.onStart,
  });

  final String title;
  final JyAvatarKind kind;
  final bool online;
  final String detail;
  final bool canStart;
  final VoidCallback onStart;

  @override
  State<_ChatFocalEmpty> createState() => _ChatFocalEmptyState();
}

class _ChatFocalEmptyState extends State<_ChatFocalEmpty>
    with SingleTickerProviderStateMixin {
  AnimationController? _entrance;
  bool _decided = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_decided) {
      if (JyMotion.reducedOf(context) && _entrance != null) {
        _entrance!.dispose();
        _entrance = null;
      }
      return;
    }
    _decided = true;
    // 每页只有焦点拥有较强运动：空会话首次出现时一次 480ms 淡入上浮；
    // 减少动效时直接显示，返回或重建不重播。
    if (JyMotion.reducedOf(context)) return;
    _entrance = AnimationController(
      vsync: this,
      duration: JyDurations.focalEnter,
    )..forward();
  }

  @override
  void dispose() {
    _entrance?.dispose();
    super.dispose();
  }

  Widget _panel(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final identity = JyAvatar(label: widget.title, size: 80, kind: widget.kind);
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 380),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: JySpace.xxl,
          vertical: JySpace.xxl,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            identity,
            const SizedBox(height: JySpace.xl),
            Text(
              widget.title,
              key: const Key('chat-empty-title'),
              textAlign: TextAlign.center,
              style: text.headlineSmall?.copyWith(color: palette.text1),
            ),
            const SizedBox(height: JySpace.sm),
            if (!widget.online) ...[
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  JyStatusDot(online: false),
                  const SizedBox(width: JySpace.sm),
                  Text(
                    '当前离线',
                    key: const Key('chat-empty-offline'),
                    style: text.bodySmall?.copyWith(color: palette.text2),
                  ),
                ],
              ),
              const SizedBox(height: JySpace.sm),
            ],
            Text(
              '还没有消息',
              key: const Key('chat-empty-state'),
              textAlign: TextAlign.center,
              style: text.titleMedium?.copyWith(color: palette.text2),
            ),
            const SizedBox(height: JySpace.xs),
            Text(
              widget.detail,
              textAlign: TextAlign.center,
              style: text.bodyMedium?.copyWith(color: palette.text2),
            ),
            if (widget.canStart) ...[
              const SizedBox(height: JySpace.xl),
              OutlinedButton.icon(
                key: const Key('chat-empty-start'),
                onPressed: widget.onStart,
                icon: const Icon(Icons.keyboard_alt_outlined, size: 20),
                label: const Text('写第一条消息'),
              ),
            ],
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final controller = _entrance;
    Widget panel = _panel(context);
    if (controller != null) {
      panel = AnimatedBuilder(
        animation: controller,
        child: panel,
        builder: (BuildContext context, Widget? child) {
          final double t = JyCurves.enter.transform(controller.value);
          return Opacity(
            opacity: t,
            child: Transform.translate(
              offset: Offset(0, 12 * (1 - t)),
              child: child,
            ),
          );
        },
      );
    }
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) =>
          SingleChildScrollView(
            primary: false,
            child: ConstrainedBox(
              constraints: BoxConstraints(
                minHeight: constraints.hasBoundedHeight
                    ? constraints.maxHeight
                    : 0,
              ),
              child: Center(child: panel),
            ),
          ),
    );
  }
}

/// The queued-message strip. It states the real queue count and the existing
/// promise; no animation and no colour alone carries the meaning.
class _QueueStrip extends StatelessWidget {
  const _QueueStrip({required this.count});

  final int count;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(
        JySpace.lg,
        JySpace.xs,
        JySpace.lg,
        0,
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          ExcludeSemantics(
            child: Icon(
              Icons.cloud_upload_outlined,
              size: 16,
              color: palette.text3,
            ),
          ),
          const SizedBox(width: JySpace.sm),
          Flexible(
            child: Text(
              '$count 条待发送 · 联网后自动重试',
              key: const Key('queue-status'),
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: palette.text3),
            ),
          ),
        ],
      ),
    );
  }
}

/// Delivery-state colour: failure is danger, a real wait is warning, anything
/// else stays secondary. The text itself always says what happened.
Color _statusColor(JyPalette palette, String status) {
  if (status.contains('失败')) return palette.danger;
  if (status.contains('等待') ||
      status.contains('补传') ||
      status.contains('重试') ||
      status.contains('发送中') ||
      status.contains('正在回复') ||
      status.contains('离线')) {
    return palette.warning;
  }
  return palette.text3;
}

String _messageClock(DateTime at) {
  final local = at.toLocal();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${two(local.hour)}:${two(local.minute)}';
}

/// A chat bubble shape with per-corner radii for joined neighbours. The side
/// is a hairline for raised surfaces only.
OutlinedBorder _bubbleShape({
  required bool mine,
  required bool joinedAbove,
  required bool joinedBelow,
  required BorderSide border,
}) {
  const Radius big = Radius.circular(JyRadius.lg);
  const Radius small = Radius.circular(JyRadius.xs);
  return JyShapes.roundedBy(
    BorderRadiusDirectional.only(
      topStart: !mine && joinedAbove ? small : big,
      topEnd: mine && joinedAbove ? small : big,
      bottomStart: !mine && joinedBelow ? small : big,
      bottomEnd: mine && joinedBelow ? small : big,
    ),
    side: border,
  );
}
