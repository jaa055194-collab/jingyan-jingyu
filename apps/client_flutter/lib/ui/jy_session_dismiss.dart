import 'package:material_ui/material_ui.dart';

/// Dismisses a modal route when the authenticated session it was opened in no
/// longer matches (lock, logout or account switch).
///
/// Sensitive sheets (time-capsule content, drafts, notes) are pushed on the root
/// navigator while the shell renders its unlock surface as body content, so a
/// sheet would otherwise stay above the lock screen. This wrapper only observes
/// the caller's session predicate; it never unlocks, reads or keeps content and
/// grants no capability. It pops the route exactly once when [active] first
/// becomes false, on the next frame so it never mutates the tree mid-build.
class JySessionDismiss extends StatefulWidget {
  const JySessionDismiss({
    super.key,
    required this.active,
    required this.child,
    this.changes,
  });

  /// Whether the session that opened the route still matches.
  final bool Function() active;

  /// Session-change notifier (runtime/view model) to observe.
  final Listenable? changes;

  final Widget child;

  @override
  State<JySessionDismiss> createState() => _JySessionDismissState();
}

class _JySessionDismissState extends State<JySessionDismiss> {
  bool _dismissed = false;

  @override
  void initState() {
    super.initState();
    widget.changes?.addListener(_check);
  }

  @override
  void didUpdateWidget(JySessionDismiss oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.changes, widget.changes)) {
      oldWidget.changes?.removeListener(_check);
      widget.changes?.addListener(_check);
      _check();
    }
  }

  @override
  void dispose() {
    widget.changes?.removeListener(_check);
    super.dispose();
  }

  void _check() {
    if (_dismissed || !mounted || widget.active()) return;
    _dismissed = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) Navigator.of(context).maybePop();
    });
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
