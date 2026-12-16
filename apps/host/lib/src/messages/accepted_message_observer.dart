import 'message_store.dart';

/// Optional local post-commit HTTP-send extension. Failure must not undo accepted
/// input. No delivery/retry guarantee; implementations own all dispatch policy.
abstract interface class AcceptedMessageObserver {
  Future<void> onAccepted(StoredMessage message);
}

/// One named accepted-message observer. The M1 origin dispatch table selects
/// observers through [AcceptedMessageObservers] and records an independent
/// receipt per observer destination.
final class AcceptedMessageObserverEntry {
  const AcceptedMessageObserverEntry(this.id, this.observer);

  final String id;
  final AcceptedMessageObserver observer;
}

/// Named observer table composed alongside the legacy whole-fanout
/// [AcceptedMessageObserver]. Its presence tells the dispatcher to register one
/// durable destination per observer instead of a single `observer` destination.
final class AcceptedMessageObservers {
  AcceptedMessageObservers(Iterable<AcceptedMessageObserverEntry> entries)
    : entries = List<AcceptedMessageObserverEntry>.unmodifiable(entries);

  final List<AcceptedMessageObserverEntry> entries;

  AcceptedMessageObserver? byId(String id) {
    for (final entry in entries) {
      if (entry.id == id) return entry.observer;
    }
    return null;
  }

  /// Sequential composition with per-child failure isolation, identical to the
  /// legacy whole-fanout semantics. Used to derive the single
  /// [AcceptedMessageObserver] service from the named table without adding a
  /// cross-module dependency on `accepted_message_fanout.dart`.
  AcceptedMessageObserver asLegacyObserver() =>
      _NamedObserverFanout(List<AcceptedMessageObserver>.unmodifiable(
        entries.map((entry) => entry.observer),
      ));
}

final class _NamedObserverFanout implements AcceptedMessageObserver {
  _NamedObserverFanout(this._observers);

  final List<AcceptedMessageObserver> _observers;

  @override
  Future<void> onAccepted(StoredMessage message) async {
    for (final observer in _observers) {
      try {
        await observer.onAccepted(message);
      } catch (_) {
        // Accepted input is already committed. Isolate each child failure;
        // exception details may contain private content and must not be logged.
      }
    }
  }
}
