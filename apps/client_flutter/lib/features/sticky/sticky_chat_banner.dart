import 'package:material_ui/material_ui.dart';

import '../../app/shell_view_model.dart';
import '../../data/offline_sticky_repository.dart';
import '../../net/sticky_api.dart';
import '../../ui/ui.dart';
import 'sticky_notes_screen.dart';

/// Proof that one chat selection is the signed-in owner's canonical direct chat
/// with one of their own AI accounts. It is never built from a group chat, a
/// friend's AI, a profile name, or a title.
final class StickyConversationBinding {
  const StickyConversationBinding({
    required this.conversationId,
    required this.aiAccountId,
    required this.aiDisplayName,
    required this.repository,
    this.actions,
    this.sessionContext,
    this.sessionChanges,
    this.active,
  });

  final String conversationId;
  final String aiAccountId;
  final String aiDisplayName;
  final OfflineStickyRepository repository;
  final StickyActions? actions;
  final Object? Function()? sessionContext;
  final Listenable? sessionChanges;

  /// Explicit lock/account/AI predicate for the root target-board route.
  final bool Function()? active;

  /// Resolves only owned, enabled AI accounts whose explicit owner-direct
  /// conversation is ready and matches an existing non-group conversation.
  static StickyConversationBinding? fromModel(
    ShellViewModel model,
    String conversationId, {
    required OfflineStickyRepository repository,
    StickyActions? actions,
    Object? Function()? sessionContext,
    Listenable? sessionChanges,
    bool Function()? active,
  }) {
    final conversation = model.conversations.where(
      (row) => row.id == conversationId,
    );
    if (conversation.isEmpty || conversation.first.kind == 'group') return null;
    for (final ai in model.ownAiAccounts) {
      if (ai.disabled) continue;
      final state = model.ownAiDirectState(ai.accountId);
      if (state.phase == ShellOwnAiDirectPhase.ready &&
          state.enabled == true &&
          state.conversationId == conversationId) {
        return StickyConversationBinding(
          conversationId: conversationId,
          aiAccountId: ai.accountId,
          aiDisplayName: ai.displayName,
          repository: repository,
          actions: actions,
          sessionContext: sessionContext,
          sessionChanges: sessionChanges,
          active: active,
        );
      }
    }
    return null;
  }
}

/// Compact fixed band at the top of the owner↔own-AI canonical chat. It shows
/// the first confirmed note and the total/pending state; tapping opens the
/// target board. An empty board renders nothing rather than inventing a note.
class StickyChatBanner extends StatefulWidget {
  const StickyChatBanner({
    super.key,
    required this.binding,
    this.revision = 0,
    this.visible = true,
  });

  final StickyConversationBinding binding;

  /// Monotonic ChatPane open/visible/navigation token. A change forces a host
  /// board re-read, so an inbox approval or target-board return cannot leave a
  /// stale banner.
  final int revision;
  final bool visible;

  @override
  State<StickyChatBanner> createState() => _StickyChatBannerState();
}

class _StickyChatBannerState extends State<StickyChatBanner> {
  StickyBoard? _board;
  bool _failed = false;
  bool _loading = false;
  bool _reloadRequested = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(StickyChatBanner oldWidget) {
    super.didUpdateWidget(oldWidget);
    final bindingChanged =
        oldWidget.binding.conversationId != widget.binding.conversationId ||
        oldWidget.binding.aiAccountId != widget.binding.aiAccountId ||
        !identical(oldWidget.binding.repository, widget.binding.repository);
    final visibilityChanged = oldWidget.visible != widget.visible;
    final revisionChanged = oldWidget.revision != widget.revision;
    if (!widget.visible) {
      _board = null;
      _failed = false;
      return;
    }
    if (bindingChanged || visibilityChanged || revisionChanged) {
      _board = null;
      _failed = false;
      _load();
    }
  }

  Future<void> _load() async {
    if (_loading) {
      _reloadRequested = true;
      return;
    }
    setState(() {
      _loading = true;
      _failed = false;
    });
    try {
      final board = await widget.binding.repository.load();
      if (!mounted) return;
      setState(() {
        _board = board;
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _failed = true;
        _loading = false;
      });
    }
    if (_reloadRequested && mounted) {
      _reloadRequested = false;
      _load();
    }
  }

  Future<void> _open() async {
    final board = _board;
    if (board == null) return;
    bool active() => widget.binding.active?.call() ?? true;
    if (!active()) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => JySessionDismiss(
          active: active,
          changes: widget.binding.sessionChanges,
          child: StickyNotesScreen(
            repository: widget.binding.repository,
            actions: widget.binding.actions,
            aiAccountId: widget.binding.aiAccountId,
            aiDisplayName: widget.binding.aiDisplayName,
            sessionContext: widget.binding.sessionContext,
            sessionChanges: widget.binding.sessionChanges,
            sessionActive: active,
          ),
        ),
      ),
    );
    if (mounted) await _load();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.visible) return const SizedBox.shrink();
    final board = _board;
    if (_failed || board == null) {
      if (_loading) return const SizedBox.shrink();
      return Padding(
        key: const Key('chat-sticky-banner'),
        padding: const EdgeInsets.fromLTRB(
          JySpace.lg,
          JySpace.sm,
          JySpace.lg,
          0,
        ),
        child: Text(
          '便利贴暂不可用；不会自动重试。',
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
            color: JyPalette.of(context).text3,
          ),
        ),
      );
    }
    if (board.items.isEmpty && !board.pendingClear && !board.conflict) {
      return const SizedBox.shrink();
    }
    final palette = JyPalette.of(context);
    final first = board.items.isEmpty ? null : board.items.first;
    final summary = board.pendingClear
        ? '清空待同步 · ${board.pendingClearCount} 项'
        : first == null
        ? '已清空'
        : '共 ${board.items.length} 条';
    final title = first?.text ?? '目标板已清空';
    return Padding(
      padding: const EdgeInsets.fromLTRB(JySpace.lg, JySpace.sm, JySpace.lg, 0),
      child: JySlab(
        key: const Key('chat-sticky-banner'),
        tone: JyTone.raised,
        padding: const EdgeInsets.symmetric(
          horizontal: JySpace.md,
          vertical: JySpace.sm,
        ),
        onTap: _open,
        child: Row(
          children: [
            ExcludeSemantics(
              child: Icon(
                Icons.sticky_note_2_outlined,
                size: 18,
                color: palette.ember,
              ),
            ),
            const SizedBox(width: JySpace.sm),
            Expanded(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(
                  context,
                ).textTheme.bodyMedium?.copyWith(color: palette.text1),
              ),
            ),
            const SizedBox(width: JySpace.sm),
            Text(
              summary,
              style: Theme.of(
                context,
              ).textTheme.labelSmall?.copyWith(color: palette.text3),
            ),
            const SizedBox(width: JySpace.xs),
            ExcludeSemantics(
              child: Icon(
                Icons.chevron_right_rounded,
                size: 18,
                color: palette.text3,
              ),
            ),
          ],
        ),
      ),
    );
  }
}