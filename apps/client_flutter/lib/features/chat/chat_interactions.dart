import 'dart:async';

import 'package:flutter/gestures.dart' show kLongPressTimeout;
import 'package:flutter/physics.dart' show SpringSimulation;
import 'package:material_ui/material_ui.dart';

import '../../ui/jy_motion.dart';
import '../../ui/jy_palette.dart';
import '../../ui/jy_tokens.dart';

/// This opens the embedded DSH workspace. Chat templates and private AI
/// plugin modes have their own controls and never change the destination.
class ChatIntentSwitch extends StatelessWidget {
  const ChatIntentSwitch({
    super.key,
    required this.opening,
    required this.onOpen,
  });

  final bool opening;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final colors = JyPalette.of(context);
    return DecoratedBox(
      decoration: ShapeDecoration(
        color: colors.raised,
        shape: const StadiumBorder(),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final value in [false, true])
            Semantics(
              selected: opening == value,
              inMutuallyExclusiveGroup: true,
              child: Tooltip(
                message: value ? '打开本机 DSH 助手' : '当前陪伴聊天',
                child: TextButton(
                  key: Key(
                    value ? 'chat-intent-assistant' : 'chat-intent-companion',
                  ),
                  style: TextButton.styleFrom(
                    foregroundColor: colors.text2,
                    disabledForegroundColor: opening == value
                        ? colors.onSignal
                        : colors.text2,
                    disabledBackgroundColor: opening == value
                        ? colors.signal
                        : Colors.transparent,
                    minimumSize: const Size(48, 36),
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    shape: const StadiumBorder(),
                    tapTargetSize: MaterialTapTargetSize.padded,
                    animationDuration: JyMotion.reducedOf(context)
                        ? Duration.zero
                        : JyDurations.micro,
                  ),
                  onPressed: opening || !value ? null : onOpen,
                  child: Text(value ? '助手' : '陪伴'),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// Keep the same composer and scroll view mounted while the workspace is
/// starting and while its route is on top. Block both pointer and IME input.
class ChatWorkspaceGuard extends StatelessWidget {
  const ChatWorkspaceGuard({
    super.key,
    required this.opening,
    required this.child,
  });

  final bool opening;
  final Widget child;

  @override
  Widget build(BuildContext context) => Stack(
    fit: StackFit.expand,
    children: [
      ExcludeFocus(
        excluding: opening,
        child: ExcludeSemantics(
          excluding: opening,
          child: AbsorbPointer(absorbing: opening, child: child),
        ),
      ),
      if (opening)
        ColoredBox(
          color: Colors.black26,
          child: Center(
            child: Semantics(
              liveRegion: true,
              child: Material(
                key: const Key('chat-dsh-opening'),
                color: JyPalette.of(context).raised,
                borderRadius: BorderRadius.circular(16),
                child: const Padding(
                  padding: EdgeInsets.all(16),
                  child: Text('正在打开本机 DSH 助手…'),
                ),
              ),
            ),
          ),
        ),
    ],
  );
}

void showDshUnavailable(BuildContext context) {
  ScaffoldMessenger.of(context)
      .showSnackBar(const SnackBar(content: Text('此会话暂无法使用本机 DSH 助手。')));
}

/// Produces only a user-selected piece of editable text. No host parameters,
/// hidden instructions or changes to an in-flight request are involved.
Future<String?> chooseChatStarter(BuildContext context) {
  const choices = [
    (Icons.checklist_rounded, '列清单', '帮我把下面的内容整理成待办清单。'),
    (Icons.calendar_month_outlined, '做计划', '帮我按优先级安排这件事，列出时间和步骤。'),
    (Icons.edit_note_rounded, '润色文字', '请保留原意，把下面这段话改得自然、简洁。'),
    (Icons.subject_rounded, '提炼要点', '请概括下面的内容，标出最重要的三点。'),
    (Icons.wb_twilight_outlined, '聊聊今天', '今天有件事想和你分享。'),
    (Icons.favorite_outline_rounded, '说说心情', '我想说说现在的感受，你先听我讲好吗？'),
    (Icons.lightbulb_outline_rounded, '一起想想', '有件事我还没想明白，陪我一起想想吧。'),
  ];
  return showModalBottomSheet<String>(
    context: context,
    showDragHandle: true,
    useSafeArea: true,
    isScrollControlled: true,
    sheetAnimationStyle: JyMotion.reducedOf(context)
        ? AnimationStyle.noAnimation
        : null,
    builder: (context) => SafeArea(
      child: ListView(
        shrinkWrap: true,
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        children: [
          Text('任务模板与聊天开场白', style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: JySpace.xs),
          Text(
            '点选后加到草稿开头，你可以编辑后再发送。',
            style: Theme.of(context).textTheme.bodyMedium,
          ),
          const SizedBox(height: JySpace.sm),
          for (final (icon, name, text) in choices)
            ListTile(
              contentPadding: const EdgeInsets.symmetric(
                horizontal: JySpace.xs,
              ),
              leading: Icon(icon),
              title: Text(name),
              subtitle: Text(text),
              onTap: () => Navigator.of(context).pop(text),
            ),
        ],
      ),
    ),
  );
}

/// Only observes the pointer. Text selection, scrolling, image taps and the
/// message menu retain their original gesture recognizers and hit rectangles.
class ChatBubbleFeedback extends StatefulWidget {
  const ChatBubbleFeedback({super.key, required this.child});
  final Widget child;

  @override
  State<ChatBubbleFeedback> createState() => _ChatBubbleFeedbackState();
}

class _ChatBubbleFeedbackState extends State<ChatBubbleFeedback>
    with SingleTickerProviderStateMixin {
  late final _press = AnimationController.unbounded(vsync: this);
  int? _pointer;
  Timer? _longPress;
  Offset _origin = Offset.zero;
  Alignment _anchor = Alignment.center;
  bool _reduced = false;

  void _spring(double target) {
    _press.animateWith(
      SpringSimulation(
        JyCurves.spring,
        _press.value,
        target,
        _press.velocity,
        snapToEnd: true,
      ),
    );
  }

  void _release(int pointer) {
    if (pointer != _pointer) return;
    _pointer = null;
    _longPress?.cancel();
    if (!_reduced) _spring(0);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduced = JyMotion.reducedOf(context);
    if (_reduced) {
      _longPress?.cancel();
      _pointer = null;
      _press.value = 0;
    }
  }

  @override
  void dispose() {
    _longPress?.cancel();
    _press.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Listener(
    onPointerDown: (event) {
      if (_pointer != null || _reduced) return;
      final size = context.size;
      if (size == null || size.isEmpty) return;
      _pointer = event.pointer;
      _origin = event.position;
      _anchor = Alignment(
        (2 * event.localPosition.dx / size.width - 1).clamp(-1.0, 1.0),
        (2 * event.localPosition.dy / size.height - 1).clamp(-1.0, 1.0),
      );
      _spring(1);
      _longPress = Timer(kLongPressTimeout, () => _release(event.pointer));
    },
    onPointerMove: (event) {
      if ((_origin - event.position).distance > 10) _release(event.pointer);
    },
    onPointerCancel: (event) => _release(event.pointer),
    onPointerUp: (event) => _release(event.pointer),
    child: AnimatedBuilder(
      animation: _press,
      builder: (context, child) => Transform.scale(
        scaleX: 1 - .018 * _press.value,
        scaleY: 1 - .026 * _press.value,
        alignment: _anchor,
        transformHitTests: false,
        child: child,
      ),
      child: widget.child,
    ),
  );
}
