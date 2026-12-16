/// R3 M1 message origin classes and the per-origin post-commit dispatch table.
///
/// The table is deliberately data-only: the message store registers the
/// follow-up rows inside the same transaction that commits the message, and
/// the dispatcher resolves each destination independently after commit.
library;

import 'package:jingyu_core/jingyu_core.dart';

import '../storage/message_append_port.dart';

export '../storage/message_append_port.dart' show MessageOperation, MessageOrigin;

/// Destination names for post-commit work. `index` updates/removes the search
/// blind index, `event` publishes real-time message or revision events, and
/// `observer:<id>` / `observer` invoke one accepted-message observer.
abstract final class DispatchDestination {
  static const index = 'index';
  static const event = 'event';

  /// Legacy single-observer destination used when no named observer table is
  /// composed (custom module lists and older tests).
  static const observer = 'observer';
  static const observerPrefix = 'observer:';

  static String observerFor(String id) => '$observerPrefix$id';
}

/// Which destination lanes an origin/operation pair registers.
typedef DispatchPlan = ({bool index, bool event, bool observers});

/// Origin dispatch table (R3 M1):
///
/// | origin | destinations |
/// |---|---|
/// | human | index + every accepted-message observer (real-time event is
///   published inline by the HTTP ACK path, as before) |
/// | rule_greeting / model_proactive | event only; no reply observers so an
///   automatically generated message can never re-enter the reply loop |
/// | scheduled | index + event; observer isolation preserved |
/// | group_ai | index + event; no reply observers (handled round cannot trigger
///   a second AI reply) |
/// | agent | index only; the Agent delivery path publishes its canonical event
///   inline; no reply observers |
/// | revision (edit) | index + revision event |
/// | revision (recall) | index removal + revision event |
/// | revision (delete) | index removal |
///
/// Unknown origins resolve to an empty plan: an unrecognised value must never
/// roll back a committed message or masquerade as the human observer fanout.
DispatchPlan dispatchPlanFor(String origin, String operation) {
  if (origin == MessageOrigin.revision ||
      MessageOperation.revisionOperations.contains(operation)) {
    return (
      index: true,
      event: operation != MessageOperation.delete,
      observers: false,
    );
  }
  if (operation != MessageOperation.append) {
    return (index: false, event: false, observers: false);
  }
  return switch (origin) {
    MessageOrigin.human => (index: true, event: false, observers: true),
    MessageOrigin.ruleGreeting => (index: false, event: true, observers: false),
    MessageOrigin.modelProactive => (
      index: false,
      event: true,
      observers: false,
    ),
    MessageOrigin.scheduled => (index: true, event: true, observers: false),
    MessageOrigin.groupAi => (index: true, event: true, observers: false),
    MessageOrigin.agent => (index: true, event: false, observers: false),
    _ => (index: false, event: false, observers: false),
  };
}

/// Narrow host-side extension used by the message store's revision paths to
/// register per-destination jobs inside the same transaction as edit/recall/
/// delete. Implemented by the accepted-message dispatcher.
abstract interface class MessageRevisionFollowUps<Tx> {
  Future<EnqueueReceipt> enqueueRevisionInTransaction(
    Tx tx,
    StoredMessage message, {
    required String operation,
  });
}
