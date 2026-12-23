import 'package:jingyu_core/organism_events.dart';
import 'package:test/test.dart';

const a1 = (ownerId: 'ACC-A', aiProfileId: 'prof-a1');
const a2 = (ownerId: 'ACC-A', aiProfileId: 'prof-a2');
const owner = (instance: a1, role: ViewerRole.owner, refs: {'DM-A-A1'});
const group = (instance: a1, role: ViewerRole.group, refs: {'GRP-G'});
const visitor = (instance: a1, role: ViewerRole.visitor, refs: {'VISIT-1'});
const adapter = SyntheticMessageAdapter();
const worldAdapter = SyntheticWorldAdapter();
final occurredAt = DateTime.utc(2026, 12, 16, 6);
final recordedAt = DateTime.utc(2026, 12, 16, 6, 0, 1);

void main() {
  test(
    'normalizes every current M1 origin without inventing a human fallback',
    () {
      const expected = <String, MessageOriginClass>{
        'human': MessageOriginClass.human,
        'rule_greeting': MessageOriginClass.ruleGreeting,
        'model_proactive': MessageOriginClass.modelProactive,
        'scheduled': MessageOriginClass.scheduled,
        'group_ai': MessageOriginClass.groupAi,
        'agent': MessageOriginClass.agent,
        'owner_ai_reply': MessageOriginClass.ownerAiReply,
        'revision': MessageOriginClass.revision,
      };
      for (final entry in expected.entries) {
        final event = adapter.adapt(
          messageFixture(
            origin: entry.key,
            operation: entry.key == 'revision' ? 'edit' : 'append',
            revision: entry.key == 'revision' ? 1 : 0,
          ),
        );
        expect(event.origin, entry.value, reason: entry.key);
        expect(event.dependenciesVerified, isFalse);
      }
    },
  );

  test(
    'normalizes M1 revision operations and rejects invalid origin pairs',
    () {
      const cases = <(String, String, MessageOperationClass, InvalidationKind)>[
        (
          'edit',
          'message.edited',
          MessageOperationClass.edit,
          InvalidationKind.supersede,
        ),
        (
          'recall',
          'message.recalled',
          MessageOperationClass.recall,
          InvalidationKind.recall,
        ),
        (
          'delete',
          'message.removed',
          MessageOperationClass.delete,
          InvalidationKind.delete,
        ),
      ];
      for (final (operation, kind, normalizedOperation, invalidation)
          in cases) {
        final event = adapter.adapt(
          messageFixture(
            origin: 'revision',
            operation: operation,
            revision: 2,
            eventId: 'm1:$operation',
          ),
        );
        expect(event.kind, kind);
        expect(event.operation, normalizedOperation);
        expect(event.invalidation, invalidation);
      }
      for (final raw in [
        messageFixture(origin: 'revision'),
        messageFixture(origin: 'human', operation: 'recall', revision: 1),
        messageFixture(origin: 'revision', operation: 'future', revision: 1),
      ]) {
        final event = adapter.adapt(raw);
        expect(event.kind, 'message.unknown');
        expect(event.operation, MessageOperationClass.unknown);
        expect(event.unknownFields, contains('operation'));
        expect(
          event.origin,
          raw['origin'] == 'human'
              ? MessageOriginClass.human
              : MessageOriginClass.revision,
        );
      }
    },
  );

  test('unknown origin and missing source or revision stay unknown', () {
    for (final raw in [
      messageFixture(origin: 'future_origin'),
      messageFixture(origin: null)..remove('origin'),
      messageFixture(origin: null)..remove('source'),
      messageFixture(origin: null)..remove('revision'),
    ]) {
      final event = adapter.adapt(raw);
      expect(event.origin, MessageOriginClass.unknown);
      expect(event.kind, 'message.unknown');
      expect(event.channels, const {EventChannel.audit});
      expect(event.dependenciesVerified, isFalse);
    }
    final noSource = adapter.adapt(
      messageFixture(origin: null)..remove('source'),
    );
    final noRevision = adapter.adapt(
      messageFixture(origin: null)..remove('revision'),
    );
    expect(noSource.source, isNull);
    expect(noSource.unknownFields, contains('source'));
    expect(noRevision.sourceRevision, isNull);
    expect(noRevision.unknownFields, contains('sourceRevision'));
  });

  test(
    'Agent-origin and agent.* events stay out of life and proactive lanes',
    () {
      final spy = SpyConsumer();
      final replay = OrganismReplay(consumer: spy);
      final agentMessage = adapter.adapt(
        messageFixture(
          origin: 'agent',
          eventId: 'agent-msg',
          messageId: 'agent-msg',
        ),
      );
      final agentRun = business(
        eventId: 'run-1',
        kind: 'agent.run.completed',
        source: 'agent',
        sourceId: 'run-1',
      );
      expect(
        replay.ingest(agentMessage, viewer: owner).outcome,
        ReplayOutcome.applied,
      );
      expect(
        replay.ingest(agentRun, viewer: owner).outcome,
        ReplayOutcome.applied,
      );
      expect(spy.events, hasLength(2));
      expect(spy.auditEvents, hasLength(2));
      expect(spy.lifeGoalEvents, isEmpty);
      expect(spy.proactiveEvents, isEmpty);
      expect(spy.modelCalls, 0);

      final humanSpy = SpyConsumer();
      final humanReplay = OrganismReplay(consumer: humanSpy);
      expect(
        humanReplay
            .ingest(adapter.adapt(messageFixture()), viewer: owner)
            .outcome,
        ReplayOutcome.applied,
      );
      expect(humanSpy.lifeGoalEvents, hasLength(1));
      expect(humanSpy.proactiveEvents, hasLength(1));
      expect(humanSpy.modelCalls, 1);
    },
  );

  test(
    'duplicate source+eventId applies once and digest conflict mutates nothing',
    () {
      final spy = SpyConsumer();
      final replay = OrganismReplay(consumer: spy);
      final first = business();
      final changed = business(digest: 'digest-b', kind: 'message.edited');
      expect(
        replay.ingest(first, viewer: owner).outcome,
        ReplayOutcome.applied,
      );
      final before = replay.cursor('messages');
      expect(
        replay.ingest(first, viewer: owner).outcome,
        ReplayOutcome.duplicate,
      );
      expect(
        replay.ingest(changed, viewer: owner).outcome,
        ReplayOutcome.conflict,
      );
      expect(replay.cursor('messages'), before);
      expect(spy.events.map((event) => event.eventId), ['e1']);

      final otherSource = business(source: 'world', sourceId: 'seat-1');
      expect(
        replay.ingest(otherSource, viewer: owner).outcome,
        ReplayOutcome.applied,
      );
      expect(spy.events.map((event) => event.eventId), ['e1', 'e1']);
    },
  );

  test(
    'per-source out-of-order seq converges once without cross-source ordering',
    () {
      final spy = SpyConsumer();
      final replay = OrganismReplay(consumer: spy);
      final later = business(eventId: 'a2', sourceId: 'm2', seq: 2);
      final other = business(
        eventId: 'b1',
        source: 'world',
        sourceId: 'seat-1',
      );
      final earlier = business(eventId: 'a1', sourceId: 'm1');
      expect(
        replay.ingest(later, viewer: owner).outcome,
        ReplayOutcome.needsSnapshot,
      );
      expect(
        replay.ingest(other, viewer: owner).outcome,
        ReplayOutcome.applied,
      );
      final converged = replay.ingest(earlier, viewer: owner);
      expect(converged.outcome, ReplayOutcome.applied);
      expect(converged.applied.map((event) => event.eventId), ['a1', 'a2']);
      expect(spy.events.map((event) => event.eventId), ['b1', 'a1', 'a2']);
      expect(replay.cursor('messages')?.retained, 0);
      expect(replay.cursor('world')?.retained, 0);
    },
  );

  test('per-source out-of-order revision converges once in revision order', () {
    final spy = SpyConsumer();
    final replay = OrganismReplay(consumer: spy);
    final edit = business(
      eventId: 'edit',
      kind: 'message.edited',
      operation: MessageOperationClass.edit,
      invalidation: InvalidationKind.supersede,
      revision: 1,
    );
    final original = business(eventId: 'original');
    expect(
      replay.ingest(edit, viewer: owner).outcome,
      ReplayOutcome.needsSnapshot,
    );
    final converged = replay.ingest(original, viewer: owner);
    expect(converged.outcome, ReplayOutcome.applied);
    expect(converged.applied.map((event) => event.eventId), [
      'original',
      'edit',
    ]);
    expect(spy.events.map((event) => event.eventId), ['original', 'edit']);
  });

  test('recall before original leaves a terminal tombstone', () {
    final spy = SpyConsumer();
    final replay = OrganismReplay(consumer: spy);
    final recall = business(
      eventId: 'recall',
      kind: 'message.recalled',
      operation: MessageOperationClass.recall,
      invalidation: InvalidationKind.recall,
      revision: 2,
    );
    final original = business(eventId: 'original');
    expect(replay.ingest(recall, viewer: owner).outcome, ReplayOutcome.applied);
    expect(
      replay.ingest(original, viewer: owner).outcome,
      ReplayOutcome.invalidated,
    );
    expect(spy.events.map((event) => event.eventId), ['recall']);
    expect(replay.cursor('messages')?.lastSeq, 1);
  });

  test('seq gap needs a snapshot and rebase replays retained events only', () {
    final spy = SpyConsumer();
    final replay = OrganismReplay(consumer: spy);
    expect(
      replay.ingest(business(eventId: 'e1'), viewer: owner).outcome,
      ReplayOutcome.applied,
    );
    expect(
      replay
          .ingest(
            business(eventId: 'e4', sourceId: 'm4', seq: 4),
            viewer: owner,
          )
          .outcome,
      ReplayOutcome.needsSnapshot,
    );
    expect(
      replay
          .ingest(
            business(eventId: 'e3', sourceId: 'm3', seq: 3),
            viewer: owner,
          )
          .outcome,
      ReplayOutcome.needsSnapshot,
    );
    final rebased = replay.rebase(const (
      source: 'messages',
      epoch: 1,
      lastSeq: 2,
      evictedHistory: true,
    ), viewer: owner);
    expect(rebased.outcome, ReplayOutcome.applied);
    expect(rebased.applied.map((event) => event.eventId), ['e3', 'e4']);
    expect(rebased.historyComplete, isFalse);
    expect(replay.cursor('messages'), (
      epoch: 1,
      lastSeq: 4,
      historyComplete: false,
      retained: 0,
    ));
    expect(spy.events.map((event) => event.eventId), ['e1', 'e3', 'e4']);
  });

  test('epoch change resets until an authoritative snapshot rebase', () {
    final spy = SpyConsumer();
    final replay = OrganismReplay(consumer: spy);
    final oldEpoch = business(eventId: 'old', epoch: 1);
    final newEpoch = business(eventId: 'new', epoch: 2);
    expect(
      replay.ingest(oldEpoch, viewer: owner).outcome,
      ReplayOutcome.applied,
    );
    expect(replay.ingest(newEpoch, viewer: owner).outcome, ReplayOutcome.reset);
    expect(replay.cursor('messages')?.epoch, 1);
    expect(spy.events.map((event) => event.eventId), ['old']);
    final rebased = replay.rebase(const (
      source: 'messages',
      epoch: 2,
      lastSeq: 0,
      evictedHistory: false,
    ), viewer: owner);
    expect(rebased.outcome, ReplayOutcome.applied);
    expect(rebased.applied.map((event) => event.eventId), ['new']);
    expect(rebased.historyComplete, isTrue);
    expect(replay.cursor('messages'), (
      epoch: 2,
      lastSeq: 1,
      historyComplete: true,
      retained: 0,
    ));
  });

  test(
    'late receipts are correction-only and cannot activate a new operation',
    () {
      for (final phase in [
        OperationPhase.cancelled,
        OperationPhase.replaced,
        OperationPhase.completed,
      ]) {
        final spy = SpyConsumer();
        final replay = OrganismReplay(consumer: spy);
        final result = replay.ingest(
          receipt(receiptId: 'late-${phase.name}'),
          viewer: owner,
          operation: operation(phase: phase),
        );
        expect(
          result.outcome,
          ReplayOutcome.correctionOnly,
          reason: phase.name,
        );
        expect(result.applied, isEmpty);
        expect(spy.events, isEmpty);
        expect(spy.corrections, hasLength(1));
        expect(spy.completedDeliveries, isEmpty);
        expect(spy.sendAttempts, 0);
      }

      final spy = SpyConsumer();
      final replay = OrganismReplay(consumer: spy);
      final result = replay.ingest(
        receipt(receiptId: 'old', operationId: 'old-op'),
        viewer: owner,
        operation: operation(operationId: 'new-op'),
      );
      expect(result.outcome, ReplayOutcome.correctionOnly);
      expect(spy.corrections, hasLength(1));
      expect(spy.completedDeliveries, isEmpty);
    },
  );

  test('receipt tuple dedupes across event IDs and conflicts on digest', () {
    final spy = SpyConsumer();
    final replay = OrganismReplay(consumer: spy);
    final current = operation();
    final first = receipt(receiptId: 'r1', eventId: 'receipt-a');
    final duplicate = receipt(receiptId: 'r1', eventId: 'receipt-b');
    final conflict = receipt(
      receiptId: 'r1',
      eventId: 'receipt-c',
      digest: 'other',
    );
    expect(
      replay.ingest(first, viewer: owner, operation: current).outcome,
      ReplayOutcome.applied,
    );
    expect(
      replay.ingest(duplicate, viewer: owner, operation: current).outcome,
      ReplayOutcome.duplicate,
    );
    expect(
      replay.ingest(conflict, viewer: owner, operation: current).outcome,
      ReplayOutcome.conflict,
    );
    expect(spy.events, hasLength(1));
    expect(spy.completedDeliveries, hasLength(1));
    expect(spy.corrections, isEmpty);

    final late = replay.ingest(
      receipt(receiptId: 'r2', eventId: 'receipt-late'),
      viewer: owner,
      operation: operation(phase: OperationPhase.completed),
    );
    expect(late.outcome, ReplayOutcome.correctionOnly);
    expect(spy.corrections, hasLength(1));
    expect(spy.completedDeliveries, hasLength(1));
  });

  test(
    'stale authEpoch, execGen and intentRev cannot progress current state',
    () {
      final spy = SpyConsumer();
      final replay = OrganismReplay(consumer: spy);
      final current = operation();
      for (final stale in [
        receipt(receiptId: 'auth', authEpoch: 2),
        receipt(receiptId: 'exec', execGen: 2),
        receipt(receiptId: 'intent', intentRev: 2),
      ]) {
        final result = replay.ingest(stale, viewer: owner, operation: current);
        expect(result.outcome, ReplayOutcome.correctionOnly);
        expect(result.applied, isEmpty);
      }
      expect(spy.events, isEmpty);
      expect(spy.corrections, hasLength(3));
      expect(spy.completedDeliveries, isEmpty);
      expect(spy.sendAttempts, 0);
      expect(spy.modelCalls, 0);
    },
  );

  test(
    'CASE-02 old slow-model output cannot send or complete rescheduled goal',
    () {
      final spy = SpyConsumer();
      final replay = OrganismReplay(consumer: spy);
      final oldResult = receipt(
        receiptId: 'slow-model',
        goalId: 'interview',
        operationId: 'old-slot',
        intentRev: 1,
        execGen: 1,
        outcome: ReceiptOutcome.modelOutput,
      );
      final rescheduled = operation(
        goalId: 'interview',
        operationId: 'new-slot',
        intentRev: 2,
        execGen: 2,
      );
      final result = replay.ingest(
        oldResult,
        viewer: owner,
        operation: rescheduled,
      );
      expect(result.outcome, ReplayOutcome.correctionOnly);
      expect(spy.events, isEmpty);
      expect(spy.corrections, hasLength(1));
      expect(spy.sendAttempts, 0);
      expect(spy.completedDeliveries, isEmpty);
      expect(spy.modelCalls, 0);
    },
  );

  test('world presence is render-only and causes zero model handoffs', () {
    final spy = SpyConsumer();
    final replay = OrganismReplay(consumer: spy);
    for (var seq = 1; seq <= 5; seq++) {
      final frame = worldAdapter.adapt(
        worldFixture(eventId: 'frame-$seq', seq: seq),
      );
      final result = replay.ingest(frame, viewer: group);
      expect(result.outcome, ReplayOutcome.applied);
      expect(frame.channels, const {EventChannel.render});
    }
    expect(spy.renderEvents, hasLength(5));
    expect(spy.lifeGoalEvents, isEmpty);
    expect(spy.proactiveEvents, isEmpty);
    expect(spy.auditEvents, isEmpty);
    expect(spy.modelCalls, 0);
  });

  test(
    'business seat and object events normalize separately and redact occupants',
    () {
      final ownerSeat = worldAdapter.adapt(
        worldFixture(
          eventId: 'seat-owner',
          kind: 'world.seat.occupied',
          sourceId: 'SEAT-S1',
          revision: 1,
          audience: 'instance',
          occupantId: 'ACC-B',
        ),
      );
      final groupSeat = worldAdapter.adapt(
        worldFixture(
          eventId: 'seat-group',
          kind: 'world.seat.occupied',
          sourceId: 'SEAT-S1',
          revision: 1,
          occupantId: 'ACC-B',
        ),
      );
      final visitorObject = worldAdapter.adapt(
        worldFixture(
          eventId: 'object-visitor',
          kind: 'world.object.version.changed',
          sourceId: 'LIGHT-1',
          revision: 2,
          audience: 'visitor',
          refs: const ['VISIT-1'],
          occupantId: 'ACC-B',
        ),
      );
      expect(ownerSeat.occupantId, 'ACC-B');
      expect(groupSeat.occupantId, isNull);
      expect(visitorObject.occupantId, isNull);
      for (final event in [ownerSeat, groupSeat, visitorObject]) {
        expect(event.channels, const {EventChannel.lifeGoal});
        expect(event.channels, isNot(contains(EventChannel.render)));
        expect(event.dependenciesVerified, isFalse);
      }
      expect(groupSeat.kind, 'world.seat.occupied');
      expect(visitorObject.kind, 'world.object.version.changed');
      final spy = SpyConsumer();
      final replay = OrganismReplay(consumer: spy);
      expect(
        replay.ingest(visitorObject, viewer: visitor).outcome,
        ReplayOutcome.applied,
      );
      expect(spy.lifeGoalEvents.single.occupantId, isNull);
    },
  );

  test('audience and instance filtering happens before the consumer', () {
    final spy = SpyConsumer();
    final replay = OrganismReplay(consumer: spy);
    final ownerPrivate = business(eventId: 'private-owner');
    final otherInstance = business(
      eventId: 'private-other',
      sourceId: 'm2',
      seq: 2,
      instance: a2,
    );
    final groupEvent = business(
      eventId: 'group-1',
      source: 'world',
      sourceId: 'SEAT-S1',
      audience: EventAudience.group,
      refs: const {'GRP-G'},
    );
    expect(
      replay.ingest(ownerPrivate, viewer: owner).outcome,
      ReplayOutcome.applied,
    );
    expect(
      replay.ingest(otherInstance, viewer: owner).outcome,
      ReplayOutcome.filtered,
    );
    expect(
      replay.ingest(groupEvent, viewer: group).outcome,
      ReplayOutcome.applied,
    );
    expect(
      replay
          .ingest(
            business(
              eventId: 'group-2',
              source: 'world',
              sourceId: 'SEAT-S2',
              seq: 2,
              audience: EventAudience.group,
              refs: const {'GRP-G'},
            ),
            viewer: const (
              instance: a1,
              role: ViewerRole.group,
              refs: {'OTHER-GROUP'},
            ),
          )
          .outcome,
      ReplayOutcome.filtered,
    );
    expect(spy.events.map((event) => event.eventId), [
      'private-owner',
      'group-1',
    ]);
  });

  test('cross-instance group and visitor facts cannot reach the consumer', () {
    final groupSpy = SpyConsumer();
    final groupReplay = OrganismReplay(consumer: groupSpy);
    final groupEvent = business(
      eventId: 'cross-group',
      source: 'world',
      sourceId: 'SEAT-S1',
      instance: a2,
      audience: EventAudience.group,
      refs: const {'GRP-G'},
    );
    expect(
      groupReplay.ingest(groupEvent, viewer: group).outcome,
      ReplayOutcome.filtered,
    );
    expect(groupSpy.events, isEmpty);

    final visitorSpy = SpyConsumer();
    final visitorReplay = OrganismReplay(consumer: visitorSpy);
    final visitorEvent = business(
      eventId: 'cross-visitor',
      source: 'world',
      sourceId: 'LIGHT-1',
      instance: a2,
      audience: EventAudience.visitor,
      refs: const {'VISIT-1'},
    );
    expect(
      visitorReplay.ingest(visitorEvent, viewer: visitor).outcome,
      ReplayOutcome.filtered,
    );
    expect(visitorSpy.events, isEmpty);
  });

  test('source invalidation blocks later restricted derived content', () {
    final spy = SpyConsumer();
    final replay = OrganismReplay(consumer: spy);
    final original = business(eventId: 'original');
    final recall = business(
      eventId: 'recall',
      kind: 'message.recalled',
      operation: MessageOperationClass.recall,
      invalidation: InvalidationKind.recall,
      revision: 1,
      seq: 2,
    );
    final derived = business(
      eventId: 'favorite-read',
      kind: 'favorite.content.requested',
      source: 'favorites',
      sourceId: 'FAV-F1',
      causeId: 'm1',
    );
    expect(
      replay.ingest(original, viewer: owner).outcome,
      ReplayOutcome.applied,
    );
    expect(replay.ingest(recall, viewer: owner).outcome, ReplayOutcome.applied);
    expect(
      replay.ingest(derived, viewer: owner).outcome,
      ReplayOutcome.invalidated,
    );
    expect(spy.events.map((event) => event.eventId), ['original', 'recall']);
  });

  test(
    'CASE-03 acceptance stays pending, read is not delivery, receipt completes once',
    () {
      final spy = SpyConsumer();
      final replay = OrganismReplay(consumer: spy);
      final accepted = adapter.adapt(
        messageFixture(
          origin: 'model_proactive',
          eventId: 'm-care',
          messageId: 'm-care',
        ),
      );
      expect(
        replay.ingest(accepted, viewer: owner).outcome,
        ReplayOutcome.applied,
      );
      expect(spy.pendingMessageIds, ['m-care']);
      expect(spy.completedDeliveries, isEmpty);
      expect(spy.sendAttempts, 0);

      final read = adapter.read(
        messageFixture(
          origin: 'model_proactive',
          eventId: 'read-m-care',
          messageId: 'm-care',
          seq: 2,
          digest: 'read-digest',
        ),
      );
      expect(replay.ingest(read, viewer: owner).outcome, ReplayOutcome.applied);
      expect(spy.reads, hasLength(1));
      expect(spy.pendingMessageIds, ['m-care']);
      expect(spy.completedDeliveries, isEmpty);
      expect(spy.sendAttempts, 0);

      final current = operation(goalId: 'care', operationId: 'send-m-care');
      final delivered = receipt(
        receiptId: 'delivered-1',
        goalId: 'care',
        operationId: 'send-m-care',
        sourceId: 'm-care',
      );
      final duplicate = receipt(
        receiptId: 'delivered-1',
        goalId: 'care',
        operationId: 'send-m-care',
        sourceId: 'm-care',
        eventId: 'delivery-duplicate',
      );
      expect(
        replay.ingest(delivered, viewer: owner, operation: current).outcome,
        ReplayOutcome.applied,
      );
      expect(
        replay.ingest(duplicate, viewer: owner, operation: current).outcome,
        ReplayOutcome.duplicate,
      );
      expect(spy.completedDeliveries, hasLength(1));
      expect(spy.pendingMessageIds, isEmpty);
      expect(spy.reads, hasLength(1));
      expect(spy.sendAttempts, 0);
    },
  );

  test('W2 String epoch remains an explicit adapter limitation', () {
    final w2Wire = worldAdapter.adapt(worldFixture(epoch: 'w-123'));
    final b1Wire = worldAdapter.adapt(worldFixture(epoch: 7));
    expect(w2Wire.epoch, isNull);
    expect(w2Wire.unknownFields, contains('epoch'));
    expect(
      w2Wire.adapterLimitations,
      contains(SyntheticWorldAdapter.epochWireMismatch),
    );
    expect(b1Wire.epoch, 7);
    expect(b1Wire.adapterLimitations, isEmpty);
  });
}

