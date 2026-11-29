import 'package:flutter/scheduler.dart';
import 'package:material_ui/material_ui.dart';

/// Dismisses modal routes when the authenticated session they were opened in no
/// longer matches (lock, logout or account switch).
///
/// Sensitive sheets (time-capsule content, drafts, notes) are pushed on the root
/// navigator while the shell renders its unlock surface as body content, so a
/// sheet would otherwise stay above the lock screen. This wrapper only observes
/// the caller's session predicate; it never unlocks, reads or keeps content and
/// grants no capability.
///
/// It removes every route stacked above its own route (for example a date picker
/// or a delete confirmation opened from inside the sheet) and then the sheet
/// itself, exactly once, on the next frame so it never mutates the tree
/// mid-build. The host route below stays untouched.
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
  ModalRoute<Object?>? _route;

  @override
  void initState() {
    super.initState();
    widget.changes?.addListener(_check);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _route = ModalRoute.of(context);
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
    // Notifiers usually fire between frames; only defer when the tree is
    // currently being built/layed out so a pop never mutates the tree mid-build.
    final phase = SchedulerBinding.instance.schedulerPhase;
    if (phase == SchedulerPhase.persistentCallbacks ||
        phase == SchedulerPhase.midFrameMicrotasks) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _dismiss());
    } else {
      _dismiss();
    }
  }

  void _dismiss() {
    if (!mounted) return;
    final navigator = Navigator.of(context);
    final route = _route;
    if (route != null && route.isActive) {
      // Close nested dialogs/pickers opened from inside this route first.
      navigator.popUntil((candidate) => candidate == route);
    }
    if (mounted && (route == null || route.isActive)) {
      navigator.maybePop();
    }
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
