import 'package:client_flutter/ui/jy_error_guard.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// A navigator observer whose `didPush` callback fails once armed. The throw
/// happens inside the Navigator's locked history update, the same window in
/// which a route's `didChangeNext`/`didComplete`/`dispose` runs. Without the
/// guard, that escape leaves `NavigatorState._debugLocked` set and the next
/// navigation or build fails with `!_debugLocked` (the whole-app red screen).
class _FailingObserver extends NavigatorObserver {
  bool armed = false;

  void _advance() {
    if (!armed) return;
    guardObserverCallback('navigator observer callback', () {
      throw StateError('injected observer failure');
    });
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _advance();
}

/// A route without a transition animation, so a test never leaves a running
/// ticker or performance-mode request behind when it tears the tree down.
class _InstantRoute extends MaterialPageRoute<void> {
  _InstantRoute(String label)
    : super(builder: (_) => Scaffold(body: Text(label)));

  @override
  Duration get transitionDuration => Duration.zero;

  @override
  Duration get reverseTransitionDuration => Duration.zero;
}

void main() {
  testWidgets('the guard reports the failure and keeps the navigator usable', (
    tester,
  ) async {
    final key = GlobalKey<NavigatorState>();
    final observer = _FailingObserver();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: key,
        navigatorObservers: [observer],
        home: const Scaffold(body: Text('home')),
      ),
    );
    // The initial route's observer callbacks run during the first build; only
    // failures after that are the ones under test.
    observer.armed = true;
    final navigator = key.currentState!;

    Object? first;
    try {
      navigator.push(_InstantRoute('second'));
      await tester.pump();
    } catch (error) {
      first = error;
    }
    // The failure is reported, not thrown into the route mutation.
    expect(first, isNull);
    observer.armed = false;

    // The navigator is not left locked: the next push works normally.
    Object? second;
    try {
      navigator.push(_InstantRoute('third'));
      await tester.pump();
    } catch (error) {
      second = error;
    }
    expect(second, isNull);

    // The original failure (not a later lock assertion) is what gets reported
    // for diagnosis, and the test consumes that report.
    expect(tester.takeException(), isA<StateError>());
  });
}
