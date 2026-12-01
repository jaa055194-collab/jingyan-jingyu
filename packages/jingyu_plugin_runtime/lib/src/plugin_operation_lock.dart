/// Shared serialization boundary for plugin mutations and hot reloads.
///
/// The lock is deliberately independent of [PluginManager]. Callers that wrap
/// installation, HMR, or generated-plugin operations must share the same
/// instance; the lock then provides FIFO exclusion even when an operation
/// throws. It is not reentrant: an operation must not call `run` on its own
/// lock before completing.
library;

import 'dart:async';

/// A small, asynchronous, FIFO mutual-exclusion lock.
final class PluginOperationLock {
  Future<void> _tail = Future<void>.value();

  /// Run [operation] after every previously queued operation has completed.
  ///
  /// The next operation is released in `finally`, including when [operation]
  /// throws synchronously or its future completes with an error.
  Future<T> run<T>(FutureOr<T> Function() operation) async {
    final previous = _tail;
    final release = Completer<void>();
    _tail = release.future;
    await previous;
    try {
      return await operation();
    } finally {
      release.complete();
    }
  }
}
