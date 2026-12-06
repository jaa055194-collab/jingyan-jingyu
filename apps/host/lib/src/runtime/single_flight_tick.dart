import 'dart:async';
import 'dart:developer' as developer;

/// Serializes one module's periodic background work.
///
/// A timer may fire again before the previous asynchronous tick settles. For
/// example, a slow due-message delivery must not overlap the next delivery
/// pass and process the same rows concurrently. Overlapping calls therefore
/// share the in-flight future instead of starting another action.
///
/// A failed tick is contained until the next timer interval and counted for
/// diagnostics. Callers must still cancel their timer in `stop()`; this guard
/// intentionally owns no timer or stop lifecycle.
class SingleFlightTick {
  SingleFlightTick(this.label);

  /// Stable diagnostic label, normally the module and work item.
  final String label;

  Future<void>? _inFlight;
  int _failures = 0;

  bool get isRunning => _inFlight != null;

  /// Number of failed runs observed. A later success does not hide past errors.
  int get failures => _failures;

  /// Runs [action], or returns the current run when one is already in flight.
  ///
  /// Errors are swallowed so a periodic callback cannot tear down the host.
  /// Only a fixed error code and [label] are logged; exception text and stack
  /// traces may contain private payloads and are intentionally omitted.
  Future<void> run(Future<void> Function() action) {
    final current = _inFlight;
    if (current != null) return current;

    final pending = Completer<void>();
    _inFlight = pending.future;

    Future<void>? work;
    try {
      work = action();
    } catch (_) {
      _failures++;
      developer.log('tick_failure', name: 'jingyu.host.$label');
      _inFlight = null;
      pending.complete();
      return pending.future;
    }

    unawaited(
      work.then<void>(
        (_) {
          _inFlight = null;
          pending.complete();
        },
        onError: (_, StackTrace _) {
          _failures++;
          developer.log('tick_failure', name: 'jingyu.host.$label');
          _inFlight = null;
          pending.complete();
        },
      ),
    );
    return pending.future;
  }
}