Map<String, Object?> messageFixture({
  String? origin = 'human',
  String operation = 'append',
  String? source = 'messages',
  int? revision = 0,
  String eventId = 'm1',
  String messageId = 'm1',
  int seq = 1,
  int epoch = 1,
  String digest = 'digest-a',
  String audience = 'instance',
}) => <String, Object?>{
  'eventId': eventId,
  'messageId': messageId,
  'source': source,
  'origin': origin,
  'operation': operation,
  'revision': revision,
  'seq': seq,
  'epoch': epoch,
  'ownerId': 'ACC-A',
  'aiProfileId': 'prof-a1',
  'conversationId': 'DM-A-A1',
  'audience': audience,
  'digest': digest,
  'occurredAt': occurredAt,
  'recordedAt': recordedAt,
};

Map<String, Object?> worldFixture({
  String eventId = 'world-1',
  String kind = 'world.presence.updated',
  String source = 'world',
  String sourceId = 'SPACE-A',
  int revision = 0,
  int seq = 1,
  Object? epoch = 1,
  String audience = 'group',
  List<String> refs = const ['GRP-G'],
  String? occupantId,
  String digest = 'world-digest',
}) => <String, Object?>{
  'eventId': eventId,
  'kind': kind,
  'source': source,
  'sourceId': sourceId,
  'revision': revision,
  'seq': seq,
  'epoch': epoch,
  'ownerId': 'ACC-A',
  'aiProfileId': 'prof-a1',
  'audience': audience,
  'audienceRefs': refs,
  'occupantId': occupantId,
  'digest': digest,
  'occurredAt': occurredAt,
  'recordedAt': recordedAt,
};

