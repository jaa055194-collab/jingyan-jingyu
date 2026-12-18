/// Bounded event history and slow-consumer subscriptions for the tool adapter.
library;

import 'dart:collection';
import 'dart:math' as math;

import 'models.dart';

/// Fixed-capacity ring of body-free adapter events. Producers never block: old
/// events are evicted and consumers whose cursor fell off the ring must
/// resynchronize from durable receipts.
final class ToolEventBuffer {
  ToolEventBuffer({this.capacity = 256}) {
    if (capacity < 1) {
      throw ArgumentError.value(capacity, 'capacity', 'must be >= 1');
    }
  }

  final int capacity;
  final ListQueue<ToolEvent> _events = ListQueue<ToolEvent>();
  int _nextSeq = 1;
  int _dropped = 0;

  int get latestSeq => _nextSeq - 1;
  int get droppedEvents => _dropped;
  int get length => _events.length;

  ToolEvent add({
    required ToolEventType type,
    required String callKey,
    required String toolName,
    required String callId,
    required String argumentsDigest,
    required int generation,
    required int atMs,
    int? authorizationRevision,
    String? approvalId,
    ToolApprovalStatus? approvalStatus,
    ToolCallStatus? status,
    String? errorCode,
    String? receiptId,
  }) {
    final event = ToolEvent(
      seq: _nextSeq++,
      type: type,
      callKey: callKey,
      toolName: toolName,
      callId: callId,
      argumentsDigest: argumentsDigest,
      generation: generation,
      atMs: atMs,
      authorizationRevision: authorizationRevision,
      approvalId: approvalId,
      approvalStatus: approvalStatus,
      status: status,
      errorCode: errorCode,
      receiptId: receiptId,
    );
    _events.addLast(event);
    while (_events.length > capacity) {
      _events.removeFirst();
      _dropped++;
    }
    return event;
  }

  /// Reads events strictly after [afterSeq], oldest first.
  ToolEventPage readAfter(int afterSeq, {int limit = 64}) {
    if (afterSeq < 0) {
      throw ArgumentError.value(afterSeq, 'afterSeq', 'must be >= 0');
    }
    if (limit < 1) {
      throw ArgumentError.value(limit, 'limit', 'must be >= 1');
    }
    final latest = latestSeq;
    final firstSeq = _events.isEmpty ? latest + 1 : _events.first.seq;
    // The cursor is either ahead of this adapter lifetime or older than the
    // oldest retained event, so the missed range cannot be replayed.
    if (afterSeq > latest || afterSeq + 1 < firstSeq) {
      return ToolEventPage(
        events: const [],
        nextCursor: afterSeq,
        hasMore: false,
        needsResync: true,
        latestSeq: latest,
        droppedEvents: _dropped,
      );
    }
    final page = <ToolEvent>[];
    for (final event in _events) {
      if (event.seq <= afterSeq) continue;
      page.add(event);
      if (page.length == limit) break;
    }
    final cursor = page.isEmpty ? afterSeq : page.last.seq;
    return ToolEventPage(
      events: List.unmodifiable(page),
      nextCursor: cursor,
      hasMore: cursor < latest,
      needsResync: false,
      latestSeq: latest,
      droppedEvents: _dropped,
    );
  }
}

/// One live, bounded consumer. The adapter never waits for it to poll.
///
/// If more than [maxPending] events accumulate before the consumer polls, the
/// subscription detaches instead of growing without bound. The consumer then
/// reconnects with [lastAckedSeq]; if the global buffer also evicted events it
/// must query terminal receipts via the adapter.
final class ToolEventSubscription {
  /// Creates a subscription. Adapters call this; consumers obtain one from
  /// `ToolAdapter.subscribe`.
  ToolEventSubscription.internal(
    this.id,
    int afterSeq,
    this.maxPending,
    this._onCancel,
  ) : _lastAckedSeq = afterSeq {
    if (afterSeq < 0) {
      throw ArgumentError.value(afterSeq, 'afterSeq', 'must be >= 0');
    }
    if (maxPending < 1) {
      throw ArgumentError.value(maxPending, 'maxPending', 'must be >= 1');
    }
  }

  final int id;
  final int maxPending;
  final void Function(ToolEventSubscription subscription)? _onCancel;
  final List<ToolEvent> _pending = [];
  int _lastAckedSeq;
  bool _detached = false;
  bool _cancelled = false;
  String? _detachReason;
  int _dropped = 0;

  int get lastAckedSeq => _lastAckedSeq;
  int get pendingCount => _pending.length;
  int get droppedEvents => _dropped;
  bool get isDetached => _detached;
  bool get isCancelled => _cancelled;
  bool get isActive => !_detached && !_cancelled;
  String? get detachReason => _detachReason;

  /// Offers one newly published event. Called by the adapter, never by
  /// consumers.
  void deliver(ToolEvent event) {
    if (!isActive) return;
    if (event.seq <= _lastAckedSeq) return;
    if (_pending.length >= maxPending) {
      _dropped += _pending.length + 1;
      _pending.clear();
      _detached = true;
      _detachReason = 'slow_consumer';
      return;
    }
    _pending.add(event);
  }

  /// Drains up to [maxEvents] pending events in order.
  ToolSubscriptionPoll poll({int maxEvents = 64}) {
    if (maxEvents < 1) {
      throw ArgumentError.value(maxEvents, 'maxEvents', 'must be >= 1');
    }
    if (_detached) {
      return ToolSubscriptionPoll(
        events: const [],
        nextCursor: _lastAckedSeq,
        active: false,
        detached: true,
        detachReason: _detachReason,
      );
    }
    if (_cancelled) {
      return ToolSubscriptionPoll(
        events: const [],
        nextCursor: _lastAckedSeq,
        active: false,
        detached: false,
      );
    }
    final count = math.min(maxEvents, _pending.length);
    final events = List<ToolEvent>.unmodifiable(_pending.take(count));
    if (count > 0) {
      _pending.removeRange(0, count);
      _lastAckedSeq = events.last.seq;
    }
    return ToolSubscriptionPoll(
      events: events,
      nextCursor: _lastAckedSeq,
      active: true,
      detached: false,
    );
  }

  /// Stops delivery permanently.
  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    _pending.clear();
    _onCancel?.call(this);
  }
}
