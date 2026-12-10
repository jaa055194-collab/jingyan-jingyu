import 'package:material_ui/material_ui.dart';

/// Runs one NavigatorObserver or route lifecycle callback without letting an
/// exception escape into the Navigator's locked history update.
///
/// `NavigatorState` holds its debug lock while it applies a route mutation. A
/// callback that throws in that window (an observer's listener, a route's
/// `didChangeNext`/`didComplete`/`dispose`) leaves the lock set, and the next
/// `NavigatorState.build` then fails `assert(!_debugLocked)`, painting the
/// whole app red until the Navigator is recreated. Reporting the failure
/// instead keeps the navigator usable and, more importantly for diagnosis,
/// keeps the original exception and its stack in the log — the red screen only
/// ever showed the later lock assertion, never the real trigger.
void guardObserverCallback(String context, void Function() body) {
  try {
    body();
  } catch (error, stack) {
    FlutterError.reportError(
      FlutterErrorDetails(
        exception: error,
        stack: stack,
        library: 'client_flutter',
        context: ErrorDescription('while running $context'),
      ),
    );
  }
}
