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
/// blind index, `event` publishes real-time message or revision events,
/// `push` (R3/N2) records per-device push deliveries / invalidations in an
/// independent lane, and `observer:<id>` / `observer` invoke one
/// accepted-message observer.
abstract final class DispatchDestination {
  static const index = 'index';
  static const event = 'event';

  /// R3/N2: independent push delivery lane. Registered only when a
  /// [PushDeliverySink] is composed, so origins that skip observers (scheduled,
  /// proactive, group AI, Agent write-back) still reach push, and a failing
  /// push lane never blocks observers or the index.
  static const push = 'push';

  /// Legacy single-observer destination used when no named observer table is
  /// composed (custom module lists and older tests).
  static const observer = 'observer';
  static const observerPrefix = 'observer:';

  static String observerFor(String id) => '$observerPrefix$id';
}

/// Which destination lanes an origin/operation pair registers.
typedef DispatchPlan = ({
  bool index,
  bool event,
  bool observers,
  bool push,
});

/// Origin dispatch table (R3 M1 + R3/N2 push):
///
/// | origin | destinations |
/// |---|---|
/// | human | index + every accepted-message observer + push (real-time event is
///   published inline by the HTTP ACK path, as before) |
/// | owner_ai_reply (R3/N2) | index + push; real-time event is published inline
///   by the reply observer, and no reply observer runs again |
/// | rule_greeting / model_proactive | event + push; no reply observers so an
///   automatically generated message can never re-enter the reply loop |
/// | scheduled | index + event + push; observer isolation preserved |
/// | group_ai | index + event + push; no reply observers (handled round cannot
///   trigger a second AI reply) |
/// | agent | index + push; the Agent delivery path publishes its canonical event
///   inline; no reply observers |
/// | revision (edit) | index + revision event + push (supersede/wake) |
/// | revision (recall) | index removal + revision event + push (cancel/wake) |
/// | revision (delete) | index removal + push (cancel/wake) |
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
      push: true,
    );
  }
  if (operation != MessageOperation.append) {
    return (index: false, event: false, observers: false, push: false);
  }
  return switch (origin) {
    MessageOrigin.human => (
      index: true,
      event: false,
      observers: true,
      push: true,
    ),
    MessageOrigin.ownerAiReply => (
      index: true,
      event: false,
      observers: false,
      push: true,
    ),
    MessageOrigin.ruleGreeting => (
      index: false,
      event: true,
      observers: false,
      push: true,
    ),
    MessageOrigin.modelProactive => (
      index: false,
      event: true,
      observers: false,
      push: true,
    ),
    MessageOrigin.scheduled => (
      index: true,
      event: true,
      observers: false,
      push: true,
    ),
    MessageOrigin.groupAi => (
      index: true,
      event: true,
      observers: false,
      push: true,
    ),
    MessageOrigin.agent => (
      index: true,
      event: false,
      observers: false,
      push: true,
    ),
    _ => (index: false, event: false, observers: false, push: false),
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
