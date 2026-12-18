import 'package:jingyu_tool_adapter/jingyu_tool_adapter.dart';
import 'package:test/test.dart';

ToolEvent _event(ToolEventBuffer buffer, String callId) => buffer.add(
  type: ToolEventType.callApproved,
  callKey: 'key-$callId',
  toolName: 'read_messages',
  callId: callId,
  argumentsDigest: 'digest',
  generation: 1,
  atMs: 1000,
);

void main() {
  group('ToolEventBuffer', () {
    test('keeps a bounded ring and reports resync for evicted cursors', () {
      final buffer = ToolEventBuffer(capacity: 3);
      for (var index = 1; index <= 5; index++) {
        expect(_event(buffer, 'c$index').seq, index);
      }
      expect(buffer.latestSeq, 5);
      expect(buffer.length, 3);
      expect(buffer.droppedEvents, 2);

      final evicted = buffer.readAfter(0);
      expect(evicted.needsResync, isTrue);
      expect(evicted.events, isEmpty);
      expect(evicted.latestSeq, 5);
      expect(evicted.droppedEvents, 2);

      final atEdge = buffer.readAfter(1);
      expect(atEdge.needsResync, isTrue);

      final kept = buffer.readAfter(2);
      expect(kept.needsResync, isFalse);
      expect(kept.events.map((event) => event.seq), [3, 4, 5]);
      expect(kept.nextCursor, 5);
      expect(kept.hasMore, isFalse);

      final page = buffer.readAfter(2, limit: 2);
      expect(page.events.map((event) => event.seq), [3, 4]);
      expect(page.nextCursor, 4);
      expect(page.hasMore, isTrue);
      final next = buffer.readAfter(page.nextCursor, limit: 2);
      expect(next.events.map((event) => event.seq), [5]);
      expect(next.nextCursor, 5);
      expect(next.hasMore, isFalse);

      expect(buffer.readAfter(5).events, isEmpty);
      expect(buffer.readAfter(5).needsResync, isFalse);
      expect(buffer.readAfter(6).needsResync, isTrue);
    });

    test('rejects invalid cursors and limits', () {
      final buffer = ToolEventBuffer(capacity: 2);
      expect(() => buffer.readAfter(-1), throwsArgumentError);
      expect(() => buffer.readAfter(0, limit: 0), throwsArgumentError);
      expect(() => ToolEventBuffer(capacity: 0), throwsArgumentError);
    });

    test('reading with a cursor from an older lifetime requires resync', () {
      final buffer = ToolEventBuffer(capacity: 4);
      expect(buffer.readAfter(0).needsResync, isFalse);
      _event(buffer, 'c1');
      expect(buffer.readAfter(5).needsResync, isTrue);
    });
  });

  group('ToolEventSubscription', () {
    test('detaches when the unread backlog exceeds maxPending', () {
      final buffer = ToolEventBuffer(capacity: 10);
      final subscription = ToolEventSubscription.internal(1, 0, 2, null);
      subscription.deliver(_event(buffer, 'c1'));
      subscription.deliver(_event(buffer, 'c2'));
      expect(subscription.pendingCount, 2);
      expect(subscription.isActive, isTrue);
      subscription.deliver(_event(buffer, 'c3'));
      expect(subscription.isDetached, isTrue);
      expect(subscription.isActive, isFalse);
      expect(subscription.detachReason, 'slow_consumer');
      expect(subscription.pendingCount, 0);
      expect(subscription.droppedEvents, 3);
      expect(subscription.lastAckedSeq, 0);

      final poll = subscription.poll();
      expect(poll.detached, isTrue);
      expect(poll.events, isEmpty);
      expect(poll.nextCursor, 0);
      expect(poll.detachReason, 'slow_consumer');
      expect(subscription.poll().detached, isTrue);
    });

    test(
      'drains in order up to maxEvents and ignores already acknowledged events',
      () {
        final buffer = ToolEventBuffer(capacity: 10);
        final subscription = ToolEventSubscription.internal(1, 2, 4, null);
        final first = _event(buffer, 'c1'); // seq 1, already acknowledged
        expect(subscription.poll().events, isEmpty);
        subscription.deliver(first); // ignored: seq <= cursor 2
        final second = _event(buffer, 'c2'); // seq 2
        subscription.deliver(second); // ignored too
        subscription.deliver(_event(buffer, 'c3'));
        subscription.deliver(_event(buffer, 'c4'));
        subscription.deliver(_event(buffer, 'c5'));
        expect(subscription.pendingCount, 3);
        final poll = subscription.poll(maxEvents: 2);
        expect(poll.events.map((event) => event.seq), [3, 4]);
        expect(poll.nextCursor, 4);
        expect(poll.active, isTrue);
        expect(subscription.lastAckedSeq, 4);
        expect(subscription.poll().events.map((event) => event.seq), [5]);
        expect(subscription.poll().events, isEmpty);
      },
    );

    test('cancel clears pending events and ignores later deliveries', () {
      var cancelled = 0;
      final buffer = ToolEventBuffer(capacity: 10);
      final subscription = ToolEventSubscription.internal(
        1,
        0,
        4,
        (_) => cancelled++,
      );
      subscription.deliver(_event(buffer, 'c1'));
      subscription.cancel();
      subscription.cancel();
      expect(cancelled, 1);
      expect(subscription.isCancelled, isTrue);
      expect(subscription.isActive, isFalse);
      expect(subscription.pendingCount, 0);
      subscription.deliver(_event(buffer, 'c2'));
      expect(subscription.pendingCount, 0);
      final poll = subscription.poll();
      expect(poll.active, isFalse);
      expect(poll.detached, isFalse);
      expect(poll.events, isEmpty);
    });

    test('validates cursor and capacity', () {
      expect(
        () => ToolEventSubscription.internal(1, -1, 2, null),
        throwsArgumentError,
      );
      expect(
        () => ToolEventSubscription.internal(1, 0, 0, null),
        throwsArgumentError,
      );
    });
  });
}
