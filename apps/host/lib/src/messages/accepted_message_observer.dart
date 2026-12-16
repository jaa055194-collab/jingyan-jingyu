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
}