OrganismEvent business({
  String eventId = 'e1',
  String kind = 'message.accepted',
  String? source = 'messages',
  String? sourceId = 'm1',
  int? revision = 0,
  int? seq = 1,
  int? epoch = 1,
  MessageOperationClass operation = MessageOperationClass.append,
  InvalidationKind invalidation = InvalidationKind.none,
  Set<EventChannel> channels = const {EventChannel.audit},
  EventAudience audience = EventAudience.instancePrivate,
  Set<String> refs = const {},
  String digest = 'digest-a',
  String? causeId,
  OrganismInstance? instance = a1,
}) => OrganismEvent(
  eventId: eventId,
  kind: kind,
  source: source,
  instance: instance,
  sourceId: sourceId,
  sourceRevision: revision,
  seq: seq,
  epoch: epoch,
  occurredAt: occurredAt,
  recordedAt: recordedAt,
  causeId: causeId,
  audience: audience,
  audienceRefs: refs,
  invalidation: invalidation,
  dedupeRefs: const {'synthetic': 'fixture'},
  digest: digest,
  operation: operation,
  channels: channels,
);

OrganismEvent receipt({
  required String receiptId,
  String eventId = 'receipt-event',
  String goalId = 'goal',
  String operationId = 'op',
  String sourceId = 'm-care',
  int authEpoch = 1,
  int execGen = 1,
  int intentRev = 1,
  ReceiptOutcome outcome = ReceiptOutcome.delivered,
  String digest = 'receipt-digest',
}) => OrganismEvent(
  eventId: eventId,
  kind: outcome == ReceiptOutcome.modelOutput
      ? 'model.output'
      : 'message.delivered',
  source: 'messages.delivery',
  instance: a1,
  sourceId: sourceId,
  occurredAt: occurredAt,
  recordedAt: recordedAt,
  audience: EventAudience.instancePrivate,
  digest: digest,
  receipt: (
    goalId: goalId,
    operationId: operationId,
    receiptId: receiptId,
    outcome: outcome,
    authEpoch: authEpoch,
    execGen: execGen,
    intentRev: intentRev,
  ),
  channels: const {EventChannel.delivery},
);

OperationContext operation({
  String goalId = 'goal',
  String operationId = 'op',
  int authEpoch = 1,
  int execGen = 1,
  int intentRev = 1,
  OperationPhase phase = OperationPhase.active,
}) => (
  instance: a1,
  goalId: goalId,
  operationId: operationId,
  authEpoch: authEpoch,
  execGen: execGen,
  intentRev: intentRev,
  phase: phase,
);
